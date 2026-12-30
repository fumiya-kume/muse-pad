#if os(iOS)
import XCTest
@testable import MusePad

final class AssemblyTests: XCTestCase {
    @MainActor func testRegistrationReflectsActualInstalledServicesBeforeForeground() throws {
        let room = RoomController()
        let bus = room.bus
        XCTAssertFalse(bus.conditions.foreground)
        // Inspect the actual assembly without invoking any destructive action.
        XCTAssertEqual(bus.ownerEraseAreas, [.updates, .media, .phone, .content, .browser])
        XCTAssertEqual(bus.ownerEraseAreas, Set(RoomBus.OwnerDataArea.allCases))
        XCTAssertFalse(bus.media.capturing)
        XCTAssertFalse(bus.media.wakeListening)
        let registered = LinkCommands.advertise(bus.commands)
        XCTAssertEqual(Set(registered.keys), Set(bus.commands.keys))
        let required: Set<String> = [
            "device.guide", "muserooms.guide", "muserooms.health", "display.set_brightness",
            "muserooms.history", "muserooms.update", "chat.current", "chat.switch", "chat.list", "chat.create",
            "wakeword.record", "wakeword.send", "wakeword.add", "wakeword.delete_recordings",
            "wakeword.status", "audio.set_volume", "quick.add", "quick.list", "quick.remove",
            "muserooms.call", "sound.play", "sound.speak", "media.now_playing", "media.play", "media.pause",
            "media.next", "media.previous", "media.restart", "media.queue", "media.play_item", "media.show_queue",
            "display.open_browser", "display.close_browser", "browser.read", "browser.click",
            "browser.type", "browser.scroll", "browser.back",
            "scene.brief", "display.set_scene", "display.clear_scene", "scene.add_action", "scene.action",
            "scene.list", "scene.remove_action", "display.card", "widget.save", "widget.save_data",
            "widget.show", "widget.hide", "widget.list", "widget.words", "widget.remove",
            "notice.schedule", "notice.list", "notice.remove",
            "phone.call", "phone.calls", "phone.contacts", "phone.notifications",
            "phone.nearby", "phone.nearby_log", "light.now", "light.log"
        ]
        XCTAssertEqual(registered.count, 64)
        XCTAssertNotNil(bus.prepareAnnouncement)
        XCTAssertEqual(Set(registered.keys), required)
        XCTAssertNotNil(bus.saveToken)
        XCTAssertNotNil(bus.startPairing)
        XCTAssertNotNil(bus.unpair)
        XCTAssertNotNil(bus.fileTransfer)
        XCTAssertNotNil(bus.sendText)
        XCTAssertNotNil(bus.sendWakeText)
        XCTAssertNotNil(bus.createChat)
        XCTAssertNotNil(bus.switchChat)
        XCTAssertNotNil(bus.postDevice)
        XCTAssertNotNil(bus.postUpdate)
        XCTAssertNotNil(bus.download)
        XCTAssertNotNil(bus.linkAudio.openVoice)
        XCTAssertNotNil(bus.linkAudio.sendNote)
        XCTAssertTrue(bus.linkAudio.video is MuseVideo)
        XCTAssertNotNil(bus.startCall)
        XCTAssertNotNil(bus.answer)
        XCTAssertNotNil(bus.mediaSettings)
        XCTAssertNotNil(bus.shortcutSettings)
        XCTAssertNotNil(bus.musicSettings)
        XCTAssertNotNil(bus.voiceNote)
        XCTAssertNotNil(bus.trainingOverlay)
        XCTAssertNotNil(bus.reviewTraining)
        XCTAssertNotNil(bus.linkAudio.training)
        XCTAssertFalse(bus.trainingVisible)
        XCTAssertNotNil(bus.saveMemo)
        XCTAssertNotNil(bus.scene)
        XCTAssertNotNil(bus.widget)
        XCTAssertNotNil(bus.contentSettings)
        XCTAssertNotNil(bus.contentOverlay)
        XCTAssertNotNil(bus.consumeSpokenAnswer)
        XCTAssertNotNil(bus.browser)
        XCTAssertNotNil(bus.openBrowser)
        XCTAssertNotNil(bus.browserSettings)
        XCTAssertNotNil(bus.phoneSettings)
        XCTAssertNotNil(bus.phoneCard)
        XCTAssertNotNil(bus.phoneOverlay)
        for topic in ["scene", "widgets", "notices", "wakeword", "browser", "phone"] {
            let guide = try XCTUnwrap(bus.guides[topic], topic)
            XCTAssertFalse(guide.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        let envelope = LinkCommands.register(id: UUID().uuidString, node: "gadget-sample", commands: bus.commands)
        let params = try XCTUnwrap(envelope["params"] as? [String: Any])
        let advertised = try XCTUnwrap(params["commands_v2"] as? [String: Any])
        XCTAssertEqual(Set(advertised.keys), Set(bus.commands.keys))
        for name in ["phone.hang_up", "phone.recording", "phone.delete_recording", "phone.auto_record"] {
            XCTAssertNil(bus.commands[name], name)
            XCTAssertNil(registered[name], name)
            XCTAssertNil(advertised[name], name)
        }
        XCTAssertTrue(registered.values.allSatisfy { (1...300).contains($0.description.utf8.count) })
        let bytes = try JSONSerialization.data(withJSONObject: envelope)
        XCTAssertLessThan(bytes.count, 256 * 1024)
        let wire = String(decoding: bytes, as: UTF8.self)
        for marker in ["mgst_", "refresh_token", "access_token", "Authorization:", "file://"] {
            XCTAssertFalse(wire.contains(marker))
        }
        XCTAssertLessThanOrEqual(LinkCommands.guide(bus.guides).utf8.count, 4096)
    }

    @MainActor func testGuidesRouteToInstalledModules() async throws {
        let room = RoomController()
        let guide = try XCTUnwrap(room.bus.commands["muserooms.guide"])
        for (topic, content) in room.bus.guides {
            let result = try await guide.run(["topic": topic])
            XCTAssertEqual(result["topic"] as? String, topic)
            XCTAssertEqual(result["guide"] as? String, content)
        }
        let device = try XCTUnwrap(room.bus.commands["device.guide"])
        let result = try await device.run([:])
        let text = try XCTUnwrap(result["guide"] as? String)
        XCTAssertTrue(text.contains("MusePad"))
        XCTAssertLessThanOrEqual(text.utf8.count, 4_096)
        XCTAssertEqual(result["format"] as? String, "markdown")
    }

    @MainActor func testDisplayDeniesUnauthorizedChangesAndOmitsUnsupportedHardware() async throws {
        let room = RoomController()
        let change = try XCTUnwrap(room.bus.commands["display.set_brightness"])
        do {
            _ = try await change.run(["percent": 54])
            XCTFail("Cannot adjust display outside the foreground")
        } catch { XCTAssertTrue(error is RoomFailure) }
        let health = try XCTUnwrap(room.bus.commands["muserooms.health"])
        let report = try await health.run([:])
        XCTAssertNil(report["hardware_mic_muted"])
        XCTAssertNil(report["jvm_used_mb"])
        XCTAssertEqual(report["wake_listening_active"] as? Bool, false)
    }

    func testFailedVideoAnswerRetainsAdmittedThreadInEndNotice() throws {
        let side = LinkDestination(name: "Private test", id: UUID())
        for target in [side, .main] {
            let admission = LinkAdmission(scope: "offline-test", node: "gadget-sample", destination: target)
            let offer = try admission.video(offer: Data([1]), cosmos: true)
            let admitted = try LinkWire.object(offer.body)
            let badReply = LinkReply(status: 200, headers: [], body: Data("{}".utf8))
            XCTAssertThrowsError(try LinkAdmission.videoAnswer(badReply))
            let end = try LinkEndNotice(call: admission, thread: admission.destination.thread, now: .now)
            let notice = try LinkWire.object(end.request.body)
            XCTAssertEqual(notice["call_id"] as? String, admitted["call_id"] as? String)
            XCTAssertEqual(notice["thread_id"] as? String, admitted["thread_id"] as? String)
        }
    }

    @MainActor func testOwnerDiscardCancelsOpenDisplayAndPreservesOnlyPresentation() {
        let bus = RoomBus()
        var canceled = 0
        bus.endCall = { canceled += 1 }
        bus.memo = "Local test"
        bus.lines = [RoomLine(id: "sample", speaker: .owner, text: "Only a test")]
        bus.widgets = [RoomWidget(id: "sample", name: "Sample")]
        bus.media.phase = .listen
        bus.panel = .chat
        bus.browserVisible = true
        bus.discardOwner()
        XCTAssertEqual(canceled, 1)
        XCTAssertTrue(bus.memo.isEmpty)
        XCTAssertTrue(bus.lines.isEmpty && bus.widgets.isEmpty)
        XCTAssertEqual(bus.panel, .center)
        XCTAssertFalse(bus.browserVisible)
        XCTAssertFalse(bus.media.inCall)
    }
}
#endif
