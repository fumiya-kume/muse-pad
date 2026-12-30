#if os(iOS)
import SwiftUI
import UIKit

@MainActor protocol BrightnessDisplay: AnyObject {
    var brightness: CGFloat { get set }
}

extension UIScreen: BrightnessDisplay {}

/// A request owns only the last level actually applied. A change by the
/// system or owner relinquishes that value, including between two shortcuts.
@MainActor final class RoomBrightness {
    private let screen: any BrightnessDisplay
    private var previous: CGFloat?
    private var applied: CGFloat?
    private var writing = false

    init(screen: any BrightnessDisplay) { self.screen = screen }

    var percent: Int { Int((screen.brightness * 100).rounded()) }

    func apply(_ percent: Int) -> Int {
        _ = checkOwnership()
        if previous == nil { previous = screen.brightness }
        writing = true
        screen.brightness = CGFloat(percent) / 100
        applied = screen.brightness
        writing = false
        return self.percent
    }

    func checkOwnership() -> Bool {
        guard !writing else { return previous != nil }
        guard let applied, abs(screen.brightness - applied) < 0.0001 else {
            previous = nil
            self.applied = nil
            return false
        }
        return previous != nil
    }

    func restore() {
        guard !writing, checkOwnership(), let value = previous else { return }
        previous = nil
        applied = nil
        writing = true
        screen.brightness = value
        writing = false
    }
}

enum BrightnessRecovery { case room, approval, unavailable }

extension RoomController {
    var brightnessRecovery: BrightnessRecovery {
        guard foreground, registrationAvailable, resting == .awake else { return .unavailable }
        switch overlay {
        case nil: return .room
        case .consent, .unlock: return .approval
        // A settings flow can present additional system sheets or pickers.
        default: return .unavailable
        }
    }

    func applyBrightness(_ percent: Int) throws -> Int {
        revealAutomaticWake()
        guard (0...100).contains(percent), brightnessAllowed, brightnessRecovery == .room,
              bus.presenceAllowed, !deciding, !bus.phoneBusy, !bus.phoneCardVisible,
              !bus.browserVisible else { throw RoomFailure("Display unavailable") }
        let actual = displayBrightness.apply(percent)
        showRestore = true
        show(cabinText("Brightness", "明るさ", "亮度", "亮度") + "  " + String(actual) + "%", seconds: 1.6)
        return actual
    }

    func reconcileBrightness() {
        guard showRestore else { return }
        if !brightnessAllowed || brightnessRecovery == .unavailable {
            restoreBrightness()
        } else if !displayBrightness.checkOwnership() {
            showRestore = false
        }
    }

    func restoreBrightness() {
        displayBrightness.restore()
        if showRestore { showRestore = false }
    }
}

struct BrightnessRecoveryButton: View {
    @EnvironmentObject var room: RoomController

    var body: some View {
        Button {
            room.restoreBrightness()
            room.touch()
        } label: {
            Label(cabinText("Restore brightness", "明るさを元に戻す", "恢复亮度", "恢復亮度"), systemImage: "sun.max.fill")
                .font(.headline).lineLimit(2).minimumScaleFactor(0.7)
                .padding(.horizontal, 18)
                .frame(maxWidth: .infinity, minHeight: 48)
                .foregroundStyle(.black)
                .background(CabinPaint.cream)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("room.restoreBrightness")
        .accessibilitySortPriority(2)
    }
}
#endif
