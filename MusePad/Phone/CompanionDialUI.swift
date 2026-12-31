#if os(iOS)
import SwiftUI

struct CompanionDialButton: View {
    @ObservedObject var phone: MusePhone
    let source: CompanionDialSource
    let choice: PhoneChoice

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(cabinText("Paired iPhone", "登録済みiPhone", "已配对的 iPhone", "已配對的 iPhone"),
                  systemImage: "iphone")
                .font(.headline)
            LabeledContent(cabinText("Pair ID", "登録ID", "配对 ID", "配對 ID"), value: source.label)
                .font(.callout.monospacedDigit())
            Text(cabinText(
                "Check the pair ID in private. After you choose this iPhone and tap Show there, it receives only this number. Check it again on iPhone to open the dialer. The time limit stays the same.",
                "周囲に人がいない場所で登録IDを照合します。このiPhoneを選び、iPhone側で「番号を1件表示」を押すと、この番号だけを送ります。発信画面を開く前にiPhoneで再確認します。残り時間は延長されません。",
                "请在私密场所核对配对 ID。选择这台 iPhone 并在该机轻点“显示一个号码”后，仅会发送此号码。在 iPhone 上再次确认才能打开拨号界面。时限不延长。",
                "請在私人場所核對配對 ID。選取這部 iPhone 並在該機點一下「顯示一個號碼」後，只會傳送此號碼。在 iPhone 上再次確認才能開啟撥號畫面。時限不延長。"))
                .font(.callout)
            Button { phone.beginCompanionDial(choice, from: source) } label: {
                Text(cabinText("Review on this iPhone", "このiPhoneで確認", "在这台 iPhone 上确认", "在這部 iPhone 上確認"))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("phone.companion.review")
        }
    }
}

struct CompanionDialWaiting: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(cabinText("Continue on iPhone", "iPhoneで続ける", "在 iPhone 上继续", "在 iPhone 上繼續"),
                  systemImage: "iphone")
                .font(.headline)
            Text(cabinText(
                "On the paired iPhone, show and check the number, then choose whether to open the dialer. Keep both apps open. The request can end early if the connection is slow or interrupted.",
                "登録したiPhoneで番号を表示し、確認してから、発信画面を開くか選んでください。両方のアプリを開いたままにします。通信の遅れや中断で早く終了する場合があります。",
                "请在配对的 iPhone 上显示并核对号码，然后选择是否打开拨号界面。保持两端应用打开。连接缓慢或中断时可能提前结束。",
                "請在配對的 iPhone 上顯示並核對號碼，然後選擇是否開啟撥號畫面。保持兩端 App 開啟。連線緩慢或中斷時可能提早結束。"))
            Text(cabinText(
                "Cancelling cannot recall an already shared number or undo a request given to iOS.",
                "取り消しても、送信済みの番号やiOSに渡した依頼は取り戻せません。",
                "取消无法收回已发送的号码或撤回已交给 iOS 的请求。",
                "取消無法收回已傳送的號碼或撤回已交給 iOS 的要求。"))
                .font(.callout)
        }
        .accessibilityIdentifier("phone.companion.waiting")
    }
}

struct CompanionSelectionPanel: View {
    @ObservedObject var phone: MusePhone
    let job: CompanionDialJob

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            LabeledContent(cabinText("Pair ID", "登録ID", "配对 ID", "配對 ID"), value: job.source.label)
                .font(.callout.monospacedDigit())
            switch job.offer.state {
            case .ready, .picking:
                Label(cabinText("Choose on iPhone", "iPhoneで選択", "在 iPhone 上选择", "在 iPhone 上選擇"),
                      systemImage: "iphone")
                    .font(.headline)
                Text(cabinText(
                    "Choose one phone number on the paired iPhone and show it here. Keep both apps open. Use a private place. A slow connection may shorten the time left.",
                    "登録済みiPhoneで番号を1件選び、この画面に表示してください。周囲に人がいない場所で、両方のアプリを開いたままにします。通信状況によって早く終了する場合があります。",
                    "请在配对的 iPhone 上选择一个号码并显示在这里。请在私密场所保持两端应用打开。连接缓慢时可能提前结束。",
                    "請在配對的 iPhone 上選擇一個號碼並顯示在此處。請在私人場所保持兩端 App 開啟。連線緩慢時可能提早結束。"))
            case .confirmingSelection:
                if let number = job.offer.selection?.number {
                    Text(cabinText("Number from iPhone", "iPhoneで選んだ番号", "来自 iPhone 的号码", "來自 iPhone 的號碼"))
                        .font(.headline)
                    Text(verbatim: number).font(.title2.monospacedDigit().bold())
                        .environment(\.layoutDirection, .leftToRight)
                        .textSelection(.disabled)
                        .accessibilityLabel(Text(verbatim: number.map { String($0) }.joined(separator: " ")))
                    Text(cabinText(
                        "Compare the number and pair ID on both screens. Allowing this number still requires a final tap on that iPhone. The system chooses the calling app and line.",
                        "両方の画面で番号と登録IDを照合してください。許可した後、同じiPhoneで発信画面を開くかを選びます。通話アプリと回線はシステムが選びます。",
                        "请在两端核对号码和配对 ID。允许此号码后，还需在该 iPhone 上做最后确认。通话应用和线路由系统选择。",
                        "請在兩端核對號碼和配對 ID。允許此號碼後，還需要在該 iPhone 上做最後確認。通話 App 和線路由系統選擇。"))
                    Button { phone.approvePhoneSelection(number, for: job.offer.id) } label: {
                        Text(cabinText("Allow this number once", "この番号を今回だけ許可",
                                       "仅此一次允许该号码", "僅此一次允許此號碼"))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 0.04, green: 0.38, blue: 0.35))
                    .accessibilityIdentifier("phone.picker.allow")
                }
            default:
                Text(cabinText(
                    "Return to the paired iPhone for the final decision. No call is confirmed.",
                    "最後に登録済みiPhoneで発信画面を開くかを選びます。発信したかは確認できません。",
                    "请回到配对的 iPhone 做最后确认。无法确认是否已拨出。",
                    "請回到配對的 iPhone 做最後確認。無法確認是否已撥出。"))
                    .font(.headline)
            }
            Text(cabinText("For emergencies, call directly from your phone.", "緊急時は電話から直接発信してください。",
                           "紧急情况下请直接使用手机拨打电话。", "緊急時請直接使用手機撥打電話。"))
                .font(.footnote)
        }
        .privacySensitive()
    }
}
#endif
