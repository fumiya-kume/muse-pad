#if os(iOS)
import CryptoKit
import Foundation
import Security

/// The two apps have separate sandboxes, access groups and Keychain items.
/// The installation identifier lives only in an unbacked-up directory.
/// A missing or locked key never silently replaces an existing archive.
struct NearbyStorage {
    enum Scope { case companion, iPadOwner }
    private let scope: Scope

    init(scope: Scope = .companion) { self.scope = scope }

    private let root = URL.applicationSupportDirectory.appending(path: "PrivatePhone", directoryHint: .isDirectory)
    private let manager = FileManager.default
    private var installation: URL { root.appending(path: "installation") }
    private var snapshot: URL { root.appending(path: "snapshot") }
    private var erasing: URL { root.appending(path: "erasing") }

    private var service: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "MusePad") + ".nearby",
         kSecAttrSynchronizable as String: false]
    }

    private func item(_ id: UUID) -> [String: Any] {
        var query = service
        query[kSecAttrAccount as String] = id.uuidString
        return query
    }

    private func exists(_ url: URL) throws -> Bool {
        if scope == .companion { return manager.fileExists(atPath: url.path) }
        // fileExists also returns false for an inaccessible path. That is
        // not proof of absence for a registration or deletion decision.
        do {
            _ = try manager.attributesOfItem(atPath: url.path)
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }

    private func installedID() throws -> UUID {
        let data = try Data(contentsOf: installation)
        guard let name = String(data: data, encoding: .utf8), let id = UUID(uuidString: name) else {
            throw NearbyWire.Problem.storage
        }
        return id
    }

    private func readKey(_ id: UUID) throws -> SymmetricKey {
        var query = item(id)
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        guard status == errSecSuccess, let data = value as? Data, data.count == 32 else {
            throw NearbyWire.Problem.storage
        }
        return SymmetricKey(data: data)
    }

    func load<T: Decodable>(_ type: T.Type) throws -> T? {
        if try exists(erasing) { try erase() }
        guard try exists(root) else { return nil }
        let key = try readKey(installedID())
        let bytes = try Data(contentsOf: snapshot)
        guard bytes.count <= 2_000_000 else { throw NearbyWire.Problem.storage }
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key)
        return try JSONDecoder().decode(T.self, from: plain)
    }

    func save<T: Encodable>(_ value: T) throws {
        guard try exists(erasing) == false else { throw NearbyWire.Problem.storage }
        let bytes = try JSONEncoder().encode(value)
        guard bytes.count <= 1_999_950 else { throw NearbyWire.Problem.storage }
        let key: SymmetricKey
        if try exists(root) {
            key = try readKey(installedID())
        } else {
            var directory = root
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.protectionKey: FileProtectionType.complete])
            var resources = URLResourceValues()
            resources.isExcludedFromBackup = true
            try directory.setResourceValues(resources)
            let id = UUID()
            try Data(id.uuidString.utf8).write(to: installation, options: [.atomic, .completeFileProtection])
            key = SymmetricKey(size: .bits256)
            var attributes = item(id)
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            attributes[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
            guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
                throw NearbyWire.Problem.storage
            }
        }
        guard let sealed = try AES.GCM.seal(bytes, using: key).combined else { throw NearbyWire.Problem.storage }
        try sealed.write(to: snapshot, options: [.atomic, .completeFileProtection])
    }

    // iPad only. Both the device-only receipt and its encrypted fallback
    // share the existing owner eraser. The companion never uses this account.
    private var restriction: URL { root.appending(path: "restriction") }

    private func restrictionItem(_ installation: UUID) -> [String: Any] {
        var query = service
        query[kSecAttrAccount as String] = "restriction." + installation.uuidString
        return query
    }

    func recordRestriction<T: Codable & Equatable>(_ value: T, initialize: () throws -> Void) throws {
        guard scope == .iPadOwner else { throw NearbyWire.Problem.storage }
        if try exists(root) == false { try initialize() }
        let id = try installedID()
        let bytes = try JSONEncoder().encode(value)
        var attributes = restrictionItem(id)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        attributes[kSecValueData as String] = bytes
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status != errSecSuccess && status != errSecDuplicateItem {
            // Keychain writes and protected file writes can fail independently.
            let box = try AES.GCM.seal(bytes, using: readKey(id), authenticating: Data("restriction".utf8))
            guard let sealed = box.combined else { throw NearbyWire.Problem.storage }
            try sealed.write(to: restriction, options: [.atomic, .completeFileProtection])
        }
        guard try readRestriction(T.self) == value else { throw NearbyWire.Problem.storage }
    }

    func readRestriction<T: Decodable & Equatable>(_ type: T.Type) throws -> T? {
        guard scope == .iPadOwner else { throw NearbyWire.Problem.storage }
        guard try exists(root) else { return nil }
        let id = try installedID()
        var query = restrictionItem(id)
        query[kSecReturnData as String] = true
        var raw: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &raw)
        var record: T?
        if status == errSecSuccess, let data = raw as? Data {
            record = try JSONDecoder().decode(type, from: data)
        } else if status != errSecItemNotFound { throw NearbyWire.Problem.storage }
        if try exists(restriction) {
            let bytes = try Data(contentsOf: restriction)
            let box = try AES.GCM.SealedBox(combined: bytes)
            let plain = try AES.GCM.open(box, using: readKey(id), authenticating: Data("restriction".utf8))
            let file = try JSONDecoder().decode(type, from: plain)
            guard record == nil || record == file else { throw NearbyWire.Problem.storage }
            record = file
        }
        return record
    }

    func clearRestriction() throws {
        guard scope == .iPadOwner else { throw NearbyWire.Problem.storage }
        guard try exists(root) else { return }
        let id = try installedID()
        let status = SecItemDelete(restrictionItem(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw NearbyWire.Problem.storage }
        if try exists(restriction) { try manager.removeItem(at: restriction) }
    }

    /// The display can have a damaged installation file, or an orphaned
    /// device-only key after an interrupted removal. Use only this app's
    /// dedicated nearby service. No installation, secret or snapshot read
    /// is needed to finish a confirmed removal.
    static func eraseOwner(archiveExists: () throws -> Bool, mark: () throws -> Void,
                           removeKeys: () -> OSStatus, findKey: () -> OSStatus,
                           removeArchive: () throws -> Void) throws {
        let present = try archiveExists()
        if present { try mark() }
        let result = removeKeys()
        guard result == errSecSuccess || result == errSecItemNotFound,
              findKey() == errSecItemNotFound else { throw NearbyWire.Problem.storage }
        if present { try removeArchive() }
        guard try archiveExists() == false else { throw NearbyWire.Problem.storage }
    }

    func erase() throws {
        if scope == .iPadOwner {
            try Self.eraseOwner(archiveExists: { try exists(root) }, mark: {
                if try exists(erasing) == false {
                    try Data([1]).write(to: erasing, options: [.atomic, .completeFileProtection])
                }
            }, removeKeys: {
                SecItemDelete(service as CFDictionary)
            }, findKey: {
                var query = service
                query[kSecReturnAttributes as String] = true
                var result: CFTypeRef?
                return SecItemCopyMatching(query as CFDictionary, &result)
            }, removeArchive: {
                try manager.removeItem(at: root)
            })
            return
        }

        // The separate iPhone helper removes only its current pairing.
        guard manager.fileExists(atPath: root.path) else { return }
        if !manager.fileExists(atPath: erasing.path) {
            try Data([1]).write(to: erasing, options: [.atomic, .completeFileProtection])
        }
        if let id = try? installedID() {
            let status = SecItemDelete(item(id) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw NearbyWire.Problem.storage }
        }
        try manager.removeItem(at: root)
    }
}
#endif
