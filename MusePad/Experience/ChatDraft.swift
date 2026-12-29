#if os(iOS)
import Foundation

struct DraftDestination: Hashable {
    let owner: String
    let name: String
    let thread: UUID?
    let generation: UInt64
    let session: UUID
}

struct DraftMessage: Equatable {
    let text: String
    let revision = UUID()
}

/// Private, in-memory text for the current pairing. An acknowledgement of an
/// earlier revision may not clear text typed while the send was in progress.
struct RoomDrafts {
    let session = UUID()
    var owner: String?
    var messages: [DraftDestination: DraftMessage] = [:]
    var editor: UUID?
    var active: DraftDestination?
}

extension RoomController {
    var draftDestination: DraftDestination? {
        guard foreground, registrationAvailable, let owner = bus.link.owner, bus.chatAllowed, bus.link.chatStorage == .ready,
              drafts.owner == nil || drafts.owner == owner else { return nil }
        return DraftDestination(owner: owner, name: bus.link.selection, thread: bus.link.selectionID,
                                generation: bus.link.chatGeneration, session: drafts.session)
    }

    var editingDraft: Bool {
        drafts.editor != nil && drafts.active == draftDestination && bus.panel == .chat &&
            !rightWidget && !rightOccupied && !bus.browserVisible && resting == .awake
    }

    func draft(for destination: DraftDestination) -> DraftMessage? {
        guard destination == draftDestination, destination.owner == drafts.owner else { return nil }
        return drafts.messages[destination]
    }

    func editDraft(_ text: String, for destination: DraftDestination) {
        guard destination == draftDestination, bus.panel == .chat, !rightWidget, !rightOccupied else { return }
        if drafts.owner != nil && drafts.owner != destination.owner { return }
        drafts.owner = destination.owner
        drafts.messages[destination] = text.isEmpty ? nil : DraftMessage(text: text)
        touch()
    }

    func sentDraft(_ message: DraftMessage, for destination: DraftDestination) {
        guard destination.session == drafts.session, destination.owner == drafts.owner,
              drafts.messages[destination] == message else { return }
        drafts.messages[destination] = nil
    }

    func editorChanged(_ editor: UUID, destination: DraftDestination, active: Bool) {
        if active {
            guard foreground, destination == draftDestination, bus.panel == .chat,
                  !rightWidget, !rightOccupied, !bus.browserVisible, resting == .awake else { return }
            drafts.owner = destination.owner
            drafts.editor = editor
            drafts.active = destination
        } else {
            // Rotation can deliver an outgoing view's disappearance after its
            // replacement has already received focus.
            guard editor == drafts.editor, destination == drafts.active else { return }
            drafts.editor = nil
            drafts.active = nil
        }
        touch()
    }

    func reconcileDrafts() {
        if let owner = drafts.owner, owner != bus.link.owner {
            drafts = RoomDrafts()
        }
        if drafts.messages.keys.contains(where: { $0.generation != bus.link.chatGeneration }) {
            drafts.messages = drafts.messages.filter { $0.key.generation == bus.link.chatGeneration }
        }
        if drafts.editor != nil && !editingDraft {
            drafts.editor = nil
            drafts.active = nil
            touch()
        }
    }
}
#endif
