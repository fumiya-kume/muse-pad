import Foundation

/// Decide the caller's grants without consulting the player or its selection.
enum MusicOrigin {
    case touch, shortcut, remote

    func allowsQueue(control: Bool, share: Bool) -> Bool {
        switch self {
        case .touch: return true
        case .shortcut: return control
        case .remote: return control && share
        }
    }

    func denial(for command: String, control: Bool, share: Bool) -> RoomFailure? {
        if command == "media.show_queue" {
            return allowsQueue(control: control, share: share) ? nil : RoomFailure("Allow Music access in Settings.")
        }
        let read = command == "media.now_playing" || command == "media.queue"
        if !read && self != .touch && !control { return RoomFailure("Allow Music control in Settings.") }
        if (read || command == "media.play_item") && self == .remote && !share {
            return RoomFailure("Allow Music metadata in Settings.")
        }
        return nil
    }
}

/// Only the currently selected source can have a known queue. Seeing the
/// same first song and index later cannot establish the rest of a system
/// playlist. Replace its revision and invalidate every listing on each switch.
struct MusicOwnerQueue<Item> {
    private(set) var items: [Item] = []
    private(set) var revision = UUID()
    var listed = false

    mutating func replace(with selection: [Item] = []) {
        items = selection
        revision = UUID()
        listed = false
    }

    func matches(_ song: UInt64, index: Int, id: (Item) -> UInt64) -> Bool {
        song != 0 && items.indices.contains(index) && id(items[index]) == song
    }
}

/// A playback pause grants no authority over an externally selected queue.
/// Keep a receipt only for the exact local queue and position we paused.
struct MusicPauseReceipt {
    let owner: UUID
    let queue: UUID
    let song: UInt64
    let index: Int
    let position: Double
    let pausedAt: Double
    private let permission: UInt64?

    init?(owner: UUID, queue: UUID, song: UInt64, index: Int, position: Double,
          owned: Bool, permitted: Bool, playing: Bool, now: Double, permission: UInt64? = nil) {
        guard owned && permitted && playing, song != 0, index >= 0,
              position.isFinite, position >= 0 else { return nil }
        self.owner = owner
        self.queue = queue
        self.song = song
        self.index = index
        self.position = position
        self.pausedAt = now
        self.permission = permission
    }

    /// A phone storage error can clear "busy" while simultaneously
    /// closing the presence gate. Reopening it cannot revive this pause.
    func permitsResume(with current: UInt64?) -> Bool {
        guard let permission else { return false }
        return current == permission
    }

    func matches(owner: UUID, queue: UUID, song: UInt64, index: Int, position: Double) -> Bool {
        self.owner == owner && self.queue == queue && self.song == song && self.index == index &&
        position.isFinite && abs(position - self.position) < 0.75
    }
}

/// Retain an output only while it is known to have carried the original
/// playback. An inactive session with no visible route is not evidence of
/// continuity. A fresh explicit action never needs a past route to match.
struct MusicResumeSafety {
    enum Request {
        case explicit
        case automatic([AudioRoute.Port])
    }

    private var original: [AudioRoute.Port]?
    private var awaitingPermission = false

    mutating func observePlayback(through output: [AudioRoute.Port]) {
        guard !awaitingPermission else { return }
        original = !output.isEmpty && output.allSatisfy({ !$0.kind.isEmpty && !$0.id.isEmpty }) ? output : nil
    }

    mutating func verifyOutput(_ current: [AudioRoute.Port], removed: Bool = false) {
        if removed || current != original { original = nil }
    }

    mutating func interruption(began: Bool, shouldResume: Bool?) {
        if began {
            if awaitingPermission { original = nil }
            awaitingPermission = true
        } else {
            if !awaitingPermission || shouldResume != true { original = nil }
            awaitingPermission = false
        }
    }

    func permits(_ request: Request, phoneBusy: Bool, interrupted: Bool) -> Bool {
        guard !phoneBusy, !interrupted else { return false }
        switch request {
        case .explicit: return true
        case .automatic(let output): return !awaitingPermission && original == output
        }
    }
}

#if os(iOS)
import MediaPlayer
import SwiftUI
import UIKit

extension MusicPresentation {
    @MainActor func resumePermission(on bus: RoomBus) -> UInt64? {
        resumePermission(allowed: bus.chatAllowed && bus.conditions.foreground && !bus.conditions.manualRest,
                         revision: bus.chatPermissionRevision)
    }
}

@MainActor final class MusicDeck: ObservableObject {
    typealias Origin = MusicOrigin
    private weak var media: MuseMedia?
    private var player: MPMusicPlayerController?
    private var identity: MPMediaEntityPersistentID?
    private var known = MusicOwnerQueue<MPMediaItem>()
    private var selected: [MPMediaItem] { known.items }
    private var revision: UUID { known.revision }
    var queueRevision: UUID { revision }
    private var acceptingUntil = 0.0
    private var missingSince: Double?
    private var presentation = MusicPresentation()
    private var lastUpdate = 0.0
    private var playhead = MusicPlayhead()
    private var externalChangePending = false
    private struct PendingChange {
        let id = UUID()
        let request: MusicRequest
        let scope: MusicRequestScope
        var remote: Bool
    }
    private var switching: PendingChange?
    private var echoes = MusicEchoes()
    private var conversation = UUID()
    private var queueUntil = 0.0
    @Published private var phoneActive = false
    private var pause: MusicPauseReceipt?
    private var resume: Task<Void, Never>?
    private var resumeSafety = MusicResumeSafety()
    private var source: String { usesLocal ? "MusePad" : "iPad Music" }
    @Published private var local: LocalMusicPlayer?
    @Published private var reviewState = LocalMusicReviewState()
    var selectionInterrupted: Bool { reviewState.interrupted }
    var needsLocalTouch: Bool { local?.intent.requiresTouch == true && local?.failed == false }
    @Published private(set) var preparingLocal = false
    private var preparation: Task<Void, Never>?
    var usesLocal: Bool { local != nil }
    var offersPause: Bool { playing || (usesLocal && state == "buffering") }
    private var song: MPMediaItem? {
        if let local { return selected.indices.contains(local.index) ? selected[local.index] : nil }
        return player?.nowPlayingItem
    }
    private var songIndex: Int { local?.index ?? player?.indexOfNowPlayingItem ?? -1 }
    private var seconds: Double { local?.position ?? player?.currentPlaybackTime ?? .nan }
    private var playbackState: String {
        if let local { return local.state }
        guard let player else { return "unknown" }
        switch player.playbackState {
        case .playing: return "playing"
        case .paused: return "paused"
        case .stopped: return "stopped"
        case .seekingBackward, .seekingForward: return "buffering"
        default: return "unknown"
        }
    }
    private var musicAppActive: Bool {
        guard let player else { return true }
        switch player.playbackState {
        case .stopped, .paused: return false
        default: return true
        }
    }

    @Published var title: String?
    @Published var artist: String?
    @Published var album: String?
    @Published var artwork: UIImage?
    @Published var state = "unknown"
    @Published var duration: Double?
    @Published var position: Double?
    @Published var current: Int?
    @Published var showingQueue = false
    @Published var accessProblem: String?
    @Published var ownerBusy = false
    var playing: Bool { state == "playing" }
    var labels: MusicCardLabels {
        MusicCardLabels(selected: identity != nil, playing: playing, title: title, artist: artist,
                        queueIndex: current, queueCount: selected.count)
    }
    var hasSelection: Bool { labels.hasSelection }
    var clockPosition: Double? {
        guard let duration, let media else { return nil }
        return playhead.displayed(at: media.now, duration: duration)
    }
    var displayTitle: String { labels.title ?? "" }
    var canControl: Bool {
        player != nil && identity != nil && authorized && media?.choices.controlMusic == true &&
            local?.intent.requiresTouch != true
    }
    var canList: Bool { player != nil && missingSince == nil && labels.queueIndex != nil && !selected.isEmpty }
    var libraryPermitted: Bool { MPMediaLibrary.authorizationStatus() == .authorized }
    var selection: [MPMediaItem] { selected }
    var hasCurrentOwner: Bool { media?.hasCurrentOwner == true }
    private var connected: Bool {
        guard let media, hasCurrentOwner, media.conditions.foreground, !media.damaged else { return false }
        return media.choices.musicConnected
    }
    var authorized: Bool { connected && libraryPermitted }

    func attach(_ media: MuseMedia) { self.media = media }
    func permissionsChanged() {
        cancelPreparation()
        if media?.choices.musicConnected != true && (player != nil || local != nil) { clear() }
        known.listed = false
        if media?.choices.controlMusic != true { cancelResume() }
    }

    func newConversation() {
        switching = nil
        conversation = UUID()
        echoes = MusicEchoes()
    }

    func scope(_ media: MuseMedia) -> MusicRequestScope {
        let link = media.bus?.link ?? RoomLinkState()
        return MusicRequestScope(generation: media.generation, queue: revision, conversation: conversation,
                                 chat: link.activeChat ?? link.selection,
                                 thread: link.activeChat == nil ? link.selectionID : link.activeChatID,
                                 chatGeneration: link.chatGeneration,
                                 destinationRevision: media.bus?.shortcutDestinationRevision ?? 0,
                                 presenceRevision: media.bus?.chatPermissionRevision ?? 0,
                                 playbackRevision: media.revisions.music.playback,
                                 shortcutsRevision: media.revisions.shortcuts)
    }

    func registerCommands() {
        guard let media else { return }
        let actions = [
            "media.now_playing": "Read available current iPad Music metadata.",
            "media.play": "Resume the current selection.",
            "media.pause": "Pause the current selection.",
            "media.next": "Request the next item.",
            "media.previous": "Request the previous item.",
            "media.restart": "Return to the start of the current item.",
            "media.queue": "Read the known owner-selected queue without showing it.",
            "media.play_item": "Play a one-based item in the current known queue.",
            "media.show_queue": "Show the queue on the iPad when available."
        ]
        for key in actions.keys.sorted() {
            let required: [String: RoomCommand.Field] = key == "media.play_item"
                ? ["index": .init(.integer, "One-based queue position")] : [:]
            media.bus?.register(media.mediaCommand(key, actions[key] ?? key, required: required) { [weak self] params in
                guard let self, let media = self.media else { throw RoomFailure("Music unavailable.") }
                try media.authorizedCommand()
                return try await self.perform(key, input: params, origin: .remote)
            })
        }
    }

    private struct Connection {
        let id = UUID()
        let generation: UUID
        let owner: String
        let stillOpen: @MainActor () -> Bool
    }
    private var request: Connection?

    private var canConnect: Bool {
        guard let media, let bus = media.bus, hasCurrentOwner, !media.damaged, !media.choices.musicConnected else { return false }
        let state = media.conditions
        return state.foreground && state.authorized && state.modal && !state.pendingDecision &&
            !state.manualRest && !state.autoRest && !state.phoneBusy && !bus.phoneBusy &&
            !bus.browserVisible && !bus.phoneCardVisible && !bus.trainingVisible &&
            bus.media.invitation == nil
    }

    func beginConnection(stillOpen: @escaping @MainActor () -> Bool) -> UUID? {
        guard !ownerBusy, canConnect, stillOpen(), let media, let owner = media.owner else { return nil }
        let pending = Connection(generation: media.generation, owner: owner, stillOpen: stillOpen)
        request = pending
        ownerBusy = true
        return pending.id
    }

    func cancelConnection() {
        guard request != nil else { return }
        request = nil
        ownerBusy = false
    }

    func finishConnection(_ id: UUID, permitted: Bool) -> Bool {
        guard let pending = request, pending.id == id else { return false }
        cancelConnection()
        guard let media, canConnect, media.generation == pending.generation,
              media.owner == pending.owner, pending.stillOpen() else { return false }
        guard permitted else {
            accessProblem = cabinText("Allow Media & Apple Music in iPad Settings.",
                                      "iPadの設定でメディアとApple Musicへのアクセスを許可してください。",
                                      "请在 iPad 设置中允许访问“媒体与 Apple Music”。",
                                      "請在 iPad 設定中允許取用「媒體與 Apple Music」。")
            return false
        }
        accessProblem = nil
        media.edit {
            $0.musicConnected = true
            $0.shareMusic = false
            $0.controlMusic = false
        }
        return media.choices.musicConnected
    }

    func connect(stillOpen: @escaping @MainActor () -> Bool) {
        guard let id = beginConnection(stillOpen: stillOpen) else { return }
        MPMediaLibrary.requestAuthorization { [weak self] answer in
            Task { @MainActor in
                guard let self else { return }
                // A system permission sheet can briefly deactivate the scene.
                // Closing the settings page discards the ticket immediately.
                for _ in 0..<20 where self.request?.id == id && self.media?.conditions.foreground == false {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                if self.finishConnection(id, permitted: answer == .authorized && self.libraryPermitted) {
                    self.updateAccess()
                }
            }
        }
    }

    func disconnect() {
        media?.revoke([.connect])
        clear()
    }

    func libraryAccessRevoked() {
        guard hasCurrentOwner, media?.choices.musicConnected == true else { return }
        disconnect()
        accessProblem = cabinText("Music access revoked. Reconnect in Settings.",
                                  "ミュージックの許可が取り消されました。設定で再接続してください。",
                                  "音乐访问权限已撤销。请在设置中重新连接。", "音樂取用權限已撤銷。請在設定中重新連線。")
    }

    func updateAccess() {
        guard let media else { return }
        guard authorized else {
            if hasCurrentOwner && media.choices.musicConnected && !libraryPermitted {
                libraryAccessRevoked()
            } else if let local, hasCurrentOwner, !media.conditions.foreground, media.choices.musicConnected {
                cancelPreparation()
                cancelResume()
                local.pause(requireTouch: true)
            } else if player != nil { clear() }
            return
        }
        if player == nil {
            player = MPMusicPlayerController.systemMusicPlayer
            refresh()
        }
    }
    func cancelResume() {
        resumeSafety = MusicResumeSafety()
        discardPause()
    }

    private func discardPause() {
        resume?.cancel()
        resume = nil
        pause = nil
    }

    func outputChanged(removed: Bool = false) {
        let ports = media?.device.outputPorts ?? []
        resumeSafety.verifyOutput(ports, removed: removed)
        if removed { cancelPreparation() }
        if let local, removed || (local.routed && !local.intent.outputMatches(ports)) {
            suspendLocal()
        }
    }

    func audioInterruption(began: Bool, shouldResume: Bool?) {
        if began {
            cancelPreparation()
            // A preceding phone pause already has a precise resume receipt.
            if local != nil && pause == nil { suspendLocal() }
        }
        resumeSafety.interruption(began: began, shouldResume: shouldResume)
    }

    private var resumePermission: UInt64? {
        guard let bus = media?.bus else { return nil }
        return presentation.resumePermission(on: bus)
    }

    private func samePause(_ receipt: MusicPauseReceipt) -> Bool {
        guard receipt.permitsResume(with: resumePermission),
              let media, authorized, canControl || usesLocal, let song,
              !usesLocal || (!musicAppActive && local?.intent.requiresTouch == false) else { return false }
        let index = songIndex
        guard known.matches(song.persistentID, index: index, id: { $0.persistentID }) else { return false }
        return receipt.matches(owner: media.generation, queue: revision, song: song.persistentID,
                               index: index, position: seconds)
    }

    func phonePriority(_ busy: Bool) {
        if let pause, !pause.permitsResume(with: resumePermission) { cancelResume() }
        guard busy != phoneActive else { return }
        phoneActive = busy
        if let media {
            presentation.phone(active: busy, at: media.now)
            if busy {
                media.bus?.media.playing = false
                externalChangePending = false
            }
        }
        if busy {
            // A short gap between observations can schedule a resume.
            // Keep the original receipt only while the exact pause still holds.
            cancelPreparation()
            if let pause, playbackState == "paused", samePause(pause) {
                resume?.cancel()
                resume = nil
                return
            }
            discardPause()
            // Always silence app audio, even without remote-control consent
            // or when a track is still buffering or fading out.
            defer { local?.pause() }
            guard let media, let player, authorized, canControl || usesLocal, let song else { return }
            let index = songIndex
            let owns = known.matches(song.persistentID, index: index, id: { $0.persistentID })
            guard let receipt = MusicPauseReceipt(owner: media.generation, queue: revision,
                    song: song.persistentID, index: index, position: seconds,
                    owned: owns, permitted: usesLocal || media.choices.controlMusic,
                    playing: playbackState == "playing", now: media.now, permission: resumePermission) else { return }
            outputChanged()
            // Always pause owned playback. Unknown call state or an owner
            // pause prevents scheduling a later start, even for the same song.
            if receipt.permitsResume(with: resumePermission) { pause = receipt }
            if !usesLocal { player.pause() }
        } else if let pause {
            resume = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                defer { self.pause = nil; self.resume = nil; self.resumeSafety = MusicResumeSafety() }
                guard !self.phoneActive, self.pause != nil, self.samePause(pause),
                      let media = self.media, let bus = media.bus, !bus.trainingVisible, !media.conditions.manualRest,
                      self.playbackState == "paused",
                      self.resumeSafety.permits(.automatic(media.device.outputPorts),
                                                phoneBusy: bus.phoneBusy || media.conditions.phoneBusy,
                                                interrupted: media.interrupted) else { return }
                if let local = self.local {
                    try? self.startLocal(local, at: pause.index, touch: false)
                } else {
                    self.player?.play()
                }
            }
        }
    }

    func clear() {
        cancelConnection()
        cancelPreparation(interrupted: false)
        reviewState = LocalMusicReviewState()
        local?.close()
        local = nil
        player = nil
        resetSelection()
        if let bus = media?.bus {
            if bus.player != nil { bus.dismissPlayer() }
            bus.player = nil
        }
    }

    private func resetSelection(with items: [MPMediaItem] = []) {
        identity = nil
        title = nil
        artist = nil
        album = nil
        artwork = nil
        position = nil
        duration = nil
        state = "unknown"
        missingSince = nil
        presentation = MusicPresentation()
        playhead = MusicPlayhead()
        if phoneActive, let media { presentation.phone(active: true, at: media.now) }
        externalChangePending = false
        switching = nil
        accessProblem = nil
        discardQueue(replacingWith: items)
        if let bus = media?.bus {
            bus.media.playerTitle = nil
            bus.media.playing = false
        }
    }
    private func discardQueue(replacingWith items: [MPMediaItem] = []) {
        cancelResume()
        known.replace(with: items)
        echoes = MusicEchoes()
        current = nil
        showingQueue = false
        acceptingUntil = 0
    }

    /// Only reached after an explicit second confirmation in the visible picker.
    func replace(with collection: MPMediaItemCollection, owner: UUID) {
        guard authorized, let media,
              resumeSafety.permits(.explicit, phoneBusy: media.bus?.phoneBusy != false || media.conditions.phoneBusy,
                                   interrupted: media.interrupted),
              media.generation == owner, let player,
              media.conditions.authorized, !collection.items.isEmpty,
              collection.items.allSatisfy({ !$0.isCloudItem && $0.mediaType.contains(.music) }) else {
            accessProblem = cabinText("Choose music available on this iPad.", "このiPadで利用できる曲を選んでください。",
                 "请选择此 iPad 上可用的音乐。", "請選擇此 iPad 上可用的音樂。")
            return
        }
        cancelPreparation(interrupted: false)
        reviewState = LocalMusicReviewState()
        if let local {
            local.close()
            self.local = nil
            resetSelection(with: collection.items)
        } else {
            discardQueue(replacingWith: collection.items)
            presentation.play()
        }
        acceptingUntil = media.now + 3
        player.setQueue(with: collection)
        player.play()
        externalChangePending = true
        accessProblem = nil
        refresh()
    }

    func refreshIfDue(now: Double) {
        guard player != nil, now >= lastUpdate + 0.4 else { return }
        if !authorized { updateAccess(); return }
        refresh()
    }
    func refresh() {
        guard let media, let bus = media.bus, let player, authorized else { return }
        let time = media.now
        lastUpdate = time
        if let local {
            if musicAppActive {
                if local.routed || pause != nil { suspendLocal() }
            } else if local.routed && (local.failed || song.map({ !local.available($0, at: local.index) }) != false) {
                suspendLocal()
                reportUnavailable()
            } else if local.routed && !local.intent.outputMatches(media.device.outputPorts) {
                suspendLocal()
            }
        }
        if let pause, !samePause(pause) ||
            (time - pause.pausedAt > 0.5 && playbackState != "paused") {
            cancelResume()
        }
        let newState = playbackState
        if state != newState { state = newState }
        if bus.player == nil {
            bus.player = { [weak self] in
                guard let self, let media = self.media, media.bus != nil else { return AnyView(EmptyView()) }
                return AnyView(MusicCard(deck: self, media: media))
            }
        }
        let nowPlaying = song
        if !phoneActive && !bus.phoneBusy && !media.conditions.phoneBusy &&
            !media.interrupted && pause == nil {
            resumeSafety.observePlayback(through: playing && nowPlaying != nil ? media.device.outputPorts : [])
        } else {
            outputChanged()
        }
        let appearance = presentation.update(song: nowPlaying?.persistentID, playing: playing, at: time,
                                             paused: state == "paused" || state == "stopped")
        let motion = appearance.motion && !bus.phoneBusy && !media.conditions.phoneBusy
        if bus.media.playing != motion { bus.media.playing = motion }
        if appearance.relinquishFocus { bus.dismissPlayer() }
        guard let item = nowPlaying else {
            if missingSince == nil { missingSince = time }
            position = nil
            duration = nil
            playhead = MusicPlayhead()
            if time - (missingSince ?? time) >= 3 && (identity != nil || !selected.isEmpty) {
                identity = nil
                title = nil
                artist = nil
                album = nil
                artwork = nil
                discardQueue()
                bus.media.playerTitle = nil
            }
            return
        }
        missingSince = nil
        let nextID = item.persistentID
        let songChanged = identity != nextID || title != item.title || artist != item.artist
        if songChanged {
            title = item.title
            artist = item.artist
            album = item.albumTitle
            identity = nextID
            artwork = item.artwork?.image(at: CGSize(width: 500, height: 500))
        }
        if songChanged { playhead = MusicPlayhead() }
        playhead.observe(position: seconds, rate: local?.rate ?? Double(player.currentPlaybackRate),
                         playing: playing, at: time)
        position = playhead.position
        let length = item.playbackDuration
        duration = length.isFinite && length > 0 ? length : nil
        if !selected.isEmpty {
            let index = songIndex
            if known.matches(nextID, index: index, id: { $0.persistentID }) {
                if current != index + 1 { current = index + 1 }
                acceptingUntil = 0
            } else if time > acceptingUntil {
                discardQueue()
            } else { current = nil }
        }
        if showingQueue && time >= queueUntil { showingQueue = false }
        let label = [displayTitle, labels.artist].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let strip: String? = appearance.allowAutomaticFocus ? label : nil
        if bus.media.playerTitle != strip { bus.media.playerTitle = strip }
        let automatic = songChanged || appearance.resumed || externalChangePending
        externalChangePending = false
        if appearance.allowAutomaticFocus && automatic && !showingQueue { spotlight(touch: false) }
    }

    func spotlight(touch: Bool) {
        guard let media, let bus = media.bus, bus.player != nil, !bus.phoneBusy, !media.conditions.phoneBusy else { return }
        let duration = showingQueue ? 60 : (media.call != nil ? (touch ? 20 : 8) : 15)
        if touch {
            guard bus.requestMusic(duration) else { return }
            if showingQueue { queueUntil = media.now + 60 }
        } else if !showingQueue {
            bus.spotlightMusic?(duration)
        }
    }

    func toggleQueue() {
        guard canList else { return }
        if showingQueue { showingQueue = false; spotlight(touch: true) }
        else { _ = try? presentQueue(origin: .touch) }
    }

    private func commandPlayer(_ command: String, origin: Origin) throws -> (MuseMedia, MPMusicPlayerController) {
        guard let media, connected else {
            updateAccess()
            throw RoomFailure("Connect Music in Settings.")
        }
        // Even opening the system player refreshes its selection. A denial
        // must be independent of that selection, including an empty player.
        if let denial = origin.denial(for: command, control: media.choices.controlMusic, share: media.choices.shareMusic) {
            if !libraryPermitted { libraryAccessRevoked() }
            throw denial
        }
        updateAccess()
        guard authorized, let player else { throw RoomFailure("Connect Music in Settings.") }
        guard resumeSafety.permits(.explicit, phoneBusy: media.bus?.phoneBusy != false || media.conditions.phoneBusy,
                                   interrupted: media.interrupted) else { throw RoomFailure("Another call has audio priority.") }
        return (media, player)
    }

    func presentQueue(origin: Origin) throws -> RoomCommand.Object {
        let (media, _) = try commandPlayer("media.show_queue", origin: origin)
        guard let bus = media.bus else { throw RoomFailure("Connect Music in Settings.") }
        refresh()
        guard canList else {
            var missing = queue()
            missing["already_done"] = true
            return missing
        }
        guard bus.player != nil, bus.requestMusic(60) else { throw RoomFailure("Player display busy.") }
        showingQueue = true
        queueUntil = media.now + 60
        if origin == .remote { known.listed = true }
        return ["result": "shown", "count": selected.count]
    }

    func touch(_ command: String, choice: MusicQueueChoice? = nil) {
        guard hasCurrentOwner, let generation = media?.generation else { return }
        let queue = revision
        let session = local?.intent.actionSession
        // Even during a call, a deliberate control on the card supersedes
        // our own previous decision to resume automatically.
        if pause != nil { cancelResume() }
        if command == "media.pause", let media {
            // A call can be published before the task below starts.
            presentation.pause(at: media.now)
            media.bus?.media.playing = false
        }
        Task { @MainActor [weak self] in
            guard let self, let media = self.media, self.hasCurrentOwner, media.generation == generation,
                  self.revision == queue, self.local?.intent.actionSession == session else { return }
            if self.usesLocal, command != "media.pause", let reason = self.localPlaybackRestriction {
                media.bus?.notify(reason.message())
                return
            }
            if let choice {
                let visible = self.showingQueue && self.canList && media.now < self.queueUntil &&
                    media.bus?.selectedWidget == NativeCard.player
                guard choice.available(in: self.revision, count: self.selected.count,
                                       showing: visible) else { return }
            }
            do { _ = try await self.perform(command, input: choice.map { ["index": $0.number] } ?? [:], origin: .touch) }
            catch {
                guard self.hasCurrentOwner, media.generation == generation, self.revision == queue else { return }
                if self.usesLocal, let reason = self.localPlaybackRestriction {
                    media.bus?.notify(reason.message())
                    return
                }
                self.media?.bus?.notify(cabinText("Music control unavailable. Check the queue.",
                                                "ミュージックを操作できません。再生リストを確認してください。",
                 "无法控制音乐。请检查播放队列。", "無法控制音樂。請檢查播放佇列。"))
            }
        }
    }

    private func metadata() -> RoomCommand.Object {
        var output: RoomCommand.Object = [:]
        output["title"] = title
        output["artist"] = artist
        return output
    }
    private func queue() -> RoomCommand.Object {
        guard canList, let current else {
            return ["available": false, "count": 0, "items": [RoomCommand.Object](),
                    "note": "Only the current item is known. Select a list on the iPad."]
        }
        known.listed = true
        let rows = MusicQueueWindow.rows(total: selected.count, current: current).map { number -> RoomCommand.Object in
            let item = selected[number - 1]
            var row: RoomCommand.Object = ["index": number, "title": item.title ?? "",
                                           "current": current == number]
            row["artist"] = item.artist
            return row
        }
        return ["available": true, "count": selected.count, "current_index": current, "items": rows]
    }

    /// The player may still be changing tracks for the preceding step. A
    /// retired spoken request must not resume after this asynchronous wait.
    static func waitForTrackChange(pending: @MainActor () -> Bool,
                                   active: (@MainActor () -> Bool)?,
                                   pause: @MainActor () async throws -> Void = {
                                       try await Task.sleep(for: .milliseconds(50))
                                   }) async throws {
        for _ in 0..<45 {
            guard active?() != false else { throw CancellationError() }
            if !pending() { return }
            try await pause()
        }
        guard active?() != false else { throw CancellationError() }
    }

    func perform(_ command: String, input: RoomCommand.Object, origin: Origin,
                 active: (@MainActor () -> Bool)? = nil) async throws -> RoomCommand.Object {
        guard active?() != false else { throw CancellationError() }
        if command == "media.show_queue" { return try presentQueue(origin: origin) }
        let (media, player) = try commandPlayer(command, origin: origin)
        let permittedRead = origin != .remote || media.choices.shareMusic
        let permittedChange = origin == .touch || media.choices.controlMusic
        refresh()
        if command == "media.queue" {
            guard permittedRead else { throw RoomFailure("Allow Music metadata in Settings.") }
            return queue()
        }
        guard let item = song else { throw RoomFailure("No active Music item.") }
        if command == "media.now_playing" {
            guard permittedRead else { throw RoomFailure("Allow Music metadata in Settings.") }
            var output = metadata()
            output["source"] = source
            output["album"] = album
            output["state"] = state
            output["queue_size"] = canList ? selected.count : 0
            output["has_art"] = artwork != nil
            output["position_seconds"] = position
            output["duration_seconds"] = duration
            return output
        }
        let liveIndex = songIndex
        let currentQueue = canList && known.matches(item.persistentID, index: liveIndex, id: { $0.persistentID }) &&
            (origin != .remote || (known.listed && permittedRead))
        let action = try MusicRequest.checked(command, input: input, permitted: permittedChange,
                                              count: selected.count, currentList: currentQueue) { index in
            let song = selected[index]
            if let local { return local.available(song, at: index) }
            return !song.isCloudItem && song.persistentID != 0 && song.mediaType.contains(.music)
        }
        let context = scope(media)
        if origin == .remote && echoes.consume(action, scope: context, now: media.now) {
            return ["source": source, "result": "already done on the device", "already_done": true]
        }
        // A remote track change may already be dispatched while the player
        // is still reporting the old title. Count that action only once.
        if let pending = switching, origin == .shortcut {
            if pending.remote, pending.request == action, pending.scope == context {
                switching?.remote = false
                return ["source": source, "result": "already dispatched", "already_done": true]
            }
            // A different saved step must wait its turn and revalidate.
            try await Self.waitForTrackChange(pending: { self.switching?.id == pending.id }, active: active)
            guard switching == nil, context == scope(media), media.canCall, media.call == nil,
                  !Task.isCancelled, media.choices.shortcuts.enabled else {
                throw RoomFailure("Music control session changed.")
            }
            return try await perform(command, input: input, origin: origin, active: active)
        }
        guard switching == nil || origin == .touch else { throw RoomFailure("Previous Music change pending.") }
        cancelResume()
        let token = media.generation
        let selectedID: UInt64?
        if case .item(let index) = action { selectedID = selected[index - 1].persistentID }
        else { selectedID = nil }
        if action == .pause {
            presentation.pause(at: media.now)
            media.bus?.media.playing = false
            externalChangePending = false
        }
        let dispatch = try MusicDispatch(request: action, state: state, position: seconds,
                                         before: Self.track(item), selectedID: selectedID) { request in
            cancelPreparation()
            if let local {
                try dispatchLocal(request, to: local, touch: origin == .touch)
                return
            }
            switch request {
            case .play: player.play()
            case .pause: player.pause()
            case .next: player.skipToNextItem()
            case .previous: player.skipToPreviousItem()
            case .restart: player.currentPlaybackTime = 0
            case .item(let index):
                player.nowPlayingItem = selected[index - 1]
                player.play()
            }
        }
        if action == .play || selectedID != nil { showingQueue = false; presentation.play() }
        if origin != .remote && dispatch.outcome == .sent {
            echoes.dispatchedLocally(action, scope: context, now: media.now)
        }
        if command == "media.pause" && origin != .touch {
            if let bus = media.bus { (bus.dismissPausedPlayer ?? bus.dismissPlayer)() }
        } else { spotlight(touch: origin == .touch) }
        if dispatch.changesItem && origin != .touch {
            let pending = PendingChange(request: action, scope: context, remote: origin == .remote)
            switching = pending
            defer { if switching?.id == pending.id { switching = nil } }
            for _ in 0..<20 {
                try await Task.sleep(nanoseconds: 100_000_000)
                guard media.generation == token, media.owner == media.bus?.link.owner, authorized,
                      active?() != false, switching?.id == pending.id, scope(media) == context,
                      media.bus?.phoneBusy == false, !media.conditions.phoneBusy, !media.interrupted,
                      origin == .touch || media.choices.controlMusic else {
                    throw RoomFailure("Music permission or session changed.")
                }
                if dispatch.confirmed(song.map { Self.track($0) }) != nil { break }
            }
        }
        refresh()
        let includeMetadata = permittedRead && (origin != .remote || media.choices.shareMusic)
        let observed = includeMetadata ? song.map { Self.track($0) } : nil
        return dispatch.response(source: source, observed: observed)
    }

    private static func track(_ item: MPMediaItem) -> MusicTrack {
        MusicTrack(id: item.persistentID, title: item.title, artist: item.artist)
    }
}

// MARK: - Owner-selected in-app playback

extension MusicDeck {
    private func restriction(settings: Bool) -> LocalMusicRestriction? {
        guard authorized, let media, let bus = media.bus else { return .access }
        return LocalMusicRestriction.current(on: bus, phoneActive: phoneActive,
                                             interrupted: media.interrupted, settings: settings)
    }

    private var localAllowed: Bool { restriction(settings: false) == nil }

    var localPlaybackRestriction: LocalMusicRestriction? {
        restriction(settings: false) ?? (musicAppActive ? .systemMusic : nil)
    }

    var localCardRestriction: LocalMusicRestriction? {
        // Keep an explicit pause available. During a phone call a deliberate
        // touch on the card can still cancel our pending automatic resume.
        guard usesLocal, !offersPause, pause == nil else { return nil }
        return localPlaybackRestriction
    }

    var localReturnRestriction: LocalMusicRestriction? {
        restriction(settings: true) ?? (player == nil ? .access : nil)
    }

    var localChoiceRestriction: LocalMusicRestriction? {
        localReturnRestriction ?? (musicAppActive ? .systemMusic : nil)
    }

    func beginLocalReview() -> LocalMusicReview? {
        guard !preparingLocal, localChoiceRestriction == nil, let media, let bus = media.bus else { return nil }
        return reviewState.begin(generation: media.generation, presence: bus.chatPermissionRevision)
    }

    func reviewing(_ review: LocalMusicReview) -> Bool {
        guard reviewState.current == review, let media, review.matches(media) else { return false }
        return localChoiceRestriction == nil
    }

    func validateLocalReview() {
        if let review = reviewState.current, !reviewing(review) { cancelPreparation() }
    }

    func finishReview(_ review: LocalMusicReview, interrupted: Bool = false) {
        guard reviewState.current == review else { return }
        reviewState.finish(review, interrupted: interrupted)
    }

    func cancelPreparation(interrupted: Bool = true) {
        if let review = reviewState.current { finishReview(review, interrupted: interrupted) }
        guard preparingLocal else { return }
        preparation?.cancel()
        preparation = nil
        preparingLocal = false
    }

    func suspendPlaybackAccess(foreground: Bool) {
        suspendLocal()
        guard !usesLocal else { return }
        // During a foreground gap Music can replace every item after the
        // current one without a visible item or playback state change.
        if !foreground && !selected.isEmpty { discardQueue() }
        else { cancelResume() }
    }

    func suspendLocal() {
        cancelPreparation()
        guard let local else { return }
        cancelResume()
        local.pause(requireTouch: true)
        if state != "paused" { state = "paused" }
    }

    private func reportUnavailable() {
        let message = cabinText("Choose playable, unprotected songs stored on this iPad.",
            "このiPadに保存された、保護されていない再生可能な曲を選んでください。",
            "请选择保存在此 iPad 上、未受保护且可播放的歌曲。",
            "請選擇儲存在此 iPad 上、未受保護且可播放的歌曲。")
        accessProblem = message
        media?.bus?.notify(message)
    }

    /// The picker is the sole source of items. Validate the whole selection
    /// before stopping the existing player. A failed or cancelled preparation
    /// cannot partially replace a queue or later take over the audio session.
    func chooseLocal(_ selection: MPMediaItemCollection, review: LocalMusicReview,
                     stillOpen: @escaping @MainActor () -> Bool) {
        guard !preparingLocal else { return }
        guard reviewing(review), stillOpen(), !selection.items.isEmpty else {
            finishReview(review, interrupted: true)
            return
        }
        let queue = revision
        let items = selection.items
        let output = media?.device.outputPorts
        accessProblem = nil
        preparingLocal = true
        preparation = Task { @MainActor [weak self] in
            defer {
                if !Task.isCancelled {
                    // A lost output, owner decision or expired presence can
                    // invalidate a check even without a cancellation event.
                    self?.finishReview(review, interrupted: true)
                    self?.preparation = nil
                    self?.preparingLocal = false
                }
            }
            @MainActor func current() -> Bool {
                guard !Task.isCancelled, let self else { return false }
                return self.revision == queue && self.reviewing(review) && stillOpen() &&
                    self.media?.device.outputPorts == output
            }
            do {
                var assets: [LocalMusicAsset] = []
                for item in items {
                    guard current() else { return }
                    assets.append(try await LocalMusicAsset(item))
                }
                guard current(), let self, let media = self.media, let first = items.first else { return }
                let source = LocalMusicPlayer(assets: assets)
                source.didFinish = { [weak self, weak source] in
                    guard let self, let source, self.local === source else { return }
                    self.finished(source)
                }
                try source.play(index: 0, item: first, device: media.device, touch: true)
                self.finishReview(review)
                self.local?.close()
                self.resetSelection(with: items)
                self.local = source
                self.refresh()
            } catch {
                if current() {
                    self?.finishReview(review)
                    self?.reportUnavailable()
                }
            }
        }
    }

    /// Returning to Music is a separate owner action. Never start it or
    /// replace its queue, even when our local selection became unplayable.
    func showMusicApp(owner: UUID) {
        guard media?.generation == owner, localReturnRestriction == nil, let local else { return }
        cancelPreparation(interrupted: false)
        reviewState = LocalMusicReviewState()
        local.close()
        self.local = nil
        // Music exposes its current item, not a verifiable system queue.
        resetSelection()
        refresh()
    }

    private func startLocal(_ source: LocalMusicPlayer, at index: Int, touch: Bool,
                            restart: Bool = false) throws {
        guard local === source, localAllowed, !musicAppActive, let media, selected.indices.contains(index),
              !source.routed || source.intent.outputMatches(media.device.outputPorts) else {
            throw RoomFailure("Local music unavailable.")
        }
        try source.play(index: index, item: selected[index], device: media.device, touch: touch, restart: restart)
    }

    private func dispatchLocal(_ request: MusicRequest, to source: LocalMusicPlayer, touch: Bool) throws {
        guard let index = LocalMusicSelection.destination(request, current: source.index, count: selected.count)
        else { throw RoomFailure("No neighboring item in the selected queue.") }
        if request == .pause {
            source.pause(gently: true)
            return
        }
        guard source.intent.permitsStart(touch: touch), source.available(selected[index], at: index) else {
            throw RoomFailure("Check the selected song and resume on this iPad.")
        }
        switch request {
        case .restart: source.rewind()
        case .next, .previous:
            if source.intent.requested {
                try startLocal(source, at: index, touch: touch)
            } else {
                source.selectPaused(index)
            }
        case .play, .item: try startLocal(source, at: index, touch: touch, restart: request != .play)
        case .pause: break
        }
    }

    private func finished(_ source: LocalMusicPlayer) {
        guard source.intent.requested else { return }
        guard authorized else { updateAccess(); return }
        guard localAllowed, !musicAppActive, source.intent.outputMatches(media?.device.outputPorts ?? []) else {
            suspendLocal()
            return
        }
        if let index = LocalMusicSelection.destination(.next, current: source.index, count: selected.count) {
            do { try startLocal(source, at: index, touch: false) }
            catch { suspendLocal(); reportUnavailable() }
        } else {
            source.pause()
        }
        refresh()
    }
}
#endif
