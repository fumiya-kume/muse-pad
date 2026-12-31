import Foundation

/// Read identity and display text together. Neither a cached title nor a
/// library identifier belongs in a response about a different track.
struct MusicTrack: Equatable {
    let id: UInt64
    let title: String?
    let artist: String?
}

/// One validated request can dispatch once. Subsequent observations only
/// decide whether the system player's new title is safe to report.
struct MusicDispatch {
    enum Outcome: String {
        case sent
        case unchanged = "already in requested state"
        case beginning = "already at the start"
    }

    let request: MusicRequest
    let outcome: Outcome
    let changesItem: Bool
    private let before: MusicTrack
    private let selectedID: UInt64?

    init(request: MusicRequest, state: String, position: Double?, before: MusicTrack, selectedID: UInt64? = nil,
         submit: (MusicRequest) throws -> Void) rethrows {
        self.request = request
        self.before = before
        self.selectedID = selectedID
        switch request {
        case .play where state == "playing", .pause where state == "paused" || state == "stopped":
            outcome = .unchanged
        case .restart where position.map({ $0.isFinite && (0..<3.0).contains($0) }) == true:
            outcome = .beginning
        default:
            outcome = .sent
        }
        switch request {
        case .next, .previous: changesItem = true
        case .item: changesItem = before.id != selectedID
        default: changesItem = false
        }
        if outcome == .sent { try submit(request) }
    }

    func confirmed(_ observed: MusicTrack?) -> MusicTrack? {
        guard let observed else { return nil }
        if case .item = request, observed.id != selectedID { return nil }
        guard changesItem else { return observed.id == before.id ? observed : nil }
        // Some players publish a new identifier before replacing the prior
        // label. A missing or ambiguous label can be omitted from "sent".
        guard observed.id != 0, observed.id != before.id,
              let title = observed.title, !title.isEmpty, title != before.title else { return nil }
        return observed
    }

    func response(source: String, observed: MusicTrack?) -> RoomCommand.Object {
        var output: RoomCommand.Object = ["source": source, "result": outcome.rawValue]
        if case .item(let index) = request { output["index"] = index }
        if let updated = confirmed(observed) {
            output["title"] = updated.title
            output["artist"] = updated.artist
        }
        return output
    }
}
