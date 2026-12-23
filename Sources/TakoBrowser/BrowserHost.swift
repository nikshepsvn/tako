import AppKit
import CCefAppKit
import CefKit

/// The pages Tako asked for, and their profiles.
@MainActor
final class BrowserHost {
    private var pictures = mach_port_t(MACH_PORT_NULL)
    private var pages: [Int: HostedPage] = [:]
    /// By the port of the proxy each goes through.
    private var profiles: [UInt16: CefProfile] = [:]
    private var activity: NSObjectProtocol?
    private let output = DispatchQueue(label: "dev.tako.browser.output", qos: .userInteractive)

    func start(_ start: BrowserWire.Start) {
        pictures = surface_port_connect(start.pictures)
        guard pictures != MACH_PORT_NULL else { return fail("it couldn't reach Tako") }
        do {
            try CefRuntime.shared.initialize(configuration: Self.configuration(start))
        } catch {
            return fail(String(describing: error))
        }
        FloodGuard.shared.start()
        tell(0, .ready)
    }

    private static func configuration(_ start: BrowserWire.Start) -> CefConfiguration {
        let app = URL(fileURLWithPath: start.app), frameworks = app.appendingPathComponent("Contents/Frameworks")
        // Tako's own Chromium starts the same helpers.
        let name = (Bundle(url: app)?.executableURL?.lastPathComponent ?? "Tako") + " Helper"
        var configuration = CefConfiguration()
        configuration.rootCachePath = URL(fileURLWithPath: start.folder)
        configuration.remoteDebuggingPort = start.devToolsPort
        configuration.windowlessRenderingEnabled = true
        configuration.frameworkDirectory = frameworks.appendingPathComponent("Chromium Embedded Framework.framework")
        configuration.browserSubprocessPath = frameworks.appendingPathComponent("\(name).app/Contents/MacOS/\(name)")
        configuration.mainBundlePath = app
        // Its profiles are kept in memory, so it has no use for the user's Keychain.
        configuration.safeStorage = .mockKeychain
        configuration.logSeverity = .disable
        configuration.extraCommandLineSwitches = [
            "renderer-process-limit": "6",
            // MediaRouter looks for screens on the user's network. Prerender2: pages made where Tako's rules for a page (CloudPageGuard) aren't set.
            "disable-features": "SpareRendererForSitePerProcess,MediaRouter,WebPayments,Prerender2,FencedFrames",
            "disable-blink-features": (outside + unexplained).joined(separator: ","),
            "disable-component-update": String?.none,
            // HostedPage is asked instead, which refuses.
            "disable-chrome-login-prompt": String?.none,
        ]
        return configuration
    }

    /// What no page here has. These open a window of Chromium's or of macOS outside the tile, where nothing
    /// says that it is a cloud agent's; the last tells which fonts the user's Mac has, without asking.
    private static let outside = [
        "WebAuth", "FedCm", "DigitalCredentials", "WebIdentityDigitalCredentials", "PaymentRequest", "SecurePaymentConfirmation", "WebShare",
        "EyeDropperAPI", "FileSystemAccessLocal", "PictureInPicture", "DocumentPictureInPictureAPI", "Presentation", "RemotePlayback", "FencedFrames",
        "FontAccess",
    ]

    /// These use what macOS ends a program for that has no text to say why, and with it every box's browser:
    /// one call for a Bluetooth device did. The other pickers of devices go with it. (Camera, microphone and
    /// place are asked for first, and refused before macOS hears of it: HostedPage.)
    private static let unexplained = ["WebBluetooth", "WebUSB", "WebHID", "Serial", "WebNFC", "ScriptedSpeechRecognition", "UnprefixedSpeechRecognition"]

    private func fail(_ problem: String) {
        tell(0, .failed(problem))
        output.async { end("Chromium didn't start", code: 1) }
    }

    func received(_ message: BrowserWire.ToBrowser) {
        switch message.command {
        case .areYouThere: tell(0, .alive)
        case .open(let address, let proxyPort, let frame): open(message.page, address, proxyPort, frame)
        case .forget(let proxyPort): profiles[proxyPort] = nil
        default: pages[message.page]?.perform(message.command)
        }
        stayAwake()
    }

    private func open(_ number: Int, _ address: String, _ proxyPort: UInt16, _ frame: BrowserWire.Frame) {
        guard pages[number] == nil else { return }
        let page = HostedPage(number: number, pictures: pictures, frame: frame, tell: { [weak self] in self?.tell(number, $0) }, closed: { [weak self] in
            self?.pages[number] = nil
            self?.tell(number, .closed)
            self?.stayAwake()
        })
        pages[number] = page
        let profile = profiles[proxyPort] ?? CefProfile.fenced(proxyPort: proxyPort)
        profiles[proxyPort] = profile
        Task {
            guard await profile.prepare() else {
                profiles[proxyPort] = nil
                pages[number] = nil
                return tell(number, .closed)
            }
            // Closed meanwhile.
            guard pages[number] === page else { return }
            page.open(address, in: profile)
        }
    }

    /// macOS slows a process with no window down, and with it every picture. Not while a page is
    /// looked at or an agent uses one.
    private func stayAwake() {
        let isNeeded = pages.values.contains(where: \.isRunning)
        if isNeeded, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "A browser is in use")
        } else if !isNeeded, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    private func tell(_ page: Int, _ event: BrowserWire.Event) {
        let line = BrowserWire.line(BrowserWire.FromBrowser(page: page, event: event))
        output.async { try? FileHandle.standardOutput.write(contentsOf: line) }
    }
}
