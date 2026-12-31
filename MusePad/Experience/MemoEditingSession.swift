#if os(iOS)
import SwiftUI

/// One editor owns one snapshot, even when the keyboard, window or room
/// changes. Never use a later room value to decide if the user has edited it.
@MainActor
final class MemoEditingSession: ObservableObject {
    private var original = ""
    private var retired = false
    @Published private(set) var access: MemoAccess?
    @Published private(set) var text = ""
    @Published private(set) var saving = false
    @Published private(set) var failed = false
    @Published var confirmingDiscard = false

    var blocksDismissal: Bool { saving || text != original }

    func reconcile(in room: RoomController) {
        guard !retired else { return }
        if let access {
            // Inactive scenes are shielded during temporary system prompts.
            // A revoked visit can never transfer its draft to another visit.
            if access.session != room.accessSession || access.owner != room.bus.link.owner ||
                !room.registrationAvailable || room.overlay != .memo {
                retire()
            }
            return
        }
        guard let current = room.memoAccess else { return }
        original = room.bus.memo
        text = original
        access = current
    }

    private func retire() {
        retired = true
        access = nil
        original = ""
        text = ""
        confirmingDiscard = false
        saving = false
        failed = false
    }

    func isCurrent(in room: RoomController) -> Bool {
        access != nil && access == room.memoAccess
    }

    func acceptsInput(in room: RoomController) -> Bool {
        isCurrent(in: room) && !saving && !confirmingDiscard
    }

    func replace(_ value: String, in room: RoomController) {
        guard acceptsInput(in: room) else { return }
        text = String(value.prefix(200))
        failed = false
    }

    func cancel(in room: RoomController) {
        guard acceptsInput(in: room), let access else { return }
        if text != original {
            confirmingDiscard = true
        } else {
            room.dismissReview(.sheet(access.session))
        }
    }

    func discard(_ displayed: MemoAccess, in room: RoomController) {
        guard !saving, displayed == access, displayed == room.memoAccess else { return }
        room.dismissReview(.sheet(displayed.session))
    }

    func save(in room: RoomController) async {
        guard acceptsInput(in: room), let access else { return }
        saving = true
        failed = false
        do {
            try await room.saveMemo(text, for: access)
            retire()
        } catch {
            reconcile(in: room)
            guard self.access == access else { return }
            saving = false
            failed = true
        }
    }
}
#endif
