#if os(iOS)
import Combine
import CoreBluetooth
import SwiftUI
import UIKit

struct RoomSheet: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    let route: RoomOverlay
    var destination: RoomOverlay { room.destination(for: route) }
    var body: some View {
        let screen = RoomReviewTimer.Screen.sheet(room.accessSession)
        NavigationStack {
            Group {
                switch destination {
                case .settings: RoomSettings()
                case .registrationRecovery:
                    if !room.registrationAvailable {
                        Form { RegistrationHelp() }
                            .navigationTitle(cabinText("Check pairing", "登録を確認", "检查配对", "檢查配對"))
                    }
                case .wakeSettings:
                    if let choose = bus.wakeChoiceSettings { choose() }
                    else { RoomSettings() }
                case .memo: MemoEditor()
                case .nextChat: ChatSelection()
                case .updates: VersionPage(releases: room.releases)
                case .setup: PairingSteps(page: room.accessSession)
                case .unlock: AccessGate()
                case .consent:
                    if let request = room.approval {
                        Form {
                            // A long title may be elided by the navigation bar.
                            // Keep the full subject and decision in the form.
                            VStack(alignment: .leading, spacing: 10) {
                                Text(verbatim: request.title).font(.headline)
                                    .accessibilityAddTraits(.isHeader)
                                Text(verbatim: request.message)
                            }.fixedSize(horizontal: false, vertical: true)
                            Text(timerInterval: Date.now...max(Date.now, request.deadline), countsDown: true)
                            Button { room.answerReview(true, id: request.id) } label: {
                                Text(verbatim: request.action).lineLimit(nil)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(minHeight: 44)
                            }.accessibilityIdentifier("consent.accept")
                            Button(cabinText("Deny", "拒否", "拒绝", "拒絕"), role: .destructive) {
                                room.answerReview(false, id: request.id)
                            }.accessibilityIdentifier("consent.decline")
                        }.navigationTitle(request.title)
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if bus.media.inCall {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(role: .destructive, action: bus.endCall) {
                            Image(systemName: "phone.down.fill").foregroundStyle(.red)
                        }.accessibilityLabel(cabinText("End conversation", "会話を終了", "结束对话", "結束對話"))
                    }
                }
                if destination != .memo {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(destination == .settings ? cabinText("Done", "完了", "完成", "完成") : cabinText("Cancel", "キャンセル", "取消", "取消")) {
                            room.dismissReview(screen)
                        }
                        .accessibilityIdentifier("sheet.close")
                        .keyboardShortcut(.cancelAction)
                    }
                }
            }
        }
        .id(destination == .unlock)
        .id(room.registrationAvailable)
        .id(room.accessSession)
        .simultaneousGesture(TapGesture().onEnded { room.reviewInput(on: screen) })
        .simultaneousGesture(DragGesture().onEnded { _ in room.reviewInput(on: screen) })
        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidChangeNotification)) { notice in
            if (notice.object as? UITextField)?.isFirstResponder == true { room.reviewInput(on: screen) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidChangeNotification)) { notice in
            if (notice.object as? UITextView)?.isFirstResponder == true { room.reviewInput(on: screen) }
        }
        .onKeyPress(phases: .down) { _ in
            room.reviewInput(on: screen)
            return .ignored
        }
    }
}

struct RoomSettings: View {
    static var pageTitle: String { cabinText("Settings", "設定", "设置", "設定") }

    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    @Environment(\.openURL) private var openURL
    @State private var verificationFailed = false
    @State private var pairingPage: UUID?
    @State private var accessPage: AccessPage?
    @State private var showingReleases = false
    @State private var showingReminders = false

    enum AccessPage: Hashable {
        case shortcuts, browser

        var title: String {
            switch self {
            case .shortcuts: return cabinText("Voice shortcuts", "音声ショートカット", "语音快捷操作", "語音快捷操作")
            case .browser: return cabinText("Shared browser", "共有ブラウザ", "共享浏览器", "共享瀏覽器")
            }
        }

        @MainActor func destination(in bus: RoomBus) -> (() -> AnyView)? {
            switch self {
            case .shortcuts: return bus.shortcutSettings
            case .browser: return bus.browserSettings
            }
        }
    }

    private var pairingDestination: Binding<UUID?> {
        let shown = pairingPage
        return Binding(get: { pairingPage }, set: { next in
            guard next != shown, shown == pairingPage else { return }
            if let shown { room.leavePairingPage(shown) }
            pairingPage = next
        })
    }

    private func pairingLink(_ title: String) -> some View {
        Button {
            guard !bus.registrationHeldForCall else { return }
            pairingPage = UUID()
        } label: {
            HStack {
                Label(title, systemImage: "link")
                Spacer()
                Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
        .disabled(bus.registrationHeldForCall)
    }

    var body: some View {
        Form {
            if let receipt = LinkRecordingNotice.offlineResult(in: room) {
                Section {
                    Text(verbatim: receipt.message())
                        .fixedSize(horizontal: false, vertical: true)
                        .privacySensitive()
                        .accessibilityIdentifier("settings.recordingReceipt")
                } header: {
                    Text(cabinText("Last call recording submission", "直近の通話記録の提出結果",
                                   "上次通话录音提交结果", "最近一次通話錄音提交結果"))
                }
            }
            Section {
                if !room.registrationAvailable {
                    RegistrationHelp()
                } else {
                    HStack(spacing: 12) {
                        Image(systemName: room.local ? "ipad.landscape" : "checkmark.circle.fill")
                            .font(.title2).foregroundStyle(CabinPaint.action)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(room.local ? "MusePad" : bus.link.name).font(.headline)
                            Text(bus.link.status.caption).foregroundStyle(.secondary).font(.subheadline)
                        }
                    }
                    if bus.registrationHeldForCall { RegistrationCallHelp() }
                    if room.local {
                        pairingLink(cabinText("Pair Muse", "Museと接続", "配对 Muse", "配對 Muse"))
                            .accessibilityIdentifier("settings.pair")
                    } else {
                        Button(cabinText("Reconnect", "再接続", "重新连接", "重新連線"), action: bus.reconnect)
                        if let upload = bus.fileTransfer { upload() }
                        pairingLink(cabinText("Manage pairing", "ペアリングを管理", "管理配对", "管理配對"))
                        RegistrationRemoval(recovery: false, repeatPairing: true)
                        RegistrationRemoval(recovery: false)
                    }
                    if bus.link.tokenSuffix != nil {
                        Label(cabinText("SDK token saved", "SDKトークンは保存済みです",
                                "SDK 令牌已保存", "SDK 權杖已儲存"), systemImage: "checkmark.shield")
                    }
                }
            } header: {
                Text(cabinText("Muse connection", "Museとの接続", "Muse 连接", "Muse 連線"))
            }
            if room.registrationAvailable {
                Section {
                    if bus.link.owner != nil, bus.switchChat != nil {
                        NavigationLink { ChatSelection() } label: {
                            Label(cabinText("Chat destination", "会話の保存先", "对话目标", "對話目標"), systemImage: "bubble.left.and.bubble.right")
                        }
                    }
                    setting(cabinText("Conversation", "会話", "对话", "對話"), "waveform", bus.mediaSettings)
                    accessLink(.shortcuts, symbol: "mic")
                        .accessibilityIdentifier("settings.shortcuts")
                    setting(cabinText("Music", "ミュージック", "音乐", "音樂"), "music.note", bus.musicSettings)
                    setting(cabinText("Phone", "スマートフォン", "手机", "手機"), "iphone", bus.phoneSettings)
                    accessLink(.browser, symbol: "safari")
                        .accessibilityIdentifier("settings.browser")
                    Toggle(cabinText("Lock microphone", "マイクをロック", "锁定麦克风", "鎖定麥克風"), isOn: $room.muted)
                        .accessibilityIdentifier("settings.mute")
                } header: {
                    Text(cabinText("Conversation and access", "会話とアクセス", "对话和访问权限", "對話與存取權限"))
                } footer: {
                    Text(cabinText("The lock stops microphone capture until you turn it off.",
                                   "ロックを解除するまでマイクの使用を停止します。", "锁定后，麦克风会停止采集声音，直到你关闭锁定。", "鎖定後，麥克風會停止收音，直到你解除鎖定。"))
                }
                Section {
                    RoomLightPicker()
                    setting(cabinText("Backdrops and widgets", "背景とウィジェット",
                            "背景和小组件", "背景與小工具"), "photo.on.rectangle", bus.contentSettings)
                    Toggle(cabinText("Allow Muse and voice shortcuts to adjust brightness", "Museと音声ショートカットによる明るさの変更を許可",
                            "允许 Muse 和语音快捷操作调整亮度", "允許 Muse 與語音快捷操作調整亮度"),
                           isOn: Binding(get: { room.brightnessAllowed }, set: { value in
                        if !value {
                            room.brightnessAllowed = false
                            room.restoreBrightness()
                        } else {
                            let session = room.accessSession
                            Task {
                                let confirmed = await bus.authorizeOwner?() ?? false
                                guard confirmed, room.foreground, room.registrationAvailable,
                                      room.settingsAllowed, room.accessSession == session, room.overlay != nil else {
                                    verificationFailed = true
                                    return
                                }
                                room.brightnessAllowed = true
                            }
                        }
                    }))
                    if verificationFailed {
                        Text(cabinText("Verify with your iPad or set a settings passcode first.",
                                       "iPadで本人確認を行うか、先に設定用パスコードを作成してください。",
                                       "请先通过 iPad 验证身份，或设置用于保护设置的密码。", "請先透過 iPad 驗證身分，或設定用來保護設定的密碼。"))
                            .foregroundStyle(.secondary)
                    }
                    if room.showRestore {
                        Button(cabinText("Restore brightness", "明るさを元に戻す", "恢复亮度", "恢復亮度"), action: room.restoreBrightness)
                    }
                    Picker(cabinText("Rest after", "自動休止", "自动休息时间", "自動休息時間"), selection: $room.sleepMinutes) {
                        Text(cabinText("Never", "なし", "从不", "永不")).tag(0)
                        ForEach([5, 10, 30, 60], id: \.self) { minutes in
                            Text(cabinText("\(minutes) min", "\(minutes)分", "\(minutes) 分钟", "\(minutes) 分鐘")).tag(minutes)
                        }
                    }
                    Toggle(cabinText("Keep room awake", "部屋の表示を維持", "保持房间唤醒", "保持房間喚醒"), isOn: $room.keepAwake)
                    GuidedAccessHelp()
                    Button { room.sleep(manual: true) } label: {
                        Label(cabinText("Rest now", "今すぐ休止", "立即休息", "立即休息"), systemImage: "moon")
                    }
                    .accessibilityIdentifier("settings.rest")
                } header: {
                    Text(cabinText("Display", "表示", "显示", "顯示"))
                } footer: {
                    let limit = RoomReviewTimer.minutes(for: room.sleepMinutes)
                    Text(cabinText("Settings close after \(limit) minutes of inactivity.",
                                   "操作がないと、\(limit)分後に設定を閉じます。", "连续 \(limit) 分钟没有操作后，设置会自动关闭。", "連續 \(limit) 分鐘沒有操作後，設定會自動關閉。"))
                    Text(cabinText("Day and night switch at 6 AM and 6 PM. Keep room awake prevents automatic locking while the room is visible. After a restart, open MusePad again.",
                                   "自動の場合は6時と18時に切り替わります。「部屋の表示を維持」は部屋を表示中の自動ロックを防ぎます。再起動後はMusePadを開き直してください。",
                                   "自动模式会在早上 6 点和晚上 6 点切换。“保持房间唤醒”可在房间显示时防止自动锁定。重新启动后请再次打开 MusePad。",
                                   "自動模式會在早上 6 點和晚上 6 點切換。「保持房間喚醒」可在房間顯示時防止自動鎖定。重新啟動後請再次開啟 MusePad。"))
                }
            }
            Section {
                NavigationLink { PasscodeEditor() } label: {
                    Label(bus.passcodeSet ? cabinText("Change passcode", "パスコードを変更", "更改密码", "更改密碼") :
                            cabinText("Set a passcode", "パスコードを設定", "设置密码", "設定密碼"), systemImage: "lock.shield")
                }.accessibilityIdentifier("settings.passcode")
                if !bus.passcodeSet {
                    Text(cabinText("Anyone with access to this iPad can change these settings.",
                                   "現在、このiPadを操作する人は誰でも設定を変更できます。", "能使用这台 iPad 的人都可以更改这些设置。", "能使用這部 iPad 的人都可以更改這些設定。"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                let versions = cabinText("Versions and updates", "バージョンと更新", "版本和更新", "版本與更新")
                Button { showingReleases = true } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(versions).lineLimit(nil)
                            Text(room.releases.current).font(.subheadline).foregroundStyle(.secondary)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(versions)
                .accessibilityValue(room.releases.current)
                .accessibilityIdentifier("settings.releases")
                if room.registrationAvailable {
                    RoomReminderLink(present: { showingReminders = true })
                }
                Button(cabinText("Open iPad Settings", "iPadの設定を開く", "打开 iPad 设置", "開啟 iPad 設定")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            } header: {
                Text(cabinText("System", "システム", "系统", "系統"))
            } footer: {
                if room.registrationAvailable {
                    Text(cabinText(
                        "To return to the room, ask Siri to open MusePad or use Open App in Shortcuts. Opening MusePad won’t start a conversation.",
                        "部屋に戻るには、Siriに「MusePadを開いて」と頼むか、「ショートカット」の「Appを開く」を使います。開くだけで会話は始まりません。",
                        "要返回房间，请让 Siri 打开 MusePad，或使用“快捷指令”中的“打开 App”。打开 MusePad 不会自动开始对话。",
                        "若要返回房間，請讓 Siri 打開 MusePad，或使用「捷徑」中的「打開 App」。打開 MusePad 不會自動開始對話。"))
                        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    Text(cabinText(
                        "Close these settings. In Shortcuts, run “Show timer controls” or “Show the updates page” under MusePad. When the room is awake and idle, tap the button that appears. Start the timer or check for updates separately.",
                        "この設定を閉じ、「ショートカット」でMusePadの「タイマーの操作画面を表示」か「更新画面を表示」を実行します。待機中の部屋に出るボタンをタップしてください。タイマーの開始や更新の確認は別の操作です。",
                        "关闭此设置页，在“快捷指令”中运行 MusePad 的“显示计时器控制项”或“显示更新页面”。房间唤醒并处于空闲状态时，轻点出现的按钮。启动计时器或检查更新需要另行操作。",
                        "關閉此設定頁，在「捷徑」中執行 MusePad 的「顯示計時器控制項目」或「顯示更新頁面」。房間喚醒且閒置時，點一下出現的按鈕。啟動計時器或檢查更新須另行操作。"))
                        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .navigationDestination(item: pairingDestination) { page in PairingSteps(page: page) }
        // Keep the destination outside the lazy settings row, including when
        // enlarged text causes the form to reuse cells during navigation.
        .navigationDestination(item: $accessPage) { page in
            if let content = page.destination(in: bus) {
                // One title for the row and its destination. Navigation stays
                // outside the form's disabled or temporarily hidden controls.
                content()
                    .navigationTitle(Text(verbatim: page.title))
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
        .navigationDestination(isPresented: $showingReleases) {
            VersionPage(releases: room.releases, inSettings: true)
        }
        .navigationDestination(isPresented: $showingReminders) {
            ReminderSettings(reminders: room.reminders)
        }
        .navigationTitle(Self.pageTitle)
    }

    @ViewBuilder private func accessLink(_ page: AccessPage, symbol: String) -> some View {
        if page.destination(in: bus) != nil {
            Button { accessPage = page } label: {
                HStack {
                    Label(page.title, systemImage: symbol)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: page.title))
        }
    }

    @ViewBuilder private func setting(_ label: String, _ symbol: String, _ page: (() -> AnyView)?) -> some View {
        if let page {
            NavigationLink { page().navigationTitle(label) } label: {
                Label(label, systemImage: symbol)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct RoomLightPicker: View {
    @EnvironmentObject var room: RoomController
    @Environment(\.dynamicTypeSize) private var typography
    @Environment(\.horizontalSizeClass) private var widthClass

    var body: some View {
        let title = cabinText("Lighting", "部屋の明るさ", "照明", "照明")
        let picker = Picker(title, selection: $room.light) {
            Text(cabinText("Auto", "自動", "自动", "自動")).tag(CabinLight.automatic)
            Text(cabinText("Day", "昼", "白天", "白天")).tag(CabinLight.day)
            Text(cabinText("Night", "夜", "夜晚", "夜晚")).tag(CabinLight.night)
        }
        .accessibilityIdentifier("settings.light")
        if typography.isAccessibilitySize || widthClass == .compact {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).accessibilityHidden(true)
                picker.labelsHidden().pickerStyle(.menu).frame(minHeight: 44)
            }
        } else {
            picker.pickerStyle(.segmented)
        }
    }
}

private var eraseWarning: String {
    cabinText("This removes the pairing, token, chats, room media, memo, widgets, phone data and browsing sessions from this iPad. Remote copies may remain.",
              "ペアリング、トークン、会話、部屋の画像と動画、メモ、ウィジェット、電話情報、閲覧セッションをこのiPadから消去します。接続先のデータは残る場合があります。",
              "这会从这台 iPad 移除配对、令牌、对话、房间媒体、备忘、小组件、手机数据和浏览会话。远程副本可能仍会保留。", "這會從這部 iPad 移除配對、權杖、對話、房間媒體、備忘、小工具、手機資料和瀏覽工作階段。遠端副本可能仍會保留。")
}

private var verificationHelp: String {
    cabinText("Verify access with your iPad or set a settings passcode, then try again.",
              "iPadで本人確認するか、設定用パスコードを作成してから再度お試しください。", "请先通过 iPad 验证身份，或设置用于保护设置的密码后重试。", "請先透過 iPad 驗證身分，或設定用來保護設定的密碼後重試。")
}

private var registrationBusy: String {
    cabinText("Wait for the conversation or recording to finish, then review the change again.",
              "通話の終了処理や録音が終わってから、もう一度変更を確認してください。", "请等待对话或录音结束，再次确认更改。", "請等候對話或錄音結束後，再次確認更改。")
}

extension RoomBus {
    var registrationHeldForCall: Bool { phoneBusy || conditions.phoneBusy || phoneCardVisible }
}

/// A call can start and end between two screen updates. The old decision
/// must stay invalid even when the owner returns to the same settings page.
@MainActor final class RegistrationCallCheck {
    private var observation: AnyCancellable?
    private(set) var interrupted = false

    init(_ bus: RoomBus) {
        observation = bus.$phoneBusy.merge(with: bus.$phoneCardVisible, bus.$conditions.map(\.phoneBusy))
            .sink { [weak self] active in
                if active { self?.interrupted = true }
            }
    }

    func permits(_ bus: RoomBus) -> Bool { !interrupted && !bus.registrationHeldForCall }
}

struct RegistrationCallHelp: View {
    var language: CabinLanguage = .current

    var message: String {
        let reason = language.select(
            "During a phone call, you can’t save a token, pair with Muse or change the registration.",
            "電話の通話中は、トークンの保存、Museとのペアリング、登録の変更ができません。",
            "电话通话期间，无法保存令牌、与 Muse 配对或更改注册信息。",
            "電話通話期間，無法儲存權杖、與 Muse 配對或變更註冊資訊。")
        let retry = language.select(
            "Then try again. Pairing won’t restart automatically.",
            "その後、もう一度操作してください。ペアリングは自動で再開しません。",
            "之后，请再试一次。配对不会自动重新开始。",
            "之後請再試一次。配對不會自動重新開始。")
        return [reason, RoomBus.callRecoveryHelp(in: language), retry].joined(separator: "\n")
    }

    var body: some View {
        Text(verbatim: message)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("setup.phoneCall")
    }
}

private struct RegistrationHelp: View {
    @EnvironmentObject var bus: RoomBus

    var body: some View {
        if let ticket = bus.link.removalTicket {
            Label(cabinText("Removal of the registration and local data is incomplete. Unlock this iPad, free up storage and retry.",
                            "登録と端末内データの消去が完了していません。iPadのロックを解除し、空き容量を確保して再試行してください。",
                            "注册信息和本机数据尚未完全移除。请解锁这台 iPad，腾出储存空间后重试。", "註冊資訊和本機資料尚未完全移除。請解鎖這部 iPad，騰出儲存空間後重試。"),
                  systemImage: "lock.shield")
            Button(cabinText("Retry removal", "消去を再試行", "重试移除", "重試移除")) { bus.retryRemoval(ticket) }
                .disabled(!bus.canRetryRemoval(ticket))
                .accessibilityIdentifier("setup.retryRemoval")
        } else {
            let corrupt = bus.link.vaultAccess == .corrupt
            Label(corrupt
                  ? cabinText("The saved registration is damaged. Check again before you decide to reset it.",
                              "登録情報が破損しています。初期化を決める前に、もう一度読み込みをお試しください。", "保存的注册信息已损坏。请再次检查后再决定是否重置。", "已儲存的註冊資訊已損壞。請再次檢查後再決定是否重設。")
                  : cabinText("Saved settings are unavailable. Unlock this iPad and check again before making changes.",
                              "登録情報を読み込めません。変更する前に、iPadのロックを解除して再読み込みしてください。",
                              "无法读取保存的设置。更改前请解锁这台 iPad 并重新检查。", "無法讀取已儲存的設定。更改前請解鎖這部 iPad 並重新檢查。"),
                  systemImage: "lock.shield")
            Button(cabinText("Check registration again", "登録情報を再読み込み", "重新检查注册信息", "重新檢查註冊資訊"), action: bus.reconnect)
                .accessibilityIdentifier("setup.retryRegistration")
            if corrupt { RegistrationRemoval(recovery: true) }
        }
    }
}

private struct RegistrationRemoval: View {
    @EnvironmentObject var bus: RoomBus
    let recovery: Bool
    var repeatPairing = false
    private var request: LinkRegistrationRequest {
        if repeatPairing { return .pairAgain }
        return recovery ? .recover : .remove
    }
    private var buttonName: String {
        if repeatPairing { return cabinText("Pair again with the same account", "同じ本人で再登録", "使用同一账户重新配对", "使用同一帳號重新配對") }
        if bus.link.status == .damaged { return cabinText("Erase all saved data", "保存データをすべて消去", "抹掉所有已保存的数据", "清除所有已儲存的資料") }
        return recovery ? cabinText("Review registration reset", "登録情報の初期化を確認", "查看重置注册的影响", "檢視重設註冊的影響")
                        : cabinText("Remove account", "アカウントを解除", "移除账户", "移除帳號")
    }
    private var question: String {
        if repeatPairing { return cabinText("Reset this pairing?", "現在の登録をやり直しますか？", "要重置此配对吗？", "要重設此配對嗎？") }
        return recovery ? cabinText("Erase and set up again?", "消去して設定をやり直しますか？", "要抹掉并重新设置吗？", "要清除並重新設定嗎？")
                        : cabinText("Remove this account?", "このアカウントを解除しますか？", "要移除此账户吗？", "要移除此帳號嗎？")
    }
    private var warning: String {
        guard repeatPairing else { return eraseWarning }
        return cabinText(
            "This removes the current pairing and its local data now. Only the chat list and selection can return after pairing with the same personal token and verified destination. Enter your token again and start pairing when ready.",
            "今の登録とこの端末の個人データを消去します。会話の一覧と選択だけは、同じ本人のトークンと接続先を再確認できた場合に戻ります。トークンを再入力し、準備ができたらペアリングを開始してください。",
            "这会立即移除当前配对及其本机数据。只有使用相同的个人令牌和已验证的连接目标重新配对，才有可能恢复对话列表和所选对话。准备好后，请重新输入令牌并开始配对。",
            "這會立即移除目前的配對及其本機資料。只有使用相同的個人權杖和已驗證的連線目標重新配對，才可能復原對話列表和所選對話。準備好後，請重新輸入權杖並開始配對。")
    }
    @State private var checking: UUID?
    @State private var review: LinkRegistrationReview?
    @State private var callCheck: RegistrationCallCheck?
    @State private var confirming = false
    @State private var error: String?

    var body: some View {
        Button(role: .destructive) {
            guard !bus.registrationHeldForCall, let prepare = bus.reviewRegistration else { return }
            let check = RegistrationCallCheck(bus)
            let attempt = UUID()
            checking = attempt
            error = nil
            Task {
                defer { if checking == attempt { checking = nil } }
                guard checking == attempt, check.permits(bus), !Task.isCancelled else { return }
                do {
                    let choice = try await prepare(request)
                    guard checking == attempt, check.permits(bus), !Task.isCancelled else {
                        bus.cancelRegistration(choice)
                        return
                    }
                    callCheck = check
                    review = choice
                    confirming = true
                } catch LinkFailure.busy {
                    if checking == attempt, check.permits(bus) { self.error = registrationBusy }
                } catch {
                    if checking == attempt, check.permits(bus) { self.error = verificationHelp }
                }
            }
        } label: {
            Text(buttonName)
        }
        .disabled(checking != nil || bus.reviewRegistration == nil || bus.registrationHeldForCall)
        .accessibilityIdentifier(repeatPairing ? "settings.pairAgain" : recovery ? "setup.reviewRecovery" : "settings.reviewRemoval")
        .alert(question, isPresented: $confirming, presenting: review) { choice in
            Button(cabinText("Cancel", "キャンセル", "取消", "取消"), role: .cancel) {
                if review == choice { dismiss() }
            }
            Button(repeatPairing ? cabinText("Reset pairing", "再登録の準備をする", "重置配对", "重設配對") :
                   recovery ? cabinText("Erase registration and data", "登録とデータを消去", "抹掉注册信息和数据", "清除註冊資訊和資料") :
                              cabinText("Remove", "解除", "移除", "移除"), role: .destructive) {
                guard choice == review else { return }
                guard callCheck?.permits(bus) == true, let erase = bus.unpair else { dismiss(); return }
                callCheck = nil
                review = nil
                do { try erase(choice, true) }
                catch LinkFailure.busy { self.error = registrationBusy }
                catch {
                    self.error = cabinText("Couldn’t complete removal. Check your registration again.",
                                           "消去を完了できませんでした。登録情報を再読み込みしてください。", "无法完成移除。请重新检查注册信息。", "無法完成移除。請重新檢查註冊資訊。")
                }
            }.accessibilityIdentifier(repeatPairing ? "setup.confirmPairAgain" : "setup.confirmRemoval")
        } message: { _ in
            Text(warning)
        }
        .onChange(of: bus.conditions.foreground) { _, active in
            if !active { dismiss() }
        }
        .onChange(of: bus.registrationHeldForCall) { _, held in
            if held { checking = nil; dismiss(); error = nil }
        }
        .onDisappear { checking = nil; dismiss() }
        if let error, !bus.registrationHeldForCall { Text(error).foregroundStyle(.red) }
    }

    private func dismiss() {
        if let review { bus.cancelRegistration(review) }
        callCheck = nil
        review = nil
        confirming = false
    }
}

private var registrationTiming: String {
    cabinText("The room changes owners when this iPad saves your Muse registration. That can happen before your phone confirms pairing or Muse reconnects. Only a cancellation or failure before that save leaves the data intact.",
              "このiPadにMuseの登録を保存すると、部屋の所有者が切り替わります。スマートフォンの完了表示や通信の復旧より前の場合もあります。中止や失敗でデータが残るのは、登録を保存する前だけです。",
              "这台 iPad 保存 Muse 注册信息时会更换房间所有者。这可能发生在手机确认配对或 Muse 重新连接之前。只有在保存前取消或失败，原有数据才会完整保留。",
              "這部 iPad 儲存 Muse 註冊資訊時會更換房間擁有者。這可能發生在手機確認配對或 Muse 重新連線之前。只有在儲存前取消或失敗，原有資料才會完整保留。")
}

/// The confirmation is single-use, including failed starts. No local media is
/// removed here. Content replaces its private archive only on owner admission.
@MainActor final class PairingReview {
    private(set) var id: UUID?
    private(set) var contents = OfflineRoomContents.unknown
    private var revision: UUID?
    private var callCheck: RegistrationCallCheck?
    var needsConfirmation: Bool { contents != .empty }

    var warning: String {
        let scope: String
        switch contents {
        case .memo:
            scope = cabinText("Switching owners erases this room’s offline memo.",
                              "所有者が切り替わると、オフラインのメモを消去します。", "更换所有者会抹掉此房间的离线备忘。", "更換擁有者會清除此房間的離線備忘。")
        case .media:
            scope = cabinText("Switching owners erases this room’s copies of imported photos and videos. Original files stay where you saved them.",
                              "所有者が切り替わると、この部屋に取り込んだ写真・動画のコピーを消去します。元のファイルは残ります。",
                              "更换所有者会抹掉导入此房间的照片和视频副本。原始文件会保留在原来的位置。", "更換擁有者會清除匯入此房間的照片和影片副本。原始檔案會保留在原來的位置。")
        case .memoAndMedia:
            scope = cabinText("Switching owners erases this room’s offline memo and copies of imported photos and videos. Original files stay where you saved them.",
                              "所有者が切り替わると、オフラインのメモと、この部屋に取り込んだ写真・動画のコピーを消去します。元のファイルは残ります。",
                              "更换所有者会抹掉此房间的离线备忘以及导入的照片和视频副本。原始文件会保留在原来的位置。", "更換擁有者會清除此房間的離線備忘以及匯入的照片和影片副本。原始檔案會保留在原來的位置。")
        case .unknown:
            scope = cabinText("We couldn’t verify this room’s contents. Switching owners erases any offline room data, including the memo and copies of imported photos and videos. Original files stay where you saved them.",
                              "部屋の保存内容を確認できません。所有者が切り替わると、メモや写真・動画のコピーを含むオフラインのデータを消去します。元のファイルは残ります。",
                              "无法核实此房间的内容。更换所有者会抹掉所有离线房间数据，包括备忘以及导入的照片和视频副本。原始文件会保留在原来的位置。",
                              "無法確認此房間的內容。更換擁有者會清除所有離線房間資料，包括備忘以及匯入的照片和影片副本。原始檔案會保留在原來的位置。")
        case .empty: return ""
        }
        var paragraphs = [scope, registrationTiming]
        if contents != .media {
            paragraphs.append(cabinText("To copy the memo first, cancel, close setup and open Widgets → Memo → Edit.",
                                        "メモを控えるには、キャンセルして設定を閉じ、ウィジェットの「メモ」から「編集」を開いてください。",
                                        "如需先复制备忘，请取消并关闭设置向导，打开“小组件”→“备忘”→“编辑”。", "如需先拷貝備忘，請取消並關閉設定精靈，開啟「小工具」→「備忘」→「編輯」。"))
        }
        return paragraphs.joined(separator: "\n\n")
    }

    private func available(_ bus: RoomBus) -> Bool {
        !bus.registrationHeldForCall && bus.conditions.foreground && bus.conditions.modal && bus.conditions.authorized &&
            bus.link.vaultAccess == .ready && bus.link.owner == nil && bus.link.status == .unpaired &&
            bus.link.tokenSuffix != nil && bus.startPairing != nil && !bus.pairingAccess.waitingPermission
    }

    func request(in bus: RoomBus) -> Bool {
        id = available(bus) ? UUID() : nil
        callCheck = id == nil ? nil : RegistrationCallCheck(bus)
        revision = bus.pairingAccess.revision
        contents = id == nil ? .unknown : bus.offlineContents()
        return id != nil
    }

    func cancel() { id = nil; callCheck = nil }

    func confirm(_ decision: UUID, in bus: RoomBus, eraseApproved: Bool) async throws {
        guard id == decision else { throw CancellationError() }
        let allowed = callCheck?.permits(bus) == true
        cancel()
        guard allowed, !Task.isCancelled, let revision, revision == bus.pairingAccess.revision,
              available(bus), let start = bus.startPairing,
              bus.offlineContents() == contents, !needsConfirmation || eraseApproved else {
            throw CancellationError()
        }
        try start(.init(revision: revision, contents: contents))
    }
}

/// Options and completion are for one verified registration. Resolve the page
/// before drawing it, since a reset can finish between two SwiftUI updates.
enum PairingStep: Equatable {
    case token, bluetooth, controls(String), complete(String)

    var number: Int {
        switch self {
        case .token: return 1
        case .bluetooth: return 2
        case .controls: return 3
        case .complete: return 4
        }
    }

    func resolved(in link: RoomLinkState) -> Self {
        guard link.registrationVerified else { return .token }
        switch self {
        case .token: return .token
        case .bluetooth:
            if let owner = link.verifiedMediaOwner { return .controls(owner) }
            guard link.owner == nil, link.tokenSuffix != nil,
                  link.status == .unpaired || link.status == .enrolling else { return .token }
            return .bluetooth
        case .controls(let owner), .complete(let owner):
            return link.verifiedMediaOwner == owner ? self : .token
        }
    }

    @MainActor func accepts(_ action: Self, in room: RoomController, session: UUID) -> Bool {
        guard room.foreground, room.registrationAvailable, room.settingsAllowed,
              session == room.accessSession, let route = room.overlay else { return false }
        let sheet = room.destination(for: route)
        return (sheet == .settings || sheet == .setup) && resolved(in: room.bus.link) == action
    }

    func continued(in link: RoomLinkState) -> Self {
        switch self {
        case .token:
            guard link.tokenSuffix != nil else { return .token }
            return Self.bluetooth.resolved(in: link)
        case .controls(let owner): return Self.complete(owner).resolved(in: link)
        default: return resolved(in: link)
        }
    }

    // Phone and browser state are separate from the offline memo and media.
    // Even an empty room needs this notice before each new attempt.
    func startNotice(in link: RoomLinkState, waiting: Bool) -> String? {
        guard !waiting, link.status == .unpaired, resolved(in: link) == .bluetooth else { return nil }
        let transfer = cabinText("Your existing iPhone link, phone data in MusePad and Shared browser sign-ins won’t carry over. Set up the optional MusePad iPhone helper after pairing with Muse.",
                                 "未接続時のiPhone連携、MusePad内の電話データ、共有ブラウザのログイン状態は引き継がれません。補助アプリのiPhone版MusePadは、Museとのペアリング後に登録することをおすすめします。",
                                 "原有的 iPhone 连接、MusePad 中的手机数据和共享浏览器登录状态都不会保留。与 Muse 配对后，可重新设置选用的 MusePad iPhone 助手。",
                                 "原有的 iPhone 連線、MusePad 中的手機資料和共享瀏覽器登入狀態都不會保留。與 Muse 配對後，可重新設定選用的 MusePad iPhone 輔助程式。")
        return transfer + "\n\n" + registrationTiming
    }
}

/// Local reminders can be enabled even when the room has no memo or media.
/// Show this before pairing even if no erasure alert is needed.
struct PairingReminderNotice: View {
    var language: CabinLanguage = .current

    var message: String {
        language.select(
            "When this iPad saves your Muse registration, any running timer continues. MusePad turns off local reminders and cancels pending alerts, including “Timer finished”. Choose reminders again in MusePad under Settings → Local reminders.",
            "このiPadにMuseの登録を保存しても、実行中のタイマーは続きます。「タイマー終了」などの通知はすべてオフになり、通知の予約も解除されます。登録後にMusePadの「設定」→「このiPadの通知」で選び直してください。",
            "这台 iPad 保存 Muse 注册信息时，运行中的计时器会继续倒计时。MusePad 会关闭已选的本机提醒，并取消已安排的提醒，包括计时结束提醒。注册后，请在 MusePad 的“设置”→“本机提醒”中重新选择。",
            "這部 iPad 儲存 Muse 註冊資訊時，執行中的計時器會繼續倒數。MusePad 會關閉已選的本機提醒，並取消已排定的提醒，包括計時結束提醒。註冊後，請在 MusePad 的「設定」→「本機提醒」中重新選擇。")
    }

    var body: some View {
        Text(message)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("setup.reminderNotice")
    }
}

/// A tap belongs to the sheet and attempt that were visible together.
/// The same Settings sheet can present several different pairing pages.
@MainActor struct PairingPageAction {
    private let session: UUID
    private let revision: UUID
    private let decision: UUID?
    private let step: PairingStep
    private let status: LinkStatus
    private let owner: String?

    init(_ step: PairingStep, in room: RoomController, review: PairingReview) {
        self.step = step
        session = room.accessSession
        revision = room.bus.pairingAccess.revision
        decision = review.id
        status = room.bus.link.status
        owner = room.bus.link.owner
    }

    func current(_ selected: PairingStep, in room: RoomController, review: PairingReview) -> Bool {
        step == selected && (step == .token || step == .bluetooth) &&
            step.accepts(step, in: room, session: session) && room.resting == .awake &&
            !room.deciding && !room.bus.browserVisible && room.bus.link.owner == owner &&
            room.bus.link.status == status && room.bus.pairingAccess.revision == revision && review.id == decision
    }

    func returnToRoom(from selected: PairingStep, in room: RoomController, review: PairingReview,
                      discardDraft: () -> Void) {
        guard current(selected, in: room, review: review) else { return }
        review.cancel()
        discardDraft()
        // Dismissing this session synchronously retires both the active radio
        // and any hold for the system prompt, before the sheet animates away.
        room.dismissReview(.sheet(session))
    }
}

struct PairingOfflineOption: View {
    let stopping: Bool
    var language: CabinLanguage = .current
    let action: () -> Void

    var explanation: String {
        language.select("Open Widgets in the room to use Memo or Timer offline without Bluetooth. Your token stays saved on this iPad.",
                        "Bluetoothを許可しなくても、部屋の「ウィジェット」でメモやタイマーをオフラインで使えます。保存済みのトークンはこのiPadに残ります。",
                        "无需允许使用蓝牙。回到房间，打开“小组件”即可离线使用备忘和计时器。令牌会保留在这台 iPad 上。",
                        "無須允許使用藍牙。回到房間，開啟「小工具」即可離線使用備忘和計時器。權杖會保留在這部 iPad 上。")
    }

    var title: String {
        stopping ? language.select("Stop pairing and return to the room", "ペアリングを停止して部屋に戻る",
                                   "停止配对并返回房间", "停止配對並返回房間")
                 : language.select("Use the room without pairing", "接続せずに部屋を使う",
                                   "暂不配对，直接使用房间", "暫不配對，直接使用房間")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(explanation)
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("setup.offlineHelp")
            Button(action: action) {
                Text(title)
                    .multilineTextAlignment(.leading)
                    .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("setup.defer")
        }
        .accessibilityElement(children: .contain)
    }
}

/// SwiftUI's disappearance callback can follow the animation. Revoke at
/// UIKit's transition start as well, including a sheet drag or edge swipe.
/// A canceled gesture may show the page again, but requires a fresh start.
@MainActor struct PairingTransition: UIViewControllerRepresentable {
    let room: RoomController
    let page: UUID
    let session: UUID
    var visibility: (Bool) -> Void = { _ in }

    final class Observer: UIViewController {
        var entered: () -> Void = {}
        var leaving: () -> Void = {}

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            entered()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            var container: UIViewController? = self
            while let current = container {
                if current.isMovingFromParent || current.isBeingDismissed ||
                    current.transitionCoordinator?.isInteractive == true {
                    leaving()
                    return
                }
                container = current.parent
            }
            if UIApplication.shared.applicationState == .active { leaving() }
        }
    }

    func makeUIViewController(context: Context) -> Observer { observer() }

    func observer() -> Observer {
        let observer = Observer()
        observer.entered = { [weak room, page, session, visibility] in
            room?.showPairingPage(page, session: session)
            visibility(true)
        }
        observer.leaving = { [weak room, page, visibility] in
            room?.leavePairingPage(page)
            visibility(false)
        }
        return observer
    }

    func updateUIViewController(_ observer: Observer, context: Context) {}
}

struct PairingTokenLinks: View {
    var language: CabinLanguage = .current
    @Environment(\.dynamicTypeSize) private var typography
    @Environment(\.horizontalSizeClass) private var widthClass

    private var hint: String {
        language.select("Opens a web page.", "ウェブページが開きます。", "打开网页。", "開啟網頁。")
    }

    var terms: Page {
        Page(title: language.select("Review SDK terms", "SDK利用規約を確認", "查看 SDK 条款", "檢視 SDK 條款"),
             destination: URL(string: "https://gadgets.muse.ai/sdk-terms")!, identifier: "setup.sdkTerms", hint: hint)
    }

    var token: Page {
        Page(title: language.select("Get your personal SDK token", "自分のSDKトークンを取得",
                                    "获取个人 SDK 令牌", "取得個人 SDK 權杖"),
             destination: URL(string: "https://gadgets.muse.ai/settings/sdk-tokens")!, identifier: "setup.getToken", hint: hint)
    }

    var body: some View {
        let layout = typography.isAccessibilitySize || widthClass == .compact
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 22))
        layout {
            terms
            token
        }
        .accessibilityElement(children: .contain)
    }

    struct Page: UIViewRepresentable {
        let title: String
        let destination: URL
        let identifier: String
        let hint: String
        @ScaledMetric(relativeTo: .body) var pointSize: CGFloat = 17

        func makeUIView(context: Context) -> Control { Control(frame: .zero) }

        func updateUIView(_ control: Control, context: Context) {
            let open = context.environment.openURL
            control.configure(self, pointSize: pointSize, enabled: context.environment.isEnabled) { open($0) }
        }

        func sizeThatFits(_ proposal: ProposedViewSize, uiView: Control, context: Context) -> CGSize? {
            uiView.fitting(width: proposal.width)
        }

        static func dismantleUIView(_ control: Control, coordinator: ()) { control.retire() }
    }

    // Each destination owns one native accessibility element. A separate
    // SwiftUI activation on a Link can also expose its backing button.
    final class Control: UIControl {
        private let caption = UILabel()
        private var openPage: (() -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isAccessibilityElement = true
            caption.isAccessibilityElement = false
            caption.isUserInteractionEnabled = false
            caption.numberOfLines = 0
            caption.textColor = tintColor
            addSubview(caption)
            addTarget(self, action: #selector(activatePage), for: .touchUpInside)
        }

        required init?(coder: NSCoder) { nil }

        func configure(_ page: Page, pointSize: CGFloat, enabled: Bool, open: @escaping (URL) -> Void) {
            let destination = page.destination
            openPage = { open(destination) }
            isEnabled = enabled
            accessibilityTraits = enabled ? .link : [.link, .notEnabled]
            accessibilityLabel = page.title
            accessibilityIdentifier = page.identifier
            accessibilityHint = page.hint
            if caption.text != page.title || caption.font.pointSize != pointSize {
                caption.text = page.title
                caption.font = .systemFont(ofSize: pointSize)
                invalidateIntrinsicContentSize()
            }
        }

        func fitting(width: CGFloat?) -> CGSize {
            let available = width.flatMap { $0.isFinite ? $0 : nil } ?? caption.intrinsicContentSize.width
            let size = CGSize(width: max(44, available), height: CGFloat.greatestFiniteMagnitude)
            return CGSize(width: size.width, height: max(44, ceil(caption.sizeThatFits(size).height)))
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            caption.frame = bounds
        }

        override func tintColorDidChange() {
            super.tintColorDidChange()
            caption.textColor = tintColor
        }

        override var isHighlighted: Bool {
            didSet { caption.alpha = isHighlighted ? 0.55 : 1 }
        }

        override var canBecomeFocused: Bool { isEnabled }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let activate = isFocused && presses.contains { press in
                if press.type == .select { return true }
                guard let key = press.key, key.modifierFlags.intersection([.control, .alternate, .command]).isEmpty else {
                    return false
                }
                return key.keyCode == .keyboardReturnOrEnter || key.keyCode == .keyboardSpacebar
            }
            if activate { sendActions(for: .touchUpInside) }
            else { super.pressesEnded(presses, with: event) }
        }

        @objc private func activatePage() {
            guard isEnabled else { return }
            openPage?()
        }

        override func accessibilityActivate() -> Bool {
            guard isEnabled, openPage != nil else { return false }
            sendActions(for: .touchUpInside)
            return true
        }

        func retire() {
            openPage = nil
            isEnabled = false
        }
    }
}

struct PairingTokenStatus: View {
    let count: Int
    let valid: Bool
    var language: CabinLanguage = .current
    @Environment(\.dynamicTypeSize) private var typography

    var body: some View {
        let layout = typography.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 10))
        layout {
            Text("\(count) / 48").monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.65)
                .accessibilityIdentifier("setup.tokenCount")
            if valid {
                Label(language.select("Valid format", "形式は正しいです", "格式正确", "格式正確"), systemImage: "checkmark.circle")
                    .foregroundStyle(.green)
            } else if count >= 48 {
                Label(language.select("Invalid format", "形式が正しくありません", "格式错误", "格式錯誤"), systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
            } else {
                Text(language.select("Incomplete", "入力途中です", "未填完", "未填完")).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: 44)
    }
}

/// Explicit buttons in a single scrolling row keep the controls together
/// without relying on Form's row activation. Adding Cancel leaves Save in place.
struct PairingTokenControls: View {
    let count: Int
    let valid: Bool
    let hasInput: Bool
    let canSave: Bool
    let save: () -> Void
    let cancel: () -> Void
    var language: CabinLanguage = .current

    @ViewBuilder private var statusAndSave: some View {
        PairingTokenStatus(count: count, valid: valid, language: language)
        Button(action: save) {
            Text(language.select("Save token", "トークンを保存", "保存令牌", "儲存權杖"))
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canSave)
        .accessibilityIdentifier("setup.save")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 24) { statusAndSave }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) { statusAndSave }
            }
            if hasInput {
                Button(action: cancel) {
                    Text(language.select("Cancel editing", "編集を取り消す", "取消编辑", "取消編輯"))
                        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("setup.cancelEdit")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
    }
}

/// Keep the problem and the path back to the editor in the visible sheet.
/// A Form can defer creating a row until it is scrolled into view.
struct PairingCorrection: View {
    let message: String
    let edit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: message)
                .font(.body.weight(.medium))
                .foregroundStyle(.red)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("setup.error")
            Button(action: edit) {
                Label(cabinText("Edit token", "トークンを訂正", "修改令牌", "修改權杖"), systemImage: "pencil")
                    .font(.headline)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("setup.correct")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 9)
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider() }
    }
}

/// A draft owns its field and outstanding check. Discarding never writes to
/// the saved registration or changes the pairing step.
struct PairingTokenDraft {
    let id = UUID()
    var value = EnrollmentInput.prefix
    var editing = false
    var checking: UUID?

    var hasInput: Bool {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && text != EnrollmentInput.prefix
    }

    var canSave: Bool { hasInput && checking == nil }

    func canContinue(in link: RoomLinkState) -> Bool {
        !hasInput && checking == nil && PairingStep.token.continued(in: link) != .token
    }

    func accepts(_ attempt: UUID, token: String) -> Bool {
        checking == attempt && EnrollmentInput.token(value) == token
    }

    mutating func discard(_ session: UUID) -> Bool {
        guard id == session else { return false }
        self = Self()
        return true
    }
}

/// The protected editor can contain a malformed whole input as well as the
/// continuation of the fixed prefix. The edited range distinguishes replacing
/// the entire field from deleting part of it to the same character count.
struct PairingTokenField: UIViewRepresentable {
    let prompt: String
    @Binding var value: String
    @Binding var editing: Bool
    let submit: () -> Void
    var current: () -> Bool = { true }

    @MainActor final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: PairingTokenField
        private var pendingRange: NSRange?

        init(_ parent: PairingTokenField) { self.parent = parent }

        func textField(_ field: UITextField, shouldChangeCharactersIn range: NSRange,
                       replacementString string: String) -> Bool {
            guard field.delegate === self, parent.current() else { return false }
            pendingRange = range
            return true
        }

        @objc func changed(_ field: UITextField) {
            guard field.delegate === self, parent.current() else { return }
            let old = parent.value
            // If an input source supplied no range, retain the current mode.
            // Only an empty editor can safely assume a whole replacement.
            let range = pendingRange ?? NSRange(location: PairingSteps.editableEntry(old).utf16.count, length: 0)
            pendingRange = nil
            let revised = PairingSteps.revisedEntry(field.text ?? "", replacing: old, range: range)
            let editable = PairingSteps.editableEntry(revised)
            if field.text != editable { field.text = editable }
            parent.value = revised
        }

        func textFieldDidBeginEditing(_ field: UITextField) {
            if field.delegate === self, parent.current(), !parent.editing { parent.editing = true }
        }

        func textFieldDidEndEditing(_ field: UITextField) {
            pendingRange = nil
            if field.delegate === self, parent.current(), parent.editing { parent.editing = false }
        }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            if field.delegate === self, parent.current() { parent.submit() }
            return false
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextField { makeField(coordinator: context.coordinator) }

    func makeField(coordinator: Coordinator) -> UITextField {
        let field = UITextField()
        field.isSecureTextEntry = true
        field.clearsOnBeginEditing = false
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.smartDashesType = .no
        field.smartQuotesType = .no
        field.keyboardType = .asciiCapable
        field.returnKeyType = .done
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.accessibilityIdentifier = "setup.token"
        field.accessibilityLabel = prompt
        field.delegate = coordinator
        field.addTarget(coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        guard current() else { return }
        context.coordinator.parent = self
        field.placeholder = prompt
        field.accessibilityLabel = prompt
        let editable = PairingSteps.editableEntry(value)
        if field.text != editable { field.text = editable }
        if editing && !field.isFirstResponder {
            if field.window != nil { field.becomeFirstResponder() }
            else {
                // Correcting an error may recreate a row while it is being
                // scrolled into view. Do not focus a reused or cancelled row.
                Task { @MainActor [weak field, weak coordinator = context.coordinator] in
                    guard let field, let coordinator, coordinator.parent.current(), coordinator.parent.editing, field.window != nil,
                          field.delegate === coordinator else { return }
                    field.becomeFirstResponder()
                }
            }
        }
        if !editing && field.isFirstResponder { field.resignFirstResponder() }
    }

    static func dismantleUIView(_ field: UITextField, coordinator: Coordinator) {
        field.delegate = nil
        field.removeTarget(coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        if field.isFirstResponder { field.resignFirstResponder() }
        field.text = nil
    }
}

struct PairingSteps: View {
    let page: UUID
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var textSize
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    @State private var selection = PairingStep.token
    private var step: PairingStep { selection.resolved(in: bus.link) }
    @State private var draft = PairingTokenDraft()
    private var value: String { draft.value }
    private var hasInput: Bool { draft.hasInput }
    private var tokenEditor: Binding<String> {
        Binding(get: { value }, set: { next in
            guard next != value else { return }
            // Editing, even if the original characters are entered again,
            // retires the earlier request for confirmation.
            if draft.checking != nil { draft.checking = nil; waiting = false }
            draft.value = next
            error = nil
            cancelTokenReview()
        })
    }

    // The fixed prefix is never editable. A first keystroke, backspace or
    // select-all therefore applies only to the protected continuation.
    static func editableEntry(_ value: String) -> String {
        guard value.hasPrefix(EnrollmentInput.prefix) else { return value }
        return String(value.dropFirst(EnrollmentInput.prefix.count))
    }

    static func revisedEntry(_ raw: String, replacing previous: String, range: NSRange? = nil) -> String {
        let entry = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = EnrollmentInput.prefix
        guard !entry.isEmpty else { return prefix }
        let full = NSRange(location: 0, length: editableEntry(previous).utf16.count)
        if (range ?? full) == full {
            // A complete paste chooses its own mode. Do not repair the head
            // of a malformed 48-character value, or trim an overlong input.
            return entry.count >= 48 ? entry : prefix + entry
        }
        // An edit within a malformed whole cannot turn the remaining letters
        // into a continuation merely by passing through a length of 43.
        return previous.hasPrefix(prefix) ? prefix + entry : entry
    }
    @State private var error: String?
    @State private var waiting = false
    @State private var replacing = false
    @State private var tokenReview: LinkRegistrationReview?
    @State private var tokenCallCheck: RegistrationCallCheck?
    @State private var review = PairingReview()
    @State private var pageVisible = false
    @State private var starting: UUID?
    @State private var confirmingPairing: UUID?
    private var saved: Bool { bus.link.tokenSuffix != nil }

    /// A tall validation message must scroll with the form when pinning it
    /// would occupy the space needed to edit, save or discard the draft.
    static func inlineCorrection(height: CGFloat, textSize: DynamicTypeSize) -> Bool {
        height < 360 || textSize.isAccessibilitySize
    }

    var body: some View {
        GeometryReader { bounds in
            entryPage(inline: Self.inlineCorrection(height: bounds.size.height, textSize: textSize))
        }
    }

    private func correction(_ message: String, scroll: ScrollViewProxy) -> some View {
        let session = draft.id
        return PairingCorrection(message: message) {
            guard draft.id == session, error == message else { return }
            error = nil
            // Only this explicit action returns to the field. A subsequent
            // keyboard event cannot pull the buttons from under the owner.
            scroll.scrollTo("setup.tokenRow", anchor: .center)
            draft.editing = true
        }
    }

    private func entryPage(inline: Bool) -> some View {
        ScrollViewReader { scroll in
            let stopped = step == .bluetooth && bus.link.status == .unpaired &&
                starting == nil && error == nil ? bus.link.pairingDetail : nil
            setupForm(inline: inline, scroll: scroll)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if !bus.registrationHeldForCall, !inline, step == .token, let error {
                        correction(error, scroll: scroll)
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                    if error != nil, inline || step != .token { scroll.scrollTo("setup.error", anchor: .center) }
                }
                .task(id: (inline || step != .token) ? error : nil) {
                    // Wait for the inserted Form row to acquire its frame.
                    // Also covers a hardware keyboard with no hide event.
                    guard let message = error, inline || step != .token else { return }
                    await Task.yield()
                    guard !Task.isCancelled, error == message else { return }
                    scroll.scrollTo("setup.error", anchor: .center)
                }
                .task(id: stopped) {
                    // At larger text sizes Start may be several screens below
                    // the refusal message and the option to use the room.
                    guard let stopped else { return }
                    await Task.yield()
                    guard !Task.isCancelled, pageVisible, step == .bluetooth, error == nil,
                          bus.link.status == .unpaired, bus.link.pairingDetail == stopped else { return }
                    scroll.scrollTo("setup.pairingDetail", anchor: .top)
                }
        }
    }

    private func setupForm(inline: Bool, scroll: ScrollViewProxy) -> some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Text("\(step.number)")
                        .font(.title2.bold().monospacedDigit()).foregroundStyle(CabinPaint.cream)
                        .lineLimit(1).minimumScaleFactor(0.5)
                        .frame(width: 43, height: 43)
                        .background(Circle().fill(CabinPaint.pine))
                    VStack(alignment: .leading, spacing: 7) {
                        Text(heading).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                        ProgressView(value: Double(step.number), total: 4)
                            .accessibilityLabel(cabinText("Setup", "初期設定", "设置向导", "設定精靈"))
                    }
                }
            }
            if bus.link.vaultAccess != .ready {
                Section { RegistrationHelp() }
            } else if bus.registrationHeldForCall, step == .token || step == .bluetooth {
                let shown = PairingPageAction(step, in: room, review: review)
                Section {
                    RegistrationCallHelp()
                    if step == .bluetooth {
                        PairingOfflineOption(stopping: bus.pairingAccess.waitingPermission || bus.link.status == .enrolling) {
                            returnToRoom(shown)
                        }.disabled(!pageVisible)
                    } else {
                        roomButton(shown)
                    }
                }
            } else {
                switch step {
                case .token:
                    token
                    if inline, let error {
                        Section { correction(error, scroll: scroll).id("setup.error") }
                    }
                case .bluetooth: bluetooth
                case .controls(let owner): options(for: owner)
                case .complete(let owner): finish(for: owner)
                }
            }
            if !bus.registrationHeldForCall, step != .token, let error {
                Section {
                    Text(verbatim: error)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("setup.error")
                        .id("setup.error")
                }
            }
        }
        .listSectionSpacing(.compact)
        .background {
            PairingTransition(room: room, page: page, session: room.accessSession) { visible in
                pageVisible = visible
                if !visible { cancelPairingReview() }
            }
            .frame(width: 0, height: 0).allowsHitTesting(false)
        }
        .onAppear {
            room.showPairingPage(page, session: room.accessSession)
            bus.pairingAccess.refreshBluetoothDetail(in: bus, authorization: CBManager.authorization)
            pageVisible = true
        }
        .navigationTitle(cabinText("Pair Muse", "Museと接続", "配对 Muse", "配對 Muse"))
        .alert(cabinText("Replace your token?", "トークンを差し替えますか？", "要替换令牌吗？", "要更換權杖嗎？"),
               isPresented: $replacing, presenting: tokenReview) { choice in
            Button(cabinText("Cancel", "キャンセル", "取消", "取消"), role: .cancel) {
                if tokenReview == choice { cancelTokenReview() }
            }
            Button(cabinText("Replace", "差し替える", "替换", "更換"), role: .destructive) {
                guard pageVisible, step == .token, tokenReview == choice else { return }
                save(choice, approved: true)
            }.accessibilityIdentifier("setup.confirmReplacement")
        } message: { choice in
            Text(!choice.effect.erasesData
                 ? cabinText("This replaces only the saved token. Your offline memo and backdrops stay on this iPad until it saves a new Muse registration.",
                             "保存したトークンだけを差し替えます。このiPadに新しいMuseの登録を保存するまで、オフラインのメモと背景は残ります。",
                             "这只会替换已保存的令牌。在这台 iPad 保存新的 Muse 注册信息之前，离线备忘和背景会保留。", "這只會更換已儲存的權杖。在這部 iPad 儲存新的 Muse 註冊資訊之前，離線備忘和背景會保留。")
                 : eraseWarning)
        }
        .alert(cabinText("Erase offline room data on registration?", "登録時にオフラインの部屋のデータを消去しますか？", "注册时抹掉离线房间数据吗？", "註冊時要清除離線房間資料嗎？"),
               isPresented: pairingAlert, presenting: confirmingPairing) { decision in
            Button(cabinText("Cancel", "キャンセル", "取消", "取消"), role: .cancel) {
                if review.id == decision { review.cancel() }
            }
            Button(cabinText("Pair and erase on registration", "登録時の消去を許可して開始", "配对并在注册时抹掉数据", "配對並在註冊時清除資料"), role: .destructive) {
                beginPairing(decision, eraseApproved: true)
            }.accessibilityIdentifier("setup.confirmPairing")
        } message: { _ in
            Text(review.warning)
        }
        .onChange(of: bus.conditions.foreground) { _, active in
            if !active { cancelPairingReview(); cancelTokenReview() }
        }
        .onChange(of: bus.registrationHeldForCall) { _, held in
            guard held else { return }
            cancelPairingReview()
            cancelTokenReview()
            draft = PairingTokenDraft()
            waiting = false
            error = nil
        }
        .onChange(of: phase) { _, next in
            guard next == .background else { return }
            cancelPairingReview()
            draft = PairingTokenDraft()
            waiting = false
            error = nil
            cancelTokenReview()
        }
        .onChange(of: step) { _, current in
            guard current != selection else { return }
            cancelPairingReview()
            cancelTokenReview()
            draft = PairingTokenDraft()
            waiting = false
            error = nil
            selection = current
        }
        .onDisappear {
            pageVisible = false
            cancelPairingReview()
            draft = PairingTokenDraft()
            waiting = false
            cancelTokenReview()
            room.leavePairingPage(page)
        }
    }

    private var heading: String {
        switch step {
        case .token: return cabinText("Prepare your phone", "スマートフォンを準備", "准备手机", "準備手機")
        case .bluetooth: return cabinText("Find this iPad", "このiPadを見つける", "查找这台 iPad", "尋找這部 iPad")
        case .controls: return cabinText("Choose your controls", "操作方法を選ぶ", "选择控制方式", "選擇控制方式")
        case .complete: return cabinText("Your room is ready", "部屋の準備ができました", "房间已准备就绪", "房間已準備就緒")
        }
    }

    private var secureToken: some View {
        let session = draft.id
        let prompt = cabinText("Paste or type your personal SDK token", "個人用SDKトークンを入力またはペースト",
                               "粘贴或输入个人 SDK 令牌", "貼上或輸入個人 SDK 權杖")
        return VStack(alignment: .leading, spacing: 8) {
            // A nonempty secure field hides its own placeholder. Keep the
            // instruction and boundary visible when iPad masks the contents.
            Text(prompt).font(.headline).fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("setup.tokenPrompt")
            Text(cabinText("We've filled in the first 5 characters. Type the remaining 43 or paste all 48.",
                           "先頭の5文字は入力済みです。残りの43文字を入力するか、48文字すべてを貼り付けてください。",
                           "已填入前 5 个字符。请再输入 43 个字符，或粘贴全部 48 个字符。",
                           "已填入前 5 個字元。請再輸入 43 個字元，或貼上全部 48 個字元。"))
                .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("setup.tokenHint")
            HStack(spacing: 10) {
                Image(systemName: "lock.fill").foregroundStyle(.secondary).accessibilityHidden(true)
                PairingTokenField(prompt: prompt, value: tokenEditor, editing: $draft.editing,
                                  submit: { submitToken(session) }, current: { draft.id == session })
                    .id(session)
                    .privacySensitive()
                    .frame(maxWidth: .infinity, minHeight: 48)
            }
            .padding(.horizontal, 13)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(draft.editing ? Color.accentColor : Color.secondary, lineWidth: draft.editing ? 2 : 1)
                    .allowsHitTesting(false)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .id("setup.tokenRow")
    }

    @ViewBuilder private var token: some View {
        let shown = PairingPageAction(.token, in: room, review: review)
        if bus.link.status == .damaged {
            Section {
                Label(cabinText("This pairing is no longer valid. Save your token and pair this iPad again.",
                                "ペアリングが無効になりました。トークンを保存して、このiPadをもう一度接続してください。",
                                "此配对已失效。请保存令牌并重新配对这台 iPad。", "此配對已失效。請儲存權杖並重新配對這部 iPad。"),
                      systemImage: "exclamationmark.triangle")
                RegistrationRemoval(recovery: false)
            }
        }
        Section {
            Text(cabinText("Sign in to Muse on a separate phone. Both devices need internet access. Bluetooth lets the phone find this iPad during setup.",
                           "別のスマートフォンでMuseにサインインします。両方の端末をインターネットに接続してください。設定中はBluetoothでこのiPadを見つけます。",
                           "请在另一部手机上登录 Muse。两台设备都需要联网。设置时，手机通过蓝牙查找这台 iPad。", "請在另一部手機上登入 Muse。兩部裝置都需要連上網際網路。設定時，手機透過藍牙尋找這部 iPad。"))
                .fixedSize(horizontal: false, vertical: true)
            PairingTokenLinks()
        }
        Section {
            if saved {
                Label(cabinText("Token saved", "トークンは保存済みです", "令牌已保存", "權杖已儲存"), systemImage: "checkmark.shield")
            }
            secureToken
            let session = draft.id
            PairingTokenControls(count: EnrollmentInput.count(value), valid: EnrollmentInput.token(value) != nil,
                                 hasInput: hasInput, canSave: draft.canSave && !waiting,
                                 save: { submitToken(session) }, cancel: { cancelEditing(session) })
        } footer: {
            Text(cabinText("Keep your token private.", "トークンはほかの人に見せないでください。",
                           "请妥善保管令牌。", "請妥善保管權杖。"))
        }
        Section {
            Button(cabinText("Continue", "続ける", "继续", "繼續")) {
                guard pageVisible, !bus.registrationHeldForCall, shown.current(step, in: room, review: review),
                      !waiting, draft.canContinue(in: bus.link) else { return }
                error = nil
                selection = PairingStep.token.continued(in: bus.link)
            }
            .disabled(waiting || !draft.canContinue(in: bus.link))
            .accessibilityIdentifier("setup.continue")
            roomButton(shown)
        }
    }

    private func roomButton(_ shown: PairingPageAction) -> some View {
        Button(room.local ? cabinText("Use the room without pairing", "接続せずに部屋を使う", "暂不配对，直接使用房间", "暫不配對，直接使用房間") :
               cabinText("Return to the room", "部屋に戻る", "返回房间", "返回房間")) { returnToRoom(shown) }
            .disabled(!pageVisible)
            .accessibilityIdentifier("setup.defer")
    }

    private func cancelEditing(_ session: UUID) {
        guard draft.discard(session) else { return }
        waiting = false
        cancelTokenReview()
        error = nil
    }

    private func submitToken(_ session: UUID) {
        guard draft.id == session, pageVisible, !bus.registrationHeldForCall else { return }
        draft.editing = false
        guard draft.canSave, !waiting, step == .token else { return }
        guard let token = EnrollmentInput.token(value) else {
            error = cabinText("Check all 48 characters, starting with mgst_.", "mgst_で始まる48文字すべてを確認してください。",
                    "请检查以 mgst_ 开头的全部 48 个字符。", "請檢查以 mgst_ 開頭的全部 48 個字元。")
            return
        }
        reviewToken(token)
    }

    private func reviewToken(_ token: String) {
        guard let prepare = bus.reviewRegistration else { error = verificationHelp; return }
        cancelTokenReview()
        let check = RegistrationCallCheck(bus)
        let attempt = UUID()
        draft.checking = attempt
        waiting = true
        error = nil
        Task {
            defer {
                if draft.checking == attempt { draft.checking = nil; waiting = false }
            }
            guard !Task.isCancelled, pageVisible, check.permits(bus), draft.accepts(attempt, token: token) else { return }
            do {
                let choice = try await prepare(.token(token))
                guard !Task.isCancelled, pageVisible, check.permits(bus), draft.accepts(attempt, token: token) else {
                    bus.cancelRegistration(choice)
                    return
                }
                tokenCallCheck = check
                if choice.effect.requiresConfirmation {
                    tokenReview = choice
                    replacing = true
                } else { save(choice, approved: false) }
            } catch LinkFailure.busy {
                if draft.checking == attempt, check.permits(bus) { self.error = registrationBusy }
            } catch {
                if draft.checking == attempt, check.permits(bus) { self.error = verificationHelp }
            }
        }
    }

    private func cancelTokenReview() {
        if let tokenReview { bus.cancelRegistration(tokenReview) }
        tokenCallCheck = nil
        tokenReview = nil
        replacing = false
    }

    private func save(_ choice: LinkRegistrationReview, approved: Bool) {
        tokenReview = nil
        let allowed = tokenCallCheck?.permits(bus) == true
        tokenCallCheck = nil
        guard allowed else { bus.cancelRegistration(choice); return }
        guard let token = EnrollmentInput.token(value), let save = bus.saveToken else {
            bus.cancelRegistration(choice)
            error = verificationHelp
            return
        }
        do {
            try save(token, choice, approved)
            draft = PairingTokenDraft()
            waiting = false
            error = nil
        } catch LinkFailure.busy {
            self.error = registrationBusy
        } catch {
            self.error = cabinText("Couldn’t save the token. Check your registration and try again.",
                                   "保存できませんでした。登録情報を確認してやり直してください。", "无法保存令牌。请检查注册信息后重试。", "無法儲存權杖。請檢查註冊資訊後重試。")
        }
    }

    private var pairingAlert: Binding<Bool> {
        let decision = confirmingPairing
        return Binding(get: { confirmingPairing != nil }, set: { visible in
            if !visible, confirmingPairing == decision { confirmingPairing = nil }
        })
    }

    private func cancelPairingReview() {
        review.cancel()
        confirmingPairing = nil
        starting = nil
    }

    private func returnToRoom(_ shown: PairingPageAction) {
        guard pageVisible else { return }
        shown.returnToRoom(from: step, in: room, review: review) {
            starting = nil
            confirmingPairing = nil
            cancelTokenReview()
            draft = PairingTokenDraft()
            waiting = false
        }
    }

    private func beginPairing(_ decision: UUID, eraseApproved: Bool) {
        guard pageVisible, step == .bluetooth, starting == nil, review.id == decision else { return }
        starting = decision
        Task {
            defer { if starting == decision { starting = nil } }
            guard starting == decision, pageVisible, step == .bluetooth else { return }
            do { try await review.confirm(decision, in: bus, eraseApproved: eraseApproved) }
            catch is CancellationError { return }
            catch {
                guard starting == decision, step == .bluetooth else { return }
                // A previous refusal cannot explain a failure that occurred
                // before the new attempt reached the Bluetooth manager.
                if bus.pairingAccess.showingBluetoothDetail(in: bus) {
                    bus.pairingAccess.display(.message(nil), in: bus)
                }
                self.error = bus.link.pairingDetail ?? cabinText("Pairing stopped. Check Bluetooth and retry.",
                                                                 "接続を停止しました。Bluetoothを確認してやり直してください。",
                                                                 "配对已停止。请检查蓝牙并重试。", "配對已停止。請檢查藍牙並重試。")
            }
        }
    }

    @ViewBuilder private var bluetooth: some View {
        let shown = PairingPageAction(.bluetooth, in: room, review: review)
        let pending = starting != nil || bus.pairingAccess.waitingPermission
        Section {
            if let detail = bus.link.pairingDetail {
                Text(detail).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("setup.pairingDetail")
                    .id("setup.pairingDetail")
            }
            PairingOfflineOption(stopping: pending || bus.link.status == .enrolling) { returnToRoom(shown) }
                .disabled(!pageVisible)
        }
        Section {
            Text(cabinText("In Muse on your phone, open Settings → Devices. In developer options, allow community devices. Pair in a private place.",
                           "スマートフォンのMuseで「設定」→「デバイス」を開き、開発者向けオプションでコミュニティデバイスを許可します。周囲に人がいない場所で接続してください。",
                           "请在手机的 Muse 中打开“设置”→“设备”，在开发者选项中允许社区设备。请在私密场所配对。", "請在手機的 Muse 中開啟「設定」→「裝置」，在開發者選項中允許社群裝置。請在私密場所配對。"))
            if let name = bus.link.deviceName { Text(name).font(.title3.monospaced().bold()) }
            Text(cabinText("Start below, then add the matching name in Muse and finish on the phone.",
                           "下のボタンで開始し、Museで同じ名前を追加して、スマートフォンで設定を完了します。",
                           "请在下方开始配对，然后在 Muse 中添加同名设备并在手机上完成操作。", "請在下方開始配對，然後在 Muse 中加入同名裝置並在手機上完成操作。"))
            if let end = bus.link.pairingEnds, bus.link.status == .enrolling, end > Date.now {
                LabeledContent(cabinText("Time remaining", "残り時間", "剩余时间", "剩餘時間")) {
                    Text(timerInterval: Date.now...max(Date.now, end), countsDown: true, showsHours: false)
                        .font(.title.monospacedDigit())
                        .accessibilityIdentifier("setup.timeRemaining")
                }
            }
            if let notice = step.startNotice(in: bus.link, waiting: pending) {
                VStack(alignment: .leading, spacing: 8) {
                    Label(cabinText("Before you start", "開始前にご確認ください", "开始前", "開始前"), systemImage: "info.circle")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Text(notice)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("setup.beforePairing")
                }
                .accessibilityElement(children: .contain)
                PairingReminderNotice()
                Button(cabinText("Start pairing", "ペアリングを開始", "开始配对", "開始配對")) {
                    guard pageVisible, !bus.registrationHeldForCall, shown.current(step, in: room, review: review),
                          starting == nil, review.id == nil, !bus.pairingAccess.waitingPermission else { return }
                    error = nil
                    guard review.request(in: bus), let decision = review.id else {
                        error = cabinText("Check the saved token and try again.", "保存済みトークンを確認してもう一度お試しください。",
                                "请检查已保存的令牌并重试。", "請檢查已儲存的權杖並重試。")
                        return
                    }
                    if review.needsConfirmation { confirmingPairing = decision }
                    else { beginPairing(decision, eraseApproved: false) }
                }
                .disabled(!pageVisible || bus.startPairing == nil)
                .accessibilityIdentifier("setup.startPairing")
            } else {
                Button(cabinText("Stop pairing", "ペアリングを停止", "停止配对", "停止配對"), role: .destructive) {
                    guard pageVisible, shown.current(step, in: room, review: review) else { return }
                    cancelPairingReview()
                    bus.stopPairing()
                }
                .accessibilityIdentifier("setup.stopPairing")
            }
            Button(cabinText("Edit token", "トークンを編集", "编辑令牌", "編輯權杖")) {
                guard pageVisible, shown.current(step, in: room, review: review) else { return }
                cancelPairingReview()
                bus.stopPairing()
                selection = .token
                error = nil
            }
            .accessibilityIdentifier("setup.editToken")
        }
    }

    @ViewBuilder private func options(for owner: String) -> some View {
        let session = room.accessSession
        Section {
            Text(cabinText("When connected, tap Muse to talk. Wake listening stays local until a conversation begins. Speech in a conversation goes to Muse.",
                           "接続中はMuseをタップすると話しかけられます。呼びかけの検出はiPad内で行い、会話が始まると音声がMuseに届きます。",
                           "连接后，轻点 Muse 即可交谈。对话开始前，唤醒词仅在本机识别。对话中的语音会发送给 Muse。", "連線後，點一下 Muse 即可交談。對話開始前，喚醒詞只在本機辨識。對話中的語音會傳送給 Muse。"))
            if let choose = bus.setWake {
                if bus.media.wakeEnabled {
                    Label(cabinText("Wake listening allowed", "待ち受けを許可済み", "已允许聆听唤醒词", "已允許聆聽喚醒詞"), systemImage: "checkmark.circle")
                } else {
                    Button(cabinText("Allow listening for Hey Muse", "「Hey Muse」の待ち受けを許可", "允许聆听“Hey Muse”", "允許聆聽「Hey Muse」")) {
                        guard selection.accepts(.controls(owner), in: room, session: session) else { return }
                        choose(true)
                    }
                    .accessibilityIdentifier("setup.allowWake")
                }
                Text(cabinText("Optional. You can change permission in Conversation settings. Hands-free answers to invitations need a separate choice.",
                               "待ち受けは任意です。会話の設定で許可を変更できます。お誘いに声で返事するには、別に許可が必要です。",
                               "可选。可在“对话”设置中更改此权限。免提接听邀请需另外选择。", "可選。可在「對話」設定中更改此權限。免持接聽邀請需另外選擇。"))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text(cabinText("Without a passcode, anyone using this iPad can change settings.",
                           "パスコードを設定しない場合、このiPadを操作する人が設定を変更できます。", "如果不设置密码，任何使用这台 iPad 的人都能更改设置。", "如果不設定密碼，任何使用這部 iPad 的人都能更改設定。"))
            NavigationLink { PasscodeEditor() } label: {
                Label(bus.passcodeSet ? cabinText("Change passcode", "パスコードを変更", "更改密码", "更改密碼") :
                    cabinText("Set a passcode", "パスコードを設定", "设置密码", "設定密碼"), systemImage: "lock.shield")
            }
            Button(bus.passcodeSet ? cabinText("Continue", "続ける", "继续", "繼續") :
                   cabinText("Set up later", "あとで設定", "稍后设置", "稍後設定")) {
                guard selection.accepts(.controls(owner), in: room, session: session) else { return }
                selection = PairingStep.controls(owner).continued(in: bus.link)
            }
        }
    }

    @ViewBuilder private func finish(for owner: String) -> some View {
        let session = room.accessSession
        Section {
            HStack {
                if bus.link.vaultAccess == .ready, let url = bus.link.avatar, let image = UIImage(contentsOfFile: url.path) {
                    Image(uiImage: image).resizable().scaledToFill().frame(width: 66, height: 66).clipShape(Circle())
                } else {
                    Image(systemName: "person.crop.circle.fill").font(.largeTitle)
                }
                Text(bus.link.name).font(.title)
            }
            if bus.link.waitingForService {
                Text(bus.link.status.caption).font(.headline)
                Text(cabinText("Your pairing is saved. You can use the room offline and talk when Muse reconnects.",
                               "ペアリングは保存されています。オフラインでも部屋は使えます。会話は再接続後に始められます。",
                               "配对已保存。你可以离线使用房间，在 Muse 重新连接后交谈。", "配對已儲存。你可以離線使用房間，在 Muse 重新連線後交談。"))
            }
            Text(cabinText("When connected, tap Muse to talk. The red button ends a conversation. The gear opens Settings.",
                           "接続中はMuseをタップして会話を始め、赤いボタンで終了します。歯車から設定を開けます。",
                           "连接后，轻点 Muse 即可交谈。红色按钮用于结束对话，齿轮按钮用于打开设置。", "連線後，點一下 Muse 即可交談。紅色按鈕用於結束對話，齒輪按鈕用於開啟設定。"))
            Button(cabinText("Enter the room", "部屋に入る", "进入房间", "進入房間")) {
                guard selection.accepts(.complete(owner), in: room, session: session) else { return }
                room.closeOverlay()
            }
        }
    }
}
#endif
