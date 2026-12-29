#if os(iOS)
import XCTest
import WebKit
@testable import MusePad

/// All page bytes are local. CSP disables network, forms, scripts and media.
/// The example origin is only a base for resolving the inert test link.
final class BrowserWebKitTests: XCTestCase {
    private static let sample = """
    <!doctype html><html lang="en"><head>
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; form-action 'none'">
    <title>Garden book</title>
    <style>body{font:18px sans-serif}button,input,a{display:block;margin:8px;min-height:44px}</style>
    </head><body>
    <p>花の庭  Garden</p>
    <p hidden>HIDDEN_ONE</p>
    <p style="display:none">HIDDEN_TWO</p>
    <p style="opacity:0">HIDDEN_THREE</p>
    <p style="visibility:hidden">HIDDEN_FOUR</p>
    <p aria-hidden="true">HIDDEN_FIVE</p>
    <p>認証コード HIDDEN_SIX</p>
    <input type="hidden" value="HIDDEN_SEVEN">
    <form><input type="password" placeholder="HIDDEN_EIGHT">
    <input type="text" autocomplete="one-time-code" placeholder="HIDDEN_NINE"></form>
    <button type="button" id="erase">Delete garden note</button>
    <input type="search" placeholder="Find a flower" id="lookup" value="HIDDEN_TEN">
    <a href="/plants?section=HIDDEN_ELEVEN#HIDDEN_TWELVE">Plants</a>
    <div style="height:3500px"></div>
    <button type="button" id="more">Next</button>
    </body></html>
    """

    @MainActor private final class Fixture {
        let bus: RoomBus
        let service: MuseBrowser
        let window: UIWindow
        let web: WKWebView

        init() throws {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = try XCTUnwrap(scenes.first(where: { $0.activationState == .foregroundActive }))
            window = UIWindow(windowScene: scene)
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            let bus = RoomBus()
            self.bus = bus
            let service = MuseBrowser(stores: BrowserStores(directory: directory))
            self.service = service
            service.install(in: bus)
            bus.link.owner = "fixture"
            bus.link.status = .ready
            var conditions = RoomConditions()
            conditions.foreground = true
            conditions.ready = true
            conditions.owner = bus.link.owner
            bus.update(conditions)
            try service.present()
            let web = try XCTUnwrap(service.web)
            self.web = web
            let host = UIViewController()
            window.rootViewController = host
            window.isHidden = false
            web.frame = host.view.bounds
            web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.view.addSubview(web)
            host.view.layoutIfNeeded()
            web.loadHTMLString(BrowserWebKitTests.sample, baseURL: URL(string: "https://reading.example/notes"))
        }

        func loaded() async throws {
            try await wait { !self.web.isLoading && self.web.url?.host == "reading.example" && self.service.visible }
            let installed = try await web.evaluateJavaScript("""
                window.presses = 0; window.edits = 0; window.changes = 0; window.enters = 0;
                document.getElementById('erase').addEventListener('click', () => window.presses++);
                const field = document.getElementById('lookup');
                field.addEventListener('input', () => window.edits++);
                field.addEventListener('change', () => window.changes++);
                field.addEventListener('keydown', e => { if (e.key === 'Enter') window.enters++ });
                true;
            """)
            XCTAssertEqual(installed as? Bool, true)
        }

        func wait(_ ready: () -> Bool) async throws {
            let end = ContinuousClock.now.advanced(by: .seconds(8))
            while !ready() {
                guard ContinuousClock.now < end else { throw RoomFailure("Local browser test timed out") }
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        func command(_ name: String, _ args: RoomCommand.Object = [:]) async throws -> RoomCommand.Object {
            let action = try XCTUnwrap(bus.commands[name])
            return try await action.run(args)
        }

        func decide(_ answer: Bool) async throws {
            try await wait { self.service.decision != nil }
            let current = try XCTUnwrap(service.decision)
            XCTAssertFalse(current.detail.contains("HIDDEN"))
            service.respond(answer, id: current.id)
        }

        func read() async throws -> RoomCommand.Object {
            let reading = Task { try await command("browser.read") }
            defer { reading.cancel() }
            try await decide(true)
            return try await reading.value
        }

        func finish() {
            service.close()
            window.isHidden = true
            window.rootViewController = nil
            _ = service.forgetSites()
        }
    }

    @MainActor func testVisiblePageRedactionOwnerTakeoverAndClose() async throws {
        let f = try Fixture()
        defer { f.finish() }
        try await f.loaded()
        XCTAssertFalse(f.service.access.sharing)
        do { _ = try await f.command("browser.read"); XCTFail("Private page was readable") }
        catch { XCTAssertTrue(error is RoomFailure) }
        f.service.grant(control: true)
        XCTAssertFalse(f.web.isUserInteractionEnabled)
        XCTAssertTrue(f.web.accessibilityElementsHidden)
        let summary = try await f.read()
        let bytes = try JSONSerialization.data(withJSONObject: summary)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("HIDDEN"))
        XCTAssertEqual(summary["title"] as? String, "Garden book")
        XCTAssertTrue((summary["text"] as? String)?.contains("花の庭 Garden") == true)
        let items = try XCTUnwrap(summary["items"] as? [RoomCommand.Object])
        XCTAssertEqual(items.compactMap { $0["id"] as? Int }, [1, 2, 3, 4])
        XCTAssertEqual(items.first?["on_screen"] as? Bool, true)
        XCTAssertEqual(items.last?["on_screen"] as? Bool, false)
        XCTAssertFalse(items.contains { $0["value"] != nil })
        let proposed = Task { try await f.command("browser.click", ["id": 1]) }
        defer { proposed.cancel() }
        try await f.wait { f.service.decision != nil }
        let firstPrompt = try XCTUnwrap(f.service.decision)
        XCTAssertTrue(firstPrompt.detail.contains("Delete garden note"))
        let before = try await f.web.evaluateJavaScript("window.presses")
        XCTAssertEqual(before as? Int, 0)
        f.service.back()
        f.service.respond(true, id: firstPrompt.id)
        do { _ = try await proposed.value; XCTFail("An obsolete confirmation fired") }
        catch { XCTAssertTrue(error is RoomFailure) }
        XCTAssertTrue(f.web.isUserInteractionEnabled)
        XCTAssertFalse(f.web.accessibilityElementsHidden)
        XCTAssertEqual(f.service.access.controller, .person)
        let reviewed = try await f.read()
        XCTAssertEqual(reviewed["control"] as? String, "person")
        for change in ["browser.scroll", "browser.back", "browser.click", "browser.type", "display.close_browser"] {
            let inputs: RoomCommand.Object
            switch change {
            case "browser.scroll": inputs = ["direction": "bottom"]
            case "browser.click": inputs = ["id": 1]
            case "browser.type": inputs = ["id": 2, "text": "Rose"]
            default: inputs = [:]
            }
            do { _ = try await f.command(change, inputs); XCTFail("Takeover failed for \(change)") }
            catch { XCTAssertTrue(error is RoomFailure) }
        }
        let after = try await f.web.evaluateJavaScript("window.presses")
        XCTAssertEqual(after as? Int, 0)
        f.service.close()
        XCTAssertFalse(f.bus.browserVisible)
        XCTAssertFalse(f.service.access.sharing)
        do { _ = try await f.command("browser.read"); XCTFail("Closed page was readable") }
        catch { XCTAssertTrue(error is RoomFailure) }
    }

    @MainActor func testStaleReplacementSingleApprovedActionTypingAndScrolling() async throws {
        let f = try Fixture()
        defer { f.finish() }
        try await f.loaded()
        f.service.grant(control: true)
        _ = try await f.read()
        _ = try await f.web.evaluateJavaScript("document.getElementById('erase').textContent = 'Delete flower note'")
        do { _ = try await f.command("browser.click", ["id": 1]); XCTFail("Stale target was accepted") }
        catch { XCTAssertTrue(error is RoomFailure) }
        XCTAssertNil(f.service.decision)
        _ = try await f.read()
        let once = Task { try await f.command("browser.click", ["id": 1]) }
        defer { once.cancel() }
        try await f.decide(true)
        try await f.decide(true)
        let clicked = try await once.value
        XCTAssertEqual(clicked["clicked"] as? Bool, true)
        XCTAssertNotNil(clicked["page"] as? RoomCommand.Object)
        let presses = try await f.web.evaluateJavaScript("window.presses")
        XCTAssertEqual(presses as? Int, 1)
        let edit = Task { try await f.command("browser.type", ["id": 2, "text": "白い花", "submit": true]) }
        defer { edit.cancel() }
        try await f.decide(true)
        try await f.decide(true)
        let typed = try await edit.value
        XCTAssertEqual(typed["typed"] as? Bool, true)
        let counts = try await f.web.evaluateJavaScript("[window.edits, window.changes, window.enters]")
        XCTAssertEqual(counts as? [Int], [1, 1, 1])
        let scroll = try await f.command("browser.scroll", ["direction": "down"])
        XCTAssertGreaterThan(try XCTUnwrap(scroll["y"] as? Int), 0)
        let top = try await f.command("browser.scroll", ["direction": "top"])
        XCTAssertEqual(top["y"] as? Int, 0)
        let close = try await f.command("display.close_browser")
        XCTAssertEqual(close["closed"] as? Bool, true)
        XCTAssertNil(f.service.web)
    }

    @MainActor func testForegroundLossAndOwnerResetCancelTheVisibleDecision() async throws {
        let f = try Fixture()
        defer { f.finish() }
        try await f.loaded()
        f.service.grant(control: true)
        let read = Task { try await f.command("browser.read") }
        defer { read.cancel() }
        try await f.wait { f.service.decision != nil }
        var state = f.bus.conditions
        state.foreground = false
        f.bus.update(state)
        XCTAssertNil(f.service.decision)
        XCTAssertFalse(f.service.access.sharing)
        do { _ = try await read.value; XCTFail("Background sharing succeeded") }
        catch { XCTAssertTrue(error is RoomFailure) }
        f.bus.discardOwner()
        XCTAssertNil(f.service.web)
        XCTAssertFalse(f.bus.browserVisible)
    }
}
#endif
