#if os(iOS)
import SwiftUI

extension PhonePerson.Label {
    var title: String {
        switch self {
        case .mobile: return cabinText("Mobile", "携帯", "手机", "手機")
        case .home: return cabinText("Home", "自宅", "住宅", "住家")
        case .work: return cabinText("Work", "勤務先", "工作", "公司")
        case .other: return cabinText("Other", "その他", "其他", "其他")
        }
    }
}

extension PhoneCallEntry.Kind {
    var title: String {
        switch self {
        case .unknown: return cabinText("Incoming · outcome unknown", "着信・結果不明", "来电 · 结果未知", "來電 · 結果不明")
        case .answered: return cabinText("Incoming · connected", "着信・接続を確認", "来电 · 已接通", "來電 · 已接通")
        case .outgoing: return cabinText("Outgoing", "発信", "去电", "撥出")
        case .missed: return cabinText("Missed", "不在着信", "未接来电", "未接來電")
        }
    }
}

extension PhoneScope {
    var title: String {
        switch self {
        case .calls: return cabinText("Observed calls", "確認できた通話", "观察到的通话", "觀察到的通話")
        case .notifications: return cabinText("Received iPhone notes", "iPhoneから受け取ったメモ",
                  "来自 iPhone 的备忘录", "來自 iPhone 的備忘錄")
        case .contacts: return cabinText("Selected contacts", "選択した連絡先", "已选联系人", "所選聯絡人")
        case .light: return cabinText("Brightness", "明るさ", "亮度", "亮度")
        case .proximity: return cabinText("iPhone proximity", "iPhoneの近さ", "iPhone 远近", "iPhone 遠近")
        }
    }
}

struct PhoneOverlay: View {
    @ObservedObject var phone: MusePhone

    var body: some View {
        if phone.usable, let review = phone.review, !review.local {
            ZStack {
                Color.black.opacity(0.48).ignoresSafeArea()
                PhoneDecisionPanel(phone: phone, question: review)
                    .id(review.id)
                    .onAppear { phone.displayed(review.id) }
                    .onDisappear { phone.stopVoice(review.id) }
                    .frame(maxWidth: 530, maxHeight: 710)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                    .environment(\.colorScheme, .dark)
                    .padding(.horizontal, 16)
                    .padding(.top, phone.bus?.media.inCall == true ? 64 : 18)
                    .padding(.bottom, 18)
            }
            .accessibilityAddTraits(.isModal)
            .privacySensitive()
        } else if phone.usable, !phone.banners.cards.isEmpty,
                  phone.bus?.phoneCardVisible == false, phone.bus?.media.invitation == nil {
            PhoneNoticeCards(cards: phone.banners.cards) { id in
                guard phone.usable, phone.bus?.phoneCardVisible == false, phone.bus?.media.invitation == nil,
                      phone.banners.cards.contains(where: { $0.id == id }) else { return }
                phone.dismissNote(id)
            }
        }
    }
}

struct PhoneNoticeCards: View {
    let cards: [PhoneNotice]
    let dismiss: (UUID) -> Void
    @Environment(\.roomBannerFrame) private var bounds

    var body: some View {
        if let bounds {
            RoomNoticeSlot(bounds: bounds) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(cards) { card in banner(card) }
                }
            }
            .privacySensitive()
        }
    }

    private func banner(_ card: PhoneNotice) -> some View {
        let compact = (bounds?.width ?? 0) < 285
        let padding = min(14, max(0, ((bounds?.height ?? 72) - 44) / 2))
        let close = Button { dismiss(card.id) } label: {
            Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("room.phoneNotice.dismiss")
        .accessibilityLabel(cabinText("Hide note", "メモを隠す", "隐藏备忘录", "隱藏備忘錄"))
        return HStack(alignment: .top, spacing: 8) {
            if !compact {
                Image(systemName: "iphone").font(.title2).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    if compact { Image(systemName: "iphone").accessibilityHidden(true) }
                    Text(verbatim: card.heading()).font(.headline).lineLimit(2)
                }
                Text(verbatim: card.message).lineLimit(2)
                HStack {
                    if !compact { Text("MusePad") }
                    Text(card.time, style: .relative)
                }.font(.caption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            close
        }
        .padding(.horizontal, compact ? 10 : 14)
        .padding(.vertical, padding)
        .foregroundStyle(.white)
        .cabinGlass()
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .environment(\.colorScheme, .dark)
        .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { gesture in
            if gesture.translation.height < -26 && -gesture.translation.height > abs(gesture.translation.width) {
                dismiss(card.id)
            }
        })
    }
}

struct PhoneRingCard: View {
    @ObservedObject var phone: MusePhone
    var body: some View {
        if phone.usable, let event = phone.calls.card ?? phone.ending {
            let ended = phone.ending?.id == event.id
            ScrollView {
                VStack(spacing: 18) {
                    Image(systemName: ended ? "phone.down.fill" : "phone.fill")
                        .font(.system(size: 32, weight: .semibold))
                        .frame(width: 74, height: 74)
                        .background(.white.opacity(0.16), in: Circle())
                        .accessibilityHidden(true)
                    Text(status(event.event, ended: ended)).font(.title2.bold())
                    Text(cabinText("iPad call · identity unavailable", "iPadの通話・相手の情報なし",
                              "iPad 通话 · 对方身份未知", "iPad 通話 · 對方身分不明")).font(.headline)
                    if let connected = event.connectedSince {
                        VStack {
                            Text(cabinText("Observed since connection", "接続を確認してからの時間", "接通后观察到的时间", "接通後觀察到的時間")).font(.footnote)
                            if ended, let finish = phone.endedAt {
                                let interval = max(0, Int(finish.timeIntervalSince(connected)))
                                Text(Duration.seconds(interval).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 2))))
                                    .monospacedDigit()
                            } else {
                                Text(connected, style: .timer).monospacedDigit().font(.title2)
                            }
                        }
                    }
                    if !ended {
                        ForEach(phone.calls.otherCards) { other in
                            Label(cabinText("Other call", "別の通話", "其他通话", "其他通話") + " · " + status(other.event, ended: false),
                                  systemImage: other.event.ringing ? "phone.badge.waveform" : "phone.fill")
                                .font(.headline)
                                .padding(12)
                                .frame(maxWidth: .infinity)
                                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 16))
                                .accessibilityIdentifier("phone.other")
                        }
                        Text(cabinText("Use the calling app for controls. Hiding this card leaves the call unchanged.",
                                       "操作は通話アプリで行ってください。カードを隠しても通話には影響しません。",
                                  "请在通话应用中操作。隐藏此卡片不会影响通话。", "請在通話 App 中操作。隱藏此卡片不會影響通話。"))
                        if event.event.connected && !event.event.held {
                            PhoneCallNoteComposer(phone: phone, call: event.id)
                        }
                        Button { phone.dismissCall(event.id) } label: {
                            Label(cabinText("Hide this card", "このカードを隠す", "隐藏此卡片", "隱藏此卡片"), systemImage: "eye.slash")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)
                        .accessibilityIdentifier("phone.dismiss")
                    }
                }
                .frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .padding(24)
            }
            .id(event.id)
            .privacySensitive()
        } else if let id = phone.companionCard {
            CompanionPauseCard(phone: phone, id: id).id(id)
        }
    }

    private func status(_ event: PhoneObservation, ended: Bool) -> String {
        if ended { return cabinText("Call ended", "通話終了", "通话已结束", "通話已結束") }
        if event.held { return cabinText("On hold", "保留中", "通话保留中", "通話保留中") }
        if event.connected { return cabinText("Connected", "通話中", "已接通", "已接通") }
        if event.outgoing { return cabinText("Outgoing call", "発信中", "正在拨出", "正在撥出") }
        return cabinText("Incoming call", "着信中", "来电", "來電")
    }
}

struct PhoneDecisionPanel: View {
    @ObservedObject var phone: MusePhone
    let question: PhoneReview
    @State private var selected: String?

    private var choice: PhoneChoice? {
        if question.choices.count == 1 { return question.choices.first }
        return question.choices.first(where: { $0.id == selected })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top) {
                        requestTitle.fixedSize()
                        Spacer(minLength: 8)
                        requestTimer
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        requestTitle
                        requestTimer
                    }
                }
                if !question.local, phone.dialJob == nil, let status = phone.voiceEvent { voiceHint(status) }
                if let job = phone.dialJob, job.source.review == question.id {
                    if job.offer.awaitingReceipt {
                        ProgressView(cabinText("Waiting for iPhone confirmation…", "iPhoneからの確認待ち…",
                                               "正在等待 iPhone 确认…", "正在等候 iPhone 確認…"))
                        Text(cabinText(
                            "The final step can no longer be cancelled here. Check the iPhone. Do not repeat the request.",
                            "最終操作はこの画面から取り消せません。依頼を繰り返さず、iPhoneを確認してください。",
                            "无法在此处取消最后一步。请检查 iPhone，不要重复请求。",
                            "無法在此處取消最後一步。請檢查 iPhone，請勿重複要求。"))
                            .accessibilityIdentifier("phone.companion.receipt")
                    } else if job.offer.picksNumber {
                        CompanionSelectionPanel(phone: phone, job: job)
                    } else {
                        CompanionDialWaiting()
                    }
                } else if question.locked {
                    Text(cabinText("Verify access before reviewing private details. This does not approve the request.",
                                   "個人情報の表示には本人確認が必要です。本人確認だけでは依頼を許可しません。",
                              "请先验证身份再查看私人信息。验证不会批准此请求。", "請先驗證身分再查看私人資訊。驗證不會核准此要求。"))
                    Button {
                        phone.unlock(question.id)
                    } label: {
                        Label(cabinText("Verify and review", "本人確認して内容を見る", "验证身份并查看", "驗證身分並查看"), systemImage: "lock")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.teal)
                } else if let request = question.operation, let scope = request.readScope {
                    readRequest(request, scope: scope)
                } else {
                    numbers
                }
            }
            .disabled(phone.verificationPending)
            .padding(22)
        }
        // Refusal must remain reachable without scrolling past long privacy
        // notices, candidate lists or large text in the available 40 seconds.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if phone.dialJob?.offer.awaitingReceipt != true {
                Button(role: .cancel) { phone.answer(.declined, id: question.id) } label: {
                    Text(question.local ? cabinText("Cancel", "キャンセル", "取消", "取消") : cabinText("Decline", "拒否", "拒绝", "拒絕"))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("phone.cancel")
                .disabled(phone.verificationPending)
                .padding(.horizontal, 22)
                .padding(.vertical, 8)
                .background(.regularMaterial)
            }
        }
        .privacySensitive()
    }

    private var requestTitle: some View {
        Label(heading, systemImage: question.operation?.readScope == nil ? "phone.arrow.up.right" : "hand.raised.fill")
            .font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
    }

    private var requestTimer: some View {
        Text(timerInterval: question.created...question.deadline, countsDown: true)
            .font(.headline.monospacedDigit()).fixedSize()
            .accessibilityLabel(cabinText("Time remaining", "残り時間", "剩余时间", "剩餘時間"))
    }

    private func voiceHint(_ status: PhoneVoiceEvent) -> some View {
        let message: String
        switch status {
        case .waiting:
            message = cabinText("Voice opens after two seconds. Wait for the microphone or tap below now.",
                                "音声は2秒後からです。マイクの表示を待つか、今すぐ下のボタンで選べます。",
                      "将在 2 秒后开始接收语音。请等麦克风出现，或现在点按下方按钮。", "將在 2 秒後開始接收語音。請等麥克風出現，或現在點選下方按鈕。")
        case .listening:
            if let number = question.choices.first?.destination.number {
                message = cabinText("Listening on this iPad. Say “yes” to open " + number + " or “no” to decline.",
                                    "このiPadで確認中です。「はい」で" + number + "の発信画面を開き、「いいえ」で拒否します。",
                          "正在这台 iPad 上聆听。说“是”以打开号码 \(number)，说“否”以拒绝。", "正在這部 iPad 上聆聽。說「是」以開啟號碼 \(number)，說「否」以拒絕。")
            } else {
                message = cabinText("Listening on this iPad. Say “yes” to share once or “no” to decline. Ongoing access requires a tap.",
                                    "このiPadで確認中です。「はい」で今回のみ共有し、「いいえ」で拒否します。継続許可はタップで選びます。",
                          "正在这台 iPad 上聆听。说“是”以仅分享一次，说“否”以拒绝。持续授权需要点按。", "正在這部 iPad 上聆聽。說「是」以僅分享一次，說「否」以拒絕。持續授權需要點選。")
            }
        case .processing, .answer, .widget:
            message = cabinText("Checking your answer on this iPad…", "このiPadで返事を確認中です…",
                      "正在这台 iPad 上确认你的回答…", "正在這部 iPad 上確認你的回答…")
        case .touch:
            message = cabinText("Use the buttons to decide. Voice confirmation is off for this request.",
                                "今回は声で確認できません。画面のボタンを使ってください。",
                      "请使用按钮确认。此请求已关闭语音确认。", "請使用按鈕確認。此要求已關閉語音確認。")
        }
        return Label(message, systemImage: status == .listening ? "mic.fill" : "hand.tap")
            .font(.callout.weight(.medium))
            .accessibilityIdentifier("phone.voiceStatus")
    }

    private var heading: String {
        if let scope = question.operation?.readScope { return scope.title }
        return cabinText("Review number", "発信先を確認", "核对号码", "核對號碼")
    }

    @ViewBuilder private func readRequest(_ request: PhoneOperation, scope: PhoneScope) -> some View {
        Text(cabinText("Share these details with your paired Muse?", "接続中のMuseに次の情報を共有しますか？",
                  "与配对的 Muse 分享这些信息吗？", "要與配對的 Muse 分享這些資訊嗎？"))
            .font(.headline)
        switch request {
        case .candidates(let query, let matches):
            Text(cabinText(
                "Share the names, number types and phone numbers of these matches with Muse to choose one? This does not place a call. Opening a number requires another confirmation.",
                "1件に絞るため、以下の候補の名前、番号の種類、電話番号をMuseに共有しますか？ここでは発信しません。発信画面を開く前に改めて確認します。",
                "要与 Muse 共享以下候选人的姓名、号码类型和电话号码以便选择吗？此操作不会拨号。打开拨号界面之前会再次确认。",
                "要與 Muse 分享以下候選人的姓名、號碼類型和電話號碼以便選擇嗎？此操作不會撥號。開啟撥號畫面之前會再次確認。"))
            LabeledContent(cabinText("Search", "検索", "搜索", "搜尋")) { Text(verbatim: query) }
            ForEach(matches) { item in
                LabeledContent {
                    Text(item.kind.title)
                } label: {
                    Text(verbatim: item.name)
                }
            }
            .accessibilityIdentifier("phone.candidates")
        case .lightNow:
            if phone.archive.lightSensor == nil {
                Text(cabinText("Current screen brightness only. No external light sensor is selected.",
                               "現在の画面の明るさだけを共有します。外部照度センサーは未選択です。",
                               "仅共享当前屏幕亮度。未选择外部光照传感器。",
                               "只分享目前的螢幕亮度。尚未選擇外接照度感測器。"))
            } else {
                Text(cabinText("Current screen brightness and, when available, the light measured at the selected Bluetooth sensor’s location.",
                               "現在の画面の明るさと、取得できる場合は選択したBluetoothセンサーの設置場所で測った照度を共有します。",
                               "共享当前屏幕亮度，以及所选蓝牙传感器在其所在位置测得的照度（若可用）。",
                               "分享目前的螢幕亮度，以及所選藍牙感測器在其所在位置測得的照度（若可用）。"))
            }
        case .nearby:
            Text(cabinText("Share the selected iPhone’s connection, estimated proximity and measured signal strength.",
                           "登録したiPhoneの接続状態、おおよその近さ、測定した電波強度を共有します。",
                           "共享所选 iPhone 的连接状态、大致远近和实测信号强度。",
                           "分享所選 iPhone 的連線狀態、大致遠近和實測訊號強度。"))
        case .lightLog, .nearbyLog:
            if !phone.archive.preferences.logging {
                Text(cabinText("Only the fact that logging is off will be shared.",
                               "記録がオフであることだけを共有します。",
                               "只会共享记录功能已关闭的状态。", "只會分享記錄功能已關閉的狀態。"))
            } else if request == .lightLog {
                Text(cabinText("Share the past 24 hours of times, screen brightness and any light readings recorded at the selected Bluetooth sensor’s location.",
                               "過去24時間の時刻、画面の明るさ、記録がある場合は選択したBluetoothセンサーの設置場所で測った照度を共有します。",
                               "共享过去 24 小时的时间、屏幕亮度，以及所选蓝牙传感器在其所在位置记录的照度（若有）。",
                               "分享過去 24 小時的時間、螢幕亮度，以及所選藍牙感測器在其所在位置記錄的照度（若有）。"))
            } else {
                Text(cabinText("Share the last 24 hours of times, proximity and signal readings for the selected iPhone.",
                               "登録したiPhoneについて過去24時間の時刻、近さ、電波強度を共有します。",
                               "共享所选 iPhone 过去 24 小时的时间、远近和信号强度。",
                               "分享所選 iPhone 過去 24 小時的時間、遠近和訊號強度。"))
            }
        case .contacts(let query):
            Text(cabinText("Up to ten matching selected contacts, including names, readings and phone numbers.",
                           "選択した連絡先のうち一致した最大10件の名前、読み、電話番号を共有します。",
                      "最多 10 位符合条件的已选联系人，包括姓名、读音和电话号码。", "最多 10 位符合條件的所選聯絡人，包括姓名、讀音和電話號碼。"))
            LabeledContent(cabinText("Search", "検索", "搜索", "搜尋")) { Text(verbatim: query) }
        case .calls(let kind, let query, let limit):
            Text(cabinText("Up to \(limit) observed call times and states. No caller identity or audio.",
                           "確認できた通話の日時と状態を最大\(limit)件共有します。相手の情報や音声は含みません。",
                      "最多 \(limit) 条观察到的通话时间和状态。不含通话方身份或音频。", "最多 \(limit) 筆觀察到的通話時間和狀態。不含通話方身分或音訊。"))
            LabeledContent(cabinText("Filter", "種類", "筛选", "篩選"), value: kind?.title ?? cabinText("All", "すべて", "全部", "全部"))
            if let query { LabeledContent(cabinText("Search", "検索", "搜索", "搜尋")) { Text(verbatim: query) } }
        case .notifications(let limit):
            Text(cabinText("Up to \(limit) recent notes sent from the iPhone helper. Includes message text, app ID and receipt time.",
                           "iPhoneから送信したメモの本文、アプリID、受信日時を最新\(limit)件まで共有します。",
                      "最多 \(limit) 条最近从 iPhone 助手发送的备忘录，包括消息正文、应用 ID 和接收时间。", "最多 \(limit) 則最近從 iPhone 助手傳送的備忘錄，包括訊息內文、App ID 和接收時間。"))
        default: EmptyView()
        }
        if scope == .light || scope == .proximity {
            Text(cabinText("Ongoing access includes current readings and history in this category.",
                           "継続許可は、この種類の現在値と履歴の両方に適用されます。",
                           "持续允许包括本类别的当前读数和历史记录。", "持續允許包括此類別的目前讀數和歷史記錄。"))
                .font(.callout.weight(.medium))
        }
        Text(cabinText("Muse may retain shared data. Ongoing access covers future requests in this category, including new entries. You can revoke it in Phone settings. Declining or timing out blocks further requests until you enable them again.",
                       "Muse側にデータが残る場合があります。継続許可は新しい項目を含む同じ種類の今後の依頼にも適用されます。「スマートフォン」設定で解除できます。拒否または時間切れの後は、設定で再開するまで依頼を停止します。",
                  "Muse 可能会保留分享的数据。持续授权涵盖此类别以后的请求，包括新增内容。你可在“手机”设置中撤销授权。拒绝或超时将阻止后续请求，直到你再次启用。", "Muse 可能會保留分享的資料。持續授權涵蓋此類別以後的要求，包括新增內容。你可在「手機」設定中撤銷授權。拒絕或逾時會阻擋後續要求，直到你再次啟用。"))
            .font(.footnote).foregroundStyle(.secondary)
        Button { phone.answer(.once, id: question.id) } label: {
            Text(cabinText("Allow once", "今回のみ許可", "仅允许一次", "僅允許一次")).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(red: 0.04, green: 0.38, blue: 0.35))
        .accessibilityIdentifier("phone.once")
        Button { phone.answer(.ongoing, id: question.id) } label: {
            Text(cabinText("Allow ongoing access", "継続して許可", "允许持续访问", "允許持續取用")).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("phone.ongoing")
    }

    @ViewBuilder private var numbers: some View {
        Text(cabinText("The system chooses the calling app and may ask again. Opening the dialer ends a Muse conversation. No directory results are sent to Muse.",
                       "発信アプリはシステムが選び、もう一度確認する場合があります。発信画面を開くとMuseとの会話は終了します。連絡先の検索結果はMuseに送りません。",
                  "系统会选择通话应用，可能再次要求确认。打开拨号界面会结束与 Muse 的对话，不会向 Muse 发送通讯录查询结果。", "系統會選擇通話 App，可能再次要求確認。開啟撥號畫面會結束與 Muse 的對話，不會向 Muse 傳送通訊錄查詢結果。"))
        if question.choices.count > 1 {
            Text(cabinText("Choose one destination", "発信先を1つ選択", "选择一个拨号目标", "選擇一個撥號對象")).font(.headline)
        }
        ForEach(question.choices) { option in
            if question.choices.count == 1 {
                destination(option)
            } else {
                Button { selected = option.id } label: {
                    HStack(alignment: .center) {
                        destination(option)
                        Spacer(minLength: 10)
                        Image(systemName: choice == option ? "checkmark.circle.fill" : "circle")
                            .font(.title2).accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .padding(12)
                    .background(.secondary.opacity(0.11), in: RoundedRectangle(cornerRadius: 14))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(choice == option ? .isSelected : [])
            }
        }
        if let choice {
            if phone.available(choice) {
                Button { phone.answer(.dial(choice), id: question.id) } label: {
                    Label(cabinText("Open dialer on iPad", "iPadで発信画面を開く", "在 iPad 上打开拨号界面", "在 iPad 上開啟撥號畫面"), systemImage: "phone")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.04, green: 0.38, blue: 0.35))
                .accessibilityIdentifier("phone.handoff")
            } else if phone.archive.preferences.systemDialing == false {
                Text(cabinText("System handoff is off in Phone settings.", "「スマートフォン」設定で発信の引き継ぎがオフになっています。",
                               "已在“手机”设置中关闭系统拨号。", "已在「手機」設定中關閉系統撥號。")).font(.callout)
            } else if phone.companionOption(choice) == nil {
                Text(phone.handoffUnavailable).font(.callout)
            }
            if let source = phone.companionOption(choice), source.review == question.id {
                CompanionDialButton(phone: phone, source: source, choice: choice)
            }
        }
        Text(cabinText("For emergencies use your phone’s emergency controls directly.",
                       "緊急時は電話機の緊急通報機能を直接使ってください。",
                  "紧急情况请直接使用手机的紧急呼叫功能。", "緊急情況請直接使用手機的緊急撥號功能。")).font(.footnote).foregroundStyle(.secondary)
    }

    private func destination(_ item: PhoneChoice) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: item.name.isEmpty ? cabinText("Phone number", "電話番号", "电话号码", "電話號碼") : item.name).font(.headline)
            Text(verbatim: item.destination.number).font(.title3.monospacedDigit()).environment(\.layoutDirection, .leftToRight)
            Text(item.kind.title).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.leading)
    }
}
#endif
