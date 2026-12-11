import Foundation

/// A contact from the server. Its color is not here: colors live on this Mac.
struct Contact: Codable, Identifiable, Equatable {
    /// The server's id for this entry; the person's own id never leaves it.
    let id: String
    var label: String
    var position: Int
    /// Optional: a server older than the field leaves it out.
    var close: Bool?
    /// The person's Love ID link, to pass on to people who know them: the one
    /// it was added by, as typed. Missing only for contacts added before the
    /// server kept it. A wrong code comes back too, so a link never tells
    /// whether its code belongs to anyone.
    var invite_url: String?
    /// The owner's color for them, an index into `Palette`, kept on the server so
    /// every device shows the same one. Optional: a server older than the field
    /// leaves it out.
    var color: Int?

    /// A close person: a circle on top of the menu, first on a board.
    var isClose: Bool { close ?? false }
}

/// One of the places the user's hearts go: a phone, a watch, a computer,
/// Telegram, a toy, a lamp, a board. Everything but id, name and capabilities
/// is optional: a kind leaves out what it doesn't use, an older server all of it.
struct Device: Decodable, Identifiable, Equatable {
    let id: String
    var name: String
    var capabilities: [String]
    var last_seen_at: String?
    var kind: String?
    var online: Bool?
    /// The most it may do; absent for a board made in an app.
    var requested_capabilities: [String]?
    var accept_anyone: Bool?
    var quiet_hours: QuietHours?
    var book: Book?
    /// A phone's pause, set only on the phone.
    var paused_until: String?
    /// Telegram: the person blocked the bot.
    var blocked: Bool?
    /// "server" or "phone" (a Bluetooth toy the owner's phone talks for).
    var link: String?
    /// It said what it is made of; the rest of `about` is the phones' business.
    var hasAbout = false

    struct QuietHours: Codable, Equatable {
        var from: String
        var to: String
        var tz: String?
    }

    /// Whom it sees from the book.
    enum Book: Equatable {
        case all, close
        /// Picked one by one on a phone: shown, not changed here.
        case chosen
    }

    private enum Keys: String, CodingKey {
        case id, name, capabilities, last_seen_at, kind, online, requested_capabilities, accept_anyone,
             quiet_hours, book, paused_until, blocked, link, about
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        capabilities = (try? c.decodeIfPresent([String].self, forKey: .capabilities)) ?? []
        last_seen_at = try? c.decodeIfPresent(String.self, forKey: .last_seen_at)
        kind = try? c.decodeIfPresent(String.self, forKey: .kind)
        online = try? c.decodeIfPresent(Bool.self, forKey: .online)
        requested_capabilities = try? c.decodeIfPresent([String].self, forKey: .requested_capabilities)
        accept_anyone = try? c.decodeIfPresent(Bool.self, forKey: .accept_anyone)
        quiet_hours = try? c.decodeIfPresent(QuietHours.self, forKey: .quiet_hours)
        if (try? c.decodeIfPresent([String].self, forKey: .book)) != nil {
            book = .chosen
        } else {
            switch try? c.decodeIfPresent(String.self, forKey: .book) {
            case "close": book = .close
            case "all": book = .all
            default: book = nil
            }
        }
        paused_until = try? c.decodeIfPresent(String.self, forKey: .paused_until)
        blocked = try? c.decodeIfPresent(Bool.self, forKey: .blocked)
        link = try? c.decodeIfPresent(String.self, forKey: .link)
        hasAbout = c.contains(.about) && !((try? c.decodeNil(forKey: .about)) ?? true)
    }
}

struct Me: Codable {
    let uid: String
    let invite_url: String
}

enum APIError: LocalizedError {
    case status(Int, String)
    /// 429, with the server's `retry_after` in seconds when it said.
    case limited(TimeInterval?)

    /// A 13th close person: "Рядом" holds 12.
    var tooManyClose: Bool {
        if case .status(409, "too_many_close") = self { return true }
        return false
    }

    var status: Int {
        if case .status(let code, _) = self { return code }
        if case .limited = self { return 429 }
        return 0
    }

    var errorDescription: String? {
        if case .status(400, "own_code") = self { return tr("Это твоя собственная ссылка") }
        if case .status(400, "code") = self { return tr("Не похоже на ссылку-приглашение") }
        if case .status(409, "book_full") = self { return tr("В списке уже 200 человек") }
        if case .status(409, "no_token") = self { return tr("Подключи заново по коду") }
        if case .status(409, "too_many_devices") = self { return tr("Устройств уже много, отключи лишние") }
        if tooManyClose { return tr("Рядом уже 12 человек: сначала убери кого-нибудь.") }
        if case .limited(let wait) = self { return APIError.limitText(wait) }
        switch status {
        case 401: return tr("Сервер не принял вход, попробуй чуть позже")
        case 404: return tr("Не нашли")
        case 409: return tr("Уже есть в списке")
        case 429: return APIError.limitText(nil)
        default: return tr("Сервер не ответил, попробуй ещё раз")
        }
    }

    /// By how long the server asks to wait; unknown is the longest.
    static func limitText(_ wait: TimeInterval?) -> String {
        guard let wait else { return tr("Слишком много попыток, попробуй через час") }
        if wait <= 90 { return tr("Слишком много попыток, попробуй через минуту") }
        if wait <= 20 * 60 { return tr("Слишком много попыток, попробуй через несколько минут") }
        return tr("Слишком много попыток, попробуй через час")
    }
}

/// needed-server REST API; see docs/schema.md.
@MainActor
final class API {
    private let auth: Auth

    init(auth: Auth) {
        self.auth = auth
    }

    func me() async throws -> Me {
        try decode(Me.self, try await request("GET", "v1/me"))
    }

    func contacts() async throws -> [Contact] {
        struct List: Codable { let contacts: [Contact] }
        return try decode(List.self, try await request("GET", "v1/contacts")).contacts
    }

    /// Always answers the same whether or not the code belongs to anyone.
    func addContact(code: String, label: String, close: Bool, color: Int) async throws -> Contact {
        try decode(Contact.self, try await request("POST", "v1/contacts", body: ["code": code, "label": label, "close": close, "color": color]))
    }

    func updateContact(_ id: String, label: String? = nil, position: Int? = nil, close: Bool? = nil, color: Int? = nil) async throws {
        var body: [String: Any] = [:]
        if let label { body["label"] = label }
        if let position { body["position"] = position }
        if let close { body["close"] = close }
        if let color { body["color"] = color }
        _ = try await request("PATCH", "v1/contacts/\(id)", body: body)
    }

    func deleteContact(_ id: String) async throws {
        _ = try await request("DELETE", "v1/contacts/\(id)")
    }

    func signal(_ contactID: String) async throws {
        _ = try await request("POST", "v1/events", body: ["type": "signal", "to": ["contact": contactID]])
    }

    /// 202 even with nobody online to take it; 429 if one already went this hour.
    func signalAnyone() async throws {
        _ = try await request("POST", "v1/events", body: ["type": "signal", "to": ["anyone": true]])
    }

    func devices() async throws -> [Device] {
        struct List: Decodable { let devices: [Device] }
        return try decode(List.self, try await request("GET", "v1/devices")).devices
    }

    /// The token comes back only here, once.
    func addDevice(name: String, capabilities: [String]) async throws -> (Device, String) {
        struct Created: Decodable { let device: Device; let token: String }
        let body: [String: Any] = ["name": name, "kind": "custom", "capabilities": capabilities]
        let created = try decode(Created.self, try await request("POST", "v1/devices", body: body))
        return (created.device, created.token)
    }

    /// `fields`: name, capabilities, accept_anyone, quiet_hours (NSNull for none),
    /// tz, book. The answer is the device as it is now.
    func changeDevice(_ id: String, _ fields: [String: Any]) async throws -> Device {
        try decode(Device.self, try await request("PATCH", "v1/devices/\(id)", body: fields))
    }

    /// A board's new token, shown once; the old one stops working at once.
    func newDeviceToken(_ id: String) async throws -> String {
        struct Token: Codable { let token: String }
        return try decode(Token.self, try await request("POST", "v1/devices/\(id)/token")).token
    }

    /// This computer as a device (`macos`): 201 with the device, no token.
    func makeComputer(name: String) async throws -> Device {
        let body: [String: Any] = ["kind": "macos", "name": name, "capabilities": ["receive"]]
        let data = try await request("POST", "v1/devices", body: body)
        struct Wrapped: Decodable { let device: Device }
        if let wrapped = try? JSONDecoder().decode(Wrapped.self, from: data) { return wrapped.device }
        return try decode(Device.self, data)
    }

    func deleteDevice(_ id: String) async throws {
        _ = try await request("DELETE", "v1/devices/\(id)")
    }

    func deleteMe() async throws {
        _ = try await request("DELETE", "v1/me")
    }

    /// Every call leaves one line: method, path, status, the error's code, time taken. Never the body.
    private func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> Data {
        let started = Date()
        let ms = { Int(Date().timeIntervalSince(started) * 1000) }
        do {
            let (data, status) = try await send(method, path, body: body)
            Log.info("api", "\(method) \(path) → \(status), \(ms()) ms")
            return data
        } catch {
            Log.error("api", "\(method) \(path) → \(Log.describe(error)), \(ms()) ms")
            throw error
        }
    }

    private func send(_ method: String, _ path: String, body: [String: Any]?) async throws -> (Data, Int) {
        for attempt in 0..<2 {
            var req = URLRequest(url: Config.apiBase.appendingPathComponent(path))
            req.httpMethod = method
            let token = try await auth.token(forceRefresh: attempt > 0)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue(Config.client, forHTTPHeaderField: "X-Client")
            if let body {
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            // Once more with a fresh token. Refused again, it stays a 401 and
            // the session is kept: Firebase has just renewed it, so the fault
            // is on the server's side, and signing out would not mend it.
            if status == 401 && attempt == 0 {
                Log.info("api", "\(method) \(path) → 401: once more with a fresh token")
                continue
            }
            guard (200..<300).contains(status) else {
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                if status == 429 {
                    // The body first: the header may be dropped on the way.
                    let header = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                    throw APIError.limited((json?["retry_after"] as? NSNumber)?.doubleValue ?? header)
                }
                // `code` is for programs; `error` is the same in words and may change.
                throw APIError.status(status, json?["code"] as? String ?? json?["error"] as? String ?? "")
            }
            return (data, status)
        }
        throw APIError.status(401, "unauthorized")
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            Log.error("api", "the answer didn't decode as \(T.self): \(Log.describe(error))")
            throw error
        }
    }
}
