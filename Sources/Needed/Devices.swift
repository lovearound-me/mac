import AppKit
import ServiceManagement
import SwiftUI

/// Settings → Устройства: every place the hearts go (phones, computers,
/// Telegram, watches, lamps, boards), in two groups. A row opens its card in
/// the same tab, with «‹ Устройства» back; DeviceKinds.swift says what each
/// kind shows. Making a board's token lives behind «+ Подключить свою плату».
struct DevicesView: View {
    @EnvironmentObject var model: AppModel
    @State private var devices: [Device]?
    @State private var failed = false
    /// The id of the device whose card is shown.
    @State private var opened: String?
    @State private var adding = false
    @State private var name = ""
    @State private var receive = true
    @State private var send = true
    @State private var busy = false
    @State private var error: String?
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // The token of the device just made: shown once, never again.
            if let created = model.createdDevice {
                tokenCard(created)
            } else if let id = opened, let device = devices?.first(where: { $0.id == id }) {
                DeviceCard(device: device, own: device.id == ownID, back: { opened = nil }, changed: replace, removed: { gone in
                    devices?.removeAll { $0.id == gone }
                    opened = nil
                })
                .id(device.id)
            } else {
                list
            }
        }
        .task { await load() }
    }

    // ---- the list ----

    @ViewBuilder private var list: some View {
        Text(tr("Всё, куда приходят твои сердечки: приложения, часы, лампы и Telegram.") + " " + tr("Нажми на устройство, чтобы настроить его."))
            .font(.system(size: 12.5))
            .foregroundColor(.muted)
            .fixedSize(horizontal: false, vertical: true)

        if failed {
            Text(tr("Не получилось загрузить устройства")).font(.system(size: 12)).foregroundColor(.danger)
        }
        if let devices {
            if devices.isEmpty {
                Note(tr("Пока ни одного."))
            }
            ForEach(Device.groups(devices), id: \.0) { group, members in
                VStack(alignment: .leading, spacing: 6) {
                    Caption(group == .apps ? tr("Приложения") : tr("Часы, лампы, платы"))
                    VStack(spacing: 0) {
                        ForEach(Array(members.enumerated()), id: \.1.id) { index, device in
                            if index > 0 { Divider().padding(.leading, 46) }
                            row(device)
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.field))
                    if group == .apps {
                        Note(tr("Входят под твоим аккаунтом, токена у них нет."))
                    }
                }
            }
        }

        if adding {
            addForm
        } else {
            Button(tr("+ Подключить свою плату")) { adding = true }
                .buttonStyle(.plain)
                .font(.system(size: 13.5))
                .foregroundColor(.link)
                .frame(height: 28)
                .padding(.horizontal, 4)
        }

        if let error {
            Text(error).font(.system(size: 12)).foregroundColor(.danger)
        }

        LinkRow(symbol: "book", title: tr("Как подключить свою плату")) {
            NSWorkspace.shared.open(URL(string: "\(Config.site)/docs")!)
        }
    }

    private func row(_ device: Device) -> some View {
        let line = device.statusLine(own: device.id == ownID)
        return Button {
            error = nil
            opened = device.id
        } label: {
            HStack(spacing: 10) {
                Image(systemName: device.info.symbol)
                    .font(.system(size: 15))
                    .foregroundColor(.heartDeep)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name).font(.system(size: 13.5, weight: .medium)).lineLimit(1)
                    (Text(device.info.name + " · ")
                        + Text(line.ok ? "● " + line.text : line.text).foregroundColor(line.ok ? .ok : line.danger ? .danger : .faint))
                        .font(.system(size: 11.5))
                        .foregroundColor(line.danger ? .danger : .faint)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundColor(.faint)
            }
            .padding(.horizontal, 10)
            .frame(height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var addForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Note(tr("Игрушка, лампа или своя плата, которая светится, когда о тебе думают, или отправляет сердечко по кнопке."))
            Field(title: tr("Название")) {
                TextField(tr("Например, Котик на полке"), text: $name)
            }
            VStack(spacing: 0) {
                SwitchRow(title: tr("Принимает сердечки"), isOn: $receive)
                SwitchRow(title: tr("Отправляет сердечки"), isOn: $send)
            }
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.field))
            HStack(spacing: 8) {
                Button(busy ? tr("Подключаем…") : tr("Подключить устройство"), action: add)
                    .buttonStyle(PrimaryButton())
                    .disabled(busy || !(1...64).contains(trimmedName.count) || !(receive || send))
                Button(tr("Отмена")) { adding = false }
                    .buttonStyle(SecondaryButton())
                    .frame(width: 110)
            }
        }
    }

    private func tokenCard(_ created: (name: String, token: String)) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(tr("«{name}» подключено", ["name": created.name]), systemImage: "checkmark").foregroundColor(.ok)
            Text(created.token)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.input))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.hairline))
            Text(tr("Это токен устройства. Мы покажем его только сейчас: скопируй и вставь в прошивку. С ним можно отправлять сердечки от твоего имени, так что никому не показывай."))
                .font(.system(size: 11.5))
                .foregroundColor(.faint)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(copied == created.token ? tr("Скопировано") : tr("Скопировать токен")) { copy(created.token) }
                    .buttonStyle(PrimaryButton())
                Button(tr("Готово")) { model.createdDevice = nil }
                    .buttonStyle(SecondaryButton())
            }
        }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespaces)
    }

    /// This Mac's own device: «это устройство», and no removal in its card.
    private var ownID: String? {
        #if DEBUG
        if let own = ProcessInfo.processInfo.environment["LOVEAROUND_DEVICES_OWN"] { return own }
        #endif
        return model.deviceID
    }

    private func replace(_ device: Device) {
        // This Mac's switches follow a change made in its own card.
        model.mirror(device)
        guard let index = devices?.firstIndex(where: { $0.id == device.id }) else { return }
        devices?[index] = device
    }

    private func load() async {
        #if DEBUG
        // Screenshots: a list of every kind from a file, without the server.
        if let path = ProcessInfo.processInfo.environment["LOVEAROUND_DEVICES_FIXTURE"],
           let data = FileManager.default.contents(atPath: path) {
            struct List: Decodable { let devices: [Device] }
            devices = (try? JSONDecoder().decode(List.self, from: data))?.devices
            opened = ProcessInfo.processInfo.environment["LOVEAROUND_DEVICES_OPEN"]
            return
        }
        #endif
        do {
            devices = try await model.api.devices()
            failed = false
            Log.info("devices", "\(devices?.count ?? 0) devices: " + (devices ?? []).map { "\($0.id) \($0.kind ?? "-")" }.joined(separator: ", "))
        } catch {
            Log.error("devices", "list not loaded: \(Log.describe(error))")
            // A 503 or no network: the list stays as it was, never a sign-out.
            failed = devices == nil
        }
    }

    private func add() {
        busy = true
        error = nil
        let capabilities = [receive ? "receive" : nil, send ? "send" : nil].compactMap { $0 }
        Log.info("devices", "connecting a board: name \(Log.text(trimmedName)), \(capabilities.joined(separator: "+"))")
        Task {
            do {
                let (device, token) = try await model.api.addDevice(name: trimmedName, capabilities: capabilities)
                Log.info("devices", "board \(device.id) connected; its token shown once")
                devices = (devices ?? []) + [device]
                model.createdDevice = (device.name, token)
                name = ""
                adding = false
            } catch APIError.status(409, _) {
                Log.error("devices", "board refused: too many devices")
                error = tr("Устройств уже много, отключи лишние")
            } catch {
                Log.error("devices", "board not connected: \(Log.describe(error))")
                self.error = tr("Не получилось, попробуй ещё раз")
            }
            busy = false
        }
    }

    /// A token is a password for the board: not to other Macs through
    /// Universal Clipboard, and marked so clipboard managers don't keep it.
    private func copy(_ text: String) {
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        board.setString(text, forType: .string)
        board.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        Log.info("devices", "a device token copied (this Mac only, concealed)")
        copied = text
    }
}

/// One device's card: only what its kind can do, each change a PATCH whose
/// answer replaces the device.
private struct DeviceCard: View {
    @EnvironmentObject var model: AppModel
    let device: Device
    /// This Mac: it would come straight back, so there is no removal.
    let own: Bool
    let back: () -> Void
    let changed: (Device) -> Void
    let removed: (String) -> Void

    @State private var name = ""
    @FocusState private var naming: Bool
    @State private var error: String?
    @State private var confirmRemove = false
    @State private var removing = false
    @State private var tokenAsked = false
    /// The quiet hours being typed, sent once the typing stops.
    @State private var quietDraft: Device.QuietHours?
    @State private var quietSend: Task<Void, Never>?

    private static let localZone = TimeZone.current.identifier

    var body: some View {
        let parts = device.sections
        VStack(alignment: .leading, spacing: 14) {
            Button(action: back) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold))
                    Text(tr("Устройства"))
                }
                .font(.system(size: 13.5))
                .foregroundColor(.link)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            header

            if let till = device.pausedTill() {
                Text(tr("На паузе до {time} · снять можно на нём", ["time": Device.hhmm(till)]))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.heartDeep)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.heartSoft))
            }
            if device.isTelegram && device.blocked == true {
                Text(tr("Бот заблокирован, поэтому сердечки не приходят. Разблокируй его в Telegram и включи «Получать сердечки»."))
                    .font(.system(size: 12))
                    .foregroundColor(.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.dangerSoft))
            }

            VStack(alignment: .leading, spacing: 6) {
                VStack(spacing: 0) {
                    switches(parts)
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.field))
                if let sub = subline { Note(sub + ".") }
                if let footer = footer(parts) { Note(footer) }
            }

            Field(title: tr("Название")) {
                TextField(tr("Название"), text: $name)
                    .focused($naming)
                    .onSubmit(rename)
            }
            .onChange(of: naming) { focused in if !focused { rename() } }

            if parts.contains(.token) {
                tokenPart
            }

            if let error {
                Text(error).font(.system(size: 12)).foregroundColor(.danger)
            }

            if !own {
                removal
            }
        }
        .onAppear { name = device.name }
    }

    private var removal: some View {
            VStack(alignment: .leading, spacing: 6) {
                if confirmRemove {
                    HStack(spacing: 8) {
                        Button(tr("Нет")) { confirmRemove = false }.buttonStyle(SmallButton())
                        Button(removalWord, action: remove)
                            .buttonStyle(SmallButton())
                            .foregroundColor(.danger)
                            .disabled(removing)
                    }
                } else {
                    Button(removalWord) { confirmRemove = true }
                        .buttonStyle(.plain)
                        .font(.system(size: 13.5))
                        .foregroundColor(.danger)
                        .frame(height: 28)
                }
                if let note = removalNote { Note(note) }
            }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: device.info.symbol)
                .font(.system(size: 20))
                .foregroundColor(.heartDeep)
                .frame(width: 46, height: 46)
                .background(Circle().fill(Color.heartSoft))
            VStack(alignment: .leading, spacing: 3) {
                Text(device.name).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                cardStatus
            }
        }
    }

    @ViewBuilder private var cardStatus: some View {
        let kind = device.info.name
        Group {
            if device.isTelegram {
                Text(tr("Чат с ботом Love Around"))
            } else if device.isPhone {
                Text(device.lastSeen.map { kind + " · " + tr("приложение открывали {ago}", ["ago": Device.ago($0)]) } ?? kind)
            } else if device.isWatch {
                Text(kind + " · " + tr("сердечки приходят уведомлением"))
            } else {
                let line = device.statusLine(own: own)
                Text(kind + " · ") + Text(line.ok ? "● " + line.text : line.text).foregroundColor(line.ok ? .ok : .faint)
            }
        }
        .font(.system(size: 12))
        .foregroundColor(.faint)
        .lineLimit(1)
    }

    @ViewBuilder private func switches(_ parts: [DeviceSection]) -> some View {
        if parts.contains(.receive) {
            SwitchRow(title: tr("Получать сердечки"), isOn: binding(device.receives) { on in
                change(["capabilities": on ? ["receive"] : []])
            })
        }
        if parts.contains(.does) {
            divider(parts.contains(.receive))
            SwitchRow(title: tr("Принимает сердечки"), isOn: binding(device.receives) { on in setCapability("receive", on) })
                .disabled(!device.may("receive"))
            Divider().padding(.leading, 12)
            SwitchRow(title: tr("Отправляет сердечки"), isOn: binding(device.sends) { on in setCapability("send", on) })
                .disabled(!device.may("send"))
        }
        if parts.contains(.who) {
            divider(parts.contains(.receive) || parts.contains(.does))
            SwitchRow(title: tr("Кому-нибудь на свете"), isOn: binding(device.accept_anyone ?? false) { on in
                change(["accept_anyone": on])
            })
            Divider().padding(.leading, 12)
            SwitchRow(title: tr("Тихие часы"), isOn: binding(device.quiet_hours != nil) { on in
                quietSend?.cancel()
                quietDraft = nil
                change(["quiet_hours": on ? ["from": "23:00", "to": "08:00", "tz": Self.localZone] as [String: Any] : NSNull()])
            })
            if let quiet = quietDraft ?? device.quiet_hours {
                HStack(spacing: 8) {
                    Text(tr("с")).font(.system(size: 13.5))
                    timePicker(quiet.from) { from in setQuiet(Device.QuietHours(from: from, to: quiet.to, tz: quiet.tz)) }
                    Text(tr("до")).font(.system(size: 13.5))
                    timePicker(quiet.to) { to in setQuiet(Device.QuietHours(from: quiet.from, to: to, tz: quiet.tz)) }
                    Spacer(minLength: 4)
                    if let tz = quiet.tz, tz != Self.localZone {
                        Text(tz).font(.system(size: 11.5)).foregroundColor(.faint).lineLimit(1)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 40)
            }
        }
        if parts.contains(.book) {
            Divider().padding(.leading, 12)
            HStack {
                Text(tr("Кто в списке")).font(.system(size: 13.5))
                Spacer()
                Picker(tr("Кто в списке"), selection: Binding(
                    get: { device.book ?? .all },
                    set: { book in
                        guard book != .chosen, book != (device.book ?? .all) else { return }
                        change(["book": book == .close ? "close" : "all"])
                    })) {
                    Text(tr("все из книги")).tag(Device.Book.all)
                    Text(tr("близкие")).tag(Device.Book.close)
                    if device.book == .chosen {
                        Text(tr("выбранные на телефоне")).tag(Device.Book.chosen)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
        }
    }

    @ViewBuilder private func divider(_ shown: Bool) -> some View {
        if shown { Divider().padding(.leading, 12) }
    }

    private var tokenPart: some View {
        VStack(alignment: .leading, spacing: 6) {
            if tokenAsked {
                Text(tr("Старый перестанет работать сразу, и «{name}» отключится, пока ты не вставишь новый в прошивку.", ["name": device.name]))
                    .font(.system(size: 12.5))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(tr("Отмена")) { tokenAsked = false }.buttonStyle(SmallButton())
                    Button(tr("Выпустить"), action: newToken).buttonStyle(SmallButton()).foregroundColor(.danger)
                }
            } else {
                LinkRow(symbol: "key", title: tr("Выпустить новый токен")) { tokenAsked = true }
            }
            Note(tr("Токен показывают один раз. Потерялся — выпусти новый: старый перестанет работать сразу, и новый надо будет вставить в прошивку."))
        }
    }

    // ---- words by kind ----

    private var subline: String? {
        device.isTelegram ? tr("Сообщением от бота")
            : device.isComputer ? tr("По краям экрана этого компьютера")
            : device.isPhone ? tr("Уведомлением на этот телефон") : nil
    }

    private func footer(_ parts: [DeviceSection]) -> String? {
        if device.isTelegram { return tr("В боте видна вся книга. Telegram у аккаунта один.") }
        if device.isComputer {
            return tr("Это общее с другими твоими приложениями: поменяешь здесь — поменяется и на телефоне. Звук, число сердечек, спокойный режим и язык — только на этом компьютере.")
        }
        if device.isPhone { return tr("На телефоне видна вся книга. Звук и вибрация — в настройках самого телефона.") }
        return parts.contains(.who) ? tr("Сердечки от людей из книги приходят всегда, кроме тихих часов.") : nil
    }

    private var removalWord: String {
        switch device.removal {
        case .hide: return tr("Убрать из списка")
        case .unlink: return tr("Отвязать Telegram")
        case .disconnect: return tr("Отключить")
        }
    }

    private var removalNote: String? {
        switch device.removal {
        case .unlink: return tr("Бот забудет этот чат. Привязать снова можно в самом боте.")
        case .disconnect:
            if device.isWatch { return tr("Вернуть их можно по коду с экрана часов.") }
            return device.paired ? tr("Вернуть его можно по коду с экрана устройства.") : nil
        case .hide:
            return device.isComputer
                ? tr("Пока на нём открыто приложение, он вернётся. Чтобы сердечки сюда не приходили, выключи «Получать сердечки».")
                : tr("Он вернётся, когда на нём снова откроют приложение. Чтобы сердечки туда не приходили, выключи «Получать сердечки».")
        }
    }

    // ---- changes ----

    private func binding(_ value: Bool, _ set: @escaping (Bool) -> Void) -> Binding<Bool> {
        Binding(get: { value }, set: { on in if on != value { set(on) } })
    }

    private func setCapability(_ capability: String, _ on: Bool) {
        let has = ["receive": device.receives, "send": device.sends]
        change(["capabilities": ["receive", "send"].filter { $0 == capability ? on : has[$0] ?? false }])
    }

    private func timePicker(_ value: String, _ set: @escaping (String) -> Void) -> some View {
        DatePicker("", selection: Binding(
            get: { Self.date(value) },
            set: { set(Self.text($0)) }), displayedComponents: .hourAndMinute)
            .labelsHidden()
            .datePickerStyle(.field)
            .environment(\.locale, Locale(identifier: "en_GB"))
            .fixedSize()
    }

    /// Typed digit by digit, so it goes once the typing stops.
    private func setQuiet(_ quiet: Device.QuietHours) {
        var quiet = quiet
        quiet.tz = quiet.tz ?? Self.localZone
        quietDraft = quiet
        quietSend?.cancel()
        quietSend = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            await change(["quiet_hours": ["from": quiet.from, "to": quiet.to, "tz": quiet.tz ?? Self.localZone]])
            quietDraft = nil
        }
    }

    private func rename() {
        let text = name.trimmingCharacters(in: .whitespaces)
        guard (1...64).contains(text.count), text != device.name else {
            if text.isEmpty { name = device.name }
            return
        }
        change(["name": text])
    }

    private func change(_ fields: [String: Any]) {
        Task { await change(fields) }
    }

    private func change(_ fields: [String: Any]) async {
        error = nil
        Log.info("devices", "\(device.id): " + Self.describe(fields))
        do {
            changed(try await model.api.changeDevice(device.id, fields))
        } catch let failure as APIError where failure.status == 429 {
            Log.error("devices", "\(device.id): not saved: \(Log.describe(failure))")
            error = failure.localizedDescription
        } catch {
            Log.error("devices", "\(device.id): not saved: \(Log.describe(error))")
            self.error = tr("Не получилось сохранить")
        }
    }

    /// The fields of a change; the name only by its length.
    private static func describe(_ fields: [String: Any]) -> String {
        fields.keys.sorted().map { key in
            let value = fields[key]
            if key == "name", let name = value as? String { return "name (\(Log.text(name)))" }
            if value is NSNull { return "\(key) none" }
            if let list = value as? [String] { return "\(key) [\(list.joined(separator: ","))]" }
            if let dict = value as? [String: Any] { return "\(key) " + dict.keys.sorted().map { "\($0)=\(dict[$0] ?? "")" }.joined(separator: " ") }
            return "\(key) \(value ?? "")"
        }.joined(separator: ", ")
    }

    private func newToken() {
        tokenAsked = false
        Log.info("devices", "\(device.id): new token asked")
        Task {
            do {
                let token = try await model.api.newDeviceToken(device.id)
                Log.info("devices", "\(device.id): new token issued, shown once")
                model.createdDevice = (device.name, token)
            } catch let failure as APIError where failure.status == 409 || failure.status == 429 {
                // no_token: paired by code, so a new token comes only with a new code.
                Log.error("devices", "\(device.id): no new token: \(Log.describe(failure))")
                error = failure.localizedDescription
            } catch {
                Log.error("devices", "\(device.id): no new token: \(Log.describe(error))")
                self.error = tr("Не получилось, попробуй ещё раз")
            }
        }
    }

    private func remove() {
        guard !removing else { return }
        removing = true
        Task {
            defer { removing = false }
            Log.info("devices", "\(device.id): \(device.removal)")
            do {
                try await model.api.deleteDevice(device.id)
                removed(device.id)
            } catch {
                Log.error("devices", "\(device.id): not removed: \(Log.describe(error))")
                self.error = tr("Не получилось отключить, попробуй ещё раз")
            }
        }
    }

    private static func date(_ hhmm: String) -> Date {
        let parts = hhmm.split(separator: ":").compactMap { Int($0) }
        return Calendar(identifier: .gregorian).date(bySettingHour: parts.first ?? 0, minute: parts.count > 1 ? parts[1] : 0, second: 0, of: Date()) ?? Date()
    }

    private static func text(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
}

#if DEBUG
/// Screenshots of the list and the cards, from a fixture and without the
/// server: `LOVEAROUND_DEVICES_FIXTURE=<devices.json> [LOVEAROUND_DEVICES_OPEN=<id>]
/// LOVEAROUND_SHOT=<out.png> swift run`. Never signs in or touches the session.
@MainActor
final class DevicesShot: NSObject, NSApplicationDelegate {
    static var wanted: Bool { ProcessInfo.processInfo.environment["LOVEAROUND_SHOT"] != nil }
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.environment["LOVEAROUND_UNREGISTER"] != nil {
            try? SMAppService.mainApp.unregister()
            print("login item:", SMAppService.mainApp.status.rawValue)
            NSApp.terminate(nil)
            return
        }
        let model = AppModel()
        let content: AnyView
        // The support windows too: LOVEAROUND_SHOT_VIEW=crash|crash-loop|crash-earlier|report|signin|footer.
        let sample = Crash.Record(text: "FATAL SIGSEGV (11): bad memory access, address 0x10; pid 4711\nbacktrace: 0x1 0x2", at: Date())
        switch ProcessInfo.processInfo.environment["LOVEAROUND_SHOT_VIEW"] {
        case "crash": content = AnyView(CrashView(crash: sample, earlier: false, canRelaunch: true, relaunch: {}, close: {}))
        case "crash-loop": content = AnyView(CrashView(crash: sample, earlier: false, canRelaunch: false, relaunch: {}, close: {}))
        case "crash-earlier": content = AnyView(CrashView(crash: sample, earlier: true, canRelaunch: false, relaunch: {}, close: {}))
        case "report": content = AnyView(ReportProblemView())
        case "signin":
            model.signInFailure = tr("Браузер вернул ссылку, но приложение её не приняло.")
            content = AnyView(RootView())
        case "footer": content = AnyView(SettingsFooter().padding(20).frame(width: 420).background(Color.paper))
        default:
            content = AnyView(DevicesView()
                .padding(.horizontal, 20)
                .padding(.vertical, 20)
                .frame(width: 420, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
                .background(Color.paper))
        }
        let hosting = NSHostingController(rootView: content
            .environmentObject(model)
            .foregroundColor(.ink)
            .font(.system(size: 13)))
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: ProcessInfo.processInfo.environment["LOVEAROUND_DARK"] != nil ? .darkAqua : .aqua)
        window.contentViewController = hosting
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        self.window = window
        Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            window.setContentSize(hosting.view.fittingSize)
            try? await Task.sleep(nanoseconds: 500_000_000)
            let view = hosting.view
            if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: ProcessInfo.processInfo.environment["LOVEAROUND_SHOT"]!))
            }
            NSApp.terminate(nil)
        }
    }
}
#endif
