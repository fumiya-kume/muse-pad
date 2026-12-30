#if os(iOS)
import XCTest
import UIKit
@testable import MusePad

@MainActor private final class TestBrightnessDisplay: BrightnessDisplay {
    var brightness: CGFloat = 0.73
}

final class BrightnessRecoveryTests: XCTestCase {
    @MainActor private func withRoom(_ body: (RoomController, TestBrightnessDisplay) throws -> Void) throws {
        let suite = "BrightnessTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let display = TestBrightnessDisplay()
        let room = RoomController(display: display, defaults: defaults)
        room.foreground = true
        room.bus.link.vaultAccess = .ready
        room.bus.link.owner = "display-owner"
        room.bus.link.status = .ready
        room.brightnessAllowed = true
        // Model the phone archive read separately from room foregrounding.
        // Never start real services or touch the simulator's own brightness.
        XCTAssertFalse(room.bus.presenceAllowed)
        XCTAssertThrowsError(try room.applyBrightness(0))
        XCTAssertEqual(display.brightness, 0.73)
        PhonePriority.apply(PhoneArchive(owner: "display-owner"), liveProof: false, busy: false, to: room.bus)
        XCTAssertTrue(room.bus.presenceAllowed)
        try body(room, display)
    }

    @MainActor func testRepeatingABrightnessChoiceKeepsTheGrantButRevocationRetiresAnOldShortcut() throws {
        try withRoom { room, display in
            let media = MuseMedia(bus: room.bus)
            let original = ShortcutRequestScope(media)
            room.brightnessAllowed = true
            XCTAssertEqual(ShortcutRequestScope(media), original)
            room.brightnessAllowed = false
            room.brightnessAllowed = true
            XCTAssertNotEqual(ShortcutRequestScope(media), original)
            XCTAssertEqual(display.brightness, 0.73)
        }
    }

    @MainActor func testZeroLeavesARecoveryActionAboveEverySupportedForegroundSurface() throws {
        enum Surface: CaseIterable { case conversation, phone, browser, prompt, unlock, approval }
        for surface in Surface.allCases {
            try withRoom { room, display in
                let set = try XCTUnwrap(room.bus.setBrightness)
                let initial = display.brightness
                XCTAssertEqual(try set(0), 0)
                XCTAssertEqual(display.brightness, 0)
                switch surface {
                case .conversation: room.bus.media.phase = .listen
                case .phone: room.bus.phoneCardVisible = true; room.bus.phoneBusy = true
                case .browser: room.bus.browserVisible = true
                case .prompt: room.bus.phonePromptVisible = true
                case .unlock: room.overlay = .unlock
                case .approval: room.overlay = .consent
                }
                room.reconcileBrightness()
                XCTAssertTrue(room.showRestore)
                let inSheet = surface == .unlock || surface == .approval
                XCTAssertEqual(room.brightnessRecovery, inSheet ? .approval : .room)
                if surface != .conversation { XCTAssertThrowsError(try set(10)) }
                room.restoreBrightness()
                XCTAssertEqual(display.brightness, initial)
                XCTAssertFalse(room.showRestore)
            }
        }
    }

    @MainActor func testSystemOverrideBecomesTheBaselineOfTheNextRequest() throws {
        try withRoom { room, display in
            let set = try XCTUnwrap(room.bus.setBrightness)
            _ = try set(10)
            _ = try set(20)
            room.restoreBrightness()
            XCTAssertEqual(display.brightness, 0.73)
            _ = try set(10)
            display.brightness = 0.11
            room.reconcileBrightness()
            XCTAssertFalse(room.showRestore)
            room.restoreBrightness()
            XCTAssertEqual(display.brightness, 0.11)
            _ = try set(30)
            display.brightness = 0.65
            _ = try set(0)
            room.restoreBrightness()
            XCTAssertEqual(display.brightness, 0.65)
        }
    }

    @MainActor func testUnreachableRecoveryAndRevocationRestoreAndRejectAdjustments() throws {
        enum Exit: CaseIterable { case settings, rest, inactive, revoke, vault }
        for exit in Exit.allCases {
            try withRoom { room, display in
                let set = try XCTUnwrap(room.bus.setBrightness)
                XCTAssertThrowsError(try set(-1))
                XCTAssertThrowsError(try set(101))
                _ = try set(0)
                switch exit {
                case .settings: room.overlay = .settings
                case .rest: room.resting = .manual
                case .inactive: room.foreground = false
                case .revoke: room.brightnessAllowed = false
                case .vault: room.bus.link.vaultAccess = .locked
                }
                room.reconcileBrightness()
                XCTAssertFalse(room.showRestore)
                XCTAssertEqual(display.brightness, 0.73)
                XCTAssertThrowsError(try set(4))
                XCTAssertEqual(display.brightness, 0.73)
            }
        }
    }

    @MainActor func testForegroundExitNeverUndoesTheOwnersInterveningAdjustment() throws {
        try withRoom { room, display in
            let set = try XCTUnwrap(room.bus.setBrightness)
            _ = try set(0)
            display.brightness = 0.59
            room.phaseChanged(.background)
            XCTAssertEqual(display.brightness, 0.59)
            XCTAssertFalse(room.showRestore)
            XCTAssertThrowsError(try set(0))
        }
    }
}
#endif
