#if os(iOS)
import SwiftUI
import UIKit

private enum PhoneAction: Identifiable {
    case require, release, unlock, forget, enableNotes, saveCalls, voice(UUID), remove(PhoneScope), reset

    var id: String {
        if case .voice(let id) = self { return id.uuidString }
        return heading
    }
    var destructive: Bool {
        switch self {
        case .remove, .forget, .reset: return true
        default: return false
        }
    }
    var heading: String {
        switch self {
        case .require: return cabinText("Require this iPhone?", "このiPhoneを必須にしますか？",
                  "必须有这台 iPhone 在附近才能对话吗？", "必須有這部 iPhone 在附近才能對話嗎？")
        case .release: return cabinText("Allow conversations without iPhone?", "iPhoneなしで会話できるようにしますか？",
                  "允许在没有 iPhone 时对话吗？", "允許在沒有 iPhone 時對話嗎？")
        case .unlock: return cabinText("Allow nearby iPhone for owner checks?", "近くのiPhoneで本人確認を許可しますか？",
                  "允许通过附近的 iPhone 验证所有者身份吗？", "允許透過附近的 iPhone 驗證擁有者身分嗎？")
        case .forget: return cabinText("Remove iPhone trust?", "iPhoneの登録を解除しますか？",
                  "要移除对 iPhone 的信任吗？", "要移除對 iPhone 的信任嗎？")
        case .enableNotes: return cabinText("Show notes in the room?", "部屋にメモを表示しますか？", "在房间中显示备忘录吗？", "在房間中顯示備忘錄嗎？")
        case .saveCalls: return cabinText("Keep observed call activity?", "確認できた通話の履歴を残しますか？",
                  "保留在此观察到的通话记录吗？", "保留在此觀察到的通話記錄嗎？")
        case .voice: return cabinText("Allow spoken decisions during voice conversations?", "音声での会話中に声での確認を許可しますか？",
                  "允许在语音对话中用语音确认吗？", "允許在語音對話中用語音確認嗎？")
        case .remove(let scope):
            return cabinText("Delete \(scope.title)?", "「\(scope.title)」を削除しますか？",
                             "要删除“\(scope.title)”吗？", "要刪除「\(scope.title)」嗎？")
        case .reset: return cabinText("Reset all phone data?", "電話データをリセットしますか？", "要重置所有手机数据吗？", "要重置所有手機資料嗎？")
        }
    }
    var detail: String {
        switch self {
        case .require:
            return cabinText("Talking, wake listening and invitations stop when either app leaves the foreground or the phone cannot be verified. To recover, open Phone settings with your usual settings access and turn this restriction off.",
                             "どちらかのアプリが非アクティブになるか、iPhoneを確認できなくなると会話、呼びかけ、お誘いを停止します。復旧するには通常どおり設定を開き、「スマートフォン」でこの制限をオフにしてください。",
                      "任一应用离开前台或无法验证手机时，对话、唤醒词监听和邀请都会停止。要恢复使用，请按照常用方式打开“设置”，在“手机”中关闭此限制。", "任一 App 離開前景或無法驗證手機時，對話、喚醒詞聆聽和邀請都會停止。若要恢復使用，請照平常的方式開啟「設定」，在「手機」中關閉此限制。")
        case .release:
            return cabinText("This keeps any registered iPhone and does not authorize sharing with Muse.",
                             "登録済みのiPhoneはそのままです。Museへの共有は許可されません。",
                      "已注册的 iPhone 会保留。此操作不会允许向 Muse 分享数据。", "已註冊的 iPhone 會保留。此操作不會允許與 Muse 分享資料。")
        case .unlock:
            return cabinText("While this iPhone is verified nearby, anyone at the iPad can open Settings and approve protected actions without the settings passcode. This cannot identify who is holding the phone. Sharing still needs separate permission.",
                             "登録したiPhoneを確認できる間は、iPadの前にいる人が設定用パスコードなしで設定を開き、保護された操作を承認できます。持ち主かどうかは判別できません。共有には個別の許可が必要です。",
                      "确认这台 iPhone 在附近后，使用这台 iPad 的任何人都可免输设置密码，打开“设置”并批准受保护的操作。无法辨别手机在谁手上。分享数据仍需另行许可。", "確認這部 iPhone 在附近後，使用這部 iPad 的任何人都可免輸入設定密碼，開啟「設定」並核准受保護的操作。無法辨識誰拿著手機。分享資料仍需另外許可。")
        case .forget:
            return cabinText("This clears the pairing, notes, sources, call and measurement history and ongoing permissions. Saving call states stops. An iPhone requirement remains until you pair again or turn it off.",
                             "登録、受信メモ、発信元、通話と計測の履歴、継続許可を削除し、通話の記録を停止します。iPhoneが必須の場合、新しい端末を登録するか制限を別途オフにするまで会話できません。",
                             "将删除配对、备忘、来源、通话和测量历史及持续授权，并停止保存通话状态。若已设为需要 iPhone，须重新配对或关闭该限制。",
                             "將刪除配對、備忘、來源、通話和測量歷史及持續授權，並停止儲存通話狀態。若已設為需要 iPhone，須重新配對或關閉該限制。")
        case .enableNotes:
            return cabinText("Anyone nearby may see notes you send manually from your iPhone, even on the dimmed room screen during manual rest. MusePad does not collect other apps’ notifications. Notes stay encrypted on this iPad for up to seven days. Muse needs separate permission to read them.",
                             "iPhoneから手動で送ったメモは、手動休止中も部屋の暗い画面に表示され、周囲の人に見えることがあります。他のアプリの通知は取得しません。メモはこのiPadで暗号化して最長7日間保存します。Museの読み取りには別途許可が必要です。",
                             "你从 iPhone 手动发送的备忘录即使在手动休息时也可能显示在调暗的房间屏幕上，附近的人都能看到。MusePad 不会获取其他应用的通知。备忘录会在这台 iPad 上加密保存最多 7 天。Muse 需要单独获得读取权限。",
                             "你從 iPhone 手動傳送的備忘錄即使在手動休息時也可能顯示在調暗的房間畫面上，附近的人都能看到。MusePad 不會取得其他 App 的通知。備忘錄會在這部 iPad 上加密儲存最多 7 天。Muse 需要另外取得讀取權限。")
        case .voice:
            return cabinText("Anyone nearby could say yes to share private data once or open a single number in the system dialer. The iPad listens only while a request is visible in an active voice conversation. Recognition stays on this iPad. Use touch for ongoing access and when a settings passcode is set.",
                             "近くの人の「はい」でも、個人情報を一度だけ共有したり、候補が1件の発信画面を開いたりできます。音声で会話中に確認画面を表示している間だけ、このiPad内で認識します。継続許可と、設定用パスコードがある場合の確認にはタッチが必要です。",
                      "附近任何人说“是”，都可能一次性分享私人数据，或在系统拨号界面打开唯一的候选号码。iPad 只在语音对话中显示请求时聆听，识别仅在本机进行。持续授权以及已设设置密码时的所有确认都必须触控操作。", "附近任何人說「是」，都可能一次性分享私人資料，或在系統撥號畫面開啟唯一的候選號碼。iPad 只在語音對話中顯示要求時聆聽，辨識僅在本機進行。持續授權以及已設設定密碼時的所有確認都必須以觸控操作。")
        case .saveCalls:
            return cabinText("Save only times and call states reported here. No caller identities or audio. History stays encrypted for up to seven days. Muse needs separate permission.",
                             "ここで確認できた通話の時刻と状態だけを保存します。相手の情報や音声は含みません。履歴は暗号化し、最長7日間保存します。Museへの共有は別に許可します。",
                      "仅保存此处报告的通话时间和状态，不含来电者身份或音频。记录加密保存最多 7 天。Muse 需要单独获得许可。", "僅儲存此處回報的通話時間和狀態，不含來電者身分或音訊。記錄加密儲存最多 7 天。Muse 需要另外取得許可。")
        case .remove(let scope):
            if scope == .contacts {
                return cabinText("This clears the lookup list. It does not edit the system address book.",
                                 "検索対象から全員を外します。端末の連絡先は変更しません。",
                          "这会清空查找列表，不会更改系统通讯录。", "這會清空查詢列表，不會更改系統通訊錄。")
            }
            return cabinText("This erases the history from this iPad. Previously shared copies may remain with Muse.",
                             "このiPadの履歴を消去します。以前共有したデータがMuse側に残ることがあります。",
                      "这会清除此 iPad 上的记录。已分享的副本可能仍会保存在 Muse 中。", "這會清除此 iPad 上的記錄。已分享的副本可能仍會儲存在 Muse 中。")
        case .reset:
            return cabinText("This deletes phone trust, restrictions, selected contacts, notes, call history and approvals from this iPad. It does not delete system contacts or remote copies.",
                             "このiPadのiPhone登録、制限、連絡先の選択、メモ、通話履歴、許可を削除します。端末の連絡先や共有済みデータは削除しません。",
                      "这会从此 iPad 删除手机信任关系、限制、选定的联系人、备忘录、通话记录和授权。系统联系人和远端副本不会删除。", "這會從此 iPad 刪除手機信任關係、限制、所選聯絡人、備忘錄、通話記錄和授權。系統聯絡人和遠端副本不會刪除。")
        }
    }
}

extension MusePhone {
    func consultationGuide(in language: CabinLanguage = .current) -> String? {
        guard usable else { return nil }
        if consultationOwner == nil {
            let setup = language.select(
                "Call notes require pairing this iPad with Muse. Open Settings → Pair Muse. Any iPhone pairing and phone data saved in MusePad before that step won’t carry over.",
                "通話メモには、このiPadとMuseのペアリングが必要です。「設定」→「Museと接続」を開いてください。接続前のiPhoneの登録とMusePad内の電話データは引き継がれません。",
                "使用通话备忘需要将这台 iPad 与 Muse 配对。请打开“设置”→“配对 Muse”。此前的 iPhone 配对和 MusePad 内的手机数据不会保留。",
                "使用通話備忘需要將這部 iPad 與 Muse 配對。請開啟「設定」→「配對 Muse」。先前的 iPhone 配對和 MusePad 內的手機資料不會保留。")
            if callInProgress || bus?.registrationHeldForCall == true {
                return RoomBus.callRecoveryHelp(in: language) + "\n" + setup
            }
            return setup
        }
        return language.select(
            "After all calls end, verify your identity to review a note or ask Muse by text.",
            "すべての通話を終えた後、本人確認してメモを見直したり、文字でMuseに相談したりできます。",
            "所有通话结束后，验证身份即可查看备忘或通过文字咨询 Muse。",
            "所有通話結束後，驗證身分即可查看備忘或以文字諮詢 Muse。")
    }
}

struct PhoneSettings: View {
    @EnvironmentObject private var room: RoomController
    @ObservedObject var phone: MusePhone
    @ObservedObject var radio: PhoneRadio
    @Environment(\.openURL) private var openURL
    @State private var number = ""
    @State private var consulting = false
    @State private var decision: PhoneAction?
    private var preferences: PhonePreferences { phone.archive.preferences }
    private var trust: PhoneTrust? { phone.archive.trust }
    private var history: PhoneHistory { phone.archive.history }

    var body: some View {
        Group {
            if consulting {
                PhoneConsultationScreen(phone: phone) { consulting = false }
            } else if !phone.registrationAvailable || !phone.settingsVisible {
                Text(cabinText("Phone data is unavailable until this iPad is unlocked and registration is verified. Reopen Phone settings after verification.",
                               "iPadのロック解除と登録情報の確認が終わるまで、電話データを表示できません。確認後に「スマートフォン」設定を開き直してください。",
                          "请先解锁这台 iPad 并验证注册信息，才能查看手机数据。验证后请重新打开“手机”设置。", "請先解鎖這部 iPad 並驗證註冊資訊，才能查看手機資料。驗證後請重新開啟「手機」設定。"))
                    .padding()
            } else if let review = phone.review, review.local {
                PhoneDecisionPanel(phone: phone, question: review).id(review.id)
            } else {
                Form {
                    if phone.callInProgress && (phone.calls.busy || !phone.companionPause.blocking) {
                        Label(cabinText("During a call, you can stop saving, revoke access or delete data. Wait until the call ends to dial, grant access, pair an iPhone or change the iPhone requirement.",
                                        "通話中も保存の停止、許可の取り消し、データの削除ができます。発信、許可の追加、iPhoneの登録、会話に必要な端末の設定変更は通話終了後に行ってください。",
                                  "通话中仍可停止保存、撤销权限或删除数据。拨号、授予权限、配对 iPhone 或更改对 iPhone 的要求，请等通话结束后再操作。", "通話中仍可停止儲存、撤銷權限或刪除資料。撥號、授予權限、配對 iPhone 或更改對 iPhone 的要求，請等通話結束後再操作。"),
                              systemImage: "phone.fill")
                            .font(.callout)
                            .accessibilityIdentifier("phone.settings.callInProgress")
                    }
                    if let message = phone.feedback { Text(message).font(.callout) }
                    if phone.damaged || !phone.loaded {
                        recovery.disabled(phone.callInProgress)
                    } else {
                        dialer.disabled(!phone.canConfigure)
                        Section {
                            Button { consulting = true } label: {
                                Label(cabinText("Call notes", "通話メモ", "通话备忘", "通話備忘"),
                                      systemImage: "lock.bubble")
                            }
                            .disabled(!phone.canReadConsultation)
                            .accessibilityIdentifier("phone.consultation.open")
                        } footer: {
                            if let guide = phone.consultationGuide() {
                                Text(guide)
                                    .accessibilityIdentifier("phone.consultation.guide")
                            }
                        }
                        if trust != nil || phone.companionPause.blocking {
                            CompanionCallSettings(phone: phone, radio: radio)
                        }
                        nearby
                        measurements
                        LightMeterSettings(phone: phone, meter: phone.environment.meter)
                        directory
                        notes
                        activity
                        sharing
                        voice
                        limits
                    }
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .privacySensitive()
        .accessibilityIdentifier("phone.settings")
        .onAppear { phone.enterSettings(in: room) }
        .onDisappear { if phone.choosing == nil { phone.leaveSettings() } }
        .onChange(of: phone.sessionRevision) { _, _ in
            number = ""
            decision = nil
        }
        .onChange(of: phone.speechApproval) { _, approval in
            if case .voice(let id)? = decision, approval != id { decision = nil }
        }
        .onChange(of: phone.callInProgress) { _, busy in
            if busy {
                consulting = false
                number = ""
                decision = nil
            }
        }
        .sheet(item: $phone.choosing) { selection in
            PhoneContactPicker { person in phone.picked(person, selection: selection) }
        }
        .alert(item: $decision) { item in
            let cancel = Alert.Button.cancel(Text(cabinText("Cancel", "キャンセル", "取消", "取消"))) {
                if case .voice(let id) = item { phone.cancelSpokenDecisions(id) }
            }
            let action: Alert.Button = item.destructive ?
                .destructive(Text(cabinText("Remove", "削除", "删除", "刪除"))) { perform(item) } :
                .default(Text(cabinText("Confirm", "確認", "确认", "確認"))) { perform(item) }
            return Alert(title: Text(item.heading), message: Text(item.detail), primaryButton: action, secondaryButton: cancel)
        }
    }

    private func perform(_ item: PhoneAction) {
        switch item {
        case .require: phone.setGate(true)
        case .release: phone.setGate(false)
        case .unlock: phone.setOwnerAccess(true)
        case .forget: phone.forget()
        case .enableNotes: phone.enableNotes(true)
        case .saveCalls: phone.saveCalls(true)
        case .voice(let id): phone.setSpokenDecisions(true, confirming: id)
        case .remove(let scope): phone.eraseHistory(scope)
        case .reset: phone.recover(erase: true)
        }
    }

    private var recovery: some View {
        Section {
            if let message = phone.restrictionRecovery {
                Text(message)
                Button(cabinText("Retry saving changes", "変更の保存を再試行", "重试保存更改", "重試儲存變更")) { phone.recover(erase: false) }
                    .accessibilityIdentifier("phone.retrySaving")
            } else {
                Text(cabinText("Saved phone settings could not be verified. Conversations stay paused until the settings are available.",
                               "保存した電話設定を確認できません。設定を確認するまで会話を停止します。",
                          "无法验证已保存的手机设置。在设置可用之前，对话将保持暂停。", "無法驗證已儲存的手機設定。在設定可用之前，對話將保持暫停。"))
                Button(cabinText("Retry after unlocking", "ロック解除後に再試行", "解锁后重试", "解鎖後再試一次")) { phone.recover(erase: false) }
            }
            if phone.damaged {
                Button(cabinText("Reset phone data", "電話データをリセット", "重置手机数据", "重置手機資料"), role: .destructive) { decision = .reset }
            }
        }
    }

    private var dialer: some View {
        Section {
            Toggle(cabinText("Allow handoff to the system dialer", "システムへの発信引き継ぎを許可",
                             "允许转到系统拨号界面", "允許轉到系統撥號畫面"),
                   isOn: Binding(get: { preferences.systemDialing != false },
                                 set: { phone.setSystemDialing($0) }))
                .accessibilityIdentifier("phone.systemDialing")
            Text(cabinText(
                "Searchable contacts and saved call activity come only from this iPad. You can also select a connected, compatible iPhone on screen for each number. Keep both apps open and confirm on each device within the same 40 seconds. The system chooses the calling app and line.",
                "検索対象の連絡先と保存する通話履歴の取得元はこのiPadだけです。対応する登録済みiPhoneに接続中は、番号ごとに画面でそのiPhoneを選べます。両方のアプリを開き、最初の40秒以内に両端末で確認してください。通話アプリと回線はシステムが選びます。",
                "可搜索的联系人和保存的通话记录仅来自这台 iPad。连接兼容的配对 iPhone 后，可为每个号码在屏幕上选择该 iPhone。保持两端应用打开，在最初的 40 秒内完成两端确认。通话应用和线路由系统选择。",
                "可搜尋的聯絡人和儲存的通話記錄僅來自這部 iPad。連上相容的配對 iPhone 後，可為每個號碼在畫面上選擇該 iPhone。保持兩端 App 開啟，在最初的 40 秒內完成兩端確認。通話 App 和線路由系統選擇。"))
                .font(.footnote).foregroundStyle(.secondary)
            Button {
                phone.choose(.once)
            } label: {
                Label(cabinText("Choose an iPad contact just once", "今回だけiPadの連絡先を選択", "仅本次选择 iPad 联系人", "僅本次選擇 iPad 聯絡人"), systemImage: "person.crop.circle")
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("phone.picker")
            if let connection = phone.numberPickerConnection, let label = trust?.identity.label {
                Text(cabinText(
                    "The paired iPhone can share one number for this call. People near this iPad can see it. A sent number cannot be recalled. MusePad does not save it or share it with Muse.",
                    "登録したiPhoneで今回使う番号を1件選べます。このiPadの周囲からも番号が見えます。送信済みの番号は回収できません。MusePadには保存せず、Museにも共有しません。",
                    "可在配对的 iPhone 上选择一个号码用于本次拨号。这台 iPad 旁的人也能看到。发送后无法收回。MusePad 不会保存或分享给 Muse。",
                    "可在配對的 iPhone 上選擇一個號碼用於本次撥號。這部 iPad 旁的人也能看到。傳送後無法收回。MusePad 不會儲存或分享給 Muse。"))
                    .font(.footnote).foregroundStyle(.secondary)
                LabeledContent(cabinText("Pair ID", "登録ID", "配对 ID", "配對 ID"), value: label)
                Button { phone.beginPhoneSelection(connection: connection) } label: {
                    Label(cabinText("Choose one number on iPhone", "iPhoneの連絡先で番号を1件選ぶ",
                                    "在 iPhone 上选择一个号码", "在 iPhone 上選擇一個號碼"),
                          systemImage: "iphone")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("phone.picker.companion")
            }
            TextField(cabinText("Phone number", "電話番号", "电话号码", "電話號碼"), text: $number)
                .keyboardType(.phonePad)
                .textContentType(.telephoneNumber)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .frame(minHeight: 44)
                .accessibilityIdentifier("phone.number")
            Button {
                phone.localNumber(number)
                if phone.review != nil { number = "" }
            } label: {
                Label(cabinText("Review number", "番号を確認", "核对号码", "核對號碼"), systemImage: "phone")
                    .frame(minHeight: 44)
            }
            .disabled(number.isEmpty || preferences.systemDialing == false)
            .accessibilityIdentifier("phone.review")
        } header: {
            Text(cabinText("Calls from this iPad", "このiPadからの通話", "从这台 iPad 拨号", "從這部 iPad 撥號"))
        } footer: {
            Text(cabinText("Selecting a contact works without a phone service and does not add it to Muse lookup. A supported calling app or Calls on Other Devices is needed to open a number. The system chooses the route. For emergency calls, use a phone directly.",
                           "通話サービスがなくても連絡先を選べます。Museの検索対象には加えません。発信には対応アプリまたは「ほかのデバイスでの通話」が必要で、経路はシステムが選びます。緊急時は電話機から直接かけてください。",
                      "选择联系人无需电话服务，也不会将其加入 Muse 的查询列表。要打开号码，需要受支持的通话应用或“在其他设备上通话”功能。系统会选择拨号方式。紧急呼叫请直接使用手机。", "選擇聯絡人無需電話服務，也不會將其加入 Muse 的查詢列表。若要開啟號碼，需要支援的通話 App 或「在其他裝置上通話」功能。系統會選擇撥號方式。緊急電話請直接使用手機撥打。"))
        }
    }

    private var nearby: some View {
        Section {
            Label(radio.status.isEmpty ? cabinText("No live iPhone", "接続中のiPhoneなし", "未连接 iPhone", "未連線至 iPhone") : radio.status,
                  systemImage: radio.verified ? "checkmark.shield.fill" : "iphone")
                .font(.headline)
            if let trust {
                LabeledContent(cabinText("Registered pair ID", "登録ID", "已注册的配对 ID", "已註冊的配對 ID"), value: trust.identity.label)
                LabeledContent(cabinText("Last confirmed", "最終確認", "上次确认", "上次確認")) {
                    Text(radio.lastSeen ?? trust.lastProof, format: .dateTime.month().day().hour().minute().second())
                }
            }
            if let message = phone.requiredPhoneMessage {
                Text(message)
                    .font(.callout.bold())
            }
            if !phone.callInProgress {
                Text(phone.connectionGuide.setup())
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if radio.running {
                search
            } else {
                Button(trust == nil ? cabinText("Find an iPhone", "iPhoneを探す", "查找 iPhone", "尋找 iPhone") : cabinText("Reconnect", "再接続", "重新连接", "重新連線")) {
                    phone.connect()
                }
                .disabled(!phone.canConfigure)
                .accessibilityIdentifier("phone.find")
                if radio.needsSettings { openSettings }
            }
            if trust != nil {
                Toggle(cabinText("Reconnect automatically", "自動再接続", "自动重新连接", "自動重新連線"), isOn: Binding(
                    get: { preferences.autoConnect }, set: { phone.setAutoConnect($0) }))
                    .disabled(phone.callInProgress && !preferences.autoConnect)
                Text(cabinText("Turning this off stops automatic searches. A manual search or a verified connection will continue.",
                               "オフにすると自動検索が止まります。手動での検索と確認済みの接続は続きます。",
                               "关闭后将停止自动搜索。手动搜索和已验证的连接将继续。",
                               "關閉後會停止自動搜尋。手動搜尋和已驗證的連線會繼續。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Toggle(cabinText("Require iPhone to talk", "会話にはiPhoneが必要",
                      "对话时必须有 iPhone 在附近", "對話時必須有 iPhone 在附近"), isOn: Binding(
                get: { preferences.requiresPhone }, set: { decision = $0 ? .require : .release }))
                .disabled(phone.callInProgress || (!preferences.requiresPhone && !radio.verified))
                .accessibilityIdentifier("phone.require")
            if trust != nil {
                if phone.bus?.passcodeSet == true {
                    Toggle(cabinText("Allow iPhone to unlock Settings and owner checks", "iPhoneで設定のロック解除と本人確認を許可",
                              "允许 iPhone 解锁设置并验证所有者身份", "允許 iPhone 解鎖設定並驗證擁有者身分"),
                           isOn: Binding(get: { preferences.allowOwnerAccess }, set: {
                        if $0 { decision = .unlock } else { phone.setOwnerAccess(false) }
                    })).disabled(!preferences.allowOwnerAccess && (!radio.verified || phone.callInProgress))
                } else {
                    Text(cabinText("Set a settings passcode before allowing an iPhone to unlock Settings.",
                                   "iPhoneで設定を開くには、先に設定用パスコードを作成してください。",
                              "允许 iPhone 解锁设置前，请先设置密码。", "允許 iPhone 解鎖設定前，請先設定密碼。"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button(cabinText("Remove trusted iPhone", "iPhoneの登録を解除",
                          "移除受信任的 iPhone", "移除受信任的 iPhone"), role: .destructive) { decision = .forget }
            }
        } header: {
            Text(cabinText("Trusted iPhone · optional", "信頼するiPhone・任意",
                      "受信任的 iPhone（可选）", "受信任的 iPhone（選用）"))
        } footer: {
            Text(cabinText("Both apps must stay open and unlocked. Backgrounding either app can interrupt verification. Automatic reconnection tries about every 30 seconds while open. iPad passcode recovery is separate. Phone presence alone never grants Muse access to private data.",
                           "両アプリを開き、端末をロックしないでください。バックグラウンドになると確認が途切れることがあります。自動再接続は使用中に約30秒ごとに試みます。iPadによるパスコード復旧は別の機能です。近くにiPhoneがあるだけでは個人情報はMuseに共有されません。",
                      "两台设备均须保持解锁，两个应用均须保持打开。任一应用转入后台都可能中断验证。应用打开时，自动重新连接会约每 30 秒尝试一次。iPad 密码恢复功能单独运作。仅确认手机在附近不会授予 Muse 读取私人数据的权限。", "兩部裝置都必須保持解鎖，兩個 App 都必須保持開啟。任一 App 進入背景都可能中斷驗證。App 開啟時，自動重新連線會約每 30 秒嘗試一次。iPad 密碼復原功能獨立運作。僅確認手機在附近不會授予 Muse 讀取私人資料的權限。"))
        }
    }

    @ViewBuilder private var search: some View {
        if let end = radio.deadline {
            LabeledContent(cabinText("Time left", "残り時間", "剩余时间", "剩餘時間")) {
                Text(timerInterval: end.addingTimeInterval(-120)...end, countsDown: true).monospacedDigit()
            }
        }
        ForEach(radio.options) { option in
            Button { if phone.canConfigure { radio.select(option.id) } } label: {
                Label(option.name, systemImage: "iphone.gen3").frame(minHeight: 44)
            }
            .disabled(!phone.canConfigure)
        }
        if let code = radio.comparison {
            Text(verbatim: code).font(.title3.monospaced().bold())
            if !radio.accepted {
                Button(cabinText("Codes match · trust this iPhone", "一致を確認してこのiPhoneを登録",
                          "代码一致，信任这台 iPhone", "代碼相符，信任這部 iPhone")) {
                    if phone.canConfigure { radio.confirm(code) }
                }
                .disabled(!phone.canConfigure)
            }
        }
        Button(role: .destructive) { phone.disconnect() } label: {
            Text(PhoneConnectionGuide.stopTitle(live: radio.live, autoConnect: preferences.autoConnect))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var openSettings: some View {
        Button(cabinText("Open iPad Settings", "iPadの設定を開く", "打开 iPad 设置", "開啟 iPad 設定")) {
            if phone.canConfigure, let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
        .disabled(!phone.canConfigure)
    }

    private var directory: some View {
        Section {
            switch phone.contactsPermission {
            case .undecided:
                Button(cabinText("Allow selected contact lookup", "選択した連絡先の検索を許可", "允许查找已选联系人", "允許查詢所選聯絡人")) { phone.requestDirectory() }
                    .disabled(!phone.canConfigure)
                    .accessibilityIdentifier("phone.contacts.allow")
            case .restricted:
                Text(cabinText("Contacts access is restricted on this device.", "この端末では連絡先へのアクセスが制限されています。", "此设备限制访问通讯录。", "此裝置限制取用通訊錄。"))
            case .denied:
                Text(cabinText("Lookup is off. Allow Contacts in Settings, or pick a person just once above.",
                               "検索はオフです。設定で連絡先を許可するか、上で今回だけ使う人を選んでください。",
                          "查找已关闭。请在“设置”中允许访问通讯录，或在上方仅本次选择一位联系人。", "查詢已關閉。請在「設定」中允許取用通訊錄，或在上方僅本次選擇一位聯絡人。"))
                openSettings
            case .allowed, .limited:
                if phone.contactsPermission == .limited {
                    Text(cabinText("Limited iPad access. Only permitted people can be added.", "iPadのアクセスは制限中です。許可済みの人だけ追加できます。",
                              "iPad 访问权限受限，只能添加已获许可的联系人。", "iPad 取用權限受限，只能加入已獲許可的聯絡人。"))
                    openSettings
                }
                Button {
                    phone.choose(.lookup)
                } label: {
                    Label(cabinText("Add a person for lookup", "検索対象に1人追加", "添加可查找的联系人", "加入可查詢的聯絡人"), systemImage: "person.badge.plus")
                        .frame(minHeight: 44)
                }
                .disabled(!phone.canConfigure || preferences.selectedContacts.count >= 32)
            }
            ForEach(phone.directory, id: \.identifier) { person in
                HStack(alignment: .center) {
                    Text(verbatim: person.name.isEmpty ? cabinText("Unnamed contact", "名前のない連絡先", "未命名联系人", "未命名聯絡人") : person.name)
                    Spacer()
                    Button(cabinText("Remove", "外す", "移除", "移除"), role: .destructive) { phone.unselect(person.identifier) }
                        .buttonStyle(.borderless)
                        .frame(minHeight: 44)
                }
            }
            if !preferences.selectedContacts.isEmpty {
                if phone.directory.count < preferences.selectedContacts.count {
                    Text(cabinText("Unavailable selections stay private.", "アクセスできない連絡先は共有されません。",
                              "不可用的所选联系人将保持私密。", "無法取用的所選聯絡人將保持私密。"))
                        .foregroundStyle(.secondary)
                }
                Button(cabinText("Clear all selections", "選択をすべて解除", "清除所有选择", "清除所有選擇"), role: .destructive) { decision = .remove(.contacts) }
            }
        } header: {
            Text(cabinText("Look up selected people", "選んだ相手の検索", "查找已选联系人", "查詢所選聯絡人"))
        } footer: {
            Text(cabinText("Only people added here, up to 32, are searchable for dialing and approved Muse requests. iPad contacts can differ from your phone. Adding a person does not let Muse read the directory.",
                           "発信や許可したMuseの依頼で検索できるのは、ここに追加した最大32人です。iPadとスマートフォンの連絡先は異なる場合があります。追加だけではMuseによる読み取りを許可しません。",
                      "拨号和已获准的 Muse 请求只能查找在这里添加的联系人，最多 32 人。iPad 通讯录可能与手机不同。添加联系人不会允许 Muse 读取通讯录。", "撥號和已獲准的 Muse 要求只能查詢在此加入的聯絡人，最多 32 人。iPad 通訊錄可能與手機不同。加入聯絡人不會允許 Muse 讀取通訊錄。"))
        }
    }

    private var notes: some View {
        Section {
            if trust != nil {
                Toggle(cabinText("Receive and display iPhone notes", "iPhoneのメモを受信して表示",
                          "接收并显示 iPhone 备忘录", "接收並顯示 iPhone 備忘錄"), isOn: Binding(
                    get: { preferences.receivesNotes }, set: {
                        if $0 { decision = .enableNotes } else { phone.enableNotes(false) }
                    }))
                    .disabled(phone.callInProgress && !preferences.receivesNotes)
            } else {
                Text(cabinText("Pair the optional iPhone helper to receive notes you send from it.",
                               "自分で送ったメモを受け取るには、iPhone版MusePadを登録してください。",
                          "如需接收从 iPhone 发送的备忘录，请配对可选的 iPhone 助手。", "如要接收從 iPhone 傳送的備忘錄，請配對選用的 iPhone 助手。"))
            }
            ForEach(preferences.knownSources.sorted(), id: \.self) { id in
                Toggle(isOn: Binding(get: { !preferences.mutedSources.contains(id) },
                                     set: { phone.allowSource(id, enabled: $0) })) {
                    Text("MusePad · iPhone")
                    Text(verbatim: id).font(.caption)
                }
                .disabled(phone.callInProgress && preferences.mutedSources.contains(id))
            }
            if !history.notices.isEmpty {
                DisclosureGroup(cabinText("Note history", "メモの履歴", "备忘录记录", "備忘錄記錄") + " (\(history.notices.count))") {
                    ForEach(history.notices) { note in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: note.heading()).font(.headline)
                            Text(verbatim: note.message)
                            Text(note.time, format: .dateTime.month().day().hour().minute()).font(.footnote)
                        }.padding(.vertical, 6)
                    }
                }
                Button(cabinText("Delete note history", "メモの履歴を削除", "删除备忘录记录", "刪除備忘錄記錄"), role: .destructive) { decision = .remove(.notifications) }
            }
        } header: {
            Text(cabinText("Room notifications", "部屋の通知", "房间通知", "房間通知"))
        } footer: {
            Text(cabinText("Only manually sent MusePad notes are supported. Other apps’ notifications and call events are excluded. Turning off a source stops new display and storage. Earlier notes remain until deleted or expired.",
                           "手動で送信したMusePadのメモだけに対応します。他のアプリの通知や通話は含みません。送信元をオフにすると新しい表示と保存を停止します。以前のメモは削除または期限まで残ります。",
                      "仅支持手动发送的 MusePad 备忘录。不包括其他应用的通知和通话事件。关闭来源后将停止显示和保存新内容。已有备忘录会保留至删除或过期。", "僅支援手動傳送的 MusePad 備忘錄。不包括其他 App 的通知和通話事件。關閉來源後會停止顯示和儲存新內容。已有備忘錄會保留至刪除或過期。"))
        }
    }

    private var activity: some View {
        Section {
            Toggle(cabinText("Save observed call states", "確認できた通話の状態を保存", "保存观察到的通话状态", "儲存觀察到的通話狀態"), isOn: Binding(
                get: { preferences.savesCalls }, set: {
                    if $0 { decision = .saveCalls } else { phone.saveCalls(false) }
                }))
                .disabled(phone.callInProgress && !preferences.savesCalls)
                .accessibilityIdentifier("phone.saveCalls")
            if !history.calls.isEmpty {
                DisclosureGroup(cabinText("Call activity", "通話履歴", "通话记录", "通話記錄") + " (\(history.calls.count))") {
                    ForEach(history.calls) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.kind.title)
                            Text(item.time, format: .dateTime.month().day().hour().minute()).font(.footnote)
                        }.padding(.vertical, 5)
                    }
                }
                Button(cabinText("Delete call activity", "通話履歴を削除", "删除通话记录", "刪除通話記錄"), role: .destructive) { decision = .remove(.calls) }
            }
        } header: {
            Text(cabinText("Call activity on iPad", "iPadで確認できた通話", "iPad 上的通话记录", "iPad 上的通話記錄"))
        } footer: {
            Text(cabinText("CallKit can report some calls on this iPad. It does not identify people or reliably distinguish missed and declined calls. Phone-only calls may be invisible. Notes and call states share an encrypted history of at most 500 events and seven days.",
                           "CallKitでこのiPadの一部の通話を確認します。相手の特定や不在着信と拒否の判別はできません。電話機だけの通話は把握できないことがあります。メモと通話は合わせて最大500件、7日間まで暗号化して保持します。",
                      "CallKit 可报告这台 iPad 上的部分通话，但无法识别对方，也无法可靠区分未接来电和已拒绝的来电。仅在手机上的通话可能不会显示。备忘录和通话状态合计最多加密保存 500 条，最长 7 天。", "CallKit 可回報這部 iPad 上的部分通話，但無法辨識對方，也無法可靠區分未接來電和已拒絕的來電。僅在手機上的通話可能不會顯示。備忘錄和通話狀態合計最多加密儲存 500 筆，最長 7 天。"))
        }
    }

    private var measurements: some View {
        Section {
            Toggle(cabinText("Record brightness and proximity", "明るさと近さを記録", "记录亮度和远近", "記錄亮度和遠近"),
                   isOn: Binding(get: { preferences.logging }, set: { phone.setEnvironmentLogging($0) }))
                .disabled(preferences.logging ? !phone.canReduceAccess : !phone.canConfigure)
                .accessibilityIdentifier("phone.environment.logging")
            Text(cabinText(
                "While MusePad is active, this iPad saves encrypted readings about every ten minutes. They include the time, screen brightness and, when selected and available, light at the external sensor and the iPhone’s connection and signal.",
                "使用中は約10分ごとに時刻と画面の明るさをこのiPadに暗号化して記録します。選択した機器から取得できる場合は、外部センサーの設置場所の照度、iPhoneの接続状態と電波強度も記録します。",
                "使用期间，这台 iPad 约每 10 分钟加密记录时间和屏幕亮度。在所选设备可用时，还会记录外部传感器所在位置的照度、iPhone 的连接状态和信号强度。",
                "使用期間，這部 iPad 約每 10 分鐘加密記錄時間與螢幕亮度。所選裝置可用時，還會記錄外接感測器所在位置的照度、iPhone 的連線狀態和訊號強度。"))
                .font(.footnote).foregroundStyle(.secondary)
            Text(cabinText(
                "Only readings from the past 24 hours can appear or be shared with permission. If the clock changes unexpectedly, this iPad may retain up to 150 earlier readings in total for recovery when the time is corrected. Turn recording off to erase all readings, including those kept for recovery. You can still allow sharing of current readings.",
                "表示や許可を得て共有する履歴は、直近24時間分に限ります。時計が大きくずれた場合、時刻を直したときに復旧できるよう、このiPadに過去の記録を合計で最大150件、通常より長く保管することがあります。記録をオフにすると、復旧用も含めてすべての計測履歴を消去します。停止中も許可した現在値は共有できます。",
                "只有过去 24 小时的记录可以显示或经你允许后共享。如果时钟异常，这台 iPad 可能会额外保留总计最多 150 条历史记录，以便校准时间后恢复。关闭记录会清除所有测量历史，包括为恢复而保留的数据。你仍可允许共享当前读数。",
                "只有過去 24 小時的記錄可以顯示或經你允許後分享。如果時鐘異常，這部 iPad 可能會額外保留合計最多 150 筆歷史記錄，以便校準時間後復原。關閉記錄會清除所有量測歷史，包括為復原而保留的資料。你仍可允許分享目前讀數。"))
                .font(.footnote).foregroundStyle(.secondary)
            Toggle(cabinText("Announcements and invitations only when the iPhone is near",
                             "iPhoneが近いときだけ案内や招待を受ける",
                             "仅当 iPhone 在附近时接收播报和邀请", "只在 iPhone 靠近時接收播報和邀請"),
                   isOn: Binding(get: { preferences.announcementsNearOnly == true },
                                 set: { phone.setNearbyAnnouncements($0) }))
                .disabled(!phone.canConfigure || (trust == nil && preferences.announcementsNearOnly != true))
                .accessibilityIdentifier("phone.environment.nearOnly")
        } header: {
            Text(cabinText("Brightness and proximity", "明るさと近さ", "亮度和远近", "亮度和遠近"))
        } footer: {
            Text(cabinText(
                "To limit announcements by proximity, pair your iPhone and allow Bluetooth. MusePad then checks its signal locally before speaking. An unknown reading keeps it silent. Signal strength does not identify anyone or reveal an exact location. You control each sharing permission below.",
                "近さによる案内制限には、iPhoneの登録とBluetoothの許可が必要です。案内前に端末内で電波を確認し、近さが不明なら案内しません。電波から本人や正確な位置は判別できません。共有は下で種類ごとに管理できます。",
                "若要根据远近限制播报，请配对 iPhone 并允许使用蓝牙。开启后，播报前会在本机检查信号，远近不明时不会播报。信号强度无法确认身份或准确位置。可在下方分别管理共享权限。",
                "若要依遠近限制播報，請配對 iPhone 並允許使用藍牙。開啟後，播報前會在本機檢查訊號，遠近不明時不會播報。訊號強度無法確認身分或準確位置。可在下方分別管理分享權限。"))
        }
    }

    private var sharing: some View {
        Section {
            ForEach(PhoneScope.allCases, id: \.rawValue) { scope in
                VStack(alignment: .leading, spacing: 4) {
                    Text(scope.title).font(.headline)
                    if scope == .light || scope == .proximity {
                        Text(cabinText("Current readings and history", "現在値と履歴", "当前读数和历史记录", "目前讀數和歷史記錄"))
                            .font(.subheadline)
                    }
                    switch preferences.reads[scope] {
                    case .ask:
                        Text(cabinText("Ask before sharing", "共有前に確認", "分享前询问", "分享前詢問"))
                        Button(cabinText("Block requests", "依頼を停止", "阻止请求", "阻擋要求"), role: .destructive) {
                            phone.allowPrompts(scope, enabled: false)
                        }.buttonStyle(.borderless).frame(minHeight: 44)
                    case .ongoing:
                        Text(cabinText("Ongoing access allowed", "継続許可中", "已允许持续访问", "已允許持續取用"))
                        Button(cabinText("Revoke access", "許可を取り消す", "撤销权限", "撤銷權限"), role: .destructive) {
                            phone.allowPrompts(scope, enabled: false)
                        }.buttonStyle(.borderless).frame(minHeight: 44)
                    case .blocked:
                        Text(cabinText("Blocked", "停止中", "已阻止", "已阻擋"))
                        Button(cabinText("Allow requests again", "確認を再開", "再次允许请求", "再次允許要求")) { phone.allowPrompts(scope, enabled: true) }
                            .buttonStyle(.borderless).frame(minHeight: 44)
                            .disabled(!phone.canConfigure)
                    }
                }
            }
        } header: {
            Text(cabinText("What Muse can read", "Museの読み取り許可", "Muse 可以读取的内容", "Muse 可以讀取的內容"))
        } footer: {
            Text(cabinText("Sharing is optional for each category. Declining a request or waiting 40 seconds blocks that category until you enable requests again. Deleting local history cannot remove copies already shared.",
                           "読み取りは種類ごとに選べます。拒否または40秒の時間切れで、その種類の依頼は再開するまで停止します。このiPadの履歴を削除しても共有済みのデータは削除できません。",
                      "你可以按类别选择是否分享。拒绝或等待 40 秒后，该类别的请求将被阻止，直到你重新允许。删除本地记录不会删除已经分享的副本。", "你可以依類別選擇是否分享。拒絕或等候 40 秒後，該類別的要求會被阻擋，直到你重新允許。刪除本機記錄不會刪除已分享的副本。"))
        }
    }

    private var voice: some View {
        let permission = phone.speechPermission
        let enabled = preferences.spokenDecisions == true
        return Section {
            Toggle(cabinText("Accept a spoken yes or no", "「はい」「いいえ」を声で受け付ける",
                      "接受语音回答“是”或“否”", "接受語音回答「是」或「否」"), isOn: Binding(
                get: { preferences.spokenDecisions == true },
                set: { value in
                    if !value { phone.setSpokenDecisions(false) }
                    else if let id = phone.prepareSpokenDecisions() { decision = .voice(id) }
                }))
                .disabled(!enabled && (permission != .allowed || phone.requestingSpeech ||
                                       phone.bus?.passcodeSet != false || phone.callInProgress))
                .accessibilityIdentifier("phone.spokenDecisions")
            if phone.bus?.passcodeSet == true {
                Text(cabinText("A settings passcode is set. Use touch for every decision.",
                               "設定用パスコードがあるため、すべての確認にタッチが必要です。",
                          "已设置密码。每次确认都必须使用触控操作。", "已設定密碼。每次確認都必須以觸控操作。"))
            } else if phone.requestingSpeech {
                Text(cabinText("Waiting for iPad permission. After allowing access, turn on the switch and confirm.",
                               "iPadの許可を待っています。許可した後、このスイッチをオンにして確認してください。",
                          "正在等待 iPad 授权。允许后，请打开开关并确认。", "正在等候 iPad 授權。允許後，請開啟開關並確認。"))
            } else if permission == .undecided {
                Text(cabinText("Allow Speech Recognition first. Then return here, turn on the switch and confirm. Permission alone leaves spoken answers off.",
                               "まずiPadの音声認識を許可してください。許可しただけではオンになりません。ここに戻り、スイッチをオンにして確認してください。",
                          "请先允许语音识别，再返回这里打开开关并确认。仅授权不会启用语音回答。", "請先允許語音辨識，再返回此處開啟開關並確認。僅授權不會啟用語音回答。"))
                Button(cabinText("Allow Speech Recognition", "音声認識を許可", "允许语音识别", "允許語音辨識")) { phone.requestSpeechPermission() }
                    .disabled(!phone.canConfigure)
                    .accessibilityIdentifier("phone.allowSpeech")
            } else if permission == .denied {
                Text(cabinText("Speech Recognition is off or restricted. Check iPad Settings, then return here and turn on the switch. You can still use touch.",
                               "音声認識がオフまたは制限中です。iPadの設定を確認し、ここに戻ってスイッチをオンにしてください。タッチは引き続き使えます。",
                          "语音识别已关闭或受限。请检查 iPad 设置后返回这里打开开关。你仍可使用触控操作。", "語音辨識已關閉或受限。請檢查 iPad 設定後返回此處開啟開關。你仍可使用觸控操作。"))
                openSettings
            } else if phone.speechUnavailable {
                Text(cabinText("On-device recognition is unavailable. Check your language and try again, or use touch.",
                               "端末内で認識できません。言語を確認して再試行するか、タッチを使ってください。",
                          "本机语音识别不可用。请检查语言后重试，或使用触控操作。", "本機語音辨識無法使用。請檢查語言後再試一次，或使用觸控操作。"))
            } else if !enabled {
                Text(cabinText("Speech Recognition is allowed. To use spoken answers, turn on the switch and confirm.",
                               "音声認識は許可済みです。声で返事をするには、スイッチをオンにして確認してください。",
                          "已允许语音识别。如需使用语音回答，请打开开关并确认。", "已允許語音辨識。如要使用語音回答，請開啟開關並確認。"))
                    .accessibilityIdentifier("phone.confirmSpeech")
            }
        } header: {
            Text(cabinText("During a voice conversation", "音声での会話中", "语音对话期间", "語音對話期間"))
        } footer: {
            Text(cabinText("While a phone request is visible, Muse receives no microphone audio. If enabled, this iPad can recognize one short answer locally. Yes shares once or opens the only proposed number. No declines. Anyone nearby can speak. Use touch for multiple choices, ongoing access or unavailable recognition.",
                           "電話の確認画面を表示中はマイクの音声をMuseに送りません。有効にすると、このiPadで短い返事を1回だけ認識します。「はい」は今回のみ共有、または候補1件の発信画面を開き、「いいえ」は拒否します。近くの人の声にも反応します。複数候補や継続許可、認識できない場合は画面で確認してください。",
                      "显示手机请求时，Muse 不会收到麦克风音频。启用后，iPad 可在本机识别一次简短回答。“是”仅分享一次或打开唯一建议的号码，“否”表示拒绝。附近的任何人都可以说话。多项选择、持续授权或无法识别语音时，请用触控操作。", "顯示手機要求時，Muse 不會收到麥克風音訊。啟用後，iPad 可在本機辨識一次簡短回答。「是」僅分享一次或開啟唯一建議的號碼，「否」表示拒絕。附近的任何人都可以說話。多項選擇、持續授權或無法辨識語音時，請用觸控操作。"))
        }
    }

    private var limits: some View {
        Section {
            Label(cabinText("Call recording is off and unavailable", "通話録音はオフ・利用不可", "通话录音已关闭且不可用", "通話錄音已關閉且無法使用"), systemImage: "mic.slash")
            Text(cabinText(
                "Use the calling app to answer, decline, end, mute or transfer calls. MusePad cannot access system call audio, record calls or start a private aside. You can choose existing audio you have permission to share under Send a file.",
                "応答、拒否、終了、消音、転送は通話アプリで行ってください。MusePadではシステムの通話音声の取得、録音、通話中の非公開会話はできません。共有許可のある既存の音声は「ファイルを送る」で別途選べます。",
                "请使用通话应用接听、拒绝、结束、静音或转接电话。MusePad 无法访问系统通话音频、录制电话或在通话中进行私下交流。可以在“发送文件”中单独选择已有且已获分享许可的音频。",
                "請使用通話 App 接聽、拒絕、結束、靜音或轉接電話。MusePad 無法取用系統通話音訊、錄製電話或在通話中私下交談。可以在「傳送檔案」中另行選擇已有且已獲分享許可的音訊。"))
                .foregroundStyle(.secondary)
        } header: {
            Text(cabinText("System controls", "システム側の操作", "系统控制", "系統控制"))
        }
    }
}
#endif
