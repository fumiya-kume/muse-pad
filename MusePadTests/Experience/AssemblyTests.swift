#if os(iOS)
import XCTest
@testable import MusePad

final class AssemblyTests: XCTestCase {
    @MainActor func testRegistrationReflectsActualInstalledServicesBeforeForeground() throws {
        let room = RoomController()
        let bus = room.bus
        XCTAssertFalse(bus.conditions.foreground)
        XCTAssertFalse(bus.media.capturing)
        XCTAssertFalse(bus.media.wakeListening)
        let registered = LinkCommands.advertise(bus.commands)
        XCTAssertEqual(Set(registered.keys), Set(bus.commands.keys))
        let minimum: Set<String> = [
            "device.guide", "muserooms.guide", "muserooms.health", "display.set_brightness",
            "muserooms.history", "muserooms.update"
        ]
        XCTAssertTrue(minimum.isSubset(of: Set(registered.keys)))
        if bus.switchChat != nil {
            XCTAssertTrue(Set(["chat.current", "chat.switch", "chat.list", "chat.create"]).isSubset(of: Set(registered.keys)))
        }
        if bus.scene != nil {
            XCTAssertTrue(Set(["scene.brief", "scene.list", "widget.list", "notice.list"]).isSubset(of: Set(registered.keys)))
        }
        if bus.browser != nil {
            XCTAssertTrue(Set(["display.open_browser", "display.close_browser", "browser.read"]).isSubset(of: Set(registered.keys)))
        }
        let envelope = LinkCommands.register(id: UUID().uuidString, node: "gadget-sample", commands: bus.commands)
        let params = try XCTUnwrap(envelope["params"] as? [String: Any])
        let advertised = try XCTUnwrap(params["commands_v2"] as? [String: Any])
        XCTAssertEqual(Set(advertised.keys), Set(bus.commands.keys))
        XCTAssertTrue(registered.values.allSatisfy { (1...300).contains($0.description.utf8.count) })
        let bytes = try JSONSerialization.data(withJSONObject: envelope)
        XCTAssertLessThan(bytes.count, 256 * 1024)
        let wire = String(decoding: bytes, as: UTF8.self)
        for marker in ["mgst_", "refresh_token", "access_token", "Authorization:", "file://"] {
            XCTAssertFalse(wire.contains(marker))
        }
        XCTAssertLessThanOrEqual(LinkCommands.guide(bus.guides).utf8.count, 4096)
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
