#if os(iOS)
import Foundation
import CommonCrypto
import CryptoKit
import LocalAuthentication
import Security

/// Only the bytes cross this boundary. Test stores exercise the same encoding,
/// attempt reservation, comparison and commit as the device store.
@MainActor protocol RoomProtectionStore {
    func read() throws -> Data?
    func write(_ data: Data) throws
    func erase() throws
}

/// A device-bound Keychain record keeps both the verifier and the retry deadline.
/// A blocked or malformed record cannot be treated as an absent credential.
@MainActor final class RoomProtection {
    private struct Record: Codable {
        let salt: Data
        let check: Data
        var delay = AttemptDelay()
    }
    private enum Problem: Error { case inaccessible, malformed, failed }
    enum Outcome: Equatable { case allowed, denied, wait(Int), unavailable }
    private var record: Record?
    private var inaccessible = false
    private var context: LAContext?
    private(set) var revision = UUID()
    private var computing = false

    var configured: Bool { record != nil || inaccessible }
    var authenticatingDeviceOwner: Bool { context != nil }
    func remaining(at now: Date = .now) -> Int { record?.delay.remaining(at: now) ?? 0 }
    #if DEBUG
    private var storage: (any RoomProtectionStore)?
    #else
    private let storage: (any RoomProtectionStore)?
    #endif

    private struct DeviceStore: RoomProtectionStore {
        private var query: [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "app.musepad.cabin") + ".room-access",
                kSecAttrAccount as String: "settings"
            ]
        }

        func read() throws -> Data? {
            var lookup = query
            lookup[kSecReturnData as String] = true
            lookup[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(lookup as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = result as? Data else { throw Problem.inaccessible }
            return data
        }

        func write(_ data: Data) throws {
            let fields = [
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly as Any,
                kSecValueData as String: data as Any
            ]
            let result = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
            if result == errSecItemNotFound {
                let insertion = query.merging(fields) { _, new in new }
                guard SecItemAdd(insertion as CFDictionary, nil) == errSecSuccess else { throw Problem.failed }
            } else if result != errSecSuccess { throw Problem.failed }
        }

        func erase() throws {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Problem.failed }
        }
    }

    init() {
        storage = DeviceStore()
        reload()
    }

    #if DEBUG
    private(set) var previewOnly = false

    /// A canvas must fail closed without querying or changing a real verifier.
    init(preview: Void) {
        previewOnly = true
        storage = nil
        inaccessible = true
    }

    /// Only an empty canvas can receive a test store, never a live controller.
    func installIsolatedStore(_ isolated: any RoomProtectionStore) {
        precondition(previewOnly && storage == nil)
        storage = isolated
        reload()
    }
    #endif

    func reload() {
        guard let storage else { return }
        // An unlock through LocalAuthentication can itself cause reactivation.
        // A suspended PIN change or comparison cannot survive a new read.
        if context == nil || computing { revision = UUID() }
        do {
            if let data = try storage.read() {
                let parsed = try JSONDecoder().decode(Record.self, from: data)
                guard parsed.salt.count == 16, parsed.check.count == 32,
                      (0...10).contains(parsed.delay.failures),
                      (parsed.delay.failures >= 5) == (parsed.delay.until != nil),
                      parsed.delay.until.map({ (Date.distantPast...Date.distantFuture).contains($0) }) ?? true
                else { throw Problem.malformed }
                record = parsed
            } else {
                record = nil
            }
            inaccessible = false
        } catch {
            record = nil
            inaccessible = true
        }
    }

    private func save(_ record: Record) throws {
        guard let storage else { throw Problem.inaccessible }
        try storage.write(JSONEncoder().encode(record))
        self.record = record
        inaccessible = false
    }

    private nonisolated static func derive(_ code: String, salt: Data) throws -> SymmetricKey {
        var data = Data(repeating: 0, count: 32)
        let status = code.withCString { password in
            salt.withUnsafeBytes { bytes in
                data.withUnsafeMutableBytes { output in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, code.utf8.count,
                                        bytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 240_000,
                                        output.bindMemory(to: UInt8.self).baseAddress, 32)
                }
            }
        }
        guard status == kCCSuccess else { throw Problem.failed }
        return SymmetricKey(data: data)
    }

    func set(_ code: String, whileAllowed: @MainActor () -> Bool) async throws {
        guard storage != nil, !computing, !Task.isCancelled, whileAllowed() else { throw Problem.inaccessible }
        guard AttemptDelay.validPIN(code) else { throw Problem.malformed }
        computing = true
        defer { computing = false }
        let id = revision
        let result = try await Task.detached(priority: .userInitiated) { () throws -> Record in
            var salt = Data(repeating: 0, count: 16)
            let status = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
            guard status == errSecSuccess else { throw Problem.failed }
            let key = try Self.derive(code, salt: salt)
            let tag = HMAC<SHA256>.authenticationCode(for: salt, using: key)
            return Record(salt: salt, check: Data(tag))
        }.value
        guard id == revision, !Task.isCancelled, whileAllowed() else { throw Problem.inaccessible }
        try save(result)
    }

    func remove(whileAllowed: @MainActor () -> Bool) throws {
        guard let storage, !computing, !Task.isCancelled, whileAllowed() else { throw Problem.inaccessible }
        try storage.erase()
        record = nil
        inaccessible = false
    }

    func verify(_ code: String, now: Date = Date()) async -> Outcome {
        guard !inaccessible, !computing, var current = record else { return .unavailable }
        guard remaining(at: now) == 0 else { return .wait(remaining(at: now)) }
        guard AttemptDelay.validPIN(code) else { return .denied }
        computing = true
        defer { computing = false }
        let id = revision
        do {
            // Reserve the attempt before the asynchronous comparison. A force-quit
            // mid-verification must not reset the retry counter.
            current.delay.failed(at: now)
            try save(current)
            let proof = current.check, salt = current.salt
            let valid = try await Task.detached(priority: .userInitiated) {
                let key = try Self.derive(code, salt: salt)
                return HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: salt, using: key)
            }.value
            guard id == revision, !Task.isCancelled else { return .unavailable }
            if valid {
                current.delay = .init()
                try save(current)
                return id == revision && !Task.isCancelled ? .allowed : .unavailable
            }
            let delay = remaining(at: now)
            return delay == 0 ? .denied : .wait(delay)
        } catch { return .unavailable }
    }

    func deviceOwner() async -> Bool {
        guard let storage, storage is DeviceStore, context == nil else { return false }
        let check = LAContext(), id = revision
        guard check.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        context = check
        defer {
            check.invalidate()
            if context === check { context = nil }
        }
        let reason = cabinText("Confirm access to protected MusePad settings.",
                               "MusePadの保護された設定を開くために本人確認を行います。", "请确认访问受保护的 MusePad 设置。", "請確認存取受保護的 MusePad 設定。")
        let accepted = (try? await check.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
        return accepted && revision == id && !Task.isCancelled
    }

    func cancel() {
        revision = UUID()
        context?.invalidate()
        context = nil
    }
}
#endif
