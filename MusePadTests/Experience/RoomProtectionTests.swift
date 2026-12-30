#if os(iOS) && DEBUG
import Foundation
import XCTest
@testable import MusePad

/// No application controller, registration, Keychain item or device-owner
/// prompt. The normal verifier and settings actions use only these bytes.
@MainActor private final class MemoryRoomProtection: RoomProtectionStore {
    enum Failure: Error { case unavailable }

    var bytes: Data?
    var unreadable = false
    var rejectWrite: Int?
    var rejectErase = false
    private(set) var writes = 0
    private(set) var erasures = 0
    var beforeWrite: (() -> Void)?
    var beforeErase: (() -> Void)?

    func read() throws -> Data? {
        if unreadable { throw Failure.unavailable }
        return bytes
    }

    func write(_ data: Data) throws {
        writes += 1
        let callback = beforeWrite
        beforeWrite = nil
        callback?()
        if rejectWrite == writes { throw Failure.unavailable }
        bytes = data
    }

    func erase() throws {
        erasures += 1
        let callback = beforeErase
        beforeErase = nil
        callback?()
        if rejectErase { throw Failure.unavailable }
        bytes = nil
    }
}

final class RoomProtectionTests: XCTestCase {
    private let first = String(repeating: "3", count: 4)
    private let second = String(repeating: "7", count: 8)
    private let now = Date(timeIntervalSinceReferenceDate: 500_000)

    @MainActor private func mount(_ store: MemoryRoomProtection) -> RoomProtection {
        let protection = RoomProtection(preview: ())
        protection.installIsolatedStore(store)
        return protection
    }

    @MainActor private func settings(_ store: MemoryRoomProtection) -> RoomController {
        let room = RoomController(preview: .day)
        room.protection.installIsolatedStore(store)
        room.bus.passcodeSet = room.protection.configured
        room.bus.link.owner = "fixture-owner"
        room.bus.link.status = .ready
        room.foreground = true
        room.overlay = .settings
        return room
    }

    @MainActor private func proposal(_ action: RoomPasscodeEdit.Action, _ room: RoomController) throws -> RoomPasscodeEdit {
        try XCTUnwrap(RoomPasscodeEdit(action, shown: RoomPasscodeAccess(room), in: room))
    }

    @MainActor private func expectRefusal(_ edit: RoomPasscodeEdit, _ room: RoomController,
                                          file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await edit.commit(in: room)
            XCTFail("An unconfirmed or stale edit completed", file: file, line: line)
        } catch { }
    }

    @MainActor func testCorrectAnswerNeedsBothAttemptWritesAndBackoffSurvivesReopening() async throws {
        let store = MemoryRoomProtection()
        let protection = mount(store)
        try await protection.set(first) { true }
        let initial = try XCTUnwrap(store.bytes)
        store.rejectWrite = store.writes + 1
        let reservation = await protection.verify(first, now: now)
        XCTAssertEqual(reservation, .unavailable)
        XCTAssertTrue(store.bytes == initial)

        for _ in 0..<4 {
            let result = await protection.verify(second, now: now)
            XCTAssertEqual(result, .denied)
        }

        // A correct fifth answer cannot unlock if removing its reservation fails.
        store.rejectWrite = store.writes + 2
        let reset = await protection.verify(first, now: now)
        XCTAssertEqual(reset, .unavailable)
        XCTAssertEqual(protection.remaining(at: now), 30)
        let reopened = mount(store)
        let attempts = store.writes
        let early = await reopened.verify(first, now: now.addingTimeInterval(29.5))
        XCTAssertEqual(early, .wait(1))
        XCTAssertEqual(store.writes, attempts)
        let extended = await reopened.verify(second, now: now.addingTimeInterval(30))
        XCTAssertEqual(extended, .wait(60))
        let allowed = await mount(store).verify(first, now: now.addingTimeInterval(90))
        XCTAssertEqual(allowed, .allowed)
        let restarted = await mount(store).verify(second, now: now.addingTimeInterval(90))
        XCTAssertEqual(restarted, .denied)
    }

    @MainActor func testUnreadableOrDamagedRecordsRemainProtectedUntilReadableAgain() async throws {
        let store = MemoryRoomProtection()
        let protection = mount(store)
        try await protection.set(first) { true }
        let saved = try XCTUnwrap(store.bytes)
        store.unreadable = true
        protection.reload()
        XCTAssertTrue(protection.configured)
        let unavailable = await protection.verify(first, now: now)
        XCTAssertEqual(unavailable, .unavailable)
        let reopened = settings(store)
        XCTAssertTrue(reopened.bus.passcodeSet)
        XCTAssertFalse(reopened.settingsAllowed)
        XCTAssertNotNil(reopened.unlockTarget)
        XCTAssertNil(RoomPasscodeAccess(reopened))
        reopened.overlay = nil
        store.unreadable = false

        // A readable verifier with a broken retry counter is not a fresh setup.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        object["delay"] = ["failures": -1]
        let invalid = try JSONSerialization.data(withJSONObject: object)
        for malformed in [Data(), invalid] {
            store.bytes = malformed
            let blocked = mount(store)
            XCTAssertTrue(blocked.configured)
            let result = await blocked.verify(first, now: now)
            XCTAssertEqual(result, .unavailable)
        }
        XCTAssertEqual(store.writes, 1)
        store.bytes = saved
        protection.reload()
        let restored = await protection.verify(first, now: now)
        XCTAssertEqual(restored, .allowed)
    }

    @MainActor func testFailedEditsPreserveExistingProtectionAndOwnerCanTryAgain() async throws {
        let store = MemoryRoomProtection()
        let room = settings(store)
        defer { room.overlay = nil }
        store.rejectWrite = 1
        let initial = try proposal(.save(first), room)
        await expectRefusal(initial, room)
        XCTAssertFalse(room.unlocked)
        XCTAssertFalse(room.bus.passcodeSet)
        XCTAssertNil(store.bytes)
        try await proposal(.save(first), room).commit(in: room)
        XCTAssertTrue(room.unlocked)
        XCTAssertTrue(room.bus.passcodeSet)

        let baseline = try XCTUnwrap(store.bytes)
        store.rejectWrite = store.writes + 1
        let replace = try proposal(.save(second), room)
        await expectRefusal(replace, room)
        await expectRefusal(replace, room)
        store.rejectErase = true
        let remove = try proposal(.remove, room)
        await expectRefusal(remove, room)
        XCTAssertTrue(room.bus.passcodeSet)
        XCTAssertTrue(room.protection.configured)
        XCTAssertTrue(store.bytes == baseline)
        let original = await mount(store).verify(first, now: now)
        XCTAssertEqual(original, .allowed)

        store.rejectErase = false
        let oldConfirmation = try proposal(.remove, room)
        try await proposal(.save(second), room).commit(in: room)
        await expectRefusal(oldConfirmation, room)
        XCTAssertEqual(store.erasures, 1)
        let replaced = await mount(store).verify(second, now: now)
        XCTAssertEqual(replaced, .allowed)
        try await proposal(.remove, room).commit(in: room)
        XCTAssertFalse(room.unlocked)
        XCTAssertFalse(room.bus.passcodeSet)
        XCTAssertFalse(mount(store).configured)
        XCTAssertEqual(store.erasures, 2)
    }

    @MainActor func testSaveAndRemovalCannotUseAFormerOwnerScreenPolicyOrPhone() async throws {
        enum Interruption: CaseIterable { case owner, screen, policy, phone, presence, lock }
        let store = MemoryRoomProtection()
        try await mount(store).set(first) { true }
        let room = settings(store)
        defer { room.overlay = nil }
        let bus = room.bus
        bus.trustedDevicePresent = true

        for interruption in Interruption.allCases {
            let shown = try XCTUnwrap(RoomPasscodeAccess(room))
            let save = try proposal(.save(second), room)
            let erase = try proposal(.remove, room)
            switch interruption {
            case .owner: bus.link.owner = "other-fixture"
            case .screen: room.overlay = nil; room.overlay = .settings
            case .policy: bus.passcodeSet = false; bus.passcodeSet = true
            case .phone: bus.trustedDevicePresent = false; bus.trustedDevicePresent = true
            case .presence: bus.presenceAllowed = false; bus.presenceAllowed = true
            case .lock: room.protection.cancel()
            }
            XCTAssertTrue(room.settingsAllowed)
            XCTAssertNil(RoomPasscodeEdit(.remove, shown: shown, in: room))
            await expectRefusal(save, room)
            await expectRefusal(erase, room)
            XCTAssertTrue(bus.passcodeSet)
            XCTAssertFalse(room.unlocked)
        }
        let originalOwner = bus.link.owner
        let former = try proposal(.save(second), room)
        bus.link.owner = "temporary-fixture"
        bus.link.owner = originalOwner
        await expectRefusal(former, room)
        let unavailable = try proposal(.remove, room)
        bus.link.vaultAccess = .locked
        bus.link.vaultAccess = .ready
        await expectRefusal(unavailable, room)
        XCTAssertEqual(store.writes, 1)
        XCTAssertEqual(store.erasures, 0)
        try await proposal(.save(second), room).commit(in: room)
        XCTAssertFalse(room.unlocked)
        bus.trustedDevicePresent = false
        XCTAssertFalse(room.settingsAllowed)
        let result = await mount(store).verify(second, now: now)
        XCTAssertEqual(result, .allowed)
    }

    @MainActor func testPhoneAuthorityIsCheckedAgainAfterComputingAnEdit() async throws {
        let store = MemoryRoomProtection()
        try await mount(store).set(first) { true }
        let room = settings(store)
        defer { room.overlay = nil }
        room.bus.trustedDevicePresent = true
        let shown = try XCTUnwrap(RoomPasscodeAccess(room))
        var observations = 0
        do {
            // Invalidate precisely at the post-comparison checkpoint. This
            // does not rely on a sleep or the speed of the test device.
            try await room.protection.set(second) {
                observations += 1
                if observations == 2 {
                    room.bus.trustedDevicePresent = false
                    room.bus.trustedDevicePresent = true
                }
                return RoomPasscodeAccess(room) == shown
            }
            XCTFail("Disconnected phone proof survived the asynchronous operation")
        } catch { }
        XCTAssertEqual(observations, 2)
        XCTAssertEqual(store.writes, 1)
        XCTAssertFalse(room.unlocked)
        let result = await mount(store).verify(first, now: now)
        XCTAssertEqual(result, .allowed)

        // A local owner who entered the passcode does not depend on a phone.
        room.bus.trustedDevicePresent = false
        let target = try XCTUnwrap(room.unlockTarget)
        let local = await room.protection.verify(first, now: now)
        XCTAssertEqual(local, .allowed)
        XCTAssertTrue(room.acceptUnlock(target))
        let change = try proposal(.save(second), room)
        room.bus.trustedDevicePresent = true
        room.bus.trustedDevicePresent = false
        try await change.commit(in: room)
        XCTAssertTrue(room.unlocked)
        XCTAssertTrue(room.settingsAllowed)
    }

    @MainActor func testStorageCompletionNeverUnlocksAReopenedSheetAndFailedEraseStaysLocked() async throws {
        let store = MemoryRoomProtection()
        let room = settings(store)
        defer { room.overlay = nil }
        let original = try proposal(.save(first), room)
        store.beforeWrite = {
            room.overlay = nil
            room.overlay = .settings
        }
        await expectRefusal(original, room)
        XCTAssertTrue(room.bus.passcodeSet)
        XCTAssertTrue(room.protection.configured)
        XCTAssertFalse(room.unlocked)
        XCTAssertFalse(room.settingsAllowed)

        room.bus.trustedDevicePresent = true
        let removal = try proposal(.remove, room)
        store.rejectErase = true
        store.beforeErase = { room.bus.trustedDevicePresent = false }
        await expectRefusal(removal, room)
        XCTAssertFalse(room.unlocked)
        XCTAssertFalse(room.settingsAllowed)
        XCTAssertTrue(room.bus.passcodeSet)
        let valid = await mount(store).verify(first, now: now)
        XCTAssertEqual(valid, .allowed)
    }

    @MainActor func testCancelledComparisonAndLateSuccessCannotUnlockAReopenedSheet() async throws {
        let store = MemoryRoomProtection()
        try await mount(store).set(first) { true }
        let room = settings(store)
        defer { room.overlay = nil }
        let target = try XCTUnwrap(room.unlockTarget)
        store.beforeWrite = { room.protection.cancel() }
        let cancelled = await room.protection.verify(first, now: now)
        XCTAssertEqual(cancelled, .unavailable)
        XCTAssertFalse(room.unlocked)
        store.beforeWrite = { store.beforeWrite = { room.protection.cancel() } }
        let cancelledReset = await room.protection.verify(first, now: now)
        XCTAssertEqual(cancelledReset, .unavailable)
        XCTAssertFalse(room.unlocked)

        store.beforeWrite = {
            room.overlay = nil
            room.overlay = .settings
        }
        let late = await room.protection.verify(first, now: now)
        XCTAssertEqual(late, .allowed)
        XCTAssertFalse(room.acceptUnlock(target))
        XCTAssertFalse(room.unlocked)
        let fresh = try XCTUnwrap(room.unlockTarget)
        let current = await room.protection.verify(first, now: now)
        XCTAssertEqual(current, .allowed)
        XCTAssertTrue(room.acceptUnlock(fresh))
        XCTAssertTrue(room.settingsAllowed)
    }
}
#endif
