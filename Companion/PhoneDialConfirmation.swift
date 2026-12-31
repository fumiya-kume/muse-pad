#if os(iOS)
import Combine
import Contacts
import SwiftUI

struct PhoneDialConfirmation: View {
    @Environment(\.scenePhase) private var phase
    @ObservedObject var beacon: PhoneBeacon
    let request: UUID

    var body: some View {
        NavigationStack {
            if phase == .active, request == beacon.dial.id, let limit = beacon.dial.deadline {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let pair = beacon.identity {
                            LabeledContent(cabinText("Pair ID", "登録ID", "配对 ID", "配對 ID"), value: pair.label)
                        }
                        countdown(until: limit)
                        Text(cabinText(
                            "Keep both apps open. This expires within 40 seconds of the first iPad prompt and can end earlier if the connection is slow.",
                            "両方のアプリを開いたままにします。iPadで最初に確認を始めてから最長40秒です。通信状況によって早く終了します。",
                            "请保持两端应用打开。从 iPad 首次提示起最长 40 秒。连接缓慢时可能提前结束。",
                            "請保持兩端 App 開啟。從 iPad 首次提示起最長 40 秒。連線緩慢時可能提早結束。"))
                        Label(cabinText("For emergencies, call directly from your phone.",
                                        "緊急時は電話から直接発信してください。",
                                        "紧急情况下请直接使用手机拨打电话。", "緊急時請直接使用手機撥打電話。"),
                              systemImage: "exclamationmark.triangle")
                        if let number = beacon.dial.number {
                            destination(number)
                        } else if beacon.dial.picking == .offered {
                            pickNumber
                        } else if beacon.dial.state == .waiting, beacon.dial.picking == nil {
                            Text(cabinText(
                                "Only continue if you selected this iPhone on the paired iPad. Show one number here in private. This iPhone checks locally for calls to prevent interruptions. This does not enable sharing of call activity.",
                                "登録したiPadでこのiPhoneを自分で選んだ場合だけ、周囲に人がいない場所で番号1件を表示してください。誤発信を防ぐため、このiPhoneで通話の有無を確認します。通話状況の共有はオンになりません。",
                                "仅当你在配对的 iPad 上亲自选择了这台 iPhone 时，才在私密场所显示一个号码。为防止误拨，iPhone 会在本机检查通话情况。此操作不会启用共享通话状态。",
                                "只在你已於配對的 iPad 上親自選擇這部 iPhone 時，才在私人場所顯示一個號碼。為防止誤撥，iPhone 會在本機檢查通話情況。此操作不會啟用分享通話狀態。"))
                            Button { beacon.revealNumber(request) } label: {
                                Text(cabinText("Show one number", "番号を1件表示", "显示一个号码", "顯示一個號碼"))
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("phone.dial.reveal")
                        } else { checking }
                    }
                    .padding()
                }
                .safeAreaInset(edge: .bottom) {
                    Button(role: .cancel) { beacon.declineDial(request) } label: {
                        Text(cabinText("Cancel request", "取り消す", "取消请求", "取消要求"))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .padding(.horizontal)
                    .buttonStyle(.bordered)
                    .background(.regularMaterial)
                    .accessibilityIdentifier("phone.dial.cancel")
                }
                .navigationTitle(cabinText("From iPad", "iPadからの依頼", "来自 iPad", "來自 iPad"))
                .navigationBarTitleDisplayMode(.inline)
            } else { Image(systemName: "lock.fill").font(.largeTitle) }
        }
        .privacySensitive()
        .interactiveDismissDisabled()
        .sheet(isPresented: Binding(get: {
            phase == .active && beacon.dial.id == request && beacon.dial.picking == .choosing
        }, set: { open in
            if !open, beacon.dial.id == request, beacon.dial.picking == .choosing {
                beacon.declineDial(request)
            }
        })) {
            PhoneNumberPicker { selection in beacon.pickedNumber(selection, for: request) }
                .privacySensitive()
                .interactiveDismissDisabled()
        }
        .onReceive(NotificationCenter.default.publisher(for: .CNContactStoreDidChange).receive(on: RunLoop.main)) { _ in
            beacon.cancelPickerIfChanged(request)
        }
    }

    private func countdown(until limit: ContinuousClock.Instant) -> some View {
        let parts = ContinuousClock.now.duration(to: limit).components
        let remaining = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        let end = Date.now.addingTimeInterval(max(0, remaining))
        return LabeledContent(cabinText("Time left", "残り時間", "剩余时间", "剩餘時間")) {
            Text(timerInterval: end.addingTimeInterval(-40)...end, countsDown: true)
                .monospacedDigit()
        }
    }

    private var pickNumber: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(cabinText(
                "Continue only if you requested this in the paired iPad’s settings. Choose one phone number. You’ll review it here before sharing. This iPhone checks locally for calls. It does not enable sharing of call activity.",
                "登録したiPadの設定から自分で依頼した場合だけ、連絡先の番号を1件選んでください。送信前にこの画面で確認します。このiPhoneで通話の有無を確認します。通話状況の共有はオンになりません。",
                "请仅在你从配对 iPad 的设置中发起请求后选择一个电话号码。发送前可在此核对。这台 iPhone 会在本机检查通话情况，不会启用共享通话状态。",
                "請只在你從配對 iPad 的設定中發出要求後選擇一個電話號碼。傳送前可在此核對。這部 iPhone 會在本機檢查通話情況，不會啟用分享通話狀態。"))
            Button { beacon.startNumberPicker(request) } label: {
                Text(cabinText("Choose one phone number", "連絡先の番号を1件選ぶ", "选择一个电话号码", "選擇一個電話號碼"))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("phone.dial.pick")
        }
    }

    private func typeName(_ kind: PhonePerson.Label) -> String {
        switch kind {
        case .mobile: return cabinText("Mobile", "携帯", "手机", "手機")
        case .home: return cabinText("Home", "自宅", "住宅", "住家")
        case .work: return cabinText("Work", "勤務先", "工作", "公司")
        case .other: return cabinText("Other", "その他", "其他", "其他")
        }
    }

    @ViewBuilder private func destination(_ number: String) -> some View {
        if let kind = beacon.selectedKind { Text(typeName(kind)).font(.headline) }
        Text(verbatim: number).font(.title2.monospacedDigit().bold())
            .environment(\.layoutDirection, .leftToRight)
            .textSelection(.disabled)
            .accessibilityLabel(Text(verbatim: number.map { String($0) }.joined(separator: " ")))
        if beacon.dial.picking == .preview {
            Text(cabinText(
                "Anyone near the paired iPad can see this number. Once sent, it cannot be recalled. Only this number is shared. It is not saved by MusePad or sent to Muse.",
                "登録したiPadの周囲からも番号が見えます。送信後は取り戻せません。この番号だけを送り、MusePadには保存せず、Museにも共有しません。",
                "配对 iPad 旁的人也能看到此号码。发送后无法收回。仅会发送此号码，MusePad 不会保存或分享给 Muse。",
                "配對 iPad 旁的人也能看到此號碼。傳送後無法收回。只會傳送此號碼，MusePad 不會儲存或分享給 Muse。"))
            Button { beacon.shareNumber(number, for: request) } label: {
                Text(cabinText("Show this number on iPad", "この番号だけをiPadに表示",
                               "仅在 iPad 上显示此号码", "只在 iPad 上顯示此號碼"))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("phone.dial.shareSelection")
        } else if beacon.dial.picking != nil && beacon.dial.state == .waiting {
            Text(cabinText(
                "Check and approve this number on the iPad, then return here for the final decision.",
                "iPadでこの番号を確認して許可し、最後にこのiPhoneで発信画面を開くか選んでください。",
                "请在 iPad 上核对并允许该号码，然后回到此处做最后确认。",
                "請在 iPad 上核對並允許此號碼，然後回到這裡做最後確認。"))
        } else {
            openButton(number)
        }
    }

    @ViewBuilder private func openButton(_ number: String) -> some View {
        Text(cabinText(
            "Check the number. Continuing ends a Muse conversation and asks iOS to open the dialer. The calling app and line depend on your settings. Calls may incur charges.",
            "番号を確認してください。続けるとMuseとの会話が終了し、iOSに発信画面を依頼します。通話アプリと回線は設定によって異なります。通話料がかかる場合があります。",
            "请核对号码。继续将结束与 Muse 的对话并请求 iOS 打开拨号界面。通话应用和线路取决于你的设置，通话可能收费。",
            "請核對號碼。繼續將結束與 Muse 的對話並要求 iOS 開啟撥號畫面。通話 App 和線路取決於你的設定，通話可能收費。"))
        if beacon.dial.state == .reviewing {
            Button { beacon.requestDialer(request, number: number) } label: {
                Text(cabinText("Open system dialer", "システムの発信画面を開く",
                               "打开系统拨号界面", "開啟系統撥號畫面"))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("phone.dial.open")
        } else { checking }
    }

    private var checking: some View {
        ProgressView(cabinText("Checking with iPad…", "iPadで再確認中…",
                               "正在与 iPad 确认…", "正在與 iPad 確認…"))
    }
}
#endif
