import XCTest
@testable import MusePad
#if canImport(CryptoKit) && canImport(Security)
import CryptoKit
import Security
#endif

final class VideoOfferTests: XCTestCase {
    private let result: LinkObject = ["host": "stream.example", "port": 443, "vip_type": "META_AI"]

    func testEndpointTypesAndBounds() throws {
        let endpoint = try VideoEndpoint(result)
        XCTAssertEqual(endpoint.identity, 2)
        XCTAssertFalse(endpoint.cosmos)
        var enabled = result
        enabled["vip_type"] = "HATCH"
        enabled["port"] = 65535
        enabled["enable_media_to_cosmos"] = true
        let other = try VideoEndpoint(enabled)
        XCTAssertEqual(other.identity, 8)
        XCTAssertTrue(other.cosmos)
        for (key, bad) in [
            ("host", ["", " ", "x/y", "x.example:443", "user@x.example", "x..example", "-x.example"]),
            ("vip_type", ["hatch", "OTHER"])
        ] {
            for value in bad {
                var entry = result
                entry[key] = value
                XCTAssertThrowsError(try VideoEndpoint(entry))
            }
        }
        for value: Any in [false, 0, -1, 6.4, 65_536, "1", NSNull()] as [Any] {
            var entry = result
            entry["port"] = value
            XCTAssertThrowsError(try VideoEndpoint(entry))
        }
        enabled["enable_media_to_cosmos"] = 1
        XCTAssertThrowsError(try VideoEndpoint(enabled))
    }

    func testOfferShapeAndIndependentCredentials() throws {
        let endpoint = try VideoEndpoint(result)
        let secrets = VideoSecrets()
        let next = VideoSecrets()
        XCTAssertEqual(secrets.clientName.count, 4)
        XCTAssertEqual(secrets.serverName.count, 16)
        XCTAssertEqual(secrets.clientPassword.count, 24)
        XCTAssertEqual(secrets.serverPassword.count, 24)
        XCTAssertTrue(secrets.clientPassword != secrets.serverPassword && next.key != secrets.key)
        XCTAssertTrue(secrets.serverName != next.serverName && secrets.clientPassword != next.clientPassword)
        let side = UUID().uuidString.lowercased()
        for thread: String? in [nil, side] {
            let data = secrets.offer(endpoint: endpoint, thread: thread, fingerprint: "X",
                                     certificate: "Y", serverKey: "Z")
            var fields = VideoFieldProbe(bytes: data)
            XCTAssertEqual(try fields.byte(), 0x18)
            let identifier = try fields.binary()
            XCTAssertTrue(identifier.count == 10 && identifier.first != 48 && identifier.allSatisfy { (48...57).contains($0) })
            XCTAssertEqual(try fields.byte(), 0x25)
            let tx = try fields.variable()
            XCTAssertTrue(tx.isMultiple(of: 2) && (1...2_147_483_646).contains(tx / 2))
            try fields.expect([0, 0x1c, 0x18])
            XCTAssertTrue(try fields.binary() == Data(secrets.clientName.utf8))
            try fields.expect([0x18])
            XCTAssertTrue(try fields.binary() == Data(secrets.serverName.utf8))
            try fields.expect([0x1c, 0x18])
            XCTAssertTrue(try fields.binary() == secrets.key.base64EncodedData())
            for value in [secrets.clientPassword, secrets.serverPassword, "Z"] {
                try fields.expect([0x18])
                XCTAssertTrue(try fields.binary() == Data(value.utf8))
            }
            try fields.expect([0])
            for value in ["X", "Y", "stream.example:443"] {
                try fields.expect([0x18])
                XCTAssertTrue(try fields.binary() == Data(value.utf8))
            }
            try fields.expect([0x25, 2, 0x35, 2, 0x15, 4, 0x15, 4, 0x12, 0x28])
            var parameters = Data([0x15, 0, 0x18, 0, 0x18, 0])
            if let thread {
                parameters.append(contentsOf: [0x18, 36])
                parameters.append(Data(thread.utf8))
            }
            parameters.append(0)
            XCTAssertTrue(try fields.binary() == parameters)
            try fields.expect([0, 0])
            XCTAssertEqual(fields.offset, data.count)
        }
    }

    func testAnswerUsesReturnedFragmentAndAddresses() throws {
        let v4 = "192.0.2.7", v6 = "2001:db8::7"
        var answer = Data([0x45, 0x90, 3, 0, 0x2c, 0x18, 3, 65, 66, 67])
        for ip in [v4, v6] {
            answer.append(contentsOf: [0x18, UInt8(ip.utf8.count)])
            answer.append(Data(ip.utf8))
        }
        answer.append(contentsOf: [0, 0])
        let parsed = try VideoAnswer(answer)
        XCTAssertTrue(parsed.username == "ABC")
        XCTAssertEqual(parsed.addresses.map(\.text), [v4, v6])
        for count in 0..<answer.count {
            XCTAssertThrowsError(try VideoAnswer(Data(answer.prefix(count))))
        }
    }

    func testSkipNestedCollectionsWithoutFollowingUncheckedCounts() throws {
        let collection: [UInt8] = [
            0x19, 0x21, 1, 2, // list of Boolean
            0x1a, 0x16, 2,    // set of i64
            0x1b, 1, 0x8c, 1, 65, 0, // map from binary to empty struct
            0x16, 0x90, 3, 0  // i64 status
        ]
        let body: [UInt8] = [0x2c, 0x18, 1, 97, 0, 0]
        let parsed = try VideoAnswer(Data(collection + body))
        XCTAssertTrue(parsed.username == "a" && parsed.addresses.isEmpty)
        for header in [[0x45, 2], [0x48, 0], [0x19, 0xf8, 255, 255, 255, 127],
                       [0x19, 0x11, 3], [0x1b, 1, 0x01, 1], [0x1f], [0x16, 128, 0],
                       [0x15, 255, 255, 255, 255, 31], [0x18, 70]] as [[UInt8]] {
            XCTAssertThrowsError(try VideoAnswer(Data(header + [0] + body)))
        }
        let tooDeep = [UInt8](repeating: 0x1c, count: 8) + [UInt8](repeating: 0, count: 9)
        XCTAssertThrowsError(try VideoAnswer(Data(tooDeep + body)))
    }

    func testMalformedAnswerRejected() {
        for malformed in [[0, 0], [0, 0x2c, 0, 0], [0, 0x28, 0, 0],
                          [0, 0x2c, 0x15, 1, 0, 0], [0, 0x2c, 0x18, 0, 0, 0],
                          [0, 0x2c, 0x18, 1, 255, 0, 0], [0, 0x2c, 0x18, 1, 65, 0, 0, 0],
                          [0, 0x2c, 0x18, 1, 65, 0x15, 0, 0, 0]] as [[UInt8]] {
            XCTAssertThrowsError(try VideoAnswer(Data(malformed)))
        }
        XCTAssertThrowsError(try VideoAnswer(Data(repeating: 0, count: 16_385)))
    }

    #if canImport(CryptoKit) && canImport(Security)
    func testCertificateMatchesOneCallKey() throws {
        let identity = try VideoIdentity(now: Date())
        let other = try VideoIdentity(now: Date())
        XCTAssertTrue(identity.fingerprint != other.fingerprint)
        XCTAssertTrue(identity.fingerprint.hasPrefix("sha-256 "))
        XCTAssertEqual(identity.fingerprint.count, 8 + 95)
        let privateKey = try P256.Signing.PrivateKey(pemRepresentation: identity.keyPEM)
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, identity.certificate as CFData))
        let publicKey = try XCTUnwrap(SecCertificateCopyKey(certificate))
        let publicBytes = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, nil))
        XCTAssertTrue((publicBytes as Data) == privateKey.publicKey.x963Representation)
        for pem in [identity.keyPEM, identity.certificatePEM] {
            XCTAssertTrue(pem.hasSuffix("\n") && !pem.contains("\r"))
            XCTAssertTrue(pem.split(separator: "\n").dropFirst().dropLast(2).allSatisfy { $0.count == 64 })
        }
    }
    #endif
}

/// Probe only the expected outgoing field layout, independent of the answer parser.
private struct VideoFieldProbe {
    let bytes: Data
    var offset = 0

    mutating func byte() throws -> UInt8 {
        guard offset < bytes.count else { throw VideoError.admission }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func expect(_ values: [UInt8]) throws {
        for value in values {
            guard try byte() == value else { throw VideoError.admission }
        }
    }

    mutating func variable() throws -> Int {
        var n = 0
        for bit in stride(from: 0, to: 32, by: 7) {
            let next = try byte()
            n += Int(next & 127) << bit
            if next < 128 { return n }
        }
        throw VideoError.admission
    }

    mutating func binary() throws -> Data {
        let n = try variable()
        guard n <= bytes.count - offset else { throw VideoError.admission }
        defer { offset += n }
        return bytes.subdata(in: offset..<(offset + n))
    }
}
