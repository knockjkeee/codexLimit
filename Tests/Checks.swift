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
        let before = calls()
        m.check()
        await wait { !m.checking }
        precondition(before == calls())
        print("PASS JSON-RPC, reversed windows, zero, no extra RPC on IP poll")
        m.change { $0.seconds = 1; $0.minutes = 2 }
        ip = bad
        await wait { !m.allowed }
        precondition(m.limits == nil && m.status == "Отключено — IP не в белом списке")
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
        print("PASS manual stop, persistence, legacy limits")
        m.shutdown()
    }
}
