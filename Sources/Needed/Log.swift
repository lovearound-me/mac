import Foundation

/// Where the app keeps its files. The app isn't sandboxed (see
/// Resources/LoveAround.entitlements), so these are the plain user folders.
enum Paths {
    /// ~/Library/Logs/Love Around: Console.app lists it under "Log Reports".
    static let logs: URL = {
        #if DEBUG
        if let test = testRoot { return test.appendingPathComponent("Logs", isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent(Migration.supportFolder, isDirectory: true)
    }()

    /// ~/Library/Application Support/Love Around: the session and the crash marker.
    static let support: URL = {
        #if DEBUG
        if let test = testRoot { return test.appendingPathComponent("Support", isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Migration.supportFolder, isDirectory: true)
    }()

    #if DEBUG
    /// A scratch home for a debug run (`LOVEAROUND_TEST_DIR=…`, and always
    /// with `LOVEAROUND_TEST_CRASH`): its own logs, marker and an empty
    /// session, so a test never touches the real app's files or account.
    static let testRoot: URL? = {
        let env = ProcessInfo.processInfo.environment
        if let dir = env["LOVEAROUND_TEST_DIR"], !dir.isEmpty { return URL(fileURLWithPath: dir, isDirectory: true) }
        if env["LOVEAROUND_TEST_CRASH"] != nil {
            return FileManager.default.temporaryDirectory.appendingPathComponent("lovearound-test", isDirectory: true)
        }
        return nil
    }()
    #endif
}

/// The app's log: ~/Library/Logs/Love Around/log.txt, and the one before it,
/// log.1.txt. Each line is written with one write(2) as it comes (nothing is
/// buffered, so a crash doesn't lose the tail): local time with its offset,
/// pid, thread, area, text.
///
///     2026-12-11 12:01:02.345 +01:00 4711 main api: GET v1/me → 200, 84 ms
///
/// Never in it: tokens, Authorization headers, request or response bodies,
/// invite codes in full (`Log.code`), contact names (`Log.text` says only
/// how long a free text is). Email and uid are: support needs them.
enum Log {
    static func info(_ area: String, _ message: String) {
        LogFile.shared.write(area, message, error: false)
    }

    static func error(_ area: String, _ message: String) {
        LogFile.shared.write(area, message, error: true)
    }

    /// An invite code as far as the log may show it: the first 3 characters.
    static func code(_ code: String) -> String {
        code.isEmpty ? "-" : String(code.prefix(3)) + "…"
    }

    /// A free text the person typed: only its length.
    static func text(_ text: String) -> String {
        "\(text.count) chars"
    }

    /// What went wrong, without anything secret in it: API and auth errors
    /// by their codes, the rest by type and code.
    static func describe(_ error: Error) -> String {
        switch error {
        case let error as APIError:
            switch error {
            case .status(let status, let code): return "HTTP \(status)" + (code.isEmpty ? "" : " \(code)")
            case .limited(let wait): return "HTTP 429" + (wait.map { " retry_after \(Int($0)) s" } ?? "")
            }
        case let error as AuthError:
            switch error {
            case .signedOut: return "signed out"
            case .server(let code): return "auth \(code.components(separatedBy: " ").first ?? code)"
            }
        case let error as URLError:
            return "URLError \(error.code.rawValue)"
        case is DecodingError:
            return "decoding failed: \(error)"
        default:
            let ns = error as NSError
            return "\(ns.domain) \(ns.code)"
        }
    }
}

final class LogFile {
    static let shared = LogFile()
    /// 512 KB, then log.txt becomes log.1.txt: at most about 1 MB in all.
    static let maxSize = 512 * 1024
    /// Files not written to for this long are deleted at start.
    static let keepDays = 14

    let current = Paths.logs.appendingPathComponent("log.txt")
    let older = Paths.logs.appendingPathComponent("log.1.txt")
    private let lock = NSLock()
    private(set) var fd: Int32 = -1
    private var size = 0

    private init() {
        try? FileManager.default.createDirectory(at: Paths.logs, withIntermediateDirectories: true)
        reopen()
    }

    private func reopen() {
        if fd >= 0 { close(fd) }
        fd = open(current.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        var st = stat()
        size = fd >= 0 && fstat(fd, &st) == 0 ? Int(st.st_size) : 0
        crashGuardLogFD(fd)
    }

    func write(_ area: String, _ message: String, error: Bool) {
        let line = Self.stamp() + " \(getpid()) \(Self.thread()) \(area): " + (error ? "ERROR " : "")
            + message.replacingOccurrences(of: "\n", with: "\n    ") + "\n"
        let data = Array(line.utf8)
        lock.lock()
        defer { lock.unlock() }
        if size + data.count > Self.maxSize {
            rotate()
        }
        if fd >= 0 {
            data.withUnsafeBufferPointer { buffer in
                var offset = 0
                while offset < buffer.count {
                    let n = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                    if n <= 0 { break }
                    offset += n
                }
            }
            size += data.count
        }
        #if DEBUG
        FileHandle.standardError.write(Data(line.utf8))
        #endif
    }

    private func rotate() {
        let fm = FileManager.default
        try? fm.removeItem(at: older)
        try? fm.moveItem(at: current, to: older)
        reopen()
    }

    /// At start: log files not written to for 14 days go, with a line saying so.
    func cleanUp() {
        let fm = FileManager.default
        let limit = Date().addingTimeInterval(-Double(Self.keepDays) * 86400)
        let files = (try? fm.contentsOfDirectory(at: Paths.logs, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where file.lastPathComponent.hasPrefix("log") && file.pathExtension == "txt" {
            guard let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified < limit else { continue }
            if file == current {
                // Still the file being written: emptied, not removed.
                lock.lock()
                ftruncate(fd, 0)
                size = 0
                lock.unlock()
                Log.info("log", "emptied \(file.lastPathComponent): last written \(Self.day(modified))")
            } else {
                do {
                    try fm.removeItem(at: file)
                    Log.info("log", "deleted \(file.lastPathComponent): last written \(Self.day(modified))")
                } catch {
                    Log.error("log", "could not delete \(file.lastPathComponent): \(Log.describe(error))")
                }
            }
        }
    }

    private static func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// Local time with milliseconds and the UTC offset, from libc: cheap and thread-safe.
    static func stamp(_ when: timeval? = nil) -> String {
        var tv = when ?? timeval()
        if when == nil { gettimeofday(&tv, nil) }
        var seconds = tv.tv_sec
        var parts = tm()
        localtime_r(&seconds, &parts)
        let offset = parts.tm_gmtoff
        return String(format: "%04d-%02d-%02d %02d:%02d:%02d.%03d %@%02d:%02d",
                      parts.tm_year + 1900, parts.tm_mon + 1, parts.tm_mday,
                      parts.tm_hour, parts.tm_min, parts.tm_sec, Int(tv.tv_usec / 1000),
                      offset < 0 ? "-" : "+", abs(offset) / 3600, abs(offset) % 3600 / 60)
    }

    private static func thread() -> String {
        if Thread.isMainThread { return "main" }
        var id: UInt64 = 0
        pthread_threadid_np(nil, &id)
        return "t\(id)"
    }
}
