import Foundation

/// The kinds of device as every app shows them: the group in «Устройства», the
/// icon and the kind's name, the status line and what a card holds (the
/// server's docs/superpowers/specs/2026-12-10-device-cards-design.md; the web's
/// device-kinds.js and Android's DeviceKinds.kt are the same model).
enum DeviceGroup: CaseIterable {
    case apps, things
}

struct KindInfo {
    let group: DeviceGroup
    /// An SF Symbol.
    let symbol: String
    /// Already in the app's language; product names stay as they are.
    let name: String
}

enum DeviceSection {
    case receive, who, book, does, name, token
}

enum DeviceRemoval {
    /// It comes back by itself: a phone or a computer.
    case hide
    /// Telegram: the bot forgets the chat.
    case unlink
    case disconnect
}

/// What follows «<kind name> · » in a row.
struct StatusLine {
    let text: String
    var ok = false
    var danger = false
}

extension Device {
    private static let phones: Set = ["ios", "android"]
    private static let computers: Set = ["macos", "windows", "linux"]
    private static let watches: Set = ["watch", "watchos", "wearos"]

    var info: KindInfo {
        switch kind ?? "" {
        case "ios": return KindInfo(group: .apps, symbol: "iphone", name: "iPhone")
        case "android": return KindInfo(group: .apps, symbol: "iphone", name: tr("Телефон Android"))
        case "macos": return KindInfo(group: .apps, symbol: "laptopcomputer", name: "Mac")
        case "windows": return KindInfo(group: .apps, symbol: "desktopcomputer", name: "Windows")
        case "linux": return KindInfo(group: .apps, symbol: "desktopcomputer", name: "Linux")
        case "telegram": return KindInfo(group: .apps, symbol: "paperplane", name: "Telegram")
        case "watchos": return KindInfo(group: .things, symbol: "applewatch", name: "Apple Watch")
        case "wearos": return KindInfo(group: .things, symbol: "applewatch", name: tr("Часы Wear OS"))
        case "watch": return KindInfo(group: .things, symbol: "applewatch", name: tr("Часы"))
        case "lamp": return KindInfo(group: .things, symbol: "lightbulb", name: tr("Лампа"))
        case "toy": return KindInfo(group: .things, symbol: "lightbulb", name: tr("Игрушка"))
        case "custom": return KindInfo(group: .things, symbol: "cpu", name: tr("Своя плата"))
        default: return KindInfo(group: .things, symbol: "memorychip", name: tr("Устройство"))
        }
    }

    var isPhone: Bool { Self.phones.contains(kind ?? "") }
    var isComputer: Bool { Self.computers.contains(kind ?? "") }
    var isTelegram: Bool { kind == "telegram" }
    var isWatch: Bool { Self.watches.contains(kind ?? "") }
    var receives: Bool { capabilities.contains("receive") }
    var sends: Bool { capabilities.contains("send") }
    /// Paired by code or set up over Bluetooth: it may do only what it asked for.
    var paired: Bool { requested_capabilities != nil }
    func may(_ capability: String) -> Bool { requested_capabilities?.contains(capability) ?? true }

    /// When a phone's pause ends, if it is still ahead.
    func pausedTill(now: Date = Date()) -> Date? {
        guard let at = paused_until.flatMap(Device.parse), at > now else { return nil }
        return at
    }

    var lastSeen: Date? { last_seen_at.flatMap(Device.parse) }

    private var does: StatusLine {
        StatusLine(text: receives && sends ? tr("принимает и отправляет") : receives ? tr("принимает") : sends ? tr("отправляет") : tr("не принимает"))
    }

    /// `own`: this Mac's own device, whatever else it says.
    func statusLine(own: Bool = false, now: Date = Date()) -> StatusLine {
        if own { return StatusLine(text: tr("это устройство"), ok: true) }
        if isPhone {
            if let till = pausedTill(now: now) { return StatusLine(text: tr("на паузе до {time}", ["time": Device.hhmm(till)])) }
            return does
        }
        if isTelegram {
            return blocked == true ? StatusLine(text: tr("Не принимает: бот заблокирован"), danger: true) : does
        }
        if isWatch { return does }
        if online == true { return StatusLine(text: tr("в сети"), ok: true) }
        if let seen = lastSeen { return StatusLine(text: tr("был в сети {ago}", ["ago": Device.ago(seen, now: now)])) }
        if !isComputer && link == "phone" { return StatusLine(text: tr("через телефон")) }
        return StatusLine(text: tr("ещё не подключался"))
    }

    /// The card's parts, in order.
    var sections: [DeviceSection] {
        if info.group == .apps { return [.receive, .who, .name] }
        var out: [DeviceSection] = []
        if link != "phone" { out.append(.who) }
        if isWatch || (hasAbout && may("send")) { out.append(.book) }
        out += [.does, .name]
        if !paired && !isWatch && link != "phone" { out.append(.token) }
        return out
    }

    var removal: DeviceRemoval {
        if isTelegram { return .unlink }
        return info.group == .apps ? .hide : .disconnect
    }

    /// Apps first, each in the server's order; empty groups left out.
    static func groups(_ devices: [Device]) -> [(DeviceGroup, [Device])] {
        DeviceGroup.allCases.map { group in (group, devices.filter { $0.info.group == group }) }.filter { !$0.1.isEmpty }
    }

    static func parse(_ text: String) -> Date? {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    static func hhmm(_ date: Date) -> String {
        let format = DateFormatter()
        format.locale = Strings.locale
        format.dateFormat = "HH:mm"
        return format.string(from: date)
    }

    /// "5 минут назад", "вчера".
    static func ago(_ date: Date, now: Date = Date()) -> String {
        let ago = RelativeDateTimeFormatter()
        ago.locale = Strings.locale
        ago.dateTimeStyle = .named
        return ago.localizedString(for: min(date, now), relativeTo: now)
    }
}
