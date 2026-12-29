#if os(iOS)
import XCTest
@testable import MusePad

final class PairingReviewTests: XCTestCase {
    @MainActor func testTokenCorrectionRequiresAnExplicitlyUnpairedRegistration() {
        var state = RoomLinkState()
        state.tokenSuffix = "••••"
        XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .tokenOnly)
        XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: true), .resetAccount)
        state.owner = "first"
        XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .resetAccount)
        for status in [LinkStatus.offline, .damaged, .reconnecting, .unavailable, .ready] {
            state.status = status
            XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: true), .resetAccount)
        }
        state.owner = nil
        state.status = .damaged
        XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .resetAccount)
        for status in [LinkStatus.unavailable, .enrolling] {
            state.status = status
            XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .unavailable)
        }
    }

    @MainActor func testInterruptedOrStaleConfirmationCannotStartPairing() async throws {
        let bus = RoomBus()
        bus.link.tokenSuffix = "••••"
        bus.startPairing = { XCTFail("A revoked confirmation must not start Bluetooth") }
        let review = PairingReview()
        let active = RoomConditions(foreground: true, modal: true, authorized: true)
        XCTAssertFalse(review.request(in: bus))
        bus.update(active)
        XCTAssertTrue(review.request(in: bus))
        let first = try XCTUnwrap(review.id)
        review.cancel()
        XCTAssertTrue(review.request(in: bus))
        let second = try XCTUnwrap(review.id)
        do {
            try await review.confirm(first, in: bus)
            XCTFail("Cancelled review accepted")
        } catch is CancellationError {}
        XCTAssertEqual(review.id, second)
        bus.update(RoomConditions())
        do {
            try await review.confirm(second, in: bus)
            XCTFail("Background review accepted")
        } catch is CancellationError {}
        XCTAssertNil(review.id)
        bus.update(active)
        bus.link.owner = "other"
        XCTAssertFalse(review.request(in: bus))
    }

    @MainActor func testOfflineMemoAndImageSurviveFailureUntilOwnerAdmission() async throws {
        let room = RoomFixture(local: true)
        defer { room.close() }
        let bus = room.bus
        bus.link.tokenSuffix = "••••"
        bus.update(RoomConditions(foreground: true, modal: true, authorized: true))
        let archive = try XCTUnwrap(room.model.archive)
        let original = Data("local backdrop".utf8)
        let image = RoomAsset(.image, bytes: original.count)
        let file = try archive.stage(original, as: image.id)
        let memo = "旅の予定\n<駅で集合>"
        try room.model.commit {
            $0.memo = memo
            $0.setBackground(image, nightOnly: false)
        }
        let review = PairingReview()
        var attempts = 0
        bus.startPairing = {
            attempts += 1
            throw RoomFailure("Pairing unavailable")
        }
        XCTAssertTrue(review.request(in: bus))
        review.cancel()
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(try archive.load().memo, memo)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertTrue(review.request(in: bus))
        let failed = try XCTUnwrap(review.id)
        do {
            try await review.confirm(failed, in: bus)
            XCTFail("Expected simulated start failure")
        } catch is RoomFailure {}
        XCTAssertNil(review.id)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(bus.memo, memo)
        XCTAssertEqual(try archive.load().day, image)
        XCTAssertEqual(try Data(contentsOf: file), original)

        bus.startPairing = { [weak bus] in bus?.link.status = .enrolling }
        XCTAssertTrue(review.request(in: bus))
        let retry = try XCTUnwrap(review.id)
        try await review.confirm(retry, in: bus)
        XCTAssertEqual(try archive.load().memo, memo)
        XCTAssertEqual(try Data(contentsOf: file), original)
        room.change(owner: "new")
        XCTAssertTrue(bus.memo.isEmpty)
        XCTAssertNil(room.model.library.day)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        room.change(owner: nil)
        XCTAssertTrue(bus.memo.isEmpty)
        XCTAssertNil(room.model.library.day)
    }
}
#endif
