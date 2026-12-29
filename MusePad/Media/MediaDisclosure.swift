import Foundation

/// Re-enabling a permission does not make an old, queued result current.
struct MusicPermissions {
    private(set) var sharing: UInt64 = 0
    private(set) var playback: UInt64 = 0

    mutating func change(connection: Bool, sharing: Bool, playback: Bool) {
        if connection || sharing { self.sharing &+= 1 }
        if connection || playback { self.playback &+= 1 }
    }
}

struct MusicDisclosure {
    private let sharing: UInt64?
    private let control: UInt64?
    private let queue: UUID?

    init(command: String, result: RoomCommand.Object, permissions: MusicPermissions, queue: UUID) {
        let read = command == "media.now_playing" || command == "media.queue"
        let list = command == "media.play_item" || command == "media.show_queue"
        let includesNames = result["title"] != nil || result["artist"] != nil
        sharing = read || list || includesNames ? permissions.sharing : nil
        control = read ? nil : permissions.playback
        self.queue = command == "media.queue" && AudioInput.bool(result["available"]) == true ? queue : nil
    }

    func permits(_ current: MusicPermissions, queue: UUID, connected: Bool,
                 library: Bool, sharing: Bool, playback: Bool) -> Bool {
        guard connected && library else { return false }
        if let expected = self.sharing, !sharing || current.sharing != expected { return false }
        if let control, !playback || current.playback != control { return false }
        if let expected = self.queue, expected != queue { return false }
        return true
    }
}

#if os(iOS)
import UIKit

/// Keep revisions, never copies of biometric data or voice samples, while a
/// command waits for its slot in the authenticated response stream.
struct MediaRevisions {
    var music = MusicPermissions()
    var volume: UInt64 = 0
    var shortcuts: UInt64 = 0
    var wake: UInt64 = 0
    var invitation: UInt64 = 0
    var equipment: UInt64 = 0

    mutating func change(from old: MediaChoices, to next: MediaChoices) {
        music.change(connection: old.musicConnected != next.musicConnected,
                     sharing: old.shareMusic != next.shareMusic,
                     playback: old.controlMusic != next.controlMusic)
        if old.allowVolume != next.allowVolume { volume &+= 1 }
        if old.shortcuts != next.shortcuts { shortcuts &+= 1 }
        if old.enabled != next.enabled { invitation &+= 1 }
        if old.method != next.method || old.personalText != next.personalText ||
            old.trained?.digest != next.trained?.digest || old.trained?.label != next.trained?.label ||
            old.enrollment?.id != next.enrollment?.id || old.enrollment?.transfer != next.enrollment?.transfer ||
            old.declinedTransfer != next.declinedTransfer {
            wake &+= 1
        }
    }
}

extension MuseMedia {
    /// The owner and permissions precede the action. Receipts that describe
    /// changed data use its post-action revision (for example quick.remove).
    func mediaCommand(_ name: String, _ description: String, required: [String: RoomCommand.Field] = [:],
                      timeoutMS: Int = 30_000, run: @escaping RoomCommand.Handler) -> RoomCommand {
        RoomCommand(protected: name, description, required: required, timeoutMS: timeoutMS) {
            [weak self] input in
            guard let self, let owner = self.owner else { throw RoomFailure("Paired session unavailable.") }
            try self.authorizedCommand()
            let original = self.generation
            let granted = self.revisions
            let presence = self.bus.chatPermissionRevision
            let decision = self.training?.decision
            let progress = self.training?.progress
            var result = try await run(input)
            let completed = self.revisions
            let music: MusicDisclosure?
            if name.hasPrefix("media.") {
                // A control can succeed while its optional metadata grant is
                // withdrawn. Preserve the result and discard the private labels.
                if granted.music.sharing != completed.music.sharing,
                   ["media.play", "media.pause", "media.restart", "media.next", "media.previous"].contains(name) {
                    result.removeValue(forKey: "title")
                    result.removeValue(forKey: "artist")
                }
                music = MusicDisclosure(command: name, result: result, permissions: granted.music,
                                        queue: self.music.queueRevision)
            } else { music = nil }
            return RoomReply(result, authorized: { [weak self, weak bus = self.bus, weak enrollment = self.training] in
                guard let self, let bus, self.owner == owner, bus.link.owner == owner, self.generation == original,
                      self.conditions.owner == owner, self.conditions.foreground, self.conditions.linked,
                      self.conditions.ready, self.bus.link.status == .ready, !self.damaged,
                      UIApplication.shared.isProtectedDataAvailable else { return false }
                let current = self.revisions
                if let music {
                    return music.permits(current.music, queue: self.music.queueRevision,
                                         connected: self.choices.musicConnected, library: self.music.libraryPermitted,
                                         sharing: self.choices.shareMusic, playback: self.choices.controlMusic)
                }
                switch name {
                case "audio.set_volume": return self.choices.allowVolume && current.volume == granted.volume
                case "quick.list": return current.shortcuts == granted.shortcuts
                case "quick.add", "quick.remove": return current.shortcuts == completed.shortcuts
                case "wakeword.status":
                    return current.wake == granted.wake && self.training?.decision == decision &&
                        self.training?.progress == progress
                case "wakeword.record":
                    return enrollment != nil && self.training === enrollment &&
                        current.equipment == granted.equipment && self.trainerReady && DeviceAudio.microphoneGranted &&
                        self.bus.chatAllowed && self.bus.chatPermissionRevision == presence
                case "wakeword.add":
                    return current.wake == completed.wake && self.choices.trained != nil
                case "muserooms.call":
                    // Accepting an invitation starts a call. Never require the
                    // invitation card to remain open or the room to be idle.
                    return self.choices.enabled && current.invitation == granted.invitation &&
                        self.bus.chatAllowed && self.bus.chatPermissionRevision == presence
                case "wakeword.send", "wakeword.delete_recordings", "sound.play", "sound.speak":
                    return true
                default: return false
                }
            })
        }
    }
}
#endif
