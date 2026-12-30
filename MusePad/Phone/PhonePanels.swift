#if os(iOS)
import SwiftUI

extension PhonePerson.Label {
    var title: String {
        switch self {
        case .mobile: return cabinText("Mobile", "携帯")
        case .home: return cabinText("Home", "自宅")
        case .work: return cabinText("Work", "勤務先")
        case .other: return cabinText("Other", "その他")
        }
    }
}

extension PhoneCallEntry.Kind {
    var title: String {
        switch self {
        case .unknown: return cabinText("Incoming · outcome unknown", "着信・結果不明")
        case .answered: return cabinText("Incoming · connected", "着信・接続を確認")
        case .outgoing: return cabinText("Outgoing", "発信")
        case .missed: return cabinText("Missed", "不在着信")
        }
    }
}

extension PhoneScope {
    var title: String {
        switch self {
        case .calls: return cabinText("Observed calls", "確認できた通話")
        case .notifications: return cabinText("Received iPhone notes", "iPhoneから受け取ったメモ")
        case .contacts: return cabinText("Selected contacts", "選択した連絡先")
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
                    .padding(.top, phone.bus.media.inCall ? 64 : 18)
                    .padding(.bottom, 18)
            }
            .accessibilityAddTraits(.isModal)
            .privacySensitive()
        } else if phone.usable, !phone.banners.cards.isEmpty,
                  !phone.bus.phoneCardVisible, phone.bus.media.invitation == nil {
            GeometryReader { box in
                let narrow = box.size.width < 580
                let top: CGFloat = narrow ? 80 : 14
                let width = min(400, max(0, box.size.width - (narrow ? 32 : 216)))
                // Leave the update badge, settings and the in-call buttons free.
                ViewThatFits(in: .vertical) {
                    stack
                    ScrollView { stack }.scrollBounceBehavior(.basedOnSize)
                }
                .frame(width: width)
                .frame(maxHeight: max(72, box.size.height - top - 95), alignment: .top)
                .padding(.leading, 16).padding(.top, top)
            }
            .privacySensitive()
        }
    }

    private var stack: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(phone.banners.cards) { card in banner(card) }
        }
    }

    private func banner(_ card: PhoneNotice) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "iphone").font(.title2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: card.title).font(.headline).lineLimit(2)
                Text(verbatim: card.message).lineLimit(2)
                HStack {
                    Text("MusePad")
                    Text(card.time, style: .relative)
                }.font(.caption)
            }
            Spacer(minLength: 0)
            Button { phone.dismissNote(card.id) } label: {
                Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(cabinText("Hide note", "メモを隠す"))
        }
        .padding(14)
        .foregroundStyle(.white)
        .cabinGlass()
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .environment(\.colorScheme, .dark)
        .gesture(DragGesture(minimumDistance: 24).onEnded { gesture in
            if gesture.translation.height < -26 && -gesture.translation.height > abs(gesture.translation.width) {
                phone.dismissNote(card.id)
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
                    Text(cabinText("iPad call · identity unavailable", "iPadの通話・相手の情報なし")).font(.headline)
                    if let connected = event.connectedSince {
                        VStack {
                            Text(cabinText("Observed since connection", "接続を確認してからの時間")).font(.footnote)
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
                            Label(cabinText("Other call", "別の通話") + " · " + status(other.event, ended: false),
                                  systemImage: other.event.ringing ? "phone.badge.waveform" : "phone.fill")
                                .font(.headline)
                                .padding(12)
                                .frame(maxWidth: .infinity)
                                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 16))
                                .accessibilityIdentifier("phone.other")
                        }
                        Text(cabinText("Use the calling app for controls. Hiding this card leaves the call unchanged.",
                                       "操作は通話アプリで行ってください。カードを隠しても通話には影響しません。"))
                        Button { phone.dismissCall(event.id) } label: {
                            Label(cabinText("Hide this card", "このカードを隠す"), systemImage: "eye.slash")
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
        }
    }

    private func status(_ event: PhoneObservation, ended: Bool) -> String {
        if ended { return cabinText("Call ended", "通話終了") }
        if event.held { return cabinText("On hold", "保留中") }
        if event.connected { return cabinText("Connected", "通話中") }
        if event.outgoing { return cabinText("Outgoing call", "発信中") }
        return cabinText("Incoming call", "着信中")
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
                HStack(alignment: .top) {
                    Label(heading, systemImage: question.choices.isEmpty ? "hand.raised.fill" : "phone.arrow.up.right")
                        .font(.title3.bold())
                    Spacer(minLength: 8)
                    Text(timerInterval: question.created...question.deadline, countsDown: true)
                        .font(.headline.monospacedDigit())
                        .frame(width: 80, alignment: .trailing)
                        .accessibilityLabel(cabinText("Time remaining", "残り時間"))
                }
                if !question.local, let status = phone.voiceEvent { voiceHint(status) }
                if question.locked {
                    Text(cabinText("Verify access before reviewing private details. This does not approve the request.",
                                   "個人情報の表示には本人確認が必要です。本人確認だけでは依頼を許可しません。"))
                    Button {
                        phone.unlock(question.id)
                    } label: {
                        Label(cabinText("Verify and review", "本人確認して内容を見る"), systemImage: "lock")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.teal)
                } else if let request = question.operation, let scope = request.readScope {
                    readRequest(request, scope: scope)
                } else {
                    numbers
                }
                Button(role: .cancel) { phone.answer(.declined, id: question.id) } label: {
                    Text(question.local ? cabinText("Cancel", "キャンセル") : cabinText("Decline", "拒否"))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("phone.cancel")
            }
            .disabled(phone.verificationPending)
            .padding(22)
        }
        .privacySensitive()
    }

    private func voiceHint(_ status: PhoneVoiceEvent) -> some View {
        let message: String
        switch status {
        case .waiting:
            message = cabinText("Voice opens after two seconds. Wait for the microphone or tap below now.",
                                "音声は2秒後からです。マイクの表示を待つか、今すぐ下のボタンで選べます。")
        case .listening:
            if let number = question.choices.first?.destination.number {
                message = cabinText("Listening on this iPad. Say “yes” to open " + number + " or “no” to decline.",
                                    "このiPadで確認中です。「はい」で" + number + "の発信画面を開き、「いいえ」で拒否します。")
            } else {
                message = cabinText("Listening on this iPad. Say “yes” to share once or “no” to decline. Ongoing access requires a tap.",
                                    "このiPadで確認中です。「はい」で今回のみ共有し、「いいえ」で拒否します。継続許可はタップで選びます。")
            }
        case .processing, .answer, .widget:
            message = cabinText("Checking your answer on this iPad…", "このiPadで返事を確認中です…")
        case .touch:
            message = cabinText("Use the buttons to decide. Voice confirmation is off for this request.",
                                "今回は声で確認できません。画面のボタンを使ってください。")
        }
        return Label(message, systemImage: status == .listening ? "mic.fill" : "hand.tap")
            .font(.callout.weight(.medium))
            .accessibilityIdentifier("phone.voiceStatus")
    }

    private var heading: String {
        if let scope = question.operation?.readScope { return scope.title }
        return cabinText("Review number", "発信先を確認")
    }

    @ViewBuilder private func readRequest(_ request: PhoneOperation, scope: PhoneScope) -> some View {
        Text(cabinText("Share these details with your paired Muse?", "接続中のMuseに次の情報を共有しますか？"))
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
            Text(cabinText("Current screen brightness. Ambient light is unavailable on this iPad.",
                           "現在の画面の明るさを共有します。このiPadでは周囲の照度は取得できません。",
                           "共享当前屏幕亮度。这台 iPad 无法读取环境光照度。",
                           "分享目前的螢幕亮度。這部 iPad 無法讀取環境光照度。"))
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
                Text(cabinText("Share the last 24 hours of times and screen brightness. Ambient light is unavailable.",
                               "過去24時間の時刻と画面の明るさを共有します。周囲の照度は取得できません。",
                               "共享过去 24 小时的时间和屏幕亮度。无法读取环境光照度。",
                               "分享過去 24 小時的時間和螢幕亮度。無法讀取環境光照度。"))
            } else {
                Text(cabinText("Share the last 24 hours of times, proximity and signal readings for the selected iPhone.",
                               "登録したiPhoneについて過去24時間の時刻、近さ、電波強度を共有します。",
                               "共享所选 iPhone 过去 24 小时的时间、远近和信号强度。",
                               "分享所選 iPhone 過去 24 小時的時間、遠近和訊號強度。"))
            }
        case .contacts(let query):
            Text(cabinText("Up to ten matching selected contacts, including names, readings and phone numbers.",
                           "選択した連絡先のうち一致した最大10件の名前、読み、電話番号を共有します。"))
            LabeledContent(cabinText("Search", "検索")) { Text(verbatim: query) }
        case .calls(let kind, let query, let limit):
            Text(cabinText("Up to \(limit) observed call times and states. No caller identity or audio.",
                           "確認できた通話の日時と状態を最大\(limit)件共有します。相手の情報や音声は含みません。"))
            LabeledContent(cabinText("Filter", "種類"), value: kind?.title ?? cabinText("All", "すべて"))
            if let query { LabeledContent(cabinText("Search", "検索")) { Text(verbatim: query) } }
        case .notifications(let limit):
            Text(cabinText("Up to \(limit) recent notes sent from the iPhone helper. Includes message text, app ID and receipt time.",
                           "iPhoneから送信したメモの本文、アプリID、受信日時を最新\(limit)件まで共有します。"))
        default: EmptyView()
        }
        if scope == .light || scope == .proximity {
            Text(cabinText("Ongoing access includes current readings and history in this category.",
                           "継続許可は、この種類の現在値と履歴の両方に適用されます。",
                           "持续允许包括本类别的当前读数和历史记录。", "持續允許包括此類別的目前讀數和歷史記錄。"))
                .font(.callout.weight(.medium))
        }
        Text(cabinText("Muse may retain shared data. Ongoing access covers future requests in this category, including new entries. You can revoke it in Phone settings. Declining or timing out blocks further requests until you enable them again.",
                       "Muse側にデータが残る場合があります。継続許可は新しい項目を含む同じ種類の今後の依頼にも適用されます。「スマートフォン」設定で解除できます。拒否または時間切れの後は、設定で再開するまで依頼を停止します。"))
            .font(.footnote).foregroundStyle(.secondary)
        Button { phone.answer(.once, id: question.id) } label: {
            Text(cabinText("Allow once", "今回のみ許可")).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(red: 0.04, green: 0.38, blue: 0.35))
        .accessibilityIdentifier("phone.once")
        Button { phone.answer(.ongoing, id: question.id) } label: {
            Text(cabinText("Allow ongoing access", "継続して許可")).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("phone.ongoing")
    }

    @ViewBuilder private var numbers: some View {
        Text(cabinText("The system chooses the calling app and may ask again. Opening the dialer ends a Muse conversation. No directory results are sent to Muse.",
                       "発信アプリはシステムが選び、もう一度確認する場合があります。発信画面を開くとMuseとの会話は終了します。連絡先の検索結果はMuseに送りません。"))
        if question.choices.count > 1 {
            Text(cabinText("Choose one destination", "発信先を1つ選択")).font(.headline)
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
                    Label(cabinText("Open system dialer", "システムの発信画面を開く"), systemImage: "phone")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.04, green: 0.38, blue: 0.35))
                .accessibilityIdentifier("phone.handoff")
            } else if phone.archive.preferences.systemDialing == false {
                Text(cabinText("System handoff is off in Phone settings.", "発信の引き継ぎは設定でオフになっています。",
                               "电话设置已关闭系统拨号。", "電話設定已關閉系統撥號。")).font(.callout)
            } else {
                Text(phone.handoffUnavailable).font(.callout)
            }
        }
        Text(cabinText("For emergencies use your phone’s emergency controls directly.",
                       "緊急時は電話機の緊急通報機能を直接使ってください。")).font(.footnote).foregroundStyle(.secondary)
    }

    private func destination(_ item: PhoneChoice) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: item.name.isEmpty ? cabinText("Phone number", "電話番号") : item.name).font(.headline)
            Text(verbatim: item.destination.number).font(.title3.monospacedDigit()).environment(\.layoutDirection, .leftToRight)
            Text(item.kind.title).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.leading)
    }
}
#endif
