#if os(iOS)
import Combine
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

    private struct Failure: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
    }

    @MainActor private final class RecoveryLog {
        var requests: [URLRequest] = []
    }

    /// Own one test's store until WebKit finishes removing it. In particular,
    /// the teardown block must not itself keep the detached WKWebView alive.
    @MainActor private final class BrowserArea {
        private struct Page {
            weak var view: WKWebView?
        }

        private let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        private var pages: [Page] = []
        private var observation: AnyCancellable?
        lazy var stores = BrowserStores(directory: directory)
        var fixture: Fixture?

        func observe(_ browser: MuseBrowser) {
            // Include children and replacements, even if already closed by
            // the time the test returns. Never extend a page's lifetime.
            observation = browser.$web.sink { [weak self] view in
                if let view { self?.pages.append(Page(view: view)) }
            }
        }

        func finish() async throws {
            await fixture?.finish()
            fixture = nil
            observation = nil
            let release = ContinuousClock.now.advanced(by: .seconds(30))
            while pages.contains(where: { $0.view != nil }) {
                guard ContinuousClock.now < release else {
                    throw Failure(description: "D13 timed out releasing an isolated WebKit page")
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            let retired = Result { try stores.erase() }.mapError { _ in
                Failure(description: "D13 failed to retire the isolated WebKit profile")
            }
            XCTAssertNoThrow(try retired.get())
            guard case .success = retired else { return }
            // Some approval tests never reach creation of a WebKit profile.
            guard !pages.isEmpty || FileManager.default.fileExists(atPath: directory.path) else { return }
            let file = directory.appending(path: "Profiles.json")
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while true {
                // BrowserStores records completion only after WebKit confirms
                // removal. Don't launch another named store concurrently.
                let profiles: BrowserProfiles
                do { profiles = try JSONDecoder().decode(BrowserProfiles.self, from: Data(contentsOf: file)) }
                catch { throw Failure(description: "D13 failed to read the profile during teardown") }
                guard profiles.active == nil else { throw Failure(description: "D13 profile still active after erase") }
                if profiles.retired.isEmpty { break }
                guard ContinuousClock.now < deadline else {
                    throw Failure(description: "D13 timed out removing the isolated WebKit store")
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            do { try FileManager.default.removeItem(at: directory) }
            catch { throw Failure(description: "D13 failed to remove the isolated profile directory") }
        }
    }

    @MainActor private final class Fixture {
        let bus: RoomBus
        let service: MuseBrowser
        let window: UIWindow
        private weak var previousKey: UIWindow?
        let web: WKWebView
        let recoveries: RecoveryLog
        // Each probe must observe the exact title for the current fixture
        // stage, including pages that echo a private field into their title.
        var expectedTitle = "Garden book"
        private var emptyStore: Bool?
        private var observed = "not probed"
        private var invocation: Task<RoomCommand.Object, Error>?
        private var held: RoomReply?
        private var completed: String?
        private var action = "initialization"
        private let target = URL(string: "https://reading.example/notes")!

        init(area: BrowserArea) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            var foreground: UIWindowScene?
            repeat {
                let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                foreground = scenes.first(where: { $0.activationState == .foregroundActive })
                if foreground != nil && UIApplication.shared.isProtectedDataAvailable { break }
                try await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline
            guard let scene = foreground, UIApplication.shared.isProtectedDataAvailable else {
                throw Failure(description: "D13 setup timed out waiting for a foreground, unlocked scene")
            }
            window = UIWindow(windowScene: scene)
            let bus = RoomBus()
            self.bus = bus
            let log = RecoveryLog()
            self.recoveries = log
            let service = MuseBrowser(stores: area.stores) { _, request in
                // Observe recovery without making a network request.
                log.requests.append(request)
            }
            self.service = service
            area.observe(service)
            service.install(in: bus)
            bus.link.owner = "fixture"
            bus.link.vaultAccess = .ready
            bus.link.status = .ready
            var conditions = RoomConditions()
            conditions.foreground = true
            conditions.ready = true
            conditions.owner = bus.link.owner
            bus.update(conditions)
            do { try service.present() }
            catch { throw Failure(description: "D13 could not create the isolated WebKit page") }
            web = try XCTUnwrap(service.web)
        }

        private func presentWindow() {
            previousKey = window.windowScene?.keyWindow
            let host = UIViewController()
            window.rootViewController = host
            web.frame = host.view.bounds
            web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.view.addSubview(web)
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            host.view.layoutIfNeeded()
        }

        func attachCurrentPage() throws {
            let current = try XCTUnwrap(service.web)
            let host = try XCTUnwrap(window.rootViewController)
            current.frame = host.view.bounds
            host.view.addSubview(current)
            host.view.layoutIfNeeded()
            XCTAssertTrue(service.visible)
        }

        private func failure(_ stage: String) -> Failure {
            // Restrict diagnostics to fixture state. Never include a URL, page
            // contents, an owner identifier, or an arbitrary WebKit error.
            Failure(description: """
            D13 \(stage) [\(action)] key=\(window.isKeyWindow) attached=\(web.window === window) \
            visible=\(service.visible) eligible=\(service.canShare) sharing=\(service.access.sharing) \
            controller=\(service.access.controller.rawValue) local=\(web.url == target) \
            loading=\(web.isLoading)/\(service.loading) progress=\(web.estimatedProgress) \
            decision=\(service.decision != nil) operation=\(service.operation != nil) \
            alert=\(service.message != nil) document=\(observed) result=\(completed ?? "pending")
            """)
        }

        private func pause(until deadline: ContinuousClock.Instant, stage: String) async throws {
            guard ContinuousClock.now < deadline else { throw failure("Timed out during " + stage) }
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { throw failure("Canceled during " + stage) }
        }

        private var attached: Bool {
            web.window === window && window.isKeyWindow && service.visible && service.canShare
        }

        private var navigationComplete: Bool {
            attached && web.url == target && service.location == target &&
            !service.loading && !web.isLoading && web.estimatedProgress >= 1
        }

        /// Native loading and document visibility can transition on different
        /// run loops. Probe in the reader's own content world before each use.
        private func ready(_ stage: String, seconds: Int = 12) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
            while true {
                if navigationComplete {
                    let revision = service.document
                    let state: Any?
                    do {
                        state = try await web.callAsyncJavaScript("""
                            if (document.readyState !== "complete") return "loading";
                            if (document.visibilityState !== "visible") return "hidden";
                            if (!document.body || document.title !== expectedTitle) return "different document";
                            if (!innerWidth || !innerHeight) return "empty viewport";
                            for (const id of ["erase", "lookup", "more"]) {
                                const element = document.getElementById(id);
                                if (!element) return "missing control";
                                const rect = element.getBoundingClientRect();
                                if (!rect.width || !rect.height) return "empty layout";
                            }
                            return "ready";
                        """, arguments: ["expectedTitle": expectedTitle], in: nil, contentWorld: BrowserPage.world)
                    } catch {
                        throw failure("Reader probe failed during " + stage)
                    }
                    observed = state as? String ?? "unknown"
                    if observed == "ready", revision == service.document, navigationComplete { return }
                }
                try await pause(until: deadline, stage: stage)
            }
        }

        func loaded() async throws {
            // Even loadHTMLString needs WebKit's storage process. Make one
            // local query on this page's own fresh profile before presenting
            // the window and starting the single, separately timed navigation.
            let store = web.configuration.websiteDataStore
            guard store.identifier != nil else { throw failure("Missing isolated WebKit profile") }
            let startup = ContinuousClock.now.advanced(by: .seconds(30))
            // Keep the deadline independent of WebKit's reply. A late reply
            // must neither retain the page nor update a canceled fixture.
            let probe = Task { @MainActor [weak self, cookies = store.httpCookieStore] in
                guard !Task.isCancelled else { return }
                let empty = await cookies.allCookies().isEmpty
                guard !Task.isCancelled else { return }
                self?.emptyStore = empty
            }
            defer { probe.cancel() }
            while emptyStore == nil { try await pause(until: startup, stage: "isolated WebKit store startup") }
            guard emptyStore == true else { throw failure("Nonempty initial WebKit profile") }
            guard service.web === web, !service.recovering, recoveries.requests.isEmpty else {
                throw failure("Initial page lost during store startup")
            }
            presentWindow()
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while !attached { try await pause(until: deadline, stage: "window presentation") }
            guard web.loadHTMLString(BrowserWebKitTests.sample, baseURL: target) != nil else {
                throw failure("Local navigation did not start")
            }
            try await ready("first local navigation", seconds: 30)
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
            try await ready("event instrumentation")
        }

        private func operationLabel(_ name: String, _ args: RoomCommand.Object) -> String {
            guard name == "browser.scroll", let direction = args["direction"] as? String,
                  ["up", "down", "top", "bottom"].contains(direction) else { return name }
            return name + "." + direction
        }

        func command(_ name: String, _ args: RoomCommand.Object = [:]) async throws -> RoomCommand.Object {
            action = operationLabel(name, args)
            completed = nil
            // Closed-session rejection is intentionally tested without a view.
            if service.web === web && bus.browserVisible {
                try await ready("before " + action)
            }
            let descriptor = try XCTUnwrap(bus.commands[name])
            do {
                return try await descriptor.run(args)
            } catch let issue as RoomFailure {
                if issue.reason == "Result unavailable" { throw failure("result revalidation") }
                throw RoomFailure("D13 " + action + " execution failed (" + issue.reason + ")")
            }
        }

        func begin(_ name: String, _ args: RoomCommand.Object = [:], hold: Bool = false) throws {
            guard invocation == nil, held == nil, service.decision == nil else { throw failure("Overlapping test action") }
            completed = nil
            action = operationLabel(name, args)
            invocation = Task { @MainActor in
                do {
                    let response: RoomCommand.Object
                    if hold {
                        try await self.ready("before preparing " + self.action)
                        let descriptor = try XCTUnwrap(self.bus.commands[name])
                        let reply = try await descriptor.prepare(args)
                        self.held = reply
                        response = reply.payload
                    } else {
                        response = try await self.command(name, args)
                    }
                    self.completed = "returned"
                    return response
                } catch {
                    if let refusal = error as? RoomFailure {
                        self.completed = "refused " + refusal.reason
                    } else if let probe = error as? Failure {
                        self.completed = probe.description
                    } else {
                        self.completed = "failed " + String(describing: type(of: error))
                    }
                    throw error
                }
            }
        }

        func prompt(_ stage: String) async throws -> BrowserDecision {
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while service.decision == nil {
                // A request that already returned or failed can never prompt.
                if completed != nil { throw failure("Command ended before " + stage) }
                try await pause(until: deadline, stage: stage)
            }
            let request = try XCTUnwrap(service.decision)
            XCTAssertFalse(request.detail.contains("HIDDEN"))
            XCTAssertTrue(service.visible)
            return request
        }

        func approve(_ stage: String) async throws {
            let current = try await prompt(stage)
            service.respond(true, id: current.id)
            XCTAssertNil(service.decision)
        }

        func result() async throws -> RoomCommand.Object {
            let pending = try XCTUnwrap(invocation)
            defer { invocation = nil }
            return try await pending.value
        }

        func expectRejection(_ stage: String, reason: String? = nil) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while completed == nil && service.decision == nil {
                try await pause(until: deadline, stage: stage)
            }
            // An invalid target must fail before another prompt. Waiting for
            // an accidental prompt to expire could falsely pass this test.
            guard service.decision == nil else { throw failure("Unexpected approval during " + stage) }
            do {
                _ = try await result()
                XCTFail("Invalid browser action succeeded during " + stage)
            } catch {
                XCTAssertTrue(error is RoomFailure, "Expected a browser refusal during " + stage)
                if let reason { XCTAssertEqual((error as? RoomFailure)?.reason, reason) }
            }
        }

        func read() async throws -> RoomCommand.Object {
            try begin("browser.read")
            try await approve("read review")
            return try await result()
        }

        func prepare(_ name: String, _ args: RoomCommand.Object = [:], approvals: Int) async throws -> RoomReply {
            try begin(name, args, hold: true)
            for _ in 0..<approvals { try await approve("queued " + name) }
            _ = try await result()
            let reply = try XCTUnwrap(held)
            XCTAssertTrue(reply.isProtected)
            XCTAssertTrue(reply.authorized)
            XCTAssertNotNil(reply.revalidate)
            held = nil
            return reply
        }

        /// Use the actual multiplexer's serial writer with a memory sink. Its
        /// first write waits until the private response has entered the queue.
        func transfer(_ reply: RoomReply, allowed: Bool,
                      whileQueued change: @MainActor () async throws -> Void) async throws -> Data {
            var blocked = false
            var queued = false
            var released = false
            var bytes = Data()
            let transport = LinkMultiplexer(authorizedSink: { frame, authorized in
                guard let authorized else { return }
                XCTAssertTrue(authorized())
                bytes.append(frame)
            })
            defer {
                released = true
                transport.close()
                reply.finish()
                XCTAssertFalse(reply.authorized)
            }
            let stream = try await transport.open(LinkRequest("/local"), duplex: true)
            let ahead = Task { @MainActor in
                try await stream.write(Data([0]), revalidate: {
                    blocked = true
                    while !released && !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                    return true
                })
            }
            defer { ahead.cancel() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while !blocked { try await pause(until: deadline, stage: "queue blocker") }
            let record = try LinkRecords.encode(["method": "link.result", "id": "review", "payload": reply.payload])
            let sending = Task { @MainActor in
                try await stream.write(record, revalidate: reply.revalidate, authorized: {
                    queued = true
                    return reply.authorized
                })
            }
            defer { sending.cancel() }
            while !queued { try await pause(until: deadline, stage: "private write enqueued") }
            XCTAssertTrue(bytes.isEmpty)
            try await change()
            released = true
            try await ahead.value
            do {
                try await sending.value
                XCTAssertTrue(allowed)
            } catch LinkFailure.refused {
                XCTAssertFalse(allowed)
            }
            XCTAssertEqual(bytes.isEmpty, !allowed)
            return bytes
        }

        /// Instrument just this synthetic document in the reader's world.
        /// Forward the real scroll unchanged and count every invocation, even
        /// when a second call would not move the page or emit a scroll event.
        func monitorScroll(continuous: Bool = false) async throws {
            let installed = try await web.callAsyncJavaScript("""
                const original = window.scrollTo.bind(window);
                const info = {calls:0, layouts:0};
                const stop = performance.now() + 20000;
                globalThis.fixtureScroll = info;
                const changeLayout = () => {
                    const spacer = document.querySelector("div");
                    spacer.style.height = (3500 + ++info.layouts * 5) + "px";
                    if ((continuous && performance.now() < stop) || info.layouts < 2) {
                        requestAnimationFrame(changeLayout);
                    }
                };
                const observed = options => {
                    info.calls++;
                    original(options);
                    if (info.calls === 1) requestAnimationFrame(changeLayout);
                };
                window.scrollTo = observed;
                return window.scrollTo === observed;
                """, arguments: ["continuous": continuous], in: nil, contentWorld: BrowserPage.world)
            XCTAssertEqual(installed as? Bool, true)
        }

        func scrollState() async throws -> [Int] {
            let state = try await web.callAsyncJavaScript("""
                const info = globalThis.fixtureScroll;
                return [info.calls,info.layouts,Math.max(0,Math.round(window.scrollY)),
                        Math.round(Math.max(document.body.scrollHeight,document.documentElement.scrollHeight))];
                """, arguments: [:], in: nil, contentWorld: BrowserPage.world)
            guard let values = state as? [Int], values.count == 4 else { throw failure("scroll observation") }
            return values
        }

        func waitForMovement(_ count: Int) async throws {
            let end = ContinuousClock.now.advanced(by: .seconds(8))
            while true {
                let sample = try await scrollState()
                guard sample[0] <= count, completed == nil else { throw failure("waiting for movement") }
                if sample[0] == count { return }
                try await pause(until: end, stage: "waiting for movement")
            }
        }

        func cancelCommand() { invocation?.cancel() }

        func finish() async {
            invocation?.cancel()
            service.decline()
            service.close()
            if let pending = invocation { _ = await pending.result }
            invocation = nil
            held?.finish()
            held = nil
            let restore = window.isKeyWindow
            window.isHidden = true
            window.rootViewController = nil
            if restore, let previousKey, !previousKey.isHidden { previousKey.makeKey() }
            XCTAssertNil(service.decision)
            XCTAssertFalse(bus.browserDecisionVisible)
            XCTAssertNil(service.web)
            XCTAssertNil(web.window)
            XCTAssertFalse(bus.browserVisible)
            XCTAssertFalse(service.access.sharing)
        }
    }

    @MainActor private func browserArea() -> BrowserArea {
        let area = BrowserArea()
        addTeardownBlock { try await area.finish() }
        return area
    }

    @MainActor private func readyFixture() async throws -> Fixture {
        let area = browserArea()
        let fixture = try await Fixture(area: area)
        area.fixture = fixture
        try await fixture.loaded()
        return fixture
    }

    @MainActor func testChildStackEvictionAndStoppingAccessApplyToEveryPage() async throws {
        let f = try await readyFixture()
        f.service.grant(control: true)
        let lease = f.service.access.lease
        var views = [f.web]
        for _ in 1...4 {
            let source = try XCTUnwrap(views.last)
            let next = try XCTUnwrap(f.service.pushChild(over: source))
            views.append(next)
            try f.attachCurrentPage()
            XCTAssertNil(source.window)
            XCTAssertNotEqual(ObjectIdentifier(source), ObjectIdentifier(next))
            XCTAssertFalse(next.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
            XCTAssertEqual(f.service.access.lease, lease)
            XCTAssertTrue(f.service.access.sharing)
            XCTAssertLessThanOrEqual(f.service.parents.pages.count, 3)
        }
        XCTAssertNil(views[1].navigationDelegate)
        XCTAssertFalse(f.service.parents.pages.contains(where: { $0 === views[1] }))
        f.service.takeBack()
        for index in [3, 2, 0] {
            try f.begin("browser.read")
            try await f.expectRejection("private child read")
            f.service.back()
            XCTAssertTrue(f.service.web === views[index])
            try f.attachCurrentPage()
            XCTAssertFalse(f.service.access.sharing)
            XCTAssertTrue(f.service.requestsPaused)
        }
        XCTAssertFalse(f.service.childVisible)
        try f.begin("browser.read")
        try await f.expectRejection("private root read")
        f.service.grant(control: false)
        let result = try await f.read()
        XCTAssertEqual(result["title"] as? String, "Garden book")
    }

    @MainActor func testScriptedWindowCannotBorrowARealApprovalAndAnApprovedLinkIsSingleUse() async throws {
        let f = try await readyFixture()
        let link = try XCTUnwrap(URL(string: "https://reading.example/child"))
        _ = try await f.web.evaluateJavaScript("""
            const childLink = document.querySelector("a");
            childLink.href = "/child";
            childLink.target = "_blank";
            childLink.addEventListener("click", event => event.preventDefault());
            childLink.click();
            true;
        """)
        let scripted = await BrowserPage.consumeChildLink(link, remote: false, in: f.web)
        XCTAssertFalse(scripted)
        let ticket = UUID().uuidString
        _ = try await BrowserPage.perform(["kind": "read", "ticket": ticket], in: f.web)
        _ = try await BrowserPage.perform(["kind": "click", "id": 3, "ticket": ticket], in: f.web)
        let approved = await BrowserPage.consumeChildLink(link, remote: true, in: f.web)
        let repeated = await BrowserPage.consumeChildLink(link, remote: true, in: f.web)
        XCTAssertTrue(approved)
        XCTAssertFalse(repeated)
    }

    @MainActor func testProcessTerminationDropsPendingActionAndUsesOnlyAFreshHomeRequest() async throws {
        let f = try await readyFixture()
        f.service.grant(control: true)
        _ = try await f.read()
        try f.begin("browser.type", ["id": 2, "text": "Flowers", "submit": true])
        let review = try await f.prompt("action before termination")
        f.service.webViewWebContentProcessDidTerminate(f.web)
        f.service.webViewWebContentProcessDidTerminate(f.web)
        f.service.respond(true, id: review.id)
        try await f.expectRejection("no action after termination")
        XCTAssertTrue(f.service.recovering && f.bus.browserVisible)
        XCTAssertFalse(f.service.access.sharing || f.bus.browserDecisionVisible)
        XCTAssertNil(f.service.latest)
        XCTAssertNil(f.web.window)
        XCTAssertTrue(f.recoveries.requests.isEmpty)
        f.service.recoverIfReady(now: ContinuousClock.now.advanced(by: .seconds(5)))
        f.service.recoverIfReady(now: ContinuousClock.now.advanced(by: .seconds(600)))
        XCTAssertEqual(f.recoveries.requests.count, 1)
        let request = try XCTUnwrap(f.recoveries.requests.first)
        XCTAssertEqual(request.url, BrowserAddress.home)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.httpBodyStream)
        XCTAssertFalse(f.service.recovering)
        XCTAssertFalse(f.service.web === f.web)
        XCTAssertNil(f.service.web?.backForwardList.backItem)
    }

    @MainActor func testSilentRendererOnlyRecoversAnIdleVisiblePageToAFreshHome() async throws {
        let f = try await readyFixture()
        var conditions = f.bus.conditions
        conditions.modal = true // The room behind the browser is covered.
        f.bus.update(conditions)
        f.service.grant(control: true)
        XCTAssertTrue(f.service.access.sharing)
        f.service.activity()
        let start = ContinuousClock.now
        var probes = 0
        let silent: RendererHealth.Probe = { _, _ in probes += 1 }
        func tick(_ second: Int) {
            f.service.checkRenderer(now: start.advanced(by: .seconds(second)), probe: silent)
        }
        f.service.editing = true
        for second in 0..<45 { tick(second) }
        f.service.editing = false
        f.web.isHidden = true
        for second in 45..<90 { tick(second) }
        XCTAssertEqual(probes, 0)
        f.web.isHidden = false
        for second in 90..<150 {
            if second == 110 || second == 130 { f.service.activity() }
            tick(second)
        }
        XCTAssertGreaterThan(probes, 0)
        XCTAssertFalse(f.service.recovering)
        f.service.pageChanged()
        for second in 150..<180 { tick(second) }
        XCTAssertFalse(f.service.recovering)
        tick(180)
        XCTAssertTrue(f.service.recovering)
        XCTAssertFalse(f.service.access.sharing)
        XCTAssertNil(f.web.window)
        XCTAssertTrue(f.recoveries.requests.isEmpty)
        for second in 181...230 { tick(second) }
        f.service.recoverIfReady(now: start.advanced(by: .seconds(240)))
        f.service.recoverIfReady(now: start.advanced(by: .seconds(300)))
        let request = try XCTUnwrap(f.recoveries.requests.first)
        XCTAssertEqual(f.recoveries.requests.count, 1)
        XCTAssertEqual(request.url, BrowserAddress.home)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.httpBodyStream)
    }

    @MainActor func testParentFailureIsDeferredAndCloseCancelsAQueuedRecovery() async throws {
        let f = try await readyFixture()
        let child = try XCTUnwrap(f.service.pushChild(over: f.web))
        try f.attachCurrentPage()
        f.service.webViewWebContentProcessDidTerminate(f.web)
        f.service.recoverIfReady(now: ContinuousClock.now.advanced(by: .seconds(600)))
        XCTAssertTrue(f.recoveries.requests.isEmpty)
        XCTAssertTrue(f.service.web === child)
        XCTAssertFalse(f.service.recovering)
        XCTAssertTrue(f.service.popChild())
        XCTAssertTrue(f.service.recovering)
        f.service.close()
        f.service.recoverIfReady(now: ContinuousClock.now.advanced(by: .seconds(600)))
        XCTAssertTrue(f.recoveries.requests.isEmpty)
        XCTAssertFalse(f.bus.browserVisible)
    }

    @MainActor func testVisiblePageRedactionOwnerTakeoverAndClose() async throws {
        let f = try await readyFixture()
        XCTAssertFalse(f.service.access.sharing)
        do { _ = try await f.command("browser.read"); XCTFail("Private page was readable") }
        catch { XCTAssertTrue(error is RoomFailure) }
        f.service.grant(control: true)
        XCTAssertTrue(f.service.access.sharing && f.service.access.allowsChanges)
        XCTAssertTrue(f.web.isUserInteractionEnabled)
        XCTAssertFalse(f.web.accessibilityElementsHidden)
        let summary = try await f.read()
        XCTAssertEqual(summary["control"] as? String, "person")
        let bytes = try JSONSerialization.data(withJSONObject: summary)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("HIDDEN"))
        XCTAssertEqual(summary["title"] as? String, "Garden book")
        XCTAssertTrue((summary["text"] as? String)?.contains("花の庭 Garden") == true)
        let items = try XCTUnwrap(summary["items"] as? [RoomCommand.Object])
        XCTAssertEqual(items.compactMap { $0["id"] as? Int }, [1, 2, 3, 4])
        XCTAssertEqual(items.first?["on_screen"] as? Bool, true)
        XCTAssertEqual(items.last?["on_screen"] as? Bool, false)
        XCTAssertFalse(items.contains { $0["value"] != nil })
        try f.begin("browser.click", ["id": 1])
        let firstPrompt = try await f.prompt("takeover during click approval")
        XCTAssertFalse(f.web.isUserInteractionEnabled)
        XCTAssertTrue(f.web.accessibilityElementsHidden)
        XCTAssertTrue(firstPrompt.detail.contains("Delete garden note"))
        let before = try await f.web.evaluateJavaScript("window.presses")
        XCTAssertEqual(before as? Int, 0)
        f.service.back()
        f.service.respond(true, id: firstPrompt.id)
        do { _ = try await f.result(); XCTFail("An obsolete confirmation fired") }
        catch { XCTAssertTrue(error is RoomFailure) }
        XCTAssertTrue(f.web.isUserInteractionEnabled)
        XCTAssertFalse(f.web.accessibilityElementsHidden)
        XCTAssertEqual(f.service.access.controller, .person)
        XCTAssertFalse(f.service.access.sharing)
        XCTAssertTrue(f.service.requestsPaused)
        try f.begin("browser.read")
        try await f.expectRejection("read after manual back")
        f.service.grant(control: false)
        XCTAssertFalse(f.service.requestsPaused)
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

    @MainActor func testManualTakeoverDeniesAllRequestsUntilLocalRestartEvenAfterClosing() async throws {
        let f = try await readyFixture()
        f.service.offerControl()
        let allow = try XCTUnwrap(f.service.decision)
        f.service.respond(true, id: allow.id)
        XCTAssertTrue(f.service.access.sharing && f.web.isUserInteractionEnabled)
        _ = try await f.command("browser.scroll", ["direction": "down"])
        XCTAssertTrue(f.service.controlled && f.web.accessibilityElementsHidden)
        XCTAssertFalse(f.web.isUserInteractionEnabled)
        f.service.back()
        f.service.expire(now: ContinuousClock.now.advanced(by: .seconds(46)))
        XCTAssertTrue(f.service.requestsPaused && f.web.isUserInteractionEnabled)
        XCTAssertFalse(f.service.controlled || f.service.access.sharing)
        let original = f.web.url
        let commands: [(String, RoomCommand.Object)] = [
            ("browser.read", [:]), ("browser.click", ["id": 1]),
            ("browser.type", ["id": 2, "text": "Rose"]),
            ("browser.scroll", ["direction": "top"]), ("browser.back", [:]),
            ("display.open_browser", ["url": "https://flowers.example/"]), ("display.close_browser", [:])
        ]
        for (name, arguments) in commands {
            try f.begin(name, arguments)
            let label = name == "browser.scroll" ? name + ".top" : name
            try await f.expectRejection(name, reason: "D13 " + label + " execution failed (Person controls browser)")
            XCTAssertNil(f.service.decision)
            XCTAssertEqual(f.web.url, original)
        }
        f.service.offerControl()
        let restart = try XCTUnwrap(f.service.decision)
        f.service.respond(true, id: restart.id)
        XCTAssertFalse(f.service.requestsPaused || f.service.controlled)
        XCTAssertTrue(f.service.access.sharing && f.web.isUserInteractionEnabled)
        let next = try await f.read()
        XCTAssertEqual(next["control"] as? String, "person")
        f.service.takeBack()
        f.service.close()
        try f.begin("display.open_browser", ["url": "https://flowers.example/"])
        try await f.expectRejection("closed after manual stop")
        XCTAssertNil(f.service.web)
    }

    @MainActor func testControllerTimeoutPreservesReadsAndNextOperationWithoutAnotherGrant() async throws {
        let f = try await readyFixture()
        f.service.grant(control: true)
        _ = try await f.command("browser.scroll", ["direction": "down"])
        let lease = f.service.access.lease
        f.service.expire(now: ContinuousClock.now.advanced(by: .seconds(46)))
        XCTAssertNotEqual(f.service.access.lease, lease)
        XCTAssertFalse(f.service.controlled || f.service.requestsPaused)
        XCTAssertTrue(f.service.access.sharing && f.service.access.allowsChanges)
        XCTAssertTrue(f.web.isUserInteractionEnabled)
        let reviewed = try await f.read()
        XCTAssertEqual(reviewed["control"] as? String, "person")
        let resumed = try await f.command("browser.scroll", ["direction": "top"])
        XCTAssertEqual(resumed["y"] as? Int, 0)
        XCTAssertTrue(f.service.controlled)
        XCTAssertFalse(f.web.isUserInteractionEnabled)
    }

    @MainActor func testRemoteHTTPAddressIsUpgradedBeforeApprovalAndNeverLoadsWhenDeclined() async throws {
        let f = try await readyFixture()
        f.service.grant(control: true)
        let original = f.web.url
        try f.begin("display.open_browser", ["url": "http://reading.example/blue"])
        let offer = try await f.prompt("secure address review")
        XCTAssertEqual(offer.detail, "https://reading.example/blue")
        f.service.respond(false, id: offer.id)
        try await f.expectRejection("declined navigation")
        XCTAssertEqual(f.web.url, original)
        XCTAssertFalse(f.web.isLoading)
    }

    @MainActor func testVisibleAndRevealedPrivateFieldsNeverEnterReadOrCompactPage() async throws {
        let f = try await readyFixture()
        _ = try await f.web.evaluateJavaScript("""
            const sampleValues = ["Sunbird", "Lakeshore", "Moonlit", "Claypot", "Lilypad"];
            const group = document.createElement("div");
            group.innerHTML = '<input type="password" placeholder="HIDDEN_A">' +
                '<input type="password" placeholder="HIDDEN_B">' +
                '<input name="account_password" type="text" placeholder="HIDDEN_C">' +
                '<input autocomplete="current-password" type="text" placeholder="HIDDEN_D">' +
                '<input autocomplete="one-time-code" placeholder="HIDDEN_E">';
            document.body.append(group);
            group.querySelectorAll("input").forEach((field, i) => {
                field.value = sampleValues[i];
                if (i === 1) field.type = "text";
                const mirror = document.createElement("p");
                mirror.textContent = "Copy " + field.value;
                const link = document.createElement("a");
                link.href = "/" + field.value;
                link.textContent = "Details";
                const button = document.createElement("button");
                button.setAttribute("aria-label", field.value);
                group.append(mirror, link, button);
            });
            document.querySelector("a").href = "http://reading.example/plants";
            true;
        """)
        f.service.grant(control: true)
        func verify(_ snapshot: RoomCommand.Object) throws {
            let bytes = try JSONSerialization.data(withJSONObject: snapshot)
            let body = String(decoding: bytes, as: UTF8.self)
            for denied in ["HIDDEN", "Sunbird", "Lakeshore", "Moonlit", "Claypot", "Lilypad"] {
                XCTAssertFalse(body.contains(denied))
            }
            XCTAssertTrue(body.contains("Garden"))
            let items = try XCTUnwrap(snapshot["items"] as? [RoomCommand.Object])
            XCTAssertEqual(items.count, 4)
            XCTAssertEqual(items.first(where: { $0["tag"] as? String == "a" })?["href"] as? String,
                           "https://reading.example/plants")
        }
        let reviewed = try await f.read()
        try verify(reviewed)
        try f.begin("browser.type", ["id": 5, "text": "New"])
        try await f.expectRejection("ineligible field")
        try f.begin("browser.click", ["id": 1])
        try await f.approve("safe action on a mixed page")
        try await f.approve("safe compact page")
        let receipt = try await f.result()
        try verify(try XCTUnwrap(receipt["page"] as? RoomCommand.Object))
        _ = try await f.web.evaluateJavaScript("""
            const visibleField = document.getElementById("lookup");
            visibleField.type = "password";
            visibleField.type = "text";
            true;
        """)
        try f.begin("browser.type", ["id": 2, "text": "New"])
        try await f.expectRejection("sensitive field changed after approval")
    }

    @MainActor func testChineseTextFieldsStayPrivateAcrossLabelsRevealAndActionReview() async throws {
        let f = try await readyFixture()
        let originalDocument = f.service.document
        let changed = try await f.web.evaluateJavaScript("""
            const group = document.createElement("div");
            group.innerHTML = '<label>密码<input type="text" value="Mossy"></label>' +
                '<input type="text" name="密碼" placeholder="TestA" value="Grove">' +
                '<input type="text" placeholder="验证码" value="Elmwood">' +
                '<input type="text" aria-label="驗證碼" value="Lilac">' +
                '<input type="text" name="動態碼" placeholder="TestB" value="Juniper">';
            document.body.append(group);
            group.querySelectorAll("input").forEach(field => {
                const copy = document.createElement("p");
                copy.textContent = "Copy " + field.value;
                const link = document.createElement("a");
                link.href = "/" + field.value;
                link.textContent = "Details";
                group.append(copy, link);
            });
            group.querySelector("[name='動態碼']").removeAttribute("name");
            document.title = "Garden Grove";
            document.title === "Garden Grove";
        """)
        XCTAssertEqual(changed as? Bool, true)
        XCTAssertEqual(f.service.document, originalDocument)
        f.expectedTitle = "Garden Grove"
        f.service.grant(control: true)
        func verify(_ snapshot: RoomCommand.Object) throws {
            let bytes = try JSONSerialization.data(withJSONObject: snapshot)
            let body = String(decoding: bytes, as: UTF8.self)
            for privatePart in ["密码", "密碼", "验证码", "驗證碼", "TestA", "TestB",
                                "Mossy", "Grove", "Elmwood", "Lilac", "Juniper"] {
                XCTAssertFalse(body.contains(privatePart), privatePart)
            }
            XCTAssertFalse(body.contains("Garden book"), "A stale page was shared")
            let items = try XCTUnwrap(snapshot["items"] as? [RoomCommand.Object])
            XCTAssertEqual(items.count, 4)
            XCTAssertTrue(body.contains("Find a flower"))
        }
        let first = try await f.read()
        try verify(first)
        try f.begin("browser.type", ["id": 5, "text": "New"])
        try await f.expectRejection("no private text input")
        try f.begin("browser.click", ["id": 1])
        try await f.approve("public action")
        try await f.approve("checked page")
        let receipt = try await f.result()
        try verify(try XCTUnwrap(receipt["page"] as? RoomCommand.Object))
        _ = try await f.web.evaluateJavaScript("document.getElementById('lookup').name = '安全碼'")
        try f.begin("browser.type", ["id": 2, "text": "New"])
        try await f.expectRejection("formerly public field is now private")
        XCTAssertNil(f.service.decision)
    }

    @MainActor func testStaleReplacementSingleApprovedActionTypingAndScrolling() async throws {
        let f = try await readyFixture()
        f.service.grant(control: true)
        _ = try await f.read()
        _ = try await f.web.evaluateJavaScript("document.getElementById('erase').textContent = 'Delete flower note'")
        try f.begin("browser.click", ["id": 1])
        try await f.expectRejection("stale target before approval")
        XCTAssertNil(f.service.decision)
        _ = try await f.read()
        try f.begin("browser.click", ["id": 1])
        try await f.approve("click approval")
        try await f.approve("post-click review")
        let clicked = try await f.result()
        XCTAssertEqual(clicked["clicked"] as? Bool, true)
        XCTAssertNotNil(clicked["page"] as? RoomCommand.Object)
        let presses = try await f.web.evaluateJavaScript("window.presses")
        XCTAssertEqual(presses as? Int, 1)
        try f.begin("browser.type", ["id": 2, "text": "白い花", "submit": true])
        try await f.approve("typing approval")
        try await f.approve("post-submit review")
        let typed = try await f.result()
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

    @MainActor func testOnlyReviewedTextLeavesThePageAsClockAndContentChange() async throws {
        let f = try await readyFixture()
        _ = try await f.web.evaluateJavaScript("""
            const clock = document.createElement("time");
            clock.id = "clock";
            clock.dateTime = "10:21";
            clock.textContent = "10:21";
            document.body.prepend(clock);
            true;
        """)
        f.service.grant(control: true)
        try f.begin("browser.read")
        let initial = try await f.prompt("review before clock change")
        XCTAssertTrue(initial.detail.contains("10:21"))
        _ = try await f.web.evaluateJavaScript("""
            document.getElementById("clock").dateTime = "10:22";
            document.getElementById("clock").textContent = "10:22";
            true;
        """)
        f.service.respond(true, id: initial.id)
        let read = try await f.result()
        let text = try XCTUnwrap(read["text"] as? String)
        XCTAssertTrue(text.contains("10:21"))
        XCTAssertFalse(text.contains("10:22"))

        // A separate noninteractive clock does not retarget the button.
        try f.begin("browser.click", ["id": 1])
        let click = try await f.prompt("click beside independent clock")
        _ = try await f.web.evaluateJavaScript("document.getElementById('clock').firstChild.data = '10:23'")
        f.service.respond(true, id: click.id)
        let after = try await f.prompt("review after clock change")
        XCTAssertTrue(after.detail.contains("10:23"))
        _ = try await f.web.evaluateJavaScript("""
            document.querySelector("p").textContent = "Unreviewed bulletin";
            document.querySelector("p").setAttribute("data-edition", "new");
            true;
        """)
        f.service.respond(true, id: after.id)
        let changed = try await f.result()
        let reviewedPage = try XCTUnwrap(changed["page"] as? RoomCommand.Object)
        let reviewedText = try XCTUnwrap(reviewedPage["text"] as? String)
        XCTAssertTrue(reviewedText.contains("10:23"))
        XCTAssertTrue(reviewedText.contains("花の庭 Garden"))
        XCTAssertFalse(reviewedText.contains("Unreviewed bulletin"))

        // The approved copy is readable, while a new action on a changed
        // document must be rejected until there is another reviewed read.
        try f.begin("browser.click", ["id": 1])
        try await f.expectRejection("outdated action context")
        let count = try await f.web.evaluateJavaScript("window.presses")
        XCTAssertEqual(count as? Int, 1)
    }

    @MainActor func testApprovalCannotFollowAReplacedElementOrAChangedQuery() async throws {
        let f = try await readyFixture()
        _ = try await f.web.evaluateJavaScript("""
            window.followed = 0;
            document.querySelector("a").addEventListener("click", event => {
                event.preventDefault();
                window.followed++;
            });
            true;
        """)
        f.service.grant(control: true)
        _ = try await f.read()
        try f.begin("browser.click", ["id": 1])
        let original = try await f.prompt("approval before replacement")
        _ = try await f.web.evaluateJavaScript("""
            const oldButton = document.getElementById("erase");
            const replacement = oldButton.cloneNode(true);
            replacement.addEventListener("click", () => window.presses++);
            oldButton.replaceWith(replacement);
            true;
        """)
        f.service.respond(true, id: original.id)
        try await f.expectRejection("same-label replacement")
        let presses = try await f.web.evaluateJavaScript("window.presses")
        XCTAssertEqual(presses as? Int, 0)

        _ = try await f.read()
        try f.begin("browser.click", ["id": 3])
        let link = try await f.prompt("approval before link change")
        XCTAssertTrue(link.detail.contains("/plants"))
        XCTAssertFalse(link.detail.contains("section="))
        _ = try await f.web.evaluateJavaScript("document.querySelector('a').href = '/plants?section=other'")
        f.service.respond(true, id: link.id)
        try await f.expectRejection("changed query behind the same public path")
        let followed = try await f.web.evaluateJavaScript("window.followed")
        XCTAssertEqual(followed as? Int, 0)
    }

    @MainActor func testInputHandlerCannotRedirectAnApprovedFormSubmission() async throws {
        let f = try await readyFixture()
        _ = try await f.web.evaluateJavaScript("""
            window.submitted = 0;
            const searchForm = document.createElement("form");
            searchForm.action = "/search?edition=first";
            const lookup = document.getElementById("lookup");
            lookup.before(searchForm);
            searchForm.append(lookup);
            searchForm.addEventListener("submit", event => {
                event.preventDefault();
                window.submitted++;
            });
            lookup.addEventListener("input", () => { searchForm.action = "/search?edition=second"; });
            true;
        """)
        f.service.grant(control: true)
        _ = try await f.read()
        try f.begin("browser.type", ["id": 2, "text": "青い花", "submit": true])
        try await f.approve("approved text and original submission")
        try await f.expectRejection("form retargeted by input handler")
        let counts = try await f.web.evaluateJavaScript("[window.edits, window.submitted, window.enters]")
        XCTAssertEqual(counts as? [Int], [1, 0, 0])
    }

    @MainActor func testQueuedReadCannotOutliveControlButOwnerCanReviewAgain() async throws {
        let f = try await readyFixture()
        f.service.grant(control: true)
        let old = try await f.prepare("browser.read", approvals: 1)
        _ = try await f.transfer(old, allowed: false) {
            f.service.takeBack()
        }
        XCTAssertEqual(f.service.access.controller, .person)
        XCTAssertFalse(f.service.access.sharing)
        XCTAssertTrue(f.service.requestsPaused)
        try f.begin("browser.read")
        try await f.expectRejection("read remains off after manual takeover")
        f.service.grant(control: false)
        let fresh = try await f.prepare("browser.read", approvals: 1)
        XCTAssertEqual(fresh.payload["control"] as? String, "person")
        let sent = try await f.transfer(fresh, allowed: true) {
            _ = try await f.web.evaluateJavaScript("document.querySelector('p').textContent = 'UNREVIEWED'")
        }
        XCTAssertNotNil(sent.range(of: Data("Garden book".utf8)))
        XCTAssertNil(sent.range(of: Data("UNREVIEWED".utf8)))
        XCTAssertNil(sent.range(of: Data("HIDDEN".utf8)))
        XCTAssertNil(f.service.delivery)
        let revoked = try await f.prepare("browser.read", approvals: 1)
        _ = try await f.transfer(revoked, allowed: false) {
            f.service.takeBack()
            f.service.grant(control: false)
        }
    }

    @MainActor func testExpiredBrowserQuestionCannotApproveItsSuccessorOrExecuteAnOldAction() async throws {
        let f = try await readyFixture()
        f.service.offerControl()
        let first = try XCTUnwrap(f.service.decision)
        f.service.expire(now: first.validity.limit)
        XCTAssertNil(f.service.decision)
        XCTAssertFalse(f.service.access.sharing)
        f.service.offerControl()
        let current = try XCTUnwrap(f.service.decision)
        f.service.respond(true, id: first.id)
        XCTAssertEqual(f.service.decision?.id, current.id)
        XCTAssertFalse(f.service.access.sharing)
        f.service.respond(true, id: current.id)
        XCTAssertTrue(f.service.access.sharing)
        _ = try await f.read()
        try f.begin("browser.click", ["id": 1])
        let action = try await f.prompt("timed action")
        f.service.expire(now: action.validity.limit)
        f.service.respond(true, id: action.id)
        try await f.expectRejection("expired action")
        let presses = try await f.web.evaluateJavaScript("window.presses")
        XCTAssertEqual(presses as? Int, 0)
        XCTAssertNil(f.service.decision)
        XCTAssertTrue(f.service.access.sharing)
        XCTAssertTrue(f.web.isUserInteractionEnabled)
    }

    @MainActor func testReverifiedRegistrationCannotReuseAnEarlierClickOrItsAnswer() async throws {
        let f = try await readyFixture()
        f.service.grant(control: true)
        _ = try await f.read()
        try f.begin("browser.click", ["id": 1])
        let old = try await f.prompt("action before interruption")
        let original = BrowserRecipient(f.bus.link)
        f.bus.link.vaultAccess = .locked
        f.bus.link.vaultAccess = .ready
        XCTAssertEqual(BrowserRecipient(f.bus.link), original)
        XCTAssertFalse(f.service.access.sharing)
        XCTAssertNil(f.service.latest)
        XCTAssertNil(f.service.decision)
        f.service.respond(true, id: old.id)
        try await f.expectRejection("action before re-verification")
        f.service.grant(control: true)
        try f.begin("browser.click", ["id": 1])
        try await f.expectRejection("old target before fresh read")
        _ = try await f.read()
        try f.begin("browser.click", ["id": 1])
        let fresh = try await f.prompt("new action after re-verification")
        XCTAssertNotEqual(old.id, fresh.id)
        f.service.respond(true, id: old.id)
        XCTAssertEqual(f.service.decision?.id, fresh.id)
        f.service.respond(false, id: fresh.id)
        try await f.expectRejection("fresh action declined")
        let presses = try await f.web.evaluateJavaScript("window.presses")
        XCTAssertEqual(presses as? Int, 0)
    }

    @MainActor func testQueuedExcerptChecksElapsedTimeEvenBeforeTheNextTimerTick() async throws {
        let f = try await readyFixture()
        f.service.grant(control: true)
        for heartbeat in [false, true] {
            let old = try await f.prepare("browser.read", approvals: 1)
            let target = try XCTUnwrap(f.service.latest)
            let bytes = try await f.transfer(old, allowed: false) {
                if heartbeat {
                    f.service.expire(now: target.validity.limit)
                } else {
                    // Simulate a wall clock that still has time left on an
                    // otherwise identical review that is 35 seconds old.
                    let elapsed = ContinuousClock.now.advanced(by: .seconds(-35))
                    let expired = BrowserReviewWindow(date: .now, now: elapsed)
                    XCTAssertGreaterThan(expired.expires, Date.now)
                    f.service.latest = BrowserTargets(lease: target.lease, document: target.document,
                        ticket: target.ticket, approval: target.approval, validity: expired, items: target.items)
                }
                XCTAssertFalse(old.authorized)
            }
            XCTAssertTrue(bytes.isEmpty)
            XCTAssertNil(f.service.delivery)
            XCTAssertNil(f.service.latest)
            XCTAssertTrue(f.service.access.sharing)
        }
        let fresh = try await f.prepare("browser.read", approvals: 1)
        let sent = try await f.transfer(fresh, allowed: true) {}
        XCTAssertFalse(sent.isEmpty)
    }

    @MainActor func testSameNameActiveThreadChangeCancelsReviewAndQueuedBytesUntilFreshGrant() async throws {
        let f = try await readyFixture()
        // A saved side conversation can have the same name as the primary one.
        let side = UUID()
        f.bus.link.activeChat = "Main"
        f.service.grant(control: false)
        let main = BrowserRecipient(f.bus.link)
        try f.begin("browser.read")
        let pending = try await f.prompt("primary conversation review")
        f.bus.link.activeChatID = side
        XCTAssertNotEqual(BrowserRecipient(f.bus.link), main)
        XCTAssertNil(f.service.decision)
        XCTAssertFalse(f.service.access.sharing)
        f.service.respond(true, id: pending.id)
        try await f.expectRejection("expired primary conversation review")

        f.service.grant(control: false)
        let queued = try await f.prepare("browser.read", approvals: 1)
        let bytes = try await f.transfer(queued, allowed: false) {
            f.bus.link.activeChatID = nil
            f.bus.link.activeChatID = side
            XCTAssertNil(f.service.latest)
            XCTAssertNil(f.service.delivery)
            XCTAssertFalse(f.service.access.sharing)
            XCTAssertTrue(f.web.isUserInteractionEnabled)
        }
        XCTAssertTrue(bytes.isEmpty)
        try f.begin("browser.read")
        try await f.expectRejection("same-name round trip requires a fresh grant")
        f.service.grant(control: false)
        let fresh = try await f.prepare("browser.read", approvals: 1)
        let allowed = try await f.transfer(fresh, allowed: true) {
            f.bus.link.activeChatID = side
            f.bus.link.name = "New display name"
        }
        XCTAssertFalse(allowed.isEmpty)
    }

    /// Inspect the proposed request and cancel at WebKit's boundary. Neither
    /// an address test nor an erroneously accepted approval may leave the app.
    @MainActor private final class InitialPageStop: NSObject, WKNavigationDelegate {
        private(set) var attempted = 0
        private(set) var request: URLRequest?

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let scheme = action.request.url?.scheme, ["http", "https"].contains(scheme) {
                attempted += 1
                request = action.request
            }
            decisionHandler(.cancel)
        }

        func firstRequest() async throws -> URLRequest {
            let limit = ContinuousClock.now.advanced(by: .seconds(5))
            while request == nil && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(10))
            }
            return try XCTUnwrap(request)
        }
    }

    @MainActor func testUnchangedAddressUsesTheDisplayedPageInAFreshGETAfterLocationChanges() async throws {
        let f = try await readyFixture()
        let blocker = InitialPageStop()
        f.web.navigationDelegate = blocker
        let original = try XCTUnwrap(URL(string: "https://reading.example/a%2Fb?q=x%26y"))
        let other = try XCTUnwrap(URL(string: "https://reading.example/a/b?q=x&y"))
        f.service.grant(control: true)
        f.service.location = original
        f.service.edit()
        XCTAssertEqual(f.service.draft, other.absoluteString)
        XCTAssertThrowsError(try f.service.beginControl())
        // A new page can have the very same text after decoding.
        f.service.pageChanged()
        f.service.location = other
        XCTAssertTrue(f.service.editing && f.service.access.sharing)
        f.service.submitAddress()
        f.service.submitAddress()
        XCTAssertFalse(f.service.editing || f.service.access.sharing)
        XCTAssertTrue(f.service.draft.isEmpty)
        XCTAssertEqual(f.service.requested?.absoluteString, original.absoluteString)
        let request = try await blocker.firstRequest()
        XCTAssertEqual(blocker.attempted, 1)
        XCTAssertEqual(request.url?.absoluteString, original.absoluteString)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.httpBodyStream)
    }

    @MainActor func testBackClearsTheAddressEditAndCannotResubmitItOnANewPage() async throws {
        let f = try await readyFixture()
        let blocker = InitialPageStop()
        f.web.navigationDelegate = blocker
        let first = try XCTUnwrap(URL(string: "https://reading.example/page%2Fone"))
        let next = try XCTUnwrap(URL(string: "https://reading.example/page/one"))
        f.service.grant(control: false)
        f.service.location = first
        f.service.edit()
        XCTAssertEqual(f.service.draft, next.absoluteString)
        f.service.back()
        f.service.submitAddress()
        XCTAssertTrue(f.service.access.sharing && f.bus.browserVisible)
        XCTAssertFalse(f.service.editing)
        XCTAssertTrue(f.service.draft.isEmpty)
        XCTAssertNil(f.service.requested)
        f.service.location = next
        f.service.edit()
        XCTAssertEqual(f.service.draft, next.absoluteString)
        f.service.draft = "file:///book"
        f.service.submitAddress()
        XCTAssertTrue(f.service.editing && f.service.access.sharing)
        XCTAssertNotNil(f.service.message)
        XCTAssertNil(f.service.requested)
        XCTAssertEqual(blocker.attempted, 0)
        f.service.draft = next.absoluteString
        f.service.submitAddress()
        XCTAssertEqual(f.service.requested?.absoluteString, next.absoluteString)
        XCTAssertFalse(f.service.editing || f.service.access.sharing)
        let request = try await blocker.firstRequest()
        XCTAssertEqual(blocker.attempted, 1)
        XCTAssertEqual(request.url?.absoluteString, next.absoluteString)
    }

    @MainActor func testFirstPageRequiresTheSamePhoneProofEvenWhenConversationsStayAllowed() async throws {
        enum Loss: CaseIterable { case gone, anotherProof, afterTap }
        let f = try await readyFixture()
        let bus = f.bus
        f.service.close()
        bus.passcodeSet = true
        bus.trustedDevicePresent = true
        var snapshot = bus.conditions
        snapshot.authorized = true
        bus.update(snapshot)
        let gate = bus.chatPermissionRevision
        let blocker = InitialPageStop()
        let url = "https://reading.example/blue"
        var questions: [UUID] = []
        bus.authorizeQuestion = { question in
            XCTAssertEqual(question.kind, .browser)
            XCTAssertEqual(question.message, url)
            XCTAssertTrue(question.valid())
            questions.append(question.id)
            return true
        }

        @MainActor func requestPage() async throws -> BrowserDecision {
            try f.begin("display.open_browser", ["url": url])
            let limit = ContinuousClock.now.advanced(by: .seconds(4))
            while f.service.web == nil && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(10))
            }
            let page = try XCTUnwrap(f.service.web)
            page.navigationDelegate = blocker
            try f.attachCurrentPage()
            let review = try await f.prompt("initial page after identity check")
            XCTAssertEqual(review.detail, url)
            XCTAssertFalse(f.service.access.sharing)
            XCTAssertNil(f.service.requested)
            return review
        }

        for loss in Loss.allCases {
            bus.trustedDevicePresent = true
            let review = try await requestPage()
            XCTAssertTrue(questions.isEmpty)
            if loss == .afterTap {
                // The continuation is still queued on this main actor.
                f.service.respond(true, id: review.id)
            }
            bus.trustedDevicePresent = false
            if loss != .gone { bus.trustedDevicePresent = true }
            XCTAssertEqual(bus.chatPermissionRevision, gate)
            XCTAssertTrue(bus.chatAllowed)
            XCTAssertNil(f.service.decision)
            XCTAssertFalse(bus.browserDecisionVisible)
            f.service.respond(true, id: review.id)
            try await f.expectRejection("a former phone must not open this page")
            XCTAssertNil(f.service.web)
            XCTAssertNil(f.service.requested)
            XCTAssertNil(f.service.operation)
            XCTAssertFalse(f.service.access.sharing)
            XCTAssertFalse(bus.browserVisible)
        }

        // The display snapshot still says authorized. A fresh scoped owner
        // check must precede the next page, whose own review can still be denied.
        bus.trustedDevicePresent = false
        XCTAssertTrue(bus.conditions.authorized)
        let fresh = try await requestPage()
        XCTAssertEqual(questions.count, 1)
        XCTAssertNotEqual(questions.first, fresh.id)
        bus.trustedDevicePresent = true
        bus.trustedDevicePresent = false
        XCTAssertEqual(f.service.decision?.id, fresh.id)
        f.service.respond(false, id: fresh.id)
        try await f.expectRejection("a verified owner can still refuse sharing")
        XCTAssertFalse(f.service.access.sharing)
        XCTAssertNil(f.service.web)
        XCTAssertEqual(blocker.attempted, 0)
    }

    @MainActor func testIndependentPhoneProofDoesNotRetireAnAlreadySharedPage() async throws {
        let f = try await readyFixture()
        f.bus.passcodeSet = true
        f.bus.trustedDevicePresent = true
        f.service.grant(control: false)
        let lease = f.service.access.lease
        try f.begin("browser.read")
        let review = try await f.prompt("owner review on an existing page")
        f.bus.trustedDevicePresent = false
        XCTAssertTrue(f.bus.chatAllowed)
        XCTAssertTrue(f.service.access.sharing)
        XCTAssertEqual(f.service.access.lease, lease)
        XCTAssertEqual(f.service.decision?.id, review.id)
        f.service.respond(true, id: review.id)
        let result = try await f.result()
        XCTAssertEqual(result["title"] as? String, "Garden book")
    }

    @MainActor func testInitialBrowserPINIsBoundBeforePageExistsEvenOnSameNameRoundTrip() async throws {
        let f = try await readyFixture()
        f.service.close()
        f.bus.link.activeChat = "Main"
        f.bus.passcodeSet = true
        var offered: UUID?
        var retired: UUID?
        f.bus.retireQuestion = { retired = $0 }
        f.bus.authorizeOwner = { XCTFail("An unscoped PIN cannot authorize a new page"); return false }
        f.bus.authorizeQuestion = { [weak f] request in
            guard let f else { return false }
            XCTAssertEqual(request.kind, .browser)
            XCTAssertEqual(request.message, "https://reading.example/blue")
            XCTAssertTrue(request.valid())
            XCTAssertNil(f.service.web)
            offered = request.id
            f.bus.link.activeChatID = UUID()
            f.bus.link.activeChatID = nil
            XCTAssertFalse(request.valid())
            // Simulate a late accepted PIN even though the dialog was retired.
            return true
        }
        try f.begin("display.open_browser", ["url": "https://reading.example/blue"])
        try await f.expectRejection("PIN completed after a destination round trip")
        XCTAssertNotNil(offered)
        XCTAssertEqual(retired, offered)
        XCTAssertNil(f.service.operation)
        XCTAssertNil(f.service.web)
        XCTAssertFalse(f.bus.browserVisible)
        XCTAssertFalse(f.bus.browserDecisionVisible)
    }

    #if DEBUG
    @MainActor private func approvalBrowser() -> MuseBrowser {
        let area = browserArea()
        let browser = MuseBrowser(stores: area.stores)
        area.observe(browser)
        return browser
    }

    @MainActor private func unlockedBrowserScene() async throws -> UIWindowScene {
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        repeat {
            if UIApplication.shared.isProtectedDataAvailable,
               let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                    .first(where: { $0.activationState == .foregroundActive }) {
                return scene
            }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        throw Failure(description: "Browser review requires a foreground, unlocked scene")
    }

    @MainActor func testValidUnlockOnlyReachesPageReviewAndRefusalLeavesTheBrowserPrivate() async throws {
        let scene = try await unlockedBrowserScene()
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        let browser = approvalBrowser()
        let room = RoomController(display: RoomPreviewScreen(), defaults: RoomPreviewDefaults.isolated(),
                                  installFeatures: { bus, _ in browser.install(in: bus) })
        let bus = room.bus
        defer {
            room.phaseChanged(.background)
            browser.close()
            let restore = window.isKeyWindow
            window.isHidden = true
            window.rootViewController = nil
            if restore, let previousKey, !previousKey.isHidden { previousKey.makeKey() }
        }
        room.foreground = true
        bus.link.owner = "synthetic-browser"
        bus.link.status = .ready
        bus.link.vaultAccess = .ready
        bus.link.activeChat = "Main"
        bus.link.activeChatID = UUID()
        bus.passcodeSet = true
        room.sync()
        let recipient = BrowserRecipient(bus.link)
        let url = "https://reading.example/blue"
        let open = try XCTUnwrap(bus.commands["display.open_browser"])
        let read = try XCTUnwrap(bus.commands["browser.read"])
        @MainActor func cannotRead(_ reason: String? = nil) async {
            XCTAssertFalse(browser.access.sharing)
            XCTAssertFalse(browser.controlled)
            do {
                _ = try await read.run([:])
                XCTFail("The browser disclosed a page before approval")
            } catch {
                XCTAssertTrue(error is RoomFailure)
                if let reason { XCTAssertEqual((error as? RoomFailure)?.reason, reason) }
            }
            XCTAssertNil(browser.latest)
            XCTAssertNil(browser.delivery)
        }
        let opening = Task { @MainActor in
            do {
                _ = try await open.run(["url": url])
                return "opened"
            } catch let failure as RoomFailure { return failure.reason }
            catch { return "unexpected failure" }
        }
        defer { opening.cancel() }
        let first = ContinuousClock.now.advanced(by: .seconds(3))
        while room.approval == nil && ContinuousClock.now < first {
            try await Task.sleep(for: .milliseconds(10))
        }
        let unlock = try XCTUnwrap(room.unlockTarget)
        let request = try XCTUnwrap(room.approval)
        XCTAssertEqual(request.question?.kind, .browser)
        XCTAssertEqual(request.message, url)
        XCTAssertEqual(room.destination(for: .consent), .unlock)
        await cannotRead()

        // Enter the same .allowed branch as AccessGate, without setting,
        // checking or changing any real passcode or device credentials.
        XCTAssertTrue(room.acceptUnlock(unlock))
        room.sync()
        XCTAssertTrue(room.unlocked)
        XCTAssertEqual(room.destination(for: .consent), .consent)
        XCTAssertEqual(room.approval?.id, request.id)
        XCTAssertNil(browser.web)
        await cannotRead()
        room.resolveApproval(true, id: request.id)
        room.sync()
        XCTAssertFalse(room.unlocked)
        XCTAssertNil(room.approval)
        XCTAssertFalse(room.acceptUnlock(unlock))

        let second = ContinuousClock.now.advanced(by: .seconds(3))
        while browser.web == nil && ContinuousClock.now < second {
            try await Task.sleep(for: .milliseconds(10))
        }
        let page = try XCTUnwrap(browser.web)
        page.frame = host.view.bounds
        host.view.addSubview(page)
        window.layoutIfNeeded()
        host.view.layoutIfNeeded()
        room.sync()
        XCTAssertTrue(browser.visible)
        let third = ContinuousClock.now.advanced(by: .seconds(3))
        while browser.decision == nil && ContinuousClock.now < third {
            try await Task.sleep(for: .milliseconds(10))
        }
        room.sync()
        let review = try XCTUnwrap(browser.decision)
        XCTAssertEqual(review.detail, url)
        XCTAssertNotEqual(review.id, request.id)
        XCTAssertEqual(BrowserRecipient(bus.link), recipient)
        XCTAssertTrue(bus.browserDecisionVisible)
        XCTAssertTrue(bus.conditions.browserDecisionOnly)
        XCTAssertNil(browser.requested)
        XCTAssertNotEqual(page.url?.absoluteString, url)
        await cannotRead("Person controls browser")
        XCTAssertEqual(browser.decision?.id, review.id)

        browser.respond(false, id: review.id)
        let result = await opening.value
        room.sync()
        XCTAssertEqual(result, "Open declined or canceled")
        browser.respond(true, id: review.id)
        XCTAssertFalse(bus.browserVisible)
        XCTAssertFalse(bus.browserDecisionVisible)
        XCTAssertNil(browser.web)
        XCTAssertNil(browser.operation)
        XCTAssertNil(browser.requested)
        XCTAssertNotEqual(page.url?.absoluteString, url)
        await cannotRead()
    }

    @MainActor func testInterruptionAfterOwnerDecisionAndBeforeWebViewCancelsInitialOpen() async throws {
        _ = try await unlockedBrowserScene()
        let browser = approvalBrowser()
        let room = RoomController(display: RoomPreviewScreen(), defaults: RoomPreviewDefaults.isolated(),
                                  installFeatures: { bus, _ in browser.install(in: bus) })
        let bus = room.bus
        defer {
            room.phaseChanged(.background)
            browser.close()
        }
        room.foreground = true
        bus.link.owner = "synthetic-browser"
        bus.link.status = .ready
        bus.link.vaultAccess = .ready
        bus.link.activeChat = "Main"
        bus.passcodeSet = true
        room.sync()
        let command = try XCTUnwrap(bus.commands["display.open_browser"])
        enum Interruption: CaseIterable { case phone, card, background, registration }
        var previous: UUID?
        for event in Interruption.allCases {
            let first = Task { @MainActor in
                do {
                    _ = try await command.run(["url": "https://reading.example/blue"])
                    return false
                } catch { return error is RoomFailure }
            }
            defer { first.cancel() }
            let limit = ContinuousClock.now.advanced(by: .seconds(3))
            while room.approval == nil && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(10))
            }
            let old = try XCTUnwrap(room.unlockTarget)
            let approval = try XCTUnwrap(room.approval)
            let question = try XCTUnwrap(approval.question)
            XCTAssertNotEqual(previous, question.id)
            previous = question.id
            XCTAssertTrue(room.acceptUnlock(old))
            room.sync()
            room.resolveApproval(true, id: approval.id)
            room.sync()
            XCTAssertNil(room.approval)
            XCTAssertNil(browser.web)
            XCTAssertTrue(question.valid())
            XCTAssertEqual(browser.operation, question.id)
            // Still on the same main-actor turn. The owner decision returned
            // but the continuation has not yet attached any web view.
            switch event {
            case .phone:
                bus.phoneBusy = true
                bus.phoneBusy = false
            case .card:
                bus.phoneCardVisible = true
                bus.phoneCardVisible = false
            case .background:
                let state = bus.conditions
                var hidden = state
                hidden.foreground = false
                bus.update(hidden)
                bus.update(state)
            case .registration:
                bus.link.vaultAccess = .locked
                bus.link.vaultAccess = .ready
            }
            XCTAssertNil(browser.operation)
            XCTAssertFalse(question.valid())
            XCTAssertFalse(room.acceptUnlock(old))
            room.sync()
            let rejected = await first.value
            XCTAssertTrue(rejected)
            XCTAssertNil(browser.web)
            XCTAssertNil(browser.requested)
            XCTAssertFalse(bus.browserVisible || bus.browserDecisionVisible || browser.access.sharing)
        }
    }

    @MainActor func testActiveThreadChangeClosesTheActualBrowserUnlockAndRejectsItsLatePIN() async throws {
        _ = try await unlockedBrowserScene()
        let browser = approvalBrowser()
        let room = RoomController(display: RoomPreviewScreen(), defaults: RoomPreviewDefaults.isolated(),
                                  installFeatures: { bus, _ in browser.install(in: bus) })
        let bus = room.bus
        defer {
            room.phaseChanged(.background)
            browser.close()
        }
        room.foreground = true
        bus.link.owner = "synthetic-browser"
        bus.link.status = .ready
        bus.link.vaultAccess = .ready
        bus.link.activeChat = "Main"
        bus.passcodeSet = true
        room.sync()
        let command = try XCTUnwrap(bus.commands["display.open_browser"])
        let first = Task { @MainActor in
            do {
                _ = try await command.run(["url": "https://reading.example/blue"])
                return false
            } catch { return error is RoomFailure }
        }
        defer { first.cancel() }
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while room.approval == nil && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        let old = try XCTUnwrap(room.unlockTarget)
        let question = try XCTUnwrap(room.approval?.question)
        XCTAssertEqual(question.kind, .browser)
        XCTAssertTrue(question.valid())
        do {
            _ = try await command.run(["url": "https://reading.example/other"])
            XCTFail("A second page replaced the pending PIN")
        } catch { XCTAssertTrue(error is RoomFailure) }
        XCTAssertEqual(room.unlockTarget, old)
        bus.link.activeChatID = UUID()
        bus.link.activeChatID = nil
        XCTAssertNil(room.approval)
        XCTAssertNil(room.unlockTarget)
        XCTAssertFalse(question.valid())
        XCTAssertFalse(room.acceptUnlock(old))
        let rejected = await first.value
        XCTAssertTrue(rejected)
        XCTAssertFalse(room.unlocked)
        XCTAssertFalse(bus.browserVisible)
        XCTAssertNil(browser.web)
    }
    #endif

    @MainActor func testQueuedPageCannotCrossDestinationDocumentOrOwner() async throws {
        let f = try await readyFixture()
        f.service.grant(control: true)
        let changed = try await f.prepare("browser.read", approvals: 1)
        _ = try await f.transfer(changed, allowed: false) {
            f.bus.link.selectionID = UUID()
            f.bus.link.selectionID = nil
        }
        f.service.grant(control: true)
        let locked = try await f.prepare("browser.read", approvals: 1)
        _ = try await f.transfer(locked, allowed: false) {
            f.bus.link.vaultAccess = .locked
            XCTAssertFalse(f.service.canShare)
            f.bus.link.vaultAccess = .ready
            XCTAssertFalse(f.service.access.sharing)
        }
        f.service.grant(control: true)
        let replaced = try await f.prepare("browser.read", approvals: 1)
        _ = try await f.transfer(replaced, allowed: false) {
            _ = try await f.web.evaluateJavaScript("document.body.replaceWith(document.body.cloneNode(true)); true;")
        }
        XCTAssertNil(f.service.latest)
        let reset = try await f.prepare("browser.read", approvals: 1)
        _ = try await f.transfer(reset, allowed: false) {
            f.bus.discardOwner()
        }
        XCTAssertFalse(f.bus.browserVisible)
        XCTAssertNil(f.service.web)
    }

    @MainActor func testQueuedCompactPageAndScrollRequireAVisibleCurrentSource() async throws {
        let f = try await readyFixture()
        f.service.grant(control: true)
        _ = try await f.read()
        let click = try await f.prepare("browser.click", ["id": 1], approvals: 2)
        XCTAssertNotNil(click.payload["page"] as? RoomCommand.Object)
        _ = try await f.transfer(click, allowed: false) { f.web.isHidden = true }
        f.web.isHidden = false
        let count = try await f.web.evaluateJavaScript("window.presses")
        XCTAssertEqual(count as? Int, 1)
        let position = try await f.prepare("browser.scroll", ["direction": "down"], approvals: 0)
        XCTAssertGreaterThan(try XCTUnwrap(position.payload["y"] as? Int), 0)
        _ = try await f.transfer(position, allowed: false) {
            _ = try await f.web.evaluateJavaScript("window.scrollTo({top:0,behavior:'instant'}); true;")
        }
        let suspended = try await f.prepare("browser.scroll", ["direction": "down"], approvals: 0)
        _ = try await f.transfer(suspended, allowed: false) {
            var state = f.bus.conditions
            state.foreground = false
            f.bus.update(state)
            state.foreground = true
            f.bus.update(state)
        }
        XCTAssertFalse(f.service.access.sharing)
    }

    @MainActor func testScrollFreezesOnlyRenderedPositionAfterDelayedLayoutAndMovesOnce() async throws {
        let f = try await readyFixture()
        f.service.grant(control: true)
        try await f.monitorScroll()
        let down = try await f.command("browser.scroll", ["direction": "down"])
        let rendered = try await f.scrollState()
        XCTAssertEqual(rendered[0], 1)
        XCTAssertEqual(rendered[1], 2)
        XCTAssertGreaterThan(rendered[2], 0)
        XCTAssertEqual(down["y"] as? Int, rendered[2])
        XCTAssertEqual(down["height"] as? Int, rendered[3])
        let top = try await f.command("browser.scroll", ["direction": "top"])
        let returned = try await f.scrollState()
        XCTAssertEqual(returned[0], 2)
        XCTAssertEqual(returned[2], 0)
        XCTAssertEqual(top["y"] as? Int, returned[2])
        XCTAssertEqual(top["height"] as? Int, returned[3])
    }

    @MainActor func testSettledScrollCannotCrossDocumentReplacementOrControlHandback() async throws {
        let f = try await readyFixture()
        f.service.grant(control: true)
        try await f.monitorScroll()
        let first = try await f.prepare("browser.scroll", ["direction": "down"], approvals: 0)
        _ = try await f.transfer(first, allowed: false) {
            _ = try await f.web.evaluateJavaScript("document.body.replaceWith(document.body.cloneNode(true)); true;")
        }
        let second = try await f.prepare("browser.scroll", ["direction": "top"], approvals: 0)
        _ = try await f.transfer(second, allowed: false) {
            f.service.takeBack()
            f.service.grant(control: true)
        }
        let rendered = try await f.scrollState()
        XCTAssertEqual(rendered[0], 2)
        XCTAssertNil(f.service.delivery)
    }

    @MainActor func testMovingLayoutTimesOutAndCannotPublishAfterCancelOrTakeover() async throws {
        let f = try await readyFixture()
        f.service.grant(control: true)
        try await f.monitorScroll(continuous: true)
        try f.begin("browser.scroll", ["direction": "down"], hold: true)
        try await f.waitForMovement(1)
        try await f.expectRejection("continuous layout", reason: "Scroll did not settle")
        XCTAssertNil(f.service.delivery)
        let moving = try await f.scrollState()
        XCTAssertEqual(moving[0], 1)
        XCTAssertGreaterThan(moving[1], 2)

        try f.begin("browser.scroll", ["direction": "top"], hold: true)
        try await f.waitForMovement(2)
        f.cancelCommand()
        try await f.expectRejection("cancel during settlement", reason: "Scroll canceled")
        XCTAssertNil(f.service.delivery)
        XCTAssertTrue(f.service.controlled)

        try f.begin("browser.scroll", ["direction": "down"], hold: true)
        try await f.waitForMovement(3)
        f.service.takeBack()
        try await f.expectRejection("takeover during settlement", reason: "Visible browser permission required")
        let stopped = try await f.scrollState()
        XCTAssertEqual(stopped[0], 3)
        XCTAssertNil(f.service.delivery)
        XCTAssertFalse(f.service.controlled)
        XCTAssertTrue(f.web.isUserInteractionEnabled)
    }

    @MainActor func testBrowserApprovalDuringACallSurvivesItsOwnPendingFlagAndDelayedRelease() async throws {
        let f = try await readyFixture()
        f.bus.media.phase = .listen
        f.bus.media.capturing = true
        f.bus.media.countdown = 5
        var browsing = f.bus.conditions
        browsing.linked = true
        browsing.inCall = true
        browsing.modal = true
        browsing.preserveCall = true
        browsing.phase = .listen
        f.bus.update(browsing)
        // Hold synchronously as the app does, but delay clearing the snapshot
        // until *after* approval and delivery. No physical media is opened.
        f.bus.refreshBrowserDecision = { [weak bus = f.bus] in
            guard let bus, bus.browserDecisionVisible else { return }
            var reviewing = bus.conditions
            reviewing.holdInput = true
            reviewing.pendingDecision = true
            reviewing.browserDecisionOnly = true
            bus.update(reviewing)
        }
        f.service.edit()
        XCTAssertTrue(f.service.editing)
        XCTAssertTrue(f.bus.conditions.permitsConversation(existing: true))
        XCTAssertFalse(f.bus.conditions.holdInput)
        f.service.back()

        f.service.offerControl()
        let canceled = try XCTUnwrap(f.service.decision)
        XCTAssertTrue(f.bus.browserDecisionVisible && f.bus.conditions.holdInput)
        XCTAssertFalse(f.web.isUserInteractionEnabled)
        f.service.back()
        f.service.respond(true, id: canceled.id)
        XCTAssertFalse(f.service.controlled || f.bus.browserDecisionVisible)
        XCTAssertTrue(f.web.isUserInteractionEnabled)
        f.bus.update(browsing)
        f.service.offerControl()
        let offer = try XCTUnwrap(f.service.decision)
        XCTAssertNotEqual(offer.id, canceled.id)
        f.service.respond(true, id: offer.id)
        XCTAssertFalse(f.service.controlled)
        XCTAssertTrue(f.service.access.sharing && f.service.access.allowsChanges)
        XCTAssertTrue(f.web.isUserInteractionEnabled)
        XCTAssertFalse(f.bus.browserDecisionVisible)
        f.bus.update(browsing)

        try f.begin("browser.read")
        let request = try await f.prompt("review during a call")
        XCTAssertTrue(f.bus.browserDecisionVisible && f.bus.conditions.holdInput)
        XCTAssertTrue(f.bus.conditions.pendingDecision && f.bus.conditions.browserDecisionOnly)
        XCTAssertTrue(f.bus.conditions.permitsConversation(existing: true))
        XCTAssertFalse(f.bus.conditions.permitsConversation(existing: false))
        XCTAssertTrue(f.service.canShare)
        f.service.respond(true, id: request.id)
        XCTAssertFalse(f.bus.browserDecisionVisible)
        XCTAssertTrue(f.bus.conditions.pendingDecision)
        let approved = try await f.result()
        XCTAssertEqual(approved["title"] as? String, "Garden book")
        XCTAssertTrue(f.bus.conditions.holdInput)
        f.bus.update(browsing)
        XCTAssertFalse(f.bus.conditions.holdInput)
        XCTAssertTrue(f.service.access.sharing && !f.service.controlled && f.bus.media.inCall)

        try f.begin("browser.read")
        let interrupted = try await f.prompt("second decision takes priority")
        var other = f.bus.conditions
        other.browserDecisionOnly = false
        f.bus.update(other)
        f.service.respond(true, id: interrupted.id)
        try await f.expectRejection("another decision overlapped the browser")
        XCTAssertFalse(f.bus.browserDecisionVisible || f.service.access.sharing || f.service.canShare)
        XCTAssertTrue(f.bus.conditions.holdInput)
        f.bus.update(browsing)
        f.service.grant(control: false)
        try f.begin("browser.read")
        _ = try await f.prompt("closing during a call")
        f.service.close()
        try await f.expectRejection("close during a browser approval")
        XCTAssertFalse(f.bus.browserDecisionVisible || f.bus.browserVisible)
        XCTAssertTrue(f.bus.media.inCall)
    }

    @MainActor func testVideoFailureGuidanceStaysAfterTheCallEndsOnlyUntilBrowserClosure() async throws {
        let f = try await readyFixture()
        f.bus.media.phase = .connect
        f.bus.media.video = true
        XCTAssertFalse(f.service.videoRecovery)
        let failure = try XCTUnwrap(f.bus.browserVideoFailure)
        failure()
        f.bus.media = RoomMediaState()
        XCTAssertTrue(f.service.videoRecovery)
        XCTAssertFalse(f.bus.media.inCall)
        XCTAssertTrue(f.bus.browserVisible && f.web.isUserInteractionEnabled)
        f.service.close()
        XCTAssertFalse(f.service.videoRecovery)
        failure()
        XCTAssertFalse(f.service.videoRecovery)
    }

    @MainActor func testUnpairRetiresTheFixtureCookieStoreBeforeTheSameOwnerCanReturn() async throws {
        let f = try await readyFixture()
        for area in RoomBus.OwnerDataArea.allCases where area != .browser {
            f.bus.onOwnerErase(area) {}
        }
        // Use a harmless appearance choice on the inert fixture origin. Both
        // named stores are created by this fixture in its private test scope.
        let old = f.web.configuration.websiteDataStore
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "garden-theme", .value: "blue", .domain: "reading.example", .path: "/"
        ]))
        @MainActor func hasChoice(_ store: WKWebsiteDataStore) async -> Bool {
            await withCheckedContinuation { result in
                store.httpCookieStore.getAllCookies { values in
                    result.resume(returning: values.contains {
                        $0.name == "garden-theme" && $0.value == "blue"
                    })
                }
            }
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            old.httpCookieStore.setCookie(cookie) { done.resume() }
        }
        let before = await hasChoice(old)
        XCTAssertTrue(before)
        f.service.grant(control: true)
        try f.begin("browser.read")
        _ = try await f.prompt("unpair during review")
        f.bus.discardOwner()
        XCTAssertFalse(f.bus.browserDecisionVisible || f.bus.browserVisible || f.service.access.sharing)
        XCTAssertNil(f.service.web)
        try await f.expectRejection("unpair during review")
        XCTAssertThrowsError(try f.service.present())
        try f.bus.eraseOwnerData()
        try f.service.present()
        let fresh = try XCTUnwrap(f.service.web).configuration.websiteDataStore
        XCTAssertFalse(fresh === old)
        let after = await hasChoice(fresh)
        XCTAssertFalse(after)
        XCTAssertFalse(f.service.access.sharing)
        XCTAssertThrowsError(try f.bus.eraseOwnerData())
    }

    @MainActor func testForegroundLossAndOwnerResetCancelTheVisibleDecision() async throws {
        let f = try await readyFixture()
        f.service.grant(control: true)
        try f.begin("browser.read")
        _ = try await f.prompt("foreground-loss review")
        XCTAssertTrue(f.bus.browserDecisionVisible)
        var state = f.bus.conditions
        state.foreground = false
        f.bus.update(state)
        XCTAssertNil(f.service.decision)
        XCTAssertFalse(f.bus.browserDecisionVisible)
        XCTAssertFalse(f.service.access.sharing)
        do { _ = try await f.result(); XCTFail("Background sharing succeeded") }
        catch { XCTAssertTrue(error is RoomFailure) }
        f.bus.discardOwner()
        XCTAssertNil(f.service.web)
        XCTAssertFalse(f.bus.browserVisible)
    }
}
#endif
