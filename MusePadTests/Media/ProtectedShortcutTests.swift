import Foundation
import XCTest
@testable import MusePad

final class ProtectedShortcutTests: XCTestCase {
    func testCallObserverReceivesOnlyDataNeededToMatchValidActions() throws {
        for name in ["phone.contacts", "phone.notifications", "phone.calls", "phone.call",
                     "browser.read", "widget.list", "media.queue", "media.now_playing", "wakeword.status",
                     "quick.list", "muserooms.call", "sound.speak", "chat.current"] {
            XCTAssertNil(ShortcutCompletion.localArguments(name, input: ["query": "synthetic"]))
        }
        let args = try XCTUnwrap(ShortcutCompletion.localArguments("media.play_item", input: ["index": 4, "extra": 2]))
        XCTAssertEqual(Set(args.keys), ["index"])
        let chosen = try XCTUnwrap(ShortcutCompletion.localReceipt("media.play_item", arguments: args,
            result: ["index": 4, "result": "sent", "title": "Example", "artist": "Synthetic"]))
        XCTAssertEqual(Set(chosen.keys), ["index", "result"])
        XCTAssertEqual(ShortcutCompletion("media.play_item", arguments: args, result: chosen), .selection(4))
        XCTAssertNil(ShortcutCompletion.localReceipt("widget.hide", arguments: [:], result: ["hidden": false]))
        XCTAssertNil(ShortcutCompletion.localReceipt("media.next", arguments: [:],
                                                    result: ["already_done": true, "result": "sent"]))
        let widget = try XCTUnwrap(ShortcutCompletion.localArguments("widget.show", input: ["name": "Clock"]))
        XCTAssertTrue(widget.isEmpty)
        let shown = try XCTUnwrap(ShortcutCompletion.localReceipt("widget.show", arguments: widget,
            result: ["showing": "Clock", "seconds": 60, "content": "Unrelated"]))
        XCTAssertEqual(Set(shown.keys), ["showing", "seconds"])
    }

    @MainActor func testCompletedActionIsCountedOnceEvenIfSharingEndsBeforeTheWrite() async throws {
        let peer = LinkTestService()
        var shared = true
        var pending = [RoomCommand.Object]()
        var sent = [RoomCommand.Object]()
        let privateTitle = "synthetic-private-title"
        let operation = RoomCommand(protected: "media.next", "Synthetic control") { _ in
            RoomReply(["result": "sent", "title": privateTitle, "artist": "Synthetic"],
                      authorized: { shared }, revalidate: {
                XCTAssertEqual(pending.count, 1)
                shared = false
                return true
            })
        }
        let control = LinkControl(commands: [operation.name: operation])
        control.onAction = { name, input in
            XCTAssertEqual(name, "media.next")
            XCTAssertTrue(input.isEmpty)
            return { pending.append($0) }
        }
        peer.handle = { [weak peer] frame in
            guard let peer, frame.kind == 4 else { return }
            var decoder = LinkRecords()
            let record = try XCTUnwrap(decoder.read(frame.body).first)
            if record["method"] as? String == "link.register" {
                let id = try XCTUnwrap(record["id"] as? String)
                let ack = try LinkRecords.encode(["id": id, "ok": true])
                let call = try LinkRecords.encode(["method": "link.invoke", "command": "media.next", "id": "music"])
                try peer.send(frame.stream, status: 200, body: ack + call + call)
            } else {
                sent.append(record)
                try peer.send(frame.stream, body: LinkRecords.encode(["event": "link.unpaired"]))
            }
        }
        let watchdog = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            control.stop()
        }
        defer { watchdog.cancel(); peer.mux.close() }
        do { try await control.run(peer.mux, node: "room"); XCTFail() } catch LinkFailure.revoked {}
        XCTAssertEqual(pending.count, 1)
        let local = try XCTUnwrap(pending.first)
        XCTAssertEqual(Set(local.keys), ["result"])
        XCTAssertEqual(local["result"] as? String, "sent")
        XCTAssertFalse(peer.seen.contains { $0.body.range(of: Data(privateTitle.utf8)) != nil })
        XCTAssertEqual(sent.count, 1)
        let wire = try XCTUnwrap(sent.first)
        XCTAssertEqual(LinkWire.bool(wire["ok"]), false)
        XCTAssertNil(wire["payload"])
    }
}
