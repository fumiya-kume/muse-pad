import Foundation

/// An alternate record for a confirmed remote removal. This contains neither
/// a credential nor a chat or account identifier. A Keychain item left after
/// reinstallation cannot authorize removal of that installation's files.
struct LinkRemovalRecord: Codable {
    private let version: Int
    private let installation: UUID
    private let action: UInt8

    static func encode(_ action: LinkReset, installation: UUID) throws -> Data {
        guard action != .recover, action != .pairAgain else { throw LinkFailure.refused }
        let record = Self(version: 1, installation: installation, action: action.rawValue)
        return try JSONEncoder().encode(record)
    }

    static func decode(_ data: Data, installation: UUID) throws -> LinkReset {
        guard let record = try? JSONDecoder().decode(Self.self, from: data),
              record.version == 1, record.installation == installation,
              let action = LinkReset(rawValue: record.action), action != .recover, action != .pairAgain
        else { throw LinkVaultIssue.corrupt }
        return action
    }
}

/// A confirmed removal cannot be undone by a later read of the previous
/// credential. Registration stays blocked through every cleanup phase.
@MainActor final class LinkEraseJournal {
    struct Storage {
        let readFile: () throws -> LinkReset?
        let markFile: (LinkReset) throws -> Void
        let clearFile: () throws -> Void
        let readBackup: () throws -> LinkReset?
        let markBackup: (LinkReset, UUID) throws -> Void
        let clearBackup: () throws -> Void
        let eraseRegistration: () throws -> Void
        let eraseOwner: () throws -> Void
        let eraseOwnerData: () throws -> Void
        let finish: (LinkReset) throws -> LinkIdentity
    }

    private let storage: Storage
    private(set) var pending: LinkReset?
    private var installation: UUID?
    private var recorded = false
    private var discarded = false
    private var executing = false

    init(_ storage: Storage) { self.storage = storage }

    /// A failed read never implies either an empty store or permission to erase.
    private func inspect() throws -> LinkReset? {
        guard !executing else { throw LinkFailure.busy }
        if let pending { return pending }
        if let action = try storage.readFile() ?? storage.readBackup() {
            recorded = true
            pending = action
        }
        return pending
    }

    /// All account reads pass through this gate, including a re-read during
    /// pairing or an owner's confirmation. Nil requires completing the erase.
    func registration<T>(_ load: () throws -> T) throws -> T? {
        guard try inspect() == nil else { return nil }
        return try load()
    }

    /// Called only after the one-use, owner-confirmed local review. If its
    /// commit fails we have not started the local erase.
    func commitLocal(_ action: LinkReset) throws {
        guard pending == nil, !executing, action != .revoked else { throw LinkFailure.refused }
        try storage.markFile(action)
        pending = action
        recorded = true
    }

    /// A verified service removal is already final before any local I/O.
    func confirmRemote(repair: Bool, installation: UUID) {
        guard pending == nil, !executing else { return }
        pending = repair ? .revoked : .remove
        self.installation = installation
    }

    private func remember(_ action: LinkReset) {
        guard !recorded else { return }
        do {
            try storage.markFile(action)
            recorded = true
        } catch {
            guard let installation else { return }
            do {
                try storage.markBackup(action, installation)
                recorded = true
            } catch {
                // Keep the in-memory refusal even when both writes fail.
            }
        }
    }

    func complete(discard: () -> Void) throws -> LinkIdentity {
        guard let action = pending, !executing else { throw LinkFailure.refused }
        executing = true
        defer { executing = false }
        remember(action)
        if !discarded {
            discarded = true
            discard()
        }
        do {
            // Each area can fail independently. Always attempt all of them
            // and keep the marker until all agree that removal is complete.
            var failure: Error?
            do { try storage.eraseRegistration() } catch { failure = error }
            do { try storage.eraseOwner() } catch { if failure == nil { failure = error } }
            do { try storage.eraseOwnerData() } catch { if failure == nil { failure = error } }
            if let failure { throw failure }
            let device = try storage.finish(action)
            // Even an ambiguous initial write can have installed its marker.
            try storage.clearBackup()
            try storage.clearFile()
            pending = nil
            installation = nil
            discarded = false
            recorded = false
            return device
        } catch {
            // Deleting the avatar cache may have just freed enough space.
            remember(action)
            throw error
        }
    }
}
