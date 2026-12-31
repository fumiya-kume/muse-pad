#if os(iOS)
import SwiftUI
import UserNotifications
import XCTest
@testable import MusePad

final class RoomReminderServiceTests: XCTestCase {
    @MainActor private final class Center: RoomReminderCenter {
        var status = RoomReminderAccess.alerts
        var requests = 0
        var reads = 0
        var foreign = Set(["other.feature"])
        var scheduled = [String: RoomReminder]()
        var removed = Set<String>()
        var holdAdd = false
        var holdRequest = false
        var fail = false
        var adding: CheckedContinuation<Void, Never>?
        var requesting: CheckedContinuation<Void, Never>?

        func connect(_ service: RoomReminders) {}
        func access() async -> RoomReminderAccess { reads += 1; return status }
        func request() async throws {
            requests += 1
            if holdRequest { await withCheckedContinuation { requesting = $0 } }
            status = .alerts
        }

        func pending() async -> Set<String> { foreign.union(scheduled.keys) }
        func add(_ reminder: RoomReminder) async throws {
            if holdAdd { await withCheckedContinuation { adding = $0 } }
            if fail { throw RoomFailure("Unavailable") }
            scheduled[reminder.id] = reminder
        }

        func remove(_ ids: Set<String>) {
            removed.formUnion(ids)
            for id in ids { scheduled[id] = nil }
            foreign.subtract(ids)
        }

        func finishAdd() {
            holdAdd = false
            adding?.resume()
            adding = nil
        }

        func finishRequest() {
            holdRequest = false
            requesting?.resume()
            requesting = nil
        }
    }

    @MainActor private func fixture(_ center: Center, defaults: UserDefaults, owner: String? = nil) -> RoomController {
        let room = RoomController(defaults: defaults, notificationCenter: center, installFeatures: { _, _ in })
        room.attachWindow(UUID())
        room.bus.link.owner = owner
        room.bus.link.status = owner == nil ? .unpaired : .ready
        room.bus.link.vaultAccess = .ready
        room.bus.passcodeSet = false
        room.foreground = true
        room.sync()
        room.present(.settings)
        return room
    }

    @MainActor private func waitFor(_ condition: @MainActor () -> Bool,
                                    file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("Expected reminder state was not reached", file: file, line: line)
    }

    @MainActor func testNoSurprisePermissionPromptAndStaleApprovalCannotEnableAnything() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        center.status = .undecided
        center.holdRequest = true
        let room = fixture(center, defaults: defaults)
        defer { room.phaseChanged(.background); center.finishRequest() }
        room.timer.start(at: .now)
        await waitFor { center.reads > 0 }
        XCTAssertEqual(center.requests, 0)
        XCTAssertTrue(center.scheduled.isEmpty)
        room.reminders.set(.preparation, enabled: true)
        XCTAssertNil(room.reminders.asking)
        room.reminders.set(.timer, enabled: true)
        await waitFor { center.requesting != nil }
        room.closeOverlay()
        center.finishRequest()
        await waitFor { room.reminders.asking == nil }
        XCTAssertFalse(room.reminders.choices.enabled)
        XCTAssertTrue(center.scheduled.isEmpty)
        room.bus.passcodeSet = true
        room.present(.settings)
        XCTAssertEqual(room.overlay, .unlock)
        room.reminders.set(.timer, enabled: true)
        XCTAssertNil(room.reminders.asking)
        XCTAssertEqual(center.requests, 1)
    }

    @MainActor func testInFlightTimerCancellationCannotReviveRequestOrChangeOtherFeatures() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let room = fixture(center, defaults: defaults)
        defer { room.phaseChanged(.background); center.finishAdd() }
        room.reminders.set(.release, enabled: true)
        await waitFor { center.scheduled.values.contains { $0.kind == .release } }
        let release = try XCTUnwrap(center.scheduled.values.first)
        room.reminders.set(.timer, enabled: true)
        await waitFor { room.reminders.choices[.timer] != nil }
        center.holdAdd = true
        room.timer.start(at: .now)
        await waitFor { center.adding != nil }
        let grant = room.reminders.choices[.timer]
        room.timer.pause(at: .now)
        center.finishAdd()
        room.timer.start(at: .now)
        await waitFor { center.scheduled.values.contains { $0.kind == .timer } }
        let timer = try XCTUnwrap(center.scheduled.values.first { $0.kind == .timer })
        XCTAssertNotEqual(timer.receipt, grant)
        XCTAssertEqual(timer.receipt, room.reminders.choices[.timer])
        XCTAssertEqual(timer.trigger, .once(try XCTUnwrap(room.timer.end)))
        room.timer.reset()
        XCTAssertNil(center.scheduled[timer.id])
        XCTAssertEqual(center.scheduled[release.id], release)
        XCTAssertEqual(center.foreign, ["other.feature"])
        XCTAssertTrue(center.removed.isSubset(of: RoomReminder.identifiers))
    }

    @MainActor func testPermissionWithdrawalAndOwnerSwitchRetireRequestsAndSelections() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let room = fixture(center, defaults: defaults, owner: "first")
        defer { room.phaseChanged(.background) }
        let date = Date.now.addingTimeInterval(3600)
        room.bus.preparationTimes = { _ in [date, date] }
        room.reminders.set(.preparation, enabled: true)
        await waitFor { center.scheduled.count == 1 }
        room.bus.preparationTimes = { _ in [] }
        room.bus.preparationsChanged()
        XCTAssertTrue(center.scheduled.isEmpty)
        room.reminders.chooseHour(17)
        room.reminders.set(.release, enabled: true)
        await waitFor { center.scheduled.values.contains { $0.trigger == .daily(17) } }
        center.status = .denied
        room.reminders.synchronize(force: true)
        await waitFor { !room.reminders.choices.enabled }
        XCTAssertTrue(center.scheduled.isEmpty)
        XCTAssertEqual(room.reminders.choices.hour, 17)
        center.status = .alerts
        room.reminders.synchronize(force: true)
        await waitFor { room.reminders.access == .alerts }
        XCTAssertFalse(room.reminders.choices.enabled)
        room.reminders.set(.release, enabled: true)
        await waitFor { center.scheduled.count == 1 }
        room.bus.link.owner = "second"
        XCTAssertTrue(center.scheduled.isEmpty)
        room.sync()
        XCTAssertFalse(room.reminders.choices.enabled)
        XCTAssertEqual(room.reminders.choices.hour, 3)
        XCTAssertEqual(center.foreign, ["other.feature"])
    }

    @MainActor func testLimitedCapacityAndFailedSubmissionsAreVisibleAndRetryable() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let room = fixture(center, defaults: defaults)
        defer { room.phaseChanged(.background) }
        center.fail = true
        room.reminders.set(.release, enabled: true)
        await waitFor { room.reminders.problem }
        XCTAssertTrue(center.scheduled.isEmpty)
        center.fail = false
        center.foreign = Set((1...64).map { "other." + String($0) })
        room.reminders.synchronize(force: true)
        let previous = center.reads
        await waitFor { center.reads > previous }
        XCTAssertEqual(center.foreign.count, 64)
        XCTAssertTrue(center.scheduled.isEmpty)
        center.foreign.remove("other.1")
        room.reminders.synchronize(force: true)
        await waitFor { !room.reminders.problem && center.scheduled.count == 1 }
        XCTAssertEqual(center.foreign.count, 63)
        room.bus.discardOwner()
        XCTAssertTrue(center.scheduled.isEmpty)
        XCTAssertEqual(center.foreign.count, 63)
    }

    @MainActor func testReopeningChecksSavedOwnerAndStillRequiresProtectedReleaseRoute() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let original = fixture(center, defaults: defaults)
        original.reminders.chooseHour(0)
        original.reminders.set(.release, enabled: true)
        await waitFor { center.scheduled.count == 1 }
        let item = try XCTUnwrap(center.scheduled.values.first)
        original.phaseChanged(.background)
        XCTAssertEqual(center.scheduled[item.id], item)

        let room = fixture(center, defaults: defaults)
        defer { room.phaseChanged(.background) }
        XCTAssertEqual(room.reminders.choices[.release], item.receipt)
        XCTAssertEqual(room.reminders.choices.hour, 0)
        room.closeOverlay()
        room.bus.passcodeSet = true
        room.reminders.receive(id: item.id, receipt: item.receipt, delivered: .now)
        await waitFor { room.overlay == .unlock }
        XCTAssertEqual(room.expectedOverlay, .updates)
        XCTAssertFalse(room.settingsAllowed)
        XCTAssertFalse(room.inConversation)
        XCTAssertFalse(room.bus.media.capturing)
    }

    @MainActor func testNativeRequestsOnlyCarryReceiptAndGenericText() throws {
        let now = Date.now
        let later = now.addingTimeInterval(120)
        var choices = RoomReminderChoices()
        for kind in RoomReminderKind.allCases { choices.set(kind, enabled: true) }
        let plan = RoomReminder.plan(choices, end: later, preparations: [later], now: now)
        XCTAssertEqual(plan.count, 3)
        for item in plan {
            let request = try XCTUnwrap(SystemRoomReminderCenter.request(for: item, at: now))
            XCTAssertEqual(request.content.userInfo.count, 1)
            XCTAssertEqual(request.content.userInfo["receipt"] as? String, item.receipt.uuidString)
            XCTAssertEqual(request.content.title, "MusePad")
            XCTAssertEqual(request.content.body, item.kind.body)
            XCTAssertNil(request.content.sound)
            XCTAssertNil(request.content.badge)
            switch item.kind {
            case .timer, .preparation:
                let trigger = try XCTUnwrap(request.trigger as? UNTimeIntervalNotificationTrigger)
                XCTAssertFalse(trigger.repeats)
                XCTAssertEqual(trigger.timeInterval, 120, accuracy: 0.01)
                XCTAssertNil(SystemRoomReminderCenter.request(for: item, at: later))
            case .release:
                let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
                XCTAssertTrue(trigger.repeats)
                XCTAssertEqual(trigger.dateComponents.hour, 3)
                XCTAssertEqual(trigger.dateComponents.minute, 0)
                XCTAssertNil(trigger.dateComponents.timeZone)
            }
        }
    }
}
#endif
