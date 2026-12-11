import AppKit
import Sparkle

/// Sparkle: checks `SUFeedURL` 15 seconds after the start, then every hour
/// (`SUScheduledCheckInterval`), downloads a new build in the background and
/// installs it on its own. A menu bar app is rarely quit, so the install
/// doesn't wait for a quit: it relaunches as soon as the person isn't using
/// the app. After a start that ended early (`Crash.takeUpdateFirst`), the
/// check comes before the rest of the start and a build found is installed at
/// once (`firstAfterCrash`).
@MainActor
final class Updates: NSObject, SPUUpdaterDelegate {
    private var controller: SPUStandardUpdaterController!
    private var pendingInstall: (() -> Void)?
    private var resignObserver: NSObjectProtocol?
    /// The rest of the start, while it waits for the check after an early end.
    private var heldStart: (() -> Void)?
    private var holdDeadline: DispatchWorkItem?
    private var installingFirst = false

    /// After an early end: how long to wait for the answer, for the download
    /// of a build found then, and for the relaunch into it.
    private static let checkAfterCrash: TimeInterval = 8
    private static let downloadAfterCrash: TimeInterval = 120
    private static let relaunchAfterCrash: TimeInterval = 30

    override init() {
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.checkSoonAfterStart() }
    }

    private func checkSoonAfterStart() {
        let updater = controller.updater
        if updater.sessionInProgress { return }
        if let last = updater.lastUpdateCheckDate, Date().timeIntervalSince(last) < 60 { return }
        Log.info("updates", "checking after the start")
        updater.checkForUpdatesInBackground()
    }

    /// The last start ended early: before the network, a new build is
    /// looked for and, if there is one, installed at once, so a build that
    /// crashes is replaced without a download by hand. `start` (the rest of
    /// the start) waits 8 seconds at most when there is nothing new or no
    /// network, longer only while a found build downloads; whatever fails,
    /// it runs.
    func firstAfterCrash(then start: @escaping () -> Void) {
        Log.info("updates", "the last start ended early: looking for a new build first")
        heldStart = start
        hold(Self.checkAfterCrash, "no answer in \(Int(Self.checkAfterCrash)) s")
        let updater = controller.updater
        if updater.sessionInProgress {
            Log.info("updates", "a check is already under way: waiting for it")
        } else {
            updater.checkForUpdatesInBackground()
        }
    }

    private func hold(_ seconds: TimeInterval, _ why: String) {
        holdDeadline?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.release(why) }
        holdDeadline = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    /// The held start goes on. A build that arrives later in this run is
    /// installed as usual, once the app isn't in use.
    private func release(_ why: String) {
        guard let start = heldStart else { return }
        heldStart = nil
        holdDeadline?.cancel()
        holdDeadline = nil
        installingFirst = false
        Log.info("updates", "\(why): starting as usual")
        start()
    }

    /// "Проверить обновления…": shows Sparkle's own window with the result.
    func checkNow() {
        Log.info("updates", "checking now")
        controller.checkForUpdates(nil)
    }

    nonisolated func updater(_ updater: SPUUpdater,
                             willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        Task { @MainActor in
            if self.heldStart != nil {
                Log.info("updates", "\(item.displayVersionString) (\(item.versionString)) downloaded after an early end: installing now")
                self.installingFirst = true
                // Should the relaunch not come, the start goes on.
                self.hold(Self.relaunchAfterCrash, "the install did not relaunch the app")
                AppExit.reason = "update installed, relaunching"
                immediateInstallHandler()
            } else {
                Log.info("updates", "\(item.displayVersionString) (\(item.versionString)) downloaded: installing once the app isn't in use")
                self.installWhenIdle(immediateInstallHandler)
            }
        }
        return true
    }

    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        Task { @MainActor in
            guard self.heldStart != nil, !self.installingFirst else { return }
            self.release(error.map { "the check ended: \(Log.describe($0))" } ?? "the check ended")
        }
    }

    // ---- the log: check, found, download, install, failure ----

    nonisolated func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        Log.info("updates", "appcast loaded: \(appcast.items.count) items")
    }

    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        Log.info("updates", "found \(item.displayVersionString) (\(item.versionString))")
        Task { @MainActor in
            guard self.heldStart != nil else { return }
            self.hold(Self.downloadAfterCrash, "the download took more than \(Int(Self.downloadAfterCrash)) s")
        }
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        let reason = (error as NSError).userInfo[SPUNoUpdateFoundReasonKey].map { "\($0)" } ?? "-"
        Log.info("updates", "no update (reason \(reason))")
        Task { @MainActor in self.release("checked, nothing new") }
    }

    nonisolated func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        Log.info("updates", "downloading \(item.displayVersionString)")
    }

    nonisolated func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        Log.info("updates", "downloaded \(item.displayVersionString)")
    }

    nonisolated func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        Log.error("updates", "download of \(item.displayVersionString) failed: \(Log.describe(error))")
        Task { @MainActor in self.release("the download failed") }
    }

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        Log.info("updates", "installing \(item.displayVersionString)")
    }

    nonisolated func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        Log.info("updates", "relaunching into the new version")
        Task { @MainActor in AppExit.reason = "update installed, relaunching" }
    }

    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let ns = error as NSError
        // "No update" comes through here too, as its own code.
        guard ns.code != Int(SUError.noUpdateError.rawValue) else { return }
        Log.error("updates", "aborted: \(ns.domain) \(ns.code) \(ns.localizedDescription)")
        Task { @MainActor in self.release("the check failed") }
    }

    /// Not while the popover or a window is in use: the relaunch would close
    /// it under the cursor. Signals that arrive during the second of the
    /// relaunch are missed, like any time the app is offline.
    private func installWhenIdle(_ install: @escaping () -> Void) {
        if !NSApp.isActive {
            Log.info("updates", "the app isn't in use: installing now")
            AppExit.reason = "update installed, relaunching"
            install()
            return
        }
        Log.info("updates", "the app is in use: installing once it isn't")
        pendingInstall = install
        guard resignObserver == nil else { return }
        resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, let install = self.pendingInstall else { return }
                self.pendingInstall = nil
                Log.info("updates", "the app went to the background: installing now")
                AppExit.reason = "update installed, relaunching"
                install()
            }
        }
    }
}
