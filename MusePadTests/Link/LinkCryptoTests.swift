#if canImport(CryptoKit)
import Foundation
import CryptoKit
import XCTest
@testable import MusePad

final class LinkCryptoTests: XCTestCase {
    func testMobileFinishesAndReadsConfirmation() throws {
        let identity = LinkIdentity()
        let phone = P256.KeyAgreement.PrivateKey()
        let nonce = LinkWire.randomBytes(16)
        let pub = LinkWire.url64(phone.publicKey.x963Representation)
        let hello: LinkObject = ["mobile_pub": pub, "mobile_nonce": LinkWire.url64(nonce),
                                 "version": 5, "pairing_auth": "none", "pairing_policy": "confirm_app"]
        var exchange = try LinkPairingKeys(hello: hello, identity: identity)
        let response = exchange.ready
        let keyText = try XCTUnwrap(response["device_pub"] as? String)
        let nonceText = try XCTUnwrap(response["device_nonce"] as? String)
        let transcript = """
        hatch-link-pairing-v5
        version=5
        initiator_role=mobile
        responder_role=link
        device_id=\(identity.setupID)
        node_id=\(identity.node)
        mac=\(identity.mac)
        model=hatch_link
        firmware_version=1.0.0
        selected_cipher_suite=p256-hkdf-sha256-aes-gcm-v1
        pairing_auth=none
        pairing_auth_epoch=0
        pairing_policy=confirm_app
        confirm_timeout_seconds=0
        mobile_pub=\(pub)
        device_pub=\(keyText)
        mobile_nonce=\(LinkWire.url64(nonce))
        device_nonce=\(nonceText)
        """
        let digest = Data(SHA256.hash(data: Data(transcript.utf8)))
        XCTAssertEqual(try LinkWire.binary(response["transcript_hash"]), digest)
        let peer = try P256.KeyAgreement.PublicKey(x963Representation: LinkWire.binary(keyText))
        let shared = try phone.sharedSecretFromKeyAgreement(with: peer)
        let raw = shared.withUnsafeBytes { Data($0) }
        let id = LinkWire.url64(Data(SHA256.hash(data: Data("hatch-link session id v1".utf8)
                                              + digest + raw).prefix(16)))
        XCTAssertTrue(id == exchange.session)
        let other = try LinkWire.binary(nonceText)
        let salt = Data(SHA256.hash(data: nonce + other + digest))
        let secret = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: raw),
                                            salt: salt, info: Data("hatch-link ble setup v1".utf8), outputByteCount: 32)
        func direction(_ name: String) -> SymmetricKey {
            HKDF<SHA256>.expand(pseudoRandomKey: secret, info: Data(name.utf8), outputByteCount: 32)
        }
        let plain = Data(#"{"action":"pairing_client_finished"}"#.utf8)
        let sealed = try AES.GCM.seal(plain, using: direction("mobile->device"),
                                      nonce: AES.GCM.Nonce(data: Data(count: 12)),
                                      authenticating: Data("hatch-link ble setup v1|\(id)|m2d|0".utf8))
        var packet: LinkObject = ["action": "pairing_encrypted", "session_id": id, "counter": "0",
                                  "ciphertext": LinkWire.url64(sealed.ciphertext), "tag": LinkWire.url64(sealed.tag)]
        var rejected = exchange
        packet["counter"] = "1"
        XCTAssertThrowsError(try rejected.open(packet))
        packet["counter"] = "0"
        XCTAssertEqual(try exchange.open(packet)["action"] as? String, "pairing_client_finished")
        XCTAssertThrowsError(try exchange.open(packet))
        packet["tag"] = LinkWire.url64(Data(count: 16))
        XCTAssertThrowsError(try rejected.open(packet))
        let reply = try LinkWire.object(exchange.seal(["type": "status", "status": "pairing_confirmed"]))
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: Data([1]) + Data(count: 11)),
                                        ciphertext: LinkWire.binary(reply["ciphertext"]), tag: LinkWire.binary(reply["tag"]))
        let readable = try AES.GCM.open(box, using: direction("device->mobile"),
                                        authenticating: Data("hatch-link ble setup v1|\(id)|d2m|0".utf8))
        XCTAssertEqual(try LinkWire.object(readable)["status"] as? String, "pairing_confirmed")
        var invalid = hello
        invalid["mobile_pub"] = LinkWire.url64(Data([4]) + Data(count: 64))
        XCTAssertThrowsError(try LinkPairingKeys(hello: invalid, identity: identity))
    }

    func testIndependentXXResponderWithNonemptyPayload() throws {
        typealias X = Curve25519.KeyAgreement
        var client = LinkHandshake()
        let e = X.PrivateKey()
        let s = X.PrivateKey()
        let initiator = try X.PublicKey(rawRepresentation: client.first)
        var ck = Data("Noise_XX_25519_AESGCM_SHA256".utf8)
        ck.append(Data(count: 32 - ck.count))
        var h = ck
        func absorb(_ value: Data) { h = Data(SHA256.hash(data: h + value)) }
        func derive(_ input: Data) -> SymmetricKey {
            let material = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: input),
                                                  salt: ck, info: Data(), outputByteCount: 64)
            let bytes = material.withUnsafeBytes { Data($0) }
            ck = Data(bytes.prefix(32))
            return SymmetricKey(data: bytes.dropFirst(32))
        }
        func key(_ local: X.PrivateKey, _ remote: X.PublicKey) throws -> SymmetricKey {
            derive(try local.sharedSecretFromKeyAgreement(with: remote).withUnsafeBytes { Data($0) })
        }
        func encrypt(_ input: Data, _ key: SymmetricKey) throws -> Data {
            let box = try AES.GCM.seal(input, using: key, nonce: AES.GCM.Nonce(data: Data(count: 12)),
                                       authenticating: h)
            let result = box.ciphertext + box.tag
            absorb(result)
            return result
        }
        absorb(Data())
        absorb(client.first)
        absorb(Data())
        var response = e.publicKey.rawRepresentation
        absorb(response)
        response += try encrypt(s.publicKey.rawRepresentation, key(e, initiator))
        let second = try key(s, initiator)
        response += try encrypt(Data("test".utf8), second)
        var rejected = client
        var tampered = response
        tampered[40] ^= 1
        XCTAssertThrowsError(try rejected.finish(tampered))
        var session = try client.finish(response)
        XCTAssertEqual(session.reply.count, 64)
        let staticCipher = Data(session.reply.prefix(48))
        let seqOne = Data(count: 11) + Data([1])
        let identity = try AES.GCM.open(AES.GCM.SealedBox(combined: seqOne + staticCipher),
                                        using: second, authenticating: h)
        absorb(staticCipher)
        let third = try key(e, X.PublicKey(rawRepresentation: identity))
        let empty = try AES.GCM.open(AES.GCM.SealedBox(combined: Data(count: 12) + session.reply.suffix(16)),
                                     using: third, authenticating: h)
        XCTAssertTrue(empty.isEmpty)
        let outbound = derive(Data())
        let inbound = SymmetricKey(data: ck)
        for index in UInt8(0)...2 {
            let nonce = Data(count: 11) + Data([index])
            let encrypted = try session.send.seal(Data([index]))
            XCTAssertEqual(try AES.GCM.open(AES.GCM.SealedBox(combined: nonce + encrypted), using: inbound),
                           Data([index]))
            let reverse = try AES.GCM.seal(Data([index]), using: outbound, nonce: AES.GCM.Nonce(data: nonce))
            XCTAssertEqual(try session.receive.open(reverse.ciphertext + reverse.tag), Data([index]))
        }
        XCTAssertThrowsError(try client.finish(response))
    }
}
#endif
