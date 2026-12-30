#if os(iOS)
import Foundation
import CryptoKit
import Darwin

enum WakeMethod: String, Codable {
    case standard, text, practice, trained, paused
}

struct MediaChoices: Codable, Equatable {
    var enabled = false
    var handsFree = false
    var method = WakeMethod.standard
    var personalText = ""
    var profile: LocalWakeProfile?
    // Only a completed transferable set and an explicitly installed detector
    // survive relaunch. Activation and recording deletion share one atomic write.
    var enrollment: WakeEnrollment?
    var declinedTransfer: Bool?
    var trained: ApprovedWake?
    var shortcuts = QuickBook()
    var musicConnected = false
    var shareMusic = false
    var controlMusic = false
    var allowVolume = false
    var spokenNotes = true
    var syntheticBackup = false

    var valid: Bool {
        if method == .text && (personalText.isEmpty || personalText.count > 20) { return false }
        if method == .practice && profile == nil { return false }
        if let profile, !profile.valid { return false }
        if method == .trained && trained == nil { return false }
        if let trained, !trained.valid { return false }
        if let enrollment, !enrollment.valid { return false }
        return shortcuts.saved.count <= 100 && shortcuts.saved.allSatisfy { (1...5).contains($0.steps.count) }
    }
}

/// There is only one paired owner. Bind a protected local payload to its opaque
/// pairing scope. A checksum detects accidental damage even to valid JSON.
struct MediaStorage {
    private struct Record: Codable {
        let version: Int
        let scope: Data
        let payload: Data
        let checksum: Data
    }
    private let root: URL
    private let commit: (Data, URL) throws -> Void
    private let commitRestrictions: (Data, URL) throws -> Void
    private let remove: (URL) throws -> Void
    private var file: URL { root.appendingPathComponent("choices") }
    private var restrictionsFile: URL { root.appendingPathComponent("revocations") }
    // The verified owner can be temporarily unmounted while iPad is locked.
    // Keep even an unwritable revocation across that transition.
    private final class Pending {
        var byOwner = [Data: MediaRevocations]()
    }
    private let pending = Pending()

    init(container: URL? = nil,
         commit: @escaping (Data, URL) throws -> Void = {
             try $0.write(to: $1, options: [.atomic, .completeFileProtection])
         },
         commitRestrictions: @escaping (Data, URL) throws -> Void = {
             try $0.write(to: $1, options: [.atomic, .completeFileProtection])
         },
         remove: @escaping (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) {
        let base = container ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = base.appendingPathComponent("Voice", isDirectory: true)
        self.commit = commit
        self.commitRestrictions = commitRestrictions
        self.remove = remove
    }

    // An inaccessible or malformed path is not evidence that the old
    // recordings are gone. Inspect the entry itself, including a broken link.
    private func exists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        guard errno == ENOENT else { throw LinkFailure.storage }
        return false
    }
    private func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    private func encoded<T: Encodable>(_ value: T, scope: Data) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(value)
        let record = Record(version: 1, scope: scope, payload: data, checksum: digest(scope + data))
        var directory = root
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtectionType.complete])
        var policy = URLResourceValues()
        policy.isExcludedFromBackup = true
        try directory.setResourceValues(policy)
        let bytes = try encoder.encode(record)
        guard bytes.count <= 12 * 1024 * 1024 else { throw RoomFailure("Audio preferences exceed storage budget.") }
        return bytes
    }

    private func record(at url: URL) throws -> Record {
        let info = try url.resourceValues(forKeys: [.fileSizeKey])
        guard let bytes = info.fileSize, bytes <= 12 * 1024 * 1024 else { throw RoomFailure("Unreadable audio preferences.") }
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
        guard record.version == 1, record.checksum == digest(record.scope + record.payload) else {
            throw RoomFailure("Damaged audio preferences.")
        }
        return record
    }

    func save(_ choices: MediaChoices, owner: String) throws {
        guard !owner.isEmpty, choices.valid else { throw RoomFailure("Review the listening choices.") }
        let data = try encoded(choices, scope: digest(Data(owner.utf8)))
        try commit(data, file)
        // A partial write or a writer that returned without replacing the
        // old record must not cause us to retire a durable revocation.
        guard try Data(contentsOf: file, options: .mappedIfSafe) == data else { throw LinkFailure.storage }
    }

    private func restrictions(scope: Data) throws -> MediaRevocations {
        var result = pending.byOwner[scope] ?? MediaRevocations()
        if try exists(restrictionsFile) {
            let stored = try record(at: restrictionsFile)
            guard stored.scope == scope else { throw LinkFailure.storage }
            result.merge(try JSONDecoder().decode(MediaRevocations.self, from: stored.payload))
        }
        return result
    }

    func saveIssue(owner: String) -> MediaSaveIssue? {
        let scope = digest(Data(owner.utf8))
        if pending.byOwner[scope] != nil { return .untilQuit }
        guard let stops = try? restrictions(scope: scope) else { return .notSaved }
        return stops.isEmpty ? nil : .restrictionsSaved
    }

    /// Write the restrictions independently of the potentially much larger
    /// or unreadable voice data. Neither storage recovery nor a new request
    /// may undo a previous stop.
    func restrict(_ stops: MediaRevocations, owner: String) throws {
        guard !owner.isEmpty else { throw LinkFailure.storage }
        let scope = digest(Data(owner.utf8))
        pending.byOwner[scope, default: MediaRevocations()].merge(stops)
        let combined = try restrictions(scope: scope)
        try commitRestrictions(encoded(combined, scope: scope), restrictionsFile)
        let stored = try record(at: restrictionsFile)
        guard stored.scope == scope, try JSONDecoder().decode(MediaRevocations.self, from: stored.payload) == combined
        else { throw LinkFailure.storage }
        pending.byOwner[scope] = nil
    }

    /// An unrelated save or a late asynchronous completion cannot silently
    /// widen a restricted choice. Only a fresh local decision can do that.
    func saveCurrent(_ choices: MediaChoices, owner: String, localDecision: Bool) throws {
        let scope = digest(Data(owner.utf8))
        let stops = try restrictions(scope: scope)
        guard localDecision || stops.applying(to: choices) == choices else { throw LinkFailure.storage }
        try save(choices, owner: owner)
        // Primary file first. A crash between these operations leaves the
        // more restrictive decision in place.
        if !stops.isEmpty {
            if try exists(restrictionsFile) { try FileManager.default.removeItem(at: restrictionsFile) }
            pending.byOwner[scope] = nil
        }
    }

    func read(owner: String, requireExisting: Bool = false) throws -> MediaChoices {
        let scope = digest(Data(owner.utf8))
        guard try exists(file) else {
            if requireExisting { throw LinkFailure.storage }
            return try restrictions(scope: scope).applying(to: MediaChoices())
        }
        let record = try self.record(at: file)
        guard record.scope == scope else {
            if requireExisting { throw LinkFailure.storage }
            try erase()
            return MediaChoices()
        }
        let result = try JSONDecoder().decode(MediaChoices.self, from: record.payload)
        guard result.valid else { throw RoomFailure("Damaged audio preferences.") }
        return try restrictions(scope: scope).applying(to: result)
    }

    func erase() throws {
        if try exists(root) {
            try remove(root)
            if try exists(root) { throw LinkFailure.storage }
        }
        pending.byOwner.removeAll()
    }
}
#endif
