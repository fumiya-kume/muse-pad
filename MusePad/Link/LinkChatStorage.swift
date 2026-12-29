import Foundation

/// One instance per pairing and workspace. Reads, decisions and local commits
/// are serialized on the main actor. A suspension never carries write authority.
@MainActor final class LinkChatStorage {
    enum State: Equatable {
        case ready, unavailable, missing, damaged, unknownSelection
        var canRepair: Bool { self == .missing || self == .damaged || self == .unknownSelection }
    }

    struct Review: Identifiable, Equatable {
        let id = UUID()
        let state: State
    }

    struct Creation: Equatable {
        let room: LinkDestination
    }

    private let read: () throws -> Data?
    private let write: (Data) throws -> Void
    private let writable: () -> Bool
    private var snapshot: Data?
    private var creation: Creation?
    private var pending: Review?
    private var reviewing = false
    private(set) var state = State.unavailable
    private(set) var book: LinkChatBook?
    var creating: Bool { creation != nil }
    var changed: (() -> Void)?

    init(read: @escaping () throws -> Data?, write: @escaping (Data) throws -> Void,
         writable: @escaping () -> Bool = { true }) {
        self.read = read
        self.write = write
        self.writable = writable
    }

    private func assign(_ bytes: Data?, allowReady: Bool) {
        pending = nil
        creation = nil
        snapshot = bytes
        book = nil
        if let bytes {
            let next = LinkChatBook.restore(bytes)
            if next.damaged {
                state = LinkChatBook.resettingUnknownSelection(bytes) == nil ? .damaged : .unknownSelection
            } else if allowReady {
                book = next
                state = .ready
            } else {
                // A different valid file also needs a fresh explicit read.
                state = .unavailable
            }
        } else {
            state = .missing
        }
        changed?()
    }

    private func block() {
        pending = nil
        creation = nil
        snapshot = nil
        book = nil
        state = .unavailable
        changed?()
    }

    /// Only the Bluetooth enrollment commit passes newPairing. A missing
    /// file on restore must not turn an existing side chat into Main.
    func load(newPairing: Bool = false) {
        guard !creating else { return }
        do {
            if let data = try read() {
                assign(data, allowReady: true)
            } else if newPairing {
                let initial = try JSONEncoder().encode(LinkChatBook())
                guard writable(), try read() == nil else { throw LinkFailure.locked }
                try write(initial)
                assign(initial, allowReady: true)
            } else {
                assign(nil, allowReady: false)
            }
        } catch { block() }
    }

    private func verifySnapshot() throws {
        guard state != .unavailable else { throw LinkFailure.locked }
        let current: Data?
        do { current = try read() }
        catch { block(); throw LinkFailure.locked }
        guard current == snapshot else {
            assign(current, allowReady: false)
            throw LinkFailure.closed
        }
    }

    private func checked() throws -> LinkChatBook {
        guard state == .ready, let book else { throw LinkFailure.missing }
        try verifySnapshot()
        return book
    }

    func active() throws -> LinkDestination { try checked().active() }

    private func commit(_ next: LinkChatBook) throws {
        _ = try next.active()
        let bytes = try JSONEncoder().encode(next)
        guard writable() else { throw LinkFailure.locked }
        try verifySnapshot()
        try write(bytes)
        snapshot = bytes
        book = next
        state = .ready
        changed?()
    }

    func choose(_ name: String) throws {
        guard !creating else { throw LinkFailure.busy }
        var next = try checked()
        try next.choose(name)
        try commit(next)
    }

    func claimDeviceChat(_ id: UUID) throws -> Bool {
        var next = try checked()
        guard try next.claimDeviceChat(id) else { return false }
        try commit(next)
        return true
    }

    /// Preview the 404 exception without claiming it while the subscription
    /// is pending. An update never creates a user-facing chat.
    private func updateNeedsCreation(_ id: UUID) throws -> Bool {
        guard !creating else { throw LinkFailure.busy }
        var next = try checked()
        let first = try next.claimDeviceChat(id)
        guard !first || writable() else { throw LinkFailure.storage }
        return first
    }

    func postUpdate(_ message: String, thread: UUID, client: LinkChatClient,
                    authorized: @escaping @MainActor () -> Bool,
                    beforePost: @MainActor () throws -> Void) async throws {
        guard authorized() else { throw LinkFailure.refused }
        let first = try updateNeedsCreation(thread)
        let permitted = { [weak self] in
            guard let self, authorized(), !self.creating else { return false }
            return (try? self.active()) != nil
        }
        let post = LinkPost(destination: LinkDestination(name: "", id: thread), text: message)
        let (_, subscription) = try await client.post(post, creating: first, authorized: permitted, beforePost: {
            guard permitted(), try self.updateNeedsCreation(thread) == first else { throw LinkFailure.closed }
            let previous = try self.checked()
            if first {
                guard try self.claimDeviceChat(thread) else { throw LinkFailure.closed }
            }
            let reserved = self.snapshot
            do {
                guard permitted() else { throw LinkFailure.refused }
                try beforePost()
            } catch {
                // No POST can have started. Restore only this reservation
                // while its exact file snapshot still belongs to this update.
                if first, !self.creating, self.snapshot == reserved, (try? self.checked()) != nil {
                    try self.commit(previous)
                }
                throw error
            }
        })
        subscription?.stream.cancel()
    }

    func beginCreation(_ name: String) throws -> Creation {
        guard !creating, writable() else { throw LinkFailure.busy }
        let next = Creation(room: try checked().proposed(name))
        creation = next
        changed?()
        return next
    }

    func permits(_ request: Creation) -> Bool {
        guard creation == request, writable() else { return false }
        return (try? checked()) != nil
    }

    func complete(_ request: Creation, select: Bool) throws {
        guard creation == request else { throw LinkFailure.closed }
        var next = try checked()
        try next.insert(request.room, select: select)
        try commit(next)
        finish(request)
    }

    func finish(_ request: Creation) {
        guard creation == request else { return }
        creation = nil
        changed?()
    }

    func disconnect() {
        pending = nil
        if let creation { finish(creation) }
    }

    func review(verify: () async -> Bool) async throws -> Review {
        guard !reviewing, !creating, state.canRepair else { throw LinkFailure.refused }
        pending = nil
        try verifySnapshot()
        let original = snapshot
        let review = Review(state: state)
        reviewing = true
        defer { reviewing = false }
        guard await verify() else { throw LinkFailure.refused }
        try Task.checkCancellation()
        guard snapshot == original, review.state == state else { throw LinkFailure.closed }
        try verifySnapshot()
        pending = review
        return review
    }

    func cancelReview() { pending = nil }

    func repair(_ review: Review, approved: Bool) throws {
        guard pending == review else { throw LinkFailure.refused }
        pending = nil
        try Task.checkCancellation()
        guard approved, state.canRepair, state == review.state else { throw LinkFailure.refused }
        try verifySnapshot()
        let next: LinkChatBook
        if state == .unknownSelection {
            guard let snapshot, let restored = LinkChatBook.resettingUnknownSelection(snapshot) else {
                throw LinkFailure.invalid
            }
            next = restored
        } else {
            next = LinkChatBook()
        }
        try commit(next)
    }
}
