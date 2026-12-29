#if canImport(CryptoKit)
import Foundation
import CryptoKit

/// Authenticated Noise transport records have implicit, independent counters.
struct LinkCipher {
    private let key: SymmetricKey
    private(set) var counter: UInt64 = 0

    init(key: SymmetricKey) { self.key = key }

    private func nonce() throws -> AES.GCM.Nonce {
        guard counter < 9_007_199_254_740_991 else { throw LinkFailure.authentication }
        return try AES.GCM.Nonce(data: Data(repeating: 0, count: 4) + LinkWire.bigEndian(counter))
    }

    mutating func seal(_ data: Data, aad: Data = Data()) throws -> Data {
        let box = try AES.GCM.seal(data, using: key, nonce: nonce(), authenticating: aad)
        counter += 1
        return box.ciphertext + box.tag
    }

    mutating func open(_ data: Data, aad: Data = Data()) throws -> Data {
        guard data.count >= 16 else { throw LinkFailure.invalid }
        let box = try AES.GCM.SealedBox(nonce: nonce(), ciphertext: data.dropLast(16), tag: data.suffix(16))
        let value = try AES.GCM.open(box, using: key, authenticating: aad)
        counter += 1
        return value
    }
}

/// Single-use XX initiator. No handshake keys are retained by the socket.
struct LinkHandshake {
    private let ephemeral = Curve25519.KeyAgreement.PrivateKey()
    private let local = Curve25519.KeyAgreement.PrivateKey()
    private var chain: Data
    private var digest: Data
    private var used = false
    var first: Data { ephemeral.publicKey.rawRepresentation }

    init() {
        var name = Data("Noise_XX_25519_AESGCM_SHA256".utf8)
        name.append(Data(repeating: 0, count: 32 - name.count))
        chain = name
        digest = Data(SHA256.hash(data: name))
        mix(first)
        mix(Data())
    }

    private mutating func mix(_ bytes: Data) {
        digest = Data(SHA256.hash(data: digest + bytes))
    }

    private mutating func agree(_ own: Curve25519.KeyAgreement.PrivateKey,
                                _ peer: Curve25519.KeyAgreement.PublicKey) throws -> LinkCipher {
        let result = try own.sharedSecretFromKeyAgreement(with: peer)
        guard result.withUnsafeBytes({ !$0.allSatisfy { $0 == 0 } }) else {
            throw LinkFailure.authentication
        }
        let output = result.hkdfDerivedSymmetricKey(using: SHA256.self, salt: chain,
                                                    sharedInfo: Data(), outputByteCount: 64)
        let halves = output.withUnsafeBytes { Data($0) }
        chain = Data(halves.prefix(32))
        return LinkCipher(key: SymmetricKey(data: halves.suffix(32)))
    }

    mutating func finish(_ message: Data) throws -> (reply: Data, send: LinkCipher, receive: LinkCipher) {
        guard !used, (96...131072).contains(message.count) else { throw LinkFailure.invalid }
        used = true
        let remote = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: message.prefix(32))
        mix(message.prefix(32))
        var firstKey = try agree(ephemeral, remote)
        let identity = Data(message.dropFirst(32).prefix(48))
        let staticBytes = try firstKey.open(identity, aad: digest)
        mix(identity)
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: staticBytes)
        var secondKey = try agree(ephemeral, peer)
        let payload = Data(message.dropFirst(80))
        _ = try secondKey.open(payload, aad: digest)
        mix(payload)
        let proof = try secondKey.seal(local.publicKey.rawRepresentation, aad: digest)
        mix(proof)
        var lastKey = try agree(local, remote)
        let last = try lastKey.seal(Data(), aad: digest)
        mix(last)
        let split = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data()),
                                           salt: chain, info: Data(), outputByteCount: 64)
        let bytes = split.withUnsafeBytes { Data($0) }
        return (proof + last, LinkCipher(key: SymmetricKey(data: bytes.prefix(32))),
                LinkCipher(key: SymmetricKey(data: bytes.suffix(32))))
    }
}

struct LinkPairingKeys {
    private let readKey: SymmetricKey
    private let writeKey: SymmetricKey
    private var received: UInt64 = 0
    private var sent: UInt64 = 0
    let ready: LinkObject
    let session: String
    private static let label = "hatch-link ble setup v1"

    init(hello: LinkObject, identity: LinkIdentity) throws {
        guard LinkWire.integer(hello["version"]) == 5, hello["pairing_auth"] as? String == "none",
              hello["pairing_policy"] as? String == "confirm_app" else {
            throw LinkFailure.invalid
        }
        let mobilePublic = try LinkWire.binary(hello["mobile_pub"], length: 65)
        guard mobilePublic.first == 4 else { throw LinkFailure.invalid }
        let mobile = try P256.KeyAgreement.PublicKey(x963Representation: mobilePublic)
        let mobileNonce = try LinkWire.binary(hello["mobile_nonce"], length: 16)
        let local = P256.KeyAgreement.PrivateKey()
        let localPublic = LinkWire.url64(local.publicKey.x963Representation)
        let nonce = LinkWire.randomBytes(16)
        let transcript = [
            "hatch-link-pairing-v5", "version=5", "initiator_role=mobile", "responder_role=link",
            "device_id=" + identity.setupID, "node_id=" + identity.node, "mac=" + identity.mac,
            "model=hatch_link", "firmware_version=" + LinkRules.version,
            "selected_cipher_suite=p256-hkdf-sha256-aes-gcm-v1",
            "pairing_auth=none", "pairing_auth_epoch=0", "pairing_policy=confirm_app",
            "confirm_timeout_seconds=0", "mobile_pub=" + LinkWire.url64(mobilePublic),
            "device_pub=" + localPublic, "mobile_nonce=" + LinkWire.url64(mobileNonce),
            "device_nonce=" + LinkWire.url64(nonce)
        ].joined(separator: "\n")
        let digest = Data(SHA256.hash(data: Data(transcript.utf8)))
        let salt = Data(SHA256.hash(data: mobileNonce + nonce + digest))
        let shared = try local.sharedSecretFromKeyAgreement(with: mobile)
        let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                                sharedInfo: Data(Self.label.utf8), outputByteCount: 32)
        readKey = HKDF<SHA256>.expand(pseudoRandomKey: key, info: Data("mobile->device".utf8),
                                     outputByteCount: 32)
        writeKey = HKDF<SHA256>.expand(pseudoRandomKey: key, info: Data("device->mobile".utf8),
                                      outputByteCount: 32)
        let sessionInput = Data("hatch-link session id v1".utf8) + digest + shared.withUnsafeBytes { Data($0) }
        let id = LinkWire.url64(Data(SHA256.hash(data: sessionInput).prefix(16)))
        session = id
        ready = identity.fields.merging(["type": "pairing_ready", "version": 5, "device_pub": localPublic,
                                         "device_nonce": LinkWire.url64(nonce),
                                         "transcript_hash": LinkWire.url64(digest),
                                         "session_id": id]) { _, new in new }
    }

    mutating func open(_ packet: LinkObject) throws -> LinkObject {
        guard received < .max, packet["action"] as? String == "pairing_encrypted",
              packet["session_id"] as? String == session, packet["counter"] as? String == String(received)
        else { throw LinkFailure.authentication }
        let nonce = try AES.GCM.Nonce(data: Data([0, 0, 0, 0]) + LinkWire.bigEndian(received))
        let aad = Data("\(Self.label)|\(session)|m2d|\(received)".utf8)
        let box = try AES.GCM.SealedBox(nonce: nonce,
                                        ciphertext: LinkWire.binary(packet["ciphertext"], limit: 8192),
                                        tag: LinkWire.binary(packet["tag"], length: 16))
        let data = try AES.GCM.open(box, using: readKey, authenticating: aad)
        received += 1
        return try LinkWire.object(data)
    }

    mutating func seal(_ packet: LinkObject) throws -> Data {
        guard sent < .max else { throw LinkFailure.authentication }
        let nonce = try AES.GCM.Nonce(data: Data([1, 0, 0, 0]) + LinkWire.bigEndian(sent))
        let aad = Data("\(Self.label)|\(session)|d2m|\(sent)".utf8)
        let box = try AES.GCM.seal(LinkWire.encode(packet), using: writeKey, nonce: nonce, authenticating: aad)
        let encoded = try LinkWire.encode(["type": "pairing_encrypted", "session_id": session,
                                           "counter": String(sent), "ciphertext": LinkWire.url64(box.ciphertext),
                                           "tag": LinkWire.url64(box.tag)])
        guard encoded.count <= 8192 else { throw LinkFailure.tooLarge }
        sent += 1
        return encoded
    }
}
#endif
