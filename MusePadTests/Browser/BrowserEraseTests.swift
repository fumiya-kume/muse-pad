#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

/// All records and identifiers are minted inside the test's own directory.
/// No WebKit store, real account, registration store or network is opened.
final class BrowserEraseTests: XCTestCase {
    private enum Fault: Error { case blocked, timeout }

    @MainActor private final class Area {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        var folder: URL { root.appending(path: "Browser", directoryHint: .isDirectory) }
        var primary: URL { folder.appending(path: "Profiles.json") }
        var index: URL { folder.appending(path: "BrowserIDs.json") }
        var pending: URL { folder.appending(path: "Clear.pending") }
        var neighbor: URL { root.appending(path: "unrelated.bin") }
        var failWrite: String?
        var dropWrite: String?
        var attempted = [UUID]()
        var remove: BrowserStores.Remove?

        init() throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: neighbor)
        }

        func finish() {
            XCTAssertEqual(try Data(contentsOf: neighbor), Data([1, 2, 3]))
            XCTAssertNoThrow(try FileManager.default.removeItem(at: root))
        }

        func stores() -> BrowserStores {
            BrowserStores(directory: folder, remove: { [self] id in
                attempted.append(id)
                guard let remove else { throw Fault.blocked }
                try await remove(id)
            }, write: { [self] bytes, url in
                guard url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path
                else { throw Fault.blocked }
                if url.lastPathComponent == failWrite { throw CocoaError(.fileWriteNoPermission) }
                if url.lastPathComponent == dropWrite { return }
                try bytes.write(to: url, options: [.atomic, .completeFileProtection])
            })
        }

        func app() -> (RoomBus, MuseBrowser) {
            let bus = RoomBus()
            let browser = MuseBrowser(stores: stores())
            browser.install(in: bus)
            XCTAssertEqual(bus.ownerEraseAreas, [.browser])
            for area in RoomBus.OwnerDataArea.allCases where area != .browser {
                bus.onOwnerErase(area) {}
            }
            return (bus, browser)
        }

        func read(_ url: URL? = nil) throws -> BrowserProfiles {
            try JSONDecoder().decode(BrowserProfiles.self, from: Data(contentsOf: url ?? primary))
        }
    }

    @MainActor private func waitFor(_ test: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while try !test() {
            guard ContinuousClock.now < deadline else { throw Fault.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor func testOwnerStopSurvivesReopeningAndClearingSitesUntilExplicitResume() throws {
        let area = try Area()
        defer { area.finish() }
        let records = area.stores()
        XCTAssertFalse(records.requestsPaused)
        try records.setRequestsPaused(true)
        XCTAssertTrue(area.stores().requestsPaused)
        XCTAssertTrue(area.app().1.requestsPaused)
        _ = try records.select(owner: "first")
        try records.erase()
        XCTAssertTrue(area.stores().requestsPaused)
        try records.setRequestsPaused(false)
        XCTAssertFalse(area.stores().requestsPaused)
        XCTAssertFalse(area.app().1.requestsPaused)
    }

    @MainActor func testLinkRetriesTheBrowserEvenWhenTheMemoryResetHasAlreadyRun() throws {
        let area = try Area()
        defer { area.finish() }
        let (bus, browser) = area.app()
        let former = try browser.stores.select(owner: "first")
        XCTAssertThrowsError(try bus.eraseOwnerData())
        XCTAssertEqual(try area.read().active?.id, former)

        var marker: LinkReset?
        var resets = 0
        var done = 0
        let journal = LinkEraseJournal(.init(
            readFile: { marker }, markFile: { marker = $0 }, clearFile: { marker = nil },
            readBackup: { nil }, markBackup: { _, _ in }, clearBackup: {},
            eraseRegistration: {}, eraseOwner: {}, eraseOwnerData: { try bus.eraseOwnerData() },
            finish: { _ in done += 1; return LinkIdentity() }
        ))
        try journal.commitLocal(.remove)
        area.dropWrite = "Profiles.json"
        XCTAssertThrowsError(try journal.complete {
            resets += 1
            bus.discardOwner()
        })
        XCTAssertEqual(resets, 1)
        XCTAssertEqual(done, 0)
        XCTAssertEqual(marker, .remove)
        XCTAssertEqual(try area.read(area.pending).active?.id, former)
        XCTAssertThrowsError(try browser.stores.select(owner: "first"))
        area.dropWrite = nil
        _ = try journal.complete { XCTFail("Discarding memory twice must not be required") }
        XCTAssertEqual(done, 1)
        XCTAssertNil(marker)
        let cleared = try area.read()
        XCTAssertNil(cleared.active)
        XCTAssertEqual(cleared.retired, [former])
        XCTAssertFalse(FileManager.default.fileExists(atPath: area.pending.path))
        try bus.eraseOwnerData()
        XCTAssertEqual(try area.read(), cleared)
        let fresh = try browser.stores.select(owner: "first")
        XCTAssertNotEqual(fresh, former)
        XCTAssertEqual(try browser.stores.select(owner: "first"), fresh)
        let changed = try browser.stores.select(owner: "second")
        XCTAssertNotEqual(changed, former)
        XCTAssertNotEqual(changed, fresh)
    }

    @MainActor func testColdOwnerRemovalOpensNoPageAndDoesNotTreatUnreadableStorageAsEmpty() throws {
        let area = try Area()
        defer { area.finish() }
        let former = try area.stores().select(owner: "first")
        let (bus, browser) = area.app()
        XCTAssertNil(browser.web)
        XCTAssertNil(browser.owner)
        bus.discardOwner()
        area.failWrite = "BrowserIDs.json"
        XCTAssertThrowsError(try bus.eraseOwnerData())
        XCTAssertThrowsError(try browser.stores.select(owner: "other"))
        XCTAssertEqual(try area.read(area.pending).active?.id, former)
        area.failWrite = nil

        // An interrupted second write cannot make the intact detached
        // original unremovable during a cold-start retry.
        try Data([1, 0, 0]).write(to: area.primary, options: .atomic)
        let (restarted, freshBrowser) = area.app()
        restarted.discardOwner()
        try restarted.eraseOwnerData()
        XCTAssertEqual(try area.read().retired, [former])
        XCTAssertNil(try area.read().active)
        XCTAssertNotEqual(try freshBrowser.stores.select(owner: "first"), former)
        XCTAssertTrue(area.attempted.isEmpty)
    }

    @MainActor func testEmptyAreaAndObstructedOrRedirectedFilesCannotAffectOtherFeatures() throws {
        let area = try Area()
        defer { area.finish() }
        let (bus, browser) = area.app()
        let manager = FileManager.default
        try manager.removeItem(at: area.folder)
        bus.discardOwner()
        try bus.eraseOwnerData()
        XCTAssertNil(browser.web)
        try manager.createDirectory(at: area.primary, withIntermediateDirectories: true)
        XCTAssertThrowsError(try bus.eraseOwnerData())
        try manager.removeItem(at: area.primary)
        try manager.createSymbolicLink(at: area.primary, withDestinationURL: area.neighbor)
        XCTAssertThrowsError(try bus.eraseOwnerData())
        XCTAssertEqual(try Data(contentsOf: area.neighbor), Data([1, 2, 3]))
        try manager.removeItem(at: area.primary)
        try bus.eraseOwnerData()
        XCTAssertTrue(area.attempted.isEmpty)
    }

    @MainActor func testDamagedProfilesRecoverFromTheIndependentBrowserIndex() throws {
        let area = try Area()
        defer { area.finish() }
        let store = area.stores()
        let id = try store.select(owner: "first")
        let another = try store.select(owner: "next")
        try Data([0, 255]).write(to: area.primary, options: .atomic)
        XCTAssertThrowsError(try store.select(owner: "next"))
        try store.erase()
        XCTAssertNil(try area.read().active)
        XCTAssertEqual(try area.read().retired, [id, another])

        // An unrelated ID in the damaged primary record cannot become an
        // extra deletion target when the authoritative ID list is intact.
        var foreign = BrowserProfiles()
        let unrelated = foreign.select(owner: "unrelated")
        try JSONEncoder().encode(foreign).write(to: area.primary, options: .atomic)
        XCTAssertThrowsError(try store.select(owner: "unrelated"))
        try store.erase()
        XCTAssertEqual(try area.read().retired, [id, another])
        XCTAssertFalse(try area.read().retired.contains(unrelated))
        XCTAssertNotEqual(try store.select(owner: "next"), another)
    }

    @MainActor func testChangedButDecodableBackupCannotAddAnUnrelatedStore() throws {
        let area = try Area()
        defer { area.finish() }
        let store = area.stores()
        let original = try store.select(owner: "first")
        XCTAssertEqual(try area.stores().select(owner: "first"), original)
        let other = UUID()
        var copy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: area.index)) as? [String: Any])
        copy["identifiers"] = [original.uuidString, other.uuidString]
        try JSONSerialization.data(withJSONObject: copy).write(to: area.index, options: .atomic)
        XCTAssertThrowsError(try store.select(owner: "first"))
        try store.erase()
        XCTAssertEqual(try area.read().retired, [original])
        XCTAssertNotEqual(try store.select(owner: "first"), original)
    }

    @MainActor func testNoGuessingWhenAnOldRecordHasNoRecoverableIdentifier() throws {
        let area = try Area()
        defer { area.finish() }
        let corrupt = Data([7, 1, 3])
        try corrupt.write(to: area.primary)
        let (bus, _) = area.app()
        bus.discardOwner()
        XCTAssertThrowsError(try bus.eraseOwnerData())
        XCTAssertEqual(try Data(contentsOf: area.pending), corrupt)
        XCTAssertThrowsError(try area.stores().select(owner: nil))
        XCTAssertTrue(area.attempted.isEmpty)

        // A full browser identifier can still be retired without ever
        // interpreting a damaged owner field as an anonymous profile.
        let previous = UUID()
        let active: [String: Any] = ["owner": 5, "id": previous.uuidString]
        let record: [String: Any] = ["active": active, "retired": [String]()]
        try JSONSerialization.data(withJSONObject: record).write(to: area.pending, options: .atomic)
        try bus.eraseOwnerData()
        XCTAssertNil(try area.read().active)
        XCTAssertEqual(try area.read().retired, [previous])
        XCTAssertNotEqual(try area.stores().select(owner: nil), previous)
    }

    @MainActor func testOwnerSiteClearRequiresCurrentReviewAndResumesAfterInterruptedSave() throws {
        let area = try Area()
        defer { area.finish() }
        let (bus, browser) = area.app()
        let id = try browser.stores.select(owner: "first")
        bus.link.vaultAccess = .ready
        bus.link.owner = "first"
        bus.link.status = .ready
        var state = RoomConditions()
        state.foreground = true
        state.authorized = true
        state.modal = true
        state.owner = "first"
        bus.update(state)
        let session = UUID()
        let canceled = try XCTUnwrap(browser.reviewSiteClear(session: session))
        browser.cancelSiteClear(canceled)
        XCTAssertThrowsError(try browser.forgetSites(canceled, session: session))
        let prior = try XCTUnwrap(browser.reviewSiteClear(session: session))
        XCTAssertThrowsError(try browser.forgetSites(prior, session: UUID()))
        XCTAssertThrowsError(try browser.forgetSites(prior, session: session))
        let switched = try XCTUnwrap(browser.reviewSiteClear(session: session))
        bus.link.owner = "second"
        bus.link.owner = "first"
        XCTAssertThrowsError(try browser.forgetSites(switched, session: session))
        XCTAssertEqual(try area.read().active?.id, id)

        let approved = try XCTUnwrap(browser.reviewSiteClear(session: session))
        area.failWrite = "Profiles.json"
        XCTAssertThrowsError(try browser.forgetSites(approved, session: session))
        XCTAssertThrowsError(try browser.stores.select(owner: "first"))
        XCTAssertEqual(try area.read(area.pending).active?.id, id)
        area.failWrite = nil
        let (newBus, newBrowser) = area.app()
        newBus.link = bus.link
        newBus.update(state)
        XCTAssertNil(try area.read().active)
        XCTAssertEqual(try area.read().retired, [id])
        let next = try newBrowser.stores.select(owner: "first")
        XCTAssertNotEqual(next, id)
        let clear = try XCTUnwrap(newBrowser.reviewSiteClear(session: session))
        try newBrowser.forgetSites(clear, session: session)
        XCTAssertNil(try area.read().active)
        XCTAssertEqual(try area.read().retired, [id, next])
        XCTAssertThrowsError(try newBrowser.forgetSites(clear, session: session))
    }

    @MainActor func testWebKitFailureRetriesAndLateCompletionKeepsTheNewOwner() async throws {
        let area = try Area()
        defer { area.finish() }
        var first: BrowserStores? = area.stores()
        let previous = try XCTUnwrap(first).select(owner: "first")
        try XCTUnwrap(first).erase()
        try await waitFor { area.attempted == [previous] }
        XCTAssertEqual(try area.read().retired, [previous])
        first?.detach()
        first = nil

        var waiting: CheckedContinuation<Void, Never>?
        area.remove = { id in
            XCTAssertEqual(id, previous)
            await withCheckedContinuation { waiting = $0 }
        }
        defer { waiting?.resume() }
        let restarted = area.stores()
        restarted.resumeCleanup()
        try await waitFor { waiting != nil }
        let next = try restarted.select(owner: "second")
        XCTAssertNotEqual(next, previous)
        XCTAssertEqual(try area.read().retired, [previous])
        let task = try XCTUnwrap(waiting)
        waiting = nil
        task.resume()
        try await waitFor { try area.read().retired.isEmpty }
        XCTAssertEqual(try area.read().active?.id, next)
        XCTAssertEqual(try restarted.select(owner: "second"), next)
        XCTAssertEqual(area.attempted, [previous, previous])
    }
}
#endif
