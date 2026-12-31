#if os(iOS)
import SwiftUI
import WebKit

struct BrowserSurface: View {
    @EnvironmentObject private var bus: RoomBus
    @ObservedObject var browser: MuseBrowser
    private let mint = Color(red: 0.53, green: 0.94, blue: 0.80)
    private var backLabel: String {
        if browser.controlled { return cabinText("Take back control", "操作を取り戻す", "收回控制权", "收回控制權") }
        if browser.editing || browser.decision != nil { return cabinText("Cancel", "キャンセル", "取消", "取消") }
        if browser.childVisible { return cabinText("Close this page and return", "このページを閉じて戻る", "关闭此页并返回", "關閉此頁並返回") }
        return cabinText("Back", "戻る", "返回", "返回")
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 3) {
                HStack(spacing: 4) {
                    icon("chevron.backward", backLabel, id: "back", action: browser.back)
                        .keyboardShortcut(.cancelAction)
                    if browser.childVisible && !browser.editing {
                        Label(String(browser.parents.pages.count), systemImage: "square.on.square")
                            .font(.caption.weight(.semibold))
                            .accessibilityLabel(cabinText("Open child pages", "開いている子画面", "已打开的子页面", "已開啟的子頁面"))
                            .accessibilityValue(String(browser.parents.pages.count))
                    }
                    address
                    icon("xmark", cabinText("Close browser", "ブラウザを閉じる", "关闭浏览器", "關閉瀏覽器"), id: "close", action: browser.close)
                        .keyboardShortcut("w", modifiers: .command)
                        .accessibilityHint(bus.media.inCall
                            ? cabinText("Return to the conversation without ending it.", "通話を続けたまま会話画面に戻ります。", "返回对话并保持通话。", "返回對話並保持通話。")
                            : cabinText("Return to the room.", "部屋に戻ります。", "返回房间。", "返回房間。"))
                }
                management
                if browser.videoRecovery {
                    BrowserVideoRecovery {
                        browser.videoRecovery = false
                        browser.activity()
                    }
                }
                if let message = browser.message {
                    Button { browser.message = nil } label: {
                        HStack {
                            Text(verbatim: message).font(.callout).multilineTextAlignment(.leading)
                                .lineLimit(3)
                            Spacer()
                            Image(systemName: "xmark.circle")
                        }.frame(minHeight: 44)
                    }.accessibilityHint(cabinText("Dismiss", "閉じる", "关闭", "關閉"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.ultraThinMaterial)
            if browser.loading {
                ProgressView(value: browser.progress).tint(mint)
                    .accessibilityLabel(cabinText("Loading page", "読み込み中", "正在载入页面", "正在載入頁面"))
            }
            ZStack {
                if browser.recovering {
                    ContentUnavailableView {
                        Label(cabinText("Returning home", "ホームに戻ります", "正在返回主页", "正在返回首頁"), systemImage: "safari")
                    } description: {
                        Text(cabinText("The page stopped. Sharing ended and your last action won’t be repeated. You can close the browser at any time.",
                                       "ページの表示が停止したため、共有を終了しました。直前の操作は繰り返しません。ブラウザはいつでも閉じられます。",
                                  "页面已停止。分享已结束，不会重复上一次操作。你可以随时关闭浏览器。", "頁面已停止。分享已結束，不會重複上一次操作。你可以隨時關閉瀏覽器。"))
                    }
                    .accessibilityIdentifier("browser.recovery")
                } else if let web = browser.web {
                    BrowserWebSurface(web: web)
                        .allowsHitTesting(!browser.controlled && browser.decision == nil)
                        .accessibilityHidden(browser.controlled || browser.decision != nil)
                        .id(ObjectIdentifier(web))
                }
                if let request = browser.decision {
                    BrowserApproval(request: request) { allow in
                        browser.respond(allow, id: request.id)
                    }.id(request.id)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if browser.controlled {
                    Rectangle().strokeBorder(mint, lineWidth: 4).allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .background(Color(red: 0.045, green: 0.115, blue: 0.13).ignoresSafeArea())
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .tint(mint)
        .environment(\.colorScheme, .dark)
        .accessibilityAction(.escape, browser.back)
        .onDisappear { if bus.browserVisible { browser.endSessionSharing() } }
    }

    @ViewBuilder private var management: some View {
        if let call = BrowserCallStatus(bus.media, held: bus.browserDecisionVisible || bus.conditions.holdInput) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    controller
                    permission
                    Spacer(minLength: 8)
                    BrowserCallReadout(status: call, compact: false)
                    endCall
                }
                VStack(spacing: 2) {
                    HStack(spacing: 6) {
                        controller
                        Spacer(minLength: 0)
                        permission
                        endCall
                    }
                    BrowserCallReadout(status: call, compact: true)
                }
            }
        } else {
            HStack(spacing: 6) {
                controller
                Spacer(minLength: 0)
                permission
            }
        }
    }

    private var permission: some View {
        let title = cabinText("Share with Muse", "Museと共有", "与 Muse 分享", "與 Muse 分享")
        return Toggle(title, isOn: Binding(get: { browser.access.sharing }, set: { allow in
            if allow { browser.offerControl() } else { browser.takeBack() }
        }))
        .toggleStyle(.switch)
        .labelsHidden()
        .accessibilityLabel(title)
        .accessibilityHint(cabinText("Turn off to block reading, actions and requests to open pages.",
                                     "オフにすると読み取り、操作、ページを開く要求が止まります。",
                  "关闭后将阻止读取、操作和打开页面的请求。", "關閉後將阻止讀取、操作和開啟頁面的要求。"))
        .accessibilityIdentifier("browser.permission")
        .disabled(browser.recovering || (!browser.access.sharing && (!browser.canShare || browser.editing || browser.decision != nil)))
        .frame(minHeight: 44)
        .keyboardShortcut("s", modifiers: [.command, .shift])
        .tint(CabinPaint.pine)
    }

    private var endCall: some View {
        icon("phone.down.fill", cabinText("End conversation", "会話を終了", "结束对话", "結束對話"), id: "endCall", action: bus.endCall)
            .background(Color(red: 0.77, green: 0.12, blue: 0.18), in: Circle())
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .layoutPriority(2)
    }

    private func icon(_ name: String, _ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 18, weight: .semibold))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityIdentifier("browser." + id)
    }

    private func adaptiveLabel(_ title: String, symbol: String) -> some View {
        ViewThatFits(in: .horizontal) {
            Label(title, systemImage: symbol).font(.subheadline.bold()).fixedSize()
            Image(systemName: symbol).font(.system(size: 19))
        }.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()).accessibilityLabel(title)
    }

    @ViewBuilder private var address: some View {
        HStack(spacing: 4) {
            if browser.editing {
                BrowserAddressField(value: $browser.draft, submit: browser.submitAddress)
                    .frame(minWidth: 64, maxWidth: .infinity, minHeight: 44)
                icon("arrow.forward.circle.fill", cabinText("Go", "移動", "前往", "前往"), id: "go", action: browser.submitAddress)
            } else {
                Button(action: browser.edit) {
                    HStack(spacing: 6) {
                        Image(systemName: browser.location?.scheme == "https" ? "lock.fill" : "globe")
                            .font(.system(size: 13))
                        Text(verbatim: browser.location?.host ?? cabinText("Address or search", "アドレスまたは検索", "网址或搜索", "網址或搜尋"))
                            .font(.body).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .keyboardShortcut("l", modifiers: .command)
                .accessibilityIdentifier("browser.address")
                .disabled(browser.recovering || browser.controlled || browser.decision != nil)
                if !browser.controlled && browser.decision == nil {
                    if browser.loading {
                        icon("stop.fill", cabinText("Stop loading", "読み込みを停止", "停止载入", "停止載入"), id: "stop") {
                            browser.web?.stopLoading()
                            browser.loading = false
                            browser.activity()
                        }
                    } else if browser.location != nil {
                        icon("arrow.clockwise", cabinText("Reload", "再読み込み", "重新载入", "重新載入"), id: "reload") {
                            browser.activity()
                            browser.web?.reload()
                        }.keyboardShortcut("r", modifiers: .command)
                    }
                }
            }
        }
        .padding(.leading, 14)
        .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 15))
    }

    @ViewBuilder private var controller: some View {
        if browser.controlled {
            Button { browser.takeBack() } label: {
                let title = cabinText("Muse · Take back control", "Museが操作中・取り戻す",
                          "Muse 控制中 · 收回控制权", "Muse 控制中 · 收回控制權")
                ViewThatFits(in: .horizontal) {
                    Label(title, systemImage: "hand.raised.fill").fixedSize()
                    Label("Muse", systemImage: "hand.raised.fill")
                }
                .font(.subheadline.bold()).foregroundStyle(mint)
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                .accessibilityLabel(title)
                .accessibilityHint(cabinText("Also stops all sharing.", "読み取りを含むすべての共有を停止します。", "同时停止所有分享。", "同時停止所有分享。"))
            }.accessibilityIdentifier("browser.takeBack")
        } else {
            let title = browser.access.allowsChanges ? cabinText("You · Sharing", "あなたが操作中・共有中", "你在控制 · 正在分享", "你在控制 · 正在分享") :
                browser.access.sharing ? cabinText("You · Reviewed reads", "あなたが操作中・読み取りのみ", "你在控制 · 确认后读取", "你在控制 · 確認後讀取") :
                                         cabinText("You · Private", "あなたが操作中・非共有", "你在控制 · 私密", "你在控制 · 私人")
            Menu {
                if browser.canShare {
                    if !browser.access.sharing || browser.access.allowsChanges {
                        Button(cabinText("Allow reviewed reads", "確認後の読み取りを許可", "允许确认后读取", "允許確認後讀取")) { browser.grant(control: false) }
                    }
                    if !browser.access.allowsChanges {
                        Button(cabinText("Allow Muse to operate…", "Museの操作を許可…", "允许 Muse 操作…", "允許 Muse 操作…")) { browser.offerControl() }
                    }
                    if browser.access.sharing {
                        Button(cabinText("Stop sharing", "共有を停止", "停止分享", "停止分享")) { browser.takeBack() }
                            .accessibilityIdentifier("browser.stopSharing")
                    }
                } else {
                    Text(cabinText("Connect to Muse to share.", "共有するにはMuseと接続してください。",
                              "请连接 Muse 后再分享。", "請連線至 Muse 後再分享。"))
                }
            } label: {
                adaptiveLabel(title, symbol: browser.access.sharing ? "person.wave.2.fill" : "person.crop.circle")
            }
            .disabled(browser.recovering || browser.editing || browser.decision != nil)
            .accessibilityHint(cabinText("Sharing options", "共有オプション", "分享选项", "分享選項"))
            .accessibilityIdentifier("browser.sharing")
        }
    }
}

private struct BrowserApproval: View {
    let request: BrowserDecision
    let answer: (Bool) -> Void
    @AccessibilityFocusState private var focused: Bool
    @ScaledMetric(relativeTo: .body) private var pinnedHeight: CGFloat = 250

    var body: some View {
        ZStack {
            Color.black.opacity(0.72)
            GeometryReader { space in
                Group {
                    if space.size.height < pinnedHeight {
                        ScrollView {
                            VStack(spacing: 8) {
                                details
                                actions
                            }
                        }
                    } else {
                        VStack(spacing: 8) {
                            ScrollView { details }
                            actions
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
            }
            .frame(maxWidth: 540, maxHeight: 560)
            .padding(10)
        }
        .onAppear { focused = true }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(request.title, systemImage: "hand.raised")
                .font(.title3.bold()).accessibilityAddTraits(.isHeader).accessibilityFocused($focused)
            Text(verbatim: request.explanation).font(.body)
            Text(verbatim: request.detail)
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
        }
        .padding(8)
    }

    @ViewBuilder private var actions: some View {
        HStack {
            Button(cabinText("Decline", "拒否", "拒绝", "拒絕")) { answer(false) }
                .frame(minWidth: 44, minHeight: 44).accessibilityIdentifier("browser.deny")
            Spacer()
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(Duration.seconds(request.validity.remaining())
                    .formatted(.time(pattern: .minuteSecond(padMinuteToLength: 1))))
                    .monospacedDigit().font(.caption).fixedSize()
                    .accessibilityLabel(cabinText("Time remaining", "残り時間", "剩余时间", "剩餘時間"))
            }
        }
        Button { answer(true) } label: {
            Text(verbatim: request.action).font(.headline).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                .background(.white, in: RoundedRectangle(cornerRadius: 14)).foregroundStyle(.black)
        }.accessibilityIdentifier("browser.approve")
    }
}

private struct BrowserWebSurface: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

private struct BrowserAddressField: UIViewRepresentable {
    @Binding var value: String
    let submit: () -> Void

    func makeCoordinator() -> Delegate { Delegate(self) }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.keyboardType = .default
        field.returnKeyType = .go
        field.clearButtonMode = .whileEditing
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.textColor = .white
        field.accessibilityIdentifier = "browser.input"
        field.accessibilityLabel = cabinText("Address or search", "アドレスまたは検索", "网址或搜索", "網址或搜尋")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.text = value
        field.addTarget(context.coordinator, action: #selector(Delegate.changed(_:)), for: .editingChanged)
        DispatchQueue.main.async { [weak field] in
            field?.becomeFirstResponder()
            field?.selectAll(nil)
        }
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) { context.coordinator.parent = self }

    final class Delegate: NSObject, UITextFieldDelegate {
        var parent: BrowserAddressField
        init(_ parent: BrowserAddressField) { self.parent = parent }
        @objc func changed(_ field: UITextField) { parent.value = field.text ?? "" }
        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            guard field.markedTextRange == nil else { return false }
            changed(field)
            parent.submit()
            return true
        }
    }
}

struct BrowserSiteClearPrompt: View {
    var language = CabinLanguage.current
    let cancel: () -> Void
    let erase: () -> Void
    @AccessibilityFocusState private var readingQuestion: Bool

    var question: String {
        language.select("Clear saved website data?", "保存したサイトデータを消去しますか？",
                        "要清除保存的网站数据吗？", "要清除已儲存的網站資料嗎？")
    }

    var warning: String {
        language.select("You’ll be signed out of sites in MusePad. Widget permissions are unchanged.",
                        "MusePadで開いたサイトからログアウトします。ウィジェットの権限は変わりません。",
                        "你将在 MusePad 中退出所有网站。小组件权限不会更改。", "你將在 MusePad 中登出所有網站。小工具權限不會變更。")
    }

    var cancelTitle: String { language.select("Cancel", "キャンセル", "取消", "取消") }
    var eraseTitle: String {
        language.select("Clear and sign out", "消去してログアウト", "清除并退出登录", "清除並登出")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(verbatim: question)
                .font(.title2.bold())
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("browser.siteClearQuestion")
                .accessibilityFocused($readingQuestion)
            Text(verbatim: warning)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("browser.siteClearWarning")
            Button(role: .cancel, action: cancel) { actionLabel(cancelTitle) }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(Text(verbatim: cancelTitle))
                .accessibilityIdentifier("browser.cancelSiteClear")
                .keyboardShortcut(.cancelAction)
            Button(role: .destructive, action: erase) { actionLabel(eraseTitle) }
                .buttonStyle(.bordered)
                .accessibilityLabel(Text(verbatim: eraseTitle))
                .accessibilityIdentifier("browser.confirmSiteClear")
        }
        .lineLimit(nil)
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape, cancel)
        .onAppear { readingQuestion = true }
    }

    private func actionLabel(_ title: String) -> some View {
        Text(verbatim: title)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
    }
}

struct BrowserSettings: View {
    @EnvironmentObject private var room: RoomController
    @EnvironmentObject private var bus: RoomBus
    @ObservedObject var browser: MuseBrowser
    @Environment(\.scenePhase) private var phase
    @AccessibilityFocusState private var readingAction: Bool
    @State private var returnToAction = false
    @State private var clearRequest = UUID()
    @State private var review: BrowserSiteClear?
    @State private var result: String?

    var body: some View {
        // Present exactly one interaction tree. The review must never inherit
        // the hidden or disabled state of a Form underneath it. The stable
        // container owns dismissal so replacing the form does not cancel it.
        VStack(spacing: 0) {
            if let value = review {
                ScrollView {
                    BrowserSiteClearPrompt(cancel: { cancelReview(value) }, erase: { approveReview(value) })
                        .id(value.id)
                        .frame(maxWidth: 480)
                        .padding(24)
                        .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
                .background(Color(uiColor: .systemGroupedBackground))
            } else {
                ScrollViewReader { scroll in
                    settingsForm.task {
                        guard returnToAction else { return }
                        await Task.yield()
                        guard !Task.isCancelled, returnToAction, review == nil else { return }
                        returnToAction = false
                        scroll.scrollTo("browser.reviewSiteClear", anchor: .center)
                        readingAction = true
                    }
                }
            }
        }
        .toolbar(review == nil ? .automatic : .hidden, for: .navigationBar)
        .interactiveDismissDisabled(review != nil)
        .onChange(of: room.accessSession) { _, _ in endReview() }
        .onChange(of: bus.link.owner) { _, _ in endReview() }
        .onChange(of: phase) { _, next in
            if next != .active, review != nil { endReview() }
        }
        .onDisappear { endReview() }
    }

    private var settingsForm: some View {
        Form {
            Section {
                Button {
                    room.closeOverlay()
                    room.sync()
                    bus.openBrowser?()
                } label: {
                    Label(cabinText("Open browser", "ブラウザを開く", "打开浏览器", "開啟瀏覽器"), systemImage: "safari")
                        .frame(minHeight: 44)
                }.accessibilityIdentifier("browser.open")
                Text(cabinText("Web addresses and links open over HTTPS only. Other search text goes to Google. Browsing starts private.",
                               "アドレスやリンクはHTTPSでのみ開き、その他の検索語はGoogleに送ります。最初は非共有です。",
                          "仅通过 HTTPS 打开网址和链接。其他搜索内容会发送给 Google。浏览器默认不分享。", "僅透過 HTTPS 開啟網址和連結。其他搜尋內容會傳送給 Google。瀏覽器預設不分享。"))
                Text(cabinText("Use Back to close a child page. The browser keeps up to three above the original. It closes after 15 idle minutes without playback.",
                               "子画面は「戻る」で閉じられます。元のページの上に最大3枚残ります。再生や操作がない状態が15分続くとブラウザは閉じます。",
                          "点按“返回”可关闭子页面。原页面上方最多保留三个子页面。无内容播放且 15 分钟未操作时，浏览器会关闭。", "點選「返回」可關閉子頁面。原頁面上方最多保留三個子頁面。未播放內容且 15 分鐘未操作時，瀏覽器會關閉。"))
            }
            Section {
                Label(browser.canShare ? cabinText("Muse is connected", "Museと接続中", "已连接 Muse", "已連線至 Muse")
                                       : cabinText("Connect to Muse to share", "共有するにはMuseと接続してください",
                                   "连接 Muse 后即可分享", "連線至 Muse 後即可分享"),
                      systemImage: browser.canShare ? "checkmark.circle" : "link")
                if browser.requestsPaused {
                    Label(cabinText("Sharing stopped. Reopen the browser and turn on sharing to allow Muse again.",
                                    "共有は停止中です。ブラウザを開いて共有スイッチをオンにすると再開できます。",
                              "分享已停止。如需再次允许 Muse 操作，请重新打开浏览器并开启分享。", "分享已停止。如要再次允許 Muse 操作，請重新開啟瀏覽器並開啟分享。"),
                          systemImage: "eye.slash")
                }
                Text(cabinText("Use the sharing switch to allow Muse to operate, or the person menu for reviewed reads only. Keep personal details and login codes private. Taking back control stops sharing. After 45 idle seconds you can touch the page again. Muse can still request actions and reads.",
                               "共有スイッチでMuseの操作を許可できます。読み取りのみの許可は人のアイコンから選べます。個人情報や認証コードは共有しないでください。操作を取り戻すと共有が止まります。45秒間無操作の場合は操作があなたに戻り、Museの操作と読み取りの許可は残ります。",
                          "用分享开关允许 Muse 操作，或通过人像菜单仅允许确认后读取。请勿透露个人信息和登录验证码。收回控制权会停止分享。Muse 45 秒没有操作后，你就能再次触控页面。此时 Muse 仍可请求操作和读取。", "用分享開關允許 Muse 操作，或透過人像選單僅允許確認後讀取。請勿透露個人資訊和登入驗證碼。收回控制權會停止分享。Muse 45 秒沒有操作後，你就能再次觸控頁面。此時 Muse 仍可要求操作和讀取。"))
            }
            Section {
                let request = clearRequest
                let session = room.accessSession
                let owner = bus.link.owner
                let title = cabinText("Clear website data", "サイトデータを消去", "清除网站数据", "清除網站資料")
                Button(role: .destructive) {
                    guard request == clearRequest, review == nil, session == room.accessSession, owner == bus.link.owner,
                          phase == .active, room.foreground, room.settingsAllowed,
                          let route = room.overlay, room.destination(for: route) == .settings else { return }
                    clearRequest = UUID()
                    result = nil
                    readingAction = false
                    review = browser.reviewSiteClear(session: session)
                    if review == nil { result = unavailable }
                } label: {
                    Text(verbatim: title)
                        .foregroundStyle(.red)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: title))
                .accessibilityIdentifier("browser.reviewSiteClear")
                .accessibilityFocused($readingAction)
                .id("browser.reviewSiteClear")
                if let result {
                    Text(verbatim: result)
                        .accessibilityIdentifier("browser.siteClearResult")
                }
            } footer: {
                Text(cabinText("Site sessions stay separate from widgets and are removed when you unpair.",
                               "サイトのセッションはウィジェットと分けて保存し、ペアリング解除時に削除します。",
                          "网站登录状态与小组件相互独立。解除配对时会清除网站登录状态。", "網站登入狀態與小工具彼此獨立。解除配對時會清除網站登入狀態。"))
            }
        }
    }

    private func cancelReview(_ value: BrowserSiteClear) {
        guard review == value else { return }
        browser.cancelSiteClear(value)
        returnToAction = true
        review = nil
    }

    private func approveReview(_ value: BrowserSiteClear) {
        // Consume the displayed decision before invoking the owner's store.
        // A late callback cannot approve or cancel a subsequent review.
        guard review == value else { return }
        returnToAction = true
        review = nil
        defer { browser.cancelSiteClear(value) }
        guard phase == .active, room.foreground, room.settingsAllowed,
              room.accessSession == value.session, bus.link.owner == value.owner,
              let route = room.overlay, room.destination(for: route) == .settings else {
            result = unavailable
            return
        }
        do {
            try browser.forgetSites(value, session: room.accessSession)
            result = cabinText("Sites have been disconnected. Stored data is being removed.",
                               "サイトの接続を解除しました。保存データを削除中です。",
                               "已断开网站连接，正在移除已保存的数据。", "已中斷網站連線，正在移除已儲存的資料。")
        } catch BrowserStoreFailure.unverifiable {
            result = cabinText(
                "MusePad couldn’t verify which site data to remove. Retry after unlocking. If this continues, contact support.",
                "削除するサイトデータを確認できません。ロック解除後に再試行し、解消しない場合はサポートにご相談ください。",
                "MusePad 无法确定要移除哪些网站数据。请解锁后重试。如问题持续，请联系支持人员。", "MusePad 無法確定要移除哪些網站資料。請解鎖後再試一次。如問題持續，請聯絡支援人員。")
        } catch { result = unavailable }
    }

    private func endReview() {
        clearRequest = UUID()
        returnToAction = false
        if let review { browser.cancelSiteClear(review) }
        review = nil
        result = nil
    }

    private var unavailable: String {
        cabinText("Couldn’t confirm removal. Unlock the iPad, check free storage and try again.",
                  "消去を確認できません。ロックの解除と空き容量を確認して再度お試しください。",
                  "无法确认是否已移除。请解锁 iPad，检查可用存储空间后重试。", "無法確認是否已移除。請解鎖 iPad，檢查可用儲存空間後再試一次。")
    }
}
#endif
