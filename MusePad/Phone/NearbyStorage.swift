#if os(iOS)
import CryptoKit
import Foundation
import Security

/// The two apps have separate sandboxes, access groups and Keychain items.
/// The installation identifier lives only in an unbacked-up directory.
/// A missing or locked key never silently replaces an existing archive.
struct NearbyStorage {
    private let root = URL.applicationSupportDirectory.appending(path: "PrivatePhone", directoryHint: .isDirectory)
    private let manager = FileManager.default
    private var installation: URL { root.appending(path: "installation") }
    private var snapshot: URL { root.appending(path: "snapshot") }
    private var erasing: URL { root.appending(path: "erasing") }

    private func item(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "MusePad") + ".nearby",
         kSecAttrAccount as String: id.uuidString,
         kSecAttrSynchronizable as String: false]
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
        if manager.fileExists(atPath: erasing.path) { try erase() }
        guard manager.fileExists(atPath: root.path) else { return nil }
        let key = try readKey(installedID())
        let bytes = try Data(contentsOf: snapshot)
        guard bytes.count <= 2_000_000 else { throw NearbyWire.Problem.storage }
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key)
        return try JSONDecoder().decode(T.self, from: plain)
    }

    func save<T: Encodable>(_ value: T) throws {
        guard !manager.fileExists(atPath: erasing.path) else { throw NearbyWire.Problem.storage }
        let bytes = try JSONEncoder().encode(value)
        guard bytes.count <= 1_999_950 else { throw NearbyWire.Problem.storage }
        let key: SymmetricKey
        if manager.fileExists(atPath: root.path) {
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

    func erase() throws {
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
