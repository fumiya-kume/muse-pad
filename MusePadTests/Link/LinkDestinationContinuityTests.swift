import Foundation
import XCTest
@testable import MusePad

final class LinkDestinationContinuityTests: XCTestCase {
    func testReservedTranslationsAreUnavailableToNewChatsButExistingIdentityWins() throws {
        for label in ["Main", "MAIN CHAT", "メイン", "メインチャット", "主对话", "主對話"] {
            var blank = LinkChatBook()
            XCTAssertThrowsError(try blank.proposed("  " + label)) {
                XCTAssertEqual($0 as? LinkChatIssue, .invalidName)
            }
            try blank.choose(label)
            XCTAssertEqual(try blank.active(), .main)
            let side = LinkDestination(name: label, id: UUID())
            let record = try LinkWire.encode(["rooms": [["name": label, "id": try XCTUnwrap(side.thread)]],
                                              "damaged": false])
            var restored = LinkChatBook.restore(record)
            try restored.choose(label)
            XCTAssertEqual(try restored.active(), side)
            XCTAssertNotEqual(side.label, LinkDestination.main.label)
            try restored.choose(destination: .main)
            XCTAssertEqual(try restored.active(), .main)
            XCTAssertThrowsError(try restored.choose(destination: .init(name: label, id: UUID())))
        }
    }

    func testSelectionsAndNamesCanMoveButNotReservationsOrCorruptReferences() throws {
        let reserved = UUID()
        var book = LinkChatBook()
        let room = try book.proposed("Study")
        try book.insert(room, select: true)
        XCTAssertTrue(try book.claimDeviceChat(reserved))
        var next = LinkChatBook.restore(try book.transferable())
        XCTAssertEqual(try next.active(), room)
        XCTAssertTrue(try next.claimDeviceChat(reserved))
        XCTAssertFalse(try book.claimDeviceChat(reserved))
        let broken = try LinkWire.encode(["rooms": [], "selected": UUID().uuidString, "damaged": false])
        XCTAssertThrowsError(try LinkChatBook.restore(broken).transferable())
        XCTAssertFalse(LinkReset.remove.preservesDestinations)
        XCTAssertFalse(LinkReset.recover.preservesDestinations)
        XCTAssertTrue(LinkReset.pairAgain.preservesDestinations)
        XCTAssertTrue(LinkReset.revoked.preservesDestinations)
    }

    func testLegacyAndConvertedDeviceReservationsNeverCrossRegistration() throws {
        let side = UUID(), reserved = UUID()
        let legacy = try LinkWire.encode(["rooms": [["id": side.uuidString, "name": "Study"]],
                                          "selected": side.uuidString, "damaged": false,
                                          "attemptedDeviceChats": [reserved.uuidString]])
        let old = LinkChatBook.restore(legacy)
        let converted = LinkChatBook.restore(try old.serialized())
        for book in [old, converted] {
            XCTAssertFalse(try book.needsDeviceChat(reserved))
            let transfer = try book.transferable()
            let fields = try LinkWire.object(transfer)
            XCTAssertEqual(Set(fields.keys), ["rooms", "damaged", "selected"])
            let next = LinkChatBook.restore(transfer)
            XCTAssertEqual(try next.active(), LinkDestination(name: "Study", id: side))
            XCTAssertTrue(try next.needsDeviceChat(reserved))
            XCTAssertThrowsError(try next.needsDeviceChat(side))
        }
    }

    @MainActor func testManualRenewalNeedsADistinctOneUseOwnerApproval() async throws {
        let gate = LinkRegistrationGate()
        let sdk = "mgst_" + LinkWire.url64(LinkWire.randomBytes(32))
        let binding = LinkRegistrationGate.Binding.linked(UUID(), owner: "test", sdk: sdk)
        let unchanged = try await gate.review(.token(sdk), current: { binding }) { XCTFail(); return false }
        XCTAssertEqual(unchanged.effect, .unchanged)
        XCTAssertThrowsError(try gate.consume(unchanged, for: .pairAgain, approved: true, current: { binding }))
        do { _ = try await gate.review(.pairAgain, current: { binding }) { false }; XCTFail() }
        catch LinkFailure.refused {}
        let renew = try await gate.review(.pairAgain, current: { binding }) { true }
        XCTAssertTrue(renew.effect.erasesData)
        XCTAssertThrowsError(try gate.consume(renew, for: .pairAgain, approved: false, current: { binding }))
        XCTAssertThrowsError(try gate.consume(renew, for: .pairAgain, approved: true, current: { binding }))
    }

    #if os(iOS)
    @MainActor func testSameInstallationPersonalTokenAndAuthenticatedExplicitIDAreAllRequired() throws {
        let identity = LinkIdentity()
        let sdk = "mgst_" + LinkWire.url64(LinkWire.randomBytes(32))
        func pair() throws -> LinkAccount {
            var value = try LinkAccount(provision: [
                "ssid": "", "password": "", "token_type": "device", "access_token": UUID().uuidString,
                "refresh_token": UUID().uuidString
            ], node: identity.node)
            value.boundVM = "studio"
            value.explicitVM = "studio"
            return value
        }
        let old = try pair()
        let next = try pair()
        XCTAssertNotEqual(old.owner, next.owner)
        var book = LinkChatBook()
        let side = try book.proposed("Sky")
        try book.insert(side, select: true)
        let install = identity.installation
        let copy = try XCTUnwrap(LinkChatContinuity(installation: install, sdk: sdk, account: old, book: book))
        let data = try JSONEncoder().encode(copy)
        let captured = String(decoding: data, as: UTF8.self)
        for secret in [sdk, old.access, old.refresh, old.owner.uuidString] { XCTAssertFalse(captured.contains(secret)) }
        let held = LinkVault.Entry(installation: install, repair: true, continuation: data)
        let restored = try XCTUnwrap(held.destinations)
        let base: LinkObject = ["vm_auth_token": UUID().uuidString, "vm_url": "https://studio.invalid"]
        var response = base
        response["vm_id"] = "studio"
        let valid = try XCTUnwrap(LinkVM(response))
        let returned = try XCTUnwrap(restored.verified(installation: install, sdk: sdk, account: next, authenticated: valid))
        XCTAssertEqual(try LinkChatBook.restore(returned).active(), side)
        XCTAssertNil(restored.verified(installation: UUID(), sdk: sdk, account: next, authenticated: valid))
        let other = "mgst_" + LinkWire.url64(LinkWire.randomBytes(32))
        XCTAssertNil(restored.verified(installation: install, sdk: other, account: next, authenticated: valid))
        let fallback = try XCTUnwrap(LinkVM(base))
        XCTAssertEqual(fallback.id, valid.id)
        XCTAssertNil(restored.verified(installation: install, sdk: sdk, account: next, authenticated: fallback))
        var unknown = old
        unknown.explicitVM = nil
        XCTAssertNil(LinkChatContinuity(installation: install, sdk: sdk, account: unknown, book: book))
        response["vm_id"] = "second"
        let changed = try XCTUnwrap(LinkVM(response))
        XCTAssertNil(restored.verified(installation: install, sdk: sdk, account: next, authenticated: changed))
        XCTAssertNil(LinkVault.Entry(installation: install, sdk: sdk, account: next, continuation: data).destinations)
    }
    #endif
}
