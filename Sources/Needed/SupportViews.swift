import AppKit
import SwiftUI

// The crash window, «Сообщить о проблеме…» and their pieces. None of them
// needs the model: the crash window also runs alone, in `--crashed` mode.

/// «Отчёт для поддержки» and what is in it, as one quiet card.
struct ReportCard: View {
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text")
                .font(.system(size: 15))
                .foregroundColor(.faint)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.well))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundColor(.muted)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.field))
    }
}

/// «Отчёт скопирован — вставь его в чат поддержки (⌘V)»: dark, like the mockup's toast.
struct CopiedNotice: View {
    var text = tr("Отчёт скопирован — вставь его в чат поддержки (⌘V)")

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
            Text(text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12.5))
        .foregroundColor(.paper)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.ink))
        .shadow(color: Color.ink.opacity(0.25), radius: 6, y: 3)
        .transition(.opacity)
    }
}

/// Shows the notice for a few seconds after a copy.
@MainActor
final class NoticeState: ObservableObject {
    @Published var text: String?
    private var hide: Task<Void, Never>?

    func show(_ text: String) {
        withAnimation(.easeOut(duration: 0.15)) { self.text = text }
        hide?.cancel()
        hide = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { self.text = nil }
        }
    }

    /// Copy (or copy and open the bot) and say so; a failure is said too.
    @discardableResult
    func copyReport(note: String = "", crash: Crash.Record? = nil, toSupport: Bool) -> URL? {
        guard let url = Report.make(note: note, crash: crash) else {
            show(tr("Не получилось собрать отчёт"))
            return nil
        }
        let copied = toSupport ? Report.writeToSupport(url) : Report.copy(url)
        show(copied ? tr("Отчёт скопирован — вставь его в чат поддержки (⌘V)") : tr("Не получилось собрать отчёт"))
        return url
    }
}

/// Main.dc.html: «Love Around неожиданно закрылся».
struct CrashView: View {
    let crash: Crash.Record?
    /// Shown at the next ordinary launch, not right after the crash.
    let earlier: Bool
    /// Not after 3 crashes in 10 minutes, nor when the app already runs again.
    let canRelaunch: Bool
    let relaunch: () -> Void
    let close: () -> Void

    @StateObject private var notice = NoticeState()
    @State private var report: URL?
    @State private var details = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 10) {
                Image(systemName: "bolt.heart")
                    .font(.system(size: 26))
                    .foregroundColor(.heart)
                    .frame(width: 56, height: 56)
                    .background(Circle().fill(Color.heartSoft))
                Text(earlier ? tr("Love Around неожиданно закрылся в прошлый раз") : tr("Love Around неожиданно закрылся"))
                    .font(.system(size: 17, weight: .bold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text(tr("Мы записали, что происходило перед этим. Отправь нам отчёт — так мы быстрее найдём причину."))
                    .foregroundColor(.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 380)
            }
            .frame(maxWidth: .infinity)

            ReportCard(title: tr("Отчёт для поддержки"),
                       subtitle: report.map { tr("{file} · {size} · журнал работы, версия, macOS", ["file": $0.lastPathComponent, "size": Report.size(of: $0)]) }
                           ?? tr("Не получилось собрать отчёт"))

            Text(tr("„Написать в поддержку“ скопирует отчёт и откроет @LoveAroundHelpBot в Telegram — там нажми ⌘V и отправь. В отчёте есть email и id твоего аккаунта; паролей, ключей и сообщений нет."))
                .font(.system(size: 11.5))
                .foregroundColor(.faint)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { details.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .rotationEffect(.degrees(details ? 90 : 0))
                        Text(tr("Подробности")).font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(.muted)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if details {
                    Text(detailsText)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.well))
                }
            }

            if canRelaunch == false && !earlier {
                Note(tr("Love Around закрывался несколько раз подряд, поэтому сам не запустится. Открой его снова, когда отправишь отчёт."))
            }

            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    Button { act(toSupport: true) } label: {
                        Label(tr("Написать в поддержку"), systemImage: "paperplane")
                    }
                    .buttonStyle(PrimaryButton())
                    Button { act(toSupport: false) } label: {
                        Label(tr("Скопировать отчёт"), systemImage: "doc.on.doc")
                    }
                    .buttonStyle(SecondaryButton())
                }
                GridRow {
                    Button(action: reveal) {
                        Label(tr("Открыть папку"), systemImage: "folder")
                    }
                    .buttonStyle(SecondaryButton())
                    if canRelaunch {
                        Button(action: relaunch) {
                            Label(tr("Запустить снова"), systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(SecondaryButton())
                    } else {
                        Button(tr("Закрыть"), action: close)
                            .buttonStyle(SecondaryButton())
                    }
                }
            }
            .padding(.top, 2)

            if let text = notice.text {
                CopiedNotice(text: text)
            }
        }
        .padding(22)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.paper)
        .onAppear { report = Report.make(crash: crash) }
    }

    private var detailsText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        return "\(version) · macOS \(System.osVersion) · \(System.arch)\n\(crash?.firstLine ?? "-")"
    }

    /// Made again at each click: macOS's own crash report may have arrived since.
    private func act(toSupport: Bool) {
        report = notice.copyReport(crash: crash, toSupport: toSupport) ?? report
    }

    private func reveal() {
        if let url = Report.make(crash: crash) ?? report {
            report = url
            Report.reveal(url)
        } else {
            Report.revealLog()
        }
    }
}

/// Help.dc.html: «Сообщить о проблеме…», a small window.
struct ReportProblemView: View {
    @StateObject private var notice = NoticeState()
    @State private var note = ""
    @State private var size = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("Сообщить о проблеме"))
                .font(.system(size: 15, weight: .semibold))

            VStack(alignment: .leading, spacing: 6) {
                Caption(tr("Что случилось? Можно не писать"))
                TextEditor(text: $note)
                    .font(.system(size: 13.5))
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 6)
                    .frame(height: 64)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.input))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.hairline))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(size.isEmpty ? tr("Отчёт для поддержки") : tr("Отчёт для поддержки · {size}", ["size": size]))
                    .font(.system(size: 13.5, weight: .semibold))
                Text(tr("Версия, macOS, журнал работы и твой текст — одним файлом. В нём email и id аккаунта, без паролей и ключей."))
                    .font(.system(size: 12))
                    .foregroundColor(.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.field))

            HStack(spacing: 8) {
                Button { send(toSupport: true) } label: {
                    Label(tr("Написать в поддержку"), systemImage: "paperplane")
                }
                .buttonStyle(PrimaryButton())
                Button { send(toSupport: false) } label: {
                    Label(tr("Скопировать отчёт"), systemImage: "doc.on.doc")
                }
                .buttonStyle(SecondaryButton())
            }

            if let text = notice.text {
                CopiedNotice(text: text)
            }
        }
        .padding(20)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.paper)
        .onAppear {
            if let url = Report.make() { size = Report.size(of: url) }
        }
    }

    private func send(toSupport: Bool) {
        notice.copyReport(note: note, toSupport: toSupport)
    }
}

/// The windows above, made the way Windows.swift makes the app's others.
@MainActor
enum SupportWindow {
    static func make<Content: View>(title: String, autosave: String?, content: Content) -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = title
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .paper
        window.isReleasedWhenClosed = false
        let hosting = NSHostingController(rootView: content
            .foregroundColor(.ink)
            .font(.system(size: 13)))
        hosting.sizingOptions = [.preferredContentSize]
        window.contentViewController = hosting
        window.setContentSize(hosting.view.fittingSize)
        window.center()
        if let autosave { window.setFrameAutosaveName(autosave) }
        return window
    }
}
