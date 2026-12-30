import Foundation

/// The multiplexer drains on a separate task. Its Task.isCancelled does
/// not describe the operation that queued a particular request.
final class LinkPostCancellation: @unchecked Sendable {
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
            var next = LinkChatBook.restore(bytes)
            if next.damaged {
                state = LinkChatBook.resettingUnknownSelection(bytes) == nil ? .damaged : .unknownSelection
            } else if allowReady {
                if next.needsReservationMigration {
                    // Only an explicit load of a fully valid file can upgrade
                    // its format. Never repair a selection as a side effect.
                    do {
                        let replacement = try next.serialized()
                        next = LinkChatBook.restore(replacement)
                        guard !next.damaged, !next.needsReservationMigration, writable(),
                              try read() == bytes else { throw LinkFailure.storage }
                        try write(replacement)
                        guard try read() == replacement else { throw LinkFailure.storage }
                        snapshot = replacement
                    } catch { block(); return }
                }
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
                let initial = try LinkChatBook().serialized()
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
    private func commit(_ next: LinkChatBook, verifyRepair: Bool = false) throws -> Data {
        _ = try next.active()
        let bytes = try next.serialized()
        guard writable() else { throw LinkFailure.locked }
        try verifySnapshot()
        try write(bytes)
        if verifyRepair {
            // Do not publish a new generation until this exact repair can
            // be restored. A protected file may have become unreadable.
            do {
                guard try read() == bytes else { throw LinkFailure.storage }
            } catch { block(); throw LinkFailure.storage }
        }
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
        let first = try checked().needsDeviceChat(id)
        guard !first || writable() else { throw LinkFailure.storage }
        return first
    }

    /// Run the caller's local commit only after a first-attempt reservation
    /// is durable. Both steps are synchronous on the main actor.
    private func reserve(_ thread: UUID, first: Bool, commitLocal: () throws -> Void) throws {
        let previous = try checked()
        var next = previous
        guard try next.claimDeviceChat(thread) == first else { throw LinkFailure.closed }
        guard first else { try commitLocal(); return }
        let previousCreation = creation
        let reserved = try commit(next)
        var undone = false
        let undo: @MainActor () throws -> Void = { [weak self] in
            guard !undone else { return }
            undone = true
            guard let self, self.creation == previousCreation, self.snapshot == reserved,
                  (try? self.checked()) != nil else { return }
            try self.commit(previous)
        }
        // Publication and the last permission check can still fail after
        // the synchronous local commit. Never roll back once bytes may leave.
        LinkMultiplexer.Admission.ifNotStarted { try? undo() }
        do { try commitLocal() }
        catch { try undo(); throw error }
    }

    func postNotice(_ message: String, thread: UUID, generation: UUID? = nil, client: LinkChatClient,
                    authorized: @escaping @MainActor () -> Bool,
                    beforeWrite: @escaping @MainActor () throws -> Void) async throws {
        let cancellation = LinkPostCancellation()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let permitted = { [weak self] in
                guard let self, cancellation.active, !client.mux.closed, authorized(),
                      let book = try? self.checked(), book.deviceChatGeneration == generation,
                      (try? book.active()) != nil else { return false }
                return cancellation.active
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
                                                          admission: admission, devicePost: true)
            subscription?.stream.cancel()
        } onCancel: {
            cancellation.cancel()
        }
    }

    func postUpdate(_ message: String, thread: UUID, generation: UUID? = nil, client: LinkChatClient,
                    authorized: @escaping @MainActor () -> Bool,
                    beforePost: @escaping @MainActor () throws -> Void) async throws {
        guard authorized() else { throw LinkFailure.refused }
        guard !creating else { throw LinkFailure.busy }
        // A check at enqueue time would consume the version even when a
        // waiting POST is withdrawn before the socket writer can run.
        try await postNotice(message, thread: thread, generation: generation, client: client, authorized: { [weak self] in
            guard let self else { return false }
            return !self.creating && authorized()
        }, beforeWrite: beforePost)
    }

    func beginCreation(_ name: String) throws -> Creation {
        guard !creating else { throw LinkChatIssue.busy }
        let next = Creation(room: try checked().proposed(name))
        guard writable() else { throw LinkChatIssue.storage }
        creation = next
        changed?()
        return next
    }

    func holds(_ request: Creation) -> Bool { creation == request }

    func permits(_ request: Creation) -> Bool {
        guard holds(request), writable() else { return false }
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
            next = LinkChatBook.replacingDamagedBook()
        }
        try commit(next, verifyRepair: true)
    }
}
