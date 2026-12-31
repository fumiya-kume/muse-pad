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

/// Only unanswered requests have a deadline. Neither a poll nor a delayed
/// confirmation can start a new interval for the same question.
struct CompanionCallQuestion: Equatable {
    static let maximum = Duration.seconds(15 * 60)

    static func guidance(in language: CabinLanguage = .current) -> String {
        language.select(
            "Keep Phone settings on iPad and MusePad on iPhone open until sharing starts. Pending requests expire after 15 minutes, or sooner if you chose a shorter time under “Rest after” on iPad.",
            "共有が始まるまで、iPadの「スマートフォン」設定とiPhoneのMusePadを開いたままにしてください。確認待ちの依頼は15分後、iPadの自動休止がそれより短い場合はその時間で終了します。",
            "共享开始前，请保持 iPad 的“手机”设置和 iPhone 上的 MusePad 打开。待确认的请求会在 15 分钟后到期。如果 iPad 自动休息的间隔较短，就按较短的时间到期。",
            "分享開始前，請保持 iPad 的「手機」設定與 iPhone 上的 MusePad 開啟。待確認的要求會在 15 分鐘後到期。如果 iPad 自動休息的間隔較短，就以較短的時間為準。")
    }

    let id: UUID
    let settings: UUID?
    private(set) var deadline: ContinuousClock.Instant

    // The previous receipt can precede a new question, but only while the
    // connection still has a live lease. No absolute device times are sent.
    static let maximumMilliseconds = Int((maximum + NearbyWire.lease).components.seconds) * 1_000

    init(_ id: UUID, settings: UUID? = nil, at now: ContinuousClock.Instant, limit: Duration = CompanionCallQuestion.maximum) {
        self.id = id
        self.settings = settings
        deadline = now.advanced(by: min(limit, Self.maximum))
    }

    func current(in session: UUID?, at now: ContinuousClock.Instant) -> Bool {
        session == settings && now < deadline
    }

    mutating func limit(to time: ContinuousClock.Instant) {
        deadline = min(deadline, time)
    }

    /// The phone created its previous reply before the iPad received it.
    /// Measuring from that receipt includes the normal polling interval
    /// exactly once. Rounding down never adds time to the question.
    func apply(to frame: inout NearbyFrame, previousReceipt: ContinuousClock.Instant?,
               at now: ContinuousClock.Instant) {
        guard id == (frame.countScope ?? frame.pauseScope) else { return }
        if let previousReceipt, previousReceipt <= now, now < deadline,
           now < previousReceipt.advanced(by: NearbyWire.lease),
           deadline <= previousReceipt.advanced(by: Self.maximum + NearbyWire.lease) {
            let span = previousReceipt.duration(to: deadline).components
            let ms = span.seconds * 1_000 + span.attoseconds / 1_000_000_000_000_000
            if ms > 0, ms <= Int64(Self.maximumMilliseconds) {
                frame.callQuestionMilliseconds = Int(ms)
                return
            }
        }
        // Never send a new unbounded request because the deadline expired
        // during poll construction. A count expiry leaves activity alone.
        if id == frame.countScope { frame.countScope = nil }
        else { frame.pauseScope = nil }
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

    private(set) var question: CompanionCallQuestion?
    private var tapped: ContinuousClock.Instant?
    var checking: Bool { tapped != nil }
    var respondingScope: UUID? { approved || question?.id == scope ? scope : nil }

    mutating func update(_ requested: UUID?, at now: ContinuousClock.Instant = .now) {
        guard requested != scope else { return }
        self = Self()
        scope = requested
        if let requested { question = CompanionCallQuestion(requested, at: now) }
    }

    mutating func allow(_ request: UUID, at now: ContinuousClock.Instant = .now) {
        guard request == scope, !withdrawn, let question, question.id == request, now < question.deadline else { return }
        discardQuestion()
        approved = true
    }

    mutating func stop(_ request: UUID) {
        guard request == scope, approved || question?.id == request else { return }
        discardQuestion()
        approved = false
        withdrawn = true
        updateCounts(nil)
    }

    mutating func updateCounts(_ request: UUID?, at now: ContinuousClock.Instant = .now) {
        let next = approved && request != scope ? request : nil
        guard countScope != next else { return }
        discardQuestion()
        countScope = next
        countsApproved = false
        countsWithdrawn = false
        if let next { question = CompanionCallQuestion(next, at: now) }
    }

    mutating func allowCounts(_ request: UUID, at now: ContinuousClock.Instant = .now) {
        guard approved, countScope == request, !countsWithdrawn,
              let question, question.id == request, now < question.deadline else { return }
        discardQuestion()
        countsApproved = true
    }

    mutating func stopCounts(_ request: UUID) {
        guard countScope == request, countsApproved || question?.id == request else { return }
        discardQuestion()
        countsApproved = false
        countsWithdrawn = true
    }

    private mutating func discardQuestion() {
        question = nil
        tapped = nil
    }

    mutating func expire(at now: ContinuousClock.Instant) {
        // Retain the old ID until the iPad withdraws it. A repeated packet
        // cannot reopen a timed-out prompt or turn silence into a refusal.
        if let question, now >= question.deadline { discardQuestion() }
    }

    mutating func confirm(_ request: UUID, at now: ContinuousClock.Instant) {
        expire(at: now)
        guard question?.id == request, tapped == nil else { return }
        tapped = now
    }

    /// A packet already in flight before the iPhone tap cannot confirm it.
    /// Wait for the iPad to read a reply sent after the tap and ask again.
    /// These two instants are both measured by the iPhone's own clock.
    @discardableResult
    mutating func poll(activity: UUID?, counts: UUID?, questionMilliseconds: Int? = nil,
                       previousReply: ContinuousClock.Instant, at now: ContinuousClock.Instant) -> CompanionCallQuestion? {
        update(activity, at: now)
        updateCounts(counts, at: now)
        if let questionMilliseconds, question != nil {
            guard question?.id == (counts ?? activity), previousReply <= now,
                  (1...CompanionCallQuestion.maximumMilliseconds).contains(questionMilliseconds) else {
                discardQuestion()
                return nil
            }
            // Both instants are on the phone's continuous clock. Using
            // receipt time here instead would add the whole transit delay.
            question?.limit(to: previousReply.advanced(by: .milliseconds(questionMilliseconds)))
        }
        expire(at: now)
        guard let question, let tapped else { return nil }
        guard previousReply < tapped.advanced(by: NearbyWire.responseLimit), now >= previousReply,
              now < previousReply.advanced(by: NearbyWire.responseLimit) else {
            discardQuestion()
            return nil
        }
        guard previousReply > tapped else { return nil }
        if question.id == scope { allow(question.id, at: now) }
        else { allowCounts(question.id, at: now) }
        return question
    }

    /// The first sample must follow the final check before the deadline.
    /// An interruption while creating the observer cannot turn a late poll
    /// into a grant. Only the new grant is subject to this check.
    mutating func checkFirstObservation(_ grant: CompanionCallQuestion?, at now: ContinuousClock.Instant) {
        guard let grant, now >= grant.deadline else { return }
        if grant.id == scope {
            approved = false
            updateCounts(nil)
        } else if grant.id == countScope { countsApproved = false }
    }

    func counts(_ sample: () -> CompanionCallCounts?) -> CompanionCallCounts? {
        guard approved, countScope != nil else { return nil }
        if countsWithdrawn { return .declined }
        guard countsApproved else { return question?.id == countScope ? .waiting : nil }
        guard let counts = sample(), counts.sampled else { return nil }
        return counts
    }

    var allowsActivity: Bool { approved && scope != nil }

    func activity(_ sample: () -> Bool?) -> Bool? {
        guard allowsActivity else { return nil }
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

    private(set) var question: CompanionCallQuestion?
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

    mutating func request(settings: UUID? = nil, at now: ContinuousClock.Instant = .now,
                          limit: Duration = CompanionCallQuestion.maximum) {
        guard !blocking, scope == nil else { return }
        let request = UUID()
        scope = request
        question = CompanionCallQuestion(request, settings: settings, at: now, limit: limit)
        status = .requesting
    }

    var canRequestCounts: Bool { status == .listening && scope != nil && countScope == nil }
    var counts: CompanionCallCounts? { currentCounts(at: .now) }

    func currentCounts(at now: ContinuousClock.Instant) -> CompanionCallCounts? {
        guard status == .observed, countStatus == .sharing, let received,
              now >= received, now < received.advanced(by: NearbyWire.lease) else { return nil }
        return sample
    }

    mutating func requestCounts(settings: UUID? = nil, at now: ContinuousClock.Instant = .now,
                                limit: Duration = CompanionCallQuestion.maximum) {
        guard canRequestCounts else { return }
        let request = UUID()
        countScope = request
        question = CompanionCallQuestion(request, settings: settings, at: now, limit: limit)
        countStatus = .requesting
    }

    /// A count question may end during a live call. Never discard the
    /// separate activity permission, the card or the audio interlock.
    mutating func cancelQuestion(_ request: UUID) {
        guard question?.id == request else { return }
        if request == countScope { endCounts(.off) }
        else if request == scope { withdraw() }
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
        if question?.id == countScope { question = nil }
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
        question = nil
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
        if let question, now >= question.deadline { cancelQuestion(question.id) }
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
        if question?.id == requested { question = nil }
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
