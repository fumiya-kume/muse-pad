#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

final class MediaEraseTests: XCTestCase {
    @MainActor func testRemovalRemainsPendingUntilRetryVerifiesPrivateFilesAreGone() throws {
        try exerciseRemoval(relaunch: false)
    }

    @MainActor func testColdStartCompletesPendingRemovalBeforeLoadingAnyOwner() throws {
        try exerciseRemoval(relaunch: true)
    }

    @MainActor private func exerciseRemoval(relaunch: Bool) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = UUID().uuidString
        var preferences = MediaChoices()
        preferences.personalText = "Voice test"
        preferences.method = .text
        preferences.controlMusic = true
        var attempts = 0
        var resets = 0
        var marker: LinkReset?
        var completions = 0
        let protected = MediaStorage(container: directory, remove: { target in
            guard target.path == directory.appendingPathComponent("Voice").path else {
                XCTFail("Erasure escaped the media area")
                throw LinkFailure.storage
            }
            attempts += 1
            switch attempts {
            case 1: throw CocoaError(.fileWriteNoPermission)
            case 2: return // Even a reported success must leave no directory.
            default: try FileManager.default.removeItem(at: target)
            }
        })
        try protected.save(preferences, owner: owner)
        let sibling = directory.appendingPathComponent("untouched")
        try Data([1]).write(to: sibling)

        // The registration marker stands in for durable Link state. Only
        // Media is installed. Other owner areas never open a store.
        @MainActor func start() -> (RoomBus, MuseMedia, LinkEraseJournal) {
            let bus = RoomBus()
            let media = MuseMedia(bus: bus, storage: protected)
            bus.retain(media)
            media.bind()
            bus.onReset { resets += 1 }
            for area in RoomBus.OwnerDataArea.allCases where area != .media {
                bus.onOwnerErase(area) {}
            }
            let journal = LinkEraseJournal(.init(
                readFile: { marker }, markFile: { marker = $0 }, clearFile: { marker = nil },
                readBackup: { nil }, markBackup: { _, _ in }, clearBackup: {},
                eraseRegistration: {}, eraseOwner: {}, eraseOwnerData: { try bus.eraseOwnerData() },
                finish: { _ in completions += 1; return LinkIdentity() }
            ))
            return (bus, media, journal)
        }

        var (bus, media, journal) = start()
        media.owner = owner
        media.choices = preferences
        try journal.commitLocal(.remove)
        XCTAssertThrowsError(try journal.complete { bus.discardOwner() })
        XCTAssertNil(media.owner)
        XCTAssertEqual(media.choices, MediaChoices())
        XCTAssertEqual(try protected.read(owner: owner), preferences)
        XCTAssertEqual(marker, .remove)
        XCTAssertEqual(resets, 1)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(completions, 0)
        if relaunch {
            (bus, media, journal) = start()
            XCTAssertNil(media.owner)
            XCTAssertEqual(media.choices, MediaChoices())
        }
        let restored = try journal.registration { XCTFail("Registration opened before erasure"); return owner }
        XCTAssertNil(restored)
        XCTAssertThrowsError(try journal.complete { bus.discardOwner() })
        XCTAssertEqual(journal.pending, .remove)
        XCTAssertEqual(marker, .remove)
        XCTAssertEqual(try protected.read(owner: owner), preferences)
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(attempts, 2)

        _ = try journal.complete { bus.discardOwner() }
        XCTAssertEqual(resets, relaunch ? 2 : 1)
        XCTAssertNil(journal.pending)
        XCTAssertNil(marker)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(try protected.read(owner: owner), MediaChoices())
        try bus.eraseOwnerData()
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(try Data(contentsOf: sibling), Data([1]))
    }

    func testInvalidParentPathDoesNotCountAsAbsentVoiceData() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let storage = MediaStorage(container: path)
        try storage.erase() // The entire parent is absent on a fresh install.
        try Data([1]).write(to: path)
        XCTAssertThrowsError(try storage.erase())
        XCTAssertThrowsError(try storage.read(owner: "sample"))
        XCTAssertEqual(try Data(contentsOf: path), Data([1]))
    }
}
#endif
