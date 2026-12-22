// Live driver: runs Tako's real CloudSessions coordinator outside the app.
// usage: Live <projectDir> <sessionUUID>   (env: HT_HOME; TAKO_TEST_BOX to use that box)
// Control files in $HT_HOME/cloud/ctl: "stop" → idle heartbeat + detach panes; "delete" → delete the box.
import Foundation
@testable import Tako

let args = CommandLine.arguments
let projectDir = args[1]
let id = UUID(uuidString: args[2])!
let cloud = ControlPaths.supportDirectory.appendingPathComponent("cloud")
let ctl = cloud.appendingPathComponent("ctl")
try? FileManager.default.createDirectory(at: ctl, withIntermediateDirectories: true)
UserDefaults.standard.set(1, forKey: CloudSettings.idleKey)
// The key comes through `security` (already trusted), so a rebuilt driver raises no Keychain dialog.
let keyProcess = Process()
keyProcess.executableURL = URL(fileURLWithPath: "/usr/bin/security")
keyProcess.arguments = ["find-generic-password", "-s", Vault.boatService, "-a", NSUserName(), "-w"]
let keyPipe = Pipe()
keyProcess.standardOutput = keyPipe
try! keyProcess.run()
let boatKey = String(decoding: keyPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
keyProcess.waitUntilExit()
CloudSessions.makeProvider = { BoatProvider(apiKey: { boatKey }) }
if let box = ProcessInfo.processInfo.environment["TAKO_TEST_BOX"], !box.isEmpty {
    let root = GitInspector.query(projectDir)!.mainRoot
    let project = CloudProject(root: root, name: (root as NSString).lastPathComponent)
    let records = [project.key: BoxRecord(boxID: box, bootstrapVersion: nil)]
    try! JSONEncoder().encode(records).write(to: cloud.appendingPathComponent("boxes.json"))
}
let remote = #"echo TAKO_REMOTE_READY $(hostname) $$; while read -r x; do [ "$x" = quit ] && exit 0; echo "echo:$x"; done"#

MainActor.assumeIsolated {
    var spec = LaunchSpec(label: "cloudprobe", kind: .codex, cwd: projectDir)
    spec.id = id
    spec.cloud = true
    let line = CloudSessions.shared.launchLine(for: spec, resume: false, task: nil)
    guard line.contains("tako-cloud-attach") else { print("NOT CLOUD \(line)"); exit(2) }
    let planURL = cloud.appendingPathComponent("sessions/\(id.uuidString).json")
    var plan = try! JSONDecoder().decode(CloudSessionPlan.self, from: Data(contentsOf: planURL))
    plan.command = remote
    try! JSONEncoder().encode(plan).write(to: planURL)
    print("LINE \(line)", terminator: "")
    fflush(stdout)
    Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
        MainActor.assumeIsolated {
            let fm = FileManager.default
            if fm.fileExists(atPath: ctl.appendingPathComponent("stop").path) {
                try? fm.removeItem(at: ctl.appendingPathComponent("stop"))
                Task { @MainActor in
                    do {
                        try await CloudSessions.shared.boxes.stop(plan.project)
                        CloudSessions.shared.detachStopped(id, .itself)
                        print("STOPPED \(plan.project.key)")
                    } catch { print("NOT STOPPED \(error)") }
                    fflush(stdout)
                }
            }
            if fm.fileExists(atPath: ctl.appendingPathComponent("delete").path) {
                try? fm.removeItem(at: ctl.appendingPathComponent("delete"))
                Task { @MainActor in
                    let record = await CloudSessions.shared.boxes.record(for: plan.project)
                    if let box = record?.boxID {
                        do { try await CloudSessions.shared.provider.delete(box); print("DELETED \(box)") }
                        catch { print("DELETE FAILED \(error)") }
                    }
                    fflush(stdout)
                }
            }
        }
    }
}
RunLoop.main.run(until: Date().addingTimeInterval(1500))
