import Foundation

/// Admission is limited to the URL vended by the owner's selected Music
/// item. A catalog identifier is never a substitute for a playable URL.
enum LocalMusicSelection {
    static func permits(id: UInt64, music: Bool, cloud: Bool, protected: Bool, url: URL?) -> Bool {
        guard id != 0, music, !cloud, !protected, let url else { return false }
        return localURL(url)
    }

    static func localURL(_ url: URL) -> Bool {
        guard url.baseURL == nil else { return false }
        if url.isFileURL { return (url.host ?? "").isEmpty && url.path.hasPrefix("/") }
        return url.scheme?.lowercased() == "ipod-library" && !url.path.isEmpty
    }

    /// Nothing beyond the ends of this queue is implied by the selection.
    static func destination(_ request: MusicRequest, current: Int, count: Int) -> Int? {
        guard current >= 0, current < count else { return nil }
        switch request {
        case .next: return current + 1 < count ? current + 1 : nil
        case .previous: return current > 0 ? current - 1 : nil
        case .item(let number): return number > 0 && number <= count ? number - 1 : nil
        case .play, .pause, .restart: return current
        }
    }
}

/// The queue can stay visible after an interruption without granting a
/// shortcut, a delayed end event or an old phone receipt permission to play.
struct LocalMusicIntent {
    private(set) var requested = false
    private(set) var requiresTouch = false
    private(set) var actionSession = UUID()
    private var output: [AudioRoute.Port] = []

    func permitsStart(touch: Bool) -> Bool { touch || !requiresTouch }

    mutating func start(on ports: [AudioRoute.Port]) {
        output = ports
        requested = true
        requiresTouch = false
    }

    func outputMatches(_ ports: [AudioRoute.Port]) -> Bool {
        !output.isEmpty && output == ports
    }

    mutating func pause(requireTouch: Bool) {
        requested = false
        if requireTouch {
            actionSession = UUID()
            requiresTouch = true
        }
    }
}

#if os(iOS)
import AVFoundation
import MediaPlayer

/// The URL and asset live only as long as the confirmed in-memory queue.
@MainActor struct LocalMusicAsset {
    let id: UInt64
    let asset: AVURLAsset

    private static func eligibleURL(_ item: MPMediaItem) -> URL? {
        guard !item.hasProtectedAsset, !item.isCloudItem else { return nil }
        let url = item.assetURL
        return LocalMusicSelection.permits(id: item.persistentID, music: item.mediaType.contains(.music),
            cloud: item.isCloudItem, protected: item.hasProtectedAsset, url: url) ? url : nil
    }

    init(_ item: MPMediaItem) async throws {
        guard let url = Self.eligibleURL(item) else { throw RoomFailure("Choose local, unprotected audio.") }
        asset = try await Self.checkedAudio(at: url)
        id = item.persistentID
    }

    static func checkedAudio(at url: URL) async throws -> AVURLAsset {
        guard LocalMusicSelection.localURL(url) else { throw RoomFailure("Local audio unavailable.") }
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetAllowsCellularAccessKey: false,
            AVURLAssetAllowsExpensiveNetworkAccessKey: false,
            AVURLAssetAllowsConstrainedNetworkAccessKey: false
        ])
        let (playable, protected) = try await asset.load(.isPlayable, .hasProtectedContent)
        guard playable, !protected else { throw RoomFailure("Local audio unavailable.") }
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let video = try await asset.loadTracks(withMediaType: .video)
        guard !audio.isEmpty, video.isEmpty else {
            throw RoomFailure("Local audio unavailable.")
        }
        return asset
    }

    func matches(_ item: MPMediaItem) -> Bool {
        item.persistentID == id && Self.eligibleURL(item) == asset.url
    }
}

private final class LocalMusicEndWatch {
    private let observer: NSObjectProtocol
    init(item: AVPlayerItem, ended: @escaping @MainActor () -> Void) {
        observer = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                                         object: item, queue: .main) { _ in
            MainActor.assumeIsolated { ended() }
        }
    }
    deinit { NotificationCenter.default.removeObserver(observer) }
}

/// AVPlayer never owns the audio session or a Music queue. Only MusicDeck
/// may advance to another verified item, including at natural completion.
@MainActor final class LocalMusicPlayer {
    private let assets: [LocalMusicAsset]
    private let player = AVPlayer()
    private weak var device: DeviceAudio?
    private var watch: LocalMusicEndWatch?
    private var fade: Task<Void, Never>?
    private var level: Float = 0
    private var envelope: Float = 1
    private var ended = false
    private(set) var intent = LocalMusicIntent()
    private(set) var index = 0
    var didFinish: (@MainActor () -> Void)?

    init(assets: [LocalMusicAsset]) {
        self.assets = assets
        player.allowsExternalPlayback = false
        player.actionAtItemEnd = .pause
        player.volume = 0
    }

    var routed: Bool { device != nil }
    var position: Double { player.currentTime().seconds }
    var rate: Double { Double(player.rate) }
    var failed: Bool { player.status == .failed || player.currentItem?.status == .failed }
    var state: String {
        if failed { return "error" }
        guard intent.requested else { return "paused" }
        switch player.timeControlStatus {
        case .playing: return "playing"
        case .waitingToPlayAtSpecifiedRate: return "buffering"
        case .paused: return "paused"
        @unknown default: return "unknown"
        }
    }

    func available(_ item: MPMediaItem, at index: Int) -> Bool {
        assets.indices.contains(index) && assets[index].matches(item)
    }

    func setLevel(_ value: Float) {
        level = value
        player.volume = value * envelope
    }

    func play(index: Int, item: MPMediaItem, device: DeviceAudio, touch: Bool,
              restart: Bool = false) throws {
        guard intent.permitsStart(touch: touch), available(item, at: index), player.status != .failed else {
            throw RoomFailure("Choose available local music on this iPad.")
        }
        let ports = try device.acquireMusic(self)
        self.device = device
        fade?.cancel()
        fade = nil
        envelope = 1
        player.volume = level
        if self.index != index || restart || ended || player.currentItem == nil || failed {
            install(index)
        }
        intent.start(on: ports)
        player.play()
    }

    func selectPaused(_ index: Int) {
        pause()
        install(index)
    }

    private func install(_ index: Int) {
        let next = AVPlayerItem(asset: assets[index].asset)
        self.index = index
        ended = false
        watch = LocalMusicEndWatch(item: next) { [weak self, weak next] in
            guard let self, let next, self.player.currentItem === next else { return }
            self.ended = true
            if self.intent.requested { self.didFinish?() }
        }
        player.replaceCurrentItem(with: next)
    }

    func rewind() {
        ended = false
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// An explicit pause updates the controls immediately and fades our own
    /// stream only. Any loss of authority or audio priority wins synchronously.
    func pause(requireTouch: Bool = false, gently: Bool = false) {
        fade?.cancel()
        fade = nil
        intent.pause(requireTouch: requireTouch)
        guard gently, player.timeControlStatus == .playing, level > 0 else {
            silence()
            return
        }
        fade = Task { @MainActor [weak self] in
            for step in 1...20 {
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.envelope = Float(20 - step) / 20
                self.player.volume = self.level * self.envelope
            }
            self?.silence()
        }
    }

    private func silence() {
        player.volume = 0
        player.pause()
        device?.releaseMusic(self)
        device = nil
        fade = nil
    }

    func close() {
        pause(requireTouch: true)
        didFinish = nil
        watch = nil
        player.replaceCurrentItem(with: nil)
    }
}
#endif
