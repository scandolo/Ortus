import SwiftUI
import ServiceManagement
@preconcurrency import UserNotifications
import OrtusCore

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    var focusManager: FocusManager?
    var router: PanelRouter?
    /// Set in OrtusApp.init, before anything writes preferences.
    static var isFreshInstall = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        Analytics.start()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        Analytics.capture("app_launched", ["version": version])
        enableLaunchAtLoginByDefault()
        if Self.isFreshInstall { openWelcomePage() }
        // Notification Center needs a bundle; a bare `swift run` binary has none.
        if Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().delegate = self }
    }

    /// Clicking a notification opens the panel where it leads: an update on Settings, where its
    /// button is, and a finished session on Focus.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let identifier = response.notification.request.identifier
        completionHandler()
        Task { @MainActor in
            switch identifier {
            case UpdateService.notificationID: router?.requestedTab = 3
            case FocusManager.finishedNotificationID: router?.requestedTab = 0
            default: return
            }
            Self.openPanel()
        }
    }

    /// MenuBarExtra has no API to open its panel, so click Ortus's menu bar button
    /// unless the panel is already showing (a click would close it).
    private static func openPanel() {
        let statusWindows = NSApp.windows.filter { $0.className == "NSStatusBarWindow" }
        guard !NSApp.windows.contains(where: { $0.isVisible && !statusWindows.contains($0) && $0.className.contains("MenuBarExtra") }) else { return }
        func button(in view: NSView?) -> NSStatusBarButton? {
            guard let view else { return nil }
            return view as? NSStatusBarButton ?? view.subviews.lazy.compactMap { button(in: $0) }.first
        }
        statusWindows.lazy.compactMap { button(in: $0.contentView) }.first?.performClick(nil)
    }

    /// Open at login is on by default and nobody is asked: schedules only run while Ortus is
    /// open. It's set once, at first run; macOS says so with its "Login item added" notice.
    /// People turn it off in Settings → General. Users who already made a choice keep it.
    /// Previews never register.
    private func enableLaunchAtLoginByDefault() {
        guard Bundle.main.object(forInfoDictionaryKey: "OrtusPreviewBuild") as? Bool != true else { return }
        let key = "didSetDefaultLoginItem"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        try? SMAppService.mainApp.register()
    }

    /// First launch opens ortusmode.com/welcome, which hands its choices back through the
    /// app's URL scheme (ortus:// or ortus-preview://). Debug renders skip it.
    private func openWelcomePage() {
        let environment = ProcessInfo.processInfo.environment
        guard environment["ORTUS_SNAPSHOT_DIR"] == nil, environment["ORTUS_DEBUG_WINDOW"] == nil else { return }
        var page = URLComponents(string: "https://ortusmode.com/welcome")!
        if let scheme = Self.urlScheme, scheme != "ortus" { page.queryItems = [URLQueryItem(name: "scheme", value: scheme)] }
        if let url = page.url { NSWorkspace.shared.open(url) }
    }

    static var urlScheme: String? {
        let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        return (types?.first?["CFBundleURLSchemes"] as? [String])?.first
    }

    /// The welcome page sends ortus://welcome?analytics=1&visitor=<website visitor ID> (or
    /// analytics=0; older copies also sent login=1), and
    /// the extension-off page sends ortus://incognito?browser=<bundle id>. Any page can open these
    /// links (after the browser asks): one changes these settings, the other opens a browser's
    /// extension settings.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.host == "incognito" {
            let browser = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "browser" }?.value
            if let browser { (focusManager ?? FocusManager.current)?.websites.openIncognitoSetting(browserID: browser) }
        }
        for url in urls where url.host == "welcome" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func choice(_ name: String) -> Bool? { items.first { $0.name == name }?.value.map { $0 == "1" } }
            if let login = choice("login") {
                try? login ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
            }
            if let analytics = choice("analytics") {
                Analytics.setConsent(analytics)
                if analytics { Analytics.linkWebsiteVisitor(items.first { $0.name == "visitor" }?.value) }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let focusManager = focusManager ?? FocusManager.current else { return .terminateNow }
        // Block quit only while focus is genuinely active. After an emergency end,
        // Slack is already unblocked, so there's no reason to trap the app open.
        if focusManager.isInFocus {
            return .terminateCancel
        }
        return .terminateNow
    }
}

@main
struct OrtusApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var focusManager = FocusManager()
    @StateObject private var slackService = SlackService()
    @StateObject private var claudeCodeService = ClaudeCodeService()
    @StateObject private var slackOAuthService = SlackOAuthService()
    @StateObject private var updateService = UpdateService()
    @StateObject private var router = PanelRouter()
    @StateObject private var menuBarClock = MenuBarClock()

    // Runs before the state objects above are created, so they read the copied preferences.
    init() {
        // Archivo and Archivo Black, before any view draws.
        OrtusFont.register()
        // Before anything reads Slack credentials. A failed move leaves the file
        // in place and load keeps using it, so a launch never drops the token.
        KeychainService.migrateLegacyFileIfNeeded()
        Self.migrateLegacyPreferences()
        // FocusManager sets this on its first run, and migration copies it from older builds.
        AppDelegate.isFreshInstall = UserDefaults.standard.object(forKey: "focusModesMigrated") == nil
        Self.skipFocusIntroForExistingUsers()
    }

    /// People who used Ortus before the first-session explainer already know the lock.
    /// Runs once, so a fresh install still sees it on its first Start, even after relaunching.
    private static func skipFocusIntroForExistingUsers() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "checkedFocusIntro") else { return }
        defaults.set(true, forKey: "checkedFocusIntro")
        if !AppDelegate.isFreshInstall { defaults.set(true, forKey: "didStartFocusSession") }
    }

    /// Bundle IDs moved from com.ortus.* to com.ortusmode.* before the public launch.
    /// Preferences are stored per bundle ID, so copy the old ones over once.
    private static func migrateLegacyPreferences() {
        let defaults = UserDefaults.standard
        let key = "didMigrateLegacyPreferences"
        guard let id = Bundle.main.bundleIdentifier, !defaults.bool(forKey: key) else { return }
        defaults.set(true, forKey: key)
        let legacyID = id.replacingOccurrences(of: "com.ortusmode.", with: "com.ortus.")
        guard legacyID != id, let legacy = defaults.persistentDomain(forName: legacyID) else { return }
        // The login item belongs to the old app identity; let this one register itself.
        for (name, value) in legacy where name != "didSetDefaultLoginItem" && defaults.object(forKey: name) == nil {
            defaults.set(value, forKey: name)
        }
    }

    private var panel: some View { panel() }

    private func panel(tab: Int = 0, height: CGFloat? = nil, state: String? = nil, router: PanelRouter? = nil) -> some View {
        ContentView(initialTab: tab, fixedHeight: height)
            .environment(\.snapshotState, state)
            .environmentObject(router ?? self.router)
            .environmentObject(focusManager)
            .environmentObject(slackService)
            .environmentObject(claudeCodeService)
            .environmentObject(slackOAuthService)
            .environmentObject(updateService)
            .onAppear {
                appDelegate.focusManager = focusManager
                // Inject SlackService here (not in App.init) — the StateObject
                // backing store isn't ready until a view installs it.
                focusManager.slackService = slackService
                claudeCodeService.focusContext = { [weak focusManager] in focusManager?.chatContext() }
            }
    }

    var body: some Scene {
        MenuBarExtra {
            panel
        } label: {
            menuBarIcon
                .onAppear {
                    // The label appears at launch; the panel only when first opened.
                    appDelegate.router = router
                    updateService.startBackgroundChecks(focusManager)
                }
                #if DEBUG
                .onAppear(perform: openDebugWindowIfRequested)
                #endif
        }
        .menuBarExtraStyle(.window)
    }

    /// The brand tile: outlined when free, filled with the mark cut out when locked, plus
    /// the time left, like the system Clock timer. One colour, so the states differ by shape.
    @ViewBuilder private var menuBarIcon: some View {
        if let closing = focusManager.websites.closingBrowser {
            // Redrawn each second by menuBarClock, like the focus countdown.
            let time = FocusView.formatDuration(max(0, closing.closesAt.timeIntervalSince(menuBarClock.now)))
            Image(nsImage: Self.countdownImage("\(closing.name) \(time)", icon: .warning,
                                               description: "\(closing.name) closes in \(time)"))
        } else if focusManager.isInFocus, let end = focusManager.focusEndTime {
            Image(nsImage: Self.countdownImage(FocusView.formatDuration(max(0, end.timeIntervalSince(menuBarClock.now)))))
        } else {
            Image(nsImage: Self.restingImage(focusManager.isInFocus ? .locked : .free))
        }
    }

    enum MenuBarIcon { case free, locked, warning }

    /// The tile with no time: rendered once per state and screen scale, since the
    /// label is rebuilt every second.
    @MainActor private static var restingImages: [String: NSImage] = [:]
    @MainActor private static func restingImage(_ icon: MenuBarIcon) -> NSImage {
        let key = "\(icon)-\(NSScreen.main?.backingScaleFactor ?? 2)"
        if let image = restingImages[key] { return image }
        let image = countdownImage(nil, icon: icon, description: BuildProfile.name)
        restingImages[key] = image
        return image
    }

    /// The menu bar drops font modifiers from a label's Text, so proportional digits
    /// would nudge every item to its left each second. Render it as one template image
    /// instead (the label shows only its first Image) to keep monospaced digits.
    private static func countdownImage(_ time: String?, icon: MenuBarIcon = .locked, description: String? = nil) -> NSImage {
        let renderer = ImageRenderer(content: HStack(spacing: 5) {
            switch icon {
            case .free: OrtusMenuBarTile(locked: false)
            case .locked: OrtusMenuBarTile(locked: true)
            case .warning: OrtusIcon(.warn, size: 15).foregroundStyle(Color.black)
            }
            if let time { Text(time).monospacedDigit() }
            // A preview is marked so it can't be mistaken for the installed release.
            if BuildProfile.isPreview { Text("P").fontWeight(.bold) }
        }.foregroundStyle(Color.black).font(.system(size: NSFont.menuBarFont(ofSize: 0).pointSize)))
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        let image = renderer.nsImage ?? NSImage()
        image.isTemplate = true
        image.accessibilityDescription = description ?? "\(BuildProfile.name), \(time ?? "") left"
        return image
    }

    #if DEBUG
    /// Screenshot harness: launch with ORTUS_DEBUG_WINDOW=1 to also show the panel
    /// in a regular window that UI scripting and screencapture can reach.
    private func openDebugWindowIfRequested() {
        // The panel snapshots don't include the menu bar icon, so save it separately.
        if let directory = ProcessInfo.processInfo.environment["ORTUS_SNAPSHOT_DIR"] {
            for (name, image) in [("menubar-idle", Self.countdownImage(nil, icon: .free)), ("menubar-focus", Self.countdownImage("47:25")),
                                  ("menubar-closing", Self.countdownImage("Arc 0:41", icon: .warning))] {
                guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { continue }
                try? png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
            }
        }
        SnapshotHarness.runIfRequested(focusManager: focusManager) { tab, height, state in
            let modal: PanelModal? = switch state {
            case "browser-setup", "browser-setup-mixed", "browser-setup-folder", "browser-setup-folder-error": .browserSetup
            case "slack-setup": .slackSetup
            case "chat-setup": .chatSetup
            case "chat-intro", "chat-intro-no-agent": .chatIntro
            case "focus-intro": .focusIntro(selection: focusManager.manualSelection, minutes: 90) {}
            case "mode-editor": .modeEditor(FocusMode(name: focusManager.nextCustomModeName, blocked: BlockSelection())) { _ in }
            case "mode-editor-same": .modeEditor(FocusMode(name: focusManager.nextCustomModeName, blocked: FocusMode.social.blocked)) { _ in }
            case "mode-edit-same": .modeEditor(FocusMode(id: FocusMode.social.id, name: "Socials", blocked: FocusMode.messages.blocked)) { _ in }
            case "end-focus-early": .endFocusEarly
            default: nil
            }
            ChatFixtures.applyAgent(state ?? "", to: claudeCodeService)
            switch state {
            case "up-to-date": updateService.pinForSnapshot(.upToDate)
            case "update-available": updateService.pinForSnapshot(.available(version: "1.2.0"))
            case "update-download": updateService.pinForSnapshot(.available(version: "1.2.0"), canInstallInPlace: false,
                                                                  installBlock: .folderNotWritable(folder: "/Applications", owner: "root"))
            case "update-disk-image": updateService.pinForSnapshot(.available(version: "1.2.0"), canInstallInPlace: false,
                                                                    installBlock: .diskImage)
            case "update-move": updateService.pinForSnapshot(.available(version: "1.2.0"), canInstallInPlace: false,
                                                              installBlock: .translocated)
            case "update-bundle": updateService.pinForSnapshot(.available(version: "1.2.0"), canInstallInPlace: false,
                                                                installBlock: .bundleNotWritable(owner: "root"))
            case "update-unverified": updateService.pinForSnapshot(.failed(UpdateService.unverifiedMessage))
            case "browser-setup-folder-error": focusManager.websites.pinFolderErrorForSnapshot()
            default: break
            }
            return AnyView(panel(tab: tab, height: height, state: state, router: PanelRouter(modal: modal)))
        }
        guard ProcessInfo.processInfo.environment["ORTUS_DEBUG_WINDOW"] != nil else { return }
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Ortus (debug)"
        window.contentView = NSHostingView(rootView: panel)
        window.center()
        window.makeKeyAndOrderFront(nil)
    }
    #endif
}

/// Ticks once a second to redraw the menu bar countdown. TimelineView and
/// Text(timerInterval:) don't update inside a MenuBarExtra label (they blank it).
@MainActor final class MenuBarClock: ObservableObject {
    @Published private(set) var now = Date()
    private var timer: Timer?

    init() {
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.now = Date() }
        }
    }
}
