import Foundation

enum WidgetHost {
    static let blocked = RoomFailure("Unsupported network destination")

    /// An approved host has one exact ASCII spelling. Ignore a single DNS root dot.
    /// Do not silently turn a URL's user info or an encoded authority into an approval.
    static func canonical(_ value: String) throws -> String {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...2048).contains(raw.utf8.count), raw.utf8.allSatisfy({ (33...126).contains($0) }),
              !raw.contains("\\") else { throw blocked }
        var host = raw.lowercased()
        if host.hasPrefix("https://") || host.hasPrefix("http://") {
            let authority = host.dropFirst(host.hasPrefix("https://") ? 8 : 7)
                .prefix(while: { !"/?#".contains($0) })
            guard !authority.contains("%"), !authority.contains("@"),
                  let url = URLComponents(string: host), url.user == nil, url.password == nil,
                  let label = url.host, !label.isEmpty else { throw blocked }
            if let port = url.port {
                guard (1...65535).contains(port), authority == label + ":\(port)" else { throw blocked }
            } else if authority != label { throw blocked }
            host = label
        }
        if host.last == "." { host.removeLast() }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count >= 2,
              let tld = labels.last, tld.count >= 2, tld.utf8.allSatisfy({ (97...122).contains($0) }),
              labels.allSatisfy({ part in
                  (1...63).contains(part.utf8.count) && part.first != "-" && part.last != "-" &&
                    part.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { throw blocked }
        let reserved = ["local", "localhost", "internal", "lan", "home", "localdomain", "intranet",
                        "home.arpa", "arpa", "onion", "corp", "invalid", "test", "example"]
        guard !reserved.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { throw blocked }
        return host
    }

    static func parse(_ value: Any?) throws -> [String] {
        guard let value else { return [] }
        let items: [String]
        if let list = value as? [String] { items = list }
        else if let legacy = value as? String {
            items = legacy.components(separatedBy: ",")
        } else { throw RoomFailure("Expected hosts array") }
        var hosts = Set<String>()
        for word in items {
            hosts.insert(try canonical(word))
            if hosts.count > 8 { throw RoomFailure("At most eight widget hosts") }
        }
        return hosts.sorted()
    }

    /// Restrict resolved destinations to public unicast addresses. Reject transition,
    /// documentation, multicast, local, translated and special-use ranges.
    static func internetAddress(_ octets: [UInt8]) -> Bool {
        if octets.count == 4 {
            let a = octets[0], b = octets[1], c = octets[2]
            switch a {
            case 0, 10, 127, 224...255: return false
            case 100: return !(64...127).contains(b)
            case 169: return b != 254
            case 172: return !(16...31).contains(b)
            case 192: return b != 168 && !(b == 0 && (c == 0 || c == 2)) && !(b == 88 && c == 99)
            case 198: return b != 18 && b != 19 && !(b == 51 && c == 100)
            case 203: return !(b == 0 && c == 113)
            default: return true
            }
        }
        guard octets.count == 16, (octets[0] & 0xe0) == 0x20 else { return false }
        if octets[0] == 0x20 && octets[1] == 0x02 { return false }
        if octets[0] == 0x20 && octets[1] == 0x01 {
            if octets[2] <= 1 || (octets[2] == 0x0d && octets[3] == 0xb8) { return false }
        }
        if octets[0] == 0x3f && (octets[1] & 0xf0) == 0xf0 { return false }
        return true
    }
}

struct WidgetAccess: Codable, Equatable {
    enum Choice: String, Codable {
        case decline, revision, remember
    }

    let revision: UUID
    let hosts: [String]
    private(set) var choices: [String: Choice]

    init(requesting hosts: [String], replacing previous: WidgetAccess? = nil) {
        revision = UUID()
        self.hosts = hosts
        choices = (previous?.choices ?? [:]).filter { hosts.contains($0.key) && $0.value != .revision }
    }

    var allowed: [String] { hosts.filter { choices[$0] == .revision || choices[$0] == .remember } }
    var pending: [String] { hosts.filter { choices[$0] == nil } }
    var denied: [String] { hosts.filter { choices[$0] == .decline } }
    var report: RoomCommand.Object {
        var fields: RoomCommand.Object = ["allowed": allowed, "pending": pending, "denied": denied]
        if !pending.isEmpty { fields["note"] = "Waiting for the owner on this iPad. Only approved HTTPS data requests can run." }
        return fields
    }

    mutating func decide(_ choice: Choice, hosts requested: [String], revision expected: UUID) throws {
        guard revision == expected, !requested.isEmpty, requested.allSatisfy(hosts.contains) else {
            throw RoomFailure("Permission request changed")
        }
        for host in requested { choices[host] = choice }
    }
}

/// Native fetch input. No inherited cookies, arbitrary headers, fragments, ports or user info.
struct WidgetDestination: Equatable {
    let host: String
    let target: String

    init(_ text: String, allowed: [String]) throws {
        guard text.utf8.count <= 4096, text.lowercased().hasPrefix("https://"),
              text.utf8.allSatisfy({ (33...126).contains($0) }), !text.contains("\\"),
              let parts = URLComponents(string: text), parts.user == nil, parts.password == nil,
              parts.fragment == nil, parts.port == nil || parts.port == 443,
              let raw = parts.host?.lowercased(), let checked = try? WidgetHost.canonical(raw),
              allowed.contains(checked) else { throw WidgetHost.blocked }
        let authority = text.dropFirst(8).prefix { !"/?#".contains($0) }.lowercased()
        guard authority == checked || authority == checked + ":443" else { throw WidgetHost.blocked }
        let path = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
        guard path.first == "/", !path.hasPrefix("//") else { throw WidgetHost.blocked }
        self.host = checked
        self.target = path + (parts.percentEncodedQuery.map { "?" + $0 } ?? "")
    }
}
