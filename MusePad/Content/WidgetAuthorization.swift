#if os(iOS)
import Foundation

enum WidgetSurface { case prompt, settings }

/// The room supplies live sheet and local unlock identities. A previous
/// conditions.authorized value cannot distinguish those from a lost phone.
struct WidgetWindow {
    let session: UUID
    let localUnlock: UUID?
}

struct WidgetAuthority: Equatable {
    private enum Basis: Equatable {
        case unprotected
        case local(UUID)
        case phone(proof: UInt64, presence: UInt64)
        case needsVerification(proof: UInt64, presence: UInt64)
    }
    private let owner: String
    private let policy: UInt64
    private let session: UUID?
    private let basis: Basis

    @MainActor init?(_ bus: RoomBus, on surface: WidgetSurface) {
        guard let owner = bus.link.verifiedMediaOwner, bus.conditions.foreground,
              bus.conditions.owner == owner, !bus.phoneBusy, !bus.phoneCardVisible,
              !bus.browserVisible, !bus.phonePromptVisible, !bus.trainingVisible,
              !bus.conditions.manualRest, !bus.conditions.autoRest else { return nil }
        let window: WidgetWindow?
        if let visible = bus.widgetWindow {
            guard let current = visible(surface) else { return nil }
            window = current
        } else {
            // Without a window there is no evidence of a local unlock.
            window = nil
        }
        self.owner = owner
        policy = bus.trainingPolicyRevision
        session = window?.session
        if !bus.passcodeSet { basis = .unprotected }
        else if let unlock = window?.localUnlock { basis = .local(unlock) }
        else if bus.trustedDevicePresent && bus.presenceAllowed {
            basis = .phone(proof: bus.trainingPhoneRevision, presence: bus.chatPermissionRevision)
        } else {
            basis = .needsVerification(proof: bus.trainingPhoneRevision, presence: bus.chatPermissionRevision)
        }
    }

    var canGrant: Bool {
        if case .needsVerification = basis { return false }
        return true
    }

    func sameWindow(as other: WidgetAuthority) -> Bool {
        owner == other.owner && session == other.session
    }
}

typealias WidgetSpeechReply = @MainActor (String) -> Bool

extension RoomBus {
    /// Capture the visible appearance before transcription. Dismissing and
    /// redisplaying the same prompt also retires the previous utterance.
    func beginWidgetAnswer(_ token: UUID) -> WidgetSpeechReply {
        let appearance = widgetPromptRevision
        let answer = prepareWidgetAnswer?(token)
        let policy = trainingPolicyRevision
        return { [weak self] phrase in
            guard let self, self.spokenPromptID == token,
                  self.widgetPromptRevision == appearance else { return false }
            if let answer { return answer(phrase) }
            // Simple, unprotected consumers may have no owner review step.
            guard self.prepareWidgetAnswer == nil, !self.passcodeSet,
                  self.trainingPolicyRevision == policy else { return false }
            return self.consumeSpokenAnswer?(phrase, token) == true
        }
    }
}
#endif
