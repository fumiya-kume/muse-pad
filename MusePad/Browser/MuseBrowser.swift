#if os(iOS)
import SwiftUI
import WebKit
import Combine
import UIKit.UIGestureRecognizerSubclass

struct BrowserDecision: Identifiable {
    let id = UUID()
    let title: String
    let explanation: String
    let detail: String
    let action: String
    let expires = Date().addingTimeInterval(35)
    var offersControl = false
}

struct BrowserSiteClear: Equatable {
    let id = UUID()
    let session: UUID
    let owner: String?
}

@MainActor final class MuseBrowser: NSObject, ObservableObject {
    weak var bus: RoomBus?
    let stores: BrowserStores
    init(stores: BrowserStores? = nil) {
        let storage = stores ?? BrowserStores()
        self.stores = storage
        self.requestsPaused = storage.requestsPaused
        super.init()
    }
    @Published private(set) var requestsPaused: Bool
    @Published private(set) var web: WKWebView?
    @Published private(set) var access = BrowserAccess()
    @Published private(set) var decision: BrowserDecision?
    @Published var videoRecovery = false
    @Published var editing = false
    @Published var draft = ""
    @Published var location: URL?
    @Published var message: String?
    @Published var loading = false
    @Published var progress = 0.0
    private(set) var owner: String?
    private var heartbeat: Task<Void, Never>?
    private var decisionTimer: Task<Void, Never>?
    private var pending: CheckedContinuation<Bool, Never>?
    private var observations: [NSKeyValueObservation] = []
    private var routeObservation: AnyCancellable?
    private var ownerDiscarded = false
    private var siteClear: BrowserSiteClear?
    var operation: UUID?
    var delivery: UUID?
    var latest: BrowserTargets?
    var document = UUID()
    var requested: URL?

    var controlled: Bool { access.controller == .muse }
    var visible: Bool {
        guard let bus, bus.browserVisible, let web, let window = web.window,
              !window.isHidden, window.windowScene?.activationState == .foregroundActive,
              web.bounds.width > 0, web.bounds.height > 0,
              window.bounds.intersects(web.convert(web.bounds, to: window)) else { return false }
        var ancestor: UIView? = web
        while let view = ancestor {
            if view.isHidden || view.alpha <= 0.01 { return false }
            ancestor = view.superview
        }
        return bus.conditions.foreground && UIApplication.shared.isProtectedDataAvailable &&
            bus.link.owner == owner && !bus.phoneBusy && !bus.phoneCardVisible
    }

    var canShare: Bool {
        guard let bus else { return false }
        return bus.conditions.foreground && bus.conditions.ready && bus.link.status == .ready &&
            bus.link.registrationVerified && bus.chatAllowed && bus.link.owner != nil &&
            bus.link.chatStorage == .ready &&
            !bus.conditions.phoneBusy && !bus.phonePromptVisible && !bus.trainingVisible &&
            bus.spokenPromptID == nil && (!bus.conditions.pendingDecision ||
                (bus.browserVisible && bus.conditions.browserDecisionOnly)) &&
            bus.conditions.owner == bus.link.owner && !bus.phoneBusy && !bus.phoneCardVisible &&
            !bus.conditions.manualRest && !bus.conditions.autoRest && bus.media.invitation == nil &&
            UIApplication.shared.isProtectedDataAvailable
    }

    func install(in bus: RoomBus) {
        self.bus = bus
        bus.retain(self)
        bus.browser = { [weak self] in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(BrowserSurface(browser: self))
        }
        bus.browserSettings = { [weak self] in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(BrowserSettings(browser: self))
        }
        bus.openBrowser = { [weak self] in self?.openLocally() }
        bus.closeBrowser = { [weak self] in self?.close() }
        bus.browserVideoFailure = { [weak self] in
            // The keyboard or a resize can temporarily collapse the web view.
            // Retain this non-private hint while the browser bar is present.
            guard let self, let bus = self.bus, bus.browserVisible,
                  bus.conditions.foreground, self.web != nil else { return }
            self.videoRecovery = true
        }
        // Observe every route transition, including a switch away and back
        // while the network writer is blocked. The old lease cannot revive.
        routeObservation = bus.$link.map(BrowserRecipient.init).removeDuplicates().dropFirst()
            .sink { [weak self] route in
                guard let self else { return }
                if route.verified && self.bus?.link.registrationVerified == false {
                    self.ownerDiscarded = false
                }
                self.siteClear = nil
                if self.web != nil { self.endSessionSharing() }
            }
        bus.onChange { [weak self] next in self?.changed(next) }
        bus.onReset { [weak self] in
            guard let self else { return }
            self.ownerDiscarded = true
            self.stores.detach()
            self.close()
        }
        bus.onOwnerErase(.browser) { [weak self] in
            guard let self, self.ownerDiscarded, self.web == nil else {
                throw BrowserStoreFailure.blocked
            }
            try self.stores.erase()
        }
        installCommands(in: bus)
    }

    private func changed(_ next: RoomConditions) {
        if !next.foreground || !next.authorized || !next.modal || next.pendingDecision ||
            next.phoneBusy || next.owner != bus?.link.owner {
            siteClear = nil
        }
        if next.foreground { stores.resumeCleanup() }
        guard web != nil else { return }
        if owner != next.owner || next.phoneBusy || bus?.phoneCardVisible == true || next.manualRest || next.autoRest {
            close()
        } else if !next.foreground || !canShare {
            if access.sharing || decision != nil || operation != nil { endSessionSharing() }
            if !next.foreground {
                endEditing()
                web?.pauseAllMediaPlayback(completionHandler: nil)
            }
        }
    }

    private func openLocally() {
        guard let bus, !bus.conditions.modal else { return }
        do {
            try present()
            navigate(BrowserAddress.home)
        } catch is BrowserStoreFailure {
            bus.notify(cabinText(
                "Site sessions are unavailable. To sign out and try again, choose Clear website data in Settings › Shared browser.",
                "サイトのセッションを利用できません。設定の「共有ブラウザ」で「サイトデータを消去」を選び、ログアウトしてから再度お試しください。"))
        } catch {
            bus.notify(cabinText("The browser is unavailable. Unlock your iPad and try again.",
                                 "ブラウザを使用できません。iPadのロックを解除してからお試しください。"))
        }
    }

    func present() throws {
        guard let bus, bus.conditions.foreground, !bus.phoneBusy, !bus.phoneCardVisible, !bus.trainingVisible,
              !bus.conditions.manualRest, !bus.conditions.autoRest, bus.media.invitation == nil,
              !bus.conditions.modal, bus.link.registrationVerified,
              bus.link.owner != nil || bus.link.status == .unpaired,
              UIApplication.shared.isProtectedDataAvailable, web == nil else {
            throw RoomFailure("Browser unavailable")
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = try stores.open(for: bus.link.owner)
        owner = bus.link.owner
        ownerDiscarded = false
        siteClear = nil
        configuration.userContentController = WKUserContentController()
        BrowserPage.installPrivacyGuard(in: configuration.userContentController)
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.uiDelegate = self
        view.navigationDelegate = self
        view.allowsBackForwardNavigationGestures = false
        view.allowsLinkPreview = false
        view.accessibilityIdentifier = "browser.web"
        let activity = BrowserTouch(target: nil, action: nil)
        activity.onTouch = { [weak self] in self?.activity() }
        activity.cancelsTouchesInView = false
        activity.delaysTouchesBegan = false
        view.addGestureRecognizer(activity)
        web = view
        observe(view)
        access = BrowserAccess()
        bus.browserVisible = true
        bus.activity()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.expire()
            }
        }
    }

    private func observe(_ view: WKWebView) {
        observations = [
            view.observe(\.estimatedProgress, options: [.new]) { [weak self] web, _ in
                Task { @MainActor [weak self, weak web] in
                    guard let self, let web, self.web === web else { return }
                    self.progress = web.estimatedProgress
                }
            },
            view.observe(\.url, options: [.new]) { [weak self] web, _ in
                Task { @MainActor [weak self, weak web] in
                    guard let self, let web, self.web === web, self.location != web.url else { return }
                    self.pageChanged()
                    self.location = web.url
                }
            }
        ]
    }

    func pageChanged() {
        delivery = nil
        latest = nil
        document = UUID()
        decline()
    }

    func close() {
        siteClear = nil
        heartbeat?.cancel()
        heartbeat = nil
        endSessionSharing()
        endEditing()
        observations.removeAll()
        web?.uiDelegate = nil
        web?.navigationDelegate = nil
        web?.stopLoading()
        web?.closeAllMediaPresentations(completionHandler: nil)
        web?.removeFromSuperview()
        web = nil
        location = nil
        owner = nil
        requested = nil
        videoRecovery = false
        loading = false
        progress = 0
        message = nil
        pageChanged()
        bus?.browserVisible = false
    }

    private var mayClearSites: Bool {
        guard let bus else { return false }
        return bus.conditions.foreground && bus.conditions.modal && bus.conditions.authorized &&
            !bus.conditions.pendingDecision && !bus.conditions.phoneBusy && !bus.phoneBusy && !bus.phoneCardVisible &&
            bus.link.registrationVerified && bus.conditions.owner == bus.link.owner &&
            !bus.browserVisible && web == nil && UIApplication.shared.isProtectedDataAvailable
    }

    func reviewSiteClear(session: UUID) -> BrowserSiteClear? {
        guard mayClearSites else { siteClear = nil; return nil }
        let review = BrowserSiteClear(session: session, owner: bus?.link.owner)
        siteClear = review
        return review
    }

    func cancelSiteClear(_ review: BrowserSiteClear) {
        if siteClear == review { siteClear = nil }
    }

    func forgetSites(_ review: BrowserSiteClear, session: UUID) throws {
        guard review == siteClear else { throw BrowserStoreFailure.blocked }
        siteClear = nil
        guard mayClearSites, review.session == session, review.owner == bus?.link.owner else {
            throw BrowserStoreFailure.blocked
        }
        close()
        try stores.erase()
    }

    func activity(muse: Bool = false) { access.activity(muse: muse) }

    func expire(now: BrowserAccess.Time = .now) {
        switch access.expiration(now: now, deciding: decision != nil) {
        case .none: break
        case .close: close()
        case .takeBack:
            endSessionSharing(keepPermission: true, now: now)
            message = cabinText("You have control after 45 seconds. Muse can still request actions and reads.",
                                "45秒間操作がなかったため、操作をあなたに戻しました。Museの操作と読み取りの許可は残っています。")
        }
    }

    // Keep the call controls, Close and Back reachable during a handoff.
    // Use the same owner-only approval and cancellation as command requests.
    func offerControl() {
        guard visible, canShare, !controlled, decision == nil, !editing, operation == nil else { return }
        activity()
        delivery = nil
        latest = nil
        showDecision(BrowserDecision(
            title: cabinText("Allow Muse to use this browser?", "Museにブラウザの利用を許可しますか？"),
            explanation: cabinText(
                "You can touch the page until Muse acts. Muse can scroll. Review every click, text entry and excerpt.",
                "Museが操作を始めるまでページに触れられます。Museはスクロールできます。クリック、入力、共有内容は毎回確認します。"),
            detail: cabinText(
                "Taking back control also stops reads. You can restart sharing from this bar.",
                "操作を取り戻すと読み取りも止まります。共有はこのバーから再開できます。"),
            action: cabinText("Allow sharing", "共有を許可"), offersControl: true))
    }

    func grant(control: Bool) {
        guard visible, canShare, decision == nil, !editing else { return }
        if requestsPaused {
            do { try stores.setRequestsPaused(false) }
            catch {
                message = cabinText("Couldn’t resume sharing. Unlock your iPad and try again.",
                                    "共有を再開できませんでした。iPadのロックを解除して再度お試しください。")
                return
            }
            requestsPaused = false
        }
        message = nil
        web?.endEditing(true)
        delivery = nil
        latest = nil
        access.share(control: control)
        updateInput()
    }

    func beginControl() throws {
        guard !requestsPaused, visible, canShare, decision == nil, !editing,
              access.beginControl() else { throw RoomFailure("Person controls browser") }
        web?.endEditing(true)
        message = nil
        updateInput()
    }

    /// This is the owner's explicit stop action, including Back during
    /// remote control. Internal interruptions must not change the preference.
    func takeBack() {
        let withdrawing = access.sharing
        if withdrawing { requestsPaused = true }
        endSessionSharing()
        guard withdrawing else { return }
        do {
            try stores.setRequestsPaused(true)
            message = cabinText("Sharing stopped. Use the sharing switch to allow Muse again.",
                                "共有を停止しました。共有スイッチでMuseの利用を再び許可できます。")
        } catch {
            message = cabinText("Sharing stopped. The choice couldn’t be saved for the next launch.",
                                "共有を停止しました。次回起動時の設定を保存できませんでした。")
        }
    }

    func endSessionSharing(keepPermission: Bool = false, now: BrowserAccess.Time = .now) {
        let wasControlled = controlled
        decline()
        delivery = nil
        latest = nil
        operation = nil
        access.takeBack(stopSharing: !keepPermission, now: now)
        updateInput()
        if wasControlled, web?.isLoading == true { web?.stopLoading() }
    }

    private func updateInput() {
        let deciding = decision != nil
        if bus?.browserDecisionVisible != deciding { bus?.browserDecisionVisible = deciding }
        // Updating the call can revoke a request synchronously.
        let locked = controlled || decision != nil
        web?.isUserInteractionEnabled = !locked
        web?.accessibilityElementsHidden = locked
        web?.scrollView.isScrollEnabled = !locked
    }

    func edit() {
        guard !controlled, decision == nil else { return }
        activity()
        delivery = nil
        latest = nil
        draft = location?.absoluteString.removingPercentEncoding ?? location?.absoluteString ?? ""
        web?.endEditing(true)
        editing = true
    }

    func endEditing() {
        editing = false
        draft = ""
        web?.endEditing(true)
    }

    func submitAddress() {
        guard editing, !controlled, decision == nil else { return }
        guard let url = BrowserAddress.destination(draft) else {
            message = cabinText("Check the address. Only web pages can open here.",
                                "アドレスを確認してください。ここで開けるのはウェブページだけです。")
            return
        }
        if access.sharing { endSessionSharing() }
        endEditing()
        navigate(url)
    }

    func navigate(_ url: URL) {
        guard BrowserAddress.permits(url), let web else { return }
        activity()
        message = nil
        pageChanged()
        requested = url
        loading = true
        web.load(URLRequest(url: url, timeoutInterval: 45))
    }

    func back() {
        activity()
        if controlled || decision != nil {
            takeBack()
            return
        }
        if editing { endEditing(); return }
        func focused(_ view: UIView) -> Bool {
            view.isFirstResponder || view.subviews.contains(where: focused)
        }
        if let web, focused(web) { web.endEditing(true); return }
        if let web, web.fullscreenState.rawValue != 0 {
            web.closeAllMediaPresentations(completionHandler: nil)
        } else if web?.canGoBack == true {
            if access.sharing { endSessionSharing() }
            web?.goBack()
        } else { close() }
    }

    private func showDecision(_ prompt: BrowserDecision) {
        web?.endEditing(true)
        decision = prompt
        decisionTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(35)) } catch { return }
            self?.respond(false, id: prompt.id)
        }
        updateInput()
    }

    func ask(_ prompt: BrowserDecision) async -> Bool {
        guard !Task.isCancelled, decision == nil, canShare, visible else { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { response in
                pending = response
                showDecision(prompt)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.respond(false, id: prompt.id) }
        }
    }

    func respond(_ allowed: Bool, id: UUID) {
        guard let current = decision, id == current.id else { return }
        let accepted = allowed && current.expires > Date() && visible && canShare &&
            access.expiration(deciding: true) == .none
        decisionTimer?.cancel()
        decisionTimer = nil
        let completion = pending
        pending = nil
        decision = nil
        if current.offersControl && accepted { grant(control: true) }
        updateInput()
        activity()
        completion?.resume(returning: accepted)
    }

    func decline() {
        if let decision { respond(false, id: decision.id) }
    }
}

/// Observe touches without ever recognizing a competing gesture or intercepting
/// the owner's links, forms, pinch zoom, selection or scroll gestures.
private final class BrowserTouch: UIGestureRecognizer {
    var onTouch: (() -> Void)?
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        onTouch?()
        state = .failed
    }
}
#endif
