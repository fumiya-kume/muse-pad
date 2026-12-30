#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

final class LinkRotationTests: XCTestCase {
    @MainActor private func paired() throws -> LinkVault.Entry {
        var account = try LinkAccount(provision: [
            "ssid": "", "password": "", "token_type": "device",
            "access_token": UUID().uuidString, "refresh_token": UUID().uuidString
        ], node: LinkIdentity().node)
        account.boundVM = "studio"
        return LinkVault.Entry(installation: UUID(), sdk: "mgst_" + LinkWire.url64(LinkWire.randomBytes(32)),
                               account: account)
    }

    @MainActor func testNoSubmissionWhenMarkerCannotBeSaved() async throws {
        var count = 0
        let authority = LinkAuthority(entry: try paired(), api: LinkAPI { _ in
            count += 1
            throw LinkFailure.timeout
        }) { _ in throw LinkFailure.storage }
        do { try await authority.rotate(); XCTFail() } catch LinkFailure.storage {}
        XCTAssertEqual(count, 0)
        XCTAssertNil(authority.entry.account?.rotation)
    }

    @MainActor func testOnlyDefiniteServiceUnavailableAndNoSendClearPendingRotation() async throws {
        let issues: [Error] = [LinkRotationIssue.notSent, LinkFailure.http(503, 90)]
        for issue in issues {
            var origin = try paired()
            var count = 0
            let authority = LinkAuthority(entry: origin, api: LinkAPI { _ in
                count += 1
                if count == 1 { throw issue }
                return ["access_token": UUID().uuidString, "refresh_token": UUID().uuidString]
            }) { origin = $0 }
            do { try await authority.rotate(); XCTFail() } catch {}
            XCTAssertNil(origin.account?.rotation)
            try await authority.rotate()
            XCTAssertEqual(count, 2)
        }
    }

    @MainActor func testUncertainResponsesAndStorageGuardTheWholeCooldownAcrossRestart() async throws {
        enum Result: CaseIterable { case timeout, unreadable, badPair, saveFailure, serverError }
        for result in Result.allCases {
            var time = Date(timeIntervalSince1970: 1_842_000_000)
            var stored = try paired()
            let old = stored.account?.refresh
            var count = 0
            let api = LinkAPI { _ in
                count += 1
                time.addTimeInterval(5)
                switch result {
                case .timeout: throw LinkFailure.timeout
                case .unreadable: throw LinkFailure.invalid
                case .badPair: return ["access_token": UUID().uuidString]
                case .saveFailure: return ["access_token": UUID().uuidString, "refresh_token": UUID().uuidString]
                case .serverError: throw LinkFailure.http(500, nil)
                }
            }
            let auth = LinkAuthority(entry: stored, api: api, now: { time }) { entry in
                if result == .saveFailure && count > 0 { throw LinkFailure.storage }
                stored = entry
            }
            do { try await auth.rotate(); XCTFail() } catch {}
            XCTAssertTrue(stored.account?.refresh == old)
            XCTAssertNotNil(stored.account?.rotation)
            time.addTimeInterval(299)
            let restored = LinkAuthority(entry: stored, api: api, now: { time }) { stored = $0 }
            do { try await restored.rotate(); XCTFail() }
            catch LinkFailure.retryAfter(let interval) { XCTAssertGreaterThanOrEqual(interval, 1) }
            XCTAssertEqual(count, 1)
        }
    }

    @MainActor func testParallelCallersShareRefreshAndStale401DoesNotAffectReplacement() async throws {
        var sends = 0
        var revocations = 0
        var respond: CheckedContinuation<Void, Never>?
        let first = LinkAuthority(entry: try paired(), api: LinkAPI { _ in
            sends += 1
            await withCheckedContinuation { respond = $0 }
            throw LinkFailure.http(401, nil)
        }) { _ in }
        first.revoked = { revocations += 1 }
        let one = Task { try await first.rotate() }
        let two = Task { try await first.rotate() }
        for _ in 0..<100 where respond == nil { await Task.yield() }
        let reply = try XCTUnwrap(respond)
        XCTAssertEqual(sends, 1)
        first.invalidate()
        let replacement = LinkAuthority(entry: try paired()) { _ in }
        let owner = replacement.entry.account?.owner
        reply.resume()
        _ = await one.result
        _ = await two.result
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(revocations, 0)
        XCTAssertTrue(replacement.entry.account?.owner == owner)
    }
}
#endif
