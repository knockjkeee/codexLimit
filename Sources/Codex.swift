import Foundation

struct WindowLimit: Decodable {
    let usedPercent: Int
    let windowDurationMins: Int?
    let resetsAt: TimeInterval?
    var remaining: Int { 100 - min(100, max(0, usedPercent)) }
    var label: String { "\(remaining)%" }
    var reset: Date? { resetsAt.map(Date.init(timeIntervalSince1970:)) }
}

struct Limits: Decodable {
    let primary: WindowLimit?
    let secondary: WindowLimit?
    var windows: [WindowLimit] { [primary, secondary].compactMap { $0 } }
    var displayedPeriods: [Int] { [300, 10080].filter { window($0) != nil } }
    var menuLabel: String {
        let labels = displayedPeriods.compactMap { window($0)?.label }
        return labels.isEmpty ? "—" : labels.joined(separator: " / ")
    }

    func window(_ minutes: Int) -> WindowLimit? { windows.first { $0.windowDurationMins == minutes } }
}

struct TokenUsage: Decodable {
    struct Summary: Decodable {
        let lifetimeTokens, peakDailyTokens, longestRunningTurnSec: Int64?
        let currentStreakDays, longestStreakDays: Int?
    }
    struct Day: Decodable {
        let startDate: String
        let tokens: Int64
    }
    let summary: Summary
    let dailyUsageBuckets: [Day]?
    var latest: Day? { dailyUsageBuckets?.max { $0.startDate < $1.startDate } }
}

struct Usage: Decodable {
    struct Credit: Decodable, Equatable {
        let id: String
        let status: String
        let expiresAt: TimeInterval?
        var expiry: Date? { expiresAt.map(Date.init(timeIntervalSince1970:)) }
    }

    struct ResetCredits: Decodable {
        let availableCount: Int
        let credits: [Credit]?

        func next(at now: Date) -> Credit? {
            credits?.filter { $0.status == "available" && ($0.expiry ?? .distantFuture) > now }
                .min { ($0.expiry ?? .distantFuture) < ($1.expiry ?? .distantFuture) }
        }
    }
    let rateLimitResetCredits: ResetCredits?
    let accountId: String?
    let rateLimitsByLimitId: [String: Limits]?
    let rateLimits: Limits?
    var codex: Limits? {
        if let map = rateLimitsByLimitId { return map["codex"] }
        return rateLimits
    }
}

struct Identity: Equatable, Decodable {
    struct Account: Equatable, Decodable {
        let type: String
        let email, planType, workspaceName: String?
    }
    let userId: String?
    let account: Account?
}

@MainActor
final class Codex {
    enum Event {
        case tokens(TokenUsage)
        case reset(String?)
        case account(Identity), usage(Usage), login, unavailable, disconnected, changed, refresh
    }
    var onEvent: (Event) -> Void = { _ in }
    private var process: Process?
    private var input: FileHandle?
    private var deadline: Task<Void, Never>?
    private var serial = 0
    private var pending: String?
    private var executable: String?
    private let paths: [String]

    init(paths: [String]? = nil) {
        let local = FileManager.default.homeDirectoryForCurrentUser.path + "/.local/bin/codex"
        self.paths = paths ?? [local, "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
    }

    func stop() {
        deadline?.cancel()
        pending = nil
        let old = process
        process = nil
        try? input?.close()
        input = nil
        if let old, old.isRunning { old.terminate() }
    }

    func read(home: String) {
        guard pending == nil else { return }
        if process != nil { request("account/read"); return }
        var env = ProcessInfo.processInfo.environment
        if !home.isEmpty { env["CODEX_HOME"] = (home as NSString).expandingTildeInPath }
        if let executable { start(executable, env); return }
        probe(paths[...], env)
    }

    private func probe(_ choices: ArraySlice<String>, _ env: [String: String]) {
        guard let path = choices.first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
              let index = choices.firstIndex(of: path) else { onEvent(.unavailable); return }
        pending = "probe"
        launch(path, ["--help"], env, line: nil) { [weak self] output in
            guard let self else { return }
            self.stop()
            if output.split(separator: "\n").contains(where: { $0.split(separator: " ").first == "app-server" }) {
                self.executable = path
                self.start(path, env)
            } else {
                self.probe(choices.suffix(from: index + 1), env)
            }
        }
    }

    private func start(_ path: String, _ env: [String: String]) {
        launch(path, ["-s", "read-only", "-a", "never", "app-server"], env,
               line: { [weak self] in self?.receive($0) },
               end: { [weak self] _ in self?.fail() })
        if process != nil {
            request("initialize", ["clientInfo": ["name": "codex_limit", "title": "CodexLimit", "version": "1.0"]])
        }
    }

    private func launch(_ path: String, _ args: [String], _ env: [String: String],
                        line: ((Data) -> Void)?, end: @escaping (String) -> Void) {
        let child = Process(), stdin = Pipe(), stdout = Pipe()
        child.executableURL = URL(fileURLWithPath: path)
        child.arguments = args
        child.environment = env
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch { end(""); return }
        process = child
        input = stdin.fileHandleForWriting
        armTimeout()
        let reader = stdout.fileHandleForReading
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var buffer = Data()
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                if line != nil {
                    while let i = buffer.firstIndex(of: 10) {
                        let data = Data(buffer[..<i])
                        buffer.removeSubrange(...i)
                        DispatchQueue.main.async { [weak self] in
                            if self?.process === child { line?(data) }
                        }
                    }
                }
                if buffer.count > 4_194_304 { break }
            }
            let output = String(decoding: buffer, as: UTF8.self)
            DispatchQueue.main.async { [weak self] in
                if self?.process === child { end(output) }
            }
        }
    }

    private func armTimeout() {
        deadline?.cancel()
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { self?.fail() }
        }
    }

    private func fail() {
        stop()
        onEvent(.disconnected)
    }

    private static let consumeMethod = "account/rateLimitResetCredit/consume"

    func consume(creditId: String?) {
        guard process != nil, pending == nil else { fail(); return }
        var params = ["idempotencyKey": UUID().uuidString]
        params["creditId"] = creditId
        request(Self.consumeMethod, params)
    }

    private func request(_ method: String, _ params: [String: Any] = [:]) {
        serial += 1
        pending = method
        armTimeout()
        send(["method": method, "params": params, "id": serial])
    }

    private func send(_ object: [String: Any]) {
        do {
            var bytes = try JSONSerialization.data(withJSONObject: object)
            bytes.append(10)
            try input?.write(contentsOf: bytes)
        } catch { fail() }
    }

    private func receive(_ data: Data) {
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let method = message["method"] as? String {
            switch method {
            case "account/updated":
                if pending != "initialize" { serial += 1; pending = nil; deadline?.cancel(); onEvent(.changed) }
            case "account/rateLimits/updated": onEvent(.refresh)
            default: break
            }
            return
        }
        guard let id = message["id"] as? Int else { return }
        // Optional statistics must never delay limits or fail the main request.
        if id == -serial, pending == nil, let result = message["result"] as? [String: Any],
           let data = try? JSONSerialization.data(withJSONObject: result),
           let tokens = try? JSONDecoder().decode(TokenUsage.self, from: data) {
            onEvent(.tokens(tokens))
            return
        }
        guard id == serial, let method = pending else { return }
        pending = nil
        deadline?.cancel()
        if method == Self.consumeMethod {
            let result = message["result"] as? [String: Any]
            onEvent(.reset(result?["outcome"] as? String))
            return
        }
        guard let result = message["result"] as? [String: Any],
              let payload = try? JSONSerialization.data(withJSONObject: result) else {
            let error = message["error"] as? [String: Any]
            let text = (error?["message"] as? String ?? "").lowercased()
            if text.contains("auth") || text.contains("401") { stop(); onEvent(.login) }
            else { fail() }
            return
        }
        switch method {
        case "initialize":
            send(["method": "initialized", "params": [:]])
            if process != nil { request("account/read") }
        case "account/read":
            guard let identity = try? JSONDecoder().decode(Identity.self, from: payload),
                  identity.account?.type == "chatgpt" else { stop(); onEvent(.login); return }
            onEvent(.account(identity))
            if process != nil { request("account/rateLimits/read") }
        case "account/rateLimits/read":
            guard let usage = try? JSONDecoder().decode(Usage.self, from: payload) else { fail(); return }
            onEvent(.usage(usage))
            if process != nil, pending == nil, usage.codex != nil {
                send(["method": "account/usage/read", "params": [:], "id": -serial])
            }
        default: break
        }
    }
}
