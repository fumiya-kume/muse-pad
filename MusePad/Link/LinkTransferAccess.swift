import Foundation
#if os(iOS)
import Combine
import UIKit
#endif

/// Issued for one review. Losing permission, even briefly, is irreversible.
/// This object never stores bytes, paths, credentials or a transport key.
@MainActor final class LinkTransferAccess {
    private let current: () -> Bool
    private(set) var revoked = false

    init(current: @escaping () -> Bool) { self.current = current }

    func invalidate() { revoked = true }

    func permits() -> Bool {
        if !revoked && !current() { invalidate() }
        return !revoked
    }

    #if os(iOS)
    private var subscriptions = Set<AnyCancellable>()

    /// Published sends before didSet. Use the delivered value here instead of
    /// waiting for a SwiftUI render or reading the previous property value.
    private func observe<P: Publisher>(_ source: P, permitting valid: @escaping (P.Output) -> Bool)
        where P.Failure == Never {
        source.sink { [weak self] value in
            if !valid(value) { self?.invalidate() }
        }.store(in: &subscriptions)
    }

    struct Settings {
        let foreground: Published<Bool>.Publisher
        let overlay: Published<RoomOverlay?>.Publisher
        let entry: RoomOverlay?
        let destination: (RoomOverlay) -> RoomOverlay?
        let unlocked: Published<Bool>.Publisher
        let verifiedLocally: Bool
    }

    static func review(in bus: RoomBus, settings: Settings, owner: String,
                       target: LinkTransferIntent.Target,
                       notifications: NotificationCenter = .default,
                       sessionValid: @escaping () -> Bool) throws -> LinkTransferAccess {
        // Unlocking changes the displayed destination without replacing
        // the presenting sheet. Bind both to this particular approval.
        guard let entry = settings.entry, entry == .settings || entry == .unlock else {
            throw LinkFailure.refused
        }
        let permission = bus.chatPermissionRevision
        let hasPasscode = bus.passcodeSet
        let generation = bus.link.chatGeneration
        let selection = bus.link.selection
        let thread = bus.link.selectionID
        let requiresChat: Bool
        if case .chat(let chat, _) = target {
            guard chat.id == thread, chat.name == selection else { throw LinkFailure.refused }
            requiresChat = true
        } else { requiresChat = false }
        func permittedLink(_ value: RoomLinkState) -> Bool {
            value.status == .ready && value.owner == owner && value.vaultAccess == .ready &&
                value.activeChat == nil && value.selection == selection && value.selectionID == thread &&
                value.chatGeneration == generation && (!requiresChat || value.chatStorage == .ready)
        }
        func permittedRoom(_ value: RoomConditions) -> Bool {
            value.foreground && value.authorized && value.modal && value.presenceAllowed &&
                value.ready && value.owner == owner && !value.phoneBusy && !value.inCall
        }
        func permittedMedia(_ value: RoomMediaState) -> Bool {
            !value.inCall && value.invitation == nil && !value.capturing && !value.noteRecording
        }
        let access = LinkTransferAccess { [weak bus] in
            guard let bus, settings.destination(entry) == .settings,
                  bus.passcodeSet == hasPasscode, bus.chatPermissionRevision == permission,
                  bus.presenceAllowed, !bus.phoneBusy, !bus.phoneCardVisible, !bus.phonePromptVisible,
                  !bus.browserVisible, !bus.trainingVisible,
                  permittedRoom(bus.conditions), permittedLink(bus.link), permittedMedia(bus.media)
            else { return false }
            return sessionValid()
        }
        guard !bus.link.sending, access.permits() else { throw LinkFailure.refused }
        access.observe(settings.foreground) { $0 }
        access.observe(settings.overlay) { $0 == entry }
        access.observe(bus.$conditions, permitting: permittedRoom)
        access.observe(bus.$link, permitting: permittedLink)
        access.observe(bus.$media, permitting: permittedMedia)
        access.observe(bus.$presenceAllowed) { $0 }
        access.observe(bus.$passcodeSet) { $0 == hasPasscode }
        if hasPasscode {
            if settings.verifiedLocally { access.observe(settings.unlocked) { $0 } }
            else { access.observe(bus.$trustedDevicePresent) { $0 } }
        }
        for source in [bus.$phoneBusy, bus.$phoneCardVisible, bus.$phonePromptVisible,
                       bus.$browserVisible, bus.$trainingVisible] {
            access.observe(source) { !$0 }
        }
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification,
                     UIApplication.protectedDataWillBecomeUnavailableNotification, UIScene.willDeactivateNotification] {
            access.observe(notifications.publisher(for: name)) { _ in false }
        }
        guard access.permits() else { throw LinkFailure.refused }
        return access
    }
    #endif
}
