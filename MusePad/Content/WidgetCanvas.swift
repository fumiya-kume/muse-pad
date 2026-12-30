#if os(iOS)
import SwiftUI
import WebKit

/// One owner-scoped clock for all visible widget renderers. Failures in a
/// shared WebKit process count once. Relaunches are spaced even if several
/// views return to the foreground after the same deadline.
@MainActor final class WidgetRecovery {
    typealias Time = ContinuousClock.Instant
    private var pending = [String: Time]()
    private var wave: Time?
    private var stableSince: Time?
    private var nextStart: Time?
    private var delay = 2

    func failed(_ name: String, now: Time = .now) {
        guard pending[name] == nil else { return }
        if let wave, now < wave {
            pending[name] = wave
            return
        }
        if let stableSince, now >= stableSince.advanced(by: .seconds(1800)) { delay = 2 }
        stableSince = nil
        let due = now.advanced(by: .seconds(delay))
        wave = due
        pending[name] = due
        delay = min(600, delay * 2)
    }

    func loaded(_ name: String, now: Time = .now) {
        guard pending[name] == nil, stableSince == nil, wave.map({ $0 <= now }) ?? true else { return }
        stableSince = now
    }

    func deadline(_ name: String) -> Time? {
        guard let due = pending[name] else { return nil }
        return max(due, nextStart ?? due)
    }

    func start(_ name: String, now: Time = .now) -> Bool {
        guard let due = deadline(name) else { return true }
        guard now >= due else { return false }
        pending[name] = nil
        nextStart = now.advanced(by: .milliseconds(500))
        return true
    }

    func keep(_ names: Set<String>) {
        pending = pending.filter { names.contains($0.key) }
    }
}

struct WidgetCanvas: View {
    let panel: SavedPanel
    let url: URL
    let network: WidgetNetwork
    let recovery: WidgetRecovery
    let monitorVisible: @MainActor () -> Bool
    let current: @MainActor () -> Bool
    @Environment(\.displayScale) private var displayScale
    @State private var page: WidgetPage?
    @State private var image: CGImage?
    @State private var failed = false
    @State private var attempt = UUID()
    @State private var waiting = false

    private var status: String {
        if failed { return cabinText("Widget unavailable", "表示できません", "小组件暂不可用", "小工具暫時無法使用") }
        if waiting { return cabinText("Trying again shortly", "しばらくして再表示します", "即将重试", "即將重試") }
        if page == nil && image == nil { return cabinText("Loading", "読み込み中", "加载中", "載入中") }
        return ""
    }

    var body: some View {
        GeometryReader { box in
            let width = CGFloat(CardLayout.width)
            let height = CGFloat(panel.layout.height)
            let scale = max(0, min(box.size.width / width, box.size.height / height))
            ZStack {
                if failed {
                    Label(status, systemImage: "exclamationmark.circle")
                } else if waiting {
                    Label(status, systemImage: "arrow.clockwise")
                } else if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                        .frame(width: width, height: height)
                        .clipped()
                } else if let page {
                    PanelWebView(page: page, panel: panel, network: network, recovery: recovery,
                                 monitorVisible: monitorVisible, current: current) {
                        guard current(), self.page?.home == page.home else { return }
                        self.page = nil
                        attempt = UUID()
                    }.id(page.home)
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: width, height: height)
            .scaleEffect(scale)
            .position(x: box.size.width / 2, y: box.size.height / 2)
            .clipped()
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(panel.name)
        .accessibilityValue(status)
        .task(id: attempt) {
            guard !Task.isCancelled, current() else { return }
            let edge = min(CGFloat(SpacePixels.displayLimit), CGFloat(CardLayout.width) * displayScale)
            let maximum = Int(edge.rounded(.up))
            if panel.asset.kind == .image {
                guard panel.asset.pixels?.safeForDisplay(panorama: false) != false else { failed = true; return }
                let result = await RoomPictures.image(url, maximum: maximum, panorama: false)
                guard !Task.isCancelled, current() else { return }
                image = result
                failed = result == nil
            } else {
                while let due = recovery.deadline(panel.name) {
                    waiting = true
                    do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
                    guard !Task.isCancelled, current() else { return }
                    guard monitorVisible() else {
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        continue
                    }
                    if recovery.start(panel.name) { break }
                }
                waiting = false
                do {
                    let result = try await Self.load(url, maximum: maximum)
                    guard !Task.isCancelled, current() else { return }
                    page = WidgetPage(result, layout: panel.layout)
                } catch {
                    guard !Task.isCancelled, current() else { return }
                    if (error as? RoomFailure)?.reason == SpaceInput.tooLarge.reason {
                        // Reopening this revision cannot change its pixel count.
                        failed = true
                    } else {
                        recovery.failed(panel.name)
                        attempt = UUID()
                    }
                }
            }
        }
    }

    private nonisolated static func load(_ url: URL, maximum: Int) async throws -> WidgetSite {
        try WidgetSite.open(at: url, displayMaximum: maximum)
    }
}

private struct PanelWebView: UIViewRepresentable {
    let page: WidgetPage
    let panel: SavedPanel
    let network: WidgetNetwork
    let recovery: WidgetRecovery
    let monitorVisible: @MainActor () -> Bool
    let current: @MainActor () -> Bool
    let failure: () -> Void

    func makeCoordinator() -> WidgetSandbox {
        WidgetSandbox(page: page, panel: panel, network: network, recovery: recovery,
                      monitorVisible: monitorVisible, current: current, failure: failure)
    }

    func makeUIView(context: Context) -> WKWebView { context.coordinator.open() }
    func updateUIView(_ uiView: WKWebView, context: Context) { }
    static func dismantleUIView(_ uiView: WKWebView, coordinator: WidgetSandbox) { coordinator.stop() }
}

@MainActor final class WidgetSandbox: NSObject, WKNavigationDelegate, WKUIDelegate, WKURLSchemeHandler,
                                      WKScriptMessageHandlerWithReply {
    private let page: WidgetPage
    private let panel: SavedPanel
    private let network: WidgetNetwork
    private let recovery: WidgetRecovery?
    private var watchdog: Task<Void, Never>?
    private var health = RendererHealth()
    private(set) var loaded = false
    private let monitorVisible: @MainActor () -> Bool
    private let current: @MainActor () -> Bool
    private let failure: () -> Void
    private let id = UUID()
    private weak var renderer: WKWebView?
    private var stopped = false
    private var navigating = false
    private var mainDelivered = false
    private var recent: [Date] = []

    init(page: WidgetPage, panel: SavedPanel, network: WidgetNetwork, recovery: WidgetRecovery? = nil,
         monitorVisible: @escaping @MainActor () -> Bool = { true },
         current: @escaping @MainActor () -> Bool, failure: @escaping () -> Void) {
        self.page = page
        self.panel = panel
        self.network = network
        self.recovery = recovery
        self.monitorVisible = monitorVisible
        self.current = current
        self.failure = failure
    }

    func open() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.isTextInteractionEnabled = false
        config.allowsAirPlayForMediaPlayback = false
        config.allowsInlineMediaPlayback = false
        config.allowsPictureInPictureMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.dataDetectorTypes = []
        config.setURLSchemeHandler(self, forURLScheme: WidgetPage.scheme)
        let controller = WKUserContentController()
        controller.addScriptMessageHandler(self, contentWorld: .page, name: "museRead")
        controller.addUserScript(WKUserScript(source: WidgetPage.bootstrap, injectionTime: .atDocumentStart,
                                             forMainFrameOnly: false, in: .page))
        config.userContentController = controller
        let view = WKWebView(frame: .zero, configuration: config)
        renderer = view
        view.navigationDelegate = self
        view.uiDelegate = self
        view.isOpaque = false
        view.backgroundColor = .clear
        view.underPageBackgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.scrollView.isScrollEnabled = false
        view.scrollView.bounces = false
        view.allowsBackForwardNavigationGestures = false
        view.allowsLinkPreview = false
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.renderer != nil else { return }
                self.checkRenderer(probe: RendererHealth.probe)
            }
        }
        // Fail closed before loading a single byte of author content.
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "MusePad.Widgets.Offline.v2", encodedContentRuleList: WidgetPage.rules
        ) { [weak self, weak view] list, error in
            Task { @MainActor in
                guard let self, let view, !self.stopped, self.current() else { return }
                guard error == nil, let list else { self.fail(); return }
                view.configuration.userContentController.add(list)
                view.load(URLRequest(url: self.page.home, cachePolicy: .reloadIgnoringLocalCacheData))
            }
        }
        return view
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        health.reset()
        watchdog?.cancel()
        watchdog = nil
        network.revoke(page: id)
        renderer?.stopLoading()
        renderer?.configuration.userContentController.removeScriptMessageHandler(forName: "museRead", contentWorld: .page)
        renderer?.navigationDelegate = nil
        renderer?.uiDelegate = nil
        renderer = nil
    }

    func checkRenderer(now: RendererHealth.Time = .now, probe: RendererHealth.Probe) {
        guard !stopped, let view = renderer else { return }
        let eligible = current() && monitorVisible() && RendererHealth.visible(view)
        switch health.tick(eligible: eligible, now: now) {
        case .idle: break
        case .ask(let ticket):
            // Before the offline document finishes, only its navigation
            // completion can prove progress. Never probe a blank context.
            guard loaded else { return }
            probe(view) { [weak self] in self?.health.responded(ticket) }
        case .stalled:
            fail()
        }
    }

    private func fail() {
        guard !stopped else { return }
        stop()
        guard current() else { return }
        recovery?.failed(panel.name)
        failure()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let request = urlSchemeTask.request
        guard !stopped, current(), renderer === webView, let url = request.url,
              request.httpMethod == "GET", request.httpBody == nil,
              let (data, type) = page.resource(url, main: !mainDelivered) else {
            urlSchemeTask.didFailWithError(URLError(.noPermissionsToReadFile))
            return
        }
        var headers = ["Content-Type": type, "Content-Length": String(data.count),
                       "Cache-Control": "no-store", "Referrer-Policy": "no-referrer",
                       "X-DNS-Prefetch-Control": "off", "X-Content-Type-Options": "nosniff",
                       "Permissions-Policy": "camera=(), microphone=(), geolocation=(), payment=(), usb=()"]
        if !mainDelivered {
            headers["Content-Type"] = "text/html; charset=utf-8"
            headers["Content-Security-Policy"] = WidgetPage.policy + "; sandbox allow-scripts; frame-ancestors 'none'"
            mainDelivered = true
        } else {
            // Each configuration serves only the exact page origin. A sandboxed
            // document's origin is opaque for CORS, including local font requests.
            headers["Access-Control-Allow-Origin"] = "*"
            headers["Content-Security-Policy"] = "default-src 'none'; sandbox"
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
        else { urlSchemeTask.didFailWithError(URLError(.badServerResponse)); return }
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        // Local scheme tasks are served synchronously. Network reads are separate.
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard !stopped, current(), message.webView === renderer, message.frameInfo.isMainFrame,
              message.frameInfo.request.url == page.home, message.name == "museRead",
              let text = message.body as? String, text.utf8.count <= 4096, let url = URL(string: text) else {
            replyHandler(nil, "Unavailable")
            return
        }
        if url.scheme == WidgetPage.scheme {
            guard let (data, type) = page.resource(url, main: false) else {
                replyHandler(nil, "Unknown resource")
                return
            }
            replyHandler(["body": data.base64EncodedString(), "type": type], nil)
            return
        }
        recent.removeAll { $0.timeIntervalSinceNow < -60 }
        guard url.scheme == "https", recent.count < 30, renderer?.window != nil else {
            replyHandler(nil, "Unavailable")
            return
        }
        recent.append(Date())
        network.request(text, panel: panel, page: id) { [weak self] response in
            guard let self, !self.stopped, self.current(), let response else {
                replyHandler(nil, "Unavailable")
                return
            }
            replyHandler(["body": response.bytes.base64EncodedString(), "type": response.mime], nil)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard !stopped, current(), !navigating, action.targetFrame?.isMainFrame == true,
              action.request.url == page.home, action.request.httpMethod == "GET",
              action.navigationType == .other, !action.shouldPerformDownload else {
            decisionHandler(.cancel)
            return
        }
        navigating = true
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let accepted = !stopped && current() && response.isForMainFrame && response.canShowMIMEType &&
            response.response.url == page.home && response.response.mimeType == "text/html"
        decisionHandler(accepted ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail() }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !stopped, renderer === webView, mainDelivered, webView.url == page.home else { return }
        health.reset()
        loaded = true
        if current() { recovery?.loaded(panel.name) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) { fail() }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail() }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) { decisionHandler(.deny) }

    func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) { completionHandler() }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        completionHandler(false)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        completionHandler(nil)
    }
}
#endif
