import Foundation

/// The multiplexer drains on a separate task. Its Task.isCancelled does
/// not describe the schedule that queued a particular request.
private final class LinkNoticeCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() { lock.withLock { cancelled = true } }
    var active: Bool { lock.withLock { !cancelled } }
}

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

    struct Confirmation: Identifiable, Equatable {
        let id = UUID()
        let request: Creation
        let greeting: String
        let select: Bool
        let owner: String
        let connection: UUID
        let revision: UUID
        let permission: UInt64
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
    func checkedBook() throws -> LinkChatBook { try checked() }

    @discardableResult
    private func commit(_ next: LinkChatBook) throws -> Data {
        _ = try next.active()
        let bytes = try JSONEncoder().encode(next)
        guard writable() else { throw LinkFailure.locked }
        try verifySnapshot()
        try write(bytes)
        snapshot = bytes
        book = next
        state = .ready
        changed?()
        return bytes
    }

    func choose(_ name: String) throws {
        guard !creating else { throw LinkFailure.busy }
        var next = try checked()
        try next.choose(name)
        try commit(next)
    }

    func choose(destination: LinkDestination) throws {
        guard !creating else { throw LinkChatIssue.busy }
        var next = try checked()
        try next.choose(destination: destination)
        try commit(next)
    }

    func claimDeviceChat(_ id: UUID) throws -> Bool {
        var next = try checked()
        guard try next.claimDeviceChat(id) else { return false }
        try commit(next)
        return true
    }

    /// Preview the 404 exception without consuming it during subscription.
    private func needsDeviceChat(_ id: UUID) throws -> Bool {
        var next = try checked()
        let first = try next.claimDeviceChat(id)
        guard !first || writable() else { throw LinkFailure.storage }
        return first
    }

    /// Run the caller's local commit only after a first-attempt reservation
    /// is durable. Both steps are synchronous on the main actor.
    private func reserve(_ thread: UUID, first: Bool, commitLocal: () throws -> Void) throws {
        let previous = try checked()
        var next = previous
        guard try next.claimDeviceChat(thread) == first else { throw LinkFailure.closed }
        let previousCreation = creation
        let reserved: Data?
        if first { reserved = try commit(next) }
        else { reserved = nil }
        do { try commitLocal() }
        catch {
            // Nothing reached the transport. Never overwrite newer choices
            // or another owner's file while undoing a local reservation.
            if let reserved, creation == previousCreation, snapshot == reserved, (try? checked()) != nil {
                try commit(previous)
            }
            throw error
        }
    }

    func postNotice(_ message: String, thread: UUID, client: LinkChatClient,
                    authorized: @escaping @MainActor () -> Bool,
                    beforeWrite: @escaping @MainActor () throws -> Void) async throws {
        let cancellation = LinkNoticeCancellation()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let permitted = { [weak self] in
                guard let self, cancellation.active, !client.mux.closed, authorized() else { return false }
                return (try? self.active()) != nil && cancellation.active
            }
            guard permitted() else { throw LinkFailure.refused }
            let first = try needsDeviceChat(thread)
            let admission = LinkMultiplexer.Admission {
                guard permitted() else { throw LinkFailure.refused }
                try self.reserve(thread, first: first) {
                    guard permitted() else { throw LinkFailure.refused }
                    try beforeWrite()
                    guard permitted() else { throw LinkFailure.refused }
                }
            }
            let post = LinkPost(destination: LinkDestination(name: "", id: thread), text: message)
            let (_, subscription) = try await client.post(post, creating: first, authorized: permitted,
                                                          admission: admission)
            subscription?.stream.cancel()
        } onCancel: {
            cancellation.cancel()
        }
    }

    func postUpdate(_ message: String, thread: UUID, client: LinkChatClient,
                    authorized: @escaping @MainActor () -> Bool,
                    beforePost: @MainActor () throws -> Void) async throws {
        guard authorized() else { throw LinkFailure.refused }
        guard !creating else { throw LinkFailure.busy }
        let first = try needsDeviceChat(thread)
        let permitted = { [weak self] in
            guard let self, authorized(), !self.creating else { return false }
            return (try? self.active()) != nil
        }
        let post = LinkPost(destination: LinkDestination(name: "", id: thread), text: message)
        let (_, subscription) = try await client.post(post, creating: first, authorized: permitted, beforePost: {
            guard permitted() else { throw LinkFailure.closed }
            try self.reserve(thread, first: first) {
                guard permitted() else { throw LinkFailure.refused }
                try beforePost()
            }
        })
        subscription?.stream.cancel()
    }

    func beginCreation(_ name: String) throws -> Creation {
        guard !creating else { throw LinkChatIssue.busy }
        let next = Creation(room: try checked().proposed(name))
        guard writable() else { throw LinkChatIssue.storage }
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
