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

struct PhoneReview: Identifiable {
    let id = UUID()
    let operation: PhoneOperation?
    let choices: [PhoneChoice]
    let created: Date
    let limit: ContinuousClock.Instant
    var locked: Bool
    var deadline: Date { created.addingTimeInterval(40) }
    var current: Bool { ContinuousClock.now < limit && Date.now < deadline }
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
        guard self.id == id, instant < limit, date < deadline else { return false }
        if answer == .declined { return true }
        guard !locked else { return false }
        switch answer {
        case .once, .ongoing:
            return choices.isEmpty && operation?.readScope != nil
        case .dial(let selected):
            guard (1...8).contains(choices.count), choices.contains(selected) else { return false }
            if case .call? = operation { return true }
            return local
        default: return false
        }
    }
}

enum PhoneAnswer: Equatable {
    case once, ongoing, dial(PhoneChoice), declined, timeout, cancelled
}

extension PhonePermissions {
    mutating func record(_ answer: PhoneAnswer, for scope: PhoneScope) {
        switch answer {
        case .declined, .timeout: self[scope] = .blocked
        case .ongoing:
            if self[scope] == .ask { self[scope] = .ongoing }
        case .once, .cancelled, .dial: break
        }
    }
}

#if os(iOS)
/// Notify media only at the first blocking edge. Further observations from the
/// same call (including duplicates and hold transitions) do not mean hang-up.
@MainActor enum PhonePriority {
    static func apply(_ archive: PhoneArchive?, liveProof: Bool, busy: Bool, to bus: RoomBus) {
        let ready = archive?.owner == bus.link.owner ? archive : nil
        let next = PhoneAdmission(preferences: ready?.preferences, pinned: ready?.trust != nil,
                                  liveProof: liveProof, passcode: bus.passcodeSet)
        let previouslyClear = bus.presenceAllowed && !bus.phoneBusy
        if bus.trustedDevicePresent != next.ownerVerified { bus.trustedDevicePresent = next.ownerVerified }
        if bus.presenceAllowed != next.conversationAllowed { bus.presenceAllowed = next.conversationAllowed }
        if bus.phoneBusy != busy { bus.phoneBusy = busy }
        if previouslyClear && (busy || !next.conversationAllowed) { bus.enforcePhonePriority() }
    }
}
#endif
