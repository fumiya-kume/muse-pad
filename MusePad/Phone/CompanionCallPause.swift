import Foundation

/// One current aggregate. Waiting and declining are consent responses, never
/// observations of an idle phone. No per-call identifiers or timestamps.
struct CompanionCallCounts: Equatable, Codable {
    private enum Kind: Equatable { case sample, waiting, declined }
    private let kind: Kind
    private(set) var incoming = 0
    private(set) var outgoing = 0
    private(set) var connected = 0
    private(set) var held = 0

    init() { kind = .sample }
    private init(_ kind: Kind) { self.kind = kind }
    static let waiting = Self(.waiting)
    static let declined = Self(.declined)

    var total: Int { incoming + outgoing + connected + held }
    var sampled: Bool { kind == .sample && total <= 99 }

    mutating func observe(outgoing: Bool, connected: Bool, held: Bool, ended: Bool) {
        // Crossing the wire limit invalidates the entire sample. Publishing
        // a truncated total would give a false count and hide later arrivals.
        guard sampled, !ended else { return }
        if held { self.held += 1 }
        else if connected { self.connected += 1 }
        else if outgoing { self.outgoing += 1 }
        else { incoming += 1 }
    }

    func matches(activity: Bool) -> Bool {
        kind != .sample || (sampled && (total > 0) == activity)
    }

    // At most 13 bytes for the array, including punctuation. This also
    // fits alongside a full note, call activity and a selected number.
    func encode(to encoder: Encoder) throws {
        var values = encoder.singleValueContainer()
        switch kind {
        case .waiting: try values.encode([Int]())
        case .declined: try values.encode([-1])
        case .sample:
            guard sampled else { throw NearbyWire.Problem.invalid }
            try values.encode([incoming, outgoing, connected, held])
        }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.singleValueContainer().decode([Int].self)
        if values.isEmpty { self.init(.waiting); return }
        if values == [-1] { self.init(.declined); return }
        guard values.count == 4, values.allSatisfy({ (0...99).contains($0) }),
              values.reduce(0, +) <= 99 else { throw NearbyWire.Problem.invalid }
        self.init()
        incoming = values[0]
        outgoing = values[1]
        connected = values[2]
        held = values[3]
    }
}

/// iPhone consent is tied to one request on the authenticated connection.
/// An old prompt, or a new request from the same iPad, cannot inherit it.
struct CompanionCallConsent: Equatable {
    private(set) var scope: UUID?
    private(set) var approved = false
    private(set) var withdrawn = false
    private(set) var countScope: UUID?
    private(set) var countsApproved = false
    private(set) var countsWithdrawn = false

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
        updateCounts(nil)
    }

    mutating func updateCounts(_ request: UUID?) {
        let next = approved && request != scope ? request : nil
        guard countScope != next else { return }
        countScope = next
        countsApproved = false
        countsWithdrawn = false
    }

    mutating func allowCounts(_ request: UUID) {
        guard approved, countScope == request, !countsWithdrawn else { return }
        countsApproved = true
    }

    mutating func stopCounts(_ request: UUID) {
        guard countScope == request else { return }
        countsApproved = false
        countsWithdrawn = true
    }

    func counts(_ sample: () -> CompanionCallCounts?) -> CompanionCallCounts? {
        guard approved, countScope != nil else { return nil }
        if countsWithdrawn { return .declined }
        guard countsApproved else { return .waiting }
        guard let counts = sample(), counts.sampled else { return nil }
        return counts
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

    enum CountStatus: Equatable {
        case off, requesting, waiting, sharing, unsupported, stopped
    }

    private(set) var status = Status.off
    private(set) var scope: UUID?
    private(set) var pause: UUID?
    private var emptySince: ContinuousClock.Instant?
    private var hidden = false
    private(set) var countScope: UUID?
    private(set) var countStatus = CountStatus.off
    private var sample: CompanionCallCounts?
    private var received: ContinuousClock.Instant?
    private var arrivalCard: UUID?

    var blocking: Bool { pause != nil }
    var card: UUID? { card(at: .now) }

    func card(at now: ContinuousClock.Instant) -> UUID? {
        if !hidden { return pause }
        return currentCounts(at: now) == nil ? nil : arrivalCard
    }

    var manual: UUID? { status == .manual ? pause : nil }

    mutating func request() {
        guard !blocking, scope == nil else { return }
        scope = UUID()
        status = .requesting
    }

    var canRequestCounts: Bool { status == .listening && scope != nil && countScope == nil }
    var counts: CompanionCallCounts? { currentCounts(at: .now) }

    func currentCounts(at now: ContinuousClock.Instant) -> CompanionCallCounts? {
        guard status == .observed, countStatus == .sharing, let received,
              now >= received, now < received.advanced(by: NearbyWire.lease) else { return nil }
        return sample
    }

    mutating func requestCounts() {
        guard canRequestCounts else { return }
        countScope = UUID()
        countStatus = .requesting
    }

    mutating func stopCounts(_ request: UUID) {
        guard countScope == request else { return }
        endCounts(.off)
    }

    private mutating func clearSample() {
        sample = nil
        received = nil
        arrivalCard = nil
    }

    private mutating func endCounts(_ reason: CountStatus) {
        clearSample()
        countScope = nil
        countStatus = reason
    }

    /// The requesting ID is captured at the authenticated poll, not looked
    /// up again after the owner might have stopped and requested anew.
    private mutating func receiveCounts(_ reply: CompanionCallCounts?, requested: UUID?,
                                        at now: ContinuousClock.Instant) {
        guard let countScope else { return }
        guard countScope == requested else {
            // An earlier poll may already be in flight when a request begins.
            if countStatus == .sharing { endCounts(.stopped) }
            return
        }
        guard let reply else {
            endCounts(countStatus == .requesting ? .unsupported : .stopped)
            return
        }
        if reply == .waiting && countStatus != .sharing {
            countStatus = .waiting
            return
        }
        guard reply.sampled else { endCounts(.stopped); return }
        let old = currentCounts(at: now)
        if received != nil && old == nil { endCounts(.stopped); return }
        countStatus = .sharing
        guard reply.total > 0 else { clearSample(); return }

        // Do not infer a new arrival from a handover, a held call or a
        // missing report. The audio pause and its release are independent.
        if reply.total == 1 && reply.incoming == 0 {
            // Only a lone, non-ringing call remains. Honor the dismissal
            // even if another iPad card covered the entire extra arrival.
            // No prior count or identity is needed to retire this overlay.
            arrivalCard = nil
        } else if hidden, let old, reply.total > old.total, reply.incoming > old.incoming {
            arrivalCard = UUID()
        }
        sample = reply
        received = now
    }

    /// Check consent again at publication. A missing value while waiting
    /// indicates that the phone has not opted in. Once observation starts,
    /// the same omission is a loss of permission, never an idle sample.
    mutating func receive(_ frame: NearbyFrame, requested: UUID, requestedCounts: UUID? = nil,
                          at now: ContinuousClock.Instant) {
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
        receiveCounts(frame.callCounts, requested: requestedCounts, at: now)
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

    mutating func hide(_ id: UUID, at now: ContinuousClock.Instant = .now) {
        guard card(at: now) == id else { return }
        hidden = true
        arrivalCard = nil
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
