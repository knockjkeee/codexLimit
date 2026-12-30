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
                    ScrollView {
                        Dashboard(model: model, compact: false, settings: $settings)
                    }.scrollBounceBehavior(.basedOnSize)
                }
            }
            .frame(width: 500, height: 710, alignment: .top)
        }
        .windowResizability(.contentSize)
        MenuBarExtra {
            Dashboard(model: model, compact: true, settings: $settings)
                .frame(width: 365)
                .onAppear { if model.stale { model.refresh() } }
        } label: {
            Image(systemName: model.symbol)
            if let limits = model.limits {
                Text("\(limits.menuLabel)\(model.stale ? " !" : "")")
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
        VStack(alignment: .leading, spacing: compact ? 10 : 14) {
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
            VStack(spacing: 12) {
                if let limits = model.limits {
                    ForEach(limits.displayedPeriods, id: \.self) { minutes in
                        if let item = limits.window(minutes) {
                            limit(item, minutes)
                        }
                    }
                    if limits.displayedPeriods.isEmpty {
                        Text("Лимиты Codex недоступны").foregroundStyle(.secondary)
                    }
                } else {
                    Text("Нет данных о лимитах").foregroundStyle(.secondary)
                }
                Divider()
                if model.limits != nil {
                    UsageStats(model: model)
                }
                HStack {
                    Label("Обновлено", systemImage: "clock")
                    Spacer()
                    Text(time(model.updated)).monospacedDigit()
                }.font(.caption).foregroundStyle(.secondary)
            }
            .padding(16).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
            VStack(spacing: 8) {
                HStack(spacing: 4) {
                    statRow("globe", .teal, "Внешний IP", model.ip).textSelection(.enabled)
                    if let ip = model.ip {
                        Menu {
                            Button("В белый список") { model.add(ip, denied: false) }
                            Button("В чёрный список") { model.add(ip, denied: true) }
                        } label: { Image(systemName: "plus.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Добавить IP в список")
                    }
                }
                statRow("network", .indigo, "Локальный IP", model.local).textSelection(.enabled)
                Divider()
                HStack {
                    Label("Проверка IP", systemImage: "clock")
                    Spacer()
                    Text(time(model.checked)).monospacedDigit()
                }.font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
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

    private func limit(_ item: WindowLimit, _ minutes: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(minutes == 300 ? "5 часов" : "Неделя").font(.headline)
                Spacer()
                Text(item.label).font(.title2.bold()).monospacedDigit()
            }
            ProgressView(value: Double(item.remaining), total: 100)
                .tint(item.remaining <= 10 ? .orange : .teal)
            Text("Сброс  ·  " + time(item.reset)).font(.caption).foregroundStyle(.secondary)
            if item.remaining > 0, !model.stale, let reset = item.reset,
               let forecast = model.forecasts[minutes] {
                if let end = forecast.exhaustion {
                    Text(end < reset ? "При таком темпе закончится ≈ " + end.formatted(date: .abbreviated, time: .shortened)
                                     : "При таком темпе хватит до сброса")
                        .font(.caption).foregroundStyle(end < reset ? Color.orange : .secondary)
                } else {
                    Text("Для прогноза нужны замеры расхода").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct UsageStats: View {
    let model: Monitor
    private var tokens: TokenUsage? { model.tokens }
    @State private var showActivity = false
    @State private var confirmation: ResetOffer?

    private var dayTitle: String {
        guard let raw = tokens?.latest?.startDate else { return "Токены за день" }
        let date = String(raw.prefix(10))
        let parser = Date.ISO8601FormatStyle().year().month().day()
        guard let day = try? parser.parse(date) else { return "Токены · " + date }
        var style = Date.FormatStyle().day().month(.abbreviated).year()
        style.timeZone = parser.timeZone
        return "Токены · " + day.formatted(style)
    }

    var body: some View {
        VStack(spacing: 8) {
            Button { showActivity = true } label: {
                HStack(spacing: 5) {
                    statRow("chart.bar.fill", .teal, dayTitle, tokens?.latest?.tokens.formatted())
                        .textSelection(.disabled)
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(tokens == nil)
            .help("Активность по месяцам")
            .popover(isPresented: $showActivity, arrowEdge: .trailing) {
                if let tokens {
                    TokenActivity(tokens: tokens)
                } else {
                    Text("Статистика недоступна").padding()
                }
            }
            statRow("square.stack.3d.up.fill", .indigo, "Токены за всё время", tokens?.summary.lifetimeTokens?.formatted()).textSelection(.enabled)
            statRow("arrow.counterclockwise", .orange, "Досрочные сбросы", model.resetCount?.formatted())
                .help("Сколько досрочных сбросов доступно")
            if let offer = model.resetOffer {
                HStack {
                    if let expiry = offer.credit?.expiry {
                        Text("До " + expiry.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Использовать") { confirmation = offer }
                        .controlSize(.small)
                        .disabled(model.reading || model.limits?.windows.contains { $0.remaining < 100 } != true)
                }
            }
            if let message = model.resetMessage {
                Text(message).font(.caption).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider().padding(.top, 2)
        }
        .alert("Использовать один сброс?", isPresented: Binding(
            get: { confirmation != nil },
            set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { offer in
            Button("Отмена", role: .cancel) {}
            Button("Использовать", role: .destructive) { model.redeem(offer) }
        } message: { offer in
            let account = offer.identity.account
            let name = [account?.email ?? offer.identity.userId ?? offer.accountId, account?.workspaceName]
                .compactMap { $0 }.joined(separator: " · ")
            Text("\(name)\nБудет потрачен один из доступных сбросов (\(offer.count)). Отменить действие нельзя.")
        }
    }

}

private func statRow(_ icon: String, _ color: Color, _ title: String, _ value: String?) -> some View {
    HStack(spacing: 8) {
        Image(systemName: icon)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: 24, height: 24)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
            .accessibilityHidden(true)
        Text(title).fixedSize().font(.callout).foregroundStyle(.secondary)
        Spacer(minLength: 4)
        Text(value ?? "—")
            .font(.system(size: 15, weight: .semibold, design: .rounded))
            .monospacedDigit().lineLimit(2).multilineTextAlignment(.trailing).minimumScaleFactor(0.75)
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
