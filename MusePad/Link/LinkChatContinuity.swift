#if os(iOS)
import CryptoKit
import Foundation

/// The device-only Keychain holds this record only between loss of the
/// pairing and its replacement. It cannot authenticate a network request.
struct LinkChatContinuity: Codable {
    private let installation: UUID
    private let ownerProof: Data
    private let vm: String
    private let destinations: Data

    private static func proof(_ sdk: String, installation: UUID) -> Data {
        Data(SHA256.hash(data: Data((installation.uuidString + "/" + sdk).utf8)))
    }

    init?(installation: UUID, sdk: String, account: LinkAccount, book: LinkChatBook) {
        guard LinkRules.acceptSDK(sdk) == sdk, let vm = LinkRules.vmID(account.explicitVM),
              account.boundVM == vm, !book.rooms.isEmpty, let contents = try? book.transferable() else { return nil }
        self.installation = installation
        self.ownerProof = Self.proof(sdk, installation: installation)
        self.vm = vm
        self.destinations = contents
    }

    func held(for sdk: String, installation: UUID) -> Bool {
        self.installation == installation && LinkRules.acceptSDK(sdk) == sdk
            && ownerProof == Self.proof(sdk, installation: installation)
    }

    /// Called only after authenticated VM discovery on the new pairing.
    /// No fallback from a DNS label, display name or old preference.
    func verified(installation: UUID, sdk: String, account: LinkAccount, authenticated: LinkVM) -> Data? {
        guard held(for: sdk, installation: installation), authenticated.explicitID == vm, authenticated.id == vm,
              account.explicitVM == vm, account.boundVM == vm else { return nil }
        return try? LinkChatBook.restore(destinations).transferable()
    }
}
#endif
