import Foundation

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

    mutating func takeWake(status: Int?, vm: String?) -> String? {
        guard wakeRequested, let vm, let status, [502, 503, 504].contains(status) else { return nil }
        wakeRequested = false
        return vm
    }
}
