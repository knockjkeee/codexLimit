import Foundation
import Network
import Darwin

struct Preferences: Codable, Equatable {
    var enabled = false
    var seconds = 10
    var minutes = 5
    var allow = [String]()
    var deny = [String]()
    var home = ""

    func permits(_ address: String) -> Bool {
        guard let ip = normalizedIP(address) else { return false }
        return allow.contains(ip) && !deny.contains(ip)
    }
}

func normalizedIP(_ text: String) -> String? {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.contains("%"), !value.utf8.contains(0) else { return nil }
    if let v4 = IPv4Address(value) { return v4.debugDescription }
    if let v6 = IPv6Address(value) { return v6.debugDescription }
    return nil
}

enum Addresses {
    static func external() async -> String? {
        var request = URLRequest(url: URL(string: "https://api64.ipify.org")!,
                                 cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: 7)
        request.httpShouldHandleCookies = false
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              data.count <= 80, let text = String(data: data, encoding: .utf8) else { return nil }
        return normalizedIP(text)
    }

    static func local(_ path: NWPath) -> String {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard path.status == .satisfied, getifaddrs(&first) == 0, let start = first else { return "—" }
        defer { freeifaddrs(first) }
        let names = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map(\.name)
        for family in [AF_INET, AF_INET6] {
            for item in sequence(first: start, next: { $0.pointee.ifa_next }) {
                let name = String(cString: item.pointee.ifa_name)
                guard names.contains(name), let addr = item.pointee.ifa_addr,
                      addr.pointee.sa_family == family else { continue }
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buffer, socklen_t(buffer.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: buffer)
                    if !ip.hasPrefix("fe80:") { return "\(ip) · \(name)" }
                }
            }
        }
        return "—"
    }
}
