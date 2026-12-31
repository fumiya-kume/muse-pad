#if os(iOS)
import SwiftUI
import UIKit

private struct ReminderButton<Content: View>: View {
    let action: () -> Void
    @ViewBuilder let label: () -> Content

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                label()
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward")
                    .font(.footnote.bold()).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct RoomReminderLink: View {
    @EnvironmentObject private var room: RoomController
    private let present: (() -> Void)?

    init(present: (() -> Void)? = nil) {
        self.present = present
    }

    private var label: some View {
        Label(ReminderSettings.title, systemImage: "bell")
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
    }

    var body: some View {
        Group {
            if let present {
                ReminderButton(action: present) { label }
            } else {
                // The update and widget pages own their navigation history.
                NavigationLink { ReminderSettings(reminders: room.reminders) } label: { label }
            }
        }
        .accessibilityLabel(ReminderSettings.title)
        .accessibilityIdentifier("settings.reminders")
    }
}

private struct ReminderReadOnlyNotice: View {
    let duringCall: Bool

    var body: some View {
        let text = duringCall
            ? cabinText("Wait until the call ends to turn off a reminder, change its time or retry. If audio stays paused, check Settings → Phone.",
                        "通話中は閲覧のみです。通知の停止・時刻の変更・再試行は通話後に行ってください。音声の一時停止が続く場合は「設定」→「スマートフォン」を確認してください。",
                        "通话期间仅可查看。请在通话结束后关闭提醒、更改时间或重试。若音频仍暂停，请查看“设置”→“手机”。",
                        "通話期間僅可檢視。請在通話結束後關閉提醒、更改時間或重試。若音訊仍暫停，請查看「設定」→「手機」。")
            : cabinText("Reminders are read-only for now. Try again after the current task finishes.",
                        "現在は閲覧のみです。進行中の操作が終わってから再試行してください。",
                        "目前仅可查看提醒。请在当前操作结束后重试。",
                        "目前僅可檢視提醒。請在目前操作結束後重試。")
        Label(text, systemImage: duringCall ? "phone.fill" : "pause.circle")
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("reminders.readOnly")
    }
}

struct ReminderSettings: View {
    @ObservedObject var reminders: RoomReminders
    @EnvironmentObject private var bus: RoomBus
    @EnvironmentObject private var room: RoomController
    @Environment(\.openURL) private var openURL
    @State private var showingHours = false

    init(reminders: RoomReminders) {
        self.reminders = reminders
    }

    static var title: String { cabinText("Local reminders", "このiPadの通知", "本机提醒", "本機提醒") }

    @ViewBuilder private func toggle(_ kind: RoomReminderKind) -> some View {
        let enabled = reminders.choices[kind] != nil
        Toggle(isOn: Binding(get: { reminders.choices[kind] != nil },
                             set: { value in reminders.set(kind, enabled: value) })) {
            HStack {
                Text(kind.label).fixedSize(horizontal: false, vertical: true)
                if reminders.asking == kind { ProgressView() }
            }
            .frame(minHeight: 44)
        }
        .disabled(!reminders.canSet(kind, enabled: !enabled))
        .accessibilityIdentifier("reminders." + kind.rawValue)

        if let offer = reminders.permissionRetry, offer.kind == kind {
            Text(cabinText(
                "The notification permission request didn’t finish. This reminder is still off.",
                "通知の許可を確認できませんでした。この通知はオフのままです。",
                "未能完成通知权限请求。此提醒仍处于关闭状态。",
                "未能完成通知權限要求。此提醒仍為關閉狀態。"))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("reminders.permissionError")
            Button {
                reminders.retryPermission(offer)
            } label: {
                Text(cabinText("Try turning on “\(kind.label)” again", "「\(kind.label)」をもう一度オンにする",
                               "重试开启“\(kind.label)”", "重試開啟「\(kind.label)」"))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 44)
            }
            .disabled(!reminders.canSet(kind, enabled: true))
            .accessibilityIdentifier("reminders.retryPermission." + kind.rawValue)
            .id(offer.id)
        }
    }

    var body: some View {
        let duringCall = bus.phoneBusy || bus.phoneCardVisible || bus.media.inCall
        Form {
            if !reminders.editable {
                Section { ReminderReadOnlyNotice(duringCall: duringCall) }
            }
            Section {
                Text(cabinText("Choose what MusePad can show when it is closed. Reminders may appear on the Lock Screen. They omit widget names, requests and messages.",
                               "アプリを閉じているときに受け取る通知を選べます。ロック画面にも表示される場合があります。ウィジェット名、依頼文、メッセージは含みません。",
                               "选择关闭 MusePad 时接收的提醒。提醒可能显示在锁定屏幕上，不含小组件名称、请求或消息。",
                               "選擇關閉 MusePad 時接收的提醒。提醒可能顯示在鎖定畫面，不含小工具名稱、要求或訊息。"))
                    .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("reminders.explanation")
                if reminders.access == .denied {
                    Label(cabinText("Allow notifications in iPad Settings, then return here to choose reminders.",
                                    "iPadの設定で通知を許可し、ここに戻って通知の種類を選んでください。",
                                    "请在 iPad 设置中允许通知，然后返回此处选择提醒。", "請在 iPad 設定中允許通知，再回到這裡選擇提醒。"),
                          systemImage: "bell.slash")
                } else if reminders.access == .quiet {
                    Text(cabinText("iPadOS may show these only in Notification Center.",
                                   "iPadOSの設定により、通知センターにのみ届く場合があります。",
                                   "iPadOS 可能仅在通知中心显示提醒。", "iPadOS 可能只在通知中心顯示提醒。"))
                }
                if reminders.access == .denied || reminders.access == .quiet {
                    Button(cabinText("Open notification settings", "通知設定を開く", "打开通知设置", "開啟通知設定")) {
                        guard reminders.readyForAction else { return }
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                    }
                    .disabled(!reminders.readyForAction)
                    .accessibilityIdentifier("reminders.settings")
                }
                if reminders.problem {
                    Text(cabinText("Some reminders could not be scheduled. Check notification settings and try again.",
                                   "一部の通知を登録できませんでした。通知設定を確認して再試行してください。",
                                   "部分提醒未能安排。请检查通知设置后重试。", "部分提醒無法排定。請檢查通知設定後再試。"))
                    Button(cabinText("Try again", "再試行", "重试", "重試")) {
                        reminders.retry()
                    }
                    .disabled(!reminders.readyForAction)
                    .accessibilityIdentifier("reminders.retry")
                }
            } footer: {
                Text(cabinText("Reminders are silent. Focus, notification summaries and iPadOS settings may delay or hide them.",
                               "通知音は鳴りません。集中モードや通知の要約など、iPadOSの設定により表示が遅れたり届かなかったりする場合があります。",
                               "提醒没有声音。专注模式、通知摘要和 iPadOS 设置可能延迟或隐藏提醒。",
                               "提醒沒有聲音。專注模式、通知摘要與 iPadOS 設定可能延遲或隱藏提醒。"))
            }
            Section {
                toggle(.timer)
            } footer: {
                Text(cabinText("Applies to the running timer and future timers. Pausing or canceling removes the pending reminder.",
                               "実行中と今後のタイマーに適用します。一時停止や取り消しで通知の予約も解除します。",
                               "适用于当前和后续计时器。暂停或取消会移除待发提醒。", "適用於目前與之後的計時器。暫停或取消會移除待發提醒。"))
            }
            Section {
                toggle(.preparation).disabled(room.local)
                if room.local {
                    Text(cabinText("Pair Muse to set up widget schedules.", "Museと接続するとウィジェットの更新を予約できます。",
                                   "配对 Muse 后即可安排小组件更新。", "配對 Muse 後即可排定小工具更新。"))
                }
            } footer: {
                Text(cabinText("For schedules in Backdrops and widgets, reopen MusePad ten minutes before display time. Up to seven days of reminders are refreshed whenever you open the app. Preparation requires the app to be open and connected.",
                               "「背景とウィジェット」の予約ごとに、表示の10分前にお知らせします。アプリを開くたびに最大7日先までの通知を予約します。情報の準備には、アプリを前面に開いて接続を維持してください。",
                               "“背景和小组件”的计划会在显示前 10 分钟提醒你。每次打开应用时安排未来最多 7 天的提醒。准备内容时需保持应用打开并联网。",
                               "「背景與小工具」的排程會在顯示前 10 分鐘提醒你。每次開啟 App 時排定未來最多 7 天的提醒。準備內容時請保持 App 開啟並連上網路。"))
            }
            Section {
                toggle(.release)
                let hour = ReminderHours.time(reminders.choices.hour)
                ReminderButton(action: {
                    if reminders.readyForAction { showingHours = true }
                }) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(ReminderHours.title)
                        Text(verbatim: hour).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                .disabled(!reminders.readyForAction)
                .accessibilityLabel(ReminderHours.title)
                .accessibilityValue(hour)
                .accessibilityIdentifier("reminders.hour")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text(cabinText("If tapping the reminder doesn’t open Versions and updates, choose “Tap to wake” if shown, then open Settings → Versions and updates in MusePad. Verify your identity if asked.",
                                   "通知から「バージョンと更新」が開かないときは、休止中なら「タップして起こす」を押し、MusePadの「設定」→「バージョンと更新」に進んでください。本人確認を求められたら画面の案内に従ってください。",
                                   "如果轻点提醒后没有打开“版本和更新”，请先在休息界面选择“轻点唤醒”（如有），再前往 MusePad 的“设置”→“版本和更新”。如有提示，请验证身份。",
                                   "如果點一下提醒後沒有開啟「版本與更新」，請先在休息畫面選擇「點一下喚醒」（若有），再前往 MusePad 的「設定」→「版本與更新」。如有提示，請驗證身分。"))
                    Text(cabinText("Reminders do not check for or install updates. Your chosen hour stays saved when reminders are off.",
                                   "通知だけで更新の確認やインストールは始まりません。通知をオフにしても時刻は保存されます。",
                                   "提醒不会自动检查或安装更新。关闭提醒后仍保留所选时间。",
                                   "提醒不會自動檢查或安裝更新。關閉提醒後仍保留所選時間。"))
                }
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .navigationDestination(isPresented: $showingHours) {
            ReminderHours(reminders: reminders, done: { showingHours = false })
        }
        .navigationTitle(Self.title)
        .onAppear { if reminders.editable { reminders.synchronize(force: true) } }
        .onDisappear { reminders.cancelPrompt() }
    }
}

/// Keep the current local time readable at large text sizes. Back leaves
/// the selection unchanged. Only tapping an hour writes the preference.
private struct ReminderHours: View {
    @ObservedObject var reminders: RoomReminders
    @EnvironmentObject private var bus: RoomBus
    let done: () -> Void

    static var title: String { cabinText("Local time", "通知時刻（現地時間）", "当地时间", "當地時間") }

    static func time(_ hour: Int) -> String {
        (try? RoomMinute("\(hour):00"))?.localized() ?? String(hour)
    }

    var body: some View {
        let duringCall = bus.phoneBusy || bus.phoneCardVisible || bus.media.inCall
        ScrollViewReader { reader in
            List(0..<24, id: \.self) { hour in
                let selected = hour == reminders.choices.hour
                let time = Self.time(hour)
                Button {
                    if reminders.chooseHour(hour) { done() }
                } label: {
                    HStack {
                        Text(verbatim: time).monospacedDigit()
                            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        if selected {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.tint).accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!reminders.readyForAction)
                .accessibilityLabel(time)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("reminders.hour.\(hour)")
            }
            .onAppear { reader.scrollTo(reminders.choices.hour, anchor: .center) }
        }
        .safeAreaInset(edge: .top) {
            if !reminders.editable {
                ReminderReadOnlyNotice(duringCall: duringCall).padding()
            }
        }
        .navigationTitle(Self.title)
    }
}

struct GuidedAccessHelp: View {
    @State private var active = UIAccessibility.isGuidedAccessEnabled
    @State private var expanded = false

    private func instruction(_ step: String, _ text: String) -> some View {
        Text(verbatim: text)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("settings.guidedAccess." + step)
    }

    var body: some View {
        let title = cabinText("Guided Access", "アクセスガイド", "引导式访问", "引導使用模式")
        let status = active ? cabinText("Active", "実行中", "运行中", "執行中") :
                              cabinText("Inactive", "停止中", "未运行", "未執行")
        let state = expanded ? cabinText("Expanded", "展開中", "已展开", "已展開") :
                               cabinText("Collapsed", "折りたたみ中", "已折叠", "已收合")
        // The whole row is the control. The three instructions are separate
        // form rows, each independently reachable by touch and VoiceOver.
        Button { expanded.toggle() } label: {
            HStack(spacing: 12) {
                LabeledContent(title, value: status)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                    .font(.footnote.bold()).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(status + ", " + state)
        .accessibilityHint(expanded
            ? cabinText("Hide instructions", "説明を閉じます", "隐藏说明", "隱藏說明")
            : cabinText("Show how to start and end Guided Access", "アクセスガイドの開始と終了の手順を表示します",
                        "显示如何开始和结束引导式访问", "顯示如何開始及結束引導使用模式"))
        .accessibilityIdentifier("settings.guidedAccess")
        .onAppear { active = UIAccessibility.isGuidedAccessEnabled }
        .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.guidedAccessStatusDidChangeNotification)) { _ in
            active = UIAccessibility.isGuidedAccessEnabled
        }
        if expanded {
            instruction("setup", cabinText("In iPad Settings, open Accessibility → Guided Access. Turn it on and set a passcode for ending sessions. It is separate from the MusePad passcode.",
                           "iPadの「設定」→「アクセシビリティ」→「アクセスガイド」をオンにして、終了用のパスコードを設定します。MusePadの設定用パスコードとは別です。",
                           "在 iPad 的“设置”→“辅助功能”→“引导式访问”中开启功能，设置结束会话的密码。该密码与 MusePad 密码分开。",
                           "在 iPad 的「設定」→「輔助使用」→「引導使用模式」中開啟功能，設定結束階段的密碼。此密碼與 MusePad 密碼分開。"))
            instruction("start", cabinText("Return to MusePad. Triple-click the top button or Home button, choose Guided Access and tap Start. Keep touch enabled for room controls.",
                           "MusePadに戻り、トップボタンまたはホームボタンを3回押します。アクセスガイドを選んで「開始」をタップします。部屋を操作できるようタッチは有効にしてください。",
                           "返回 MusePad，连按三次顶部按钮或主屏幕按钮，选择“引导式访问”并轻点“开始”。请保持触控开启以操作房间。",
                           "回到 MusePad，連按三下頂端按鈕或主畫面按鈕，選取「引導使用模式」並點一下「開始」。請保持觸控開啟以操作房間。"))
            instruction("exit", cabinText("To leave, triple-click the same button, authenticate and tap End. On a supervised iPad in Single App Mode, ask the administrator to end it.",
                           "終了するには同じボタンを3回押し、本人確認をして「終了」をタップします。監視対象のiPadでシングルAppモードの場合は、管理者に解除を依頼してください。",
                           "要退出，连按三次同一按钮，验证身份并轻点“结束”。若受监管的 iPad 处于单 App 模式，请联系管理员退出。",
                           "若要離開，連按三下相同按鈕，驗證身分並點一下「結束」。若受監管的 iPad 處於單一 App 模式，請聯絡管理員結束。"))
        }
    }
}
#endif
