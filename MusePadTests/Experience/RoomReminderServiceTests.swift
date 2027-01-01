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
        var holdAccess = false
        var pendingReads = [Int: CheckedContinuation<Void, Never>]()
        var completedReads = Set<Int>()
        var foreign = Set(["other.feature"])
        var scheduled = [String: RoomReminder]()
        var delivered = Set(["other.feature"])
        var removed = Set<String>()
        var holdAdd = false
        var holdRequest = false
        var failPermission = false
        var requestDecision = RoomReminderAccess.alerts
        var fail = false
        var adding: CheckedContinuation<Void, Never>?
        var requesting: CheckedContinuation<Void, Never>?

        func connect(_ service: RoomReminders) {}
        func access() async -> RoomReminderAccess {
            reads += 1
            let id = reads
            if holdAccess {
                // A late system callback still completes after the caller cancels.
                await withCheckedContinuation { pendingReads[id] = $0 }
                completedReads.insert(id)
            }
            return status
        }

        func finishRead(_ id: Int) {
            pendingReads.removeValue(forKey: id)?.resume()
        }

        func finishReads() {
            holdAccess = false
            for id in Array(pendingReads.keys) { finishRead(id) }
        }

        func request() async throws {
            requests += 1
            if holdRequest { await withCheckedContinuation { requesting = $0 } }
            if failPermission { throw RoomFailure("Permission request unavailable") }
            status = requestDecision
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
            delivered.subtract(ids)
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

    @MainActor func testHiddenCallKeepsChoicesReadOnlyUntilOwnerChangesThemAfterTheCall() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let room = fixture(center, defaults: defaults)
        defer { room.phaseChanged(.background) }
        let service = room.reminders
        XCTAssertTrue(service.chooseHour(8))
        service.set(.release, enabled: true)
        await waitFor { center.scheduled.count == 1 }
        let original = try XCTUnwrap(center.scheduled.values.first)
        let before = service.choices

        room.bus.phoneBusy = true
        room.bus.phoneCardVisible = true
        room.sync()
        XCTAssertNil(room.overlay)
        room.bus.phoneCardVisible = false
        room.sync()
        room.present(.settings)
        XCTAssertEqual(room.overlay, .settings)
        XCTAssertFalse(service.editable)
        XCTAssertFalse(service.readyForAction)
        XCTAssertFalse(service.canSet(.release, enabled: false))
        XCTAssertFalse(service.canSet(.timer, enabled: true))
        service.set(.release, enabled: false)
        service.set(.timer, enabled: true)
        XCTAssertFalse(service.chooseHour(19))
        XCTAssertFalse(service.chooseHour(8))
        XCTAssertEqual(service.choices, before)
        XCTAssertEqual(center.scheduled[original.id], original)
        XCTAssertNil(service.asking)

        room.bus.phoneBusy = false
        room.sync()
        XCTAssertTrue(service.readyForAction)
        XCTAssertEqual(service.choices, before)
        XCTAssertTrue(service.chooseHour(19))
        await waitFor { center.scheduled[original.id]?.trigger == .daily(19) }
        XCTAssertNotEqual(service.choices[.release], original.receipt)
        XCTAssertTrue(service.canSet(.release, enabled: false))
        service.set(.release, enabled: false)
        XCTAssertTrue(center.scheduled.isEmpty)
        XCTAssertEqual(center.foreign, ["other.feature"])
        room.phaseChanged(.background)
        let reopened = fixture(center, defaults: defaults)
        defer { reopened.phaseChanged(.background) }
        XCTAssertEqual(reopened.reminders.choices.hour, 19)
        XCTAssertNil(reopened.reminders.choices[.release])
        XCTAssertEqual(center.requests, 0)
    }

    @MainActor func testRetryRequiresAnUnlockedScreenAndNoInterruption() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let room = fixture(center, defaults: defaults)
        defer { room.phaseChanged(.background) }
        let service = room.reminders
        center.fail = true
        service.set(.release, enabled: true)
        await waitFor { service.problem }
        let before = service.choices
        center.fail = false
        room.closeOverlay()
        room.bus.passcodeSet = true
        room.present(.updates)
        XCTAssertEqual(room.overlay, .unlock)
        center.removed.removeAll()
        service.retry()
        XCTAssertTrue(center.removed.isEmpty)
        XCTAssertFalse(service.readyForAction)
        XCTAssertFalse(service.chooseHour(22))
        XCTAssertTrue(room.acceptUnlock(try XCTUnwrap(room.unlockTarget)))
        room.bus.media.announcement = true
        XCTAssertFalse(service.readyForAction)
        service.retry()
        XCTAssertFalse(service.chooseHour(22))
        XCTAssertEqual(service.choices, before)
        XCTAssertTrue(service.problem)
        XCTAssertTrue(center.scheduled.isEmpty)
        XCTAssertTrue(center.removed.isEmpty)

        room.bus.media.announcement = false
        XCTAssertTrue(service.readyForAction)
        service.retry()
        await waitFor { !service.problem && center.scheduled.count == 1 }
        XCTAssertEqual(center.scheduled.values.first?.receipt, before[.release])
        XCTAssertEqual(center.requests, 0)
    }

    @MainActor func testCallDuringPermissionPromptCannotAuthorizeReopenedSettings() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        center.status = .undecided
        center.holdRequest = true
        let room = fixture(center, defaults: defaults)
        defer { room.phaseChanged(.background); center.finishRequest() }
        let service = room.reminders
        let prior = room.accessSession
        room.timer.start(at: .now)
        service.set(.timer, enabled: true)
        await waitFor { center.requesting != nil }
        XCTAssertFalse(service.readyForAction)
        XCTAssertFalse(service.chooseHour(16))
        room.bus.phoneBusy = true
        XCTAssertNil(room.overlay)
        room.bus.phoneBusy = false
        room.present(.settings)
        XCTAssertNotEqual(room.accessSession, prior)
        center.finishRequest()
        await waitFor { service.asking == nil }
        XCTAssertTrue(center.scheduled.isEmpty)
        XCTAssertFalse(service.choices.enabled)
        XCTAssertTrue(service.canSet(.timer, enabled: true))
        service.set(.timer, enabled: true)
        await waitFor { center.scheduled.values.first?.kind == .timer }
        XCTAssertEqual(center.requests, 1)
    }

    @MainActor func testOnlyExplicitPermissionRetryEnablesTheChosenReminderAfterAnError() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        center.status = .undecided
        center.failPermission = true
        let room = fixture(center, defaults: defaults, owner: "first")
        defer { room.phaseChanged(.background) }
        let service = room.reminders
        room.bus.preparationTimes = { [$0.addingTimeInterval(600)] }
        room.timer.start(at: .now)
        XCTAssertTrue(service.chooseHour(18))
        service.set(.release, enabled: true)
        await waitFor { service.permissionRetry != nil && service.asking == nil }
        let offer = try XCTUnwrap(service.permissionRetry)
        XCTAssertEqual(offer.kind, .release)
        XCTAssertEqual(service.access, .undecided)
        XCTAssertFalse(service.choices.enabled)
        XCTAssertFalse(service.problem)
        XCTAssertTrue(center.scheduled.isEmpty)

        // Neither the retry for already approved schedules nor a refresh
        // is a new decision about system permission or a particular feature.
        center.failPermission = false
        service.retry()
        let reads = center.reads
        service.synchronize(force: true)
        await waitFor { center.reads > reads }
        XCTAssertEqual(center.requests, 1)
        XCTAssertEqual(service.permissionRetry, offer)
        XCTAssertFalse(service.choices.enabled)
        service.retryPermission(offer)
        service.retryPermission(offer)
        await waitFor { center.scheduled.count == 1 }
        XCTAssertEqual(center.requests, 2)
        XCTAssertEqual(center.scheduled.values.first?.trigger, .daily(18))
        XCTAssertNotNil(service.choices[.release])
        XCTAssertNil(service.choices[.timer])
        XCTAssertNil(service.choices[.preparation])
        XCTAssertNil(service.permissionRetry)
        XCTAssertFalse(service.problem)
    }

    @MainActor func testPermissionRetryCannotFollowAnotherChoiceCallOrReopenedSettings() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        center.status = .undecided
        center.failPermission = true
        let room = fixture(center, defaults: defaults)
        defer { room.phaseChanged(.background) }
        let service = room.reminders
        service.set(.timer, enabled: true)
        await waitFor { service.permissionRetry?.kind == .timer }
        let timer = try XCTUnwrap(service.permissionRetry)
        service.set(.release, enabled: true)
        await waitFor { service.permissionRetry?.kind == .release }
        let release = try XCTUnwrap(service.permissionRetry)
        center.failPermission = false
        service.retryPermission(timer)
        XCTAssertNil(service.asking)
        XCTAssertEqual(service.permissionRetry, release)

        room.bus.phoneBusy = true
        XCTAssertNil(room.overlay)
        service.retryPermission(release)
        room.bus.phoneBusy = false
        room.bus.passcodeSet = true
        room.present(.settings)
        XCTAssertEqual(room.overlay, .unlock)
        service.retryPermission(release)
        XCTAssertTrue(room.acceptUnlock(try XCTUnwrap(room.unlockTarget)))
        service.retryPermission(release)
        XCTAssertNil(service.permissionRetry)
        XCTAssertNil(service.asking)
        XCTAssertFalse(service.choices.enabled)
        XCTAssertEqual(center.requests, 2)
        XCTAssertTrue(center.scheduled.isEmpty)
    }

    @MainActor func testPermissionDenialAndScheduleFailureDoNotOfferAPermissionRetry() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        center.status = .undecided
        center.requestDecision = .denied
        let room = fixture(center, defaults: defaults)
        defer { room.phaseChanged(.background) }
        let service = room.reminders
        service.set(.timer, enabled: true)
        await waitFor { service.access == .denied && service.asking == nil }
        XCTAssertFalse(service.problem)
        XCTAssertNil(service.permissionRetry)
        XCTAssertFalse(service.canSet(.timer, enabled: true))
        service.retry()
        XCTAssertEqual(center.requests, 1)
        XCTAssertFalse(service.choices.enabled)

        center.status = .alerts
        service.synchronize(force: true)
        await waitFor { service.access == .alerts }
        XCTAssertFalse(service.choices.enabled)
        center.fail = true
        service.set(.release, enabled: true)
        await waitFor { service.problem }
        let receipt = try XCTUnwrap(service.choices[.release])
        XCTAssertNil(service.permissionRetry)
        XCTAssertNil(service.choices[.timer])
        XCTAssertTrue(center.scheduled.isEmpty)
        center.fail = false
        service.retry()
        await waitFor { !service.problem && center.scheduled.count == 1 }
        XCTAssertEqual(center.scheduled.values.first?.receipt, receipt)
        XCTAssertEqual(center.requests, 1)
    }

    @MainActor func testSystemPermissionGrantedAlongsideAnErrorStillNeedsAnExplicitChoice() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        center.status = .undecided
        center.holdRequest = true
        center.failPermission = true
        let room = fixture(center, defaults: defaults)
        defer { room.phaseChanged(.background); center.finishRequest() }
        let service = room.reminders
        room.timer.start(at: .now)
        service.set(.timer, enabled: true)
        await waitFor { center.requesting != nil }
        center.status = .alerts
        center.finishRequest()
        await waitFor { service.permissionRetry != nil && service.asking == nil }
        let offer = try XCTUnwrap(service.permissionRetry)
        XCTAssertEqual(service.access, .alerts)
        XCTAssertFalse(service.choices.enabled)
        XCTAssertTrue(center.scheduled.isEmpty)
        service.retryPermission(offer)
        await waitFor { center.scheduled.count == 1 }
        XCTAssertEqual(center.scheduled.values.first?.kind, .timer)
        XCTAssertNil(service.choices[.release])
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

    @MainActor func testFirstRegistrationKeepsTheOfflineTimerButRequiresNewReminderChoices() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let room = fixture(center, defaults: defaults)
        defer { room.phaseChanged(.background, protectedData: true) }
        room.timer.choose(12)
        room.timer.start(at: .now)
        let timer = room.timer
        let end = try XCTUnwrap(timer.end)
        let reminders = room.reminders
        reminders.set(.timer, enabled: true)
        await waitFor { center.scheduled.count == 1 && reminders.asking == nil }
        reminders.set(.release, enabled: true)
        await waitFor { center.scheduled.count == 2 && reminders.asking == nil }
        let choices = reminders.choices
        let pending = center.scheduled
        let original = try XCTUnwrap(pending.values.first { $0.kind == .timer })
        XCTAssertEqual(original.trigger, .once(end))

        // Discovery and a cancellation before the registration write keep the local owner.
        room.bus.link.tokenSuffix = "••••"
        for status in [LinkStatus.enrolling, .unpaired, .enrolling] {
            room.bus.link.status = status
            room.sync()
            XCTAssertEqual(room.timer, timer)
            XCTAssertEqual(reminders.choices, choices)
            XCTAssertEqual(center.scheduled, pending)
        }

        // MuseLink publishes the first verified owner and status together, before reconnecting.
        var registered = room.bus.link
        registered.owner = UUID().uuidString
        registered.status = .reconnecting
        room.bus.link = registered
        XCTAssertTrue(center.scheduled.isEmpty)
        room.sync()
        XCTAssertEqual(room.timer, timer)
        XCTAssertFalse(reminders.choices.enabled)
        XCTAssertEqual(center.foreign, ["other.feature"])

        // Explicitly opting back in schedules the original deadline with a fresh receipt.
        reminders.set(.timer, enabled: true)
        await waitFor { center.scheduled[original.id] != nil }
        let renewed = try XCTUnwrap(center.scheduled[original.id])
        XCTAssertEqual(renewed.trigger, .once(end))
        XCTAssertNotEqual(renewed.receipt, original.receipt)
        XCTAssertNil(reminders.choices[.release])
        XCTAssertEqual(center.scheduled.count, 1)
        XCTAssertEqual(center.requests, 0)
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

    @MainActor func testLatestNotificationWinsWithEitherPermissionReadOrder() async throws {
        for newestFirst in [true, false] {
            let name = "MusePadTests." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let center = Center()
            let room = fixture(center, defaults: defaults)
            defer { center.finishReads(); room.phaseChanged(.background) }
            let service = room.reminders
            let start = Date.now.addingTimeInterval(-600)
            room.timer.start(at: start)
            let end = try XCTUnwrap(room.timer.end)
            service.set(.timer, enabled: true)
            await waitFor { service.choices[.timer] != nil && service.asking == nil }
            service.set(.release, enabled: true)
            await waitFor { center.scheduled.values.contains { $0.kind == .release } }
            let release = try XCTUnwrap(center.scheduled.values.first { $0.kind == .release })
            let plan = RoomReminder.plan(service.choices, end: end, preparations: [], now: start)
            let timer = try XCTUnwrap(plan.first { $0.kind == .timer })
            room.closeOverlay()
            let original = room.timer
            center.holdAccess = true
            let first = center.reads + 1
            service.receive(id: release.id, receipt: release.receipt, delivered: .now)
            await waitFor { center.pendingReads[first] != nil }
            let second = center.reads + 1
            service.receive(id: timer.id, receipt: timer.receipt, delivered: end)
            await waitFor { center.pendingReads[second] != nil }
            let order = newestFirst ? [second, first] : [first, second]
            for id in order {
                center.finishRead(id)
                await waitFor {
                    center.completedReads.contains(id) &&
                        (id != second || room.bus.selectedWidget == NativeCard.timer)
                }
                XCTAssertNil(room.overlay)
                if center.completedReads.contains(second) {
                    XCTAssertEqual(room.bus.selectedWidget, NativeCard.timer)
                } else {
                    XCTAssertNil(room.bus.selectedWidget)
                }
            }
            XCTAssertEqual(room.timer, original)
            XCTAssertEqual(room.releases.state, .initial)
            XCTAssertEqual(center.requests, 0)
        }
    }

    @MainActor private func backgroundTimer(_ center: Center, defaults: UserDefaults, manual: Bool = false)
        async throws -> (RoomController, RoomReminder, RoomReminder, Date) {
        let room = fixture(center, defaults: defaults)
        let service = room.reminders
        service.set(.timer, enabled: true)
        await waitFor { service.choices[.timer] != nil && service.asking == nil }
        service.set(.release, enabled: true)
        await waitFor { center.scheduled.values.contains { $0.kind == .release } }
        let daily = try XCTUnwrap(center.scheduled.values.first { $0.kind == .release })
        room.closeOverlay()
        room.sleep(manual: manual)
        room.phaseChanged(.background, protectedData: true)

        // Recreate the elapsed interval without waiting for a real timer.
        // Only foreground restoration may process the expiry and wake the room.
        let start = Date.now.addingTimeInterval(-600)
        room.timer.start(at: start)
        let end = try XCTUnwrap(room.timer.end)
        let plan = RoomReminder.plan(service.choices, end: end, preparations: [], now: start)
        let timer = try XCTUnwrap(plan.first { $0.kind == .timer })
        XCTAssertFalse(room.expired)
        XCTAssertEqual(room.resting, manual ? .manual : .automatic)
        return (room, timer, daily, end)
    }

    @MainActor func testExpiredTimerTapOpensTheSameCardOnEitherSideOfForegroundRestoration() async throws {
        for tapFirst in [true, false] {
            let name = "MusePadTests." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let center = Center()
            let (room, timer, _, end) = try await backgroundTimer(center, defaults: defaults)
            defer { room.phaseChanged(.background, protectedData: true) }
            let original = room.timer
            if !tapFirst { room.phaseChanged(.active, protectedData: true) }
            room.reminders.receive(id: timer.id, receipt: timer.receipt, delivered: end)
            XCTAssertNil(room.bus.selectedWidget)
            if tapFirst {
                XCTAssertEqual(room.resting, .automatic)
                room.phaseChanged(.active, protectedData: true)
            }
            await waitFor { room.bus.selectedWidget == NativeCard.timer }
            XCTAssertEqual(room.resting, .awake)
            XCTAssertTrue(room.expired)
            XCTAssertEqual(room.timer, original)
            XCTAssertNil(room.overlay)
            XCTAssertEqual(room.releases.state, .initial)
            XCTAssertEqual(center.requests, 0)
        }
    }

    /// A later wake or tap would cancel any lingering route. Inspect both the
    /// queued response and the actual permission reads before doing either.
    @MainActor private func checkScheduleOnly(_ room: RoomController, _ center: Center, after baseline: Int,
                                              file: StaticString = #filePath, line: UInt = #line) async {
        let session = room.accessSession
        XCTAssertFalse(room.reminders.hasPendingResponse, file: file, line: line)
        XCTAssertNil(room.overlay, file: file, line: line)
        await waitFor({ !center.pendingReads.isEmpty }, file: file, line: line)
        let reads = Set(center.pendingReads.keys)
        XCTAssertEqual(reads, Set([baseline + 1]), file: file, line: line)
        center.finishReads()
        await waitFor({ reads.isSubset(of: center.completedReads) && !room.reminders.hasPendingResponse },
                      file: file, line: line)
        XCTAssertEqual(center.reads, baseline + 1, file: file, line: line)
        XCTAssertEqual(room.accessSession, session, file: file, line: line)
        XCTAssertNil(room.overlay, file: file, line: line)
        XCTAssertNil(room.unlockTarget, file: file, line: line)
    }

    @MainActor func testFirstExpiryFromPriorRestTakesPriorityOverDailyTapAcrossActivation() async throws {
        for phase in TapPhase.allCases {
            let name = "MusePadTests." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let center = Center()
            let (room, _, daily, _) = try await backgroundTimer(center, defaults: defaults)
            defer { center.finishReads(); room.phaseChanged(.background, protectedData: true) }
            let original = room.timer
            let before = center.reads
            center.holdAccess = true
            let delivery = Date.now
            phase.restore(room) {
                room.reminders.receive(id: daily.id, receipt: daily.receipt, delivered: delivery)
            }
            room.bus.passcodeSet = true
            await checkScheduleOnly(room, center, after: before)
            XCTAssertTrue(room.expired)
            XCTAssertEqual(room.timer, original)
            XCTAssertEqual(room.resting, .awake)
            XCTAssertNil(room.bus.selectedWidget)

            // A later decision is independent of the return that reported
            // expiry. The same grant still needs normal owner verification.
            switch phase {
            case .beforeDirectActivation, .afterDirectActivation:
                room.open(NativeCard.today)
            case .beforeInactive, .duringInactive, .afterInactiveAndActive:
                room.phaseChanged(.inactive, protectedData: true)
                room.phaseChanged(.active, protectedData: true)
                room.bus.passcodeSet = true
            }
            room.reminders.receive(id: daily.id, receipt: daily.receipt, delivered: .now)
            await waitFor { room.overlay == .unlock }
            XCTAssertEqual(room.unlockTarget?.destination, .updates)
            XCTAssertFalse(room.settingsAllowed)
            XCTAssertEqual(room.timer, original)
            XCTAssertEqual(room.releases.state, .initial)
            XCTAssertFalse(room.bus.media.capturing || room.inConversation)
            XCTAssertEqual(center.requests, 0)
        }
    }

    @MainActor func testReportedTimerExpiryDoesNotWakeTheRoomAgainForADailyReminder() async throws {
        for phase in [TapPhase.beforeInactive, .afterInactiveAndActive] {
            let name = "MusePadTests." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let center = Center()
            let (room, timer, daily, end) = try await backgroundTimer(center, defaults: defaults)
            defer { center.finishReads(); room.phaseChanged(.background, protectedData: true) }

            // First discovery of the elapsed timer still brings up its feedback.
            let original = room.timer
            room.phaseChanged(.active, protectedData: true)
            XCTAssertTrue(room.expired)
            XCTAssertEqual(room.resting, .awake)
            room.sleep(manual: false)
            room.phaseChanged(.inactive, protectedData: true)
            room.phaseChanged(.background, protectedData: true)
            XCTAssertEqual(room.resting, .automatic)

            // Returning with the same deadline cannot make this a new expiry.
            let before = center.reads
            center.holdAccess = true
            phase.restore(room) {
                room.reminders.receive(id: daily.id, receipt: daily.receipt, delivered: .now)
            }
            await checkScheduleOnly(room, center, after: before)
            XCTAssertEqual(room.resting, .automatic)
            XCTAssertTrue(room.expired)
            XCTAssertEqual(room.timer, original)
            XCTAssertNil(room.overlay)

            // An explicit valid timer tap can still open the timer from that rest.
            room.reminders.receive(id: timer.id, receipt: timer.receipt, delivered: end)
            await waitFor { room.bus.selectedWidget == NativeCard.timer }
            XCTAssertEqual(room.resting, .awake)
            XCTAssertEqual(room.timer, original)
            XCTAssertNil(room.overlay)
            XCTAssertEqual(room.releases.state, .initial)
            XCTAssertFalse(room.bus.media.capturing || room.inConversation)
            XCTAssertEqual(center.requests, 0)
        }
    }

    @MainActor func testFinishedTimerCannotRearmAfterClockRollbackOrRelaunch() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let room = fixture(center, defaults: defaults)
        defer { room.phaseChanged(.background, protectedData: true) }
        room.reminders.set(.timer, enabled: true)
        await waitFor { room.reminders.choices[.timer] != nil && room.reminders.asking == nil }
        room.closeOverlay()
        room.timer.start(at: .now)
        await waitFor { center.scheduled.values.contains { $0.kind == .timer } }
        let original = try XCTUnwrap(center.scheduled.values.first { $0.kind == .timer })
        let end = try XCTUnwrap(room.timer.end)

        // Recreate the instant after a backward clock correction. The room
        // already announced this end and the one-shot request has fired, but
        // the original deadline now lies ahead of the device's wall clock.
        room.expired = true
        center.scheduled[original.id] = nil
        XCTAssertGreaterThan(end, Date.now)
        let before = center.reads
        room.clockChanged()
        await waitFor { center.reads > before }
        XCTAssertTrue(room.expired)
        XCTAssertNil(center.scheduled[original.id])
        XCTAssertEqual(room.reminders.choices[.timer], original.receipt)
        room.phaseChanged(.background, protectedData: true)

        let restoredCenter = Center()
        let reopened = fixture(restoredCenter, defaults: defaults)
        defer { reopened.phaseChanged(.background, protectedData: true) }
        reopened.phaseChanged(.active, protectedData: true)
        await waitFor { restoredCenter.reads > 0 }
        XCTAssertTrue(reopened.expired)
        XCTAssertEqual(reopened.timer.end, end)
        XCTAssertEqual(reopened.timer.seconds(at: .now), 0)
        XCTAssertNil(restoredCenter.scheduled[original.id])
        XCTAssertEqual(reopened.reminders.choices[.timer], original.receipt)
        XCTAssertEqual(restoredCenter.requests, 0)
    }

    @MainActor func testResetTimerReportsAnotherExpiryOnceEvenAtTheSameDeadline() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let (room, oldTimer, _, end) = try await backgroundTimer(center, defaults: defaults)
        defer { center.finishReads(); room.phaseChanged(.background, protectedData: true) }
        room.phaseChanged(.active, protectedData: true)
        XCTAssertTrue(room.expired)
        XCTAssertEqual(room.resting, .awake)

        // Reset in the foreground, then simulate the second run ending while away.
        // Even a coincident wall-clock deadline is a new run with its own receipt.
        room.timer.reset()
        XCTAssertFalse(room.expired)
        let receipt = try XCTUnwrap(room.reminders.choices[.timer])
        XCTAssertNotEqual(receipt, oldTimer.receipt)
        room.sleep(manual: false)
        room.phaseChanged(.background, protectedData: true)
        let start = end.addingTimeInterval(-Double(room.timer.minutes * 60))
        room.timer.start(at: start)
        XCTAssertEqual(room.timer.end, end)
        XCTAssertFalse(room.expired)
        room.phaseChanged(.active, protectedData: true)
        XCTAssertTrue(room.expired)
        XCTAssertEqual(room.resting, .awake)

        room.sleep(manual: false)
        let before = center.reads
        center.holdAccess = true
        room.clockChanged()
        room.phaseChanged(.inactive, protectedData: true)
        room.phaseChanged(.active, protectedData: true)
        XCTAssertTrue(room.expired)
        XCTAssertEqual(room.resting, .automatic)
        room.reminders.receive(id: oldTimer.id, receipt: oldTimer.receipt, delivered: end)
        await checkScheduleOnly(room, center, after: before)
        XCTAssertEqual(room.resting, .automatic)
        XCTAssertNil(room.bus.selectedWidget)

        room.reminders.receive(id: oldTimer.id, receipt: receipt, delivered: end)
        await waitFor { room.bus.selectedWidget == NativeCard.timer }
        XCTAssertEqual(room.resting, .awake)
        XCTAssertEqual(room.timer.end, end)
        XCTAssertEqual(center.requests, 0)
    }

    /// Start on an actual card and register the request before leaving the room.
    /// Move the dates together only after both departure callbacks have finished.
    /// No clock elapses in the foreground and the original receipt stays in use.
    @MainActor private func withBackgroundReminder(
        _ kind: RoomReminderKind, minutes: Int = 5, rest: CabinRest = .awake,
        check: @MainActor (RoomController, Center, @MainActor () -> Void) async throws -> Void
    ) async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let room = fixture(center, defaults: defaults)
        defer {
            center.finishReads()
            room.phaseChanged(.background, protectedData: true)
        }
        room.sleepMinutes = 10
        room.reminders.set(kind, enabled: true)
        await waitFor { room.reminders.choices[kind] != nil && room.reminders.asking == nil }
        room.closeOverlay()
        room.bus.memo = "Afternoon"
        room.move(to: .widgets)
        if kind == .timer {
            RoomCardPosition(room).open(NativeCard.timer, in: room)
            room.timer.choose(minutes)
            room.timer.start(at: .now)
            XCTAssertFalse(room.expired)
        }
        await waitFor { center.scheduled.values.contains { $0.kind == kind } }
        let item = try XCTUnwrap(center.scheduled.values.first { $0.kind == kind })
        let request = try XCTUnwrap(SystemRoomReminderCenter.request(for: item, at: .now))
        let raw = try XCTUnwrap(request.content.userInfo["receipt"] as? String)
        let receipt = try XCTUnwrap(UUID(uuidString: raw))
        RoomCardPosition(room).open(NativeCard.today, in: room)
        XCTAssertEqual(room.bus.selectedWidget, NativeCard.today)
        if rest != .awake { room.sleep(manual: rest == .manual) }
        room.phaseChanged(.inactive, protectedData: true)
        room.phaseChanged(.background, protectedData: true)

        let lastTouch = Date.now.addingTimeInterval(-Double(minutes * 60 + 5))
        room.touch(at: lastTouch)
        if kind == .timer {
            var elapsed = CabinTimer()
            elapsed.choose(minutes)
            elapsed.start(at: lastTouch)
            room.timer = elapsed
            XCTAssertTrue(room.timer.finished(at: .now))
            XCTAssertFalse(room.expired)
        }
        XCTAssertEqual(room.resting, rest)
        XCTAssertEqual(room.reminders.choices[kind], receipt)
        let date = room.timer.end ?? .now
        try await check(room, center) {
            room.reminders.receive(id: request.identifier, receipt: receipt, delivered: date)
        }
        XCTAssertEqual(center.requests, 0)
        XCTAssertFalse(room.bus.media.capturing || room.inConversation)
        XCTAssertEqual(room.releases.state, .initial)
    }

    private enum TapPhase: CaseIterable {
        case beforeDirectActivation, afterDirectActivation
        case beforeInactive, duringInactive, afterInactiveAndActive

        @MainActor func restore(_ room: RoomController, tap: @MainActor () -> Void) {
            if self == .beforeDirectActivation || self == .beforeInactive { tap() }
            if self != .beforeDirectActivation && self != .afterDirectActivation {
                room.phaseChanged(.inactive, protectedData: true)
            }
            if self == .duringInactive { tap() }
            room.phaseChanged(.active, protectedData: true)
            if self == .afterDirectActivation || self == .afterInactiveAndActive { tap() }
        }
    }

    @MainActor func testTimerTapFromAnAwakeCardSurvivesRecenterAndSleepDeadlinesAcrossActivation() async throws {
        for minutes in [5, 11] {
            for phase in TapPhase.allCases {
                try await withBackgroundReminder(.timer, minutes: minutes) { room, _, tap in
                    let before = room.timer
                    phase.restore(room, tap: tap)
                    await self.waitFor { room.bus.selectedWidget == NativeCard.timer }
                    XCTAssertEqual(room.resting, .awake)
                    XCTAssertEqual(room.bus.panel, .widgets)
                    XCTAssertEqual(room.chosen, NativeCard.timer)
                    XCTAssertTrue(room.expired)
                    XCTAssertEqual(room.timer, before)
                    XCTAssertNil(room.overlay)
                    RoomCardPosition(room).open(NativeCard.today, in: room)
                    room.sync()
                    XCTAssertEqual(room.bus.selectedWidget, NativeCard.today)
                }
            }
        }
    }

    @MainActor func testDailyTapSurvivesAutomaticCardReturnAndUsesNormalProtectionAcrossActivation() async throws {
        // Both departures start awake. Only the longer absence crosses the
        // ten-minute sleep deadline before the fresh daily reminder is tapped.
        for minutes in [5, 11] {
            for phase in TapPhase.allCases {
                try await withBackgroundReminder(.release, minutes: minutes) { room, _, tap in
                    phase.restore(room, tap: tap)
                    room.bus.passcodeSet = true
                    await self.waitFor { room.overlay == .unlock }
                    let pin = try XCTUnwrap(room.unlockTarget)
                    XCTAssertEqual(room.resting, .awake)
                    XCTAssertEqual(pin.destination, .updates)
                    XCTAssertFalse(room.settingsAllowed)
                    XCTAssertTrue(room.acceptUnlock(pin))
                    XCTAssertEqual(room.destination(for: .unlock), .updates)
                    room.closeOverlay()
                    room.sync()
                    XCTAssertNil(room.overlay)
                    XCTAssertFalse(room.acceptUnlock(pin))
                }
            }
        }
    }

    @MainActor func testDailyTapAfterSleepDeadlineCannotOverrideNewerDecisionsOrUseStaleAlerts() async throws {
        enum Block: CaseIterable { case oldDelivery, oldReceipt, denied, call, lock, card }
        for block in Block.allCases {
            try await withBackgroundReminder(.release, minutes: 11) { room, center, tap in
                let before = center.reads
                center.holdAccess = true
                let daily = try XCTUnwrap(center.scheduled.values.first { $0.kind == .release })
                TapPhase.afterInactiveAndActive.restore(room) {
                    switch block {
                    case .oldDelivery:
                        room.reminders.receive(id: daily.id, receipt: daily.receipt,
                                               delivered: Date.now.addingTimeInterval(-3601))
                    case .oldReceipt:
                        room.reminders.receive(id: daily.id, receipt: UUID(), delivered: .now)
                    default: tap()
                    }
                }
                // The schedule always checks authorization. A valid tap also
                // needs a read, which we hold until the interruption occurs.
                let stale = block == .oldDelivery || block == .oldReceipt
                let expected = stale ? 1 : 2
                XCTAssertEqual(room.reminders.hasPendingResponse, !stale)
                await self.waitFor { center.pendingReads.count == expected }
                XCTAssertNil(room.overlay)
                switch block {
                case .denied: center.status = .denied
                case .call:
                    room.bus.phoneBusy = true
                    room.bus.phoneBusy = false
                case .lock: room.protectionLost()
                case .card:
                    room.wake()
                    room.open(NativeCard.today)
                case .oldDelivery, .oldReceipt: break
                }
                let visit = room.cardVisit
                let reads = Set(center.pendingReads.keys)
                center.finishReads()
                await self.waitFor { reads.isSubset(of: center.completedReads) && !room.reminders.hasPendingResponse }
                XCTAssertEqual(center.reads, before + expected)
                if block == .lock { room.phaseChanged(.active, protectedData: true) }
                room.sync()
                XCTAssertNil(room.overlay)
                XCTAssertNil(room.unlockTarget)
                XCTAssertEqual(room.resting, block == .card ? .awake : .automatic)
                if block == .card {
                    XCTAssertEqual(room.cardVisit, visit)
                    XCTAssertEqual(room.bus.selectedWidget, NativeCard.today)
                }
            }
        }
    }

    @MainActor func testDailyReturnCannotOutlastAnInterruptionBeforeTheResponseArrives() async throws {
        enum Interruption: CaseIterable { case inactive, lock, call }
        for interruption in Interruption.allCases {
            try await withBackgroundReminder(.release, minutes: 11) { room, center, tap in
                let before = center.reads
                center.holdAccess = true
                room.phaseChanged(.active, protectedData: true)
                XCTAssertEqual(room.resting, .automatic)
                XCTAssertNil(room.overlay)
                let session = room.accessSession
                switch interruption {
                case .inactive:
                    room.phaseChanged(.inactive, protectedData: true)
                    room.phaseChanged(.active, protectedData: true)
                    XCTAssertEqual(room.accessSession, session)
                case .lock:
                    room.protectionLost()
                    room.phaseChanged(.active, protectedData: true)
                    XCTAssertNotEqual(room.accessSession, session)
                case .call:
                    room.bus.phoneBusy = true
                    room.bus.phoneBusy = false
                }
                tap()
                await self.checkScheduleOnly(room, center, after: before)
                XCTAssertEqual(room.resting, .automatic)
                XCTAssertNil(room.overlay)
            }
        }
    }

    @MainActor func testLockDuringDailyReturnRequiresFreshOwnerVerification() async throws {
        try await withBackgroundReminder(.release, minutes: 11) { room, _, tap in
            TapPhase.beforeInactive.restore(room, tap: tap)
            room.bus.passcodeSet = true
            await self.waitFor { room.overlay == .unlock }
            let first = try XCTUnwrap(room.unlockTarget)
            XCTAssertEqual(first.destination, .updates)
            room.protectionLost()
            room.phaseChanged(.active, protectedData: true)
            room.bus.passcodeSet = true
            XCTAssertNil(room.overlay)
            XCTAssertFalse(room.acceptUnlock(first))
            tap()
            await self.waitFor { room.overlay == .unlock }
            let second = try XCTUnwrap(room.unlockTarget)
            XCTAssertNotEqual(first.session, second.session)
            XCTAssertFalse(room.acceptUnlock(first))
            XCTAssertFalse(room.settingsAllowed)
            XCTAssertTrue(room.acceptUnlock(second))
            XCTAssertEqual(room.destination(for: .unlock), .updates)
        }
    }

    @MainActor func testOwnerCardChoiceDuringPermissionReadWinsAfterAutomaticCardReturn() async throws {
        for kind in [RoomReminderKind.timer, .release] {
            try await withBackgroundReminder(kind) { room, center, tap in
                center.holdAccess = true
                tap()
                room.phaseChanged(.active, protectedData: true)
                // The schedule refresh and the tap each require a permission read.
                await self.waitFor { center.pendingReads.count == 2 }
                XCTAssertEqual(room.bus.selectedWidget, NativeCard.memo)
                RoomCardPosition(room).open(NativeCard.today, in: room)
                let visit = room.cardVisit
                let reads = Set(center.pendingReads.keys)
                center.finishReads()
                await self.waitFor { reads.isSubset(of: center.completedReads) && !room.reminders.hasPendingResponse }
                room.sync()
                XCTAssertEqual(room.cardVisit, visit)
                XCTAssertEqual(room.bus.selectedWidget, NativeCard.today)
                XCTAssertNil(room.overlay)
            }
        }
    }

    @MainActor func testDailyReminderDoesNotWakeAnAlreadyRestingRoom() async throws {
        for rest in [CabinRest.automatic, .manual] {
            for minutes in [5, 11] {
                for phase in TapPhase.allCases {
                    try await withBackgroundReminder(.release, minutes: minutes, rest: rest) { room, center, tap in
                        let before = center.reads
                        center.holdAccess = true
                        phase.restore(room, tap: tap)
                        await self.checkScheduleOnly(room, center, after: before)
                        XCTAssertEqual(room.resting, rest)
                        room.wake()
                        XCTAssertNil(room.overlay)
                    }
                }
            }
        }
    }

    @MainActor func testLockAfterQueuedDailyTapInvalidatesItEvenInAnAwakeRoom() async throws {
        // No automatic card change or prior rest can account for the rejected tap.
        try await withBackgroundReminder(.release, minutes: 0) { room, center, tap in
            let visit = room.cardVisit
            let session = room.accessSession
            tap()
            room.phaseChanged(.background, protectedData: false)
            XCTAssertNotEqual(room.accessSession, session)
            let baseline = center.reads
            center.holdAccess = true
            room.phaseChanged(.active, protectedData: true)
            await self.checkScheduleOnly(room, center, after: baseline)
            XCTAssertEqual(room.cardVisit, visit)
            XCTAssertEqual(room.resting, .awake)
            XCTAssertNil(room.overlay)
            // The grant still belongs to this owner. Only a fresh tap can use it.
            tap()
            await self.waitFor { room.expectedOverlay == .updates && room.overlay != nil }
        }
    }

    @MainActor func testTimerWakeCannotCarryABlockedOrSupersededTapIntoTheRoom() async throws {
        enum Block: CaseIterable { case manual, locked, busy, stale, daily, denied, call, card, cancelled }
        for block in Block.allCases {
            let name = "MusePadTests." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let center = Center()
            let (room, timer, daily, end) = try await backgroundTimer(center, defaults: defaults, manual: block == .manual)
            defer { center.finishReads(); room.phaseChanged(.background, protectedData: true) }
            center.holdAccess = true
            let receipt = block == .stale ? UUID() : timer.receipt
            if block == .busy { room.bus.phoneBusy = true }
            room.reminders.receive(id: timer.id, receipt: receipt, delivered: end)
            if block == .busy { room.bus.phoneBusy = false }
            if block == .daily { room.reminders.receive(id: daily.id, receipt: daily.receipt, delivered: .now) }
            if block == .locked { room.phaseChanged(.background, protectedData: false) }
            room.phaseChanged(.active, protectedData: true)
            // Foreground restoration always checks the schedule. Only a valid
            // timer tap can have an additional permission read in flight.
            let inFlight = [Block.denied, .call, .card, .cancelled].contains(block)
            XCTAssertEqual(room.reminders.hasPendingResponse, inFlight)
            await waitFor { center.pendingReads.count == (inFlight ? 2 : 1) }
            switch block {
            case .denied: center.status = .denied
            case .call:
                room.bus.phoneBusy = true
                room.bus.phoneBusy = false
            case .card: room.open(NativeCard.today)
            case .cancelled: room.timer.cancel()
            default: break
            }
            let reads = Set(center.pendingReads.keys)
            center.finishReads()
            await waitFor { reads.isSubset(of: center.completedReads) && !room.reminders.hasPendingResponse }
            room.sync()
            XCTAssertEqual(room.bus.selectedWidget, block == .card ? NativeCard.today : nil)
            XCTAssertNil(room.overlay)
            if block == .manual {
                XCTAssertEqual(room.resting, .manual)
                room.wake()
                XCTAssertNil(room.bus.selectedWidget)
                XCTAssertNil(room.overlay)
            }
            XCTAssertEqual(room.releases.state, .initial)
            XCTAssertEqual(center.requests, 0)
        }
    }

    @MainActor func testDelayedNotificationCannotReplaceANewerCardOrOutlastACall() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let room = fixture(center, defaults: defaults)
        defer { center.finishReads(); room.phaseChanged(.background) }
        let service = room.reminders
        service.set(.release, enabled: true)
        await waitFor { center.scheduled.count == 1 }
        let release = try XCTUnwrap(center.scheduled.values.first)
        room.closeOverlay()
        center.holdAccess = true
        enum Change: CaseIterable { case card, call, inactive }
        for change in Change.allCases {
            let session = room.accessSession
            let id = center.reads + 1
            service.receive(id: release.id, receipt: release.receipt, delivered: .now)
            await waitFor { center.pendingReads[id] != nil }
            switch change {
            case .card:
                room.open(NativeCard.today)
                XCTAssertEqual(room.bus.selectedWidget, NativeCard.today)
            case .call:
                // No display update between the beginning and end of a call.
                room.bus.phoneBusy = true
                room.bus.phoneBusy = false
            case .inactive:
                room.foreground = false
                room.sync()
                room.foreground = true
                room.sync()
            }
            XCTAssertEqual(room.accessSession, session)
            center.finishRead(id)
            await waitFor { center.completedReads.contains(id) && !service.hasPendingResponse }
            XCTAssertNil(room.overlay)
            XCTAssertEqual(room.bus.selectedWidget, NativeCard.today)
            XCTAssertEqual(room.releases.state, .initial)
        }
    }

    @MainActor func testFirstColdNotificationWaitsForRegistrationAndStillRequiresTheOwnersPIN() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let first = fixture(center, defaults: defaults)
        first.reminders.set(.release, enabled: true)
        await waitFor { center.scheduled.count == 1 }
        let release = try XCTUnwrap(center.scheduled.values.first)
        first.phaseChanged(.background)

        let room = RoomController(defaults: defaults, notificationCenter: center, installFeatures: { _, _ in })
        defer { room.phaseChanged(.background) }
        room.reminders.receive(id: release.id, receipt: release.receipt, delivered: .now)
        room.attachWindow(UUID())
        room.bus.link.vaultAccess = .checking
        room.bus.link.status = .unpaired
        room.bus.passcodeSet = true
        room.foreground = true
        room.sync()
        XCTAssertNil(room.overlay)
        XCTAssertNil(room.unlockTarget)
        room.bus.link.vaultAccess = .ready
        room.sync()
        await waitFor { room.overlay == .unlock }
        let unlock = try XCTUnwrap(room.unlockTarget)
        XCTAssertEqual(unlock.destination, .updates)
        XCTAssertFalse(room.settingsAllowed)
        XCTAssertTrue(room.acceptUnlock(unlock))
        XCTAssertEqual(room.destination(for: .unlock), .updates)
        room.closeOverlay()
        room.sync()
        XCTAssertNil(room.overlay)
        XCTAssertFalse(room.acceptUnlock(unlock))
        XCTAssertEqual(room.releases.state, .initial)
        XCTAssertEqual(center.requests, 0)
    }

    @MainActor private func checkColdTapDuringRegistration(_ kind: RoomReminderKind, manualRest: Bool,
                                                          owner: String? = "first", tapFirst: Bool = true) async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let first = fixture(center, defaults: defaults, owner: owner)
        first.reminders.set(kind, enabled: true)
        await waitFor { first.reminders.choices[kind] != nil && first.reminders.asking == nil }
        first.closeOverlay()
        if kind == .timer {
            first.open(NativeCard.timer)
            first.timer.start(at: .now)
        }
        await waitFor { center.scheduled.values.contains { $0.kind == kind } }
        let item = try XCTUnwrap(center.scheduled.values.first { $0.kind == kind })
        let request = try XCTUnwrap(SystemRoomReminderCenter.request(for: item, at: .now))
        let raw = try XCTUnwrap(request.content.userInfo["receipt"] as? String)
        let receipt = try XCTUnwrap(UUID(uuidString: raw))
        if manualRest { first.sleep(manual: true) }
        first.phaseChanged(.background, protectedData: true)
        XCTAssertEqual(first.resting, manualRest ? .manual : .awake)
        if kind == .timer {
            var elapsed = CabinTimer()
            elapsed.start(at: Date.now.addingTimeInterval(-Double(first.timer.minutes * 60 + 5)))
            first.timer = elapsed
            XCTAssertTrue(first.timer.finished(at: .now))
        }
        XCTAssertEqual(first.reminders.choices[kind], receipt)

        // Link can publish the verified owner synchronously from the first
        // foreground update, before SwiftUI has observed the new registration.
        let room = RoomController(defaults: defaults, notificationCenter: center, installFeatures: { bus, _ in
            bus.onChange { [weak bus] conditions in
                guard conditions.foreground, let bus, bus.link.vaultAccess == .checking else { return }
                var restored = RoomLinkState()
                restored.owner = owner
                restored.status = owner == nil ? .unpaired : .reconnecting
                restored.vaultAccess = .ready
                bus.link = restored
            }
        })
        defer {
            center.finishReads()
            room.phaseChanged(.background, protectedData: true)
        }
        let delivery = first.timer.end ?? .now
        if tapFirst { room.reminders.receive(id: request.identifier, receipt: receipt, delivered: delivery) }
        room.attachWindow(UUID())
        XCTAssertFalse(room.registrationAvailable)
        let before = center.reads
        center.holdAccess = true
        room.phaseChanged(.active, protectedData: true)
        room.bus.passcodeSet = true
        if !tapFirst { room.reminders.receive(id: request.identifier, receipt: receipt, delivered: delivery) }
        XCTAssertTrue(room.registrationAvailable)
        XCTAssertFalse(room.ownerRestPending)
        XCTAssertEqual(room.bus.link.verifiedMediaOwner, owner)
        XCTAssertEqual(room.resting, manualRest ? .manual : .awake)
        XCTAssertEqual(room.expired, kind == .timer)
        XCTAssertEqual(room.reminders.choices[kind], receipt)

        // Complete the system callbacks before a second sync could restore
        // rest and hide an early transition. Every launch checks the schedule.
        XCTAssertEqual(room.reminders.hasPendingResponse, !manualRest)
        let expected = manualRest ? 1 : 2
        await waitFor { center.pendingReads.count == expected }
        let reads = Set(center.pendingReads.keys)
        center.finishReads()
        await waitFor { reads.isSubset(of: center.completedReads) && !room.reminders.hasPendingResponse }
        XCTAssertEqual(center.reads, before + expected)
        if manualRest {
            XCTAssertEqual(room.resting, .manual)
            XCTAssertEqual(room.bus.panel, .center)
            XCTAssertNil(room.bus.selectedWidget)
            XCTAssertNil(room.overlay)
            XCTAssertNil(room.unlockTarget)
            room.sync()
            XCTAssertTrue(room.bus.conditions.manualRest)
            room.wake()
            XCTAssertEqual(room.resting, .awake)
            XCTAssertEqual(room.bus.panel, .center)
            XCTAssertNil(room.bus.selectedWidget)
            XCTAssertNil(room.overlay)
            XCTAssertNil(room.unlockTarget)
        } else if kind == .timer {
            await waitFor { room.bus.selectedWidget == NativeCard.timer }
            XCTAssertEqual(room.bus.panel, .widgets)
            XCTAssertNil(room.overlay)
        } else {
            await waitFor { room.overlay == .unlock }
            let unlock = try XCTUnwrap(room.unlockTarget)
            XCTAssertEqual(unlock.destination, .updates)
            XCTAssertFalse(room.settingsAllowed)
            XCTAssertTrue(room.acceptUnlock(unlock))
            XCTAssertEqual(room.destination(for: .unlock), .updates)
        }
        XCTAssertEqual(center.requests, 0)
        XCTAssertFalse(room.bus.media.capturing || room.inConversation)
        XCTAssertEqual(room.releases.state, .initial)
    }

    @MainActor func testColdTimerTapRespectsManualRestWhenRegistrationReturnsDuringFirstSync() async throws {
        try await checkColdTapDuringRegistration(.timer, manualRest: true)
        try await checkColdTapDuringRegistration(.timer, manualRest: false)
    }

    @MainActor func testColdDailyTapRespectsManualRestWhenRegistrationReturnsDuringFirstSync() async throws {
        try await checkColdTapDuringRegistration(.release, manualRest: true)
        try await checkColdTapDuringRegistration(.release, manualRest: false)
    }

    @MainActor func testColdOfflineRemindersRespectSavedManualRestOnEitherSideOfVerification() async throws {
        for kind in [RoomReminderKind.timer, .release] {
            for tapFirst in [true, false] {
                for manual in [true, false] {
                    try await checkColdTapDuringRegistration(kind, manualRest: manual, owner: nil, tapFirst: tapFirst)
                }
            }
        }
    }

    @MainActor func testOfflineRecoveryRetiresOldTapAndAppliesRestBeforeANewTapCanNavigate() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let first = fixture(center, defaults: defaults)
        first.reminders.set(.release, enabled: true)
        await waitFor { center.scheduled.count == 1 }
        let daily = try XCTUnwrap(center.scheduled.values.first)
        first.closeOverlay()
        first.sleep(manual: true)
        first.phaseChanged(.background, protectedData: true)

        let room = RoomController(defaults: defaults, notificationCenter: center, installFeatures: { _, _ in })
        defer { center.finishReads(); room.phaseChanged(.background, protectedData: true) }
        room.reminders.receive(id: daily.id, receipt: daily.receipt, delivered: .now)
        room.attachWindow(UUID())
        room.phaseChanged(.active, protectedData: true)
        XCTAssertFalse(room.registrationAvailable)
        XCTAssertTrue(room.reminders.hasPendingResponse)
        room.bus.link.vaultAccess = .locked
        room.sync()
        XCTAssertFalse(room.reminders.hasPendingResponse)
        XCTAssertTrue(center.scheduled.isEmpty)
        XCTAssertNil(room.overlay)

        // The notification service can see successful verification before
        // the room has mounted that same local room's rest policy.
        let before = center.reads
        center.holdAccess = true
        room.bus.link.vaultAccess = .ready
        room.reminders.synchronize()
        XCTAssertTrue(room.ownerRestPending)
        let renewed = try XCTUnwrap(room.reminders.choices[.release])
        XCTAssertNotEqual(renewed, daily.receipt)
        room.reminders.receive(id: daily.id, receipt: renewed, delivered: .now)
        XCTAssertTrue(room.reminders.hasPendingResponse)
        room.sync()
        await checkScheduleOnly(room, center, after: before)
        XCTAssertEqual(room.resting, .manual)
        XCTAssertTrue(room.bus.conditions.manualRest)
        room.wake()
        XCTAssertEqual(room.resting, .awake)
        XCTAssertNil(room.overlay)
        XCTAssertEqual(center.requests, 0)
    }

    @MainActor func testColdRegistrationFailureWithdrawsOnlyRoomNotificationsAndRestoresOwnerChoices() async throws {
        for access in [LinkVaultAccess.corrupt, .locked] {
            let name = "MusePadTests." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let center = Center()
            let original = fixture(center, defaults: defaults, owner: "first")
            let date = Date.now.addingTimeInterval(3600)
            original.bus.preparationTimes = { _ in [date] }
            original.timer.start(at: .now)
            original.reminders.chooseHour(16)
            for (index, kind) in RoomReminderKind.allCases.enumerated() {
                original.reminders.set(kind, enabled: true)
                await waitFor { center.scheduled.count == index + 1 }
            }
            let prior = center.scheduled
            let release = try XCTUnwrap(prior.values.first { $0.kind == .release })
            let verified = original.bus.link
            center.delivered.formUnion(prior.keys)
            center.removed.removeAll()
            original.phaseChanged(.background)

            let room = RoomController(defaults: defaults, notificationCenter: center, installFeatures: { _, _ in })
            defer { room.phaseChanged(.background) }
            room.attachWindow(UUID())
            room.bus.preparationTimes = { _ in [date] }
            room.bus.passcodeSet = true
            room.foreground = true
            room.sync()
            room.reminders.receive(id: release.id, receipt: release.receipt, delivered: .now)
            XCTAssertEqual(room.bus.link.vaultAccess, .checking)
            XCTAssertEqual(center.scheduled, prior)
            XCTAssertTrue(center.removed.isEmpty)
            XCTAssertTrue(center.delivered.isSuperset(of: prior.keys))

            var blocked = RoomLinkState()
            blocked.vaultAccess = access
            blocked.status = .unavailable
            room.bus.link = blocked
            room.sync()
            XCTAssertTrue(center.scheduled.isEmpty)
            XCTAssertEqual(center.delivered, ["other.feature"])
            XCTAssertEqual(center.foreign, ["other.feature"])
            XCTAssertEqual(center.removed, RoomReminder.identifiers)
            XCTAssertFalse(room.reminders.choices.enabled)
            room.reminders.chooseHour(20)
            room.reminders.receive(id: release.id, receipt: release.receipt, delivered: .now)

            room.bus.link = verified
            room.sync()
            await waitFor { center.scheduled.count == prior.count }
            XCTAssertNil(room.overlay)
            XCTAssertEqual(room.reminders.choices.hour, 16)
            XCTAssertEqual(center.requests, 0)
            for item in prior.values {
                let restored = try XCTUnwrap(center.scheduled[item.id])
                XCTAssertEqual(restored.trigger, item.trigger)
                XCTAssertEqual(restored.receipt, room.reminders.choices[item.kind])
                XCTAssertNotEqual(restored.receipt, item.receipt)
            }
            let before = center.reads
            room.reminders.receive(id: release.id, receipt: release.receipt, delivered: .now)
            await waitFor { center.reads > before && !room.reminders.hasPendingResponse }
            XCTAssertNil(room.overlay)
            let renewed = try XCTUnwrap(center.scheduled[release.id])
            room.reminders.receive(id: renewed.id, receipt: renewed.receipt, delivered: .now)
            await waitFor { room.overlay == .unlock }
            XCTAssertEqual(room.expectedOverlay, .updates)
            XCTAssertFalse(room.settingsAllowed)
        }
    }

    @MainActor private func relaunch(_ center: Center, suite: String) throws -> RoomController {
        // Keep only the saved preferences and the simulated system's queue.
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return RoomController(defaults: defaults, notificationCenter: center, installFeatures: { _, _ in })
    }

    @MainActor func testConfirmedRegistrationFailureRetiresOldTapsEvenAfterRelaunch() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let original = fixture(center, defaults: defaults, owner: "first")
        let verified = original.bus.link
        let date = Date.now.addingTimeInterval(3600)
        original.bus.preparationTimes = { _ in [date] }
        original.timer.start(at: .now)
        XCTAssertTrue(original.reminders.chooseHour(17))
        for (index, kind) in RoomReminderKind.allCases.enumerated() {
            original.reminders.set(kind, enabled: true)
            await waitFor { center.scheduled.count == index + 1 }
        }
        let prior = center.scheduled
        let release = try XCTUnwrap(prior.values.first { $0.kind == .release })
        let timer = try XCTUnwrap(prior.values.first { $0.kind == .timer })
        let end = try XCTUnwrap(original.timer.end)
        center.delivered.formUnion(prior.keys)
        original.phaseChanged(.background)

        // Neither of these launches recovers. The second must leave the
        // first withdrawal intact without losing or nesting its settings.
        for failure in [LinkVaultAccess.locked, .corrupt] {
            let interrupted = try relaunch(center, suite: name)
            interrupted.attachWindow(UUID())
            interrupted.foreground = true
            interrupted.sync()
            var blocked = RoomLinkState()
            blocked.status = .unavailable
            blocked.vaultAccess = failure
            interrupted.bus.link = blocked
            XCTAssertTrue(center.scheduled.isEmpty)
            XCTAssertEqual(center.delivered, ["other.feature"])
            XCTAssertFalse(interrupted.reminders.choices.enabled)
            interrupted.phaseChanged(.background)
        }

        let restored = try relaunch(center, suite: name)
        restored.reminders.receive(id: release.id, receipt: release.receipt, delivered: .now)
        restored.attachWindow(UUID())
        restored.bus.link = verified
        restored.bus.preparationTimes = { _ in [date] }
        restored.bus.passcodeSet = true
        restored.foreground = true
        restored.sync()
        await waitFor { center.scheduled.count == prior.count }
        XCTAssertNil(restored.overlay)
        XCTAssertNil(restored.unlockTarget)
        XCTAssertEqual(restored.reminders.choices.hour, 17)
        for old in prior.values {
            let current = try XCTUnwrap(center.scheduled[old.id])
            XCTAssertEqual(current.trigger, old.trigger)
            XCTAssertEqual(current.receipt, restored.reminders.choices[old.kind])
            XCTAssertNotEqual(current.receipt, old.receipt)
        }
        // Compare the actual timer requests at their common expiry.
        let currentTimer = try XCTUnwrap(center.scheduled[timer.id])
        XCTAssertNil(RoomReminder.destination(id: timer.id, receipt: timer.receipt, delivered: end,
                                              at: end, choices: restored.reminders.choices, end: restored.timer.end))
        XCTAssertEqual(RoomReminder.destination(id: timer.id, receipt: currentTimer.receipt, delivered: end,
                                                at: end, choices: restored.reminders.choices, end: restored.timer.end), .timer)
        let reads = center.reads
        restored.reminders.receive(id: release.id, receipt: release.receipt, delivered: .now)
        await waitFor { center.reads > reads && !restored.reminders.hasPendingResponse }
        XCTAssertNil(restored.overlay)
        let current = try XCTUnwrap(center.scheduled[release.id])
        restored.phaseChanged(.background)

        // A subsequent normal launch must accept the replacement receipt.
        let normal = try relaunch(center, suite: name)
        defer { normal.phaseChanged(.background) }
        normal.reminders.receive(id: current.id, receipt: current.receipt, delivered: .now)
        normal.attachWindow(UUID())
        normal.bus.link = verified
        normal.bus.preparationTimes = { _ in [date] }
        normal.bus.passcodeSet = true
        normal.foreground = true
        normal.sync()
        await waitFor { normal.overlay == .unlock }
        XCTAssertEqual(normal.expectedOverlay, .updates)
        XCTAssertFalse(normal.settingsAllowed)
        XCTAssertEqual(normal.reminders.choices[.release], current.receipt)
        XCTAssertEqual(normal.releases.state, .initial)
        XCTAssertEqual(center.requests, 0)
        XCTAssertEqual(center.foreign, ["other.feature"])
    }

    @MainActor func testRelaunchDuringCheckingPreservesAnActiveTapAndAnExplicitCancellation() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let original = fixture(center, defaults: defaults)
        original.timer.start(at: .now)
        original.reminders.set(.timer, enabled: true)
        await waitFor { center.scheduled.count == 1 }
        original.reminders.set(.timer, enabled: false)
        XCTAssertTrue(center.scheduled.isEmpty)
        original.reminders.set(.release, enabled: true)
        await waitFor { center.scheduled.values.first?.kind == .release }
        let release = try XCTUnwrap(center.scheduled.values.first)
        center.delivered.insert(release.id)
        original.phaseChanged(.background)

        let checking = try relaunch(center, suite: name)
        checking.attachWindow(UUID())
        checking.foreground = true
        checking.sync()
        XCTAssertEqual(checking.bus.link.vaultAccess, .checking)
        checking.phaseChanged(.background)
        XCTAssertTrue(center.delivered.contains(release.id))
        XCTAssertEqual(center.scheduled[release.id], release)

        let restored = try relaunch(center, suite: name)
        defer { restored.phaseChanged(.background) }
        restored.reminders.receive(id: release.id, receipt: release.receipt, delivered: .now)
        restored.attachWindow(UUID())
        restored.bus.link.vaultAccess = .ready
        restored.bus.passcodeSet = false
        restored.foreground = true
        restored.sync()
        await waitFor { restored.overlay == .updates }
        XCTAssertEqual(restored.reminders.choices[.release], release.receipt)
        XCTAssertNil(restored.reminders.choices[.timer])
        XCTAssertEqual(center.scheduled, [release.id: release])
        XCTAssertEqual(center.requests, 0)
    }

    @MainActor func testAlreadyBlockedColdLaunchCannotTransferOrReviveGrantsAfterReset() async throws {
        for erase in [false, true] {
            let name = "MusePadTests." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let center = Center()
            let original = fixture(center, defaults: defaults, owner: "first")
            original.reminders.chooseHour(17)
            original.reminders.set(.release, enabled: true)
            await waitFor { center.scheduled.count == 1 }
            let verified = original.bus.link
            original.phaseChanged(.background)
            let room = RoomController(defaults: defaults, notificationCenter: center, installFeatures: { _, _ in })
            defer { room.phaseChanged(.background) }
            room.bus.link.status = .unavailable
            room.bus.link.vaultAccess = .corrupt
            room.attachWindow(UUID())
            room.foreground = true
            room.sync()
            XCTAssertTrue(center.scheduled.isEmpty)
            if erase {
                room.bus.discardOwner()
            } else {
                var replacement = verified
                replacement.owner = "second"
                room.bus.link = replacement
                room.sync()
                XCTAssertFalse(room.reminders.choices.enabled)
            }
            room.bus.link = verified
            room.sync()
            XCTAssertFalse(room.reminders.choices.enabled)
            XCTAssertEqual(room.reminders.choices.hour, 3)
            XCTAssertTrue(center.scheduled.isEmpty)
            XCTAssertEqual(center.foreign, ["other.feature"])
        }
    }

    @MainActor func testLateSystemAddCannotReinstateAReceiptAfterRegistrationRecovery() async throws {
        let name = "MusePadTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = Center()
        let room = fixture(center, defaults: defaults, owner: "first")
        defer { room.phaseChanged(.background); center.finishAdd() }
        center.holdAdd = true
        room.reminders.set(.release, enabled: true)
        await waitFor { center.adding != nil }
        let receipt = try XCTUnwrap(room.reminders.choices[.release])
        room.bus.link.vaultAccess = .locked
        room.bus.link.vaultAccess = .ready
        room.sync()
        let renewed = try XCTUnwrap(room.reminders.choices[.release])
        XCTAssertNotEqual(receipt, renewed)
        center.finishAdd()
        await waitFor { center.scheduled.values.first?.receipt == renewed }
        XCTAssertEqual(center.scheduled.count, 1)
        XCTAssertEqual(center.foreign, ["other.feature"])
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
