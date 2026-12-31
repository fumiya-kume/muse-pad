import Foundation

/// iPad → iPhone. The offer and each keepalive contain no destination.
/// Only a one-shot disclosure packet may carry a normalized number.
struct CompanionDialRequest: Codable, Equatable {
    enum Step: Int, Codable { case offer, check, disclose, release, pick, approveSelection }
    let id: UUID
    let step: Step
    let milliseconds: Int
    var number: String?

    enum CodingKeys: String, CodingKey {
        case id = "i", step = "s", milliseconds = "t", number = "n"
    }

    var valid: Bool {
        guard (1...40_000).contains(milliseconds) else { return false }
        if step == .disclose {
            guard let number else { return false }
            return PhoneDestination.forCompanion(number) != nil
        }
        return number == nil
    }
}

/// iPhone → iPad. Exactly one authenticated response per poll. Only a
/// local, explicit picker consent may accompany a new number. A destination
/// received from iPad is never echoed, even during a simultaneous note.
enum CompanionDialReply: Int, Codable {
    case supported, waiting, reveal, reviewing, open, declined, unavailable, accepted, expired, selected
}

/// The iPad keeps its first confirmation deadline and both clocks. A
/// timeout, rejection or an ambiguous write never retries a disclosure.
struct CompanionDialOffer: Equatable {
    enum State {
        case ready, waiting, verifyingNumber, disclosing, reviewing, verifyingOpen, releasing, sent
        case picking, confirmingSelection, approvingSelection
    }
    enum Action: Equatable { case wait, checkNumber, checkOpen, reject, timeout, cancel }
    enum Receipt: Equatable { case received, declined, expired, unknown }
    let id = UUID()
    let created: Date
    let limit: ContinuousClock.Instant
    let picksNumber: Bool
    private(set) var selection: PhoneDestination?
    private(set) var state = State.ready
    private(set) var awaitingReceipt = false

    init(created: Date, limit: ContinuousClock.Instant, picksNumber: Bool = false) {
        self.created = created
        self.limit = limit
        self.picksNumber = picksNumber
    }

    mutating func receiveSelection(_ number: String, for request: UUID, date: Date,
                                   at now: ContinuousClock.Instant) -> Bool {
        guard picksNumber, request == id, state == .picking, selection == nil,
              remaining(date: date, at: now) > 0,
              let destination = PhoneDestination.forCompanion(number) else { return false }
        selection = destination
        state = .confirmingSelection
        return true
    }

    mutating func approveSelection(_ number: String, for request: UUID, date: Date,
                                   at now: ContinuousClock.Instant) -> Bool {
        guard picksNumber, request == id, state == .confirmingSelection, selection?.number == number,
              remaining(date: date, at: now) > 0,
              PhoneDestination.forCompanion(number) != nil else { return false }
        state = .approvingSelection
        return true
    }

    func remaining(date: Date, at now: ContinuousClock.Instant) -> Int {
        let left = 40 - date.timeIntervalSince(created)
        guard left.isFinite, left > 0, left <= 40, now < limit else { return 0 }
        let duration = now.duration(to: limit).components
        guard duration.seconds >= 0, duration.seconds <= 40 else { return 0 }
        let ticks = duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000
        return min(Int(left * 1000), Int(ticks))
    }

    mutating func packet(number: String?, date: Date, at now: ContinuousClock.Instant) -> CompanionDialRequest? {
        let ms = remaining(date: date, at: now)
        guard ms > 0 else { return nil }
        if picksNumber {
            guard number == nil else { return nil }
            if state != .ready && state != .picking {
                guard let selection, PhoneDestination.forCompanion(selection.number) == selection else { return nil }
            }
        } else {
            guard let number, PhoneDestination.forCompanion(number) != nil else { return nil }
        }
        let step: CompanionDialRequest.Step
        switch state {
        case .ready:
            step = picksNumber ? .pick : .offer
            state = picksNumber ? .picking : .waiting
        case .approvingSelection: step = .approveSelection; state = .reviewing
        case .disclosing: step = .disclose; state = .reviewing
        case .releasing: step = .release; state = .sent
        case .sent: return nil
        default: step = .check
        }
        return CompanionDialRequest(id: id, step: step, milliseconds: ms, number: step == .disclose ? number : nil)
    }

    mutating func reply(_ response: CompanionDialReply?) -> Action {
        switch response {
        case .waiting where state == .waiting || state == .picking ||
            state == .confirmingSelection || state == .approvingSelection: return .wait
        case .reveal where state == .waiting:
            state = .verifyingNumber
            return .checkNumber
        case .reveal where state == .verifyingNumber || state == .disclosing: return .wait
        case .reviewing where state == .reviewing: return .wait
        case .open where state == .reviewing:
            state = .verifyingOpen
            return .checkOpen
        case .open where state == .verifyingOpen || state == .releasing: return .wait
        case .declined: return .reject
        case .expired: return .timeout
        default: return .cancel
        }
    }

    mutating func verified(_ action: Action) {
        if state == .verifyingNumber && action == .checkNumber { state = .disclosing }
        if state == .verifyingOpen && action == .checkOpen { state = .releasing }
    }

    // The first read of the release reply is the last action the iPad can
    // authorize. Its result can settle this request, never authorize another.
    mutating func beginFinalRead(_ request: UUID, date: Date, at now: ContinuousClock.Instant) -> Bool {
        guard request == id, state == .sent, !awaitingReceipt,
              remaining(date: date, at: now) > 0 else { return false }
        awaitingReceipt = true
        return true
    }

    func receipt(_ response: CompanionDialReply?, for request: UUID) -> Receipt? {
        guard awaitingReceipt, request == id else { return nil }
        switch response {
        case .accepted: return .received
        case .declined: return .declined
        case .expired: return .expired
        default: return .unknown
        }
    }
}

/// Volatile, for one verified connection only. The previous phone reply
/// predates the iPad's poll. Starting from that instant bounds the remaining
/// time without trusting equal wall clocks or adding the transit delay.
struct CompanionDialInbox: Equatable {
    typealias Instant = ContinuousClock.Instant
    enum Picking { case offered, choosing, preview, permitted, shared }
    private(set) var picking: Picking?
    private(set) var id: UUID?
    private(set) var state = CompanionDialReply.supported
    private(set) var number: String?
    private(set) var deadline: Instant?
    private var refreshBy: Instant?
    private var retired: UUID?

    mutating func receive(_ request: CompanionDialRequest?, anchor: Instant, at now: Instant) -> CompanionDialReply {
        guard let request else {
            clear(.supported)
            return state
        }
        guard request.valid, anchor <= now else { clear(.unavailable); return state }
        let proposed = anchor.advanced(by: .milliseconds(request.milliseconds))
        if id == nil {
            guard retired != request.id else { return state == .supported ? .unavailable : state }
            guard request.step == .offer || request.step == .pick else { return .unavailable }
            id = request.id
            picking = request.step == .pick ? .offered : nil
            state = .waiting
            deadline = proposed
        } else {
            guard request.id == id, let limit = deadline, request.step != .offer, request.step != .pick else {
                clear(.unavailable)
                return state
            }
            guard current(request.id, at: now) else { return state }
            deadline = min(limit, proposed)
        }
        refreshBy = now.advanced(by: .seconds(2))
        guard current(request.id, at: now) else { return state }
        switch request.step {
        case .offer, .pick, .check: break
        case .approveSelection:
            guard picking == .shared, state == .waiting, number != nil else { clear(.unavailable); return state }
            state = .reviewing
        case .disclose:
            guard picking == nil, state == .reveal else { clear(.unavailable); return state }
            number = request.number
            state = .reviewing
        case .release:
            guard state == .open, number != nil else { clear(.unavailable); return state }
            state = .accepted
        }
        return state
    }

    mutating func beginPicking(_ request: UUID, at now: Instant) {
        guard current(request, at: now), state == .waiting, picking == .offered else { return }
        picking = .choosing
    }

    mutating func pick(_ request: UUID, number raw: String, at now: Instant) {
        guard current(request, at: now), state == .waiting, picking == .choosing else { return }
        guard let candidate = PhoneDestination(raw), let safe = PhoneDestination.forCompanion(candidate.number) else {
            clear(.unavailable)
            return
        }
        number = safe.number
        picking = .preview
    }

    mutating func share(_ request: UUID, number selected: String, at now: Instant) {
        guard current(request, at: now), state == .waiting, picking == .preview,
              number == selected, PhoneDestination.forCompanion(selected) != nil else { return }
        picking = .permitted
    }

    /// Consume once, when sealing the reply to the matching authenticated
    /// poll. Failed delivery never returns to a resendable state.
    mutating func takeSelection(_ request: UUID, at now: Instant) -> String? {
        guard current(request, at: now), state == .waiting, picking == .permitted,
              let number, PhoneDestination.forCompanion(number) != nil else { return nil }
        picking = .shared
        return number
    }

    mutating func show(_ request: UUID, at now: Instant) {
        guard current(request, at: now), state == .waiting, picking == nil else { return }
        state = .reveal
    }

    mutating func open(_ request: UUID, at now: Instant) {
        guard current(request, at: now), state == .reviewing, let deadline else { return }
        self.deadline = min(deadline, now.advanced(by: .seconds(3)))
        state = .open
    }

    mutating func consume(_ request: UUID, at now: Instant) -> PhoneDestination? {
        guard current(request, at: now), state == .accepted, let number else { return nil }
        clear(.unavailable)
        return PhoneDestination.forCompanion(number)
    }

    mutating func cancel(_ request: UUID, declined: Bool = false) {
        guard id == request else { return }
        clear(declined ? .declined : .unavailable)
    }

    @discardableResult
    mutating func current(_ request: UUID, at now: Instant) -> Bool {
        guard id == request else { return false }
        guard let deadline, now < deadline else { clear(.expired); return false }
        guard let refreshBy, now < refreshBy else { clear(.unavailable); return false }
        return true
    }

    private mutating func clear(_ end: CompanionDialReply) {
        if let id { retired = id }
        id = nil
        deadline = nil
        refreshBy = nil
        number = nil
        picking = nil
        state = end
    }
}
