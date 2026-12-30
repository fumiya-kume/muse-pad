import Foundation

/// One protected index per owner and VM. A ready image is required before
/// any animation from that revision can participate in display.
struct LinkAvatarCatalog: Equatable {
    struct Entry: Codable, Equatable {
        let path: String
        let filename: String
        let revision: Int?
        let etag: String?

        func valid(video: Bool) -> Bool {
            let suffix = video ? ".mp4" : ".image"
            guard filename.hasSuffix(suffix), LinkPaths.avatar(path),
                  revision.map({ $0 >= 0 }) ?? true else { return false }
            return UUID(uuidString: String(filename.dropLast(suffix.count))) != nil
        }
    }

    private struct Index: Codable {
        let owner: String
        let entries: [String: Entry]
    }

    let owner: String
    private var entries = [String: Entry]()
    var filenames: Set<String> { Set(entries.values.map(\.filename)) }
    var revision: Int? { entries["lstill"]?.revision ?? entries["dstill"]?.revision }

    init(owner: String, data: Data? = nil, exists: (String) -> Bool = { _ in true }) {
        self.owner = owner
        guard let data else { return }
        let raw: [String: Entry]
        let legacy: Bool
        if let index = try? JSONDecoder().decode(Index.self, from: data) {
            guard index.owner == owner else { return }
            raw = index.entries
            legacy = false
        } else if let previous = try? JSONDecoder().decode([String: Entry].self, from: data) {
            // Earlier indexes committed per asset. Never revive a video with
            // an unknown revision from one of those indexes.
            raw = previous
            legacy = true
        } else { return }
        let themes = ["l", "d"]
        let newest = themes.compactMap { prefix -> Int? in
            guard let still = raw[prefix + "still"], still.valid(video: false), exists(still.filename)
            else { return nil }
            return still.revision
        }.max()
        for prefix in themes {
            let key = prefix + "still"
            guard let still = raw[key], still.revision == newest, still.valid(video: false),
                  exists(still.filename) else { continue }
            entries[key] = still
            if legacy && newest == nil { continue }
            for name in LinkAvatarPlan.variants {
                let key = prefix + name
                guard let movie = raw[key], movie.revision == newest, movie.valid(video: true),
                      exists(movie.filename) else { continue }
                entries[key] = movie
            }
        }
    }

    func encoded() throws -> Data {
        try JSONEncoder().encode(Index(owner: owner, entries: entries))
    }

    func display(night: Bool, variant: String, exists: (String) -> Bool)
        -> (still: String?, movie: String?) {
        for prefix in (night ? ["d", "l"] : ["l", "d"]) {
            guard let still = entries[prefix + "still"], exists(still.filename) else { continue }
            for name in [variant, "idle"] where LinkAvatarPlan.variants.contains(name) {
                guard let movie = entries[prefix + name], movie.revision == still.revision,
                      exists(movie.filename) else { continue }
                return (still.filename, movie.filename)
            }
            return (still.filename, nil)
        }
        return (nil, nil)
    }

    /// Stage all selected assets without publishing any of them. A missing
    /// still, permission failure or failed movie leaves the old index intact.
    @MainActor func staged(_ plan: LinkAvatarPlan, opposite: LinkAvatarPlan, night: Bool,
                           exists: (String) -> Bool, current: () -> Bool,
                           load: (LinkAvatarPlan.Asset, Entry?) async throws -> Entry) async throws -> Self {
        guard current() else { throw LinkFailure.closed }
        guard plan.assets.first?.name == "still", plan.revision == opposite.revision else {
            throw LinkFailure.missing
        }
        if let revision, let proposed = plan.revision, proposed < revision { throw LinkFailure.invalid }
        let prefix = night ? "d" : "l"
        let alternate = night ? "l" : "d"
        var result = Self(owner: owner)
        for asset in plan.assets {
            guard current() else { throw LinkFailure.closed }
            let existing = [prefix, alternate].compactMap { entries[$0 + asset.name] }
                .first { $0.path == asset.path && exists($0.filename) }
            let entry: Entry
            if let existing, plan.revision != nil, existing.revision == plan.revision {
                entry = existing
            } else {
                entry = try await load(asset, existing)
            }
            guard current() else { throw LinkFailure.closed }
            guard entry.revision == plan.revision, entry.path == asset.path,
                  entry.valid(video: asset.video), exists(entry.filename) else { throw LinkFailure.invalid }
            result.entries[prefix + asset.name] = entry
        }
        // Reuse the opposite theme only if the current identity still lists
        // every one of those exact paths. Shared fallback assets need one file.
        if opposite.assets.first?.name == "still" {
            var retained = [String: Entry]()
            for asset in opposite.assets {
                let key = alternate + asset.name
                let selected = result.entries[prefix + asset.name]
                if let selected, selected.path == asset.path {
                    retained[key] = selected
                } else if let entry = entries[key], plan.revision != nil, entry.revision == plan.revision,
                          entry.path == asset.path, exists(entry.filename) {
                    retained[key] = entry
                }
            }
            if retained.count == opposite.assets.count {
                result.entries.merge(retained) { _, new in new }
            }
        }
        return result
    }
}

/// These deadlines live only for this registration. Elapsed time includes
/// device sleep and cannot be extended or bypassed by changing the civil clock.
struct LinkAvatarCadence {
    enum Reason { case connection, theme, activity, periodic, manual }
    let owner: String
    private(set) var active: UUID?
    private var lastCheck: ContinuousClock.Instant?
    private var retryAt: ContinuousClock.Instant?
    private var failures = 0

    init(owner: String) { self.owner = owner }

    mutating func begin(_ reason: Reason, owner current: String?, inCall: Bool, now: ContinuousClock.Instant) -> UUID? {
        guard owner == current, active == nil else { return nil }
        if reason != .manual {
            if let retryAt {
                guard now >= retryAt else { return nil }
            } else if let lastCheck {
                let elapsed = lastCheck.duration(to: now)
                if reason == .periodic && elapsed < .seconds(inCall ? 30 : 300) { return nil }
                if reason == .activity && elapsed < .seconds(30) { return nil }
            }
        }
        let request = UUID()
        active = request
        lastCheck = now
        return request
    }

    mutating func stop() { active = nil }

    mutating func finish(_ request: UUID, success: Bool, now: ContinuousClock.Instant) {
        guard active == request else { return }
        active = nil
        failures = success ? 0 : min(6, failures + 1)
        retryAt = success ? nil : now.advanced(by: .seconds(min(900, 15 << failures)))
    }
}
