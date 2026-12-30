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
    private let remove: (URL) throws -> Void
    private var file: URL { root.appendingPathComponent("choices") }
    init(container: URL? = nil,
         commit: @escaping (Data, URL) throws -> Void = {
             try $0.write(to: $1, options: [.atomic, .completeFileProtection])
         },
         remove: @escaping (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) {
        let base = container ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = base.appendingPathComponent("Voice", isDirectory: true)
        self.commit = commit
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

    func save(_ choices: MediaChoices, owner: String) throws {
        guard !owner.isEmpty, choices.valid else { throw RoomFailure("Review the listening choices.") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(choices)
        let scope = digest(Data(owner.utf8))
        let record = Record(version: 1, scope: scope, payload: data, checksum: digest(scope + data))
        var directory = root
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtectionType.complete])
        var policy = URLResourceValues()
        policy.isExcludedFromBackup = true
        try directory.setResourceValues(policy)
        let bytes = try encoder.encode(record)
        guard bytes.count <= 12 * 1024 * 1024 else { throw RoomFailure("Audio preferences exceed storage budget.") }
        try commit(bytes, file)
    }

    func read(owner: String, requireExisting: Bool = false) throws -> MediaChoices {
        guard try exists(file) else {
            if requireExisting { throw LinkFailure.storage }
            return MediaChoices()
        }
        let info = try file.resourceValues(forKeys: [.fileSizeKey])
        guard let bytes = info.fileSize, bytes <= 12 * 1024 * 1024 else { throw RoomFailure("Unreadable audio preferences.") }
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
        guard record.version == 1, record.checksum == digest(record.scope + record.payload) else {
            throw RoomFailure("Damaged audio preferences.")
        }
        guard record.scope == digest(Data(owner.utf8)) else {
            if requireExisting { throw LinkFailure.storage }
            try erase()
            return MediaChoices()
        }
        let result = try JSONDecoder().decode(MediaChoices.self, from: record.payload)
        guard result.valid else { throw RoomFailure("Damaged audio preferences.") }
        return result
    }

    func erase() throws {
        guard try exists(root) else { return }
        try remove(root)
        if try exists(root) { throw LinkFailure.storage }
    }
}
#endif
