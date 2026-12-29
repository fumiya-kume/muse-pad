#if os(iOS) || os(macOS) || os(Linux)
import Foundation

enum RoomHostDecision: String, Codable, CaseIterable {
    case deny, once, always
}

/// An answer applies only to the exact widget revision that the owner saw.
struct RoomHostRequest: Identifiable, Equatable {
    let id: UUID
    let name: String
    let hosts: [String]
}

struct RoomWidgetHosts: Equatable, Codable {
    let requested: [String]
    private var decisions: [String: RoomHostDecision] = [:]

    init(_ requested: [String], previous: RoomWidgetHosts? = nil) {
        self.requested = requested
        for host in requested {
            if let answer = previous?.decisions[host], answer != .once { decisions[host] = answer }
        }
    }

    func decision(for host: String) -> RoomHostDecision? { decisions[host] }
    var pending: [String] { requested.filter { decisions[$0] == nil } }
    var allowed: [String] { requested.filter { decisions[$0] == .always || decisions[$0] == .once } }
    var report: [String: [String]] {
        ["allowed": allowed, "denied": requested.filter { decisions[$0] == .deny }, "pending": pending]
    }

    mutating func set(_ answer: RoomHostDecision, for hosts: [String]) {
        for host in hosts where requested.contains(host) { decisions[host] = answer }
    }

    /// The widget never supplies a URLSession request directly. Only a GET to an approved
    /// DNS name on the default TLS port may leave its private resource handler.
    func permits(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        return Self.publicName(host) && allowed.contains(host)
    }

    static func parse(_ raw: Any?) throws -> [String] {
        if raw == nil || raw is NSNull { return [] }
        let items: [String]
        if let array = raw as? [String] { items = array }
        else if let text = raw as? String { items = text.components(separatedBy: ",") }
        else { throw RoomIssue("hosts must be a list of public DNS names.") }

        var result = [String]()
        for item in items {
            var host = item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if host.isEmpty { continue }
            if host.contains("://") {
                guard let url = URL(string: host), let scheme = url.scheme, ["https", "http"].contains(scheme),
                      url.user == nil, url.password == nil, let domain = url.host else {
                    throw RoomIssue("Use a public DNS name without credentials.")
                }
                host = domain
            }
            if host.hasSuffix(".") { host.removeLast() }
            guard publicName(host) else { throw RoomIssue("Only public DNS names are accepted. Local names and IP addresses are blocked.") }
            if !result.contains(host) { result.append(host) }
            guard result.count <= 8 else { throw RoomIssue("Use at most eight hosts per widget.") }
        }
        return result
    }

    private static func publicName(_ host: String) -> Bool {
        let local = ["local", "localdomain", "localhost", "internal", "lan", "home", "home.arpa", "onion"]
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard (3...253).contains(host.utf8.count), labels.count >= 2, let suffix = labels.last,
              suffix.utf8.count >= 2, suffix.utf8.allSatisfy({ (97...122).contains($0) }),
              !local.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return false }
        return labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && !label.hasPrefix("-") && !label.hasSuffix("-") &&
                label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }
}
#endif
