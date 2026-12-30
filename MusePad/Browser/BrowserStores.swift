import Foundation

/// A reset retires the old identifier before the asynchronous WebKit erasure.
/// An interrupted cleanup can never reattach the retired store.
struct BrowserProfiles: Codable, Equatable {
    struct Profile: Codable, Equatable {
        let owner: String?
        let id: UUID
    }
    private(set) var active: Profile?
    private(set) var retired: Set<UUID> = []

    mutating func select(owner: String?) -> UUID {
        if let active, active.owner == owner { return active.id }
        retire()
        let next = Profile(owner: owner, id: UUID())
        active = next
        return next.id
    }

    mutating func retire() {
        if let active { retired.insert(active.id) }
        active = nil
    }

    var identifiers: Set<UUID> {
        guard let active else { return retired }
        return retired.union([active.id])
    }

    mutating func restoreIDs(_ ids: Set<UUID>) {
        retired = ids
        if let active { retired.remove(active.id) }
    }

    mutating func erased(_ id: UUID) { retired.remove(id) }
}

#if os(iOS)
import WebKit
import CryptoKit

enum BrowserStoreFailure: Error {
    case blocked, unverifiable
}

/// A separate, owner-free record of the *named browser stores only*. It is
/// written before any new identifier is given to WebKit. Never enumerate or
/// clear all WebKit stores, the default store or another feature's data.
private struct BrowserStoreIndex: Codable, Equatable {
    let version: Int
    let active: UUID?
    let identifiers: Set<UUID>
    private let checksum: Data

    init(_ profiles: BrowserProfiles) {
        version = 1
        active = profiles.active?.id
        identifiers = profiles.identifiers
        checksum = Self.check(active, identifiers)
    }

    // Detect accidental edits that still decode as well-formed UUIDs.
    // This is not a source of authority outside the browser directory.
    private static func check(_ active: UUID?, _ ids: Set<UUID>) -> Data {
        let fields = [active?.uuidString ?? ""] + ids.map(\.uuidString).sorted()
        return Data(SHA256.hash(data: Data(fields.joined(separator: "|").utf8)))
    }

    var usable: Bool {
        guard version == 1, checksum == Self.check(active, identifiers) else { return false }
        if let active { return identifiers.contains(active) }
        return true
    }
}

/// Old records may have a malformed owner field but still identify every
/// site store. This weaker decoder is used only to retire, never to open.
private struct BrowserRetirement: Decodable {
    struct Previous: Decodable { let id: UUID }
    let active: Previous?
    let retired: Set<UUID>

    var identifiers: Set<UUID> {
        guard let active else { return retired }
        return retired.union([active.id])
    }
}

@MainActor final class BrowserStores {
    typealias Remove = @MainActor (UUID) async throws -> Void
    typealias Write = @MainActor (Data, URL) throws -> Void
    private let directory: URL
    private let remove: Remove
    private let write: Write
    private var file: URL { directory.appending(path: "Profiles.json") }
    private var index: URL { directory.appending(path: "BrowserIDs.json") }
    private var intent: URL { directory.appending(path: "Clear.pending") }
    private var pause: URL { directory.appending(path: "Sharing.paused") }
    private var erasing = Set<UUID>()
    private var blocked = false

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Browser", directoryHint: .isDirectory),
         remove: @escaping Remove = { try await WKWebsiteDataStore.remove(forIdentifier: $0) },
         write: @escaping Write = { bytes, url in
             try bytes.write(to: url, options: [.atomic, .completeFileProtection])
         }) {
        self.directory = directory
        self.remove = remove
        self.write = write
    }

    func open(for owner: String?) throws -> WKWebsiteDataStore {
        let id = try select(owner: owner)
        return WKWebsiteDataStore(forIdentifier: id)
    }

    /// This device preference contains no account or page data. Signing out of
    /// websites, closing the window or restarting must never opt back in.
    var requestsPaused: Bool {
        do { return try kind(pause) != nil }
        catch { return true }
    }

    func setRequestsPaused(_ paused: Bool) throws {
        if paused {
            try prepareDirectory()
            try commit(Data([1]), to: pause)
        } else if let type = try kind(pause) {
            guard type == .typeRegular else { throw BrowserStoreFailure.blocked }
            try FileManager.default.removeItem(at: pause)
        }
        guard requestsPaused == paused else { throw BrowserStoreFailure.blocked }
    }

    /// The only path to a website data store. Tests use the identifier
    /// directly, without creating a live WebKit profile.
    func select(owner: String?) throws -> UUID {
        guard !blocked else { throw BrowserStoreFailure.blocked }
        try resumeIntent()
        var profiles = try read()
        let identifier = profiles.select(owner: owner)
        try save(profiles)
        cleanup(profiles.retired)
        return identifier
    }

    /// The link journal invokes this memory barrier once, then retries erase
    /// independently until each area has confirmed its durable disposition.
    func detach() { blocked = true }

    func erase() throws {
        blocked = true
        guard let folder = try kind(directory) else { blocked = false; return }
        guard folder == .typeDirectory else { throw BrowserStoreFailure.blocked }
        let present = try kind(file)
        let pending = try kind(intent)
        if present != nil && present != .typeRegular { throw BrowserStoreFailure.blocked }
        if pending != nil && pending != .typeRegular { throw BrowserStoreFailure.blocked }
        if pending == nil, present != nil {
            // Move the only attachable record out of the opening path first.
            // Even a later failed read must leave the old session detached.
            try FileManager.default.moveItem(at: file, to: intent)
            guard try kind(intent) == .typeRegular, try kind(file) == nil else {
                throw BrowserStoreFailure.unverifiable
            }
        } else if pending != nil, let data = try bytes(at: file) {
            // A retry can find an owner-free replacement or a failed write.
            // Another valid active record could not have come from this erase.
            if let replacement = try? JSONDecoder().decode(BrowserProfiles.self, from: data),
               replacement.active != nil { throw BrowserStoreFailure.unverifiable }
        }
        let detached = try bytes(at: intent)
        let backup = try bytes(at: index)
        if detached == nil && backup == nil { blocked = false; return }

        let identifiers: Set<UUID>
        if let copy = decodedIndex(backup) {
            // Only IDs issued by this browser belong to this operation. A
            // damaged primary record must not append arbitrary WebKit IDs.
            identifiers = copy.identifiers
        } else if let detached,
                  let recovered = try? JSONDecoder().decode(BrowserRetirement.self, from: detached) {
            identifiers = recovered.identifiers
        } else {
            throw BrowserStoreFailure.unverifiable
        }
        var retired = BrowserProfiles()
        retired.restoreIDs(identifiers)
        try save(retired)
        guard try read() == retired else { throw BrowserStoreFailure.unverifiable }
        if detached != nil { try FileManager.default.removeItem(at: intent) }
        guard try bytes(at: intent) == nil else { throw BrowserStoreFailure.blocked }
        blocked = false
        cleanup(identifiers)
    }

    func resumeCleanup() {
        guard !blocked else { return }
        do {
            try resumeIntent()
            cleanup(try read().retired)
        } catch {
            // Leave the records intact. Opening performs the same checks and
            // explicit removal reports any failure to its caller.
        }
    }

    private func resumeIntent() throws {
        if try bytes(at: intent) != nil { try erase() }
    }

    private func prepareDirectory() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        guard try kind(directory) == .typeDirectory else { throw BrowserStoreFailure.blocked }
        var folder = directory
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
    }

    /// Absence is different from denied access, a directory in place of a
    /// file, or a damaged path. In particular, fileExists cannot prove this.
    private func kind(_ url: URL) throws -> FileAttributeType? {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        guard let type = attributes[.type] as? FileAttributeType else { throw BrowserStoreFailure.blocked }
        return type
    }

    private func bytes(at url: URL) throws -> Data? {
        guard let folder = try kind(directory) else { return nil }
        guard folder == .typeDirectory else { throw BrowserStoreFailure.blocked }
        guard let type = try kind(url) else { return nil }
        guard type == .typeRegular else { throw BrowserStoreFailure.blocked }
        return try Data(contentsOf: url)
    }

    private func decodedIndex(_ data: Data?) -> BrowserStoreIndex? {
        guard let data, let copy = try? JSONDecoder().decode(BrowserStoreIndex.self, from: data),
              copy.usable else { return nil }
        return copy
    }

    private func read() throws -> BrowserProfiles {
        let data = try bytes(at: file)
        let backup = try bytes(at: index)
        if data == nil && backup == nil { return BrowserProfiles() }
        guard let data, var profiles = try? JSONDecoder().decode(BrowserProfiles.self, from: data) else {
            throw BrowserStoreFailure.unverifiable
        }
        if let active = profiles.active, profiles.retired.contains(active.id) {
            throw BrowserStoreFailure.unverifiable
        }
        if backup != nil {
            guard let copy = decodedIndex(backup), profiles.active?.id == copy.active else {
                throw BrowserStoreFailure.unverifiable
            }
            // Removal can finish before its second metadata write. Consult
            // only the browser's independent list for pending removals.
            profiles.restoreIDs(copy.identifiers)
        }
        return profiles
    }

    private func commit(_ data: Data, to url: URL) throws {
        if let type = try kind(url), type != .typeRegular { throw BrowserStoreFailure.blocked }
        try write(data, url)
        guard try bytes(at: url) == data else { throw BrowserStoreFailure.unverifiable }
    }

    private func save(_ profiles: BrowserProfiles) throws {
        try prepareDirectory()
        try commit(JSONEncoder().encode(BrowserStoreIndex(profiles)), to: index)
        try commit(JSONEncoder().encode(profiles), to: file)
    }

    private func cleanup(_ ids: Set<UUID>) {
        for id in ids where erasing.insert(id).inserted {
            Task { [weak self] in
                defer { self?.erasing.remove(id) }
                for delay in [0, 1, 4] {
                    if delay > 0 {
                        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    }
                    guard let self, !Task.isCancelled, (try? self.pending(id)) != nil else { return }
                    do {
                        try await self.remove(id)
                        // A later owner may have opened a different profile
                        // while WebKit was still tearing this one down.
                        var updated = try self.pending(id)
                        updated.erased(id)
                        try self.save(updated)
                        return
                    } catch {
                        // The durable retirement survives an in-use store,
                        // suspended process or interrupted metadata write.
                    }
                }
            }
        }
    }

    private func pending(_ id: UUID) throws -> BrowserProfiles {
        guard !blocked, try bytes(at: intent) == nil else { throw BrowserStoreFailure.blocked }
        let profiles = try read()
        guard profiles.retired.contains(id), profiles.active?.id != id else { throw BrowserStoreFailure.blocked }
        return profiles
    }
}
#endif
