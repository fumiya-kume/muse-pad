#if os(iOS)
import Foundation

/// A review can be opened by a real local unlock, by the owner's authorized
/// phone, or on an intentionally unprotected iPad. None authorizes the final
/// action. A phone reconnection can never revive a previous review.
struct TrainingReviewAccess: Equatable {
    enum Basis: Equatable {
        case unprotected
        case localOwner
        case trustedPhone(UInt64)
    }
    let basis: Basis
    private let owner: String
    private let policy: UInt64
    private let gate: UInt64
    private let settingsSession: UUID?

    @MainActor init?(_ bus: RoomBus, locallyUnlocked: Bool, settingsSession: UUID? = nil) {
        guard let owner = bus.link.verifiedMediaOwner, bus.conditions.owner == owner,
              bus.conditions.foreground, bus.chatAllowed else { return nil }
        self.owner = owner
        self.settingsSession = settingsSession
        policy = bus.trainingPolicyRevision
        gate = bus.chatPermissionRevision
        if !bus.passcodeSet { basis = .unprotected }
        else if locallyUnlocked { basis = .localOwner }
        else if bus.trustedDevicePresent { basis = .trustedPhone(bus.trainingPhoneRevision) }
        else { return nil }
    }

    /// This check may run inside Phone's link observer. Do not read link
    /// until its assignment has completed.
    @MainActor func hasAuthority(_ bus: RoomBus) -> Bool {
        guard bus.trainingPolicyRevision == policy, bus.chatAllowed,
              bus.chatPermissionRevision == gate else { return false }
        switch basis {
        case .unprotected: return !bus.passcodeSet
        case .localOwner: return bus.passcodeSet
        case .trustedPhone(let revision):
            return bus.passcodeSet && bus.trustedDevicePresent && bus.trainingPhoneRevision == revision
        }
    }

    @MainActor func permits(_ bus: RoomBus) -> Bool {
        hasAuthority(bus) && bus.conditions.foreground && bus.conditions.owner == owner &&
            bus.link.verifiedMediaOwner == owner
    }

    @MainActor static func unprotected(_ bus: RoomBus) -> Self? {
        guard !bus.passcodeSet else { return nil }
        return Self(bus, locallyUnlocked: false)
    }
}
#endif
