#if os(iOS)
import SwiftUI
import AVFoundation

/// The account view supplies its own circular mask and keeps its still beneath this layer.
struct ContentAvatarClip: View {
    let url: URL
    let active: Bool
    @EnvironmentObject private var bus: RoomBus

    var body: some View {
        if bus.link.vaultAccess == .ready, bus.link.owner != nil, bus.link.avatarVideo == url,
           bus.conditions.foreground {
            SilentPanorama(url: url, movie: true, active: active, request: nil, maximum: 1024) { _ in }
                .id(url)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct RoomPanorama: View {
    let size: CGSize
    let panel: RoomPanel
    let asset: RoomAsset
    let url: URL
    let active: Bool
    let request: UUID?
    let finished: (Bool) -> Void
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let pan = PanoramaFrame(width: size.width, height: size.height, panel: panel,
                                aspect: asset.pixels?.ratio ?? 2)
        let longest = min(CGFloat(SpacePixels.displayLimit), max(pan.width, pan.height) * displayScale)
        SilentPanorama(url: url, movie: asset.kind == .video, active: active, request: request,
                       maximum: Int(longest.rounded(.up)), finished: finished)
            .frame(width: pan.width, height: pan.height)
            .offset(x: pan.offsetX, y: pan.offsetY)
    }
}

private struct SilentPanorama: UIViewRepresentable {
    let url: URL
    let movie: Bool
    let active: Bool
    let request: UUID?
    let maximum: Int
    let finished: (Bool) -> Void

    func makeUIView(context: Context) -> CanvasSurface { CanvasSurface(frame: .zero) }

    func updateUIView(_ view: CanvasSurface, context: Context) {
        view.configure(self)
    }

    static func dismantleUIView(_ view: CanvasSurface, coordinator: ()) {
        view.discard()
    }
}

@MainActor private final class CanvasSurface: UIView {
    private let picture = CALayer()
    private let video = AVPlayerLayer()
    private var player: AVPlayer?
    private var renderer: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var source: SilentPanorama?
    private var cycle = UUID()
    private var lastMaximum = 0
    private var loopCount = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        isUserInteractionEnabled = false
        picture.contentsGravity = .resizeAspectFill
        layer.addSublayer(picture)
        video.videoGravity = .resizeAspectFill
        layer.addSublayer(video)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.frame = bounds
        video.frame = bounds
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stop() }
        else if let source, source.active, renderer == nil { load(source) }
    }

    func configure(_ change: SilentPanorama) {
        let needsReload = source?.url != change.url || source?.request != change.request ||
            source?.active != change.active || (!change.movie && change.maximum > lastMaximum + 192)
        source = change
        guard needsReload else { return }
        stop()
        if window != nil, change.active { load(change) }
    }

    func discard() {
        source = nil
        stop()
        picture.contents = nil
    }

    private func stop() {
        cycle = UUID()
        renderer?.cancel()
        renderer = nil
        watchdog?.cancel()
        watchdog = nil
        loopCount = 0
        NotificationCenter.default.removeObserver(self)
        player?.pause()
        video.player = nil
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    private func load(_ change: SilentPanorama) {
        let id = cycle
        lastMaximum = change.maximum
        renderer = Task { [weak self] in
            do {
                if !change.movie {
                    let image = await RoomPictures.image(change.url, maximum: change.maximum)
                    guard let self, self.cycle == id, !Task.isCancelled else { return }
                    guard let image else { self.done(false); return }
                    self.display(image)
                    return
                }
                let track = try await RoomPictures.silentTrack(change.url)
                try Task.checkCancellation()
                let first = AVAssetImageGenerator(asset: track)
                first.appliesPreferredTrackTransform = true
                let bound = CGFloat(min(change.maximum, 2048))
                first.maximumSize = CGSize(width: bound, height: bound)
                let frame = try await first.image(at: .zero)
                guard let self, self.cycle == id, !Task.isCancelled else { return }
                self.display(frame.image)
                self.start(AVPlayerItem(asset: track), id: id)
            } catch {
                guard let self, self.cycle == id, !Task.isCancelled else { return }
                self.done(false)
            }
        }
    }

    private func display(_ image: CGImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.contents = image
        CATransaction.commit()
    }

    private func start(_ item: AVPlayerItem, id: UUID) {
        let player = AVPlayer(playerItem: item)
        self.player = player
        player.isMuted = true
        player.volume = 0
        player.allowsExternalPlayback = false
        player.usesExternalPlaybackWhileExternalScreenIsActive = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        player.actionAtItemEnd = .pause
        video.player = player
        NotificationCenter.default.addObserver(self, selector: #selector(ended(_:)),
                                               name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        NotificationCenter.default.addObserver(self, selector: #selector(failed(_:)),
                                               name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
        NotificationCenter.default.addObserver(self, selector: #selector(failed(_:)),
                                               name: AVPlayerItem.playbackStalledNotification, object: item)
        player.play()
        watchdog = Task { [weak self] in
            var prior = -1.0
            var loops = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, self.cycle == id, let player = self.player, let url = self.source?.url else { return }
                let position = player.currentTime().seconds
                guard player.status != .failed, player.currentItem?.status != .failed,
                      FileManager.default.fileExists(atPath: url.path),
                      loops != self.loopCount || !position.isFinite || abs(position - prior) > 0.001 else {
                    self.done(false)
                    return
                }
                prior = position.isFinite ? position : 0
                loops = self.loopCount
            }
        }
    }

    @objc nonisolated private func ended(_ notification: Notification) {
        guard let item = notification.object as? AVPlayerItem else { return }
        Task { @MainActor [weak self, weak item] in
            guard let self, let item, let player = self.player, player.currentItem === item else { return }
            if self.source?.request != nil { self.done(true); return }
            let id = self.cycle
            self.loopCount += 1
            let reset = await player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            guard self.cycle == id else { return }
            if reset { player.play() } else { self.done(false) }
        }
    }

    @objc nonisolated private func failed(_ notification: Notification) {
        guard let item = notification.object as? AVPlayerItem else { return }
        Task { @MainActor [weak self, weak item] in
            guard let self, let item, self.player?.currentItem === item else { return }
            self.done(false)
        }
    }

    private func done(_ naturalEnd: Bool) {
        let callback = source?.finished
        stop()
        callback?(naturalEnd)
    }
}
#endif
