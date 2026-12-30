import Foundation

/// Only executable transport actions participate in duplicate checks. An
/// index refers to one revision of an owner-selected, currently playable list.
enum MusicRequest: Equatable {
    case play, pause, next, previous, restart, item(Int)

    static func checked(_ command: String, input: [String: Any], permitted: Bool,
                        count: Int, currentList: Bool, playable: (Int) -> Bool) throws -> MusicRequest {
        guard permitted else { throw RoomFailure("Allow Music control in Settings.") }
        if command == "media.play_item" {
            guard input.count == 1, let index = AudioInput.integer(input["index"]),
                  currentList, index > 0, index <= count else {
                throw RoomFailure("Read the current queue and choose a valid index.")
            }
            guard playable(index - 1) else { throw RoomFailure("Item unavailable.") }
            return .item(index)
        }
        guard input.isEmpty else { throw RoomFailure("This Music action takes no parameters.") }
        switch command {
        case "media.play": return .play
        case "media.pause": return .pause
        case "media.next": return .next
        case "media.previous": return .previous
        case "media.restart": return .restart
        default: throw RoomFailure("Music control unsupported.")
        }
    }
}

struct MusicRequestScope: Equatable {
    let generation: UUID
    let queue: UUID
    let conversation: UUID
    let chat: String
    var thread: UUID? = nil
    var chatGeneration: UInt64 = 0
    var destinationRevision: UInt64 = 0
    var presenceRevision: UInt64 = 0
    var playbackRevision: UInt64 = 0
    var shortcutsRevision: UInt64 = 0
}

/// Each local dispatch can account for at most one remote echo. A repeated
/// button press always dispatches, and a read never consumes a receipt.
struct MusicEchoes {
    private struct Receipt {
        let change: MusicRequest
        let scope: MusicRequestScope
        let time: Double
    }
    private var receipts = [Receipt]()

    private mutating func retainRecent(in scope: MusicRequestScope, now: Double) {
        receipts.removeAll { $0.scope != scope || now < $0.time || now - $0.time >= 6 }
    }

    mutating func dispatchedLocally(_ action: MusicRequest, scope: MusicRequestScope, now: Double) {
        retainRecent(in: scope, now: now)
        if receipts.count == 32 { receipts.removeFirst() }
        receipts.append(Receipt(change: action, scope: scope, time: now))
    }

    mutating func consume(_ action: MusicRequest, scope: MusicRequestScope, now: Double) -> Bool {
        retainRecent(in: scope, now: now)
        guard let found = receipts.firstIndex(where: { $0.change == action }) else { return false }
        receipts.remove(at: found)
        return true
    }
}
