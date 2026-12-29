/// Room coordinates follow the physical panorama. A swipe to the left reveals the right panel.
enum RoomPage: Int, CaseIterable, Equatable {
    case widgets = -1
    case center
    case conversation

    func swiped(dx: Double, dy: Double, width: Double) -> Self {
        let threshold = max(36, min(100, width * 0.1))
        guard width > 0, abs(dx) >= threshold, abs(dx) > 1.25 * abs(dy) else { return self }
        return Self(rawValue: rawValue + (dx < 0 ? 1 : -1)) ?? self
    }
}

enum RoomPhase: String, Equatable {
    case idle, connect, listen, think, speak, sleep, music
}

/// All deadlines use the same monotonic uptime supplied by the app.
/// Pausing for an overlay, an active conversation or a hidden scene takes precedence.
struct StandbyTimer {
    enum Action: Equatable { case center, sleep }

    private(set) var touchedAt: Double = 0
    private(set) var panelExpiresAt: Double?

    mutating func touch(at now: Double, panelSeconds: Double = 60) {
        touchedAt = now
        panelExpiresAt = now + max(1, panelSeconds)
    }

    mutating func due(at now: Double, page: RoomPage, sleepMinutes: Int, busy: Bool) -> Action? {
        guard !busy else {
            touch(at: now)
            return nil
        }
        if sleepMinutes > 0, now - touchedAt >= Double(sleepMinutes) * 60 {
            panelExpiresAt = nil
            return .sleep
        }
        if page != .center, let deadline = panelExpiresAt, now >= deadline {
            panelExpiresAt = nil
            return .center
        }
        return nil
    }
}
