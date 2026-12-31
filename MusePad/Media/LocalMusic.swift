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
/// The picker, confirmation and preparation are one owner action. A phone
/// reconnect cannot validate the selection made before it went away.
struct LocalMusicReview: Equatable {
    let id = UUID()
    let generation: UUID
    let presence: UInt64

    @MainActor func matches(_ media: MuseMedia) -> Bool {
        guard media.hasCurrentOwner, let bus = media.bus else { return false }
        return generation == media.generation && bus.chatAllowed && presence == bus.chatPermissionRevision
    }
}

struct LocalMusicReviewState {
    private(set) var current: LocalMusicReview?
    private(set) var interrupted = false

    mutating func begin(generation: UUID, presence: UInt64) -> LocalMusicReview? {
        guard current == nil else { return nil }
        let review = LocalMusicReview(generation: generation, presence: presence)
        current = review
        interrupted = false
        return review
    }

    mutating func finish(_ review: LocalMusicReview, interrupted: Bool) {
        guard current == review else { return }
        current = nil
        self.interrupted = interrupted
    }
}

enum LocalMusicRestriction: CaseIterable {
    case access, phone, call, audio, rest, settings, systemMusic

    @MainActor static func current(on bus: RoomBus, phoneActive: Bool, interrupted: Bool,
                                   settings: Bool) -> Self? {
        let state = bus.conditions
        if state.phoneBusy || bus.phoneBusy || phoneActive { return .call }
        if state.manualRest || (settings && state.autoRest) { return .rest }
        if !bus.chatAllowed { return .phone }
        if interrupted || bus.trainingVisible { return .audio }
        if settings && (!state.modal || !state.authorized || state.pendingDecision) { return .settings }
        return nil
    }

    func message(in language: CabinLanguage = .current) -> String {
        switch self {
        case .access:
            return language.select("Check Music access in Settings.", "設定でミュージックへのアクセスを確認してください。",
                                   "请在设置中检查音乐访问权限。", "請在設定中檢查音樂取用權限。")
        case .phone:
            return language.select("MusePad playback is unavailable. Check Settings → Phone. If an iPhone is required, pair or reconnect it.",
                                   "MusePad内で再生できません。設定の「スマートフォン」を確認し、iPhoneが必須の場合は登録または再接続してください。",
                                   "无法在 MusePad 中播放。请查看“设置”中的“手机”。如需 iPhone，请配对或重新连接。",
                                   "無法在 MusePad 中播放。請查看「設定」中的「手機」。若需要 iPhone，請配對或重新連線。")
        case .call:
            return language.select("Try again after the call ends.", "通話が終わってから再度お試しください。",
                                   "请在通话结束后重试。", "請在通話結束後再試。")
        case .audio:
            return language.select("Try again when audio is available.", "音声が使えるようになったら再度お試しください。",
                                   "请在音频可用后重试。", "請在音訊可用後再試。")
        case .rest:
            return language.select("Wake the room before playing music in MusePad.",
                                   "MusePad内で再生するには、部屋の休止を解除してください。",
                                   "请先唤醒房间，再在 MusePad 中播放音乐。", "請先喚醒房間，再於 MusePad 中播放音樂。")
        case .settings:
            return language.select("Return to the room and reopen Music settings.",
                                   "部屋に戻り、もう一度ミュージックの設定を開いてください。",
                                   "请返回房间并重新打开音乐设置。", "請返回房間並重新開啟音樂設定。")
        case .systemMusic:
            return language.select("Pause Music before starting playback in MusePad.",
                                   "MusePad内で再生するには、先にミュージックを一時停止してください。",
                                   "请先暂停“音乐”，再在 MusePad 中播放。", "請先暫停「音樂」，再於 MusePad 中播放。")
        }
    }

    static func manualResume(in language: CabinLanguage = .current) -> String {
        language.select("To resume, check the audio output and tap Play on the player card.",
                        "再開するには出力先を確認し、プレーヤーのカードで「再生」をタップしてください。",
                        "要继续播放，请检查音频输出并轻点播放器卡片上的“播放”。",
                        "若要繼續播放，請檢查音訊輸出並點一下播放器卡片上的「播放」。")
    }

    static func interruptedSelection(in language: CabinLanguage = .current) -> String {
        language.select("Selection interrupted. When ready, choose songs again and confirm playback.",
                        "選曲を中断しました。利用できるようになったら曲を選び直し、再生を確認してください。",
                        "选曲已中断。恢复后请重新选曲并确认播放。", "選曲已中斷。恢復後請重新選曲並確認播放。")
    }
}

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
