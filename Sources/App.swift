import SwiftUI
import AppKit

@main @MainActor
struct CodexLimitApp: App {
    @State private var model: Monitor
    @State private var settings = false

    init() {
        signal(SIGPIPE, SIG_IGN)
        let model = Monitor(client: Codex())
        _model = State(initialValue: model)
        model.start()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
            object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { model.shutdown() }
            }
    }

    var body: some Scene {
        Window("CodexLimit", id: "main") {
            VStack(spacing: 0) {
                Picker("", selection: $settings) {
                    Text("Обзор").tag(false)
                    Text("Настройки").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 260).padding(.top, 16)
                if settings {
                    PreferencesView(model: model)
                } else {
                    Dashboard(model: model, compact: false, settings: $settings)
                }
            }
            .frame(width: 500, height: 585, alignment: .top)
        }
        .windowResizability(.contentSize)
        MenuBarExtra {
            Dashboard(model: model, compact: true, settings: $settings)
                .frame(width: 365)
                .onAppear { if model.stale { model.refresh() } }
        } label: {
            Image(systemName: model.symbol)
            if let limits = model.limits {
                Text("\(limits.label(300)) / \(limits.label(10080))\(model.stale ? " !" : "")")
            }
        }.menuBarExtraStyle(.window)
    }
}

extension Monitor {
    var symbol: String {
        if !settings.enabled { return "pause.circle" }
        if !allowed { return checking ? "clock" : "lock.circle" }
        return stale || (limits == nil && !reading) ? "exclamationmark.circle" : "gauge.with.dots.needle.67percent"
    }
}

extension Limits {
    func label(_ minutes: Int) -> String {
        window(minutes).map { "\($0.remaining)%" } ?? "—"
    }
}

struct Dashboard: View {
    let model: Monitor
    let compact: Bool
    @Binding var settings: Bool
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    private func show(_ preferences: Bool) {
        settings = preferences
        if compact {
            dismiss()
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 12 : 18) {
            HStack {
                Image(systemName: model.symbol).font(.title)
                    .foregroundStyle(model.allowed ? Color.teal : .secondary)
                VStack(alignment: .leading) {
                    Text("CodexLimit").font(.title2.bold())
                    Text(model.status).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Toggle("Мониторинг", isOn: Binding(get: { model.settings.enabled }, set: { enabled in
                    model.change { $0.enabled = enabled }
                })).toggleStyle(.switch).font(.caption)
            }
            if let account = model.identity?.account {
                Text([account.email, account.planType, account.workspaceName].compactMap { $0 }.joined(separator: " · "))
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            VStack(spacing: 16) {
                limit("5 часов", 300)
                limit("Неделя", 10080)
                Divider()
                LabeledContent("Обновлено", value: time(model.updated)).font(.callout)
            }
            .padding(16).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
            VStack(spacing: 9) {
                LabeledContent("Внешний IP") {
                    Text(model.ip ?? "—").textSelection(.enabled).monospacedDigit()
                    if let ip = model.ip {
                        Menu {
                            Button("В белый список") { model.add(ip, denied: false) }
                            Button("В чёрный список") { model.add(ip, denied: true) }
                        } label: { Image(systemName: "plus.circle") }
                        .menuStyle(.borderlessButton).fixedSize().help("Добавить IP в список")
                    }
                }
                LabeledContent("Локальный IP", value: model.local).textSelection(.enabled)
                LabeledContent("Последняя проверка", value: time(model.checked)).font(.callout)
            }
            HStack {
                Button("Проверить IP") { model.check() }.disabled(model.checking)
                Spacer()
                Button("Обновить лимиты") { model.refresh() }
                    .buttonStyle(.borderedProminent).disabled(!model.allowed || model.reading)
            }
            if !compact { Spacer(minLength: 0) }
            Divider()
            HStack {
                if compact {
                    Button("Открыть CodexLimit") { show(false) }
                    Spacer()
                }
                Button("Настройки") { show(true) }
                if !compact { Spacer() }
                Button("Выйти") { NSApp.terminate(nil) }
            }.buttonStyle(.plain).foregroundStyle(.secondary)
        }.padding(compact ? 16 : 24)
    }

    private func time(_ date: Date?) -> String {
        date?.formatted(date: .abbreviated, time: .standard) ?? "—"
    }

    private func limit(_ title: String, _ minutes: Int) -> some View {
        let item = model.limits?.window(minutes)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Spacer()
                Text(model.limits?.label(minutes) ?? "—").font(.title2.bold()).monospacedDigit()
            }
            ProgressView(value: Double(item?.remaining ?? 0), total: 100)
                .tint((item?.remaining ?? 100) <= 10 ? .orange : .teal)
            Text("Сброс  ·  " + time(item?.reset)).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct PreferencesView: View {
    let model: Monitor
    @State private var seconds = ""
    @State private var minutes = ""
    @State private var address = ""

    var body: some View {
        Form {
            Section("Интервалы") {
                LabeledContent("Проверка IP, сек") { TextField("", text: $seconds).frame(width: 90) }
                LabeledContent("Обновление лимитов, мин") { TextField("", text: $minutes).frame(width: 90) }
                HStack {
                    if !valid { Text("Введите целые числа больше нуля").foregroundStyle(.orange) }
                    Spacer()
                    Button("Применить интервалы") {
                        if let s = Int(seconds), let m = Int(minutes) {
                            model.change { $0.seconds = s; $0.minutes = m }
                        }
                    }.disabled(!valid)
                }
            }
            Section {
                HStack {
                    TextField("IPv4 или IPv6", text: $address)
                    if let ip = model.ip { Button("Текущий IP") { address = ip } }
                }
                HStack {
                    Button("В белый список") { add(false) }
                    Button("В чёрный список") { add(true) }
                }.disabled(normalizedIP(address) == nil)
                if !address.isEmpty && normalizedIP(address) == nil {
                    Text("Проверьте адрес IP").foregroundStyle(.orange)
                }
            } header: { Text("Внешний IP") } footer: {
                Text("Адрес проверяется через api64.ipify.org. Доступ разрешён только адресам из белого списка. Чёрный список имеет приоритет.")
            }
            list("Белый список", model.settings.allow, false)
            list("Чёрный список", model.settings.deny, true)
            Section("Профиль Codex CLI") {
                LabeledContent("CODEX_HOME") {
                    Text(model.settings.home.isEmpty ? ProcessInfo.processInfo.environment["CODEX_HOME"] ?? "~/.codex" : model.settings.home)
                        .lineLimit(1).truncationMode(.middle)
                }
                HStack {
                    Button("Выбрать каталог…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.showsHiddenFiles = true
                        if panel.runModal() == .OK, let url = panel.url {
                            model.change { $0.home = url.path }
                        }
                    }
                    Button("По умолчанию") { model.change { $0.home = "" } }
                }
            }
        }.formStyle(.grouped).onAppear {
            seconds = String(model.settings.seconds)
            minutes = String(model.settings.minutes)
        }
    }

    private var valid: Bool { (Int(seconds) ?? 0) > 0 && (Int(minutes) ?? 0) > 0 }

    private func add(_ denied: Bool) {
        model.add(address, denied: denied)
        address = ""
    }

    private func list(_ title: String, _ values: [String], _ denied: Bool) -> some View {
        Section(title) {
            if values.isEmpty { Text("Нет адресов").foregroundStyle(.secondary) }
            ForEach(values, id: \.self) { ip in
                HStack {
                    Text(ip).textSelection(.enabled)
                    Spacer()
                    Button("Удалить") {
                        model.change {
                            if denied { $0.deny.removeAll { $0 == ip } }
                            else { $0.allow.removeAll { $0 == ip } }
                        }
                    }
                }
            }
        }
    }
}
