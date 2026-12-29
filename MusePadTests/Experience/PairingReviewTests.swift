#if os(iOS)
import XCTest
@testable import MusePad

final class PairingReviewTests: XCTestCase {
    @MainActor func testTokenCorrectionRequiresAnExplicitlyUnpairedRegistration() {
        var state = RoomLinkState()
        state.tokenSuffix = "••••"
        XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .unavailable)
        state.vaultAccess = .ready
        XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .tokenOnly)
        XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: true), .unavailable)
        state.owner = "first"
        XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .unavailable)
        for status in [LinkStatus.offline, .reconnecting, .unavailable, .ready] {
            state.status = status
            XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: true), .resetAccount)
            XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .unavailable)
        }
        state.status = .unavailable
        for access in [LinkVaultAccess.checking, .locked, .corrupt] {
            state.vaultAccess = access
            XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .unavailable)
            XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: true), .unavailable)
        }
        state.vaultAccess = .ready
        state.owner = nil
        state.status = .damaged
        XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .tokenOnly)
        for status in [LinkStatus.unavailable, .enrolling] {
            state.status = status
            XCTAssertEqual(MuseLink.tokenChange(for: state, authenticated: false), .unavailable)
        }
    }

    @MainActor func testInterruptedOrStaleConfirmationCannotStartPairing() async throws {
        let bus = RoomBus()
        bus.link.vaultAccess = .ready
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
            try await review.confirm(first, in: bus, eraseApproved: true)
            XCTFail("Cancelled review accepted")
        } catch is CancellationError {}
        XCTAssertEqual(review.id, second)
        bus.update(RoomConditions())
        do {
            try await review.confirm(second, in: bus, eraseApproved: true)
            XCTFail("Background review accepted")
        } catch is CancellationError {}
        XCTAssertNil(review.id)
        bus.update(active)
        bus.link.owner = "other"
        XCTAssertFalse(review.request(in: bus))
    }

    @MainActor func testOnlyVerifiedEmptyOfflineContentStartsWithoutAnErasureDialog() async throws {
        let room = RoomFixture(local: true)
        defer { room.close() }
        let bus = room.bus
        bus.link.vaultAccess = .ready
        bus.link.tokenSuffix = "••••"
        bus.update(RoomConditions(foreground: true, modal: true, authorized: true))
        var starts = 0
        bus.startPairing = { starts += 1 }
        let review = PairingReview()
        XCTAssertTrue(review.request(in: bus))
        XCTAssertFalse(review.needsConfirmation)
        XCTAssertTrue(review.warning.isEmpty)
        let clean = try XCTUnwrap(review.id)
        try await review.confirm(clean, in: bus, eraseApproved: false)
        XCTAssertEqual(starts, 1)

        XCTAssertTrue(review.request(in: bus))
        let stale = try XCTUnwrap(review.id)
        try room.model.pin("Private note")
        do {
            try await review.confirm(stale, in: bus, eraseApproved: false)
            XCTFail("The room gained content after review")
        } catch is CancellationError {}
        XCTAssertTrue(review.request(in: bus))
        XCTAssertTrue(review.needsConfirmation)
        XCTAssertEqual(review.contents, .memo)
        XCTAssertFalse(review.warning.contains("Private note"))
        let memo = try XCTUnwrap(review.id)
        do {
            try await review.confirm(memo, in: bus, eraseApproved: false)
            XCTFail("The memo requires approval")
        } catch is CancellationError {}
        XCTAssertEqual(starts, 1)
        try room.model.pin("")
        let transfer = try room.model.begin(slot: "night", remote: false)
        XCTAssertTrue(review.request(in: bus))
        XCTAssertTrue(review.needsConfirmation)
        XCTAssertEqual(review.contents, .unknown)
        room.model.finish(transfer)
        XCTAssertEqual(bus.offlineContents(), .empty)
        let archive = try XCTUnwrap(room.model.archive)
        let movie = RoomAsset(.video, bytes: 3)
        _ = try archive.stage(Data([1, 2, 3]), as: movie.id, movie: true)
        try room.model.commit { try $0.putAction(movie, as: "listen-night") }
        XCTAssertTrue(review.request(in: bus))
        XCTAssertEqual(review.contents, .media)
        XCTAssertTrue(review.needsConfirmation)
    }

    @MainActor func testOfflineMemoAndImageSurviveFailureUntilOwnerAdmission() async throws {
        let room = RoomFixture(local: true)
        defer { room.close() }
        let bus = room.bus
        bus.link.vaultAccess = .ready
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
        XCTAssertEqual(review.contents, .memoAndMedia)
        XCTAssertTrue(review.needsConfirmation)
        review.cancel()
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(try archive.load().memo, memo)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertTrue(review.request(in: bus))
        let failed = try XCTUnwrap(review.id)
        do {
            try await review.confirm(failed, in: bus, eraseApproved: true)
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
        try await review.confirm(retry, in: bus, eraseApproved: true)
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
