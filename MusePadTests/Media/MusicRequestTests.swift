import Foundation
import XCTest
@testable import MusePad

final class MusicRequestTests: XCTestCase {
    private let context = MusicRequestScope(generation: UUID(), queue: UUID(), conversation: UUID(), chat: "Room")

    func testOnlyValidatedPlayablePositionsCanConsumeAnEcho() throws {
        var echoes = MusicEchoes()
        echoes.dispatchedLocally(.item(40), scope: context, now: 5)
        func request(_ input: [String: Any], permitted: Bool = true,
                     current: Bool = true, playable: Bool = true) throws -> Bool {
            let action = try MusicRequest.checked("media.play_item", input: input, permitted: permitted,
                                                  count: 75, currentList: current) { index in
                XCTAssertEqual(index, 39)
                return playable
            }
            return echoes.consume(action, scope: context, now: 6)
        }
        let invalid: [Any] = [0, 76, true, 3.25, "1", NSNull()]
        for value in invalid { XCTAssertThrowsError(try request(["index": value])) }
        XCTAssertThrowsError(try request([:]))
        XCTAssertThrowsError(try request(["index": 40, "unused": 0]))
        XCTAssertThrowsError(try request(["index": 40], permitted: false))
        XCTAssertThrowsError(try request(["index": 40], current: false))
        XCTAssertThrowsError(try request(["index": 40], playable: false))
        XCTAssertFalse(echoes.consume(.item(41), scope: context, now: 6))
        XCTAssertTrue(try request(["index": 40]))
        XCTAssertFalse(try request(["index": 40]))
    }

    func testOnlySameShortActionInSameContextWithinSixSecondsIsSuppressed() throws {
        var echoes = MusicEchoes()
        echoes.dispatchedLocally(.next, scope: context, now: 1)
        for other: MusicRequest in [.previous, .pause, .play, .restart, .item(1)] {
            XCTAssertFalse(echoes.consume(other, scope: context, now: 1.1))
        }
        for read in ["media.queue", "media.show_queue", "media.now_playing"] {
            XCTAssertThrowsError(try MusicRequest.checked(read, input: [:], permitted: true, count: 1,
                                                           currentList: true, playable: { _ in true }))
        }
        XCTAssertTrue(echoes.consume(.next, scope: context, now: 6.99))
        XCTAssertFalse(echoes.consume(.next, scope: context, now: 6.99))
        echoes.dispatchedLocally(.next, scope: context, now: 10)
        XCTAssertFalse(echoes.consume(.next, scope: context, now: 16))
        for other in [
            MusicRequestScope(generation: UUID(), queue: context.queue, conversation: context.conversation, chat: "Room"),
            MusicRequestScope(generation: context.generation, queue: UUID(), conversation: context.conversation, chat: "Room"),
            MusicRequestScope(generation: context.generation, queue: context.queue, conversation: UUID(), chat: "Room"),
            MusicRequestScope(generation: context.generation, queue: context.queue, conversation: context.conversation, chat: "Other")
        ] {
            echoes.dispatchedLocally(.next, scope: context, now: 20)
            XCTAssertFalse(echoes.consume(.next, scope: other, now: 21))
        }
    }

    func testSeparatePressesAndOrderedChangesAreIndependent() throws {
        var echoes = MusicEchoes()
        for command in ["media.next", "media.next", "media.pause"] {
            let change = try MusicRequest.checked(command, input: [:], permitted: true,
                                                  count: 0, currentList: false, playable: { _ in false })
            echoes.dispatchedLocally(change, scope: context, now: 8)
        }
        XCTAssertTrue(echoes.consume(.next, scope: context, now: 9))
        XCTAssertTrue(echoes.consume(.pause, scope: context, now: 9))
        XCTAssertTrue(echoes.consume(.next, scope: context, now: 9))
        XCTAssertFalse(echoes.consume(.next, scope: context, now: 9))
    }
}

extension MusicRequestTests {
    func testSameNameInSeparateChatThreadsCannotConsumeAReceipt() {
        var echoes = MusicEchoes()
        var thread = context
        thread.thread = UUID()
        echoes.dispatchedLocally(.next, scope: context, now: 1)
        XCTAssertFalse(echoes.consume(.next, scope: thread, now: 1.5))
        echoes.dispatchedLocally(.next, scope: thread, now: 2)
        thread.chatGeneration &+= 1
        XCTAssertFalse(echoes.consume(.next, scope: thread, now: 2.5))
    }
}
