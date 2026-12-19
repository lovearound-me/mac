import AppKit
import MachO
import SwiftUI

@main
enum NeededApp {
    @MainActor
    static func main() {
        // Before anything else, so even a crash while starting is caught and logged.
        let crashed = Crash.crashedMode
        Crash.install(watchdog: !crashed && !Self.quietRun)
        logStart(crashed: crashed)
        let previous = Crash.takeMarker()
        Crash.removePending(all: true)
        LogFile.shared.cleanUp()
        Report.cleanUp()

        // The first touch of NSApplication.shared: the app is our subclass.
        let app = LoveAroundApplication.shared
        #if DEBUG
        if DevicesShot.wanted {
            let shot = DevicesShot()
            app.delegate = shot
            app.setActivationPolicy(.accessory)
            app.run()
            return
        }
        #endif
        if crashed {
            // Only the crash window: no menu bar item, no network, no updater.
            let delegate = CrashedDelegate(crash: previous ?? Crash.lastRecord())
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            app.mainMenu = mainMenu(nil)
            app.run()
            return
        }
        let delegate = AppDelegate(previousCrash: previous)
        app.delegate = delegate
        // Menu bar only: no Dock icon, no main window (also LSUIElement in Info.plist).
        app.setActivationPolicy(.accessory)
        app.mainMenu = mainMenu(delegate)
        app.run()
    }

    /// A screenshot or a live check (debug): no watchdog, nothing to show after.
    @MainActor private static var quietRun: Bool {
        #if DEBUG
        return DevicesShot.wanted || ProcessInfo.processInfo.environment["LOVEAROUND_TEST_ID_TOKEN"] != nil
        #else
        return false
        #endif
    }

    /// The first line of every run: what runs, where, and how it was started.
    private static func logStart(crashed: Bool) {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info["CFBundleVersion"] as? String ?? "-"
        let slide = _dyld_get_image_vmaddr_slide(0)
        let base = _dyld_get_image_header(0).map { UInt(bitPattern: $0) } ?? 0
        Log.info("app", "start Love Around \(version) (build \(build))\(crashed ? ", crash window only" : ""); "
            + "macOS \(System.osVersion), \(System.model), \(System.arch); language \(Strings.shared.lang), locale \(Locale.current.identifier); "
            + "args \(CommandLine.arguments.dropFirst().joined(separator: " ")); "
            + "image base 0x\(String(base, radix: 16)) slide 0x\(String(slide, radix: 16)); \(Bundle.main.bundlePath)")
    }

    /// Never shown (accessory apps have no menu bar), but ⌘X/⌘C/⌘V/⌘A/⌘Z in
    /// text fields, ⌘, and ⌘W are this menu's key equivalents: without it they
    /// do nothing.
    private static func mainMenu(_ delegate: AppDelegate?) -> NSMenu {
        let edit = NSMenu(title: tr("Правка"))
        edit.addItem(withTitle: tr("Отменить"), action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: tr("Повторить"), action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: tr("Вырезать"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: tr("Копировать"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: tr("Вставить"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: tr("Выбрать все"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let window = NSMenu(title: tr("Окно"))
        if let delegate {
            let settings = window.addItem(withTitle: tr("Настройки…"), action: #selector(AppDelegate.openSettings), keyEquivalent: ",")
            settings.target = delegate
        }
        window.addItem(withTitle: tr("Закрыть"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: tr("Закрыть приложение"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let main = NSMenu()
        for submenu in [edit, window] {
            let item = NSMenuItem()
            item.submenu = submenu
            main.addItem(item)
        }
        return main
    }
}

/// NSApplication, but an exception that reaches AppKit's run loop is logged
/// with its reason and stack before NSApplicationCrashOnExceptions ends the
/// process (AppKit traps there; the uncaught-exception handler never sees it).
final class LoveAroundApplication: NSApplication {
    override func reportException(_ exception: NSException) {
        Crash.fatal(exception, where: "in AppKit's run loop")
        super.reportException(exception)
    }
}

/// Why the app is quitting, for the log's last line. Set just before
/// `NSApp.terminate`; left as it is, the quit came from ⌘Q or macOS.
@MainActor
enum AppExit {
    static var reason = "⌘Q or macOS asked"

    static func quit(_ reason: String) {
        self.reason = reason
        NSApp.terminate(nil)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel!
    private var status: StatusBar!
    private var windows: Windows!
    /// None in a debug harness run: Sparkle needs the real bundle.
    private var updates: Updates?
    private let previousCrash: Crash.Record?

    init(previousCrash: Crash.Record?) {
        self.previousCrash = previousCrash
        super.init()
    }

    func applicationWillTerminate(_ notification: Notification) {
        Log.info("app", "exit: \(AppExit.reason)")
        Crash.removePending()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Before anything reads the settings or the session.
        #if DEBUG
        if ProcessInfo.processInfo.environment["LOVEAROUND_TEST_ID_TOKEN"] == nil && Paths.testRoot == nil { Migration.run() }
        #else
        Migration.run()
        #endif
        // Created early: a lovearound:// link that launched the app arrives before didFinish.
        model = AppModel()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let updateFirst = Crash.takeUpdateFirst()
        if !AppModel.harness { updates = Updates() }
        DispatchQueue.main.asyncAfter(deadline: .now() + Crash.lived) { Crash.markLived() }
        status = StatusBar(model: model)
        status.onCheckUpdates = { [weak self] in self?.updates?.checkNow() }
        windows = Windows(model: model)
        status.onReportProblem = { [weak self] in self?.windows.showReport() }
        Crash.subscribeToDiagnostics()
        model.onOpenSettings = { [weak self] in self?.openSettings() }
        model.onSignOut = { [weak self] in self?.windows.closeAll() }
        model.onOpenBook = { [weak self] contact in
            self?.status.close()
            self?.windows.showBook(contact: contact)
        }
        model.onIconChange = { [weak self] in self?.status.updateIcon() }
        model.onReceive = { [weak self] color in self?.status.flashIcon(color) }
        model.onShowMenu = { [weak self] in self?.status.show() }

        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            Log.info("app", "woke from sleep: reconnecting")
            Task { @MainActor in
                self?.model.stream.restart()
                // The minutes of "Кому-нибудь", which nothing counted in the sleep.
                self?.model.objectWillChange.send()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification,
                                                          object: nil, queue: .main) { _ in
            Log.info("app", "going to sleep")
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification,
                                                          object: nil, queue: .main) { _ in
            Task { @MainActor in AppExit.reason = "log out, restart or shut down" }
        }

        // The last start ended early: a fixed build, if there is one, before
        // the network and anything else that could crash again.
        if updateFirst, let updates {
            updates.firstAfterCrash { [weak self] in self?.start() }
        } else {
            start()
        }
    }

    /// The network, and what the person sees first.
    private func start() {
        model.start()
        #if DEBUG
        // Live check: LOVEAROUND_TEST_STEPS="toggle,signout" after the start.
        if let steps = ProcessInfo.processInfo.environment["LOVEAROUND_TEST_STEPS"] {
            Task { @MainActor [model] in
                guard let model else { return }
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                print("device:", model.deviceID ?? "none", "receive:", model.receiveHere, "anyone:", model.acceptAnyone)
                for step in steps.split(separator: ",") {
                    switch step {
                    case "toggle": model.acceptAnyone.toggle()
                    case "signout": model.signOut()
                    default: break
                    }
                    try? await Task.sleep(nanoseconds: 6_000_000_000)
                    print("after \(step): device:", model.deviceID ?? "none", "anyone:", model.acceptAnyone, "problem:", model.problem ?? "-")
                }
                AppExit.quit("live check done")
            }
        }
        #endif
        #if DEBUG
        Crash.testIfAsked()
        #endif
        model.offerPastedInviteOnFirstLaunch()
        if Strings.reopenSettings && model.signedIn {
            openSettings()
        } else if !model.signedIn || model.route != .main {
            status.show()
        }
        // The watchdog couldn't show it right after: now, «…в прошлый раз».
        if let previousCrash {
            status.close()
            windows.showCrash(previousCrash)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            model.handle(url: url, via: "opened by macOS (link scheme)")
        }
    }

    // A Love ID link clicked in Safari, Messages, Mail or Telegram (universal link).
    func application(_ application: NSApplication, continue userActivity: NSUserActivity,
                     restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard userActivity.activityType == NSUserActivityTypeBrowsingWeb,
              let url = userActivity.webpageURL else { return false }
        model.handle(url: url, via: "universal link")
        return true
    }

    @objc func openSettings() {
        guard model.signedIn else { return }
        status.close()
        windows.showSettings()
    }
}

/// The heart in the menu bar: a click opens the popover, a right click a small
/// menu with the pause, settings, updates and quitting.
@MainActor
final class StatusBar: NSObject, NSPopoverDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private let model: AppModel
    private var tint: NSColor?
    private var untint: Task<Void, Never>?
    var onCheckUpdates: () -> Void = {}
    var onReportProblem: () -> Void = {}
    private var toast: NSPanel?
    private var toastHide: Task<Void, Never>?

    init(model: AppModel) {
        self.model = model
        super.init()

        let hosting = NSHostingController(rootView: RootView().environmentObject(model))
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.delegate = self

        if let button = item.button {
            button.target = self
            button.action = #selector(clicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        } else {
            Log.error("menubar", "the status item has no button: the heart won't show")
        }
        updateIcon()
    }

    func popoverDidShow(_ notification: Notification) {
        Log.info("ui", "popover opened")
    }

    /// Each opening starts on the people. Except a half-filled new contact:
    /// its link is often being copied elsewhere.
    func popoverDidClose(_ notification: Notification) {
        Log.info("ui", "popover closed")
        if case .add = model.route { return }
        model.route = .main
    }

    @objc private func clicked() {
        guard let event = NSApp.currentEvent else { return toggle() }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showMenu()
        } else {
            toggle()
        }
    }

    private func toggle() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            show()
        }
    }

    func show() {
        guard let button = item.button else {
            Log.error("menubar", "can't open the popover: the status item has no button")
            return
        }
        if !popover.isShown {
            model.prepareContactList()
            model.readLaunchAtLogin()
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
        popover.contentViewController?.view.window?.makeKey()
    }

    private func showMenu() {
        popover.performClose(nil)
        let menu = NSMenu()
        if model.signedIn {
            if !model.receiveHere {
                menu.addItem(NSMenuItem(title: tr("Не получает сердечки"), action: nil, keyEquivalent: ""))
                menu.addItem(menuItem(tr("Получать сердечки снова"), #selector(receiveAgain)))
            } else if model.isPaused {
                // No action: shown greyed, as a status line.
                menu.addItem(NSMenuItem(title: model.pauseText, action: nil, keyEquivalent: ""))
                menu.addItem(menuItem(tr("Снять паузу"), #selector(resume)))
            } else {
                menu.addItem(menuItem(tr("Пауза на час"), #selector(pauseHour)))
                menu.addItem(menuItem(tr("Пауза до утра"), #selector(pauseUntilMorning)))
                menu.addItem(menuItem(tr("Пауза, пока не сниму"), #selector(pauseUntilResumed)))
            }
            menu.addItem(.separator())
            menu.addItem(menuItem(tr("Книга…"), #selector(openBook)))
            menu.addItem(menuItem(tr("Настройки…"), #selector(openSettings), key: ","))
            menu.addItem(.separator())
        }
        menu.addItem(menuItem(tr("Проверить обновления…"), #selector(checkUpdates)))
        menu.addItem(menuItem(tr("Сообщить о проблеме…"), #selector(reportProblem)))
        menu.addItem(menuItem(tr("Скопировать отчёт для поддержки"), #selector(copyReport)))
        menu.addItem(menuItem(tr("Открыть папку с логом"), #selector(openLogFolder)))
        menu.addItem(.separator())
        menu.addItem(menuItem(tr("Закрыть приложение"), #selector(quit), key: "q"))
        Log.info("ui", "menu opened")
        // A status item shows its menu on a click: set for this one click only,
        // so a left click keeps opening the popover.
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    private func menuItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: key)
        menuItem.target = self
        return menuItem
    }

    @objc private func resume() { model.resume() }
    @objc private func receiveAgain() { model.receiveHere = true }
    @objc private func pauseHour() { model.pause(.hour) }
    @objc private func pauseUntilMorning() { model.pause(.untilMorning) }
    @objc private func pauseUntilResumed() { model.pause(.untilResumed) }
    @objc private func quit() { AppExit.quit("«Закрыть приложение» in the menu") }
    @objc private func checkUpdates() {
        Log.info("updates", "check asked from the menu")
        onCheckUpdates()
    }
    @objc private func reportProblem() { onReportProblem() }
    @objc private func openLogFolder() { Report.revealLog() }

    /// «Скопировать отчёт для поддержки»: at once, then a short notice under the heart.
    @objc private func copyReport() {
        Log.info("report", "copy asked from the menu")
        if let url = Report.make(), Report.copy(url) {
            showToast(tr("Отчёт скопирован — вставь его в чат поддержки (⌘V)"))
        } else {
            showToast(tr("Не получилось собрать отчёт"))
        }
    }

    /// A small dark note under the menu bar icon for a few seconds; takes no clicks.
    func showToast(_ text: String) {
        toast?.orderOut(nil)
        let hosting = NSHostingView(rootView: CopiedNotice(text: text).frame(width: 300).padding(8))
        hosting.setFrameSize(hosting.fittingSize)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.contentView = hosting
        if let frame = item.button?.window?.frame {
            let size = hosting.fittingSize
            let screen = item.button?.window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
            let x = min(max(frame.midX - size.width / 2, screen.minX + 4), screen.maxX - size.width - 4)
            panel.setFrameOrigin(NSPoint(x: x, y: frame.minY - size.height - 2))
        } else {
            panel.center()
        }
        panel.orderFrontRegardless()
        toast = panel
        toastHide?.cancel()
        toastHide = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            self.toast?.orderOut(nil)
            self.toast = nil
        }
    }

    @objc private func openSettings() {
        model.onOpenSettings()
    }

    @objc private func openBook() {
        model.onOpenBook(nil)
    }

    func close() {
        popover.performClose(nil)
    }

    func updateIcon() {
        // Not receiving here looks like a pause that is never lifted.
        let off = model.isPaused || !model.receiveHere
        let name = off ? "heart.slash.circle" : "heart.circle.fill"
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: off ? tr("Сердечко на паузе") : tr("Сердечко")) else {
            Log.error("menubar", "no SF Symbol \(name): the icon stays as it was")
            return
        }
        if let tint {
            let image = base.withSymbolConfiguration(config.applying(NSImage.SymbolConfiguration(hierarchicalColor: tint)))
            image?.isTemplate = false
            item.button?.image = image
        } else {
            let image = base.withSymbolConfiguration(config)
            image?.isTemplate = true
            item.button?.image = image
        }
    }

    /// The icon briefly takes the signal color when a signal arrives. A new
    /// signal starts the time over, even in the same color.
    func flashIcon(_ color: NSColor) {
        tint = color
        updateIcon()
        untint?.cancel()
        untint = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard !Task.isCancelled else { return }
            tint = nil
            updateIcon()
        }
    }
}

/// `--crashed`: started by the watchdog right after a crash, only to show the
/// crash window. No menu bar item, no network, no updater, no login item.
@MainActor
final class CrashedDelegate: NSObject, NSApplicationDelegate {
    private let crash: Crash.Record?
    private var window: NSWindow?

    init(crash: Crash.Record?) {
        self.crash = crash
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let looping = Crash.looping
        Log.info("crash", "crash window" + (looping ? ": \(Crash.loopCount) crashes in \(Int(Crash.loopWindow / 60)) min, no «Запустить снова»" : ""))
        let window = SupportWindow.make(title: "Love Around", autosave: nil, content: CrashView(
            crash: crash, earlier: false, canRelaunch: !looping,
            relaunch: { [weak self] in self?.relaunch() },
            close: { AppExit.quit("crash window closed") }))
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        AppExit.reason = "crash window closed"
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        Log.info("app", "exit: \(AppExit.reason)")
        Crash.removePending()
    }

    /// «Запустить снова»: a new, ordinary instance, then this one goes.
    private func relaunch() {
        Log.info("crash", "«Запустить снова»")
        let bundle = Bundle.main.bundleURL
        if bundle.pathExtension == "app" {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.arguments = []
            NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { _, error in
                Task { @MainActor in
                    if let error {
                        Log.error("crash", "could not start again: \(Log.describe(error))")
                    }
                    AppExit.quit("started again from the crash window")
                }
            }
        } else if let path = Bundle.main.executablePath {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            do {
                try process.run()
            } catch {
                Log.error("crash", "could not start again: \(Log.describe(error))")
            }
            AppExit.quit("started again from the crash window")
        }
    }
}
