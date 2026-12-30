import Foundation

/// Both the service API and the control stream use HTTP Retry-After.
/// Parse delta-seconds without overflow and honor HTTP dates in UTC.
enum LinkRetryAfter {
    static func parse(_ header: String?, now: Date = Date()) -> TimeInterval? {
        guard let raw = header?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if raw.utf8.allSatisfy({ (48...57).contains($0) }) {
            return TimeInterval(raw.utf8.reduce(0) { min(3600, $0 * 10 + Int($1 - 48)) })
        }
        guard raw.utf8.count <= 64 else { return nil }
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.isLenient = false
        for format in ["EEE, dd MMM yyyy HH:mm:ss 'GMT'", "EEEE, dd-MMM-yy HH:mm:ss 'GMT'",
                       "EEE MMM d HH:mm:ss yyyy"] {
            date.dateFormat = format
            if let target = date.date(from: raw) {
                return min(3600, max(0, target.timeIntervalSince(now)))
            }
        }
        return nil
    }
}

/// A tap can interrupt ordinary backoff, never a live handshake, a wake
/// request already on the wire, or a mandatory server cooldown. Repeated
/// taps during the same attempt express at most one request to wake the VM.
struct LinkReconnect {
    private var waiting = false
    private var wakeRequested = false
    private var nextManualStart = Date.distantPast

    mutating func request(running: Bool, deadline: Date, now: Date = Date()) -> Bool {
        wakeRequested = true
        if running && (!waiting || now < deadline || now < nextManualStart) { return false }
        nextManualStart = now.addingTimeInterval(2)
        waiting = false
        return true
    }

    mutating func attempt() { waiting = false }
    mutating func wait() { waiting = true }

    mutating func takeWake(status: Int?, vm: String?, retry: TimeInterval? = nil) -> String? {
        guard wakeRequested, let vm, let status, [502, 503, 504].contains(status),
              status != 503 || retry == nil else { return nil }
        wakeRequested = false
        return vm
    }
}
