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

    // Each question belongs to one presentation, even if the user returns
    // to the same text and asks to cancel again in the same editor.
    struct DiscardQuestion: Equatable, Identifiable {
        let id = UUID()
        let access: MemoAccess
    }
    @Published private(set) var discardQuestion: DiscardQuestion?

    var confirmingDiscard: Bool { discardQuestion != nil }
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
        discardQuestion = nil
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
        // A keyboard can send the same text again as composition settles.
        // Compare the exact input before clipping so an overlong edit still
        // sends the 200-character correction back to the editor.
        guard !text.utf8.elementsEqual(value.utf8) else { return }
        text = String(value.prefix(200))
        if failed { failed = false }
    }

    func cancel(in room: RoomController) {
        guard acceptsInput(in: room), let access else { return }
        if text != original {
            discardQuestion = DiscardQuestion(access: access)
        } else {
            room.dismissReview(.sheet(access.session))
        }
    }

    private func canAnswer(_ displayed: DiscardQuestion, in room: RoomController) -> Bool {
        !saving && discardQuestion == displayed && access == displayed.access &&
            room.memoAccess == displayed.access
    }

    func keepEditing(_ displayed: DiscardQuestion, in room: RoomController) {
        guard canAnswer(displayed, in: room) else { return }
        room.reviewInput(on: .sheet(displayed.access.session))
        guard canAnswer(displayed, in: room) else { reconcile(in: room); return }
        discardQuestion = nil
    }

    func discard(_ displayed: DiscardQuestion, in room: RoomController) {
        guard canAnswer(displayed, in: room) else { return }
        room.dismissReview(.sheet(displayed.access.session))
        reconcile(in: room)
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
