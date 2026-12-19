import AppKit
import ServiceManagement
import SwiftUI

/// The popover's screens. The book and the settings are windows of their own.
enum Route: Equatable {
    case main
    case add(invite: String?)
}

enum PauseLength {
    case hour, untilMorning, untilResumed
}

/// App state behind the menu. Contact colors, the own signal color and all
/// settings stay on this Mac: the server only knows contacts and labels.
@MainActor
final class AppModel: ObservableObject {
    let auth = Auth()
    let api: API
    let stream: Stream
    let overlay = Overlay()

    @Published private(set) var signedIn = false
    @Published private(set) var email: String?
    /// How this session signed in: "apple.com", "google.com" or "password".
    @Published private(set) var provider: String?
    @Published private(set) var myUID: String?
    @Published private(set) var inviteURL: String?
    @Published private(set) var contacts: [Contact] = []
    @Published var route: Route = .main
    /// The contact that was just sent a signal, for "Улетело ♥".
    @Published private(set) var sent: String?
    /// Every message shown goes to the log too (they are the app's own words, never a name).
    @Published var problem: String? {
        didSet { if let problem, problem != oldValue { Log.info("ui", "problem shown: \(problem)") } }
    }
    /// Signing in didn't finish (the box didn't open, the browser's link was
    /// refused, the saved sign-in was turned down): the reason in plain words,
    /// for the sign-in screen's «Вход не завершился» block.
    @Published var signInFailure: String? {
        didSet { if let signInFailure, signInFailure != oldValue { Log.info("ui", "sign-in failure shown: \(signInFailure)") } }
    }
    @Published var waitingForBrowser = false
    /// The stream is connected. A reconnect of a few
    /// seconds (after sleep, a new network, a settings change) does not count.
    @Published private(set) var online = false
    /// No connection for a while (or none since launch): the menu says signals
    /// won't arrive. Not just `!online`, which would flash on every launch.
    @Published private(set) var offline = false
    /// The device just made in Settings → Устройства: its token is shown once,
    /// so it outlives the popover closing.
    @Published var createdDevice: (name: String, token: String)?

    @Published var myColor: Int { didSet { defaults.set(myColor, forKey: "myColor"); logSetting("myColor", myColor, oldValue) } }
    @Published var sound: Bool { didSet { defaults.set(sound, forKey: "sound"); logSetting("sound", sound, oldValue) } }
    @Published var calm: Bool { didSet { defaults.set(calm, forKey: "calm"); logSetting("calm", calm, oldValue) } }
    /// How many emoji float up with a signal; 0 is the glow alone.
    @Published var emojiCount: Int { didSet { defaults.set(emojiCount, forKey: "emojiCount"); logSetting("emojiCount", emojiCount, oldValue) } }
    /// No signals while something is full screen or a display is mirrored.
    @Published var quietWhenPresenting: Bool {
        didSet { defaults.set(quietWhenPresenting, forKey: "quietWhenPresenting"); logSetting("quietWhenPresenting", quietWhenPresenting, oldValue) }
    }
    /// An incoming signal glows at most once per this many seconds, one of `gaps`.
    @Published var minGap: TimeInterval { didSet { defaults.set(minGap, forKey: "minGap"); logSetting("minGap", minGap, oldValue) } }
    /// "Сердечки от кого-нибудь на свете": the stream asks for signals to anyone.
    @Published var acceptAnyone: Bool {
        didSet {
            defaults.set(acceptAnyone, forKey: "acceptAnyone")
            logSetting("acceptAnyone", acceptAnyone, oldValue)
            anyoneChanged()
            if !mirroring && acceptAnyone != oldValue {
                saveToDevice(["accept_anyone": acceptAnyone]) { [weak self] in self?.setMirrored { $0.acceptAnyone = oldValue } }
            }
        }
    }
    /// "Получать сердечки на этом Mac": off, no signal shows here at all and the
    /// stream asks for none to anyone; sending still works.
    @Published var receiveHere: Bool {
        didSet {
            defaults.set(receiveHere, forKey: "receiveHere")
            logSetting("receiveHere", receiveHere, oldValue)
            anyoneChanged()
            onIconChange()
            if !mirroring && receiveHere != oldValue {
                saveToDevice(["capabilities": receiveHere ? ["receive"] : []]) { [weak self] in self?.setMirrored { $0.receiveHere = oldValue } }
            }
        }
    }

    /// A setting changed: its key and new value (none of them is free text).
    private func logSetting<T: Equatable>(_ key: String, _ value: T, _ old: T) {
        guard value != old else { return }
        Log.info("settings", "\(key) = \(value)" + (mirroring ? " (from the server)" : ""))
    }

    // ---- this Mac as a device ----------------------------------------------
    // The app is a device `macos` of the account: «Получать сердечки» and
    // «от кого угодно» live on the server and change from any app; the rest
    // (sound, hearts, calm, the pause) stays on this Mac. Remembered per
    // account as {uid, id}; without one (making it failed) the app is a plain
    // socket with its local switches, as before.

    /// This Mac's device id, for the account signed in.
    var deviceID: String? {
        guard let saved = defaults.dictionary(forKey: "device") as? [String: String],
              let uid = auth.session?.uid, saved["uid"] == uid else { return nil }
        return saved["id"]
    }

    private func remember(device id: String?) {
        if id != deviceID { Log.info("device", "this Mac's device: \(id ?? "none")") }
        if let id, let uid = auth.session?.uid {
            defaults.set(["uid": uid, "id": id], forKey: "device")
        } else {
            defaults.removeObject(forKey: "device")
        }
        stream.device = id
    }

    /// Set while the switches take the server's values: not sent back.
    private var mirroring = false
    /// 409 too_many_devices: not again until the next launch.
    private var deviceRefused = false
    private var makingDevice = false

    private func setMirrored(_ change: (AppModel) -> Void) {
        mirroring = true
        change(self)
        mirroring = false
    }

    /// Makes this Mac's device if there is none yet; true if it was made now.
    @discardableResult
    private func makeDeviceIfNeeded() async -> Bool {
        guard signedIn, deviceID == nil, !deviceRefused, !makingDevice else { return false }
        makingDevice = true
        defer { makingDevice = false }
        do {
            Log.info("device", "making this Mac's device")
            let device = try await api.makeComputer(name: Host.current().localizedName ?? "Mac")
            remember(device: device.id)
            // Once, the local switches: «от кого угодно» always, since a new
            // device reads as off until it is set and the mirror would follow.
            var carry: [String: Any] = ["accept_anyone": acceptAnyone]
            if !receiveHere { carry["capabilities"] = [String]() }
            if let changed = try? await api.changeDevice(device.id, carry) { mirror(changed) }
            return true
        } catch APIError.status(409, let code) {
            Log.error("device", "the server refused this Mac's device (409 \(code)): a plain socket until the next launch")
            deviceRefused = true
        } catch {
            // Plain socket for now; again at the next connect.
            Log.error("device", "making this Mac's device failed: \(Log.describe(error)); a plain socket for now")
        }
        return false
    }

    /// The server's values of this Mac's switches, from its own entry.
    private func mirror(_ devices: [Device]) {
        guard let id = deviceID, let own = devices.first(where: { $0.id == id }) else { return }
        mirror(own)
    }

    func mirror(_ own: Device) {
        guard own.id == deviceID else { return }
        if own.receives != receiveHere || (own.accept_anyone ?? true) != acceptAnyone {
            Log.info("device", "this Mac's switches from the server: receive \(own.receives), anyone \(own.accept_anyone ?? true)")
        }
        setMirrored {
            $0.receiveHere = own.receives
            $0.acceptAnyone = own.accept_anyone ?? true
        }
    }

    /// A switch changed here goes to the device; refused, it is put back.
    private func saveToDevice(_ fields: [String: Any], revert: @escaping () -> Void) {
        guard let id = deviceID else { return }
        Log.info("device", "this Mac's device \(id): saving \(fields.keys.sorted().joined(separator: ", "))")
        Task {
            do {
                mirror(try await api.changeDevice(id, fields))
            } catch let error as APIError where error.status == 429 {
                Log.error("device", "saving to this Mac's device refused: \(Log.describe(error)); put back")
                revert()
                problem = error.localizedDescription
            } catch {
                Log.error("device", "saving to this Mac's device failed: \(Log.describe(error)); put back")
                revert()
                problem = tr("Не получилось сохранить")
            }
        }
    }
    /// "Кружки в меню": each circle with its name under it, not only on hover.
    @Published var circleNames: Bool { didSet { defaults.set(circleNames, forKey: "circleNames"); logSetting("circleNames", circleNames, oldValue) } }

    /// The stream asks for signals to anyone only while this Mac shows them.
    private var takesAnyone: Bool { acceptAnyone && receiveHere }

    private func anyoneChanged() {
        guard stream.anyone != takesAnyone else { return }
        Log.info("stream", "signals to anyone: \(takesAnyone ? "taken" : "not taken")")
        stream.anyone = takesAnyone
        // A device's socket takes what the device says, not `?anyone=`.
        guard stream.device == nil else { return }
        stream.restart()
    }
    /// The hour between signals to anyone.
    @Published private(set) var anyoneWait: AnyoneWait
    @Published private(set) var anyoneSending = false
    private var anyoneSend: Task<Void, Never>?
    /// When each contact was last sent a signal from this Mac, for sorting the list.
    private var lastSent: [String: Date] { didSet { defaults.set(lastSent, forKey: "lastSent") } }
    @Published private(set) var pausedUntil: Date? {
        didSet {
            defaults.set(pausedUntil, forKey: "pausedUntil")
            if pausedUntil != oldValue {
                Log.info("pause", pausedUntil.map { $0 == .distantFuture ? "paused until resumed" : "paused until \(LogFile.stamp(timeval(tv_sec: Int($0.timeIntervalSince1970), tv_usec: 0)))" } ?? "pause ended")
            }
            onIconChange()
        }
    }
    @Published private(set) var launchAtLogin = false {
        didSet { if launchAtLogin != oldValue { Log.info("login", "start at login: \(launchAtLogin ? "on" : "off") (\(SMAppService.mainApp.status.rawValue))") } }
    }

    var onIconChange: () -> Void = {}
    var onReceive: (NSColor) -> Void = { _ in }
    var onShowMenu: () -> Void = {}
    var onOpenSettings: () -> Void = {}
    /// Opens the book, on this contact if one is given.
    var onOpenBook: (String?) -> Void = { _ in }
    var onSignOut: () -> Void = {}

    private let defaults = UserDefaults.standard
    private var sentReset: Task<Void, Never>?
    private var lastShown: Date?
    private var pendingAdd: String?
    private var goingOffline: Task<Void, Never>?
    /// Order changes go to the server one after another, in the order made.
    private var saving: Task<Void, Never>?
    private var reorderSave: Task<Void, Never>?

    init() {
        api = API(auth: auth)
        stream = Stream(auth: auth)
        let defaults = UserDefaults.standard
        myColor = defaults.object(forKey: "myColor") as? Int ?? 1
        sound = defaults.bool(forKey: "sound")
        calm = defaults.bool(forKey: "calm")
        emojiCount = defaults.object(forKey: "emojiCount") as? Int ?? Overlay.defaultEmojiCount
        quietWhenPresenting = defaults.object(forKey: "quietWhenPresenting") as? Bool ?? true
        minGap = Self.gaps[Self.gapIndex(defaults.object(forKey: "minGap") as? TimeInterval ?? 1)]
        acceptAnyone = defaults.object(forKey: "acceptAnyone") as? Bool ?? true
        receiveHere = defaults.object(forKey: "receiveHere") as? Bool ?? true
        circleNames = defaults.object(forKey: "circleNames") as? Bool ?? false
        anyoneWait = AnyoneWait(defaults: defaults)
        defaults.removeObject(forKey: "contactColors") // kept on the server now
        lastSent = defaults.dictionary(forKey: "lastSent") as? [String: Date] ?? [:]
        pausedUntil = defaults.object(forKey: "pausedUntil") as? Date

        stream.anyone = takesAnyone
        stream.onSignal = { [weak self] id in self?.receive(id) }
        stream.onAuthLost = { [weak self] in
            self?.signInFailure = tr("Сохранённый вход больше не действует.")
            self?.signOut(reason: "the saved sign-in was refused")
        }
        stream.onDeviceGone = { [weak self] in
            // Removed from another app: made again, then the socket follows.
            guard let self else { return }
            self.remember(device: nil)
            Task { if await self.makeDeviceIfNeeded() { self.stream.restart() } }
        }
        stream.onOnline = { [weak self] up in self?.connectionChanged(up) }
        stream.onLimits = { [weak self] seconds, openedAt in self?.anyoneWait.told(seconds, openedAt: openedAt) }
        stream.onSync = { [weak self] in
            Task {
                // Not halfway through saving a new order: that would show it half-applied.
                await self?.saving?.value
                await self?.reload()
            }
        }

        // A pause ends by itself.
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                if let self, let until = self.pausedUntil, until <= Date() {
                    Log.info("pause", "the pause ran out")
                    self.pausedUntil = nil
                }
            }
        }

        if !defaults.bool(forKey: "loginItemSetUp") && !Self.harness {
            defaults.set(true, forKey: "loginItemSetUp")
            do {
                try SMAppService.mainApp.register()
                Log.info("login", "first launch: registered to start at login")
            } catch {
                Log.error("login", "first launch: could not register to start at login: \(Log.describe(error))")
            }
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        Log.info("login", "start at login: \(launchAtLogin ? "on" : "off") (\(SMAppService.mainApp.status.rawValue))")
        // Login Items can be changed in System Settings while the app runs.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.readLaunchAtLogin() }
        }
    }

    /// A debug run for screenshots or a live check: never a login item.
    static var harness: Bool {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        return env["LOVEAROUND_SHOT"] != nil || env["LOVEAROUND_TEST_ID_TOKEN"] != nil || env["LOVEAROUND_TEST_CRASH"] != nil || env["LOVEAROUND_TEST_DIR"] != nil
        #else
        return false
        #endif
    }

    func start() {
        guard let session = auth.session else {
            Log.info("account", "signed out")
            return
        }
        Log.info("account", "signed in as \(session.email ?? "-"), uid \(session.uid), device \(deviceID ?? "none")")
        signedIn = true
        email = session.email
        myUID = session.uid
        stream.device = deviceID
        connectionChanged(online)
        // The stream reloads the contacts once it is connected.
        Task {
            await makeDeviceIfNeeded()
            stream.start()
        }
    }

    func reload() async {
        do {
            let me = try await api.me()
            myUID = me.uid
            inviteURL = me.invite_url
            provider = auth.provider
            contacts = try await api.contacts()
            problem = nil
            if deviceID == nil {
                // Making it failed earlier: once more, then the socket is the device's.
                if await makeDeviceIfNeeded() { stream.restart() }
            } else if let devices = try? await api.devices() {
                mirror(devices)
            }
        } catch let error as AuthError where error.endsSession {
            signInFailure = tr("Сохранённый вход больше не действует.")
            signOut(reason: "reload: \(Log.describe(error))")
        } catch let error as APIError where error.status == 401 {
            Log.error("sync", "reload refused: \(Log.describe(error))")
            problem = error.localizedDescription
        } catch {
            Log.error("sync", "reload failed: \(Log.describe(error))")
            problem = tr("Нет связи с сервером. Попробуем ещё раз чуть позже.")
        }
    }

    private func connectionChanged(_ up: Bool) {
        goingOffline?.cancel()
        if up {
            if offline { Log.info("stream", "online again") }
            online = true
            offline = false
        } else {
            goingOffline = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if !Task.isCancelled {
                    if !offline { Log.info("stream", "offline for 5 s: the menu says signals won't arrive") }
                    online = false
                    offline = true
                }
            }
        }
    }

    // ---- signals ------------------------------------------------------------

    func send(_ contact: Contact) {
        sent = contact.id
        lastSent[contact.id] = Date()
        sentReset?.cancel()
        sentReset = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled { sent = nil }
        }
        // The sender sees the glow too, in the contact's color: silent, and even on pause.
        overlay.play(color: NSColor(hex: color(for: contact).color), emoji: Overlay.warm, count: emojiCount, calm: calmEffect)
        Log.info("signal", "sending to contact \(contact.id)")
        Task {
            do {
                try await api.signal(contact.id)
                Log.info("signal", "sent to contact \(contact.id)")
                problem = nil
            } catch let error as AuthError where error.endsSession {
                Log.error("signal", "to contact \(contact.id) not sent: \(Log.describe(error))")
                sent = nil
                signInFailure = tr("Сохранённый вход больше не действует.")
                signOut(reason: "sending: \(Log.describe(error))")
                problem = tr("Нужно войти заново")
            } catch let error as APIError where error.status == 401 {
                Log.error("signal", "to contact \(contact.id) not sent: \(Log.describe(error))")
                sent = nil
                problem = error.localizedDescription
            } catch {
                Log.error("signal", "to contact \(contact.id) not sent: \(Log.describe(error))")
                sent = nil
                problem = tr("Не улетело, проверь интернет")
            }
        }
    }

    /// "Кому-нибудь на свете": one random person online who takes them. The
    /// server spends the hour on the try and accepts it even with nobody
    /// online, so "Улетело" is all the sender ever learns.
    func sendToAnyone() {
        guard anyoneWait.minutes() == nil, !anyoneSending else {
            Log.info("signal", "to anyone: not now (\(anyoneSending ? "sending" : "\(anyoneWait.minutes() ?? 0) min to wait"))")
            return
        }
        anyoneSending = true
        Log.info("signal", "sending to anyone")
        let startedAt = AnyoneWait.now()
        // What `limits` says meanwhile goes into anyoneWait by itself; a
        // failure leaves that as it is. Cancelled: signed out, so the answer
        // is nobody's.
        anyoneSend = Task {
            defer { if !Task.isCancelled { anyoneSending = false } }
            do {
                try await api.signalAnyone()
                Log.info("signal", "sent to anyone")
                guard !Task.isCancelled else { return }
                anyoneWait.accepted(startedAt: startedAt)
                problem = nil
                overlay.play(color: Self.starColor, emoji: Overlay.stars, calm: calmEffect)
            } catch where Task.isCancelled {
                Log.info("signal", "to anyone: signed out before the answer")
            } catch let error as AuthError where error.endsSession {
                Log.error("signal", "to anyone not sent: \(Log.describe(error))")
                signInFailure = tr("Сохранённый вход больше не действует.")
                signOut(reason: "sending to anyone: \(Log.describe(error))")
                problem = tr("Нужно войти заново")
            } catch let error as APIError where error.status == 429 {
                Log.info("signal", "to anyone: already sent this hour (\(Log.describe(error)))")
                // Sent from another device this hour: the server says how long is left.
                if case .limited(let wait) = error { anyoneWait.refused(wait) }
                problem = nil
            } catch let error as APIError where error.status == 401 {
                Log.error("signal", "to anyone not sent: \(Log.describe(error))")
                problem = error.localizedDescription
            } catch {
                Log.error("signal", "to anyone not sent: \(Log.describe(error))")
                problem = tr("Не улетело, проверь интернет")
            }
        }
    }

    static let starColor = NSColor(hex: 0xF2C46B)

    var signalColor: NSColor {
        NSColor(hex: Palette.at(myColor).color)
    }

    /// `id`: the server's event id, for the log.
    private func receive(_ id: String) {
        guard receiveHere else { return Log.info("signal", "received \(id): not shown, this Mac doesn't take hearts") }
        guard !isPaused else { return Log.info("signal", "received \(id): not shown, paused") }
        // Not shown, and not saved for later: a signal is about the moment.
        if quietWhenPresenting && Presenting.now { return Log.info("signal", "received \(id): not shown, something is full screen or mirrored") }
        // The server lets one signal per sender through each second; a rarer
        // glow is this Mac's own choice, and the ones in between are not shown.
        if let lastShown, Date().timeIntervalSince(lastShown) < minGap {
            return Log.info("signal", "received \(id): not shown, the last glow was under \(Int(minGap)) s ago")
        }
        Log.info("signal", "received \(id): shown")
        lastShown = Date()
        playEffect()
    }

    /// The right end of "Смайликов за раз".
    static let maxEmoji = 60

    /// The steps of "Свечение не чаще раза в".
    static let gaps: [TimeInterval] = [1, 5, 15, 30, 60, 300, 900, 3600]

    /// The step nearest to `gap`, so the slider shows what is in effect.
    static func gapIndex(_ gap: TimeInterval) -> Int {
        gaps.indices.min { abs(gaps[$0] - gap) < abs(gaps[$1] - gap) } ?? 0
    }

    static func gapTitle(_ gap: TimeInterval) -> String {
        switch gap {
        case ..<60: return tr("{n} с", ["n": Int(gap)])
        case ..<3600: return tr("{n} мин", ["n": Int(gap / 60)])
        default: return tr("{n} ч", ["n": Int(gap / 3600)])
        }
    }

    /// The incoming-signal effect, also used by "Показать, как это выглядит".
    func playEffect() {
        overlay.play(color: signalColor, emoji: Overlay.warm, count: emojiCount, calm: calmEffect)
        onReceive(signalColor)
        if sound, let purr = NSSound(named: "Purr") {
            purr.volume = 0.35
            purr.play()
        }
    }

    private var calmEffect: Bool {
        calm || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    // ---- pause --------------------------------------------------------------

    var isPaused: Bool {
        guard let pausedUntil else { return false }
        return pausedUntil > Date()
    }

    var pauseText: String {
        guard let pausedUntil, isPaused else { return "" }
        if pausedUntil == .distantFuture { return tr("Пауза, пока не снимешь") }
        let time = pausedUntil.formatted(date: .omitted, time: .shortened)
        return Calendar.current.isDateInToday(pausedUntil) ? tr("Пауза до {time}", ["time": time]) : tr("Пауза до завтра, {time}", ["time": time])
    }

    func pause(_ length: PauseLength) {
        Log.info("pause", "asked: \(length)")
        switch length {
        case .hour:
            pausedUntil = Date().addingTimeInterval(3600)
        case .untilMorning:
            let calendar = Calendar.current
            let today8 = calendar.date(bySettingHour: 8, minute: 0, second: 0, of: Date())!
            pausedUntil = today8 > Date() ? today8 : calendar.date(byAdding: .day, value: 1, to: today8)!
        case .untilResumed:
            pausedUntil = .distantFuture
        }
    }

    func resume() {
        Log.info("pause", "lifted by hand")
        pausedUntil = nil
    }

    // ---- contacts -----------------------------------------------------------

    /// Circles on top of the menu, in the order set by hand.
    var closeContacts: [Contact] {
        contacts.filter(\.isClose)
    }

    // Keep the sent marker under the pointer until the popover reopens.
    @Published private var lastSentAtOpening: [String: Date] = [:]

    func prepareContactList() {
        lastSentAtOpening = lastSent
    }

    /// Everyone else, the most recently signalled first, then by name.
    var otherContacts: [Contact] {
        contacts.filter { !$0.isClose }.sorted { a, b in
            let (ta, tb) = (lastSentAtOpening[a.id] ?? .distantPast, lastSentAtOpening[b.id] ?? .distantPast)
            return ta != tb ? ta > tb : a.label.localizedStandardCompare(b.label) == .orderedAscending
        }
    }

    /// The whole book by name.
    var contactsByName: [Contact] {
        contacts.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    /// "Рядом" holds 12 at most: the server refuses a 13th.
    static let maxClose = 12

    var closeFull: Bool {
        closeContacts.count >= Self.maxClose
    }

    /// New contacts start among the close ones while there is room.
    var newContactIsClose: Bool {
        !closeFull
    }

    /// A contact's color is kept on the contact, so every device shows the same one.
    func color(for contact: Contact) -> PaletteColor {
        Palette.at(contact.color ?? 0)
    }

    /// For a new contact, as the server picks: a color nobody in the book has
    /// yet, at random; any one once all are taken.
    var freeColor: Int {
        let used = Set(contacts.compactMap(\.color))
        let free = Palette.all.indices.filter { !used.contains($0) }
        return (free.isEmpty ? Array(Palette.all.indices) : free).randomElement() ?? 0
    }

    func addContact(code: String, label: String, color: Int, close: Bool) async throws {
        Log.info("contacts", "adding by code \(Log.code(code)): name \(Log.text(label)), color \(color), close \(close)")
        do {
            var contact = try await api.addContact(code: code, label: label, close: close, color: color)
            contact.color = contact.color ?? color
            contacts.append(contact)
            Log.info("contacts", "added \(contact.id)")
        } catch {
            Log.error("contacts", "adding by code \(Log.code(code)) failed: \(Log.describe(error))")
            throw error
        }
    }

    func updateContact(_ contact: Contact, label: String, color: Int, close: Bool) async throws {
        let colorChanged = color != (contact.color ?? 0)
        if label != contact.label || close != contact.isClose || colorChanged {
            var what: [String] = []
            if label != contact.label { what.append("renamed (\(Log.text(label)))") }
            if close != contact.isClose { what.append("close \(close)") }
            if colorChanged { what.append("color \(color)") }
            Log.info("contacts", "\(contact.id): " + what.joined(separator: ", "))
            do {
                try await api.updateContact(contact.id,
                                            label: label != contact.label ? label : nil,
                                            close: close != contact.isClose ? close : nil,
                                            color: colorChanged ? color : nil)
            } catch {
                Log.error("contacts", "\(contact.id): saving failed: \(Log.describe(error))")
                throw error
            }
        }
        if let index = contacts.firstIndex(where: { $0.id == contact.id }) {
            contacts[index].label = label
            contacts[index].close = close
            contacts[index].color = color
        }
    }

    /// Into "Рядом" or out of it: shown at once, saved behind.
    func setClose(_ contact: Contact, _ close: Bool) {
        guard let index = contacts.firstIndex(where: { $0.id == contact.id }) else { return }
        contacts[index].close = close
        Log.info("contacts", "\(contact.id): close \(close)")
        let previous = saving
        saving = Task {
            await previous?.value
            do {
                try await api.updateContact(contact.id, close: close)
            } catch {
                Log.error("contacts", "\(contact.id): close \(close) not saved: \(Log.describe(error))")
                problem = (error as? APIError)?.tooManyClose == true ? error.localizedDescription : tr("Не получилось сохранить")
                await reload()
            }
        }
    }

    func remove(_ contact: Contact) async throws {
        Log.info("contacts", "removing \(contact.id)")
        do {
            try await api.deleteContact(contact.id)
        } catch {
            Log.error("contacts", "removing \(contact.id) failed: \(Log.describe(error))")
            throw error
        }
        contacts.removeAll { $0.id == contact.id }
        lastSent[contact.id] = nil
    }

    /// Puts a close contact in the target's circle, the others shift.
    func move(_ contact: Contact, to target: Contact) {
        var close = closeContacts
        guard contact.id != target.id,
              let from = close.firstIndex(where: { $0.id == contact.id }),
              let to = close.firstIndex(where: { $0.id == target.id }) else { return }
        close.insert(close.remove(at: from), at: to)
        reorderClose(close)
    }

    /// A drag in the book: into "Рядом" at this place among the circles,
    /// or out of it with nil. False when "Рядом" is full: nothing changes.
    @discardableResult
    func place(_ contact: Contact, closeAt index: Int?) -> Bool {
        guard let index else {
            if contact.isClose { setClose(contact, false) }
            return true
        }
        if !contact.isClose {
            guard !closeFull else { return false }
            setClose(contact, true)
        }
        var close = closeContacts.filter { $0.id != contact.id }
        guard let person = contacts.first(where: { $0.id == contact.id }) else { return false }
        close.insert(person, at: min(index, close.count))
        reorderClose(close)
        return true
    }

    /// Shown at once; saved a moment after the last change, so a drag across
    /// several circles is one save.
    private func reorderClose(_ close: [Contact]) {
        // The close ones keep their slots in the whole list, in the new order.
        let slots = contacts.indices.filter { contacts[$0].isClose }
        for (slot, person) in zip(slots, close) {
            contacts[slot] = person
        }
        reorderSave?.cancel()
        reorderSave = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 700_000_000)
            if !Task.isCancelled { savePositions() }
        }
    }

    private func savePositions() {
        let changed = contacts.indices.filter { contacts[$0].position != $0 }
        for index in changed {
            contacts[index].position = index
        }
        let updates = changed.map { (contacts[$0].id, $0) }
        guard !updates.isEmpty else { return }
        Log.info("contacts", "reordered: " + updates.map { "\($0.0)→\($0.1)" }.joined(separator: " "))
        let previous = saving
        saving = Task {
            await previous?.value
            do {
                for (id, position) in updates {
                    try await api.updateContact(id, position: position)
                }
            } catch {
                Log.error("contacts", "the new order not saved: \(Log.describe(error))")
                problem = tr("Не получилось сохранить порядок")
                await reload()
            }
        }
    }

    func copy(_ text: String) {
        Log.info("ui", "a Love ID link copied")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// The code of an invite link on the clipboard, unless it is this user's own.
    var pastedInvite: String? {
        guard let text = NSPasteboard.general.string(forType: .string),
              let code = Self.inviteID(from: text) else { return nil }
        let bare = { (code: String) in code.uppercased().filter { $0 != "-" } }
        if let own = inviteURL.flatMap(Self.inviteID(from:)), bare(own) == bare(code) {
            Log.info("links", "own invite link on the clipboard: ignored")
            return nil
        }
        Log.info("links", "invite link on the clipboard: \(Log.code(code))")
        return code
    }

    /// The code from an invite link (or the bare code), as typed.
    static func inviteID(from text: String) -> String? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for marker in ["/i/", "lovearound://add/", "needed://add/"] {
            if let range = text.range(of: marker, options: .backwards) {
                text = String(text[range.upperBound...])
            }
        }
        // The link ends at a space, a new line or a dot after it in a message:
        // "…/i/GSSV7-A33HN.", "…/i/GSSV7-A33HN\nДобавь меня…".
        text = text.components(separatedBy: CharacterSet(charactersIn: "/?#").union(.whitespacesAndNewlines)).first ?? ""
        text = text.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
        // 10 characters of the server's alphabet, dashes anywhere (`GSSV7-A33HN`).
        // The server never says whether a code is taken, so this is the only
        // check a typo gets: no 0, 1, I, L, O or U.
        let alphabet = Set("23456789ABCDEFGHJKMNPQRSTVWXYZ")
        let code = text.uppercased().filter { $0 != "-" }
        guard code.count == 10, code.allSatisfy(alphabet.contains) else { return nil }
        return text
    }

    // ---- links --------------------------------------------------------------

    /// Downloaded from someone's Love ID page: the page put the link on the
    /// clipboard, so the first launch on this Mac opens «Добавить» with it
    /// (after signing in). Only the first launch looks; nothing leaves the Mac.
    func offerPastedInviteOnFirstLaunch() {
        let defaults = UserDefaults.standard
        let first = !defaults.bool(forKey: "launchedBefore")
        defaults.set(true, forKey: "launchedBefore")
        guard first, !signedIn, let invite = pastedInvite else { return }
        Log.info("links", "first launch: «Добавить» with the invite from the clipboard")
        openAdding(invite)
    }

    private func openAdding(_ invite: String) {
        if signedIn {
            route = .add(invite: invite)
        } else {
            pendingAdd = invite
        }
        onShowMenu()
    }

    /// `via`: how the link came, for the log.
    func handle(url: URL, via: String) {
        // A Love ID link, https://lovearound.me/i/<code>: macOS hands it over
        // when the site lets the app take these (apple-app-site-association).
        if url.scheme == "https", url.host == URL(string: Config.site)?.host, url.path.contains("/i/") {
            let invite = Self.inviteID(from: url.absoluteString)
            Log.info("links", "Love ID link, \(via): \(url.host ?? "")/i/\(invite.map(Log.code) ?? "(not a code)")")
            if let invite { openAdding(invite) }
            return
        }
        guard let scheme = url.scheme, Config.urlSchemes.contains(scheme) else {
            Log.info("links", "ignored a link, \(via): scheme \(url.scheme ?? "-")")
            return
        }
        switch url.host {
        case "add":
            // The whole link, not url.path: its leading "/" would leave inviteID an empty id.
            let invite = Self.inviteID(from: url.absoluteString)
            Log.info("links", "\(scheme)://add, \(via): \(invite.map(Log.code) ?? "(not a code)")")
            guard let invite else { return }
            openAdding(invite)
        case "signin":
            // The browser can hand over the same link twice (the page's own
            // redirect, then its "back" button, or a restored tab): the first
            // one signs in and uses up the state, so a late copy is no news.
            Log.info("signin", "\(scheme)://signin, \(via)")
            if signedIn && !waitingForBrowser {
                Log.info("signin", "already signed in: a late copy of the link, ignored")
                return
            }
            Task {
                do {
                    try await auth.completeSignIn(url)
                    didSignIn()
                } catch {
                    // Unless it's a copy that lost the race to the first one.
                    if !signedIn {
                        Log.error("signin", "failed: \(Log.describe(error))")
                        signInFailure = Self.signInReason(error)
                    } else {
                        Log.info("signin", "a second copy of the link failed after the first signed in: \(Log.describe(error))")
                    }
                }
                waitingForBrowser = false
                onShowMenu()
            }
        default:
            Log.info("links", "\(scheme):// with an unknown host \(url.host ?? "-"), \(via)")
        }
    }

    /// The reason under «Вход не завершился», in plain words.
    static func signInReason(_ error: Error) -> String {
        switch error {
        case AuthError.server(let code) where code.hasPrefix("BAD_CALLBACK"):
            return tr("Браузер вернул ссылку, но приложение её не приняло.")
        case is URLError:
            return tr("Нет связи с интернетом или с сервером входа.")
        default:
            return error.localizedDescription
        }
    }

    // ---- account ------------------------------------------------------------

    /// Apple, Google or email: all on the site's sign-in page, in the browser.
    func signInInBrowser() {
        problem = nil
        signInFailure = nil
        waitingForBrowser = true
        let url = auth.signInURL()
        Log.info("signin", "opening the sign-in page in the browser")
        if !NSWorkspace.shared.open(url) {
            Log.error("signin", "the browser didn't open the sign-in page")
        }
    }

    /// Where the ways to sign in are added and removed: the web app's settings.
    func openSignInMethods() {
        Log.info("account", "opening «Способы входа» in the browser")
        NSWorkspace.shared.open(Config.signInMethods)
    }

    private func didSignIn() {
        Log.info("signin", "done: provider \(auth.provider ?? "-")")
        problem = nil
        signInFailure = nil
        start()
        if let invite = pendingAdd {
            pendingAdd = nil
            route = .add(invite: invite)
        } else {
            route = .main
        }
    }

    /// `dropDevice`: this Mac's device goes too (not after deleting the
    /// account, which took it already). Best effort, before the session goes.
    func signOut(dropDevice: Bool = true, reason: String = "«Выйти»") {
        Log.info("account", "signing out: \(reason)" + (dropDevice ? "" : ", the device went with the account"))
        stream.stop()
        anyoneSend?.cancel()
        anyoneSending = false
        anyoneWait.clear()
        let device = deviceID
        remember(device: nil)
        if dropDevice, let device {
            let auth = auth
            let api = api
            Task {
                // At most a few seconds: the session must not outlive a quit.
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        do {
                            try await api.deleteDevice(device)
                        } catch {
                            Log.error("account", "this Mac's device \(device) not removed at sign-out: \(Log.describe(error))")
                        }
                    }
                    group.addTask { try? await Task.sleep(nanoseconds: 5_000_000_000) }
                    await group.next()
                    group.cancelAll()
                }
                // Signed in again meanwhile: that session stays.
                if !signedIn { auth.signOut() }
            }
        } else {
            auth.signOut()
        }
        goingOffline?.cancel()
        offline = false
        createdDevice = nil
        signedIn = false
        email = nil
        provider = nil
        myUID = nil
        inviteURL = nil
        contacts = []
        route = .main
        onSignOut()
    }

    func deleteAccount() async throws {
        Log.info("account", "deleting the account")
        do {
            try await api.deleteMe()
        } catch {
            Log.error("account", "deleting the account failed: \(Log.describe(error))")
            throw error
        }
        lastSent = [:]
        lastSentAtOpening = [:]
        // Not carried over to an account made here next.
        pausedUntil = nil
        signOut(dropDevice: false, reason: "the account was deleted")
    }

    func setLaunchAtLogin(_ on: Bool) {
        Log.info("login", "start at login switched \(on ? "on" : "off")")
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            Log.error("login", "macOS refused: \(Log.describe(error))")
            problem = tr("macOS не дал поменять автозапуск")
        }
        // Switched off by hand in Login Items: only the person can switch it back on there.
        if on && SMAppService.mainApp.status == .requiresApproval {
            Log.info("login", "needs approval: opening Login Items")
            SMAppService.openSystemSettingsLoginItems()
        }
        readLaunchAtLogin()
    }

    func readLaunchAtLogin() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }
}
