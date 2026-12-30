import XCTest
@testable import MusePad

final class RoomLibraryTests: XCTestCase {
    func testInputValidationAndTextPinning() throws {
        XCTAssertEqual(try SpaceInput.name("  ONE_5-z  "), "one_5-z")
        for invalid in ["", "../bad", "😀", ".player", "mailto:", "café", String(repeating: "w", count: 33)] {
            XCTAssertThrowsError(try SpaceInput.name(invalid))
        }
        XCTAssertEqual(SpaceInput.memo(" \r\n雨\u{7} <木>\r\n花\u{202e}  "), "雨 <木>\n花")
        XCTAssertEqual(SpaceInput.memo(" \n\t "), "")
        XCTAssertEqual(SpaceInput.memo(String(repeating: "日", count: 220)).count, 200)
        XCTAssertEqual(try SpaceInput.words(["  花", "", "花", "a", "b", "c", "d", "e"]), ["花", "a", "b", "c", "d"])
        XCTAssertThrowsError(try SpaceInput.words(["a", 3] as [Any]))
        XCTAssertEqual(try SpaceInput.duration([:], call: true), 30)
        XCTAssertEqual(try SpaceInput.duration([:], call: false), 600)
        XCTAssertEqual(try SpaceInput.duration(["seconds": -1, "minutes": 14], call: false), 5)
        XCTAssertEqual(try SpaceInput.duration(["seconds": 800], call: true), 600)
        XCTAssertEqual(try SpaceInput.duration(["minutes": Int.max], call: false), 43_200)
        XCTAssertThrowsError(try SpaceInput.duration(["seconds": false], call: false))
        XCTAssertThrowsError(try SpaceInput.duration(["minutes": 2.5], call: false))
        XCTAssertEqual(try SpaceInput.suffix("sandbox://workspace/art/風景.PNG"), "png")
        XCTAssertThrowsError(try SpaceInput.suffix("/../art/room.png"))
        XCTAssertThrowsError(try SpaceInput.limit(for: "html", widget: false))
        XCTAssertThrowsError(try SpaceInput.limit(for: "png", widget: false, action: true))
        XCTAssertThrowsError(try SpaceInput.validateJSON(Data("null".utf8)))
        try SpaceInput.validateJSON(Data("[1,2]".utf8))
        try SpaceInput.validateHTML(Data("<p>雨</p>".utf8))
        XCTAssertThrowsError(try SpaceInput.validateHTML(Data("empty".utf8)))
    }

    func testPictureLimitsAndMotion() throws {
        _ = try SpacePixels(1024, 512, panorama: true)
        _ = try SpacePixels(8_000, 5_000, panorama: false)
        _ = try SpacePixels(8_800, 4_400, panorama: true)
        XCTAssertThrowsError(try SpacePixels(8_800, 4_400, panorama: true, movie: true))
        for (width, height) in [(8_000, 5_001), (1, 40_000_001), (Int.max, Int.max), (Int.max, 1)] {
            XCTAssertThrowsError(try SpacePixels(width, height, panorama: false)) { error in
                XCTAssertEqual((error as? RoomFailure)?.reason, SpaceInput.tooLarge.reason)
            }
        }
        XCTAssertThrowsError(try SpacePixels(0, 10, panorama: false))
        XCTAssertThrowsError(try SpacePixels(1, Int.min, panorama: false))
        _ = try SpacePixels(1440, 480, panorama: true)
        _ = try SpacePixels(2047, 1024, panorama: true)
        XCTAssertThrowsError(try SpacePixels(720, 720, panorama: true))
        XCTAssertThrowsError(try SpacePixels(16_000, 8000, panorama: true))
        XCTAssertThrowsError(try SpacePixels(Int.max, 7, panorama: true))
        XCTAssertFalse(SpacePixels.showsMotion([[3, 3, 3], [3, 3, 3], [3, 4, 3]]))
        XCTAssertTrue(SpacePixels.showsMotion([[1, 2], [2, 1], [1, 2]]))
    }

    func testNightSelectionAndActionMigration() throws {
        var library = RoomLibrary()
        let first = RoomAsset(.image, bytes: 17)
        let later = RoomAsset(.video, bytes: 40)
        let canonical = RoomAsset(.video, bytes: 80)
        library.setBackground(first, nightOnly: true)
        XCTAssertEqual(library.background(dark: false), first)
        library.setBackground(later, nightOnly: false)
        XCTAssertNil(library.night)
        XCTAssertEqual(library.background(dark: true), later)
        library.setBackground(first, nightOnly: true)
        XCTAssertEqual(library.background(dark: true), first)
        XCTAssertEqual(library.background(dark: false), later)
        library.actions = ["think": canonical, "working": later, "THINKING-night": later]
        library.migrateNames()
        XCTAssertEqual(library.actions, ["think": canonical, "think-night": later])
        XCTAssertEqual(try SpaceInput.action("WaKiNg-night"), "connect-night")
        XCTAssertEqual(try SpaceInput.action("SLEEPING"), "sleep")
        XCTAssertEqual(library.loop(phase: .think, dark: false), canonical)
        XCTAssertEqual(library.loop(phase: .think, dark: true), later)
        XCTAssertEqual(library.loop(phase: .music, dark: true), first)
        library.clearBackground("all")
        XCTAssertNil(library.loop(phase: .think, dark: true))
        XCTAssertEqual(library.actions.count, 2)
    }

    func testIndependentLimitsAndScheduling() throws {
        var library = RoomLibrary()
        let span = try RoomSpan(from: RoomMinute("7:00"), to: RoomMinute("8:00"))
        let asset = RoomAsset(.video, bytes: 40)
        func card(_ name: String) throws -> SavedPanel {
            try SavedPanel(name: name, asset: RoomAsset(.html, bytes: 20), layout: CardLayout([:]),
                           window: span, words: [], access: WidgetAccess(requesting: []))
        }
        for i in 0..<16 { try library.putAction(asset, as: "a\(i)") }
        for i in (0..<12).reversed() { try library.put(card("b\(i)")) }
        try library.putAction(asset, as: "a8")
        try library.put(card("b9"))
        XCTAssertThrowsError(try library.putAction(asset, as: "new"))
        XCTAssertThrowsError(try library.put(card("new")))
        XCTAssertEqual(library.panels.count, 12)
        XCTAssertEqual(library.actions.count, 16)
        XCTAssertEqual(library.scheduled(at: try RoomMinute("7:00")), "b0")
        let right = try SavedPanel(name: "agenda", asset: RoomAsset(.html, bytes: 5),
                                   layout: CardLayout(["side": "right"]), window: span,
                                   words: [], access: WidgetAccess(requesting: []))
        library.panels.removeLast()
        try library.put(right)
        XCTAssertEqual(library.scheduledBySide(at: try RoomMinute("7:00")), [.chat: "agenda", .widgets: "b0"])
        XCTAssertEqual(library.scheduled(at: try RoomMinute("7:00")), "agenda")
        XCTAssertTrue(library.scheduledBySide(at: try RoomMinute("8:00")).isEmpty)
        XCTAssertNil(library.scheduled(at: try RoomMinute("8:00")))
        XCTAssertTrue(JSONSerialization.isValidJSONObject(try card("gold").entry))
    }

    func testErasureRequiresConfirmedAbsenceAndCanRetryAfterAnUncertainResult() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let real = RoomArchive(root: root, scope: "old")
        defer { XCTAssertNoThrow(try real.erase()) }
        var library = try real.load()
        library.memo = "retained until removal succeeds"
        try real.publish(library)

        var operation = RoomArchive.Erasure()
        operation.inspect = { _ in throw CocoaError(.fileReadNoPermission) }
        operation.remove = { _ in XCTFail("An unreadable target must not be treated as verified") }
        XCTAssertThrowsError(try RoomArchive(root: root, scope: nil, erasure: operation).erase())
        operation = RoomArchive.Erasure()
        operation.remove = { _ in throw CocoaError(.fileWriteNoPermission) }
        XCTAssertThrowsError(try RoomArchive(root: root, scope: nil, erasure: operation).erase())
        operation.remove = { _ in throw CocoaError(.fileNoSuchFile) }
        XCTAssertThrowsError(try RoomArchive(root: root, scope: nil, erasure: operation).erase())
        operation.remove = { _ in }
        XCTAssertThrowsError(try RoomArchive(root: root, scope: nil, erasure: operation).erase())
        XCTAssertEqual(try real.load(), library)

        var inspections = 0
        operation = RoomArchive.Erasure()
        operation.inspect = { url in
            inspections += 1
            if inspections > 1 { throw CocoaError(.fileReadNoPermission) }
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
        }
        XCTAssertThrowsError(try RoomArchive(root: root, scope: nil, erasure: operation).erase())
        XCTAssertEqual(inspections, 2)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.deletingLastPathComponent().path)
            .contains(root.lastPathComponent))
        try real.erase()
        try real.erase()
    }

    func testDiscardTargetsOnlyTheUnpublishedRevision() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let archive = RoomArchive(root: root, scope: "one")
        defer { try? archive.erase() }
        var library = try archive.load()
        let image = RoomAsset(.image, bytes: 3)
        let prior = Data([3, 8, 9])
        let saved = try archive.stage(prior, as: image.id)
        library.setBackground(image, nightOnly: false)
        try archive.publish(library)
        XCTAssertThrowsError(try archive.stage(Data([1]), as: image.id, movie: true))
        archive.discard(image.id)
        let id = UUID()
        let rejected = try archive.stage(Data([7]), as: id, movie: true)
        XCTAssertThrowsError(try archive.stage(Data([1]), as: id))
        try archive.publish(library)
        XCTAssertTrue(FileManager.default.fileExists(atPath: rejected.path))
        archive.discard(id)
        archive.discard(id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rejected.path))
        XCTAssertEqual(try Data(contentsOf: saved), prior)
        XCTAssertEqual(try RoomArchive(root: root, scope: "one").load(), library)
    }

    func testNoticeStopsAreBoundedValidatedAndErasedWithTheProtectedRoom() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = RoomArchive(root: root, scope: "one")
        defer { try? store.erase() }
        let library = try store.load()
        try store.publish(library)
        let path = root.appendingPathComponent("NoticeStops.plist")
        let keys = Set((0..<9).map { Data(repeating: UInt8($0), count: 32) })
        XCTAssertThrowsError(try store.addNoticeStops([]))
        XCTAssertThrowsError(try store.addNoticeStops([Data(repeating: 0, count: 31)]))
        XCTAssertTrue(try store.loadNoticeStops().isEmpty)
        for item in keys { try store.addNoticeStops([item]) }
        try store.addNoticeStops(keys)
        XCTAssertEqual(try store.loadNoticeStops(), keys)
        let bytes = try Data(contentsOf: path)
        XCTAssertLessThanOrEqual(bytes.count, 2048)
        XCTAssertThrowsError(try store.addNoticeStops([Data(repeating: 99, count: 32)]))
        XCTAssertThrowsError(try store.clearNoticeStops(Set(keys.dropFirst())))
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        XCTAssertTrue(try store.matchesPublished(library))
        let malformed = [Data([1, 2]), Data(repeating: 0, count: 2049),
                         try PropertyListEncoder().encode([Data([1])]),
                         try PropertyListEncoder().encode(Array(repeating: Data(repeating: 7, count: 32), count: 2))]
        for invalid in malformed {
            try invalid.write(to: path, options: .atomic)
            XCTAssertThrowsError(try store.loadNoticeStops())
            XCTAssertThrowsError(try store.addNoticeStops(keys))
            XCTAssertThrowsError(try store.clearNoticeStops(keys))
            XCTAssertEqual(try Data(contentsOf: path), invalid)
        }
        try bytes.write(to: path, options: .atomic)
        try store.clearNoticeStops(keys)
        XCTAssertTrue(try store.loadNoticeStops().isEmpty)
        try store.addNoticeStops(keys)
        let replacement = RoomArchive(root: root, scope: "two")
        XCTAssertEqual(try replacement.load(), RoomLibrary())
        XCTAssertTrue(try replacement.loadNoticeStops().isEmpty)
        try replacement.addNoticeStops(keys)
        try replacement.erase()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testScheduleRecoveryChecksPublishedOwnerAndReservationWithoutChangingTheArchive() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = RoomArchive(root: root, scope: "one")
        defer { try? store.erase() }
        var library = try store.load()
        XCTAssertThrowsError(try store.matchesPublished(library))
        let sunday = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-04T08:52:00Z"))
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let daily = try PanelNotice(["name": "daily", "request": "Daily", "time": "09:00"],
                                    at: sunday.addingTimeInterval(-86400))
        try library.put(daily)
        library.deviceChat = UUID()
        let index = root.appendingPathComponent("Library.plist")
        try store.publish(library)
        let legacyBytes = try Data(contentsOf: index)
        let legacy = try PropertyListDecoder().decode(RoomArchive.Envelope.self, from: legacyBytes).library
        XCTAssertEqual(legacy.deviceChat, library.deviceChat)
        XCTAssertNil(legacy.deviceChatGeneration)
        XCTAssertTrue(try store.matchesPublished(legacy))
        let retry = PendingNotice(revision: daily.id, day: 20260105, previous: nil, attempts: 2, retryAfter: sunday)
        library.setPending(retry, for: daily.name)
        XCTAssertFalse(try store.matchesPublished(library))
        library.deviceChatGeneration = UUID()
        try store.publish(library)
        let bytes = try Data(contentsOf: index)
        let other = RoomArchive(root: root, scope: "two")
        XCTAssertFalse(try other.matchesPublished(library))
        var current = try store.load()
        XCTAssertEqual(current.deviceChatGeneration, library.deviceChatGeneration)
        XCTAssertFalse(current.claim(daily, at: sunday, zone: zone))
        XCTAssertFalse(current.claim(daily, at: sunday.addingTimeInterval(86400), zone: zone))
        XCTAssertEqual(current.pendingNotices?[daily.name], retry)
        XCTAssertTrue(try store.matchesPublished(current))
        current.deviceChatGeneration = UUID()
        XCTAssertFalse(try store.matchesPublished(current))
        XCTAssertEqual(try Data(contentsOf: index), bytes)
        let incomplete = Data([1, 2])
        try incomplete.write(to: index, options: .atomic)
        XCTAssertThrowsError(try store.matchesPublished(library))
        XCTAssertEqual(try Data(contentsOf: index), incomplete)
        try bytes.write(to: index, options: .atomic)
        XCTAssertTrue(try store.matchesPublished(library))
    }

    func testUnreadableIndexDoesNotPruneOrReplaceAnExistingLibrary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let owner = RoomArchive(root: root, scope: "stored")
        defer { try? owner.erase() }
        var library = try owner.load()
        let asset = RoomAsset(.image, bytes: 3)
        let bytes = Data([1, 5, 7])
        let picture = try owner.stage(bytes, as: asset.id)
        library.day = asset
        library.memo = "saved"
        try owner.publish(library)
        let index = root.appendingPathComponent("Library.plist")
        let saved = try Data(contentsOf: index)
        let incomplete = Data([0, 4])
        try incomplete.write(to: index, options: .atomic)
        XCTAssertThrowsError(try RoomArchive(root: root, scope: nil).load())
        XCTAssertThrowsError(try RoomArchive(root: root, scope: "other").load())
        XCTAssertEqual(try Data(contentsOf: index), incomplete)
        XCTAssertEqual(try Data(contentsOf: picture), bytes)
        try saved.write(to: index, options: .atomic)
        XCTAssertEqual(try owner.load(), library)
        try FileManager.default.removeItem(at: picture)
        library.day = nil
        XCTAssertEqual(try owner.load(), library)
    }

    func testAtomicIndexRestartAndReplacementOwner() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let archive = RoomArchive(root: root, scope: "first")
        defer { try? archive.erase() }
        var library = try archive.load()
        let asset = RoomAsset(.image, bytes: 3)
        let path = try archive.stage(Data([1, 3, 5]), as: asset.id)
        library.setBackground(asset, nightOnly: false)
        library.memo = SpaceInput.memo("朝\n<花>")
        try archive.publish(library)
        let interrupted = try archive.stage(Data([2, 4, 8]), as: UUID())
        try archive.publish(library)
        XCTAssertTrue(FileManager.default.fileExists(atPath: interrupted.path))
        var invalid = library
        invalid.day = RoomAsset(.image, bytes: 99)
        XCTAssertThrowsError(try archive.publish(invalid))
        let again = RoomArchive(root: root, scope: "first")
        XCTAssertEqual(try again.load(), library)
        XCTAssertFalse(FileManager.default.fileExists(atPath: interrupted.path))
        XCTAssertEqual(try Data(contentsOf: path), Data([1, 3, 5]))
        XCTAssertEqual(try RoomArchive(root: root, scope: "second").load(), RoomLibrary())
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }
}
