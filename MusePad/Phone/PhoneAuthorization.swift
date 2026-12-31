import Foundation

/// No preference object means restoration is not complete. Opening a gate is
/// independent of proving proximity and of authorizing that proof for access.
struct PhoneAdmission: Equatable {
    let conversationAllowed: Bool
    let ownerVerified: Bool

    init(preferences: PhonePreferences?, pinned: Bool, liveProof: Bool, passcode: Bool) {
        let present = pinned && liveProof
        conversationAllowed = preferences.map { !$0.requiresPhone || present } ?? false
        ownerVerified = passcode && present && preferences?.allowOwnerAccess == true
    }
}

struct PhoneLookupPermit {
    let ticket: UUID
    let identifiers: Set<String>

    func permits(_ active: UUID?, allowed: Set<String>, authorized: Bool) -> Bool {
        authorized && active == ticket && !identifiers.isEmpty && identifiers.count <= 32 && identifiers == allowed
    }
}

extension PhoneHistory {
    /// Compare the whole selected feed, including edits to an existing entry.
    /// A new record can move the old selection out of a limited response.
    func matches(_ other: PhoneHistory, for scope: PhoneScope?, at now: Date = .now) -> Bool {
        let earliest = now.addingTimeInterval(-Self.maximumAge)
        switch scope {
        case .notifications:
            return notices == other.notices && notices.allSatisfy { $0.time > earliest && $0.time <= now }
        case .calls:
            return calls == other.calls && calls.allSatisfy { $0.time > earliest && $0.time <= now }
        default:
            // Contact data must not be fetched to prepare a read request.
            return true
        }
    }
}

/// This snapshot is local to one pending disclosure. The recipient revision
/// changes even when a chat is switched away and then immediately restored.
struct PhoneReadPermit {
    struct State {
        var ticket: UUID?
        var owner: String?
        var recipient: UUID
        var preferences: PhonePreferences
        var history: PhoneHistory
        var passcode: Bool
        var trusted: Bool
        var nearby: Bool
    }

    let state: State
    let scope: PhoneScope
    let review: PhoneReview
    let approvedOnce: Bool

    func permits(_ now: State, admitted: Bool, contactsAllowed: Bool, date: Date = .now,
                 instant: ContinuousClock.Instant = .now) -> Bool {
        guard admitted, state.ticket != nil, state.ticket == now.ticket,
              state.owner != nil, state.owner == now.owner, state.recipient == now.recipient,
              state.passcode == now.passcode, state.trusted == now.trusted,
              !state.nearby || now.nearby, !now.trusted || now.nearby,
              state.preferences == now.preferences, !now.preferences.requiresPhone || now.nearby,
              review.operation?.readScope == scope, date >= review.created,
              date < review.deadline.addingTimeInterval(Double(review.measurementSeconds)),
              instant < review.limit.advanced(by: .seconds(review.measurementSeconds)) else { return false }
        switch now.preferences.reads[scope] {
        case .blocked: return false
        case .ask: guard approvedOnce else { return false }
        case .ongoing: break
        }
        switch scope {
        case .light, .proximity:
            // The owner, data revision, sample age and device session are
            // additionally checked by the environment provider at the write.
            return true
        case .contacts:
            return contactsAllowed && (1...32).contains(now.preferences.selectedContacts.count)
        case .notifications, .calls:
            return state.history.matches(now.history, for: scope, at: date)
        }
    }
}

struct PhoneReview: Identifiable {
    let id = UUID()
    let operation: PhoneOperation?
    let choices: [PhoneChoice]
    let created: Date
    let limit: ContinuousClock.Instant
    var locked: Bool
    var deadline: Date { created.addingTimeInterval(40) }
    var current: Bool {
        let now = Date.now
        return ContinuousClock.now < limit && now >= created && now < deadline
    }
    /// Applies after a valid answer only. The decision itself always expires
    /// at forty seconds, including when owner verification is in progress.
    var measurementSeconds: Int {
        switch operation {
        case .nearby: return 20
        case .nearbyLog, .lightNow, .lightLog: return 10
        default: return 0
        }
    }
    var local: Bool { operation == nil }

    init(operation: PhoneOperation?, choices: [PhoneChoice], locked: Bool,
         created: Date = .now, instant: ContinuousClock.Instant = ContinuousClock.now) {
        self.operation = operation
        self.choices = choices
        self.locked = locked
        self.created = created
        self.limit = instant.advanced(by: .seconds(40))
    }

    func permits(_ answer: PhoneAnswer, id: UUID, date: Date = .now,
                 instant: ContinuousClock.Instant = ContinuousClock.now) -> Bool {
        guard self.id == id, instant < limit, date >= created, date < deadline else { return false }
        if answer == .declined { return true }
        guard !locked else { return false }
        switch answer {
        case .once, .ongoing:
            return choices.isEmpty && operation?.readScope != nil
        case .dial(let selected):
            guard (1...8).contains(choices.count), choices.contains(selected) else { return false }
            if case .call? = operation { return choices.count == 1 }
            return local
        default: return false
        }
    }
}

enum PhoneAnswer: Equatable {
    case once, ongoing, dial(PhoneChoice), declined, timeout, cancelled, companion, unconfirmed

    init(receipt: CompanionDialOffer.Receipt) {
        switch receipt {
        case .received: self = .companion
        case .declined: self = .declined
        case .expired: self = .timeout
        case .unknown: self = .unconfirmed
        }
    }
}

/// Remember only the final destination shown on a remote dial card. Name
/// lookups, partial number matches, and permissions to disclose candidates
/// must never determine whether another call can be confirmed.
struct PhoneDialRefusals {
    private struct Entry {
        let numbers: Set<String>
        let answer: PhoneAnswer
        let until: ContinuousClock.Instant
    }

    private var entries = [Entry]()

    mutating func record(_ answer: PhoneAnswer, for review: PhoneReview,
                         at now: ContinuousClock.Instant = .now) {
        // A lost receipt can mean iOS already opened the dialer. Suppress
        // another remote prompt for that exact number just as for a refusal.
        guard answer == .declined || answer == .timeout || answer == .unconfirmed || answer == .companion,
              case .call? = review.operation,
              review.choices.count == 1, let choice = review.choices.first else { return }
        let numbers = PhoneDestination.keys(choice.destination.number)
        entries.removeAll { $0.until <= now || !$0.numbers.isDisjoint(with: numbers) }
        if entries.count >= 32 { entries.removeFirst() }
        entries.append(Entry(numbers: numbers, answer: answer, until: now.advanced(by: .seconds(120))))
    }

    mutating func decision(for destination: PhoneDestination,
                           at now: ContinuousClock.Instant = .now) -> PhoneAnswer? {
        entries.removeAll { $0.until <= now }
        let numbers = PhoneDestination.keys(destination.number)
        return entries.last { !$0.numbers.isDisjoint(with: numbers) }?.answer
    }
}

extension PhonePermissions {
    mutating func record(_ answer: PhoneAnswer, for scope: PhoneScope) {
        switch answer {
        case .declined, .timeout: self[scope] = .blocked
        case .ongoing:
            if self[scope] == .ask { self[scope] = .ongoing }
        case .once, .cancelled, .dial, .companion, .unconfirmed: break
        }
    }
}

#if os(iOS)
/// An old owner string may legitimately survive a failed vault read. Only a
/// verified registration with a settled owner/status pair can mount an archive.
enum PhoneRegistration: Equatable {
    case unavailable
    case verified(String?)

    init(_ link: RoomLinkState) {
        self = link.registrationVerified ? .verified(link.owner) : .unavailable
    }
}

/// Notify media only at the first blocking edge. Further observations from the
/// same call (including duplicates and hold transitions) do not mean hang-up.
@MainActor enum PhonePriority {
    static func apply(_ archive: PhoneArchive?, liveProof: Bool, busy: Bool, to bus: RoomBus) {
        let ready = PhoneRegistration(bus.link) == .verified(archive?.owner) ? archive : nil
        let next = PhoneAdmission(preferences: ready?.preferences, pinned: ready?.trust != nil,
                                  liveProof: liveProof, passcode: bus.passcodeSet)
        let observable = ready != nil && busy
        let previouslyClear = bus.presenceAllowed && !bus.phoneBusy
        if bus.trustedDevicePresent != next.ownerVerified { bus.trustedDevicePresent = next.ownerVerified }
        if bus.presenceAllowed != next.conversationAllowed { bus.presenceAllowed = next.conversationAllowed }
        if bus.phoneBusy != observable { bus.phoneBusy = observable }
        if previouslyClear && (observable || !next.conversationAllowed) { bus.enforcePhonePriority() }
    }
}
#endif
