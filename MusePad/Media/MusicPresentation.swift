import Foundation

/// A system interruption, an intentional pause and an idle card have
/// different consequences. Elapsed times use the same monotonic clock.
struct MusicPresentation {
    struct State: Equatable {
        let motion: Bool
        let allowAutomaticFocus: Bool
        let resumed: Bool
        let relinquishFocus: Bool
    }

    private var talking = false
    private var phoneEnded: Double?
    private var earlySong: UInt64?
    private var lastPlaying = -Double.infinity
    private var pausedAt: Double?
    private var pausedFocusExpired = false
    private var requestedPauseUntil = -Double.infinity
    private var visiblePlayback = false
    private enum OwnerPause { case none, requested, observed }
    private var ownerPause = OwnerPause.none

    /// The animation grace period cannot authorize playback. Keep the
    /// owner's pause until an explicit play or a real stop followed by
    /// fresh, unambiguous playback outside the phone interruption.
    func resumePermission(allowed: Bool, revision: UInt64) -> UInt64? {
        allowed && ownerPause == .none ? revision : nil
    }

    mutating func phone(active: Bool, at time: Double) {
        guard talking != active else { return }
        talking = active
        phoneEnded = active ? nil : time
        earlySong = nil
        lastPlaying = -.infinity
        visiblePlayback = false
    }

    mutating func pause(at time: Double) {
        // A player command can precede the Music app's status change.
        ownerPause = .requested
        requestedPauseUntil = time + 2
        lastPlaying = -.infinity
        visiblePlayback = false
        if pausedAt == nil { pausedAt = time }
    }

    mutating func play() {
        ownerPause = .none
        requestedPauseUntil = -.infinity
        pausedAt = nil
        pausedFocusExpired = false
    }

    mutating func update(song: UInt64?, playing: Bool, at time: Double, paused: Bool = false) -> State {
        if paused && !playing && ownerPause == .requested { ownerPause = .observed }
        if !playing { requestedPauseUntil = -.infinity }
        var blocked = talking || time < requestedPauseUntil
        if let end = phoneEnded {
            if time - end < 3 {
                earlySong = playing ? song : nil
                blocked = true
            } else if time - end < 6, playing, earlySong != nil, earlySong == song {
                blocked = true
            } else {
                phoneEnded = nil
                earlySong = nil
            }
        }
        let active = playing && song != nil && !blocked
        if active {
            if ownerPause == .observed { ownerPause = .none }
            lastPlaying = time
            pausedAt = nil
            pausedFocusExpired = false
        } else if pausedAt == nil { pausedAt = time }
        let expired = pausedAt.map { time - $0 >= 120 } ?? false
        let next = State(motion: !blocked && time - lastPlaying < 4,
                         allowAutomaticFocus: !blocked && !expired,
                         resumed: active && !visiblePlayback,
                         relinquishFocus: expired && !pausedFocusExpired)
        visiblePlayback = active
        pausedFocusExpired = expired
        return next
    }
}

/// Every observation replaces the anchor, including seeks and changes of
/// speed. Never estimate a speed from successive positions or old titles.
struct MusicPlayhead: Equatable {
    private(set) var position: Double?
    private var observed = 0.0
    private var rate = 0.0

    mutating func observe(position: Double, rate: Double, playing: Bool, at time: Double) {
        self.position = position.isFinite && position >= 0 ? position : nil
        self.rate = playing && rate.isFinite && rate > 0 ? rate : 0
        observed = time
    }

    func displayed(at time: Double, duration: Double) -> Double? {
        guard let position, duration.isFinite, duration > 0 else { return nil }
        let interval = min(0.5, max(0, time - observed))
        return min(duration, position + interval * rate)
    }
}

/// View data never substitutes the device name, an empty artist row or
/// a made-up queue index for unavailable metadata.
struct MusicCardLabels: Equatable {
    let title: String?
    let artist: String?
    let queueIndex: Int?
    var hasSelection: Bool { title != nil }

    init(selected: Bool, playing: Bool, title: String?, artist: String?, queueIndex: Int?, queueCount: Int,
         language: CabinLanguage = .current) {
        guard selected else {
            self.title = nil
            self.artist = nil
            self.queueIndex = nil
            return
        }
        func available(_ text: String?) -> String? {
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return text
        }
        self.title = available(title) ?? (playing
            ? language.select("Playing", "再生中", "正在播放", "播放中")
            : language.select("Song information unavailable", "曲名を取得できません", "无法获取曲名", "無法取得曲名"))
        self.artist = available(artist)
        self.queueIndex = queueIndex.flatMap { $0 > 0 && $0 <= queueCount ? $0 : nil }
    }
}
