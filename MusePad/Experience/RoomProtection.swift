#if os(iOS)
import Foundation
import CommonCrypto
import CryptoKit
import LocalAuthentication
import Security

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
    private var revision = UUID()
    private var computing = false

    var configured: Bool { record != nil || inaccessible }
    var authenticatingDeviceOwner: Bool { context != nil }
    func remaining(at now: Date = .now) -> Int { record?.delay.remaining(at: now) ?? 0 }
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "app.musepad.cabin") + ".room-access",
            kSecAttrAccount as String: "settings"
        ]
    }

    init() { reload() }

    #if DEBUG
    private(set) var previewOnly = false

    /// A canvas must fail closed without querying or changing a real verifier.
    init(preview: Void) {
        previewOnly = true
        inaccessible = true
    }
    #endif

    func reload() {
        #if DEBUG
        guard !previewOnly else { return }
        #endif
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound {
            record = nil
            inaccessible = false
        } else if status == errSecSuccess, let data = result as? Data,
                  let parsed = try? JSONDecoder().decode(Record.self, from: data),
                  parsed.salt.count == 16, parsed.check.count == 32 {
            record = parsed
            inaccessible = false
        } else {
            inaccessible = true
        }
    }

    private func save(_ record: Record) throws {
        let data = try JSONEncoder().encode(record)
        let fields = [
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly as Any,
            kSecValueData as String: data as Any
        ]
        let result = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
        if result == errSecItemNotFound {
            let insertion = query.merging(fields) { _, new in new }
            guard SecItemAdd(insertion as CFDictionary, nil) == errSecSuccess else { throw Problem.failed }
        } else if result != errSecSuccess { throw Problem.failed }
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

    func set(_ code: String) async throws {
        #if DEBUG
        guard !previewOnly else { throw Problem.inaccessible }
        #endif
        guard !computing, AttemptDelay.validPIN(code) else { throw Problem.malformed }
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
        guard id == revision, !Task.isCancelled else { throw Problem.inaccessible }
        try save(result)
    }

    func remove() throws {
        #if DEBUG
        guard !previewOnly else { throw Problem.inaccessible }
        #endif
        guard !computing else { throw Problem.inaccessible }
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Problem.failed }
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
                return .allowed
            }
            let delay = remaining(at: now)
            return delay == 0 ? .denied : .wait(delay)
        } catch { return .unavailable }
    }

    func deviceOwner() async -> Bool {
        #if DEBUG
        guard !previewOnly else { return false }
        #endif
        guard context == nil else { return false }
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
