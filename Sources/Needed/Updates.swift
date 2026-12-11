import AppKit
import Sparkle

/// Sparkle: checks `SUFeedURL` every hour (`SUScheduledCheckInterval`),
/// downloads a new build in the background and installs it on its own.
/// A menu bar app is rarely quit, so the install doesn't wait for a quit:
/// it relaunches as soon as the person isn't using the app.
@MainActor
final class Updates: NSObject, SPUUpdaterDelegate {
    private var controller: SPUStandardUpdaterController!
    private var pendingInstall: (() -> Void)?
    private var resignObserver: NSObjectProtocol?

    override init() {
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
    }

    /// "Проверить обновления…": shows Sparkle's own window with the result.
    func checkNow() {
        Log.info("updates", "checking now")
        controller.checkForUpdates(nil)
    }

    nonisolated func updater(_ updater: SPUUpdater,
                             willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        Log.info("updates", "\(item.displayVersionString) (\(item.versionString)) downloaded: installing once the app isn't in use")
        Task { @MainActor in self.installWhenIdle(immediateInstallHandler) }
        return true
    }

    // ---- the log: check, found, download, install, failure ----

    nonisolated func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        Log.info("updates", "appcast loaded: \(appcast.items.count) items")
    }

    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        Log.info("updates", "found \(item.displayVersionString) (\(item.versionString))")
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        let reason = (error as NSError).userInfo[SPUNoUpdateFoundReasonKey].map { "\($0)" } ?? "-"
        Log.info("updates", "no update (reason \(reason))")
    }

    nonisolated func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        Log.info("updates", "downloading \(item.displayVersionString)")
    }

    nonisolated func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        Log.info("updates", "downloaded \(item.displayVersionString)")
    }

    nonisolated func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        Log.error("updates", "download of \(item.displayVersionString) failed: \(Log.describe(error))")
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
