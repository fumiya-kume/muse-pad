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

#if os(iOS)
import Foundation
import MediaPlayer
import SwiftUI
import UIKit

/// A playback pause grants no authority over an externally selected queue.
/// Keep a receipt only for the exact local queue and position we paused.
struct MusicPauseReceipt {
    let owner: UUID
    let queue: UUID
    let song: UInt64
    let index: Int
    let position: Double
    let pausedAt: Double

    init?(owner: UUID, queue: UUID, song: UInt64, index: Int, position: Double,
          owned: Bool, permitted: Bool, playing: Bool, now: Double) {
        guard owned && permitted && playing, song != 0, index >= 0,
              position.isFinite, position >= 0 else { return nil }
        self.owner = owner
        self.queue = queue
        self.song = song
        self.index = index
        self.position = position
        self.pausedAt = now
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

@MainActor final class MusicDeck: ObservableObject {
    typealias Origin = MusicOrigin
    private weak var media: MuseMedia?
    private var player: MPMusicPlayerController?
    private var identity: MPMediaEntityPersistentID?
    private var selected = [MPMediaItem]()
    private var revision = UUID()
    var queueRevision: UUID { revision }
    private var listedRevision: UUID?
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
    private var phoneActive = false
    private var pause: MusicPauseReceipt?
    private var resume: Task<Void, Never>?
    private var resumeSafety = MusicResumeSafety()
    private let source = "iPad Music"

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
        player != nil && identity != nil && authorized && media?.choices.controlMusic == true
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
        listedRevision = nil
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
        resumeSafety.verifyOutput(media?.device.outputPorts ?? [], removed: removed)
    }

    func audioInterruption(began: Bool, shouldResume: Bool?) {
        resumeSafety.interruption(began: began, shouldResume: shouldResume)
    }

    private func samePause(_ receipt: MusicPauseReceipt) -> Bool {
        guard let media, let player, authorized, canControl,
              let song = player.nowPlayingItem else { return false }
        let index = player.indexOfNowPlayingItem
        guard selected.indices.contains(index), selected[index].persistentID == song.persistentID else { return false }
        return receipt.matches(owner: media.generation, queue: revision, song: song.persistentID,
                               index: index, position: player.currentPlaybackTime)
    }

    func phonePriority(_ busy: Bool) {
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
            if let pause, player?.playbackState == .paused, samePause(pause) {
                resume?.cancel()
                resume = nil
                return
            }
            discardPause()
            guard let media, let player, authorized, canControl,
                  let song = player.nowPlayingItem else { return }
            let index = player.indexOfNowPlayingItem
            let owns = selected.indices.contains(index) && selected[index].persistentID == song.persistentID
            guard let receipt = MusicPauseReceipt(owner: media.generation, queue: revision,
                    song: song.persistentID, index: index, position: player.currentPlaybackTime,
                    owned: owns, permitted: media.choices.controlMusic,
                    playing: player.playbackState == .playing, now: media.now) else { return }
            outputChanged()
            pause = receipt
            player.pause()
        } else if let pause {
            resume = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                defer { self.pause = nil; self.resume = nil; self.resumeSafety = MusicResumeSafety() }
                guard !self.phoneActive, self.pause != nil, self.samePause(pause),
                      let media = self.media, let bus = media.bus, !bus.trainingVisible, !media.conditions.manualRest,
                      self.player?.playbackState == .paused,
                      self.resumeSafety.permits(.automatic(media.device.outputPorts),
                                                phoneBusy: bus.phoneBusy || media.conditions.phoneBusy,
                                                interrupted: media.interrupted) else { return }
                self.player?.play()
            }
        }
    }

    func clear() {
        cancelConnection()
        cancelResume()
        player = nil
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
        discardQueue()
        if let bus = media?.bus {
            if bus.player != nil { bus.dismissPlayer() }
            bus.player = nil
            bus.media.playerTitle = nil
            bus.media.playing = false
        }
    }
    private func discardQueue() {
        cancelResume()
        selected.removeAll()
        echoes = MusicEchoes()
        revision = UUID()
        listedRevision = nil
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
        discardQueue()
        selected = collection.items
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
        if let pause, !samePause(pause) ||
            (time - pause.pausedAt > 0.5 && player.playbackState != .paused) {
            cancelResume()
        }
        let newState: String
        switch player.playbackState {
        case .playing: newState = "playing"
        case .paused: newState = "paused"
        case .stopped: newState = "stopped"
        case .seekingBackward, .seekingForward: newState = "buffering"
        default: newState = "unknown"
        }
        if state != newState { state = newState }
        if bus.player == nil {
            bus.player = { [weak self] in
                guard let self, self.media?.bus != nil else { return AnyView(EmptyView()) }
                return AnyView(MusicCard(deck: self))
            }
        }
        let nowPlaying = player.nowPlayingItem
        if !phoneActive && !bus.phoneBusy && !media.conditions.phoneBusy &&
            !media.interrupted && pause == nil {
            resumeSafety.observePlayback(through: playing && nowPlaying != nil ? media.device.outputPorts : [])
        } else {
            outputChanged()
        }
        let appearance = presentation.update(song: nowPlaying?.persistentID, playing: playing, at: time)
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
        playhead.observe(position: player.currentPlaybackTime, rate: Double(player.currentPlaybackRate),
                         playing: playing, at: time)
        position = playhead.position
        let length = item.playbackDuration
        duration = length.isFinite && length > 0 ? length : nil
        if !selected.isEmpty {
            let index = player.indexOfNowPlayingItem
            if selected.indices.contains(index), selected[index].persistentID == nextID, nextID != 0 {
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
        if origin == .remote { listedRevision = revision }
        return ["result": "shown", "count": selected.count]
    }

    func touch(_ command: String, choice: MusicQueueChoice? = nil) {
        guard hasCurrentOwner, let generation = media?.generation else { return }
        let queue = revision
        Task { @MainActor [weak self] in
            guard let self, let media = self.media, self.hasCurrentOwner, media.generation == generation,
                  self.revision == queue else { return }
            if let choice {
                let visible = self.showingQueue && self.canList && media.now < self.queueUntil &&
                    media.bus?.selectedWidget == NativeCard.player
                guard choice.available(in: self.revision, count: self.selected.count,
                                       showing: visible) else { return }
            }
            do { _ = try await self.perform(command, input: choice.map { ["index": $0.number] } ?? [:], origin: .touch) }
            catch {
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
        listedRevision = revision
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
        guard let item = player.nowPlayingItem else { throw RoomFailure("No active Music item.") }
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
        let liveIndex = player.indexOfNowPlayingItem
        let currentQueue = canList && selected.indices.contains(liveIndex) &&
            selected[liveIndex].persistentID == item.persistentID && item.persistentID != 0 &&
            (origin != .remote || (listedRevision == revision && permittedRead))
        let action = try MusicRequest.checked(command, input: input, permitted: permittedChange,
                                              count: selected.count, currentList: currentQueue) { index in
            let song = selected[index]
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
        let dispatch = MusicDispatch(request: action, state: state, position: player.currentPlaybackTime,
                                     before: Self.track(item), selectedID: selectedID) { request in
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
        if action == .pause {
            presentation.pause(at: media.now)
            media.bus?.media.playing = false
            externalChangePending = false
        }
        if action == .play { showingQueue = false; presentation.play() }
        if selectedID != nil { showingQueue = false }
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
                if dispatch.confirmed(player.nowPlayingItem.map { Self.track($0) }) != nil { break }
            }
        }
        refresh()
        let includeMetadata = permittedRead && (origin != .remote || media.choices.shareMusic)
        let observed = includeMetadata ? player.nowPlayingItem.map { Self.track($0) } : nil
        return dispatch.response(source: source, observed: observed)
    }

    private static func track(_ item: MPMediaItem) -> MusicTrack {
        MusicTrack(id: item.persistentID, title: item.title, artist: item.artist)
    }
}
#endif
