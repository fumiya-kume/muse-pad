import Foundation

struct RoomAsset: Codable, Equatable, Identifiable {
    enum Kind: String, Codable { case image, video, html, zip }
    let id: UUID
    let kind: Kind
    let bytes: Int
    let pixels: SpacePixels?
    let duration: Double?
    let files: Int

    init(_ kind: Kind, bytes: Int, pixels: SpacePixels? = nil, duration: Double? = nil,
         files: Int = 1, id: UUID = UUID()) {
        self.id = id
        self.kind = kind
        self.bytes = bytes
        self.pixels = pixels
        self.duration = duration
        self.files = files
    }
}

struct SavedPanel: Codable, Equatable, Identifiable {
    var id: String { name }
    let name: String
    var asset: RoomAsset
    let layout: CardLayout
    let window: RoomSpan?
    var words: [String]
    var access: WidgetAccess

    var entry: RoomCommand.Object {
        var result: RoomCommand.Object = ["name": name, "kind": asset.kind.rawValue,
            "size": layout.size, "side": layout.side, "hosts": access.report, "words": words]
        result["from"] = window?.from.description as Any? ?? NSNull()
        result["to"] = window?.to.description as Any? ?? NSNull()
        return result
    }

    func receipt(inCall: Bool) -> RoomCommand.Object {
        var result: RoomCommand.Object = [
            "saved": name, "bytes": asset.bytes, "side": layout.side, "size": layout.canvas,
            "window": window?.description ?? "manual", "shown_in_call": inCall, "hosts": access.report
        ]
        if asset.kind == .zip {
            result["kind"] = "zip"
            result["files"] = asset.files
        }
        if let pixels = asset.pixels {
            result["width"] = pixels.width
            result["height"] = pixels.height
            if pixels.crops(in: layout) { result["note"] = "The center will fill the panel. Edges will be cropped." }
        }
        return result
    }
}

/// Preserve the array in existing archives. A malformed entry cannot hide
/// other schedules, or grant a second lease for the same schedule name.
@propertyWrapper
struct StoredNotices: Codable, Equatable {
    var wrappedValue: [PanelNotice]
    init(wrappedValue: [PanelNotice]) { self.wrappedValue = wrappedValue }

    init(from decoder: Decoder) throws {
        var rows = try decoder.unkeyedContainer()
        wrappedValue = []
        while !rows.isAtEnd, wrappedValue.count < 8 {
            let row = try rows.superDecoder()
            guard let notice = try? PanelNotice(from: row), notice.validStoredNotice,
                  !wrappedValue.contains(where: { $0.name == notice.name || $0.id == notice.id }) else { continue }
            wrappedValue.append(notice)
        }
    }

    func encode(to encoder: Encoder) throws { try wrappedValue.encode(to: encoder) }
}

/// A day in 'attempted' is closed unless this matching record explicitly
/// proves it can be retried. It is removed atomically before a sender starts.
struct PendingNotice: Codable, Equatable {
    let revision: UUID
    let day: Int
    let previous: Int?
    let attempts: Int
    let retryAfter: Date
    var serviceDelay: LinkCooldown? = nil
    // Legacy reservations have no policy token. They remain eligible only
    // if the paired phone's original policy is unchanged.
    var noticePolicyID: UUID? = nil

    func restored(at now: LinkInstant) -> Self {
        var copy = self
        copy.serviceDelay = LinkCooldown.restoredRetry(serviceDelay, deadline: retryAfter, at: now)
        return copy
    }

    func ready(at now: LinkInstant) -> Bool {
        guard let serviceDelay else { return now.wall >= retryAfter }
        return serviceDelay.isValidRetry && serviceDelay.remaining(at: now.elapsed) == 0
    }

    fileprivate static func validDay(_ day: Int) -> Bool {
        guard (10101...99991231).contains(day) else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = DateComponents(year: day / 10000, month: day / 100 % 100, day: day % 100)
        return date.isValidDate(in: calendar)
    }

    func matches(_ notice: PanelNotice, after lastDay: Int?) -> Bool {
        revision == notice.id && (0..<3).contains(attempts) &&
            Self.validDay(day) && (previous.map(Self.validDay) ?? true) &&
            (lastDay == day || lastDay == previous) && day > (previous ?? 0) &&
            retryAfter.timeIntervalSinceReferenceDate.isFinite && serviceDelay?.isValidRetry != false
    }
}

struct RoomLibrary: Codable, Equatable {
    private enum CodingKeys: String, CodingKey {
        case memo, day, night, actions, panels, notices, deviceChat, deviceChatGeneration, attempted, pendingNotices
    }

    var memo = ""
    var day: RoomAsset?
    var night: RoomAsset?
    var actions: [String: RoomAsset] = [:]
    // Oldest to newest full save. A data-only refresh leaves the order intact.
    var panels: [SavedPanel] = []
    @StoredNotices var notices: [PanelNotice] = []
    var deviceChat: UUID?
    var deviceChatGeneration: UUID?
    var attempted: [String: Int] = [:]
    var pendingNotices: [String: PendingNotice]?

    /// A rewind before submission may have restored the previous day's
    /// marker. Revocation or expiry must also close the reserved display day.
    mutating func closePending(for name: String) {
        guard let record = pendingNotices?[name] else { return }
        attempted[name] = max(attempted[name] ?? 0, record.day)
        setPending(nil, for: name)
    }

    mutating func setPending(_ pending: PendingNotice?, for name: String) {
        var next = pendingNotices ?? [:]
        next[name] = pending
        pendingNotices = next.isEmpty ? nil : next
    }

    var assets: [RoomAsset] {
        [day, night].compactMap { $0 } + Array(actions.values) + panels.map(\.asset)
    }

    func background(dark: Bool) -> RoomAsset? { dark ? night ?? day : day ?? night }

    mutating func setBackground(_ asset: RoomAsset, nightOnly: Bool) {
        if nightOnly { night = asset }
        else {
            day = asset
            night = nil
        }
    }

    mutating func clearBackground(_ target: String) {
        if target == "day" || target == "all" { day = nil }
        if target == "night" || target == "all" { night = nil }
    }

    mutating func migrateNames() {
        for old in actions.keys.sorted() {
            guard let canonical = try? SpaceInput.action(old), old != canonical else { continue }
            let legacy = actions.removeValue(forKey: old)
            if actions[canonical] == nil { actions[canonical] = legacy }
        }
    }

    func checkAction(_ name: String) throws {
        guard actions[name] != nil || actions.count < 16 else { throw RoomFailure("16 actions already saved") }
    }

    mutating func putAction(_ asset: RoomAsset, as name: String) throws {
        try checkAction(name)
        guard asset.kind == .video else { throw RoomFailure("An action requires a movie") }
        actions[name] = asset
    }

    func action(named key: String, dark: Bool) -> RoomAsset? {
        if dark && !key.hasSuffix("-night"), let variant = actions[key + "-night"] { return variant }
        return actions[key]
    }

    func loop(phase: RoomPhase, dark: Bool) -> RoomAsset? {
        guard let base = background(dark: dark) else { return nil }
        let name: String
        switch phase {
        case .idle: return base
        case .wait: name = "listen"
        default: name = phase.rawValue
        }
        return action(named: name, dark: dark) ?? base
    }

    func panel(_ name: String) -> SavedPanel? { panels.first { $0.name == name } }

    func checkPanel(_ name: String) throws {
        guard panel(name) != nil || panels.count < 12 else { throw RoomFailure("12 widgets already saved") }
    }

    mutating func put(_ panel: SavedPanel) throws {
        try checkPanel(panel.name)
        panels.removeAll { $0.name == panel.name }
        panels.append(panel)
    }

    /// Reject any edit aimed at a retired full save.
    mutating func edit(_ name: String, revision: UUID? = nil,
                       _ edit: (inout SavedPanel) throws -> Void) throws {
        guard let index = panels.firstIndex(where: { $0.name == name }),
              revision == nil || revision == panels[index].access.revision else {
            throw RoomFailure("Widget is missing or changed")
        }
        try edit(&panels[index])
    }

    func scheduled(at time: RoomMinute) -> String? {
        scheduledBySide(at: time).values.min()
    }

    func scheduledBySide(at time: RoomMinute) -> [RoomPanel: String] {
        var result: [RoomPanel: String] = [:]
        for panel in panels where panel.window?.contains(time) == true {
            let side: RoomPanel = panel.layout.side == "right" ? .chat : .widgets
            result[side] = min(panel.name, result[side] ?? panel.name)
        }
        return result
    }

    mutating func put(_ notice: PanelNotice) throws {
        let existing = notices.firstIndex { $0.name == notice.name }
        guard existing != nil || notices.count < 8 else { throw RoomFailure("Eight notices already scheduled") }
        if let existing {
            if notices[existing] != notice {
                // A replacement may have a later window on the same day.
                // Release only a reservation that is still provably unsent.
                if let pending = pendingNotices?[notice.name],
                   pending.matches(notices[existing], after: attempted[notice.name]) {
                    attempted[notice.name] = pending.previous
                }
                setPending(nil, for: notice.name)
            }
            notices[existing] = notice
        }
        else { notices.append(notice) }
    }

    mutating func removeNotice(_ name: String) throws {
        guard let i = notices.firstIndex(where: { $0.name == name }) else { throw RoomFailure("Notice not found") }
        notices.remove(at: i)
        attempted[name] = nil
        setPending(nil, for: name)
    }

    /// A rewind may have released the attempted marker while a newer
    /// display day still owns this schedule's one retry record.
    func reservedThrough(_ name: String) -> Int {
        max(attempted[name] ?? 0, pendingNotices?[name]?.day ?? 0)
    }

    mutating func claim(_ notice: PanelNotice, at now: Date, zone: TimeZone = .autoupdatingCurrent) -> Bool {
        guard notices.contains(notice),
              let event = notice.due(at: now, after: reservedThrough(notice.name), zone: zone) else { return false }
        attempted[notice.name] = event.day
        setPending(nil, for: notice.name)
        return true
    }
}

/// Each dictionary value is decoded separately. Even a broken retry may
/// still identify a reserved display day, but it can never authorize a send.
private struct StoredDeliveryEntry<Value: Decodable>: Decodable {
    private enum Field: String, CodingKey { case day }
    let value: Value?
    var reservedDay: Int?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
        if value == nil, let fields = try? decoder.container(keyedBy: Field.self) {
            reservedDay = try? fields.decode(Int.self, forKey: .day)
        }
    }
}

extension RoomLibrary {
    init(from decoder: Decoder) throws {
        self.init()
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        memo = try fields.decode(String.self, forKey: .memo)
        day = try fields.decodeIfPresent(RoomAsset.self, forKey: .day)
        night = try fields.decodeIfPresent(RoomAsset.self, forKey: .night)
        actions = try fields.decode([String: RoomAsset].self, forKey: .actions)
        panels = try fields.decode([SavedPanel].self, forKey: .panels)
        _notices = try fields.decodeIfPresent(StoredNotices.self, forKey: .notices) ?? StoredNotices(wrappedValue: [])
        deviceChat = try fields.decodeIfPresent(UUID.self, forKey: .deviceChat)
        if fields.contains(.deviceChatGeneration) {
            deviceChatGeneration = try fields.decode(UUID.self, forKey: .deviceChatGeneration)
        }

        // The original format already stored closed days, but no retry map.
        // A missing or unreadable day ledger cannot prove any schedule is new.
        guard let days = try? fields.decode([String: StoredDeliveryEntry<Int>].self, forKey: .attempted) else {
            notices = []
            return
        }
        var damaged = Set<String>()
        for (name, row) in days {
            guard let day = row.value, PendingNotice.validDay(day) else {
                damaged.insert(name)
                continue
            }
            attempted[name] = day
        }
        notices.removeAll { damaged.contains($0.name) }
        guard fields.contains(.pendingNotices) else { return }
        guard let retries = try? fields.decode([String: StoredDeliveryEntry<PendingNotice>].self,
                                               forKey: .pendingNotices) else {
            let closed = Set(attempted.keys)
            notices.removeAll { !closed.contains($0.name) }
            return
        }
        for notice in notices {
            let name = notice.name
            guard let row = retries[name] else { continue }
            if let retry = row.value, retry.matches(notice, after: attempted[name]) {
                setPending(retry, for: name)
            } else if let day = row.value?.day ?? row.reservedDay, PendingNotice.validDay(day) {
                // In a pre-send clock rollback, attempted can still be the
                // preceding day. Losing proof must never reopen this one.
                attempted[name] = max(attempted[name] ?? 0, day)
            } else if attempted[name] == nil {
                damaged.insert(name)
            }
        }
        notices.removeAll { damaged.contains($0.name) }
    }
}

/// A storage root contains one immutable payload per revision and one atomic index.
/// The index is the only point at which a revision becomes visible. No incoming name
/// participates in a filesystem lookup.
final class RoomArchive {
    struct Envelope: Codable {
        let scope: String?
        let library: RoomLibrary
    }

    /// Check the exact directory. fileExists can return false for an access
    /// error, and a recursive removal can report a missing child midway.
    struct Erasure {
        var inspect: (URL) throws -> Void = { url in
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
        }
        var remove: (URL) throws -> Void = { url in try FileManager.default.removeItem(at: url) }

        private func missing(_ error: Error) -> Bool {
            if let failure = error as? CocoaError {
                return failure.code == .fileNoSuchFile || failure.code == .fileReadNoSuchFile
            }
            return (error as? POSIXError)?.code == .ENOENT
        }

        private func present(_ url: URL) throws -> Bool {
            do {
                try inspect(url)
                return true
            } catch let error where missing(error) {
                return false
            }
        }

        fileprivate func confirmRemoval(of url: URL) throws {
            guard try present(url) else { return }
            do { try remove(url) }
            catch let error where missing(error) {
                // A missing path during removal still requires the final check.
            }
            if try present(url) { throw RoomArchive.storage }
        }
    }

    private let root: URL
    private let index: URL
    private let erasure: Erasure
    private let manager = FileManager.default
    private let scope: String?
    private var staging = [UUID: URL]()
    private static let storage = RoomFailure("Private storage unavailable")

    init(root: URL, scope: String?, erasure: Erasure = Erasure()) {
        self.root = root
        self.index = root.appendingPathComponent("Library.plist")
        self.scope = scope
        self.erasure = erasure
    }

    private func prepare() throws {
        do {
            #if os(iOS)
            try manager.createDirectory(at: root, withIntermediateDirectories: true,
                                        attributes: [.protectionKey: FileProtectionType.complete])
            var folder = root
            var settings = URLResourceValues()
            settings.isExcludedFromBackup = true
            try folder.setResourceValues(settings)
            #else
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            #endif
        } catch { throw Self.storage }
    }

    func load(willReplace: () -> Void = {}) throws -> RoomLibrary {
        try prepare()
        // A failed access check can look just like a missing file. Only a
        // successful directory read is evidence for pruning a missing entry.
        let contents: Set<String>
        do { contents = Set(try manager.contentsOfDirectory(atPath: root.path)) }
        catch { throw Self.storage }
        guard contents.contains(index.lastPathComponent) else {
            prune(keeping: [])
            return RoomLibrary()
        }
        let envelope: Envelope
        do {
            envelope = try PropertyListDecoder().decode(Envelope.self, from: Data(contentsOf: index))
        } catch { throw Self.storage }
        guard envelope.scope == scope else {
            willReplace()
            try erase()
            try prepare()
            return RoomLibrary()
        }
        var saved = envelope.library
        saved.migrateNames()
        func present(_ asset: RoomAsset) -> Bool { contents.contains(file(asset).lastPathComponent) }
        saved.panels.removeAll { !present($0.asset) }
        saved.actions = saved.actions.filter { present($0.value) }
        if let day = saved.day, !present(day) { saved.day = nil }
        if let night = saved.night, !present(night) { saved.night = nil }
        if saved != envelope.library { try publish(saved) }
        else { prune(keeping: saved.assets) }
        return saved
    }

    func file(_ id: UUID, movie: Bool = false) -> URL {
        root.appendingPathComponent(id.uuidString + (movie ? ".mp4" : ".room"))
    }
    func file(_ asset: RoomAsset) -> URL { file(asset.id, movie: asset.kind == .video) }

    private func exists(_ asset: RoomAsset) -> Bool { manager.fileExists(atPath: file(asset).path) }

    func checkRoom(for length: Int) throws {
        guard (0...32 * SpaceInput.mib).contains(length) else { throw SpaceInput.tooLarge }
        #if os(iOS)
        guard let capacity = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage,
              capacity >= Int64(length + 32 * SpaceInput.mib) else { throw RoomFailure("Insufficient storage") }
        #endif
    }

    private func write(_ bytes: Data, to url: URL) throws {
        do {
            #if os(iOS)
            try bytes.write(to: url, options: [.atomic, .completeFileProtection])
            #else
            try bytes.write(to: url, options: [.atomic])
            #endif
        } catch { throw Self.storage }
    }

    /// A refusal can be much smaller than the full library. Keep only
    /// opaque stops in this independent, protected recovery record.
    private var stopRecord: URL { root.appendingPathComponent("WidgetStops.plist") }

    func saveWidgetStops(_ keys: Set<String>) throws {
        guard !keys.isEmpty, keys.count <= 12 * 8 else { throw Self.storage }
        try write(try PropertyListEncoder().encode(keys.sorted()), to: stopRecord)
    }

    func loadWidgetStops() throws -> Set<String> {
        guard try manager.contentsOfDirectory(atPath: root.path).contains(stopRecord.lastPathComponent)
        else { return [] }
        let data = try Data(contentsOf: stopRecord)
        guard data.count <= 16 * 1024,
              let list = try? PropertyListDecoder().decode([String].self, from: data), !list.isEmpty,
              list.count <= 12 * 8,
              list.allSatisfy({ Data(base64Encoded: $0)?.count == 32 }) else { throw Self.storage }
        return Set(list)
    }

    func clearWidgetStops() throws {
        guard try manager.contentsOfDirectory(atPath: root.path).contains(stopRecord.lastPathComponent)
        else { return }
        guard try manager.attributesOfItem(atPath: stopRecord.path)[.type] as? FileAttributeType == .typeRegular
        else { throw Self.storage }
        try manager.removeItem(at: stopRecord)
    }

    /// Emergency stops can only close a display day or retire the one
    /// dedicated thread. No recipient, message or retry grant is stored.
    private var noticeStopRecord: URL { root.appendingPathComponent("NoticeStops.plist") }

    func loadNoticeStops() throws -> Set<Data> {
        guard try manager.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory
        else { throw Self.storage }
        guard try manager.contentsOfDirectory(atPath: root.path).contains(noticeStopRecord.lastPathComponent)
        else { return [] }
        let attributes = try manager.attributesOfItem(atPath: noticeStopRecord.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, (1...2048).contains(size.intValue)
        else { throw Self.storage }
        let data = try Data(contentsOf: noticeStopRecord)
        guard data.count == size.intValue,
              let list = try? PropertyListDecoder().decode([Data].self, from: data),
              (1...9).contains(list.count), list.allSatisfy({ $0.count == 32 }),
              Set(list).count == list.count else { throw Self.storage }
        return Set(list)
    }

    func addNoticeStops(_ keys: Set<Data>) throws {
        guard !keys.isEmpty, keys.count <= 9, keys.allSatisfy({ $0.count == 32 }) else { throw Self.storage }
        let previous = try loadNoticeStops()
        let next = previous.union(keys)
        guard next.count <= 9 else { throw Self.storage }
        if next == previous { return }
        let data = try PropertyListEncoder().encode(next.sorted { $0.lexicographicallyPrecedes($1) })
        try write(data, to: noticeStopRecord)
    }

    func clearNoticeStops(_ expected: Set<Data>) throws {
        guard !expected.isEmpty, try loadNoticeStops() == expected else { throw Self.storage }
        try manager.removeItem(at: noticeStopRecord)
    }

    func stage(_ data: Data, as id: UUID, movie: Bool = false) throws -> URL {
        try checkRoom(for: data.count)
        let url = file(id, movie: movie)
        guard !data.isEmpty, staging[id] == nil, !manager.fileExists(atPath: url.path),
              !manager.fileExists(atPath: file(id, movie: !movie).path) else { throw Self.storage }
        try write(data, to: url)
        staging[id] = url
        return url
    }

    /// A failed schedule save may be retried only against the same stored
    /// room. Unlike load(), this never creates, repairs, prunes or replaces.
    func matchesPublished(_ library: RoomLibrary,
                          applyingStops stopped: (SavedPanel, String) -> Bool = { _, _ in false }) throws -> Bool {
        guard try manager.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory,
              try manager.attributesOfItem(atPath: index.path)[.type] as? FileAttributeType == .typeRegular
        else { throw Self.storage }
        let bytes = try Data(contentsOf: index)
        let saved = try PropertyListDecoder().decode(Envelope.self, from: bytes)
        guard saved.scope == scope else { return false }
        var snapshot = saved.library
        if snapshot == library { return true }
        // An independently recorded refusal may already be effective in
        // memory. Normalize only unanswered hosts of that exact revision.
        // A changed grant, revision, schedule or any other edit still fails.
        for index in snapshot.panels.indices {
            let panel = snapshot.panels[index]
            for host in panel.access.pending where stopped(panel, host) {
                try snapshot.panels[index].access.decide(.decline, hosts: [host], revision: panel.access.revision)
            }
        }
        return snapshot == library
    }

    func publish(_ library: RoomLibrary) throws {
        guard library.assets.allSatisfy(exists) else { throw RoomFailure("An asset is missing") }
        guard let bytes = try? PropertyListEncoder().encode(Envelope(scope: scope, library: library)) else {
            throw Self.storage
        }
        try write(bytes, to: index)
        for asset in library.assets where staging[asset.id] == file(asset) { staging[asset.id] = nil }
        prune(keeping: library.assets)
    }

    func discard(_ id: UUID) {
        // A failed validation owns just one staged file. Never infer a second
        // filename or touch the original import, even when cleanup runs twice.
        guard let url = staging.removeValue(forKey: id), manager.fileExists(atPath: url.path) else { return }
        try? manager.removeItem(at: url)
    }

    private func prune(keeping assets: [RoomAsset]) {
        let used = Set(assets.map { file($0).lastPathComponent }).union(staging.values.map(\.lastPathComponent))
        let listing = (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for url in listing where ["room", "mp4"].contains(url.pathExtension) {
            guard UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil,
                  !used.contains(url.lastPathComponent) else { continue }
            try? manager.removeItem(at: url)
        }
    }

    func erase() throws {
        do { try erasure.confirmRemoval(of: root) }
        catch { throw Self.storage }
        staging.removeAll()
    }
}
