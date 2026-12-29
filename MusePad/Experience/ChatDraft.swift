#if os(iOS)
import Foundation

struct DraftDestination: Hashable {
    let owner: String
    let name: String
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
    var messages: [String: DraftMessage] = [:]
    var editor: UUID?
    var active: DraftDestination?
}

extension RoomController {
    var draftDestination: DraftDestination? {
        guard let owner = bus.link.owner, bus.presenceAllowed,
              drafts.owner == nil || drafts.owner == owner else { return nil }
        return DraftDestination(owner: owner, name: bus.link.selection, session: drafts.session)
    }

    var editingDraft: Bool {
        drafts.editor != nil && drafts.active == draftDestination && bus.panel == .chat &&
            !rightWidget && !rightOccupied && !bus.browserVisible && resting == .awake
    }

    func draft(for destination: DraftDestination) -> DraftMessage? {
        guard destination == draftDestination, destination.owner == drafts.owner else { return nil }
        return drafts.messages[destination.name]
    }

    func editDraft(_ text: String, for destination: DraftDestination) {
        guard destination == draftDestination, bus.panel == .chat, !rightWidget, !rightOccupied else { return }
        if drafts.owner != nil && drafts.owner != destination.owner { return }
        drafts.owner = destination.owner
        drafts.messages[destination.name] = text.isEmpty ? nil : DraftMessage(text: text)
        touch()
    }

    func sentDraft(_ message: DraftMessage, for destination: DraftDestination) {
        guard destination.session == drafts.session, destination.owner == drafts.owner,
              drafts.messages[destination.name] == message else { return }
        drafts.messages[destination.name] = nil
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
        } else if drafts.editor != nil && !editingDraft {
            drafts.editor = nil
            drafts.active = nil
            touch()
        }
    }
}
#endif
