#if os(iOS)
import SwiftUI
import WebKit

struct BrowserSurface: View {
    @EnvironmentObject private var bus: RoomBus
    @ObservedObject var browser: MuseBrowser
    private let mint = Color(red: 0.53, green: 0.94, blue: 0.80)
    private var backLabel: String {
        if browser.controlled { return cabinText("Take back control", "操作を取り戻す") }
        if browser.editing || browser.decision != nil { return cabinText("Cancel", "キャンセル") }
        return cabinText("Back", "戻る")
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 3) {
                HStack(spacing: 4) {
                    icon("chevron.backward", backLabel, id: "back", action: browser.back)
                        .keyboardShortcut(.cancelAction)
                    address
                    icon("xmark", cabinText("Close browser", "ブラウザを閉じる"), id: "close", action: browser.close)
                        .keyboardShortcut("w", modifiers: .command)
                        .accessibilityHint(bus.media.inCall
                            ? cabinText("Return to the conversation without ending it.", "通話を続けたまま会話画面に戻ります。")
                            : cabinText("Return to the room.", "部屋に戻ります。"))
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
                    }.accessibilityHint(cabinText("Dismiss", "閉じる"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.ultraThinMaterial)
            if browser.loading {
                ProgressView(value: browser.progress).tint(mint)
                    .accessibilityLabel(cabinText("Loading page", "読み込み中"))
            }
            ZStack {
                if let web = browser.web {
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
        .onDisappear { if bus.browserVisible { browser.takeBack(stop: true) } }
    }

    @ViewBuilder private var management: some View {
        if let call = BrowserCallStatus(bus.media, held: bus.browserDecisionVisible || bus.conditions.holdInput) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    controller
                    stopSharing
                    Spacer(minLength: 8)
                    BrowserCallReadout(status: call, compact: false)
                    endCall
                }
                VStack(spacing: 2) {
                    HStack(spacing: 6) {
                        controller
                        Spacer(minLength: 0)
                        stopSharing
                        endCall
                    }
                    BrowserCallReadout(status: call, compact: true)
                }
            }
        } else {
            HStack(spacing: 6) {
                controller
                Spacer(minLength: 0)
                stopSharing
            }
        }
    }

    @ViewBuilder private var stopSharing: some View {
        if browser.access.sharing {
            Button { browser.takeBack(stop: true) } label: {
                adaptiveLabel(cabinText("Stop sharing", "共有を停止"), symbol: "eye.slash.fill")
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .accessibilityIdentifier("browser.stopSharing")
        }
    }

    private var endCall: some View {
        icon("phone.down.fill", cabinText("End conversation", "会話を終了"), id: "endCall", action: bus.endCall)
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
                icon("arrow.forward.circle.fill", cabinText("Go", "移動"), id: "go", action: browser.submitAddress)
            } else {
                Button(action: browser.edit) {
                    HStack(spacing: 6) {
                        Image(systemName: browser.location?.scheme == "https" ? "lock.fill" : "globe")
                            .font(.system(size: 13))
                        Text(verbatim: browser.location?.host ?? cabinText("Address or search", "アドレスまたは検索"))
                            .font(.body).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .keyboardShortcut("l", modifiers: .command)
                .accessibilityIdentifier("browser.address")
                .disabled(browser.controlled || browser.decision != nil)
                if !browser.controlled && browser.decision == nil {
                    if browser.loading {
                        icon("stop.fill", cabinText("Stop loading", "読み込みを停止"), id: "stop") {
                            browser.web?.stopLoading()
                            browser.loading = false
                            browser.activity()
                        }
                    } else if browser.location != nil {
                        icon("arrow.clockwise", cabinText("Reload", "再読み込み"), id: "reload") {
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
                adaptiveLabel(cabinText("Muse · Take back control", "Museが操作中・取り戻す"), symbol: "hand.raised.fill")
                    .foregroundStyle(mint)
            }.accessibilityIdentifier("browser.takeBack")
        } else {
            let title = browser.access.sharing ? cabinText("You · Sharing", "あなたが操作中・共有中")
                                               : cabinText("You · Private", "あなたが操作中・非共有")
            Menu {
                if browser.canShare {
                    if !browser.access.sharing {
                        Button(cabinText("Allow reviewed reads", "確認後の読み取りを許可")) { browser.grant(control: false) }
                    }
                    Button(cabinText("Give Muse control…", "操作をMuseに任せる…")) { browser.offerControl() }
                } else {
                    Text(cabinText("Connect to Muse to share.", "共有するにはMuseと接続してください。"))
                }
            } label: {
                adaptiveLabel(title, symbol: browser.access.sharing ? "person.wave.2.fill" : "person.crop.circle")
            }
            .disabled(browser.editing || browser.decision != nil)
            .accessibilityHint(cabinText("Sharing options", "共有オプション"))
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
            Button(cabinText("Decline", "拒否")) { answer(false) }
                .frame(minWidth: 44, minHeight: 44).accessibilityIdentifier("browser.deny")
            Spacer()
            Text(timerInterval: Date.now...max(Date.now, request.expires), countsDown: true)
                .monospacedDigit().font(.caption).fixedSize()
                .accessibilityLabel(cabinText("Time remaining", "残り時間"))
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
        field.accessibilityLabel = cabinText("Address or search", "アドレスまたは検索")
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

struct BrowserSettings: View {
    @EnvironmentObject private var room: RoomController
    @EnvironmentObject private var bus: RoomBus
    @ObservedObject var browser: MuseBrowser
    @State private var clearing = false
    @State private var review: BrowserSiteClear?
    @State private var result: String?

    var body: some View {
        Form {
            Section {
                Button {
                    room.closeOverlay()
                    room.sync()
                    bus.openBrowser?()
                } label: {
                    Label(cabinText("Open browser", "ブラウザを開く"), systemImage: "safari")
                        .frame(minHeight: 44)
                }.accessibilityIdentifier("browser.open")
                Text(cabinText("Web addresses open here. Other search text goes to Google. Browsing starts private.",
                               "ウェブアドレスはここで開き、その他の検索語はGoogleに送ります。最初は非共有です。"))
            }
            Section {
                Label(browser.canShare ? cabinText("Muse is connected", "Museと接続中")
                                       : cabinText("Connect to Muse to share", "共有するにはMuseと接続してください"),
                      systemImage: browser.canShare ? "checkmark.circle" : "link")
                Text(cabinText("Use the person menu to share reviewed excerpts or give Muse control. Never share personal details or login codes. Back takes control immediately. Stop sharing ends access.",
                               "人のアイコンで、確認後の共有や操作の委任を選べます。個人情報や認証コードは共有しないでください。「戻る」ですぐに操作を取り戻せます。「共有を停止」でアクセスを終了します。"))
            }
            Section {
                Button(cabinText("Clear website data", "サイトデータを消去"), role: .destructive) {
                    result = nil
                    review = browser.reviewSiteClear(session: room.accessSession)
                    clearing = review != nil
                    if !clearing { result = unavailable }
                }
                .frame(minHeight: 44)
                if let result { Text(verbatim: result) }
            } footer: {
                Text(cabinText("Site sessions stay separate from widgets and are removed when you unpair.",
                               "サイトのセッションはウィジェットと分けて保存し、ペアリング解除時に削除します。"))
            }
        }
        .navigationTitle(cabinText("Shared browser", "共有ブラウザ"))
        .confirmationDialog(cabinText("Clear saved website data?", "保存したサイトデータを消去しますか？"),
                            isPresented: $clearing, titleVisibility: .visible, presenting: review) { value in
            Button(cabinText("Clear and sign out", "消去してログアウト"), role: .destructive) {
                defer { browser.cancelSiteClear(value); review = nil }
                guard room.foreground, room.settingsAllowed, let route = room.overlay,
                      room.destination(for: route) == .settings else {
                    result = unavailable
                    return
                }
                do {
                    try browser.forgetSites(value, session: room.accessSession)
                    result = cabinText("Sites have been disconnected. Stored data is being removed.",
                                       "サイトの接続を解除しました。保存データを削除中です。")
                } catch BrowserStoreFailure.unverifiable {
                    result = cabinText(
                        "MusePad couldn’t verify which site data to remove. Retry after unlocking. If this continues, contact support.",
                        "削除するサイトデータを確認できません。ロック解除後に再試行し、解消しない場合はサポートにご相談ください。")
                } catch { result = unavailable }
            }
            Button(cabinText("Cancel", "キャンセル"), role: .cancel) {
                browser.cancelSiteClear(value)
                review = nil
            }
        } message: { _ in
            Text(cabinText("You’ll be signed out of sites in MusePad. Widget permissions are unchanged.",
                           "MusePadで開いたサイトからログアウトします。ウィジェットの権限は変わりません。"))
        }
        .onChange(of: room.accessSession) { _, _ in endReview() }
        .onDisappear { endReview() }
    }

    private func endReview() {
        if let review { browser.cancelSiteClear(review) }
        clearing = false
        review = nil
        result = nil
    }

    private var unavailable: String {
        cabinText("Couldn’t confirm removal. Unlock the iPad, check free storage and try again.",
                  "消去を確認できません。ロックの解除と空き容量を確認して再度お試しください。")
    }
}
#endif
