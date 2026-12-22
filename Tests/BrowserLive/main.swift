// The cloud browsers' own process with real Chromium: pages from this machine in Tako's own tiles,
// used the way the user and an agent do. CI only (.github/workflows/browser-live.yml, run.sh): it
// opens windows, changes the keyboard layout and writes the clipboard.
// usage: Tako.app/Contents/MacOS/BrowserLive <page|death|cost <cloud|own|none> <page>|input|fence|stay [quit]>
//        (env: HT_HOME, a new folder; LIVE_SITE and LIVE_SECRET, the ports of serve.py; LIVE_OUT, for screenshots)
// Prints PASS, FAIL or NOTE for each check.
import AppKit
import CCefAppKit
@testable import Tako

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)
let environment = ProcessInfo.processInfo.environment, arguments = Array(CommandLine.arguments.dropFirst().prefix { !$0.hasPrefix("-") })
guard environment["CI"] == "true" else { print("runs on CI only: it uses the screen, the keyboard layout and the clipboard"); exit(2) }
guard let home = environment["HT_HOME"], !home.isEmpty, !home.hasSuffix("/.tako") else { print("HT_HOME must be a new folder"); exit(2) }

MainActor.assumeIsolated {
    CEFApplication.install()
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    app.mainMenu = Stage.editMenu()
    Task { @MainActor in
        let checks = Checks(site: Int(environment["LIVE_SITE"] ?? "") ?? 0, secret: Int(environment["LIVE_SECRET"] ?? "") ?? 0,
                            out: URL(fileURLWithPath: environment["LIVE_OUT"] ?? home))
        await checks.run(arguments)
        fflush(stdout)
        // As Tako ends. The other checks leave a Chromium of this program's own running, which exit() may crash.
        if arguments.last == "quit" { exit(0) } else { _exit(0) }
    }
    app.run()
}
