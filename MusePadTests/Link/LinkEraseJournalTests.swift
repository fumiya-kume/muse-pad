import Foundation
import XCTest
@testable import MusePad

/// The two markers, registration and files fail independently. Rebuilding
/// the journal simulates a cold launch without preserving process memory.
@MainActor private final class EraseFixture {
    enum Operation: Hashable {
        case readFile, readBackup, markFile, markBackup, eraseRegistration, eraseOwner,
             finish, clearFile, clearBackup
    }

    var unavailable = Set<Operation>()
    var log = [Operation]()
    var file: LinkReset?
    var backup: Data?
    var device = LinkIdentity()
    var credential = true
    var repair = false
    var files = Set(["destinations.json", "avatar.jpg", "idle-night.mov", "wake-pause"])
    var loads = 0
    var discards = 0
    var removeFiles: (() throws -> Void)?
    var eraseModules: (() throws -> Void)?
    var renewedIdentity: (() throws -> LinkIdentity)?
    var moduleAttempts = 0

    private func perform(_ action: Operation) throws {
        log.append(action)
        if unavailable.contains(action) { throw LinkFailure.storage }
    }

    func boot() -> LinkEraseJournal {
        LinkEraseJournal(.init(
            readFile: {
                try self.perform(.readFile)
                return self.file
            },
            markFile: { action in
                try self.perform(.markFile)
                self.file = action
            },
            clearFile: {
                try self.perform(.clearFile)
                self.file = nil
            },
            readBackup: {
                try self.perform(.readBackup)
                guard let bytes = self.backup else { return nil }
                return try LinkRemovalRecord.decode(bytes, installation: self.device.installation)
            },
            markBackup: { action, id in
                try self.perform(.markBackup)
                self.backup = try LinkRemovalRecord.encode(action, installation: id)
            },
            clearBackup: {
                try self.perform(.clearBackup)
                self.backup = nil
            },
            eraseRegistration: {
                try self.perform(.eraseRegistration)
                self.credential = false
                self.repair = false
            },
            eraseOwner: {
                try self.perform(.eraseOwner)
                try self.removeFiles?()
                self.files.removeAll()
            },
            eraseOwnerData: {
                self.moduleAttempts += 1
                try self.eraseModules?()
            },
            finish: { action in
                try self.perform(.finish)
                if let renew = self.renewedIdentity { self.device = try renew() }
                self.repair = action == .revoked
                return self.device
            }))
    }

    func read(_ journal: LinkEraseJournal) throws -> Bool? {
        try journal.registration { loads += 1; return credential }
    }

    @discardableResult func complete(_ journal: LinkEraseJournal) throws -> LinkIdentity {
        try journal.complete { discards += 1 }
    }
}

final class LinkEraseJournalTests: XCTestCase {
    @MainActor func testOnlyAnExplicitServiceRemovalStartsCleanupWhenTheControlStreamFails() async throws {
        for removed in [false, true] {
            let peer = LinkTestService()
            let control = LinkControl(commands: [:])
            let store = EraseFixture()
            let journal = store.boot()
            store.unavailable = [.markFile, .eraseRegistration]
            control.onRemoval = {
                journal.confirmRemote(repair: false, installation: store.device.installation)
                do { try store.complete(journal); XCTFail("The credential store is unavailable") }
                catch { XCTAssertEqual(error as? LinkFailure, .storage) }
            }
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 4 else { return }
                if removed {
                    let event = try LinkRecords.encode(["event": "link.unpaired"])
                    try peer.send(request.stream, status: 200, body: event, end: true)
                } else {
                    try peer.send(request.stream, status: 502, end: true)
                }
            }
            do { try await control.run(peer.mux, node: "synthetic"); XCTFail() }
            catch { XCTAssertEqual(error as? LinkFailure, removed ? .revoked : .http(502, nil)) }
            XCTAssertEqual(store.discards, removed ? 1 : 0)
            XCTAssertEqual(store.files.isEmpty, removed)
            XCTAssertEqual(try store.read(store.boot()), removed ? nil : true)
            XCTAssertEqual(store.loads, removed ? 0 : 1)
            peer.mux.close()
        }
    }

    @MainActor func testFailedMarkerWritesDoNotPreventConfirmedRemovalWhenDeletionSucceeds() async throws {
        let store = EraseFixture()
        let journal = store.boot()
        store.unavailable = [.markFile, .markBackup]
        journal.confirmRemote(repair: false, installation: store.device.installation)
        try store.complete(journal)
        XCTAssertEqual(store.discards, 1)
        XCTAssertNil(journal.pending)
        XCTAssertFalse(store.credential)
        XCTAssertTrue(store.files.isEmpty)
        XCTAssertEqual(try store.read(store.boot()), false)
    }

    @MainActor func testMissingDiskMarkerAndFailedCredentialDeleteBlockEvenAfterRelaunch() async throws {
        for repair in [false, true] {
            let store = EraseFixture()
            let first = store.boot()
            store.unavailable = [.markFile, .eraseRegistration]
            first.confirmRemote(repair: repair, installation: store.device.installation)
            XCTAssertNil(try store.read(first))
            XCTAssertTrue(store.log.isEmpty)
            XCTAssertThrowsError(try store.complete(first))
            XCTAssertEqual(store.log, [.markFile, .markBackup, .eraseRegistration, .eraseOwner])
            XCTAssertTrue(store.credential)
            XCTAssertTrue(store.files.isEmpty)
            XCTAssertNil(store.file)
            XCTAssertNotNil(store.backup)
            XCTAssertNil(try store.read(first))
            let restored = store.boot()
            XCTAssertNil(try store.read(restored))
            XCTAssertEqual(restored.pending, repair ? .revoked : .remove)
            XCTAssertThrowsError(try store.complete(restored))
            XCTAssertEqual(store.loads, 0)
            store.unavailable.remove(.eraseRegistration)
            try store.complete(restored)
            XCTAssertNil(restored.pending)
            XCTAssertNil(store.backup)
            XCTAssertFalse(store.credential)
            XCTAssertEqual(store.repair, repair)
            XCTAssertEqual(try store.read(store.boot()), false)
        }
    }

    @MainActor func testADeletedCredentialCannotOpenAnEmptyRoomOverUnclearedPrivateFiles() async throws {
        let store = EraseFixture()
        let first = store.boot()
        let original = store.files
        store.unavailable = [.markFile, .eraseOwner]
        first.confirmRemote(repair: false, installation: store.device.installation)
        XCTAssertThrowsError(try store.complete(first))
        XCTAssertFalse(store.credential)
        XCTAssertEqual(store.files, original)
        let restored = store.boot()
        XCTAssertNil(try store.read(restored))
        XCTAssertThrowsError(try restored.commitLocal(.recover))
        XCTAssertEqual(store.loads, 0)
        store.unavailable.removeAll()
        try store.complete(restored)
        XCTAssertTrue(store.files.isEmpty)
        XCTAssertNil(store.backup)
        XCTAssertEqual(try store.read(restored), false)
    }

    @MainActor func testNoWritableStoreStillBlocksRestoreAndSubstitutionInThisProcess() async throws {
        let store = EraseFixture()
        let journal = store.boot()
        store.unavailable = [.markFile, .markBackup, .eraseRegistration, .eraseOwner]
        journal.confirmRemote(repair: true, installation: store.device.installation)
        for _ in 0..<3 {
            XCTAssertThrowsError(try store.complete(journal))
            XCTAssertNil(try store.read(journal))
            XCTAssertThrowsError(try journal.commitLocal(.remove))
            journal.confirmRemote(repair: false, installation: UUID())
            XCTAssertEqual(journal.pending, .revoked)
        }
        XCTAssertNil(store.file)
        XCTAssertNil(store.backup)
        XCTAssertTrue(store.credential)
        XCTAssertEqual(store.discards, 1)
        XCTAssertEqual(store.loads, 0)
        store.unavailable.removeAll()
        try store.complete(journal)
        XCTAssertTrue(store.repair)
        XCTAssertTrue(store.files.isEmpty)
        XCTAssertFalse(store.credential)
        XCTAssertEqual(store.discards, 1)
    }

    @MainActor func testSpaceRecoveredDuringCleanupIsUsedToProtectNextLaunch() async throws {
        let store = EraseFixture()
        let first = store.boot()
        store.unavailable = [.markFile, .markBackup, .eraseRegistration]
        store.removeFiles = { [weak store] in _ = store?.unavailable.remove(.markFile) }
        first.confirmRemote(repair: true, installation: store.device.installation)
        XCTAssertThrowsError(try store.complete(first))
        XCTAssertEqual(store.file, .revoked)
        XCTAssertTrue(store.credential)
        let restored = store.boot()
        XCTAssertNil(try store.read(restored))
        store.unavailable.removeAll()
        try store.complete(restored)
        XCTAssertNil(store.file)
        XCTAssertTrue(store.repair)
        XCTAssertFalse(store.credential)
    }

    @MainActor func testFinishAndMarkerRemovalAreResumableAndCannotOpenTheOldRegistration() async throws {
        for step in [EraseFixture.Operation.finish, .clearFile, .clearBackup] {
            let store = EraseFixture()
            let first = store.boot()
            store.unavailable = [step]
            if step == .clearBackup { store.unavailable.insert(.markFile) }
            first.confirmRemote(repair: true, installation: store.device.installation)
            XCTAssertThrowsError(try store.complete(first))
            XCTAssertTrue(store.files.isEmpty)
            XCTAssertFalse(store.credential)
            XCTAssertNil(try store.read(first))
            let restored = store.boot()
            XCTAssertNil(try store.read(restored))
            store.unavailable.removeAll()
            try store.complete(restored)
            XCTAssertTrue(store.repair)
            XCTAssertNil(store.file)
            XCTAssertNil(store.backup)
            XCTAssertEqual(store.loads, 0)
            XCTAssertEqual(try store.read(store.boot()), false)
        }
    }

    @MainActor func testUnreadableMarkersAndRegistrationDoNotPermitDeletion() async throws {
        for step in [EraseFixture.Operation.readFile, .readBackup] {
            let store = EraseFixture()
            let journal = store.boot()
            let files = store.files
            store.unavailable = [step]
            XCTAssertThrowsError(try store.read(journal))
            XCTAssertNil(journal.pending)
            XCTAssertThrowsError(try store.complete(journal))
            store.unavailable.removeAll()
            XCTAssertThrowsError(try journal.registration { () throws -> Bool in throw LinkFailure.locked })
            XCTAssertNil(journal.pending)
            XCTAssertThrowsError(try store.complete(journal))
            XCTAssertEqual(store.files, files)
            XCTAssertEqual(store.discards, 0)
            XCTAssertTrue(store.credential)
            XCTAssertEqual(try store.read(journal), true)
        }
    }

    @MainActor func testAStaleOrMalformedBackupCannotEraseADifferentInstallation() async throws {
        let store = EraseFixture()
        let stale = try LinkRemovalRecord.encode(.remove, installation: UUID())
        let id = store.device.installation
        XCTAssertThrowsError(try LinkRemovalRecord.encode(.recover, installation: id))
        let malformed = try JSONSerialization.data(withJSONObject: [
            "installation": id.uuidString, "version": 1, "action": Int(LinkReset.recover.rawValue)
        ])
        for bytes in [stale, Data(), Data([1]), malformed] {
            store.backup = bytes
            let journal = store.boot()
            XCTAssertThrowsError(try store.read(journal))
            XCTAssertThrowsError(try store.complete(journal))
            XCTAssertNil(journal.pending)
            XCTAssertEqual(store.loads + store.discards, 0)
            XCTAssertTrue(store.credential)
            XCTAssertFalse(store.files.isEmpty)
        }
    }

    @MainActor func testCancelledLocalReviewAndFailedLocalCommitLeaveTheRegistrationUntouched() async throws {
        let store = EraseFixture()
        let journal = store.boot()
        let gate = LinkRegistrationGate()
        let account = LinkRegistrationGate.Binding.linked(store.device.installation, owner: "owner",
                                                           sdk: UUID().uuidString)
        for cancelled in [true, false] {
            let decision = try await gate.review(.remove, current: { account }) { true }
            if cancelled { gate.cancel(decision) }
            XCTAssertThrowsError(try gate.consume(decision, for: .remove, approved: cancelled, current: { account }))
            XCTAssertNil(journal.pending)
        }
        XCTAssertTrue(store.log.isEmpty)
        let approved = try await gate.review(.remove, current: { account }) { true }
        XCTAssertEqual(try gate.consume(approved, for: .remove, approved: true, current: { account }), .removeAccount)
        store.unavailable = [.markFile]
        XCTAssertThrowsError(try journal.commitLocal(.remove))
        XCTAssertThrowsError(try journal.commitLocal(.revoked))
        XCTAssertThrowsError(try store.complete(journal))
        XCTAssertEqual(store.log, [.markFile])
        XCTAssertEqual(try store.read(journal), true)
        XCTAssertFalse(store.files.isEmpty)
        XCTAssertEqual(store.discards, 0)
    }

    @MainActor func testCommittedLocalRemovalRestartsWithoutAllowingReentrantAccess() async throws {
        for action in [LinkReset.remove, .recover] {
            let store = EraseFixture()
            let prior = store.boot()
            try prior.commitLocal(action)
            XCTAssertEqual(store.file, action)
            let restored = store.boot()
            XCTAssertNil(try store.read(restored))
            var checkedReentry = false
            let result = try restored.complete {
                checkedReentry = true
                do {
                    _ = try store.read(restored)
                    XCTFail("A registration read reentered cleanup")
                } catch { XCTAssertEqual(error as? LinkFailure, .busy) }
                do {
                    try restored.commitLocal(.remove)
                    XCTFail("A nested removal replaced the active decision")
                } catch { XCTAssertEqual(error as? LinkFailure, .refused) }
                do {
                    try store.complete(restored)
                    XCTFail("Cleanup ran recursively")
                } catch { XCTAssertEqual(error as? LinkFailure, .refused) }
            }
            XCTAssertTrue(checkedReentry)
            XCTAssertEqual(store.loads, 0)
            XCTAssertEqual(store.discards, 0)
            XCTAssertEqual(result, store.device)
            XCTAssertNil(store.file)
            XCTAssertTrue(store.files.isEmpty)
            XCTAssertFalse(store.repair)
            XCTAssertFalse(store.credential)
        }
    }

    @MainActor func testIndependentModulesAreRetriedEvenWhenTheVaultAndOwnerFolderFail() async throws {
        let store = EraseFixture()
        let first = store.boot()
        store.unavailable = [.eraseRegistration, .eraseOwner]
        store.eraseModules = { throw LinkFailure.storage }
        XCTAssertThrowsError(try store.complete(first))
        XCTAssertEqual(store.moduleAttempts, 0)
        try first.commitLocal(.remove)
        XCTAssertThrowsError(try store.complete(first))
        XCTAssertEqual(store.moduleAttempts, 1)
        XCTAssertTrue(store.credential)
        XCTAssertFalse(store.files.isEmpty)
        store.unavailable = []
        XCTAssertThrowsError(try store.complete(first))
        XCTAssertEqual(store.moduleAttempts, 2)
        XCTAssertFalse(store.credential)
        XCTAssertTrue(store.files.isEmpty)
        XCTAssertFalse(store.log.contains(.finish))
        XCTAssertNil(try store.read(first))
        XCTAssertEqual(store.discards, 1)
        let resumed = store.boot()
        XCTAssertNil(try store.read(resumed))
        XCTAssertThrowsError(try store.complete(resumed))
        XCTAssertEqual(store.file, .remove)
        XCTAssertEqual(store.moduleAttempts, 3)
        XCTAssertEqual(store.loads, 0)
        store.eraseModules = {}
        try store.complete(resumed)
        XCTAssertEqual(store.moduleAttempts, 4)
        XCTAssertEqual(store.discards, 2)
        XCTAssertNil(store.file)
        XCTAssertEqual(try store.read(store.boot()), false)
    }

    #if os(iOS)
    @MainActor func testEveryRegisteredAreaRunsEvenAfterFailureOrMissingRegistration() async throws {
        typealias Area = RoomBus.OwnerDataArea
        for unavailable in Area.allCases {
            let store = EraseFixture()
            let bus = RoomBus()
            var resets = 0
            var calls = [Area: Int]()
            var failing = true
            bus.onReset { resets += 1 }
            for area in Area.allCases where area != unavailable {
                bus.onOwnerErase(area) {
                    XCTAssertEqual(resets, 1)
                    calls[area, default: 0] += 1
                    if failing { throw LinkFailure.storage }
                }
            }
            store.eraseModules = { try bus.eraseOwnerData() }
            let journal = store.boot()
            journal.confirmRemote(repair: true, installation: store.device.installation)
            XCTAssertThrowsError(try journal.complete { bus.discardOwner() })
            XCTAssertEqual(calls.count, Area.allCases.count - 1)
            XCTAssertTrue(calls.values.allSatisfy { $0 == 1 })
            failing = false
            // A missing module cannot silently acknowledge the deletion.
            XCTAssertThrowsError(try journal.complete { bus.discardOwner() })
            XCTAssertTrue(calls.values.allSatisfy { $0 == 2 })
            bus.onOwnerErase(unavailable) {
                calls[unavailable, default: 0] += 1
                if calls[unavailable] == 1 { throw LinkFailure.storage }
            }
            XCTAssertThrowsError(try journal.complete { bus.discardOwner() })
            XCTAssertNil(try store.read(journal))
            XCTAssertEqual(store.file, .revoked)
            XCTAssertFalse(store.repair)
            _ = try journal.complete { bus.discardOwner() }
            XCTAssertEqual(resets, 1)
            for area in Area.allCases {
                XCTAssertEqual(calls[area], area == unavailable ? 2 : 4)
            }
            XCTAssertNil(store.file)
            XCTAssertTrue(store.repair)
        }
    }

    @MainActor func testOnlyCompletedRemovalCanReplaceDamagedInstallationAfterRelaunch() async throws {
        for action in [LinkReset.remove, .revoked, .recover] {
            let store = EraseFixture()
            let original = store.device
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("identity")
            try JSONEncoder().encode(original).write(to: file)
            XCTAssertEqual(try LinkVault.identity(at: file, afterRemoval: true), original)
            let first = store.boot()
            if action == .revoked {
                store.unavailable = [.eraseRegistration]
                first.confirmRemote(repair: true, installation: original.installation)
                XCTAssertThrowsError(try store.complete(first))
                store.unavailable = []
            } else {
                try first.commitLocal(action)
            }
            XCTAssertEqual(store.file, action)
            let damage = Data([0x7B])
            try damage.write(to: file)
            XCTAssertThrowsError(try LinkVault.identity(at: file)) {
                XCTAssertTrue($0 is LinkVaultIssue)
            }
            store.renewedIdentity = { try LinkVault.identity(at: file, afterRemoval: true) }
            store.eraseModules = { throw LinkFailure.storage }
            let restarted = store.boot()
            XCTAssertNil(try store.read(restarted))
            XCTAssertThrowsError(try store.complete(restarted))
            XCTAssertEqual(try Data(contentsOf: file), damage)
            XCTAssertEqual(store.file, action)
            store.eraseModules = {}
            let renewed = try store.complete(restarted)
            XCTAssertNotEqual(renewed.installation, original.installation)
            XCTAssertEqual(try LinkVault.identity(at: file), renewed)
            XCTAssertTrue(store.files.isEmpty)
            XCTAssertFalse(store.credential)
            XCTAssertNil(store.file)
            XCTAssertEqual(store.repair, action == .revoked)
            let token = "mgst_" + LinkWire.url64(LinkWire.randomBytes(32))
            let stale = try JSONEncoder().encode(LinkVault.Entry(installation: original.installation, sdk: token))
            XCTAssertThrowsError(try LinkVault.checkedEntry(stale, for: renewed))
            let binding = LinkRegistrationGate.Binding.local(renewed.installation, sdk: nil, renew: store.repair)
            XCTAssertEqual(try LinkRegistrationGate.effect(.token(token), binding: binding),
                           action == .revoked ? .renew : .firstToken)
        }
    }

    @MainActor func testOnlyTheCurrentAuthorizedSettingsRetryCanContinueAConfirmedRemoval() async throws {
        let bus = RoomBus()
        let store = EraseFixture()
        let journal = store.boot()
        let first = UUID()
        let next = UUID()
        var retries = 0
        var ordinaryReads = 0
        bus.reconnect = { ordinaryReads += 1 }
        bus.finishRemoval = { [weak bus] ticket in
            guard let bus, journal.pending != nil else { XCTFail("No confirmed removal"); return }
            retries += 1
            do {
                try store.complete(journal)
                bus.link = RoomLinkState()
            } catch {
                bus.link.removalTicket = next
            }
        }
        let allowed = RoomConditions(foreground: true, modal: true, authorized: true)
        bus.update(allowed)
        bus.link.status = .unavailable
        bus.link.vaultAccess = .locked
        // A temporary read error has no removal ticket. Even a stale button
        // cannot convert it into a destructive operation.
        bus.retryRemoval(first)
        bus.reconnect()
        XCTAssertEqual(ordinaryReads, 1)
        XCTAssertEqual(retries, 0)
        XCTAssertTrue(store.log.isEmpty)
        XCTAssertTrue(store.credential)

        journal.confirmRemote(repair: false, installation: store.device.installation)
        store.unavailable = [.eraseOwner]
        XCTAssertThrowsError(try store.complete(journal))
        bus.link.removalTicket = first
        for disallowed in [RoomConditions(foreground: false, modal: true, authorized: true),
                           RoomConditions(foreground: true, modal: false, authorized: true),
                           RoomConditions(foreground: true, modal: true, authorized: false),
                           RoomConditions(foreground: true, modal: true, pendingDecision: true, authorized: true),
                           RoomConditions(foreground: true, modal: true, authorized: true, phoneBusy: true)] {
            bus.update(disallowed)
            XCTAssertFalse(bus.canRetryRemoval(first))
            bus.retryRemoval(first)
        }
        XCTAssertEqual(retries, 0)
        bus.update(allowed)
        XCTAssertTrue(bus.canRetryRemoval(first))
        bus.retryRemoval(first)
        XCTAssertEqual(retries, 1)
        XCTAssertFalse(bus.canRetryRemoval(first))
        store.unavailable.removeAll()
        bus.retryRemoval(first)
        XCTAssertEqual(retries, 1)
        XCTAssertFalse(store.files.isEmpty)
        bus.retryRemoval(next)
        bus.retryRemoval(next)
        XCTAssertEqual(retries, 2)
        XCTAssertNil(journal.pending)
        XCTAssertNil(bus.link.removalTicket)
        XCTAssertTrue(store.files.isEmpty)
        XCTAssertEqual(store.discards, 1)
        XCTAssertEqual(ordinaryReads, 1)
    }

    @MainActor func testRealOwnerDirectoryRemovalAfterInjectedFailureLeavesItsSibling() async throws {
        let store = EraseFixture()
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let owner = temp.appendingPathComponent("LinkOwner/synthetic", isDirectory: true)
        try FileManager.default.createDirectory(at: owner, withIntermediateDirectories: true)
        for name in store.files { try Data([1, 2]).write(to: owner.appendingPathComponent(name)) }
        let sibling = temp.appendingPathComponent("unrelated")
        try Data([5]).write(to: sibling)
        store.removeFiles = { try LinkOwnerStore.clear(in: temp) }
        store.unavailable = [.markFile, .eraseOwner]
        let first = store.boot()
        first.confirmRemote(repair: true, installation: store.device.installation)
        XCTAssertThrowsError(try store.complete(first))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: owner.path)), store.files)
        let resumed = store.boot()
        XCTAssertNil(try store.read(resumed))
        store.unavailable.removeAll()
        try store.complete(resumed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.appendingPathComponent("LinkOwner").path))
        try LinkOwnerStore.clear(in: temp)
        XCTAssertEqual(try Data(contentsOf: sibling), Data([5]))
    }
    #endif
}
