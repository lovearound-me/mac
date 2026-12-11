import AppKit
import CrashGuard
import MetricKit

/// No silent crashes. Everything that would end the process leaves its
/// reason in the log and in a crash marker, and the person sees the crash
/// window («Love Around неожиданно закрылся»):
///
/// - Signals (SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE; a Swift
///   fatalError or force unwrap is SIGTRAP): handlers in C (CrashGuard), which
///   only write(2) the reason and the raw backtrace to the log's descriptor
///   and to the marker's, both opened at start, then rename the marker into
///   place and let the signal kill the process as before.
/// - Objective-C exceptions: `NSSetUncaughtExceptionHandler` logs the name,
///   the reason and the stack, then the abort goes through the signal path.
///   `NSApplicationCrashOnExceptions` makes AppKit hand exceptions on the main
///   thread to it instead of logging one line and carrying on in an unknown state.
/// - Showing the window: not from the handler. Forking and exec-ing in a
///   crashed process can hang on a lock the dead thread held (malloc's, the
///   dynamic loader's), so a tiny watchdog started at launch, `/bin/sh` blocked
///   on a pipe from us, does it: when the app's end of the pipe closes, the
///   app is gone; if the marker is there, the watchdog opens the app again
///   with `--crashed`. A clean quit, an update relaunch or a force quit leave
///   no marker, so nothing shows. If the watchdog couldn't run, the next launch
///   finds the marker and shows the window then («…в прошлый раз»).
/// - `--crashed`: only the crash window. No menu bar item, no network, no
///   updater, no login item, no watchdog.
/// - Loop guard: 3 crashes within 10 minutes and the window has no «Запустить
///   снова». macOS never restarts a login item that crashed, so nothing else respawns it.
/// - A start that ended early (in its first two minutes: a crash, or a kill
///   no handler sees) makes the next normal start look for an update before
///   it starts (`Updates.firstAfterCrash`), so a build that crashes is
///   replaced without a download by hand. No file of its own: this run's
///   marker is made at start, and `markLived()` moves its modification time
///   on after two minutes, so a marker left behind whose modification time is
///   under two minutes from its creation is a start that didn't live.
/// - MetricKit's crash diagnostics, when macOS hands them over at a later
///   launch, go into the log as an extra source of the backtrace; the report
///   also carries macOS's own crash report from ~/Library/Logs/DiagnosticReports.
enum Crash {
    struct Record {
        /// The marker's text: the reason first, then the backtrace.
        let text: String
        let at: Date

        var firstLine: String {
            text.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? "?"
        }
    }

    /// One per process, so two instances (the crash window and a new start)
    /// never write into each other's.
    static let pending = Paths.support.appendingPathComponent("crash-\(getpid()).pending")
    static let marker = Paths.support.appendingPathComponent("crash.txt")
    /// The last crash's marker, kept for the report after it was shown.
    static let last = Paths.support.appendingPathComponent("crash.last.txt")
    private static let timesKey = "crashTimes"
    static let loopCount = 3
    static let loopWindow: TimeInterval = 600
    /// How long a start must run to count as one that lived.
    static let lived: TimeInterval = 120
    private static let updateFirstKey = "updateFirstAfterEarlyEnd"

    /// The app's own end of the watchdog's pipe: open as long as the app runs.
    private static var watchdogPipe: FileHandle?

    static var crashedMode: Bool { CommandLine.arguments.contains("--crashed") }

    /// First thing in main(): signal handlers, the exception handler and,
    /// for an ordinary run, the watchdog.
    static func install(watchdog: Bool) {
        try? FileManager.default.createDirectory(at: Paths.support, withIntermediateDirectories: true)
        crash_guard_install(LogFile.shared.fd, pending.path, marker.path)
        NSSetUncaughtExceptionHandler { exception in
            Crash.fatal(exception, where: "uncaught")
        }
        // Before NSApplication exists: AppKit reads it when it starts.
        UserDefaults.standard.register(defaults: ["NSApplicationCrashOnExceptions": true])
        if watchdog { startWatchdog() }
    }

    /// A clean exit: this run's empty marker goes; so do those of runs long gone.
    static func removePending(all: Bool = false) {
        let fm = FileManager.default
        guard all else {
            try? fm.removeItem(at: pending)
            return
        }
        for name in (try? fm.contentsOfDirectory(atPath: Paths.support.path)) ?? []
        where name.hasPrefix("crash-") && name.hasSuffix(".pending") {
            let pid = Int32(name.dropFirst(6).dropLast(8)) ?? 0
            if pid != getpid() && (pid <= 0 || kill(pid, 0) != 0) {
                let url = Paths.support.appendingPathComponent(name)
                // Killed by something no handler sees (SIGKILL, a force quit).
                noteIfEndedEarly(url, what: "run \(pid) ended without a trace")
                try? fm.removeItem(at: url)
            }
        }
    }

    // ---- a start that ended early ---------------------------------------------

    /// Two minutes into a run: its marker's modification time moves on, so
    /// the run counts as one that lived if the marker is ever left behind.
    static func markLived() {
        do {
            try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: pending.path)
        } catch {
            Log.error("crash", "could not mark this start as lived: \(Log.describe(error))")
        }
    }

    /// A marker left behind by a start that ended within two minutes: the
    /// next normal start updates first. Kept in the settings, so it survives
    /// the crash window's own run, which takes the marker.
    private static func noteIfEndedEarly(_ url: URL, what: String) {
        guard let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]),
              let born = values.creationDate, let ended = values.contentModificationDate else { return }
        guard ended.timeIntervalSince(born) < lived else { return }
        Log.error("crash", "\(what) within \(Int(lived)) s of its start: the next start looks for an update first")
        UserDefaults.standard.set(true, forKey: updateFirstKey)
    }

    /// For a normal start: whether to look for an update before anything
    /// else. Taken once.
    static func takeUpdateFirst() -> Bool {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: updateFirstKey) else { return false }
        defaults.removeObject(forKey: updateFirstKey)
        return true
    }

    /// An Objective-C exception about to end the process: its name, reason
    /// and stack go to the log and lead the marker.
    static func fatal(_ exception: NSException, where place: String) {
        let text = "FATAL exception \(place) \(exception.name.rawValue): \(exception.reason ?? "-")\n"
            + exception.callStackSymbols.joined(separator: "\n") + "\n"
        Log.error("crash", text)
        crash_guard_note(text)
        crash_guard_commit()
        // The abort that follows comes through the signal handler too.
    }

    private static func startWatchdog() {
        let bundle = Bundle.main.bundleURL
        var relaunch: [String]
        if bundle.pathExtension == "app" {
            relaunch = ["/usr/bin/open", "-n", bundle.path]
            #if DEBUG
            if let test = Paths.testRoot { relaunch += ["--env", "LOVEAROUND_TEST_DIR=\(test.path)"] }
            #endif
            relaunch += ["--args", "--crashed"]
        } else {
            // `swift run`: the bare executable.
            relaunch = [Bundle.main.executablePath ?? CommandLine.arguments[0], "--crashed"]
        }
        let pipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // `read` returns once our end closes, whichever way the app ended.
        process.arguments = ["-c", #"read -r _; [ -f "$1" ] || exit 0; shift; exec "$@""#, "lovearound-watchdog", marker.path] + relaunch
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            try? pipe.fileHandleForReading.close()
            // Not inherited by anything the app starts later.
            _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
            watchdogPipe = pipe.fileHandleForWriting
            Log.info("crash", "watchdog pid \(process.processIdentifier)")
        } catch {
            Log.error("crash", "watchdog did not start: \(Log.describe(error)); a crash shows at the next launch")
        }
    }

    /// A crash marker left by the run before, taken: moved aside and counted
    /// for the loop guard. Nil when the last run ended cleanly.
    static func takeMarker() -> Record? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: marker.path) else { return nil }
        let text = (try? String(contentsOf: marker, encoding: .utf8)) ?? ""
        let at = (try? marker.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        noteIfEndedEarly(marker, what: "the previous run crashed")
        try? fm.removeItem(at: last)
        if (try? fm.moveItem(at: marker, to: last)) == nil {
            try? fm.removeItem(at: marker)
        }
        var times = recentTimes()
        times.append(at)
        UserDefaults.standard.set(times, forKey: timesKey)
        let record = Record(text: text.isEmpty ? "FATAL (no reason recorded)" : text, at: at)
        Log.error("crash", "the previous run crashed at \(LogFile.stamp(timeval(tv_sec: Int(at.timeIntervalSince1970), tv_usec: 0))): \(record.firstLine)")
        return record
    }

    /// The crash shown last, for a window opened again or a report.
    static func lastRecord() -> Record? {
        guard let text = try? String(contentsOf: last, encoding: .utf8) else { return nil }
        let at = (try? last.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        return Record(text: text, at: at)
    }

    private static func recentTimes(now: Date = Date()) -> [Date] {
        let times = UserDefaults.standard.array(forKey: timesKey) as? [Date] ?? []
        return times.filter { now.timeIntervalSince($0) < loopWindow }
    }

    /// 3 crashes in 10 minutes: no «Запустить снова».
    static var looping: Bool {
        recentTimes().count >= loopCount
    }

    // ---- MetricKit ----------------------------------------------------------

    private static let metrics = Metrics()

    /// Crash diagnostics macOS collected, delivered at a later launch.
    static func subscribeToDiagnostics() {
        MXMetricManager.shared.add(metrics)
    }

    private final class Metrics: NSObject, MXMetricManagerSubscriber {
        func didReceive(_ payloads: [MXDiagnosticPayload]) {
            for payload in payloads {
                for crash in payload.crashDiagnostics ?? [] {
                    let tree = String(data: crash.callStackTree.jsonRepresentation(), encoding: .utf8)?
                        .replacingOccurrences(of: "\n", with: " ") ?? "-"
                    Log.error("metrickit", "crash in \(crash.metaData.applicationBuildVersion): "
                        + "signal \(crash.signal.map { "\($0)" } ?? "-"), exception \(crash.exceptionType.map { "\($0)" } ?? "-"), "
                        + "\(crash.terminationReason ?? "-"); stack \(String(tree.prefix(32 * 1024)))")
                }
                for hang in payload.hangDiagnostics ?? [] {
                    Log.error("metrickit", "hang of \(hang.hangDuration) in \(hang.metaData.applicationBuildVersion)")
                }
                for cpu in payload.cpuExceptionDiagnostics ?? [] {
                    Log.error("metrickit", "CPU exception: \(cpu.totalCPUTime) in \(cpu.totalSampledTime)")
                }
            }
        }
    }

    // ---- a debug-only way to crash ------------------------------------------

    #if DEBUG
    /// `LOVEAROUND_TEST_CRASH=panic|signal|exception` (debug builds only): the
    /// app crashes two seconds after it starts, in a scratch folder (Paths.testRoot).
    static func testIfAsked() {
        guard let kind = ProcessInfo.processInfo.environment["LOVEAROUND_TEST_CRASH"], !crashedMode else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            Log.info("crash", "test crash: \(kind)")
            switch kind {
            case "panic":
                fatalError("LOVEAROUND_TEST_CRASH=panic")
            case "signal":
                UnsafeMutablePointer<Int>(bitPattern: 0x10)!.pointee = 1
            case "exception":
                // From a timer inside NSApplication's run loop: where AppKit
                // would catch and swallow it without NSApplicationCrashOnExceptions.
                Thrower.shared.perform(#selector(Thrower.raise), with: nil, afterDelay: 0)
            default:
                Log.error("crash", "unknown LOVEAROUND_TEST_CRASH=\(kind)")
            }
        }
    }

    private final class Thrower: NSObject {
        static let shared = Thrower()
        @objc func raise() {
            NSException(name: .internalInconsistencyException, reason: "LOVEAROUND_TEST_CRASH=exception", userInfo: nil).raise()
        }
    }
    #endif
}

/// The log was rotated: the signal handlers write to the new file.
func crashGuardLogFD(_ fd: Int32) {
    crash_guard_set_log_fd(fd)
}
