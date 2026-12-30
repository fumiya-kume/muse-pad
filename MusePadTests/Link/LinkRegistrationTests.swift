import Foundation
import XCTest
#if os(iOS)
import Security
#endif
@testable import MusePad

final class LinkRegistrationTests: XCTestCase {
    private func token() -> String { "mgst_" + LinkWire.url64(LinkWire.randomBytes(32)) }

    @MainActor func testUnreadableRegistrationRejectsEveryChangeWithoutVerificationOrErase() async throws {
        let gate = LinkRegistrationGate()
        let input = token()
        for request in [LinkRegistrationRequest.token(input), .recover, .remove] {
            do {
                _ = try await gate.review(request, current: { .unavailable }) {
                    XCTFail("Unavailable data must not trigger any approval")
                    return true
                }
                XCTFail()
            } catch LinkFailure.locked {}
        }
        let restored = LinkRegistrationGate.Binding.linked(UUID(), owner: "original", sdk: token())
        let choice = try await gate.review(.token(input), current: { restored }) { true }
        XCTAssertEqual(choice.effect, .replaceAccount)
        XCTAssertThrowsError(try gate.consume(choice, for: .token(input), approved: true, current: { .unavailable }))
        XCTAssertThrowsError(try gate.consume(choice, for: .token(input), approved: true, current: { restored }))
    }

    @MainActor func testCorruptRegistrationRequiresSeparateVerificationAndDestructiveConsent() async throws {
        let gate = LinkRegistrationGate()
        let broken = LinkRegistrationGate.Binding.corrupt(owner: "retained")
        XCTAssertThrowsError(try LinkRegistrationGate.effect(.token(token()), binding: broken))
        XCTAssertThrowsError(try LinkRegistrationGate.effect(.remove, binding: broken))
        do { _ = try await gate.review(.recover, current: { broken }) { false }; XCTFail() }
        catch LinkFailure.refused {}
        let declined = try await gate.review(.recover, current: { broken }) { true }
        XCTAssertThrowsError(try gate.consume(declined, for: .recover, approved: false, current: { broken }))
        XCTAssertThrowsError(try gate.consume(declined, for: .recover, approved: true, current: { broken }))
        let changed = try await gate.review(.recover, current: { broken }) { true }
        let readable = LinkRegistrationGate.Binding.linked(UUID(), owner: "retained", sdk: token())
        XCTAssertThrowsError(try gate.consume(changed, for: .recover, approved: true, current: { readable }))
        let accepted = try await gate.review(.recover, current: { broken }) { true }
        XCTAssertEqual(try gate.consume(accepted, for: .recover, approved: true, current: { broken }), .recover)
        XCTAssertThrowsError(try gate.consume(accepted, for: .recover, approved: true, current: { broken }))
    }

    @MainActor func testReviewCannotChangeOwnerTokenOrActionAndDoesNotSurviveDismissal() async throws {
        let gate = LinkRegistrationGate()
        let id = UUID()
        let currentToken = token()
        let input = token()
        let linked = LinkRegistrationGate.Binding.linked(id, owner: "first", sdk: currentToken)
        let other = LinkRegistrationGate.Binding.linked(id, owner: "next", sdk: currentToken)
        let request = LinkRegistrationRequest.token(input)
        var binding = linked
        do {
            _ = try await gate.review(request, current: { binding }) {
                binding = other
                return true
            }
            XCTFail()
        } catch LinkFailure.closed {}
        let owner = try await gate.review(request, current: { linked }) { true }
        XCTAssertThrowsError(try gate.consume(owner, for: request, approved: true, current: { other }))
        let changed = try await gate.review(request, current: { linked }) { true }
        XCTAssertThrowsError(try gate.consume(changed, for: .token(token()), approved: true, current: { linked }))
        let wrong = try await gate.review(request, current: { linked }) { true }
        XCTAssertThrowsError(try gate.consume(wrong, for: .remove, approved: true, current: { linked }))
        let cancelled = try await gate.review(.remove, current: { linked }) { true }
        gate.cancel(cancelled)
        XCTAssertThrowsError(try gate.consume(cancelled, for: .remove, approved: true, current: { linked }))
        let dismissed = try await gate.review(.remove, current: { linked }) { true }
        gate.dismiss()
        XCTAssertThrowsError(try gate.consume(dismissed, for: .remove, approved: true, current: { linked }))
        let same = try await gate.review(.token(currentToken), current: { linked }) { XCTFail(); return false }
        XCTAssertEqual(try gate.consume(same, for: .token(currentToken), approved: false, current: { linked }), .unchanged)
    }

    @MainActor func testLocalCorrectionAndRenewalDoNotResetOfflineData() async throws {
        let id = UUID()
        let input = LinkRegistrationRequest.token(token())
        let local = LinkRegistrationGate.Binding.local(id, sdk: token(), renew: false)
        let renewing = LinkRegistrationGate.Binding.local(id, sdk: nil, renew: true)
        let fresh = LinkRegistrationGate.Binding.local(id, sdk: nil, renew: false)
        let gate = LinkRegistrationGate()
        let first = try await gate.review(input, current: { fresh }) { XCTFail(); return false }
        XCTAssertEqual(try gate.consume(first, for: input, approved: false, current: { fresh }), .firstToken)
        for state in [local, renewing] {
            let review = try await gate.review(input, current: { state }) { XCTFail(); return false }
            XCTAssertTrue(review.effect.requiresConfirmation)
            XCTAssertFalse(review.effect.erasesData)
            XCTAssertThrowsError(try gate.consume(review, for: input, approved: false, current: { state }))
        }
    }

    func testMalformedResetMarkerDoesNotAuthorizeDeletion() throws {
        for data in [Data(), Data([2, 0]), Data([42])] {
            XCTAssertThrowsError(try LinkReset.decode(data))
        }
        XCTAssertEqual(try LinkReset.decode(Data([0])), .remove)
        XCTAssertEqual(try LinkReset.decode(Data([1])), .revoked)
        XCTAssertEqual(try LinkReset.decode(Data([2])), .recover)
    }

    #if os(iOS)
    @MainActor func testVaultLookupSeparatesTemporaryLockDamageAndRecoveryWithoutKeychainIO() throws {
        let identity = LinkIdentity()
        let valid = LinkVault.Entry(installation: identity.installation, sdk: token())
        let data = try JSONEncoder().encode(valid)
        for status in [errSecInteractionNotAllowed, errSecNotAvailable] {
            XCTAssertThrowsError(try LinkVault.checkedLookup(status, data: nil, identity: identity)) { error in
                XCTAssertEqual(error as? LinkFailure, .locked)
            }
        }
        XCTAssertThrowsError(try LinkVault.checkedLookup(errSecDecode, data: nil, identity: identity)) {
            XCTAssertTrue($0 is LinkVaultIssue)
        }
        XCTAssertThrowsError(try LinkVault.checkedLookup(errSecSuccess, data: Data([3]), identity: identity)) {
            XCTAssertTrue($0 is LinkVaultIssue)
        }
        XCTAssertThrowsError(try LinkVault.checkedEntry(data, for: LinkIdentity()))
        XCTAssertThrowsError(try LinkVault.checkedIdentity(Data([2])))
        let returned = try LinkVault.checkedLookup(errSecSuccess, data: data, identity: identity)
        XCTAssertTrue(returned.sdk == valid.sdk)
        XCTAssertNil(try LinkVault.checkedLookup(errSecItemNotFound, data: nil, identity: identity).account)
        var missingSDK = valid
        missingSDK.sdk = nil
        var account = try LinkAccount(provision: ["ssid": "", "password": "", "token_type": "device",
            "access_token": UUID().uuidString, "refresh_token": UUID().uuidString], node: identity.node)
        account.boundVM = "test"
        missingSDK.account = account
        XCTAssertThrowsError(try LinkVault.checkedEntry(JSONEncoder().encode(missingSDK), for: identity))
    }
    #endif
}
