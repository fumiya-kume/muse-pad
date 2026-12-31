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
    let validity = BrowserReviewWindow()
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
    private let loadAfterRecovery: @MainActor (WKWebView, URLRequest) -> Void
    init(stores: BrowserStores? = nil,
         loadAfterRecovery: @escaping @MainActor (WKWebView, URLRequest) -> Void = { page, request in
             _ = page.load(request)
         }) {
        let storage = stores ?? BrowserStores()
        self.stores = storage
        self.requestsPaused = storage.requestsPaused
        self.loadAfterRecovery = loadAfterRecovery
        super.init()
    }
    @Published private(set) var requestsPaused: Bool
    @Published private(set) var web: WKWebView?
    @Published private(set) var access = BrowserAccess()
    @Published private(set) var decision: BrowserDecision?
    @Published var videoRecovery = false
    @Published var editing = false
    @Published var draft = ""
    private var addressEdit: BrowserAddress.Edit?
    @Published var location: URL?
    @Published var message: String?
    @Published var loading = false
    @Published var progress = 0.0
    private(set) var owner: String?
    private var heartbeat: Task<Void, Never>?
    private var rendererHealth = RendererHealth()
    private var playbackProbe: (id: UUID, deadline: ContinuousClock.Instant)?
    private var decisionTimer: Task<Void, Never>?
    private var pending: CheckedContinuation<Bool, Never>?
    private var observations: [NSKeyValueObservation] = []
    private var routeObservation: AnyCancellable?
    private var phoneObservation: AnyCancellable?
    private var ownerDiscarded = false
    private var siteClear: BrowserSiteClear?
    var operation: UUID?
    var delivery: UUID?
    var latest: BrowserTargets?
    var document = UUID()
    var requested: URL?
    private(set) var parents = BrowserParents<WKWebView>()
    @Published private(set) var recovering = false
    private var recovery = BrowserRecovery()
    private var stoppedParents = Set<ObjectIdentifier>()
    var childRequest: UUID?
    var childVisible: Bool { parents.previous != nil }
    var backAddress: URL? {
        if let parent = parents.previous { return parent.url }
        return web?.backForwardList.backItem?.url
    }

    var controlled: Bool { access.controller == .muse }
    var visible: Bool {
        guard !recovering, let bus, bus.browserVisible, let web, RendererHealth.visible(web) else { return false }
        return bus.conditions.foreground &&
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
                if self.web != nil {
                    if !route.verified || route.owner != self.owner || (!route.ready && self.access.sharing) {
                        self.stopPlayback()
                    }
                    self.endSessionSharing()
                } else {
                    self.retireOpening()
                }
            }
        // The normal incoming-call handler dismisses an existing sheet or
        // browser. There can be a gap between the two when neither exists.
        phoneObservation = bus.$phoneBusy.merge(with: bus.$phoneCardVisible)
            .sink { [weak self] active in
                if active { self?.retireOpening() }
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

    private func retireOpening() {
        guard web == nil, let request = operation else { return }
        operation = nil
        bus?.retireQuestion(request)
    }

    private func changed(_ next: RoomConditions) {
        if !next.foreground || !next.authorized || !next.modal || next.pendingDecision ||
            next.phoneBusy || next.owner != bus?.link.owner {
            siteClear = nil
        }
        if next.foreground { stores.resumeCleanup() }
        else { rendererHealth.reset() }
        guard web != nil else {
            if !next.foreground || !next.ready || next.phoneBusy || next.manualRest || next.autoRest ||
                next.owner != bus?.link.owner || !next.presenceAllowed {
                retireOpening()
            }
            return
        }
        if owner != next.owner || next.phoneBusy || bus?.phoneCardVisible == true || next.manualRest || next.autoRest {
            close()
        } else if !next.foreground || !canShare {
            if !next.foreground || access.sharing { stopPlayback() }
            if access.sharing || decision != nil || operation != nil { endSessionSharing() }
            if !next.foreground { endEditing() }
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
                "サイトのセッションを利用できません。設定の「共有ブラウザ」で「サイトデータを消去」を選び、ログアウトしてから再度お試しください。",
                      "无法使用网站登录信息。要退出登录并重试，请前往“设置” › “共享浏览器”，选择“清除网站数据”。", "無法使用網站登入資訊。若要登出並重試，請前往「設定」 › 「共享瀏覽器」，選擇「清除網站資料」。"))
        } catch {
            bus.notify(cabinText("The browser is unavailable. Unlock your iPad and try again.",
                                 "ブラウザを使用できません。iPadのロックを解除してからお試しください。",
                      "浏览器不可用。请解锁 iPad 后重试。", "瀏覽器無法使用。請解鎖 iPad 後再試一次。"))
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
        let view = makePage(store: try stores.open(for: bus.link.owner))
        owner = bus.link.owner
        ownerDiscarded = false
        siteClear = nil
        web = view
        observe(view)
        access = BrowserAccess()
        bus.browserVisible = true
        bus.activity()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.recoverIfReady()
                self?.samplePlayback()
                self?.checkRenderer(probe: RendererHealth.probe)
                self?.expire()
            }
        }
    }

    private func makePage(store: WKWebsiteDataStore) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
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
        activity.onTouch = { [weak self, weak view] in
            if let self, self.web === view { self.activity() }
        }
        activity.cancelsTouchesInView = false
        activity.delaysTouchesBegan = false
        view.addGestureRecognizer(activity)
        return view
    }

    private func releasePage(_ page: WKWebView) {
        page.uiDelegate = nil
        page.navigationDelegate = nil
        page.stopLoading()
        page.pauseAllMediaPlayback(completionHandler: nil)
        page.closeAllMediaPresentations(completionHandler: nil)
        page.removeFromSuperview()
    }

    private func switchPage(to next: WKWebView) {
        endEditing()
        stopPlayback()
        observations.removeAll()
        pageChanged()
        requested = nil
        web?.removeFromSuperview()
        web = next
        location = next.url
        loading = next.isLoading
        progress = next.estimatedProgress
        message = nil
        observe(next)
        updateInput()
        activity()
    }

    /// Each child has an independent browsing context, no opener and the
    /// same website store. Sharing authority belongs to this one surface.
    func pushChild(over source: WKWebView) -> WKWebView? {
        guard web === source, visible, decision == nil, !editing,
              bus?.link.registrationVerified == true else { return nil }
        let child = makePage(store: source.configuration.websiteDataStore)
        if let oldest = parents.push(source) {
            stoppedParents.remove(ObjectIdentifier(oldest))
            releasePage(oldest)
        }
        switchPage(to: child)
        source.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        return child
    }

    @discardableResult func popChild() -> Bool {
        guard let current = web, let parent = parents.pop() else { return false }
        recovery.cancel()
        recovering = false
        switchPage(to: parent)
        releasePage(current)
        if stoppedParents.remove(ObjectIdentifier(parent)) != nil {
            pageStopped(parent)
        } else {
            parent.setAllMediaPlaybackSuspended(false, completionHandler: nil)
        }
        return true
    }

    func pageLoaded() {
        rendererHealth.reset()
        recovery.loaded()
    }

    private func focused(_ view: UIView) -> Bool {
        view.isFirstResponder || view.subviews.contains(where: focused)
    }

    /// The playback response alone may be cached. Only retire an attached
    /// document after sustained loss of replies from its own script context.
    func checkRenderer(now: RendererHealth.Time = .now, probe: RendererHealth.Probe) {
        guard let web, let bus, visible, web.window?.isKeyWindow == true, bus.link.registrationVerified,
              !bus.conditions.manualRest, !bus.conditions.autoRest,
              !bus.conditions.pendingDecision, bus.media.invitation == nil,
              !editing, decision == nil, !controlled, !access.playing,
              !web.scrollView.isTracking, !web.scrollView.isDecelerating,
              !focused(web) else { rendererHealth.reset(); return }
        switch rendererHealth.tick(eligible: true, now: now) {
        case .idle: break
        case .ask(let ticket):
            probe(web) { [weak self] in self?.rendererHealth.responded(ticket) }
        case .stalled:
            pageStopped(web)
        }
    }

    func pageStopped(_ page: WKWebView) {
        guard page === web else {
            // Hidden parents can share the failed process. Do not reload
            // them behind the active child or start concurrent requests.
            if parents.pages.contains(where: { $0 === page }) {
                stoppedParents.insert(ObjectIdentifier(page))
                releasePage(page)
            }
            return
        }
        guard !recovering else { return }
        endSessionSharing()
        endEditing()
        stopPlayback()
        pageChanged()
        observations.removeAll()
        releasePage(page)
        location = nil
        requested = nil
        message = nil
        loading = false
        recovery.stopped()
        recovering = true
    }

    func recoverIfReady(now: ContinuousClock.Instant = .now) {
        guard recovering, let current = web, let bus, bus.browserVisible,
              bus.conditions.foreground, bus.link.registrationVerified, bus.link.owner == owner,
              !bus.conditions.manualRest, !bus.conditions.autoRest,
              !bus.conditions.pendingDecision, bus.media.invitation == nil,
              !bus.phoneBusy, !bus.phoneCardVisible, UIApplication.shared.isProtectedDataAvailable,
              let home = recovery.destination(now: now) else { return }
        let page = makePage(store: current.configuration.websiteDataStore)
        switchPage(to: page)
        recovering = false
        requested = home
        loading = true
        loadAfterRecovery(page, URLRequest(url: home, cachePolicy: .reloadIgnoringLocalCacheData,
                                            timeoutInterval: 45))
    }

    /// Ask WebKit about real media playback, including media in subframes.
    /// A delayed reply from another page cannot hold the iPad awake.
    private func samplePlayback() {
        guard !recovering, let web, let bus, bus.browserVisible, bus.conditions.foreground,
              bus.link.registrationVerified, !bus.phoneBusy, !bus.phoneCardVisible,
              UIApplication.shared.isProtectedDataAvailable else { return }
        if let probe = playbackProbe {
            if ContinuousClock.now < probe.deadline { return }
            setPlaying(false)
        }
        let id = UUID()
        let revision = document
        playbackProbe = (id, ContinuousClock.now.advanced(by: .seconds(4)))
        web.requestMediaPlaybackState { [weak self, weak web] state in
            guard let self, self.playbackProbe?.id == id else { return }
            self.playbackProbe = nil
            guard let web, self.web === web, self.document == revision, let bus = self.bus,
                  bus.browserVisible, bus.conditions.foreground, !bus.phoneBusy, !bus.phoneCardVisible,
                  bus.link.registrationVerified, bus.link.owner == self.owner,
                  UIApplication.shared.isProtectedDataAvailable else { return }
            self.setPlaying(state == .playing)
        }
    }

    private func setPlaying(_ active: Bool) {
        if access.playing != active { access.playback(active) }
        if let bus, bus.browserPlaying != active { bus.browserPlaying = active }
    }

    func stopPlayback() {
        playbackProbe = nil
        setPlaying(false)
        web?.pauseAllMediaPlayback(completionHandler: nil)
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
        rendererHealth.reset()
        childRequest = nil
        delivery = nil
        latest = nil
        document = UUID()
        decline()
    }

    func close() {
        siteClear = nil
        recovery.cancel()
        recovering = false
        stoppedParents.removeAll()
        heartbeat?.cancel()
        heartbeat = nil
        stopPlayback()
        endSessionSharing()
        endEditing()
        observations.removeAll()
        if let web { releasePage(web) }
        while let parent = parents.pop() { releasePage(parent) }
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

    @discardableResult
    func cancelSiteClear(_ review: BrowserSiteClear) -> Bool {
        guard siteClear == review else { return false }
        siteClear = nil
        return true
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

    func activity(muse: Bool = false) {
        rendererHealth.reset()
        access.activity(muse: muse)
    }

    func expire(now: BrowserAccess.Time = .now) {
        if let prompt = decision, !prompt.validity.current(now: now) {
            respond(false, id: prompt.id)
        }
        if let delivery, let targets = latest, targets.ticket == delivery.uuidString,
           !targets.validity.current(now: now) {
            latest = nil
            self.delivery = nil
        }
        switch access.expiration(now: now, deciding: decision != nil) {
        case .none: break
        case .close: close()
        case .takeBack:
            endSessionSharing(keepPermission: true, now: now)
            message = cabinText("You have control after 45 seconds. Muse can still request actions and reads.",
                                "45秒間操作がなかったため、操作をあなたに戻しました。Museの操作と読み取りの許可は残っています。",
                      "45 秒已过，你可以操作页面了。Muse 仍可请求操作和读取。", "45 秒已過，你可以操作頁面了。Muse 仍可要求操作和讀取。")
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
            title: cabinText("Allow Muse to use this browser?", "Museにブラウザの利用を許可しますか？",
                      "允许 Muse 使用此浏览器吗？", "允許 Muse 使用此瀏覽器嗎？"),
            explanation: cabinText(
                "You can touch the page until Muse acts. Muse can scroll. Review every click, text entry and excerpt.",
                "Museが操作を始めるまでページに触れられます。Museはスクロールできます。クリック、入力、共有内容は毎回確認します。",
                      "Muse 开始操作前，你仍可触控页面。Muse 可以滚动页面。请逐次核对点击、文字输入和摘录。", "Muse 開始操作前，你仍可觸控頁面。Muse 可以捲動頁面。請逐次核對點選、文字輸入和摘錄。"),
            detail: cabinText(
                "Taking back control also stops reads. You can restart sharing from this bar.",
                "操作を取り戻すと読み取りも止まります。共有はこのバーから再開できます。",
                      "收回控制权也会停止读取。你可以从此工具栏重新开启分享。", "收回控制權也會停止讀取。你可以從此工具列重新開啟分享。"),
            action: cabinText("Allow sharing", "共有を許可", "允许分享", "允許分享"), offersControl: true))
    }

    func grant(control: Bool) {
        guard visible, canShare, decision == nil, !editing else { return }
        if requestsPaused {
            do { try stores.setRequestsPaused(false) }
            catch {
                message = cabinText("Couldn’t resume sharing. Unlock your iPad and try again.",
                                    "共有を再開できませんでした。iPadのロックを解除して再度お試しください。",
                          "无法恢复分享。请解锁 iPad 后重试。", "無法恢復分享。請解鎖 iPad 後再試一次。")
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
                                "共有を停止しました。共有スイッチでMuseの利用を再び許可できます。",
                      "分享已停止。使用分享开关可再次允许 Muse 操作。", "分享已停止。使用分享開關可再次允許 Muse 操作。")
        } catch {
            message = cabinText("Sharing stopped. The choice couldn’t be saved for the next launch.",
                                "共有を停止しました。次回起動時の設定を保存できませんでした。",
                      "分享已停止。无法保存此次选择，下次启动时请重新确认。", "分享已停止。無法儲存此次選擇，下次啟動時請重新確認。")
        }
    }

    func endSessionSharing(keepPermission: Bool = false, now: BrowserAccess.Time = .now) {
        let wasControlled = controlled
        decline()
        delivery = nil
        latest = nil
        operation = nil
        childRequest = nil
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
        guard !editing, !recovering, !controlled, decision == nil else { return }
        activity()
        delivery = nil
        latest = nil
        let entry = BrowserAddress.Edit(location: location)
        addressEdit = entry
        draft = entry.display
        web?.endEditing(true)
        editing = true
    }

    func endEditing() {
        editing = false
        addressEdit = nil
        draft = ""
        web?.endEditing(true)
    }

    func submitAddress() {
        guard editing, let addressEdit, !controlled, decision == nil else { return }
        guard let url = addressEdit.destination(draft) else {
            message = cabinText("Check the address. Only web pages can open here.",
                                "アドレスを確認してください。ここで開けるのはウェブページだけです。",
                      "请检查网址。这里只能打开网页。", "請檢查網址。這裡只能開啟網頁。")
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
        // Address entry always starts a fresh GET, even on a form result.
        web.load(URLRequest(url: url, timeoutInterval: 45))
    }

    func back() {
        activity()
        if recovering {
            if !popChild() { close() }
            return
        }
        if controlled || decision != nil {
            takeBack()
            return
        }
        if editing { endEditing(); return }
        if let web, focused(web) { web.endEditing(true); return }
        if let web, web.fullscreenState.rawValue != 0 {
            web.closeAllMediaPresentations(completionHandler: nil)
        } else if childVisible {
            popChild()
        } else if web?.canGoBack == true {
            if access.sharing { endSessionSharing() }
            web?.goBack()
        } else { close() }
    }

    private func showDecision(_ prompt: BrowserDecision) {
        web?.endEditing(true)
        decision = prompt
        decisionTimer = Task { [weak self] in
            do { try await Task.sleep(until: prompt.validity.limit, clock: .continuous) } catch { return }
            self?.respond(false, id: prompt.id)
        }
        updateInput()
    }

    func ask(_ prompt: BrowserDecision) async -> Bool {
        guard !Task.isCancelled, prompt.validity.current(), decision == nil, canShare, visible else { return false }
        let allowed: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { response in
                pending = response
                showDecision(prompt)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.respond(false, id: prompt.id) }
        }
        return allowed && !Task.isCancelled && prompt.validity.current()
    }

    func respond(_ allowed: Bool, id: UUID) {
        guard let current = decision, id == current.id else { return }
        let accepted = allowed && current.validity.current() && visible && canShare &&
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
