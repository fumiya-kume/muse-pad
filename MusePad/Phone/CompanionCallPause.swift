import Foundation

/// iPhone consent is tied to one request on the authenticated connection.
/// An old prompt, or a new request from the same iPad, cannot inherit it.
struct CompanionCallConsent: Equatable {
    private(set) var scope: UUID?
    private(set) var approved = false
    private(set) var withdrawn = false

    mutating func update(_ requested: UUID?) {
        guard requested != scope else { return }
        self = Self()
        scope = requested
    }

    mutating func allow(_ request: UUID) {
        guard request == scope, !withdrawn else { return }
        approved = true
    }

    mutating func stop(_ request: UUID) {
        guard request == scope, approved else { return }
        approved = false
        withdrawn = true
    }

    func activity(_ sample: () -> Bool?) -> Bool? {
        guard approved, scope != nil else { return nil }
        return sample()
    }
}

/// iPad audio interlock. Never stored, exported as a call, or used as
/// evidence of a caller, an answered call or a confirmed end.
struct CompanionCallPause: Equatable {
    enum Status: Equatable {
        case off, requesting, unsupported, waiting, listening, observed, checking, manual
    }

    private(set) var status = Status.off
    private(set) var scope: UUID?
    private(set) var pause: UUID?
    private var emptySince: ContinuousClock.Instant?
    private var hidden = false

    var blocking: Bool { pause != nil }
    var card: UUID? { hidden ? nil : pause }
    var manual: UUID? { status == .manual ? pause : nil }

    mutating func request() {
        guard !blocking, scope == nil else { return }
        scope = UUID()
        status = .requesting
    }

    /// Check consent again at publication. A missing value while waiting
    /// indicates that the phone has not opted in. Once observation starts,
    /// the same omission is a loss of permission, never an idle sample.
    mutating func receive(_ frame: NearbyFrame, requested: UUID, at now: ContinuousClock.Instant) {
        guard scope == requested else { return }
        guard frame.accepted, frame.valid(fromTablet: false), frame.pauseScope == requested else {
            let probing = status == .requesting
            withdraw()
            if probing { status = .unsupported }
            return
        }
        guard let activity = frame.callActivity else {
            if status == .requesting || status == .waiting { status = .waiting }
            else { withdraw() }
            return
        }
        if activity {
            if !blocking { pause = UUID(); hidden = false }
            status = .observed
            emptySince = nil
        } else if let emptySince {
            // A transient empty snapshot must not reopen audio between
            // calls or while the system changes routes.
            guard now >= emptySince.advanced(by: .seconds(8)) else { return }
            pause = nil
            hidden = false
            self.emptySince = nil
            status = .listening
        } else if blocking {
            emptySince = now
            status = .checking
        } else {
            status = .listening
        }
    }

    mutating func hide(_ id: UUID) {
        if pause == id { hidden = true }
    }

    /// Replace the observation with a local pause. No phone permission,
    /// incoming result or previous dismissal can release this pause.
    mutating func withdraw() {
        guard status != .manual else { return }
        let needsDecision = blocking
        self = Self()
        if needsDecision {
            pause = UUID()
            status = .manual
        }
    }

    mutating func resume(_ id: UUID) {
        guard manual == id else { return }
        self = Self()
    }

    static func interval(for frame: NearbyFrame, requested: UUID?, current: UUID?, noteDelay: Duration) -> Duration {
        guard let requested, current == requested, frame.pauseScope == requested, frame.callActivity != nil else {
            return noteDelay
        }
        return min(.milliseconds(500), noteDelay)
    }
}
