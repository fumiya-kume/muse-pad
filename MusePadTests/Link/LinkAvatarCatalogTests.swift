import Foundation
import XCTest
@testable import MusePad

@MainActor private final class AvatarFixture {
    var catalog = LinkAvatarCatalog(owner: "owner-vm")
    var files = Set<String>()
    var paths = [String]()
    var failMovie = false
    var changeOwner = false
    var current = true
    var unchanged = false

    func sync(_ revision: Int?, night: Bool = false, movies: Bool = true, still: Bool = true,
              stillVersion: String = "image") async throws {
        func pathsFor(_ name: String) -> [String: String] {
            ["light": "/api/gadget/identity/avatar?k=l" + name,
             "dark": "/api/gadget/identity/avatar?k=d" + name]
        }
        var avatar = LinkObject()
        if still { avatar["image"] = pathsFor(stillVersion) }
        else { avatar["image"] = NSNull() }
        if movies { avatar["video_variants"] = ["idle": pathsFor("idle"), "working": pathsFor("working")] }
        var result: LinkObject = ["avatar": avatar]
        result["updated_ms"] = revision
        let object: LinkObject = ["ok": true, "result": result]
        let plan = try LinkAvatarPlan(object, night: night, target: 1024)
        let opposite = try LinkAvatarPlan(object, night: !night, target: 1024)
        let proposed = try await catalog.staged(plan, opposite: opposite, night: night,
                                               exists: { self.files.contains($0) },
                                               current: { self.current }) { asset, existing in
            self.paths.append(asset.path)
            if asset.video, self.failMovie { throw LinkFailure.timeout }
            if self.changeOwner { self.current = false }
            let filename: String
            if self.unchanged { filename = try XCTUnwrap(existing?.filename) }
            else { filename = UUID().uuidString + (asset.video ? ".mp4" : ".image") }
            self.files.insert(filename)
            return LinkAvatarCatalog.Entry(path: asset.path, filename: filename, revision: revision, etag: nil)
        }
        catalog = proposed
        files = proposed.filenames
    }

    func visible(_ night: Bool, variant: String = "idle") -> (still: String?, movie: String?) {
        catalog.display(night: night, variant: variant, exists: files.contains)
    }

    func restart() throws {
        let stored = try catalog.encoded()
        catalog = LinkAvatarCatalog(owner: "owner-vm", data: stored, exists: files.contains)
    }
}

final class LinkAvatarCatalogTests: XCTestCase {
    @MainActor func testStillOnlyRevisionEliminatesBothThemesOfOldAnimation() async throws {
        let fixture = AvatarFixture()
        try await fixture.sync(10)
        try await fixture.sync(10, night: true)
        try fixture.restart()
        let day = fixture.visible(false)
        let dark = fixture.visible(true)
        XCTAssertNotNil(day.still)
        XCTAssertNotNil(dark.movie)
        XCTAssertNotEqual(day.still, dark.still)
        XCTAssertNotEqual(day.movie, dark.movie)
        XCTAssertNotEqual(fixture.visible(true, variant: "working").movie, dark.movie)
        XCTAssertEqual(fixture.visible(true, variant: "waking").movie, dark.movie)
        let obsolete = fixture.files
        try await fixture.sync(11, movies: false, stillVersion: "new")
        XCTAssertTrue(obsolete.isDisjoint(with: fixture.files))
        XCTAssertEqual(fixture.catalog.revision, 11)
        XCTAssertEqual(fixture.files.count, 1)
        try fixture.restart()
        for night in [false, true] {
            XCTAssertEqual(fixture.visible(night).still, fixture.visible(false).still)
            XCTAssertNotNil(fixture.visible(night).still)
            XCTAssertNil(fixture.visible(night).movie)
            XCTAssertNil(fixture.visible(night, variant: "working").movie)
        }
        try await fixture.sync(11, night: true, movies: false, stillVersion: "new")
        try fixture.restart()
        XCTAssertNotEqual(fixture.visible(true).still, fixture.visible(false).still)
        XCTAssertNil(fixture.visible(true).movie)
        XCTAssertNil(fixture.visible(false).movie)
    }

    @MainActor func testUnfinishedIdentityAndPartialTransferKeepCompletePreviousDisplay() async throws {
        let fixture = AvatarFixture()
        try await fixture.sync(12)
        let complete = fixture.catalog
        let still = fixture.visible(false).still
        let video = fixture.visible(false).movie
        fixture.paths.removeAll()
        do { try await fixture.sync(13, still: false); XCTFail() } catch LinkFailure.missing {}
        XCTAssertTrue(fixture.paths.isEmpty)
        fixture.failMovie = true
        do { try await fixture.sync(13); XCTFail() } catch LinkFailure.timeout {}
        XCTAssertEqual(fixture.paths.count, 2)
        XCTAssertEqual(fixture.catalog, complete)
        try fixture.restart()
        XCTAssertEqual(fixture.visible(true).still, still)
        XCTAssertEqual(fixture.visible(true).movie, video)
        do { try await fixture.sync(11, movies: false); XCTFail() } catch LinkFailure.invalid {}
        XCTAssertEqual(fixture.catalog, complete)
    }

    @MainActor func testMatchingPathsMissingFilesAndUnchangedRenditions() async throws {
        let fixture = AvatarFixture()
        try await fixture.sync(20)
        fixture.paths.removeAll()
        try await fixture.sync(20)
        XCTAssertTrue(fixture.paths.isEmpty)
        let video = try XCTUnwrap(fixture.visible(false).movie)
        fixture.files.remove(video)
        try await fixture.sync(20)
        XCTAssertEqual(fixture.paths, ["/api/gadget/identity/avatar?k=lidle"])
        let still = fixture.visible(false).still
        fixture.paths.removeAll()
        try await fixture.sync(20, movies: false)
        XCTAssertTrue(fixture.paths.isEmpty)
        XCTAssertNil(fixture.visible(false).movie)
        fixture.unchanged = true
        try await fixture.sync(21, movies: false)
        XCTAssertEqual(fixture.catalog.revision, 21)
        XCTAssertEqual(fixture.visible(false).still, still)
        XCTAssertNil(fixture.visible(false).movie)
        fixture.unchanged = false
        try await fixture.sync(nil)
        try fixture.restart()
        XCTAssertNotNil(fixture.visible(false).movie)
        try await fixture.sync(nil, movies: false)
        XCTAssertNil(fixture.visible(false).movie)
    }

    @MainActor func testOldOwnerCannotPublishOrRestoreIntoAnotherScope() async throws {
        let fixture = AvatarFixture()
        try await fixture.sync(10)
        let old = fixture.catalog
        fixture.changeOwner = true
        do { try await fixture.sync(11); XCTFail() } catch LinkFailure.closed {}
        XCTAssertEqual(fixture.catalog, old)
        let other = LinkAvatarCatalog(owner: "different-vm", data: try old.encoded())
        XCTAssertTrue(other.filenames.isEmpty)
    }

    func testLegacyMixedRevisionDoesNotReviveOldVideoAfterRestart() throws {
        func entry(_ suffix: String, _ revision: Int?) -> LinkAvatarCatalog.Entry {
            .init(path: "/api/gadget/identity/avatar?k=fixture",
                  filename: UUID().uuidString + suffix, revision: revision, etag: nil)
        }
        let latest = entry(".image", 16)
        let stale = ["lstill": latest, "lidle": entry(".mp4", 15),
                     "dstill": entry(".image", 15), "dworking": entry(".mp4", 15)]
        let catalog = LinkAvatarCatalog(owner: "vm", data: try JSONEncoder().encode(stale))
        XCTAssertEqual(catalog.filenames, [latest.filename])
        let dark = catalog.display(night: true, variant: "working", exists: { _ in true })
        XCTAssertEqual(dark.still, latest.filename)
        XCTAssertNil(dark.movie)
    }

    func testControlledScheduleCoalescesBacksOffAndRejectsLateCompletion() throws {
        let base = Date(timeIntervalSince1970: 1_790_000_000)
        var cadence = LinkAvatarCadence(owner: "first")
        func begin(_ seconds: Double, _ reason: LinkAvatarCadence.Reason = .periodic,
                   call: Bool = false, owner: String = "first") -> UUID? {
            cadence.begin(reason, owner: owner, inCall: call, now: base.addingTimeInterval(seconds))
        }
        let first = try XCTUnwrap(begin(0, .connection))
        XCTAssertNil(begin(1, .manual))
        cadence.finish(first, success: true, now: base)
        XCTAssertNil(begin(299))
        let idle = try XCTUnwrap(begin(300))
        cadence.finish(idle, success: true, now: base.addingTimeInterval(300))
        XCTAssertNil(begin(329, call: true))
        let call = try XCTUnwrap(begin(330, call: true))
        cadence.finish(call, success: false, now: base.addingTimeInterval(330))
        XCTAssertNil(begin(359, .theme))
        let retry = try XCTUnwrap(begin(360))
        cadence.finish(retry, success: false, now: base.addingTimeInterval(360))
        XCTAssertNil(begin(419, call: true))
        let old = try XCTUnwrap(begin(420))
        cadence.stop()
        XCTAssertNil(begin(421, .manual, owner: "replacement"))
        let latest = try XCTUnwrap(begin(422, .connection))
        cadence.finish(old, success: false, now: base.addingTimeInterval(423))
        XCTAssertEqual(cadence.active, latest)
        cadence.finish(latest, success: true, now: base.addingTimeInterval(424))
        XCTAssertNil(begin(449, .activity))
        XCTAssertNotNil(begin(450, .theme))
    }
}
