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

    mutating func erased(_ id: UUID) { retired.remove(id) }
}

#if os(iOS)
import WebKit

@MainActor final class BrowserStores {
    private let directory: URL
    private var file: URL { directory.appending(path: "Profiles.json") }
    private var erasing = Set<UUID>()
    private var resetPending = false

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Browser", directoryHint: .isDirectory)) {
        self.directory = directory
    }

    func open(for owner: String?) throws -> WKWebsiteDataStore {
        var profiles = try read()
        if resetPending { profiles.retire() }
        let identifier = profiles.select(owner: owner)
        try save(profiles)
        resetPending = false
        cleanup(profiles.retired)
        return WKWebsiteDataStore(forIdentifier: identifier)
    }

    func erase() throws {
        resetPending = true
        var profiles = try read()
        profiles.retire()
        try save(profiles)
        resetPending = false
        cleanup(profiles.retired)
    }

    func resumeCleanup() {
        if resetPending { try? erase() }
        if let profiles = try? read() { cleanup(profiles.retired) }
    }

    private func read() throws -> BrowserProfiles {
        guard FileManager.default.fileExists(atPath: file.path) else { return BrowserProfiles() }
        return try JSONDecoder().decode(BrowserProfiles.self, from: Data(contentsOf: file))
    }

    private func save(_ profiles: BrowserProfiles) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var folder = directory
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        try JSONEncoder().encode(profiles).write(to: file, options: [.atomic, .completeFileProtection])
    }

    private func cleanup(_ identifiers: Set<UUID>) {
        for id in identifiers where erasing.insert(id).inserted {
            Task { [weak self] in
                defer { self?.erasing.remove(id) }
                for delay in [0, 1, 4] {
                    if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                    guard let self, !Task.isCancelled, let pending = try? read(),
                          pending.retired.contains(id) else { return }
                    do {
                        try await WKWebsiteDataStore.remove(forIdentifier: id)
                        var updated = try read()
                        updated.erased(id)
                        try save(updated)
                        return
                    } catch {
                        // The previous view may be finishing teardown. Retain the
                        // tombstone across process death and retry in foreground.
                    }
                }
            }
        }
    }
}
#endif
