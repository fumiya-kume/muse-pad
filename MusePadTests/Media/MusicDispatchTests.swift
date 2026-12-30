import Foundation
import XCTest
@testable import MusePad

final class MusicDispatchTests: XCTestCase {
    private let start = MusicTrack(id: 18, title: "Item 18", artist: "Label 1")
    private let previous = MusicTrack(id: 17, title: "Item 17", artist: "Label 2")

    func testRequestedStateIsIdempotentAndNeverToggles() {
        var issued = [MusicRequest]()
        func perform(_ request: MusicRequest, _ state: String) -> MusicDispatch {
            MusicDispatch(request: request, state: state, position: 18, before: start) { issued.append($0) }
        }
        for (request, state) in [(MusicRequest.play, "playing"), (.pause, "paused"), (.pause, "stopped")] {
            let dispatch = perform(request, state)
            XCTAssertEqual(dispatch.outcome, .unchanged)
            XCTAssertEqual(dispatch.response(source: "Test", observed: start)["result"] as? String,
                           "already in requested state")
        }
        XCTAssertTrue(issued.isEmpty)
        XCTAssertEqual(perform(.play, "paused").outcome, .sent)
        XCTAssertEqual(perform(.play, "stopped").outcome, .sent)
        XCTAssertEqual(perform(.pause, "playing").outcome, .sent)
        XCTAssertEqual(issued, [.play, .play, .pause])
    }

    func testRestartPreservesFirstSecondsAndNeverMovesBackATrack() {
        var issued = [MusicRequest]()
        func restart(_ position: Double?) -> MusicDispatch {
            MusicDispatch(request: .restart, state: "playing", position: position, before: start) {
                issued.append($0)
            }
        }
        for time in [0, 2, 2.999] {
            XCTAssertEqual(restart(time).outcome, .beginning)
        }
        XCTAssertTrue(issued.isEmpty)
        let otherPositions: [Double?] = [3, 240, nil, Double.nan, -1]
        for time in otherPositions {
            let change = restart(time)
            XCTAssertEqual(change.outcome, .sent)
            XCTAssertFalse(change.changesItem)
        }
        XCTAssertEqual(issued, Array(repeating: .restart, count: 5))
    }

    func testMetadataLagAndRewindCannotCauseASecondSkipOrReportTheOldLabel() {
        for direction: MusicRequest in [.previous, .next] {
            var issued = [MusicRequest]()
            let move = MusicDispatch(request: direction, state: "playing", position: 60, before: start) {
                issued.append($0)
            }
            let early = MusicTrack(id: 17, title: start.title, artist: start.artist)
            let unknown = MusicTrack(id: 0, title: "Unverified", artist: nil)
            let stale: [MusicTrack?] = [start, nil, early, unknown, start]
            for tick in 0..<20 {
                let observation = stale[tick % stale.count]
                XCTAssertNil(move.confirmed(observation))
                let response = move.response(source: "Test", observed: observation)
                XCTAssertEqual(response["result"] as? String, "sent")
                XCTAssertNil(response["title"])
                XCTAssertNil(response["artist"])
            }
            let fresh = move.response(source: "Test", observed: previous)
            XCTAssertEqual(fresh["title"] as? String, previous.title)
            XCTAssertEqual(fresh["artist"] as? String, previous.artist)
            XCTAssertEqual(Set(fresh.keys), ["result", "source", "title", "artist"])
            XCTAssertEqual(issued, [direction])
        }
    }

    func testItemSelectionLabelsOnlyTheRequestedItem() {
        var issued = [MusicRequest]()
        let pick = MusicDispatch(request: .item(17), state: "playing", position: 11,
                                 before: start, selectedID: 17) { issued.append($0) }
        let unrelated = MusicTrack(id: 19, title: "Other", artist: nil)
        XCTAssertNil(pick.confirmed(unrelated))
        XCTAssertNil(pick.confirmed(start))
        XCTAssertEqual(pick.confirmed(previous), previous)
        let result = pick.response(source: "Test", observed: nil)
        XCTAssertNil(result["title"])
        XCTAssertEqual(result["index"] as? Int, 17)
        XCTAssertEqual(issued, [.item(17)])
    }
}
