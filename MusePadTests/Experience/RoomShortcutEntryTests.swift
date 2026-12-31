#if os(iOS)
import AppIntents
import Combine
import XCTest
@testable import MusePad

final class RoomShortcutEntryTests: XCTestCase {
    @MainActor private final class Device {
        var now = ContinuousClock.now
        var active = true
        var accessible = true
    }

    @MainActor private final class Fixture {
        let suite: String
        let device: Device
        let defaults: UserDefaults
        let entry: RoomShortcutEntry
        let room: RoomController
        let window = UUID()

        init(owner: String? = nil, launch: RoomShortcutEntry.Target? = nil, active: Bool = true) throws {
            let state = Device()
            state.active = active
            device = state
            let name = "MusePad.Shortcuts." + UUID().uuidString
            suite = name
            let storage = try XCTUnwrap(UserDefaults(suiteName: name))
            defaults = storage
            let input = RoomShortcutEntry(now: { state.now }, protectedData: { state.accessible }, active: { state.active })
            entry = input
            if let launch { input.request(launch) }
            room = RoomController(defaults: storage, shortcuts: input, installFeatures: { _, _ in })
            room.attachWindow(window)
            let bus = room.bus
            bus.startCall = { XCTFail("A shortcut cannot start a conversation") }
            bus.setWake = { _ in XCTFail("A shortcut cannot change standby listening") }
            bus.startPairing = { _ in XCTFail("A shortcut cannot start pairing") }
            bus.link.owner = owner
            bus.link.status = owner == nil ? .unpaired : .ready
            bus.link.vaultAccess = .ready
            bus.passcodeSet = false
            room.foreground = active
            room.sync()
        }

        func finish() {
            room.phaseChanged(.background, protectedData: true)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    @MainActor func testOnlyTwoLocalDeviceAuthenticatedShortcutsAreAdvertised() {
        XCTAssertEqual(MusePadAppShortcuts.appShortcuts.count, 2)
        for policy in [ShowMusePadTimer.authenticationPolicy, ShowMusePadUpdates.authenticationPolicy] {
            guard case .requiresLocalDeviceAuthentication = policy else {
                XCTFail("A shortcut cannot rely on a remote or unauthenticated request")
                return
            }
        }
    }

    @MainActor func testColdLaunchWaitsForTheWindowAndDoesNotOperateTheTimer() throws {
        let f = try Fixture(launch: .timer, active: false)
        defer { f.finish() }
        let room = f.room
        let bus = room.bus
        let timer = room.timer
        XCTAssertNil(f.entry.offer)
        room.foreground = true
        room.sync()
        XCTAssertNil(f.entry.offer)
        f.device.active = true
        f.entry.refresh()
        let shown = try XCTUnwrap(f.entry.visible(in: room))
        XCTAssertEqual(shown.target, .timer)
        XCTAssertNil(room.overlay)
        XCTAssertEqual(bus.panel, .center)
        XCTAssertNil(bus.selectedWidget)
        XCTAssertEqual(room.timer, timer)
        XCTAssertFalse(bus.media.capturing || bus.media.inCall || bus.media.wakeListening)
        XCTAssertFalse(room.reminders.choices.enabled)
        f.entry.accept(shown.id, in: room)
        XCTAssertNil(f.entry.offer)
        XCTAssertEqual(bus.panel, .widgets)
        XCTAssertEqual(bus.selectedWidget, NativeCard.timer)
        XCTAssertEqual(room.timer, timer)
        XCTAssertFalse(bus.media.capturing || bus.media.inCall || bus.media.wakeListening)
        XCTAssertTrue(bus.lines.isEmpty)
        room.closeCard()
        f.entry.accept(shown.id, in: room)
        XCTAssertEqual(bus.panel, .center)
    }

    @MainActor func testUpdateTapUsesTheNormalPINAndNeverChecksForARelease() throws {
        let f = try Fixture(owner: "owner")
        defer { f.finish() }
        let room = f.room
        room.bus.passcodeSet = true
        room.sync()
        f.entry.request(.updates)
        let item = try XCTUnwrap(f.entry.visible(in: room))
        XCTAssertNil(room.overlay)
        XCTAssertNil(room.unlockTarget)
        f.entry.accept(item.id, in: room)
        XCTAssertEqual(room.overlay, .unlock)
        XCTAssertEqual(room.unlockTarget?.destination, .updates)
        XCTAssertFalse(room.unlocked)
        XCTAssertEqual(room.releases.state, .initial)
        room.closeOverlay()
        room.bus.passcodeSet = false
        room.sync()
        f.entry.request(.updates)
        let next = try XCTUnwrap(f.entry.visible(in: room))
        f.entry.accept(next.id, in: room)
        XCTAssertEqual(room.overlay, .updates)
        XCTAssertEqual(room.releases.state, .initial)
        XCTAssertFalse(room.reminders.choices.enabled)
        XCTAssertFalse(room.bus.media.capturing)
    }

    @MainActor func testNoReplayAfterExpiryDismissalOrReplacement() throws {
        let f = try Fixture(launch: .updates, active: false)
        defer { f.finish() }
        let room = f.room
        f.device.now = f.device.now.advanced(by: .seconds(5))
        f.device.active = true
        room.foreground = true
        room.sync()
        XCTAssertNil(f.entry.offer)
        f.entry.request(.timer)
        let original = try XCTUnwrap(f.entry.visible(in: room))
        f.device.now = f.device.now.advanced(by: .seconds(19))
        f.entry.request(.updates)
        XCTAssertEqual(f.entry.offer?.id, original.id)
        XCTAssertEqual(f.entry.offer?.target, .timer)
        f.device.now = f.device.now.advanced(by: .seconds(1))
        f.entry.accept(original.id, in: room)
        XCTAssertNil(f.entry.offer)
        XCTAssertEqual(room.bus.panel, .center)
        f.entry.request(.updates)
        let cancelled = try XCTUnwrap(f.entry.visible(in: room))
        f.entry.dismiss(cancelled.id)
        f.entry.request(.timer)
        let replacement = try XCTUnwrap(f.entry.visible(in: room))
        f.entry.accept(cancelled.id, in: room)
        f.entry.dismiss(original.id)
        XCTAssertEqual(f.entry.offer?.id, replacement.id)
        f.entry.dismiss(replacement.id)
        XCTAssertNil(room.overlay)
        XCTAssertEqual(room.bus.panel, .center)
    }

    @MainActor func testAStateChangeAndImmediateReversalCannotReviveAButton() throws {
        enum Change: CaseIterable {
            case owner, lock, passcode, phone, absent, incoming, call, prompt, browser, training
            case recording, note, sheet, rest, card, window, inactive
        }
        let f = try Fixture(owner: "owner")
        defer { f.finish() }
        let room = f.room
        let bus = room.bus
        for change in Change.allCases {
            room.sync()
            f.entry.request(.updates)
            let item = try XCTUnwrap(f.entry.visible(in: room), String(describing: change))
            switch change {
            case .owner: bus.link.owner = "other"; bus.link.owner = "owner"
            case .lock: bus.link.vaultAccess = .locked; bus.link.vaultAccess = .ready
            case .passcode: bus.passcodeSet = true; bus.passcodeSet = false
            case .phone: bus.trustedDevicePresent = true; bus.trustedDevicePresent = false
            case .absent: bus.presenceAllowed = false; bus.presenceAllowed = true
            case .incoming: bus.phoneCardVisible = true; bus.phoneCardVisible = false
            case .call: bus.media.phase = .connect; bus.media.phase = .idle
            case .prompt: bus.spokenPromptID = UUID(); bus.spokenPromptID = nil
            case .browser: bus.browserVisible = true; bus.browserVisible = false
            case .training: bus.trainingVisible = true; bus.trainingVisible = false
            case .recording: bus.media.noteRecording = true; bus.media.noteRecording = false
            case .note: bus.phoneNoticeIDs = [UUID()]; bus.phoneNoticeIDs = []
            case .sheet: room.present(.settings); room.closeOverlay()
            case .rest: room.sleep(manual: true); room.wake()
            case .card: room.move(to: .chat); room.move(to: .center)
            case .window: room.attachWindow(UUID())
            case .inactive:
                room.phaseChanged(.inactive, protectedData: true)
                room.foreground = true
            }
            f.entry.accept(item.id, in: room)
            XCTAssertNil(f.entry.offer, String(describing: change))
            XCTAssertNil(room.overlay, String(describing: change))
            XCTAssertEqual(room.displayWindow, f.window)
            XCTAssertFalse(room.unlocked)
            XCTAssertEqual(room.releases.state, .initial)
        }
    }

    @MainActor func testBusyRestingAndLockedRoomsNeverDeferAnActionUntilTheBlockerLeaves() throws {
        let f = try Fixture()
        defer { f.finish() }
        let room = f.room
        for rest in [CabinRest.automatic, .manual] {
            room.sleep(manual: rest == .manual)
            f.entry.request(.timer)
            XCTAssertEqual(room.resting, rest)
            XCTAssertNil(f.entry.offer)
            room.wake()
            XCTAssertNil(f.entry.offer)
        }
        f.device.accessible = false
        f.entry.request(.updates)
        f.device.accessible = true
        room.sync()
        XCTAssertNil(f.entry.offer)
        room.bus.phoneBusy = true
        f.entry.request(.timer)
        room.bus.phoneBusy = false
        room.sync()
        XCTAssertNil(f.entry.offer)
        room.present(.settings)
        let session = room.accessSession
        f.entry.request(.updates)
        XCTAssertEqual(room.overlay, .settings)
        XCTAssertEqual(room.accessSession, session)
        room.closeOverlay()
        room.sync()
        XCTAssertNil(f.entry.offer)
        XCTAssertEqual(room.bus.panel, .center)
        XCTAssertFalse(room.bus.media.capturing)
    }

    @MainActor func testWarmRequestCannotCrossAnOwnerChangeOrAnActualDeparture() throws {
        let f = try Fixture(owner: "owner", active: false)
        defer { f.finish() }
        f.entry.request(.timer)
        f.room.bus.link.owner = "other"
        f.room.bus.link.owner = "owner"
        f.device.active = true
        f.room.foreground = true
        f.room.sync()
        XCTAssertNil(f.entry.offer)
        f.room.phaseChanged(.inactive, protectedData: true)
        f.entry.request(.updates)
        f.room.phaseChanged(.background, protectedData: true)
        f.room.foreground = true
        f.room.sync()
        XCTAssertNil(f.entry.offer)
        XCTAssertNil(f.room.overlay)
        XCTAssertEqual(f.room.bus.panel, .center)
    }

    @MainActor func testPhonePolicyMustFinishRestoringBeforeTheEntryCanAppear() throws {
        let f = try Fixture()
        defer { f.finish() }
        let room = f.room
        room.bus.beginNoticePermissionCheck()
        room.bus.presenceAllowed = false
        room.sync()
        f.entry.request(.timer)
        XCTAssertNil(f.entry.offer)
        room.bus.presenceAllowed = true
        room.bus.finishNoticePermissionCheck(requiresPhone: false)
        room.sync()
        XCTAssertEqual(f.entry.visible(in: room)?.target, .timer)
        room.bus.presenceAllowed = false
        room.sync()
        XCTAssertNil(f.entry.offer)
        XCTAssertEqual(room.bus.panel, .center)
    }

    @MainActor func testLockDuringTheFinalTapAndAReentrantCallBothVetoNavigation() throws {
        let f = try Fixture()
        defer { f.finish() }
        let room = f.room
        f.entry.request(.timer)
        let item = try XCTUnwrap(f.entry.visible(in: room))
        f.device.accessible = false
        f.entry.accept(item.id, in: room)
        f.device.accessible = true
        XCTAssertEqual(room.bus.panel, .center)
        f.entry.request(.updates)
        let next = try XCTUnwrap(f.entry.visible(in: room))
        let interruption = f.entry.$offer.dropFirst().sink { value in
            if value == nil { room.bus.phoneBusy = true }
        }
        defer { interruption.cancel() }
        f.entry.accept(next.id, in: room)
        XCTAssertTrue(room.bus.phoneBusy)
        XCTAssertNil(room.overlay)
        XCTAssertNil(f.entry.offer)
        XCTAssertEqual(room.releases.state, .initial)
    }
}
#endif
