#if os(iOS)
import SwiftUI
import UIKit

struct RoomReminderLink: View {
    @EnvironmentObject private var room: RoomController
    var body: some View {
        NavigationLink {
            ReminderSettings(reminders: room.reminders)
        } label: {
            Label(ReminderSettings.title, systemImage: "bell")
                .frame(minHeight: 44)
        }
        .accessibilityIdentifier("settings.reminders")
    }
}

private struct ReminderSettings: View {
    @ObservedObject var reminders: RoomReminders
    @EnvironmentObject private var room: RoomController
    @Environment(\.openURL) private var openURL
    static var title: String { cabinText("Local reminders", "このiPadの通知", "本机提醒", "本機提醒") }

    private func toggle(_ kind: RoomReminderKind) -> some View {
        let enabled = reminders.choices[kind] != nil
        return Toggle(isOn: Binding(get: { reminders.choices[kind] != nil },
                                    set: { value in reminders.set(kind, enabled: value) })) {
            HStack {
                Text(kind.label).fixedSize(horizontal: false, vertical: true)
                if reminders.asking == kind { ProgressView() }
            }
            .frame(minHeight: 44)
        }
        .disabled(!enabled && (reminders.asking != nil || reminders.access == .denied))
        .accessibilityIdentifier("reminders." + kind.rawValue)
    }

    var body: some View {
        Form {
            Section {
                Text(cabinText("Choose what MusePad can show when it is closed. Reminders may appear on the Lock Screen. They omit widget names, requests and messages.",
                               "アプリを閉じているときに受け取る通知を選べます。ロック画面にも表示される場合があります。ウィジェット名、依頼文、メッセージは含みません。",
                               "选择关闭 MusePad 时接收的提醒。提醒可能显示在锁定屏幕上，不含小组件名称、请求或消息。",
                               "選擇關閉 MusePad 時接收的提醒。提醒可能顯示在鎖定畫面，不含小工具名稱、要求或訊息。"))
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
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                    }.accessibilityIdentifier("reminders.settings")
                }
                if reminders.problem {
                    Text(cabinText("Some reminders could not be scheduled. Check notification settings and try again.",
                                   "一部の通知を登録できませんでした。通知設定を確認して再試行してください。",
                                   "部分提醒未能安排。请检查通知设置后重试。", "部分提醒無法排定。請檢查通知設定後再試。"))
                    Button(cabinText("Try again", "再試行", "重试", "重試")) {
                        reminders.synchronize(force: true)
                    }.accessibilityIdentifier("reminders.retry")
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
                Picker(cabinText("Local time", "通知時刻（現地時間）", "当地时间", "當地時間"),
                       selection: Binding(get: { reminders.choices.hour }, set: reminders.chooseHour)) {
                    ForEach(0..<24, id: \.self) { hour in
                        Text((try? RoomMinute("\(hour):00"))?.localized() ?? String(hour)).tag(hour)
                    }
                }
                .pickerStyle(.menu)
                .frame(minHeight: 44)
                .accessibilityIdentifier("reminders.hour")
            } footer: {
                Text(cabinText("Tap the reminder to reach Versions and updates. It does not check for a new version or install software. Your chosen hour stays saved when reminders are off.",
                               "通知をタップすると「バージョンと更新」に進めます。通知だけで確認やインストールは始まりません。オフにしても時刻は保存されます。",
                               "轻点提醒前往“版本和更新”。提醒不会自动检查或安装更新。关闭提醒后仍保留所选时间。",
                               "點一下提醒前往「版本與更新」。提醒不會自動檢查或安裝更新。關閉提醒後仍保留所選時間。"))
            }
        }
        .navigationTitle(Self.title)
        .onAppear { reminders.synchronize(force: true) }
        .onDisappear { reminders.cancelPrompt() }
    }
}

struct GuidedAccessHelp: View {
    @State private var active = UIAccessibility.isGuidedAccessEnabled

    var body: some View {
        DisclosureGroup {
            Text(cabinText("In iPad Settings, open Accessibility → Guided Access. Turn it on and set a passcode for ending sessions. It is separate from the MusePad passcode.",
                           "iPadの「設定」→「アクセシビリティ」→「アクセスガイド」をオンにして、終了用のパスコードを設定します。MusePadの設定用パスコードとは別です。",
                           "在 iPad 的“设置”→“辅助功能”→“引导式访问”中开启功能，设置结束会话的密码。该密码与 MusePad 密码分开。",
                           "在 iPad 的「設定」→「輔助使用」→「引導使用模式」中開啟功能，設定結束階段的密碼。此密碼與 MusePad 密碼分開。"))
            Text(cabinText("Return to MusePad. Triple-click the top button or Home button, choose Guided Access and tap Start. Keep touch enabled for room controls.",
                           "MusePadに戻り、トップボタンまたはホームボタンを3回押します。アクセスガイドを選んで「開始」をタップします。部屋を操作できるようタッチは有効にしてください。",
                           "返回 MusePad，连按三次顶部按钮或主屏幕按钮，选择“引导式访问”并轻点“开始”。请保持触控开启以操作房间。",
                           "回到 MusePad，連按三下頂端按鈕或主畫面按鈕，選取「引導使用模式」並點一下「開始」。請保持觸控開啟以操作房間。"))
            Text(cabinText("To leave, triple-click the same button, authenticate and tap End. On a supervised iPad in Single App Mode, ask the administrator to end it.",
                           "終了するには同じボタンを3回押し、本人確認をして「終了」をタップします。監視対象のiPadでシングルAppモードの場合は、管理者に解除を依頼してください。",
                           "要退出，连按三次同一按钮，验证身份并轻点“结束”。若受监管的 iPad 处于单 App 模式，请联系管理员退出。",
                           "若要離開，連按三下相同按鈕，驗證身分並點一下「結束」。若受監管的 iPad 處於單一 App 模式，請聯絡管理員結束。"))
        } label: {
            LabeledContent(cabinText("Guided Access", "アクセスガイド", "引导式访问", "引導使用模式"),
                           value: active ? cabinText("Active", "実行中", "运行中", "執行中") :
                                cabinText("Inactive", "停止中", "未运行", "未執行"))
                .frame(minHeight: 44)
        }
        .accessibilityIdentifier("settings.guidedAccess")
        .onAppear { active = UIAccessibility.isGuidedAccessEnabled }
        .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.guidedAccessStatusDidChangeNotification)) { _ in
            active = UIAccessibility.isGuidedAccessEnabled
        }
    }
}
#endif
