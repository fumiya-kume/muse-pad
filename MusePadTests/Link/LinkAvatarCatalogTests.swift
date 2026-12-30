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
        let base = ContinuousClock.now
        var cadence = LinkAvatarCadence(owner: "first")
        func begin(_ seconds: Double, _ reason: LinkAvatarCadence.Reason = .periodic,
                   call: Bool = false, owner: String = "first") -> UUID? {
            cadence.begin(reason, owner: owner, inCall: call, now: base.advanced(by: .seconds(seconds)))
        }
        let first = try XCTUnwrap(begin(0, .connection))
        XCTAssertNil(begin(1, .manual))
        cadence.finish(first, success: true, now: base)
        XCTAssertNil(begin(299))
        let idle = try XCTUnwrap(begin(300))
        cadence.finish(idle, success: true, now: base.advanced(by: .seconds(300)))
        XCTAssertNil(begin(329, call: true))
        let call = try XCTUnwrap(begin(330, call: true))
        cadence.finish(call, success: false, now: base.advanced(by: .seconds(330)))
        XCTAssertNil(begin(359, .theme))
        let retry = try XCTUnwrap(begin(360))
        cadence.finish(retry, success: false, now: base.advanced(by: .seconds(360)))
        XCTAssertNil(begin(419, call: true))
        let old = try XCTUnwrap(begin(420))
        cadence.stop()
        XCTAssertNil(begin(421, .manual, owner: "replacement"))
        let latest = try XCTUnwrap(begin(422, .connection))
        cadence.finish(old, success: false, now: base.advanced(by: .seconds(423)))
        XCTAssertEqual(cadence.active, latest)
        cadence.finish(latest, success: true, now: base.advanced(by: .seconds(424)))
        XCTAssertNil(begin(449, .activity))
        XCTAssertNotNil(begin(450, .theme))
    }
}

#if os(iOS)
import UIKit

/// Synthetic, already committed catalog entries. Only an isolated temporary
/// directory and an in-memory service peer are used.
@MainActor private final class MountedAvatarFixture {
    let bus = RoomBus()
    let peer = LinkTestService()
    let owner = LinkWire.url64(Data(repeating: 42, count: 32))
    let other = LinkWire.url64(Data(repeating: 43, count: 32))
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let image = LinkAvatarCatalog.Entry(path: "/api/gadget/identity/avatar?k=still",
                                      filename: UUID().uuidString + ".image", revision: 5, etag: nil)
    let movie = LinkAvatarCatalog.Entry(path: "/api/gadget/identity/avatar?k=movie",
                                      filename: UUID().uuidString + ".mp4", revision: 5, etag: nil)
    var instant = ContinuousClock.now
    var unavailableFolders = 0
    var unavailableReads = 0
    var restores = 0
    var requests = 0
    var failures = 0
    var beforeReply: (() -> Void)?
    var index: URL { directory.appendingPathComponent("assets.json") }
    var still: URL { directory.appendingPathComponent(image.filename) }
    var video: URL { directory.appendingPathComponent(movie.filename) }

    init() throws {
        bus.link.owner = owner
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: owner))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let entries = ["lstill": image, "lidle": movie]
        let cache = LinkAvatarCatalog(owner: owner, data: try JSONEncoder().encode(entries))
        try cache.encoded().write(to: index)
        try Data([1]).write(to: still)
        try Data([2]).write(to: video)
        let avatar: LinkObject = ["image": ["light": image.path],
                                  "video_variants": ["idle": ["light": movie.path]]]
        let result: LinkObject = ["updated_ms": 5, "avatar": avatar]
        let identity = try LinkWire.line(["ok": true, "result": result])
        peer.handle = { [weak self] request in
            guard let self, request.kind == 2 else { return }
            XCTAssertEqual(request.path, "/api/gadget/identity", "Committed media should be reused")
            self.requests += 1
            self.beforeReply?()
            if self.failures > 0 {
                self.failures -= 1
                try self.peer.send(request.stream, status: 503, end: true)
            } else {
                try self.peer.send(request.stream, status: 200, body: identity, end: true)
            }
        }
    }

    func mount() throws -> LinkAvatar {
        try XCTUnwrap(LinkAvatar(bus: bus, scope: owner, directory: { path in
            XCTAssertEqual(path, "LinkOwner/" + self.owner + "/Identity")
            self.restores += 1
            if self.unavailableFolders > 0 {
                self.unavailableFolders -= 1
                throw LinkFailure.storage
            }
            return self.directory
        }, readIndex: { path in
            XCTAssertEqual(path, self.index)
            if self.unavailableReads > 0 {
                self.unavailableReads -= 1
                throw LinkFailure.locked
            }
            return try Data(contentsOf: path)
        }, instant: { self.instant }))
    }

    func advance(_ seconds: Int, _ avatar: LinkAvatar) async throws {
        instant = instant.advanced(by: .seconds(seconds))
        avatar.refresh(force: false)
        try await settle(avatar)
    }

    func settle(_ avatar: LinkAvatar) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while avatar.checking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(avatar.checking)
    }

    func close() {
        peer.mux.close()
        try? FileManager.default.removeItem(at: directory)
    }
}

extension LinkAvatarCatalogTests {
    @MainActor func testFirstPortraitLoadingEmptyFailureAndRetryKeepTheLastGoodPicture() async throws {
        let f = try MountedAvatarFixture()
        defer { f.close() }
        try FileManager.default.removeItem(at: f.index)
        let avatar = try f.mount()
        defer { avatar.stop() }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 3, height: 3)).pngData { canvas in
            UIColor.systemTeal.setFill()
            canvas.fill(CGRect(x: 0, y: 0, width: 3, height: 3))
        }
        let empty = try LinkWire.line(["ok": true, "result": ["avatar": ["image": NSNull()]]])
        let ready = try LinkWire.line(["ok": true, "result": ["avatar": ["image": ["light": f.image.path]]]])
        var count = 0
        f.peer.handle = { [weak f] request in
            guard let f, request.kind == 2 else { return }
            if request.path == f.image.path {
                XCTAssertEqual(f.bus.link.pendingAvatar, .loading)
                try f.peer.send(request.stream, status: 200, body: image, end: true)
                return
            }
            XCTAssertEqual(request.path, "/api/gadget/identity")
            count += 1
            if count <= 3 { XCTAssertEqual(f.bus.link.pendingAvatar, .loading) }
            else { XCTAssertNil(f.bus.link.pendingAvatar) }
            switch count {
            case 1, 5: try f.peer.send(request.stream, status: 200, body: empty, end: true)
            case 3: try f.peer.send(request.stream, status: 200, body: ready, end: true)
            default: try f.peer.send(request.stream, status: 503, end: true)
            }
        }

        avatar.connect(f.peer.mux)
        XCTAssertEqual(f.bus.link.pendingAvatar, .loading)
        try await f.settle(avatar)
        XCTAssertEqual(f.bus.link.pendingAvatar, .notSet)
        avatar.refresh(force: true)
        XCTAssertEqual(f.bus.link.pendingAvatar, .loading)
        try await f.settle(avatar)
        XCTAssertEqual(f.bus.link.pendingAvatar, .failed)
        avatar.refresh(force: true)
        try await f.settle(avatar)
        XCTAssertNil(f.bus.link.pendingAvatar)
        let cached = try XCTUnwrap(f.bus.link.avatar)
        XCTAssertEqual(try Data(contentsOf: cached), image)
        for _ in 0..<2 {
            avatar.refresh(force: true)
            XCTAssertNil(f.bus.link.pendingAvatar)
            try await f.settle(avatar)
            XCTAssertEqual(f.bus.link.avatar, cached)
            XCTAssertNil(f.bus.link.pendingAvatar)
        }
        XCTAssertEqual(count, 5)
        XCTAssertFalse(LinkAvatarSync.noImage(in: ["result": ["avatar": ["image": ["light": "bad"]]]]))
    }

    @MainActor func testPortraitStatusRetiresOnStopRemovalAndOwnerChange() async throws {
        for keepPairing in [false, true] {
            let f = try MountedAvatarFixture()
            defer { f.close() }
            try FileManager.default.removeItem(at: f.index)
            let avatar = try f.mount()
            defer { avatar.stop() }
            avatar.connect(f.peer.mux)
            XCTAssertEqual(f.bus.link.pendingAvatar, .loading)
            avatar.stop()
            XCTAssertNil(f.bus.link.pendingAvatar)
            f.beforeReply = { [weak f] in
                guard let f else { return }
                XCTAssertEqual(f.bus.link.pendingAvatar, .loading)
                f.bus.link.owner = keepPairing ? f.other : nil
                XCTAssertNil(f.bus.link.pendingAvatar)
                f.bus.link = RoomLinkState()
                if keepPairing {
                    f.bus.link.owner = f.other
                    f.bus.link.vaultAccess = .ready
                    f.bus.link.status = .ready
                    f.bus.link.avatarSync = LinkAvatarSync(owner: f.other, phase: .notSet)
                }
            }
            avatar.connect(f.peer.mux)
            try await f.settle(avatar)
            XCTAssertEqual(f.requests, 1)
            XCTAssertEqual(f.bus.link.pendingAvatar, keepPairing ? .notSet : nil)
            XCTAssertNil(f.bus.link.avatar)
            XCTAssertNil(f.bus.link.avatarVideo)
        }
    }

    @MainActor func testFolderIndexAndServiceCanFailInSuccessionOnOneRegistration() async throws {
        let f = try MountedAvatarFixture()
        defer { f.close() }
        let original = try Data(contentsOf: f.index)
        let orphan = f.directory.appendingPathComponent(UUID().uuidString + ".image")
        try Data([3]).write(to: orphan)
        f.bus.link.avatar = f.still
        f.bus.link.avatarVideo = f.video
        f.unavailableFolders = 1
        f.unavailableReads = 1
        f.failures = 1
        let avatar = try f.mount()
        defer { avatar.stop() }
        XCTAssertEqual(f.restores, 1)
        avatar.connect(f.peer.mux)
        XCTAssertEqual(f.restores, 2)
        XCTAssertTrue(f.peer.seen.isEmpty)
        try await f.advance(29, avatar)
        XCTAssertEqual(f.restores, 2)
        XCTAssertEqual(f.bus.link.avatar, f.still)
        XCTAssertEqual(f.bus.link.avatarVideo, f.video)
        XCTAssertEqual(try Data(contentsOf: f.still), Data([1]))
        XCTAssertEqual(try Data(contentsOf: f.video), Data([2]))

        try await f.advance(1, avatar)
        XCTAssertEqual(f.restores, 3)
        XCTAssertEqual(f.requests, 1)
        XCTAssertEqual(try Data(contentsOf: f.index), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertFalse(f.peer.mux.closed)
        try await f.advance(59, avatar)
        XCTAssertEqual(f.requests, 1)
        try await f.advance(1, avatar)
        XCTAssertEqual(f.requests, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertEqual(f.bus.link.avatar, f.still)
        XCTAssertEqual(f.bus.link.avatarVideo, f.video)
        let restored = LinkAvatarCatalog(owner: f.owner, data: try Data(contentsOf: f.index))
        XCTAssertEqual(restored.filenames, [f.image.filename, f.movie.filename])
        try await f.advance(299, avatar)
        XCTAssertEqual(f.requests, 2)
        try await f.advance(1, avatar)
        XCTAssertEqual(f.requests, 3)
        f.bus.conditions.inCall = true
        try await f.advance(29, avatar)
        XCTAssertEqual(f.requests, 3)
        try await f.advance(1, avatar)
        XCTAssertEqual(f.requests, 4)
    }

    @MainActor func testOnlyUnlockedOriginalOwnerCanRetryLocalAvatarWhileOffline() throws {
        let f = try MountedAvatarFixture()
        defer { f.close() }
        f.bus.link.status = .offline
        f.unavailableReads = 1
        let avatar = try f.mount()
        defer { avatar.stop() }
        XCTAssertNil(f.bus.link.avatar)
        f.bus.link.vaultAccess = .locked
        avatar.refresh(force: true)
        XCTAssertEqual(f.restores, 1)
        XCTAssertNil(f.bus.link.avatar)
        f.bus.link.vaultAccess = .ready
        avatar.refresh(force: true)
        XCTAssertEqual(f.restores, 2)
        XCTAssertEqual(f.bus.link.avatar, f.still)
        XCTAssertEqual(f.bus.link.avatarVideo, f.video)
        f.bus.link.owner = f.other
        f.bus.link.avatar = nil
        f.bus.link.avatarVideo = nil
        avatar.update(f.bus.conditions)
        avatar.connect(f.peer.mux)
        avatar.refresh(force: true)
        XCTAssertNil(f.bus.link.avatar)
        XCTAssertNil(f.bus.link.avatarVideo)
        XCTAssertTrue(f.peer.seen.isEmpty)
    }

    @MainActor func testIdentityReplyAfterOwnerChangeCannotCommitOrCollectFiles() async throws {
        let f = try MountedAvatarFixture()
        defer { f.close() }
        let original = try Data(contentsOf: f.index)
        let orphan = f.directory.appendingPathComponent(UUID().uuidString + ".mp4")
        try Data([3]).write(to: orphan)
        let avatar = try f.mount()
        defer { avatar.stop() }
        f.beforeReply = { [weak f] in
            guard let f else { return }
            f.bus.link.owner = f.other
            f.bus.link.avatar = nil
            f.bus.link.avatarVideo = nil
        }
        avatar.connect(f.peer.mux)
        try await f.settle(avatar)
        XCTAssertEqual(f.requests, 1)
        XCTAssertNil(f.bus.link.avatar)
        XCTAssertNil(f.bus.link.avatarVideo)
        XCTAssertEqual(try Data(contentsOf: f.index), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        try await f.advance(900, avatar)
        XCTAssertEqual(f.requests, 1)
    }
}
#endif
