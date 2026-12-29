#if canImport(CryptoKit)
import Foundation
import CryptoKit

/// Sign self-issued v3 certificates with ephemeral keys. The client identity
/// leaves this scope only as a fingerprint. No Keychain item is created.
struct VideoIdentity {
    let certificate: Data
    let signingKey: P256.Signing.PrivateKey

    init(now: Date) throws {
        let key = P256.Signing.PrivateKey()
        signingKey = key
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let day = calendar.startOfDay(for: now)
        let validity = VideoDER.sequence(
            VideoDER.time(day.addingTimeInterval(-86_400)),
            VideoDER.time(day.addingTimeInterval(30 * 86_400))
        )
        // id-ecdsa-with-SHA256, id-at-commonName
        let algorithm = VideoDER.sequence(VideoDER.tag(6, Data([42, 134, 72, 206, 61, 4, 3, 2])))
        let name = VideoDER.sequence(VideoDER.tag(49, VideoDER.sequence(
            VideoDER.tag(6, Data([85, 4, 3])),
            VideoDER.tag(12, Data("MusePad".utf8))
        )))
        var serial = LinkWire.randomBytes(16)
        serial[0] = UInt8.random(in: 1...127)
        let body = VideoDER.sequence(
            VideoDER.tag(160, Data([2, 1, 2])),
            VideoDER.tag(2, serial), algorithm, name, validity, name, key.publicKey.derRepresentation
        )
        let signature = try key.signature(for: body)
        certificate = VideoDER.sequence(body, algorithm, VideoDER.bits(signature.derRepresentation))
    }

    var fingerprint: String {
        "sha-256 " + SHA256.hash(data: certificate).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    var certificatePEM: String { VideoDER.pem("CERTIFICATE", certificate) }

    var keyPEM: String {
        // PKCS #8 PrivateKeyInfo with the EC public-key algorithm, named
        // prime256v1 curve and the corresponding SEC1 ECPrivateKey.
        let algorithm = VideoDER.sequence(
            VideoDER.tag(6, Data([42, 134, 72, 206, 61, 2, 1])),
            VideoDER.tag(6, Data([42, 134, 72, 206, 61, 3, 1, 7]))
        )
        let inner = VideoDER.sequence(
            Data([2, 1, 1]), VideoDER.tag(4, signingKey.rawRepresentation),
            VideoDER.tag(161, VideoDER.bits(signingKey.publicKey.x963Representation))
        )
        let info = VideoDER.sequence(Data([2, 1, 0]), algorithm, VideoDER.tag(4, inner))
        return VideoDER.pem("PRIVATE KEY", info)
    }
}

private enum VideoDER {
    static func tag(_ number: UInt8, _ content: Data) -> Data {
        var result = Data([number])
        if content.count < 128 {
            result.append(UInt8(content.count))
        } else {
            let size = LinkWire.bigEndian(UInt64(content.count)).drop(while: { $0 == 0 })
            result.append(128 | UInt8(size.count))
            result.append(size)
        }
        result.append(content)
        return result
    }

    static func sequence(_ components: Data...) -> Data {
        tag(48, components.reduce(into: Data()) { $0.append($1) })
    }

    static func bits(_ bytes: Data) -> Data { tag(3, Data([0]) + bytes) }

    static func time(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss'Z'"
        let text = formatter.string(from: date)
        if let year = Int(text.prefix(4)), (1950...2049).contains(year) {
            return tag(23, Data(text.dropFirst(2).utf8))
        }
        return tag(24, Data(text.utf8))
    }

    static func pem(_ label: String, _ data: Data) -> String {
        let body = data.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
            .trimmingCharacters(in: .newlines)
        return "-----BEGIN " + label + "-----\n" + body + "\n-----END " + label + "-----\n"
    }
}

extension VideoSecrets {
    func offer(endpoint: VideoEndpoint, thread: String?, now: Date = Date()) throws -> Data {
        let fingerprint = try VideoIdentity(now: now).fingerprint
        let server = try VideoIdentity(now: now)
        return offer(endpoint: endpoint, thread: thread, fingerprint: fingerprint,
                     certificate: server.certificatePEM, serverKey: server.keyPEM)
    }
}
#endif
