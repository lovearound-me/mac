import Foundation

/// The hour between signals to anyone: how long until this account's next
/// one. The server says it on the socket (`limits`) and in its answers to a
/// send, and these come in any order. Counted by a clock that only runs
/// forward, the Mac's sleep included, so setting the time changes nothing
/// while the process lives; saved by the clock on the wall for the next one.
/// Foundation only, so Tests/NeededTests runs anywhere. The iPhone app has its twin.
struct AnyoneWait {
    /// When the next one can go, by `clock`; nil: now, as far as is known.
    private(set) var until: TimeInterval?

    /// When the server last answered a send: a socket opened before that may
    /// still bring older news.
    private var answeredAt: TimeInterval?

    /// When one last went from this Mac.
    private var flewAt: TimeInterval?

    private let defaults: UserDefaults
    private let clock: () -> TimeInterval
    private let wall: () -> Date

    private static let hour: TimeInterval = 3600
    private static let saved = "anyoneSentAt"

    init(defaults: UserDefaults, clock: @escaping () -> TimeInterval = AnyoneWait.now, wall: @escaping () -> Date = { Date() }) {
        self.defaults = defaults
        self.clock = clock
        self.wall = wall
        if let sentAt = defaults.object(forKey: Self.saved) as? Date {
            // Over an hour: the clock was set back since.
            let left = min(sentAt.addingTimeInterval(Self.hour).timeIntervalSince(wall()), Self.hour)
            if left > 0 { until = clock() + left }
        }
    }

    private static let start = ContinuousClock.now

    /// Seconds by the clock that runs on in sleep and that nobody sets.
    static func now() -> TimeInterval {
        let passed = start.duration(to: .now).components
        return Double(passed.seconds) + Double(passed.attoseconds) / 1e18
    }

    /// `anyone_in` of the socket's `limits`. Anything but whole seconds
    /// within the hour is nil: what is known stays.
    static func seconds(in message: String) -> Int? {
        struct Limits: Decodable { let anyone_in: Int }
        guard let limits = try? JSONDecoder().decode(Limits.self, from: Data(message.utf8)),
              (0...Int(hour)).contains(limits.anyone_in) else { return nil }
        return limits.anyone_in
    }

    /// Whole minutes until the next signal to anyone, or nil if it can go now.
    func minutes() -> Int? {
        guard let until else { return nil }
        let left = min(until - clock(), Self.hour)
        return left > 0 ? Int((left / 60).rounded(.up)) : nil
    }

    /// "Улетело" only right after: later in the hour it would be stale. And
    /// only for one sent from this Mac.
    func justSent() -> Bool {
        flewAt.map { clock() - $0 < 120 } ?? false
    }

    /// The socket's `limits`: replaces what was known. Only a socket opened
    /// before the last answer to a send can't shorten the wait: what it says
    /// may have been true before that send.
    mutating func told(_ seconds: Int, openedAt: TimeInterval) {
        let next = clock() + Double(seconds)
        let older = answeredAt.map { openedAt <= $0 } ?? false
        if !older || isLater(next) { set(next) }
    }

    /// 202 to a send begun at `startedAt`: the hour began somewhere between
    /// then and now. If `limits` has already said when, that stays.
    mutating func accepted(startedAt: TimeInterval) {
        answeredAt = clock()
        flewAt = answeredAt
        if isLater(startedAt + Self.hour) { set(clock() + Self.hour) }
    }

    /// 429: one went from elsewhere this hour. Never shortens a wait that
    /// `limits` brought while the answer was on its way. Without a time in
    /// it, a whole hour, unless something better is known.
    mutating func refused(_ retryAfter: TimeInterval?) {
        guard let retryAfter else {
            if minutes() == nil { set(clock() + Self.hour) }
            return
        }
        answeredAt = clock()
        let next = clock() + min(max(retryAfter, 0), Self.hour)
        if isLater(next) { set(next) }
    }

    /// Signed out: the next account has its own hour.
    mutating func clear() {
        answeredAt = nil
        flewAt = nil
        set(nil)
    }

    private func isLater(_ time: TimeInterval) -> Bool {
        until.map { time > $0 } ?? true
    }

    private mutating func set(_ time: TimeInterval?) {
        let left = (time ?? 0) - clock()
        guard let time, left > 0 else {
            until = nil
            defaults.removeObject(forKey: Self.saved)
            return
        }
        until = time
        // Kept as when the last one went, as every version has.
        defaults.set(wall().addingTimeInterval(left - Self.hour), forKey: Self.saved)
    }
}
