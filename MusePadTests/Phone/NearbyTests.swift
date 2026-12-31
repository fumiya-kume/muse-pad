import XCTest
@testable import MusePad

final class NearbyTests: XCTestCase {
    func testSmallMTUAndOrder() throws {
        let data = Data(repeating: 0x8D, count: 512)
        let parts = try NearbyWire.split(data, writeLimit: 20)
        XCTAssertEqual(parts.count, 29)
        XCTAssertTrue(parts.allSatisfy { $0.count <= 20 })
        var decoder = NearbyWire.Inbox()
        XCTAssertThrowsError(try decoder.receive(parts[1]))
        for part in parts.dropLast() { XCTAssertNil(try decoder.receive(part)) }
        XCTAssertEqual(try decoder.receive(parts.last!), data)
        XCTAssertThrowsError(try NearbyWire.split(Data(repeating: 1, count: 513), writeLimit: 20))
        XCTAssertThrowsError(try decoder.receive(Data([0, 30, 0])))
        XCTAssertThrowsError(try decoder.receive(Data()))
    }

    func testNoStalePresence() throws {
        let start = ContinuousClock.now
        var lease = NearbyLease()
        XCTAssertFalse(lease.present(at: start))
        XCTAssertThrowsError(try lease.prove(sent: start, received: start.advanced(by: .seconds(5))))
        try lease.prove(sent: start, received: start)
        XCTAssertTrue(lease.present(at: start.advanced(by: .seconds(6))))
        XCTAssertFalse(lease.present(at: start.advanced(by: .seconds(7))))
        let later = start.advanced(by: .seconds(10))
        XCTAssertThrowsError(try lease.prove(sent: later, received: later))
        lease.revoke()
        XCTAssertFalse(lease.present(at: start))
    }

    func testCurrentPhoneStateRetiresProofBeforeBluetoothCallbacks() throws {
        enum Loss: CaseIterable { case inactive, authorization, power, connection, replyDeadline }
        let start = ContinuousClock.now
        let sent = start.advanced(by: .milliseconds(500))
        let before = sent.advanced(by: .milliseconds(4999))
        let deadline = sent.advanced(by: NearbyWire.responseLimit)
        for loss in Loss.allCases {
            var lease = NearbyLease()
            try lease.prove(sent: start, received: start)
            XCTAssertTrue(lease.verifyPhone(active: true, authorized: true, powered: true, connected: true,
                                            awaitingReplySince: sent, at: before))
            XCTAssertTrue(lease.present(at: deadline))
            let valid = lease.verifyPhone(active: loss != .inactive, authorized: loss != .authorization,
                                          powered: loss != .power, connected: loss != .connection,
                                          awaitingReplySince: sent, at: loss == .replyDeadline ? deadline : before)
            XCTAssertFalse(valid, String(describing: loss))
            XCTAssertNil(lease.confirmed)
            // Restoring the radio cannot bring the previous proof back.
            XCTAssertFalse(lease.verifyPhone(active: true, authorized: true, powered: true, connected: true,
                                             awaitingReplySince: nil, at: deadline))
        }
    }

    func testCurrentProofDoesNotRequireASignalMeasurement() throws {
        let start = ContinuousClock.now
        var lease = NearbyLease()
        try lease.prove(sent: start, received: start)
        var preferences = PhonePreferences()
        preferences.requiresPhone = true
        preferences.allowOwnerAccess = true
        XCTAssertEqual(PhoneRange.measure([], previous: nil), .unknown)
        let live = lease.verifyPhone(active: true, authorized: true, powered: true, connected: true,
                                     awaitingReplySince: nil, at: start.advanced(by: .seconds(6)))
        let admitted = PhoneAdmission(preferences: preferences, pinned: true, liveProof: live, passcode: true)
        XCTAssertTrue(admitted.conversationAllowed && admitted.ownerVerified)
        XCTAssertFalse(lease.verifyPhone(active: true, authorized: true, powered: true, connected: true,
                                         awaitingReplySince: nil, at: start.advanced(by: NearbyWire.lease)))
        preferences.requiresPhone = false
        let independent = PhoneAdmission(preferences: preferences, pinned: true, liveProof: false, passcode: true)
        XCTAssertTrue(independent.conversationAllowed)
        XCTAssertFalse(independent.ownerVerified)
    }

    func testHelperNotesAreBoundedAndDirectional() {
        let note = NearbyNote(id: UUID(), text: "お知らせ", source: "test.source")
        XCTAssertTrue(note.valid)
        XCTAssertFalse(NearbyNote(id: UUID(), text: String(repeating: "文", count: 200), source: "test").valid)
        XCTAssertFalse(NearbyNote(id: UUID(), text: "bad\u{202E}", source: "test").valid)
        XCTAssertFalse(NearbyFrame(accepted: false, note: note).valid(fromTablet: false))
        XCTAssertFalse(NearbyFrame(accepted: true, note: note).valid(fromTablet: true))
        XCTAssertFalse(NearbyFrame(accepted: true, receipt: UUID()).valid(fromTablet: false))
        XCTAssertTrue(NearbyFrame(accepted: true, note: note).valid(fromTablet: false))
    }

    #if canImport(CryptoKit)
    func testAgreementMutualProofAndNewSession() throws {
        let client = NearbyHandshake(role: .tablet, saved: nil)
        let helper = NearbyHandshake(role: .phone, saved: nil)
        var tablet = try client.accept(helper.hello)
        var phone = try helper.accept(client.hello)
        XCTAssertEqual(tablet.comparison, phone.comparison)
        XCTAssertEqual(tablet.identity, phone.identity)
        XCTAssertThrowsError(try client.accept(client.hello))
        let poll = try tablet.seal(NearbyFrame(accepted: true))
        XCTAssertThrowsError(try tablet.open(poll))
        XCTAssertThrowsError(try tablet.seal(NearbyFrame(accepted: true)))
        XCTAssertTrue(try phone.open(poll).accepted)
        let reply = try phone.seal(NearbyFrame(accepted: true))
        var tampered = reply
        tampered[tampered.startIndex] ^= 1
        XCTAssertThrowsError(try tablet.open(tampered))
        XCTAssertTrue(try tablet.open(reply).accepted)
        _ = try tablet.seal(NearbyFrame(accepted: true))
        XCTAssertThrowsError(try tablet.open(reply))
        let reconnect = NearbyHandshake(role: .tablet, saved: tablet.identity)
        let returning = NearbyHandshake(role: .phone, saved: phone.identity)
        var next = try returning.accept(reconnect.hello)
        var live = try reconnect.accept(returning.hello)
        XCTAssertNotEqual(live.comparison, tablet.comparison)
        XCTAssertEqual(live.identity.label, tablet.identity.label)
        XCTAssertThrowsError(try next.open(poll))
        let request = try live.seal(NearbyFrame(accepted: true, acceptsNotes: true))
        XCTAssertTrue(try next.open(request).acceptsNotes)
        let note = NearbyNote(id: UUID(), text: "一言", source: "test.source")
        let packet = try next.seal(NearbyFrame(accepted: true, note: note))
        XCTAssertEqual(try live.open(packet).note, note)
    }

    func testImposterCannotProveSameIdentity() throws {
        let client = NearbyHandshake(role: .tablet, saved: nil)
        let real = NearbyHandshake(role: .phone, saved: nil)
        let different = NearbyHandshake(role: .phone, saved: nil)
        let known = try client.accept(real.hello)
        let stranger = try client.accept(different.hello)
        XCTAssertNotEqual(known.comparison, stranger.comparison)
        let attempt = NearbyHandshake(role: .tablet, saved: known.identity)
        let unknown = NearbyHandshake(role: .phone, saved: stranger.identity)
        var tablet = try attempt.accept(unknown.hello)
        var other = try unknown.accept(attempt.hello)
        let message = try tablet.seal(NearbyFrame(accepted: true))
        XCTAssertThrowsError(try other.open(message))
    }
    #endif
}
