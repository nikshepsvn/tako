import Darwin
import Foundation

/// The SSH key pair Tako reaches boxes with: the one boat's own CLI uses, if it is there, else one
/// Tako makes. Nothing here ever replaces or removes a file that exists.
struct BoxSSHKey: Sendable {
    enum State: Equatable, Sendable {
        case ready
        case missing
        /// Only the private key: its public half can be written from it.
        case noPublicKey
        /// Only the public key: a box would let it in, but Tako couldn't prove it is the owner.
        case noPrivateKey
    }

    var path = CloudTransport.keyPath
    var keygen = "/usr/bin/ssh-keygen"

    private var publicPath: String { path + ".pub" }

    var state: State {
        let hasPrivate = Self.isThere(path)
        guard Self.isThere(publicPath) else { return hasPrivate ? .noPublicKey : .missing }
        return hasPrivate ? .ready : .noPrivateKey
    }

    /// What a box is told to let in; nil unless both halves are there, since a box nobody can
    /// sign in to still costs money.
    var publicKey: String? {
        guard state == .ready, let text = try? String(contentsOfFile: publicPath, encoding: .utf8) else { return nil }
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    /// Makes what is missing. Blocks on ssh-keygen, so off the main thread.
    func make() throws {
        switch state {
        case .ready: return
        case .noPrivateKey:
            throw BoxError.command("\(abbreviateHome(publicPath)) is there without its private key. Tako doesn't replace it: move it away, then try again")
        case .noPublicKey:
            // An empty passphrase given here makes ssh-keygen refuse a locked key instead of asking.
            let output = try run(["-y", "-P", "", "-f", path])
            let line = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("ssh-") else { throw BoxError.command("ssh-keygen gave no public key for \(abbreviateHome(path))") }
            try inScratchFolder { folder in
                let file = folder + "/key.pub"
                try (line + "\n").write(toFile: file, atomically: true, encoding: .utf8)
                try Self.place(file, at: publicPath)
            }
        case .missing:
            try inScratchFolder { folder in
                let file = folder + "/key"
                // The comment goes to boat with the public key: not the usual user@host.
                _ = try run(["-q", "-t", "ed25519", "-N", "", "-C", "tako", "-f", file])
                try Self.place(file, at: path)
                try Self.place(file + ".pub", at: publicPath)
            }
        }
    }

    /// Beside the final place, so putting a file there is one rename. Its own folder is private.
    private func inScratchFolder(_ work: (String) throws -> Void) throws {
        let fm = FileManager.default
        let home = (path as NSString).deletingLastPathComponent
        if !fm.fileExists(atPath: home) {
            try fm.createDirectory(atPath: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let folder = home + "/.tako-\(UUID().uuidString)"
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(atPath: folder) }
        try work(folder)
    }

    /// Fails, rather than overwrites, when something got there first.
    private static func place(_ file: String, at path: String) throws {
        guard renamex_np(file, path, UInt32(RENAME_EXCL)) == 0 else {
            throw BoxError.command("Couldn't write \(abbreviateHome(path)): \(String(cString: strerror(errno)))")
        }
    }

    private func run(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: keygen)
        process.arguments = arguments
        let result = try ChildProcess.run(process, capturesErrors: true, timeout: 20)
        guard result.succeeded else {
            let said = BoxText.printable(String(decoding: result.errors, as: UTF8.self)).trimmingCharacters(in: .whitespaces)
            throw BoxError.command("ssh-keygen failed" + (said.isEmpty ? "" : ": \(said)"))
        }
        return result.output
    }

    /// Also true for a link to nowhere, which is still the user's.
    private static func isThere(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }
}
