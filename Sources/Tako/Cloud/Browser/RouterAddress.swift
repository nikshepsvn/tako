import dnssd
import Foundation

/// The IPv4 address the internet sees this network at. It is public, but from in here it is the
/// user's own router, whose settings page may answer. macOS asks the router itself (NAT-PMP, PCP
/// or UPnP) and tells again when it changes; nothing is opened on it and nobody else is asked.
/// A router that answers none of these stays unknown.
final class RouterAddress: @unchecked Sendable {
    static let shared = RouterAddress()

    private let state = NSCondition()
    private var question: DNSServiceRef?
    private var answered = false
    private var known: IPAddress?

    /// Waits for the router's first answer, a moment at most. Never on the main thread.
    func current() -> IPAddress? {
        state.lock()
        defer { state.unlock() }
        if question == nil, !answered { ask() }
        let deadline = Date().addingTimeInterval(1)
        while !answered, state.wait(until: deadline) {}
        answered = true
        return known
    }

    private func ask() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        // Without a protocol or a port it asks for the address alone.
        let failed = DNSServiceNATPortMappingCreate(&question, 0, 0, 0, 0, 0, 0, { _, _, _, error, address, _, _, _, _, context in
            guard let context else { return }
            // Behind a second router the address is the first one's: private, or a provider's.
            let isKnown = [kDNSServiceErr_NoError, kDNSServiceErr_DoubleNAT].contains(Int(error)) && address != 0
            let bytes = withUnsafeBytes(of: address) { Array($0) }
            Unmanaged<RouterAddress>.fromOpaque(context).takeUnretainedValue().heard(isKnown ? IPAddress(bytes: bytes) : nil)
        }, context)
        guard failed == kDNSServiceErr_NoError, let question,
              DNSServiceSetDispatchQueue(question, DispatchQueue(label: "dev.tako.cloud-browser.router")) == kDNSServiceErr_NoError else {
            answered = true
            return
        }
    }

    private func heard(_ address: IPAddress?) {
        state.lock()
        known = address
        answered = true
        state.broadcast()
        state.unlock()
    }
}

/// How a network without IPv4 writes IPv4 addresses inside IPv6 ones (NAT64, RFC 6052). Besides
/// the well-known prefix, which IPAddress unwraps, a network may use one of its own: public by its
/// look, whatever it leads to.
struct TranslatedNetwork: Hashable, Sendable {
    let prefix: [UInt8]

    /// From what the network makes of the name kept for asking (RFC 7050).
    init?(answer: IPAddress) {
        let wanted: [[UInt8]] = [[192, 0, 0, 170], [192, 0, 0, 171]]
        guard !answer.isV4, let length = [12, 8, 7, 6, 5, 4].first(where: { wanted.contains(Self.inner(answer.bytes, after: $0)) }) else { return nil }
        prefix = Array(answer.bytes[0..<length])
    }

    /// The IPv4 address this one leads to.
    func inner(_ address: IPAddress) -> IPAddress? {
        guard !address.isV4, address.bytes.starts(with: prefix) else { return nil }
        return IPAddress(bytes: Self.inner(address.bytes, after: prefix.count))
    }

    /// The four bytes after the prefix, less the ninth of all, which stays empty.
    private static func inner(_ bytes: [UInt8], after length: Int) -> [UInt8] {
        Array(bytes.indices.filter { $0 >= length && $0 != 8 }.prefix(4).map { bytes[$0] })
    }

    /// Asked once per network this Mac is on, and again every minute.
    @Sendable static func current(on own: [IPAddress]) -> [TranslatedNetwork] {
        if let known = cache.known(on: own) { return known }
        let found = Array(Set(CloudBrowserReach.resolve("ipv4only.arpa").compactMap { TranslatedNetwork(answer: $0) }))
        cache.keep(found, on: own)
        return found
    }

    private static let cache = Cache()

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var own: [IPAddress] = [], networks: [TranslatedNetwork] = [], date = Date.distantPast
        func known(on own: [IPAddress]) -> [TranslatedNetwork]? {
            lock.withLock { own == self.own && Date().timeIntervalSince(date) < 60 ? networks : nil }
        }
        func keep(_ networks: [TranslatedNetwork], on own: [IPAddress]) {
            lock.withLock { (self.own, self.networks, date) = (own, networks, Date()) }
        }
    }
}
