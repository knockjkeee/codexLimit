import AppKit
import Observation
import Network

struct Forecast {
    let start: Date
    let initial: WindowLimit
    var exhaustion: Date?

    func estimate(_ item: WindowLimit, at now: Date) -> Date? {
        let elapsed = now.timeIntervalSince(start)
        let spent = initial.remaining - item.remaining
        guard elapsed >= 300, spent > 0, item.remaining > 0 else { return nil }
        return now.addingTimeInterval(elapsed * Double(item.remaining) / Double(spent))
    }
}

struct ResetOffer: Equatable {
    let identity: Identity
    let accountId: String?
    let count: Int
    let credit: Usage.Credit?
}

@MainActor @Observable
final class Monitor {
    private(set) var settings: Preferences
    private(set) var ip: String?
    private(set) var local = "—"
    private(set) var checked: Date?
    private(set) var updated: Date?
    private(set) var identity: Identity?
    private(set) var limits: Limits?
    private(set) var tokens: TokenUsage?
    private var credits: Usage.ResetCredits?
    var resetCount: Int? { credits?.availableCount }
    private var pendingReset: ResetOffer?
    private var consuming = false
    private(set) var resetMessage: String?

    var resetOffer: ResetOffer? {
        guard allowed, !stale, let identity, let credits, credits.availableCount > 0,
              identity.userId != nil || identity.account?.email != nil || accountId != nil,
              limits != nil else { return nil }
        let next = credits.next(at: Date())
        guard credits.credits == nil || next != nil else { return nil }
        return ResetOffer(identity: identity, accountId: accountId, count: credits.availableCount, credit: next)
    }

    func redeem(_ offer: ResetOffer) {
        guard !reading, pendingReset == nil, !consuming, offer == resetOffer else { return }
        pendingReset = offer
        resetMessage = nil
        refresh()
    }

    private(set) var forecasts: [Int: Forecast] = [:]
    private var accountId: String?
    private(set) var status = "Выключено"
    private(set) var allowed = false
    private(set) var stale = false
    private(set) var checking = false
    private(set) var reading = false
    private let defaults: UserDefaults
    private let external: () async -> String?
    private let codex: Codex
    private let network = NWPathMonitor()
    private var ipTimer: Task<Void, Never>?
    private var usageTimer: Task<Void, Never>?
    private var resetTimer: Task<Void, Never>?
    private var checkTask: Task<Void, Never>?
    private var needsRead = false

    init(defaults: UserDefaults = .standard, client: Codex, external: @escaping () async -> String? = Addresses.external) {
        self.defaults = defaults
        self.external = external
        self.codex = client
        settings = defaults.data(forKey: "settings").flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) } ?? Preferences()
        codex.onEvent = { [weak self] in self?.receive($0) }
    }

    func start() {
        network.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self else { return }
                self.local = Addresses.local(path)
                self.recheck()
            }
        }
        network.start(queue: .main)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.recheck() }
            }
        recheck()
    }

    func change(_ edit: (inout Preferences) -> Void) {
        let old = settings
        var next = old
        edit(&next)
        guard next != old, next.seconds > 0, next.minutes > 0 else { return }
        settings = next
        defaults.set(try? JSONEncoder().encode(next), forKey: "settings")
        if old.enabled != next.enabled || old.allow != next.allow || old.deny != next.deny || old.home != next.home {
            recheck()
        } else {
            if next.seconds != old.seconds { scheduleIP() }
            if next.minutes != old.minutes { scheduleUsage() }
        }
    }

    func add(_ address: String, denied: Bool) {
        guard let value = normalizedIP(address) else { return }
        change {
            if denied {
                if !$0.deny.contains(value) { $0.deny.append(value) }
            } else if !$0.allow.contains(value) { $0.allow.append(value) }
        }
    }

    func shutdown() {
        network.cancel()
        cancelChecks()
        pause("Выключено")
    }

    private func cancelChecks() {
        ipTimer?.cancel()
        checkTask?.cancel()
        checking = false
        needsRead = false
    }

    func recheck() {
        cancelChecks()
        pause(settings.enabled ? "Проверяем IP" : "Выключено")
        if settings.enabled {
            ip = nil
            check()
            scheduleIP()
        }
    }

    private func clear() {
        resetTimer?.cancel()
        identity = nil
        accountId = nil
        forecasts = [:]
        tokens = nil
        credits = nil
        pendingReset = nil
        consuming = false
        resetMessage = nil
        limits = nil
        updated = nil
        stale = false
    }

    private func pause(_ reason: String) {
        codex.stop()
        usageTimer?.cancel()
        allowed = false
        reading = false
        clear()
        status = reason
    }

    private func scheduleIP() {
        ipTimer?.cancel()
        guard settings.enabled else { return }
        let interval = settings.seconds
        ipTimer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                self?.check()
            }
        }
    }

    private func scheduleUsage() {
        usageTimer?.cancel()
        guard allowed else { return }
        let interval = Double(settings.minutes) * 60
        usageTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            self?.refresh()
        }
    }

    func refresh() {
        guard settings.enabled, !reading else { return }
        needsRead = true
        check()
    }

    func check() {
        guard !checking else { return }
        checking = true
        checkTask = Task { [weak self, external] in
            guard !Task.isCancelled else { return }
            let value = await external()
            guard let self, !Task.isCancelled else { return }
            self.finishCheck(value.flatMap(normalizedIP))
        }
    }

    private func finishCheck(_ value: String?) {
        checking = false
        checked = Date()
        ip = value
        let requested = needsRead
        needsRead = false
        guard settings.enabled else { return }
        guard let value else { pause("Внешний IP неизвестен"); return }
        guard settings.permits(value) else { pause("Отключено — IP не в белом списке"); return }
        guard !reading, !allowed || requested else { return }
        allowed = true
        reading = true
        status = "Обновляем лимиты"
        usageTimer?.cancel()
        codex.read(home: settings.home)
    }

    private func receive(_ event: Codex.Event) {
        guard allowed else { return }
        switch event {
        case .account(let current):
            if current != identity { clear() }
            identity = current
            return
        case .tokens(let usage):
            if limits != nil { tokens = usage }
            return
        case .usage(let response):
            let now = Date()
            if response.accountId != accountId {
                forecasts = [:]
                resetMessage = nil
            }
            accountId = response.accountId
            tokens = nil
            credits = response.rateLimitResetCredits
            for minutes in [300, 10080] {
                guard let item = response.codex?.window(minutes), let reset = item.reset, reset > now else {
                    forecasts[minutes] = nil
                    continue
                }
                if let previous = limits?.window(minutes), previous.reset == reset,
                   previous.remaining >= item.remaining, var forecast = forecasts[minutes] {
                    forecast.exhaustion = forecast.estimate(item, at: now)
                    forecasts[minutes] = forecast
                } else {
                    forecasts[minutes] = Forecast(start: now, initial: item)
                }
            }
            limits = response.codex
            updated = limits == nil ? nil : now
            stale = false
            status = limits == nil ? "Лимиты Codex недоступны" : "IP разрешён"
            scheduleReset()
            if let offer = pendingReset {
                pendingReset = nil
                if offer == resetOffer, limits?.windows.contains(where: { $0.remaining < 100 }) == true {
                    consuming = true
                    status = "Применяем сброс…"
                    codex.consume(creditId: offer.credit?.id)
                    return
                }
                resetMessage = "Данные изменились или лимиты полны. Сброс отменён."
            }
        case .reset(let outcome):
            consuming = false
            switch outcome {
            case "reset":
                resetMessage = "Сброс применён"
                forecasts = [:]
            case "nothingToReset": resetMessage = "Сейчас нечего сбрасывать"
            case "noCredit": resetMessage = "Нет доступных сбросов"
            case "alreadyRedeemed": resetMessage = "Этот сброс уже использован"
            default: resetMessage = "Результат неизвестен. Проверьте историю сбросов."
            }
            credits = nil
            stale = true
            reading = false
            refresh()
            return
        case .login:
            clear()
            status = "Войдите в Codex CLI"
        case .unavailable:
            clear()
            status = "Codex CLI не найден или устарел"
        case .disconnected:
            pendingReset = nil
            if consuming {
                consuming = false
                credits = nil
                resetMessage = "Связь прервалась. Проверьте историю сбросов."
            }
            if identity?.userId == nil && identity?.account?.email == nil { clear() }
            stale = limits != nil
            status = stale ? "Данные устарели" : "Нет связи с Codex"
        case .changed:
            clear()
            reading = false
            refresh()
            return
        case .refresh:
            if !reading { refresh() }
            return
        }
        reading = false
        scheduleUsage()
    }

    private func scheduleReset() {
        resetTimer?.cancel()
        var dates = limits?.windows.compactMap(\.reset) ?? []
        if let expiry = resetOffer?.credit?.expiry { dates.append(expiry) }
        guard let date = dates.filter({ $0 > Date() }).min() else { return }
        let delay = max(0, date.timeIntervalSinceNow)
        resetTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.stale = true
            self?.refresh()
        }
    }
}
