import AppKit
import ServiceManagement

/// The report for support: one file, LoveAround-YYYY-MM-DD-HHMM.txt in the
/// temporary folder. A header (version, macOS, arch, locale, the time with
/// its offset, the account's email and uid, the person's text if any, the
/// crash if there was one), then log.1.txt, then log.txt, then macOS's own
/// crash report for a crash. Reports older than a day are deleted at start.
enum Report {
    static let supportBot = URL(string: "https://t.me/LoveAroundHelpBot")!
    static var folder: URL { FileManager.default.temporaryDirectory }

    /// Builds the report now. `note`: what the person wrote; `crash`: the crash it is about.
    static func make(note: String = "", crash: Crash.Record? = nil) -> URL? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        let url = folder.appendingPathComponent("LoveAround-\(formatter.string(from: Date())).txt")

        var text = header(note: note, crash: crash)
        let log = LogFile.shared
        for file in [log.older, log.current] {
            guard let data = FileManager.default.contents(atPath: file.path) else { continue }
            text += "\n==== \(file.lastPathComponent) ====\n"
            text += String(decoding: data, as: UTF8.self)
        }
        if let crash, let system = systemCrashReport(for: crash),
           let data = FileManager.default.contents(atPath: system.path) {
            text += "\n==== macOS crash report \(system.lastPathComponent) ====\n"
            text += String(decoding: data.prefix(512 * 1024), as: UTF8.self)
        }
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            Log.info("report", "made \(url.lastPathComponent), \(text.utf8.count) bytes" + (note.isEmpty ? "" : ", with a note of \(Log.text(note))"))
            return url
        } catch {
            Log.error("report", "could not write \(url.lastPathComponent): \(Log.describe(error))")
            return nil
        }
    }

    private static func header(note: String, crash: Crash.Record?) -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info["CFBundleVersion"] as? String ?? "-"
        let account = Self.account()
        var lines = [
            "Love Around — report for support",
            "App: Love Around \(version) (build \(build)), mac, \(Bundle.main.bundlePath)",
            "macOS: \(System.osVersion) · \(System.model)",
            "Arch: \(System.arch)",
            "Locale: \(Locale.current.identifier), app language \(Strings.shared.lang), preferred \(Locale.preferredLanguages.prefix(4).joined(separator: " "))",
            "Time: \(LogFile.stamp())",
            "Account: " + (account.map { "\($0.email ?? "-") · uid \($0.uid)" } ?? "signed out"),
        ]
        if let device = (UserDefaults.standard.dictionary(forKey: "device") as? [String: String])?["id"] {
            lines.append("Device: \(device)")
        }
        lines.append("Launch at login: \(SMAppService.mainApp.status == .enabled ? "on" : "off (\(SMAppService.mainApp.status.rawValue))")")
        if let crash {
            lines.append("Crash: \(LogFile.stamp(timeval(tv_sec: Int(crash.at.timeIntervalSince1970), tv_usec: 0)))")
            lines.append(crash.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let typed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty {
            lines.append("")
            lines.append("What happened, in the person's words:")
            lines.append(typed)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// uid and email from the stored session; the refresh token is never read out of it.
    private static func account() -> (uid: String, email: String?)? {
        guard let data = FileManager.default.contents(atPath: Paths.support.appendingPathComponent("session.json").path),
              let session = try? JSONDecoder().decode(Session.self, from: data) else { return nil }
        return (session.uid, session.email)
    }

    /// macOS's report of the crash (ReportCrash writes it a few seconds after),
    /// with every thread's backtrace symbolicated as far as it can: the one
    /// naming the crashed pid, else the first one written after the crash.
    private static func systemCrashReport(for crash: Crash.Record) -> URL? {
        let folder = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/DiagnosticReports", isDirectory: true)
        let name = Bundle.main.executableURL?.lastPathComponent ?? "Needed"
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let candidates = files
            .filter { $0.lastPathComponent.hasPrefix(name + "-") && ["ips", "crash"].contains($0.pathExtension) }
            .compactMap { file -> (URL, Date)? in
                guard let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                      modified > crash.at.addingTimeInterval(-2), modified < crash.at.addingTimeInterval(600) else { return nil }
                return (file, modified)
            }
            .sorted { $0.1 < $1.1 }
        if let range = crash.text.range(of: #"pid (\d+)"#, options: .regularExpression),
           let pid = Int(crash.text[range].dropFirst(4)) {
            for (file, _) in candidates {
                guard let head = FileManager.default.contents(atPath: file.path)?.prefix(4096) else { continue }
                let text = String(decoding: head, as: UTF8.self).replacingOccurrences(of: " ", with: "")
                if text.contains("\"pid\":\(pid),") { return file }
            }
        }
        return candidates.first?.0
    }

    /// "48 КБ", in the app's language.
    static func size(of url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if bytes >= 1024 * 1024 {
            return tr("{n} МБ", ["n": String(format: "%.1f", Double(bytes) / 1048576)])
        }
        return tr("{n} КБ", ["n": max(1, (bytes + 1023) / 1024)])
    }

    // ---- what the buttons do ----

    /// On the clipboard as a file, so ⌘V in Telegram or Mail attaches it.
    @discardableResult
    static func copy(_ url: URL) -> Bool {
        let board = NSPasteboard.general
        board.clearContents()
        let done = board.writeObjects([url as NSURL])
        if done {
            Log.info("report", "copied \(url.lastPathComponent) to the clipboard as a file")
        } else {
            Log.error("report", "the clipboard did not take \(url.lastPathComponent)")
        }
        return done
    }

    /// Copies the report and opens @LoveAroundHelpBot in Telegram.
    static func writeToSupport(_ url: URL) -> Bool {
        let copied = copy(url)
        NSWorkspace.shared.open(supportBot)
        Log.info("report", "opened \(supportBot.absoluteString)")
        return copied
    }

    static func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
        Log.info("report", "showed \(url.lastPathComponent) in Finder")
    }

    /// «Открыть папку с логом».
    static func revealLog() {
        reveal(FileManager.default.fileExists(atPath: LogFile.shared.current.path) ? LogFile.shared.current : Paths.logs)
    }

    /// At start: reports older than a day go.
    static func cleanUp() {
        let fm = FileManager.default
        let limit = Date().addingTimeInterval(-86400)
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where file.lastPathComponent.hasPrefix("LoveAround-") && file.pathExtension == "txt" {
            guard let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified < limit else { continue }
            if (try? fm.removeItem(at: file)) != nil {
                Log.info("report", "deleted the old report \(file.lastPathComponent)")
            }
        }
    }
}

/// What the start line and the report say about this Mac.
enum System {
    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let build = sysctl("kern.osversion") ?? "?"
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion) (\(build))"
    }

    static var model: String { sysctl("hw.model") ?? "Mac" }

    static var arch: String {
        #if arch(arm64)
        let process = "arm64"
        #else
        let process = "x86_64"
        #endif
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let rosetta = sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 && translated == 1
        return process + (rosetta ? " (Rosetta)" : "")
    }

    private static func sysctl(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}
