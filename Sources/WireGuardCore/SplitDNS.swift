import Foundation
import Darwin

/// DNS settings from a configuration's `[Interface]` section, applied per domain instead of system-wide.
public struct SplitDNS: Equatable, Sendable {
    public init(servers: [String: [String]] = [:]) { self.servers = servers }
    /// Name servers for each domain, from the `DNS` lines that list that domain.
    public var servers: [String: [String]]
}

/// Removes `DNS =` lines from the `[Interface]` section, parsed like wg-quick does.
/// wg-quick applies DNS to every network service and rewrites it on each route change, so it never receives them.
public func extractDNS(from configuration: String) -> (configuration: String, dns: SplitDNS) {
    var kept: [Substring] = []
    var dns = SplitDNS()
    var interfaceSection = false
    // Swift treats "\r\n" as one character, so split it explicitly; wg-quick reads CRLF files too.
    for line in configuration.replacingOccurrences(of: "\r\n", with: "\n")
        .split(separator: "\n", omittingEmptySubsequences: false) {
        let stripped = line.prefix { $0 != "#" }
        let key = stripped.prefix { $0 != "=" }.trimmingCharacters(in: .whitespaces)
        if key.hasPrefix("[") { interfaceSection = key.caseInsensitiveCompare("[Interface]") == .orderedSame }
        guard interfaceSection, key.caseInsensitiveCompare("DNS") == .orderedSame else {
            kept.append(line)
            continue
        }
        guard let separator = stripped.firstIndex(of: "=") else { continue }
        var servers: [String] = [], domains: [String] = []
        for value in stripped[stripped.index(after: separator)...]
            .split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init) {
            if value.range(of: #"^[0-9.]+$"#, options: .regularExpression) != nil || value.contains(":") {
                if isIPAddress(value) { servers.append(value) }
            } else {
                let domain = value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if domain.range(of: #"^[a-z0-9_-]+(\.[a-z0-9_-]+)*$"#, options: .regularExpression) != nil {
                    domains.append(domain)
                }
            }
        }
        // A line's servers answer only for the domains on the same line.
        for domain in domains where !servers.isEmpty { dns.servers[domain, default: []] += servers }
    }
    return (kept.joined(separator: "\n"), dns)
}

private func isIPAddress(_ value: String) -> Bool {
    var v4 = in_addr(), v6 = in6_addr()
    return inet_pton(AF_INET, value, &v4) == 1 || inet_pton(AF_INET6, value, &v6) == 1
}
