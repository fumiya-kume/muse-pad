import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Keep civil time for records and HTTP dates. All intervals use a clock
/// which runs while the iPad sleeps and is independent of clock corrections.
struct LinkInstant: Equatable {
    let wall: Date
    let elapsed: TimeInterval

    #if canImport(Darwin)
    private static let secondsPerTick: Double = {
        var scale = mach_timebase_info_data_t()
        _ = mach_timebase_info(&scale)
        return Double(scale.numer) / Double(scale.denom) / 1_000_000_000
    }()
    #endif

    static var uptime: TimeInterval {
        #if canImport(Darwin)
        return Double(mach_continuous_time()) * secondsPerTick
        #else
        return ProcessInfo.processInfo.systemUptime
        #endif
    }
}

/// Stored in the same protected registration as the operation. Across a
/// device reboot the new uptime is a lower bound on elapsed time. If a
/// restart is indistinguishable, subtracting the former uptime is conservative.
struct LinkCooldown: Codable, Equatable {
    let start: TimeInterval
    let duration: TimeInterval

    // A stored notification may predate elapsed-time tracking. Convert its
    // remaining civil interval just once, then keep the same bound on disk.
    static func restoredRetry(_ stored: Self?, deadline: Date?, at now: LinkInstant) -> Self? {
        if let stored { return stored.restored(at: now.elapsed) }
        guard let deadline else { return nil }
        let seconds = min(3600, deadline.timeIntervalSince(now.wall))
        guard seconds > 0 else { return nil }
        return Self(start: now.elapsed, duration: seconds)
    }

    var isValidRetry: Bool {
        start.isFinite && start >= 0 && duration > 0 && duration <= 3600
    }

    func restored(at time: TimeInterval) -> Self {
        start > time ? Self(start: 0, duration: duration) : self
    }

    func remaining(at time: TimeInterval) -> TimeInterval {
        let age = time >= start ? time - start : time
        return max(0, duration - max(0, age))
    }
}

/// Both the service API and the control stream use HTTP Retry-After.
/// Parse delta-seconds without overflow and honor HTTP dates in UTC.
enum LinkRetryAfter {
    static func parse(_ header: String?, responseDate: String? = nil, now: Date = Date()) -> TimeInterval? {
        guard let raw = header?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if raw.utf8.allSatisfy({ (48...57).contains($0) }) {
            return TimeInterval(raw.utf8.reduce(0) { min(3600, $0 * 10 + Int($1 - 48)) })
        }
        guard let target = httpDate(raw) else { return nil }
        // Both timestamps came from one response. A corrected device clock
        // cannot shorten the server's requested interval between them.
        return min(3600, max(0, target.timeIntervalSince(httpDate(responseDate) ?? now)))
    }

    private static func httpDate(_ header: String?) -> Date? {
        guard let raw = header?.trimmingCharacters(in: .whitespaces), !raw.isEmpty, raw.utf8.count <= 64 else {
            return nil
        }
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.isLenient = false
        for format in ["EEE, dd MMM yyyy HH:mm:ss 'GMT'", "EEEE, dd-MMM-yy HH:mm:ss 'GMT'",
                       "EEE MMM d HH:mm:ss yyyy"] {
            date.dateFormat = format
            if let value = date.date(from: raw) { return value }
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
    private var nextManualStart = TimeInterval.zero

    mutating func request(running: Bool, deadline: TimeInterval, now: TimeInterval = LinkInstant.uptime) -> Bool {
        wakeRequested = true
        if running && (!waiting || now < deadline || now < nextManualStart) { return false }
        nextManualStart = now + 2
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
    private var verified: TimeInterval?
    private var checkAfter = TimeInterval.zero
    private var expediteAfter = TimeInterval.zero

    mutating func lost() { verified = nil }

    func delay(at time: TimeInterval) -> TimeInterval {
        max(0, max(checkAfter, expediteAfter) - time)
    }

    mutating func beginCheck(at time: TimeInterval) -> Bool {
        guard delay(at: time) == 0 else { return false }
        checkAfter = time + 10
        return true
    }

    mutating func confirmed(at time: TimeInterval) { verified = time }

    mutating func expedite(waiting: Bool, deadline: TimeInterval, at time: TimeInterval) -> Bool {
        guard let proof = verified else { return false }
        guard (0...120).contains(time - proof) else { verified = nil; return false }
        guard waiting, time >= deadline, time >= expediteAfter else { return false }
        verified = nil
        expediteAfter = time + 10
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
