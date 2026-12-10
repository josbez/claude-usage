import AppKit
import UsageCore
import UserNotifications
import WebKit

/// Native port of app.py: menu bar + popover with dashboard.html (fase 1) and
/// the usage fetch through a hidden WKWebView (fase 2, Fetching.swift),
/// notifications and history (fase 3, Notifying.swift) and in-app updates
/// (fase 4, Updater.swift).
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    static let popoverWidth: CGFloat = 360
    static let popoverMinHeight: CGFloat = 160   // the main view reports its height: one card per source (taak 55f)
    static let popoverMaxHeight: CGFloat = 800   // settings with source rows (~744, taak 59); fits a 13" screen

    let isDev = Bundle.main.bundleIdentifier?.hasSuffix(".dev") ?? true
    lazy var paths = Paths(isDev: isDev)
    var strings: Strings!
    var lang = "en"
    var state = AppState()

    var statusItem: NSStatusItem!
    var popover: NSPopover!
    var webView: WKWebView!
    var pendingTitle: String?
    var appliedTitle: String?
    var menubarPct = 0
    /// Last height the main view reported; the popover opens at it (no jump).
    var mainHeight: CGFloat = 296
    var appearanceObservation: NSKeyValueObservation?
    var timer: Timer?
    var activity: NSObjectProtocol?
    var cachedSettings: JSONObject?

    // Fetching (Fetching.swift)
    var fetchJSTemplate = ""
    var fetchWebView: WKWebView?
    var fetchNavDelegate: FetchNavDelegate?
    var fetchGeneration = 0   // a late callback from an earlier fetch must not touch this one
    var fetchMode = FetchMode.native   // first mode to try; sticks to what worked this session
    var attemptMode = FetchMode.native
    var watchdog: Timer?
    var lastCookieMtime: Date?
    var lastSessionHash: String?
    /// Cookie key in memory: one Keychain request per app start (taak 54).
    lazy var cookieKeys = CookieKeyCache(onRead: { [weak self] reason in
        self?.log("keychain: password requested (reason: \(reason.rawValue))")
    })
    var serviceChecking = false
    var serviceCheckedAt: Date?
    var loggedUnknownStatus = Set<String>()
    var loggedWeekWindows = Set<String>()
    /// Codex as a second source (CodexFetching.swift, taak 55c).
    var codex = CodexFetchState()
    /// Claude Code with another account (ClaudeCodeFetching.swift, taak 43b).
    var claudeCode = ClaudeCodeFetchState()
    var cursor = CursorFetchState()

    // Notifications (Notifying.swift)
    var notifyCenter: UNUserNotificationCenter?
    let notifyDelegate = NotificationDelegate()
    var postTestNotification = false

    // Updates (Updater.swift)
    var update: [String: String]?
    var updateChecking = false
    var updateInstalling = false
    var updateError: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let url = Bundle.main.url(forResource: "strings", withExtension: "json"),
              let strings = try? Strings(contentsOf: url)
        else {
            log("strings.json missing from the bundle")
            NSApp.terminate(nil)
            return
        }
        self.strings = strings
        if let js = Bundle.main.url(forResource: "fetch", withExtension: "js"),
           let template = try? String(contentsOf: js, encoding: .utf8) {
            fetchJSTemplate = template
        } else {
            log("fetch.js missing from the bundle")
        }
        lang = languageFrom(Locale.preferredLanguages, defaultLang: strings.defaultLang)
        let info = Bundle.main.infoDictionary ?? [:]
        state.version = info["CFBundleShortVersionString"] as? String ?? "dev"
        state.build = info["CFBundleVersion"] as? String ?? ""
        log("app started (version \(state.version), language \(lang)\(isDev ? ", dev" : ""))")

        // No App Nap (deliberate, Jos 1-10-2026): the menu bar title must stay current
        // at a glance, without opening the popover. With App Nap allowed, refreshes
        // stretched to 9 minutes. Costs a few wake-ups, no memory.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "periodieke Claude-usage-refresh")

        switch migrateLimitsFile(paths) {
        case .none: break
        case .moved: log("limits moved to \(paths.limits.path)")
        case .keptNewer(let fromLegacy):
            log("limits: found old and new file, kept the \(fromLegacy ? "old (newer)" : "new") one")
        case .failed(let error): log("moving limits failed: \(error)")
        }
        setupNotifications()
        arrangeLoginItem()
        migrateMenubarIcon()
        setupStatusItem()
        setupPopover()
        setupFetchWebView()
        // Every source at once, then each at the refresh setting
        startFetch()
        maybeFetchCodex()
        maybeFetchClaudeCode()
        maybeFetchCursor()
        maybeCheckUpdates()
        maybeCheckServiceStatus()
        // Every minute, also while the popover is open (common run loop modes).
        // A little tolerance lets macOS batch wake-ups.
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 10
        RunLoop.current.add(t, forMode: .common)
        timer = t
    }

    // MARK: - Files

    static let logDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
    static let logMaxBytes = 1_000_000

    func log(_ msg: String) {
        let line = "\(Self.logDateFormatter.string(from: Date())) \(msg)\n"
        guard let data = line.data(using: .utf8) else { return }
        // One older generation (.1) is enough to look back a while.
        if let size = (try? FileManager.default.attributesOfItem(atPath: paths.log.path))?[.size] as? Int,
           size > Self.logMaxBytes {
            let old = paths.log.appendingPathExtension("1")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: paths.log, to: old)
        }
        if let h = try? FileHandle(forWritingTo: paths.log) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: paths.log)
        }
    }

    /// Read once, then from memory; only updateSetting writes the file.
    var settings: JSONObject {
        if let s = cachedSettings { return s }
        let s = loadSettings(paths.settings)
        cachedSettings = s
        return s
    }

    func updateSetting(_ key: String, _ value: Any) {
        var s = settings
        s[key] = value
        cachedSettings = nil
        do {
            try saveSettings(s, paths.settings)
            log("setting \(key): \(value)")
        } catch {
            log("saving setting failed: \(error)")
        }
    }

    var formatter: UsageFormatter { UsageFormatter(strings: strings) }

    // MARK: - Menu bar

    func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover(_:))
        applyStatusTitle("🚀")
        observeMenubarAppearance()
    }

    /// Tells the dev build apart from the released app in the menu bar.
    var devMark: String { isDev ? "β " : "" }

    func setStatusTitle(_ text: String) {
        // The popover hangs off the middle of the status item: changing the title
        // width while it's open makes it jump. Hold it until the popover closes.
        if popover?.isShown == true {
            pendingTitle = text
            return
        }
        applyStatusTitle(text)
    }

    func showCachedTitle() {
        let t = formatter.menubarTitle(limits: loadJSONObject(paths.limits), others: otherSnapshots(),
                                       settings: settings, lang: lang)
        menubarPct = t.sessionPct
        setStatusTitle(t.title)
    }

    /// Sources other than the desktop app, as last stored (usage-limits/<id>.json),
    /// only while the tool is installed and logged in on this Mac.
    /// Order: Claude Code, then Codex, then Cursor.
    func otherSnapshots() -> [SourceSnapshot] {
        var out: [SourceSnapshot] = []
        if claudeCode.api && !claudeCodeDisabled {
            out.append(claudeCodeAPISnapshot(now: Date()))
        } else if claudeCodeIsSource(desktopLimits: loadJSONObject(paths.limits)),
           let s = claudeCodeSnapshot(limits: loadJSONObject(paths.snapshotFile(claudeCodeSource)), now: Date()) {
            out.append(s)
        }
        if codexAvailable, let s = snapshot(fromJSON: loadJSONObject(paths.snapshotFile(codexSource)), sourceId: codexSource) {
            out.append(s)
        }
        if cursorInstalled, let s = snapshot(fromJSON: loadJSONObject(paths.snapshotFile(cursorSource)), sourceId: cursorSource) {
            out.append(s)
        }
        return out
    }

    func tick() {
        checkAccountSwitch()
        maybeCheckUpdates()
        maybeCheckServiceStatus()
        // Every source at the refresh setting, also without the desktop app
        maybeFetchCodex()
        maybeFetchClaudeCode()
        maybeFetchCursor()
        if !limitsAreFresh(loadJSONObject(paths.limits), now: Date(), maxAgeMinutes: refreshMinutes(settings)) {
            startFetch()
        } else if popover.isShown {
            pushData()
        } else {
            showCachedTitle()
        }
    }

    // MARK: - Popover

    func setupPopover() {
        popover = NSPopover()
        popover.contentSize = NSSize(width: Self.popoverWidth, height: mainHeight)
        popover.behavior = .transient
        popover.delegate = self

        let config = WKWebViewConfiguration()
        let handler = ScriptHandler(owner: self)
        for name in ["refresh", "close", "quit", "uninstall", "setNotifications", "startUpdate",
                     "setMenubarStyle", "setMenubarIcon", "setSeasonalFaces", "setAppearance", "setRefresh", "openStatusPage", "openResetsPage", "openFeedback", "resize",
                     "setSourceHidden"] {
            config.userContentController.add(handler, name: name)
        }
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: Self.popoverWidth,
                                          height: mainHeight), configuration: config)
        if let html = Bundle.main.url(forResource: "dashboard", withExtension: "html") {
            webView.loadFileURL(html, allowingReadAccessTo: html.deletingLastPathComponent())
        } else {
            log("dashboard.html missing from the bundle")
        }
        let vc = NSViewController()
        vc.view = webView
        popover.contentViewController = vc
        applyAppearance()
    }

    @objc func togglePopover(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
        } else if let button = statusItem.button {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            lang = languageFrom(Locale.preferredLanguages, defaultLang: strings.defaultLang)
            checkAccountSwitch()
            maybeCheckUpdates()
            maybeFetchCodex()
            maybeFetchClaudeCode()
            maybeFetchCursor()
            pushData(animated: true)
            // Never show stale numbers on open (e.g. right after waking from sleep).
            if !limitsAreFresh(loadJSONObject(paths.limits), now: Date(), maxAgeMinutes: refreshMinutes(settings)) {
                startFetch()
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        // The next open starts on the main view: back to its last height now.
        setPopoverHeight(mainHeight)
        if let title = pendingTitle {
            applyStatusTitle(title)
            pendingTitle = nil
        }
    }

    func pushData(animated: Bool = false) {
        let limits = loadJSONObject(paths.limits)
        if let win = weekWindow(limits), win.deviates {
            let key = pyIsoformatUTC(win.end)
            if !loggedWeekWindows.contains(key) {
                loggedWeekWindows.insert(key)
                log("week window differs from 7 days: \(pyIsoformatUTC(win.start)) → \(key)")
            }
        }
        state.update = updateView()
        let data = formatter.dashboardData(limits: limits, settings: settings,
                                           state: state, lang: lang, others: otherSnapshots())
        guard let json = try? JSONSerialization.data(withJSONObject: data),
              let text = String(data: json, encoding: .utf8) else { return }
        let fn = animated ? "openWithAnimation" : "updateData"
        webView.evaluateJavaScript("if(window.\(fn)) window.\(fn)(\(text))")
    }

    func setPopoverHeight(_ height: CGFloat) {
        let h = max(Self.popoverMinHeight, min(Self.popoverMaxHeight, height.rounded(.towardZero)))
        if popover.contentSize.height != h {
            popover.contentSize = NSSize(width: Self.popoverWidth, height: h)
        }
    }

    func applyAppearance() {
        switch settings["appearance"] as? String {
        case "light": popover.appearance = NSAppearance(named: .aqua)
        case "dark": popover.appearance = NSAppearance(named: .darkAqua)
        default: popover.appearance = nil
        }
    }

    // MARK: - Messages from dashboard.html

    func handle(_ name: String, _ body: Any) {
        switch name {
        case "refresh":
            cookieKeys.allowRetry()   // a Keychain prompt the user denied may come back now
            startFetch()
            maybeCheckUpdates(manual: true)
        case "close":
            popover.performClose(nil)
        case "quit":
            NSApp.terminate(nil)
        case "uninstall":
            // After the message handler returns: runModal inside it would block WebKit.
            DispatchQueue.main.async { self.confirmUninstall() }
        case "setNotifications":
            let enabled = (body as? Bool) ?? ((body as? NSNumber)?.boolValue ?? false)
            updateSetting("notifications", enabled)
            log("notifications \(enabled ? "on" : "off")")
            pushData()
        case "setMenubarStyle":
            guard let style = body as? String, menubarStyles.contains(style) else { return }
            updateSetting("menubar_style", style)
            showCachedTitle()
            pushData()
        case "setMenubarIcon":
            guard let icon = body as? String, menubarIcons.contains(icon) else { return }
            updateSetting("menubar_icon", icon)
            showCachedTitle()   // held until the popover closes (anchor)
            pushData()
        case "setSeasonalFaces":
            let enabled = (body as? Bool) ?? ((body as? NSNumber)?.boolValue ?? true)
            updateSetting("seasonal_faces", enabled)
            showCachedTitle()   // held until the popover closes (anchor)
            pushData()
        case "setAppearance":
            guard let appearance = body as? String, appearanceStyles.contains(appearance) else { return }
            updateSetting("appearance", appearance)
            applyAppearance()
            pushData()
        case "setRefresh":
            guard let n = (body as? NSNumber)?.intValue, refreshChoices.contains(n) else { return }
            updateSetting("refresh_minutes", n)
            // Shorter than the data's age: fetch now instead of at the next tick.
            if !limitsAreFresh(loadJSONObject(paths.limits), now: Date(), maxAgeMinutes: n) { startFetch() }
            maybeFetchCodex()
            maybeFetchClaudeCode()
            maybeFetchCursor()
            pushData()
        case "startUpdate":
            startUpdate()
        case "resize":
            // {height, main}: the main view's height is also the next opening height
            guard let msg = body as? [String: Any], let n = msg["height"] as? NSNumber else { return }
            if msg["main"] as? Bool == true { mainHeight = CGFloat(n.doubleValue) }
            setPopoverHeight(CGFloat(n.doubleValue))
        case "setSourceHidden":
            // {id, hidden}: only ids of sources that exist
            guard let msg = body as? [String: Any], let id = msg["id"] as? String, isValidSourceId(id),
                  let hide = msg["hidden"] as? Bool else { return }
            let available = availableSources(claude: claudeSnapshot(limits: loadJSONObject(paths.limits), now: Date()),
                                             others: otherSnapshots(), now: Date(),
                                             hidden: hiddenSources(settings)).map(\.source.id)
            let hidden = settingSourceHidden(hiddenSources(settings), id: id, hide: hide, available: available)
            updateSetting(hiddenSourcesKey, hidden.sorted())
            // Switched back on: fresh numbers now (it wasn't fetched while hidden)
            if !hide {
                if !limitsAreFresh(loadJSONObject(paths.limits), now: Date(), maxAgeMinutes: refreshMinutes(settings)) {
                    startFetch()
                }
                maybeFetchCodex()
                maybeFetchClaudeCode()
                maybeFetchCursor()
            }
            showCachedTitle()   // held until the popover closes (anchor)
            pushData()
        case "openResetsPage":
            // Fixed URL, no argument from the page.
            NSWorkspace.shared.open(URL(string: resetsURL)!)
        case "openFeedback":
            // Fixed form URL; only version, macOS, architecture and language, no argument from the page.
            #if arch(arm64)
            let arch = "arm64"
            #else
            let arch = "x86_64"
            #endif
            NSWorkspace.shared.open(feedbackURL(version: state.version,
                                                os: macOSVersionString(ProcessInfo.processInfo.operatingSystemVersion),
                                                arch: arch, lang: lang))
        case "openStatusPage":
            guard let s = body as? String, isStatusURL(s), let url = URL(string: s) else {
                log("claude-status: link rejected: \(String(String(describing: body).prefix(80)))")
                return
            }
            NSWorkspace.shared.open(url)
        case "fetchResult":
            onFetchResult(body as? String ?? "")
        default:
            break
        }
    }
}

/// WKUserContentController retains its handlers: keep the delegate weak.
final class ScriptHandler: NSObject, WKScriptMessageHandler {
    weak var owner: AppDelegate?
    init(owner: AppDelegate) { self.owner = owner }

    func userContentController(_ controller: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        owner?.handle(message.name, message.body)
    }
}
