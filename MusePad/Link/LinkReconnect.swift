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
    var isWaiting: Bool { waiting }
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

/// A path change can trigger a check. Only a response from the configured
/// service can shorten a wait. A proof can be consumed at most once.
struct LinkNetworkRecovery {
    private var verified: Date?
    private var checkAfter = Date.distantPast
    private var expediteAfter = Date.distantPast

    mutating func lost() { verified = nil }

    func delay(at time: Date) -> TimeInterval {
        max(0, max(checkAfter, expediteAfter).timeIntervalSince(time))
    }

    mutating func beginCheck(at time: Date) -> Bool {
        guard delay(at: time) == 0 else { return false }
        checkAfter = time.addingTimeInterval(10)
        return true
    }

    mutating func confirmed(at time: Date) { verified = time }

    mutating func expedite(waiting: Bool, deadline: Date, at time: Date) -> Bool {
        guard let proof = verified else { return false }
        guard (0...120).contains(time.timeIntervalSince(proof)) else { verified = nil; return false }
        guard waiting, time >= deadline, time >= expediteAfter else { return false }
        verified = nil
        expediteAfter = time.addingTimeInterval(10)
        return true
    }
}

struct LinkSuspension: Error, Equatable {
    let vm: String
}

struct LinkSuspendedPoll {
    private var next: TimeInterval = 15
    mutating func delay() -> TimeInterval {
        defer { next = min(120, next * 2) }
        return next
    }
}

/// A prepared socket is private to one admission. Preparing on demand
/// avoids leaving an idle connection or reusing metadata from earlier calls.
struct LinkMediaPreparation {
    let scope: String
    let vm: String
    let call: String
    let revision: UUID
    let checked: Date
    private(set) var taken = false

    func matches(scope: String, vm: String, call: String, revision: UUID, at now: Date) -> Bool {
        self.scope == scope && self.vm == vm && self.call == call && self.revision == revision &&
            (0...1_500).contains(now.timeIntervalSince(checked))
    }

    mutating func take(scope: String, vm: String, call: String, revision: UUID,
                       connected: Bool, admitted: Bool, at now: Date) -> Bool {
        guard !taken else { return false }
        taken = true
        return connected && !admitted &&
            matches(scope: scope, vm: vm, call: call, revision: revision, at: now)
    }
}

struct LinkMediaRetry {
    private var retried = false
    mutating func reserve(_ error: Error, manual: Bool, admitted: Bool) -> Bool {
        guard !retried, manual, !admitted else { return false }
        switch error {
        case LinkFailure.http(let code, let delay):
            guard [401, 403, 502, 503, 504].contains(code), code != 503 || delay == nil else { return false }
        case LinkFailure.timeout, LinkFailure.closed, is LinkSuspension:
            break
        case let reason as URLError:
            guard [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(reason.code) else { return false }
        default: return false
        }
        retried = true
        return true
    }
}
