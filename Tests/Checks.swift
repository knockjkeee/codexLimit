import Foundation
import Darwin

@main @MainActor
struct Checks {
    static func wait(_ done: () -> Bool) async {
        for _ in 0..<300 {
            if done() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        fatalError("Timeout")
    }

    static func main() async throws {
        signal(SIGPIPE, SIG_IGN)
        let months = TokenMonth.history([
            .init(startDate: "2024-03-01", tokens: 22),
            .init(startDate: "2024-02-29", tokens: 17),
            .init(startDate: "2024-02-04", tokens: 0),
            .init(startDate: "2024-02-05", tokens: 6),
            .init(startDate: "invalid", tokens: 999)
        ])
        precondition(months.count == 2 && months[1].total == 22)
        let feb = months[0]
        precondition(feb.offset == 3 && feb.days.count == 29 && feb.active == 2)
        precondition(feb.weeks.first == 0..<4 && feb.weeks.last == 25..<29)
        precondition(feb.total == 23 && feb.peak == 17 && feb.cumulative[28] == 23)
        precondition(feb.cumulative[2] == nil && feb.cumulative[3] == 0)
        print("PASS monthly activity, leap year, weekly boundaries and missing days")
        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { prefs.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let path = FileManager.default.currentDirectoryPath + "/Tests/codex"
        func calls() -> String { (try? String(contentsOf: folder.appendingPathComponent("calls"), encoding: .utf8)) ?? "" }
        let good = "203.0.113.42", bad = "198.51.100.2"
        var ip: String? = good
        var checks = 0
        let m = Monitor(defaults: prefs, client: Codex(paths: [path])) {
            checks += 1
            return ip
        }
        precondition(normalizedIP("2001:0db8::1") == normalizedIP("2001:db8::1"))
        precondition(normalizedIP("invalid") == nil && normalizedIP("2001:db8::1") != nil)
        precondition(!m.settings.enabled && m.settings.seconds == 10 && m.settings.minutes == 5)
        m.check()
        await wait { !m.checking }
        m.change { $0.enabled = true; $0.home = folder.path }
        await wait { !m.checking }
        m.change { $0.allow = [good]; $0.deny = [good] }
        await wait { !m.checking }
        ip = nil
        m.change { $0.deny = [bad] }
        await wait { !m.checking }
        precondition(calls().isEmpty && !m.allowed)
        print("PASS off, manual check, empty list, deny priority, unknown IP")
        ip = good
        m.check()
        await wait { !m.checking && !m.reading }
        precondition(m.limits?.window(300)?.remaining == 76 && m.limits?.window(10080)?.remaining == 0, m.status + calls())
        precondition(m.limits?.displayedPeriods == [300, 10080] && m.limits?.menuLabel == "76% / 0%")
        await wait { m.tokens != nil }
        precondition(m.tokens?.latest?.tokens == 12345 && m.tokens?.summary.lifetimeTokens == 5000000000)
        precondition(m.resetCount == 2)
        let start = Date()
        let forecast = Forecast(start: start, initial: WindowLimit(usedPercent: 20, windowDurationMins: 300, resetsAt: nil))
        let item = WindowLimit(usedPercent: 40, windowDurationMins: 300, resetsAt: nil)
        precondition(forecast.estimate(item, at: start.addingTimeInterval(299)) == nil)
        precondition(forecast.estimate(item, at: start.addingTimeInterval(300)) == start.addingTimeInterval(1200))
        precondition(forecast.estimate(forecast.initial, at: start.addingTimeInterval(300)) == nil)
        print("PASS token counts, reset credits, forecast")
        let before = calls()
        m.check()
        await wait { !m.checking }
        precondition(before == calls())
        print("PASS JSON-RPC, reversed windows, zero, no extra RPC on IP poll")
        m.change { $0.seconds = 1; $0.minutes = 2 }
        ip = bad
        await wait { !m.allowed }
        precondition(m.limits == nil && m.status == "Отключено — IP не в белом списке")
        precondition(m.tokens == nil && m.resetCount == nil)
        let n = checks
        await wait { checks > n }
        precondition(before == calls())
        ip = good
        await wait { m.limits != nil }
        precondition(calls().components(separatedBy: "launch -s").count == 3)
        print("PASS polling, automatic pause and restart")
        m.change { $0.seconds = 30 }
        func mode(_ value: String) async throws {
            try value.write(to: folder.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            m.refresh()
            await wait { !m.checking && !m.reading }
        }
        await wait { m.tokens != nil }
        try await mode("legacy")
        await wait { calls().components(separatedBy: "usage").count >= 4 }
        precondition(m.tokens == nil && m.limits != nil && !m.stale)
        let offer = m.resetOffer!
        precondition(offer.credit?.id == "soon" && !calls().contains("consume"))
        ip = bad
        let logBeforeReset = calls()
        m.redeem(offer)
        await wait { !m.checking && !m.reading }
        precondition(!m.allowed && calls() == logBeforeReset)
        ip = good
        try await mode("normal")
        try "switch".write(to: folder.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        m.redeem(offer)
        await wait { !m.checking && !m.reading }
        precondition(!calls().contains("consume"))
        try await mode("denied")
        m.redeem(m.resetOffer!)
        await wait { !m.checking && !m.reading }
        precondition(m.resetMessage == "Сейчас нечего сбрасывать")
        try await mode("normal")
        m.redeem(offer)
        m.redeem(offer)
        await wait { !m.checking && !m.reading }
        precondition(m.resetCount == 0 && m.resetOffer == nil && m.limits?.window(300)?.remaining == 100)
        let consumes = calls().split(separator: "\n").filter { $0.contains("consume") }
        precondition(consumes.count == 2 && consumes.allSatisfy { $0.contains("soon") && $0.contains("idempotencyKey") })
        print("PASS reset selection, account check, rejection, double click, refresh")
        try await mode("offline")
        precondition(m.stale && m.limits != nil)
        try await mode("changed")
        precondition(m.limits == nil && m.identity?.account?.email == "other@example.com")
        try await mode("logout")
        precondition(m.identity == nil && m.status == "Войдите в Codex CLI")
        print("PASS disconnect, account change, logout")
        m.refresh()
        m.change { $0.enabled = false }
        let count = checks
        try await Task.sleep(for: .milliseconds(1200))
        precondition(checks <= count + 1 && !m.allowed && m.limits == nil)
        let restored = Monitor(defaults: prefs, client: Codex(paths: []))
        precondition(restored.settings == m.settings)
        let fallback = try JSONDecoder().decode(Usage.self, from: Data(#"{"rateLimits":{"primary":{"usedPercent":50,"windowDurationMins":300}}}"#.utf8))
        precondition(fallback.codex?.window(300)?.remaining == 50)
        precondition(fallback.codex?.displayedPeriods == [300] && fallback.codex?.menuLabel == "50%")
        for key in ["primary", "secondary"] {
            let json = #"{"\#(key)":{"usedPercent":40,"windowDurationMins":10080}}"#
            let weekly = try JSONDecoder().decode(Limits.self, from: Data(json.utf8))
            precondition(weekly.displayedPeriods == [10080] && weekly.menuLabel == "60%")
        }
        let empty = Limits(primary: nil, secondary: nil)
        precondition(empty.displayedPeriods.isEmpty && empty.menuLabel == "—")
        print("PASS weekly only, five hours only, both periods and missing data")
        print("PASS manual stop, persistence, legacy limits")
        m.shutdown()
    }
}
