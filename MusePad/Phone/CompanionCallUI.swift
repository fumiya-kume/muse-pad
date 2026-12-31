import Foundation

/// Eligibility on the iPad, separate from the live iPhone proof.
enum CompanionPauseAccess: Equatable {
    case ready(UUID)
    case checkingCalls
    case settingsUnavailable

    var session: UUID? {
        if case .ready(let session) = self { return session }
        return nil
    }

    func explanation(in language: CabinLanguage = .current) -> String? {
        switch self {
        case .ready: return nil
        case .checkingCalls:
            return language.select(
                "This iPad is checking call status. Try again once all calls have ended and the check is complete.",
                "このiPadで通話状況を確認中です。すべての通話が終わり、確認が完了したらもう一度お試しください。",
                "这台 iPad 正在检查通话状态。请在所有通话结束且检查完成后重试。",
                "這部 iPad 正在檢查通話狀態。請在所有通話結束且檢查完成後再試。")
        case .settingsUnavailable:
            return language.select(
                "Reopen Phone settings on this iPad before trying again.",
                "このiPadで「スマートフォン」設定を開き直してから、もう一度お試しください。",
                "请在这台 iPad 上重新打开“手机”设置后重试。",
                "請在這部 iPad 上重新開啟「手機」設定後再試。")
        }
    }
}

/// Display only. Build every row from the same current observation. No
/// remote call, caller, start time or history is inferred from a count.
struct CompanionCountPresentation: Equatable {
    enum Kind: String { case incoming, connected, held, outgoing }

    struct Row: Equatable, Identifiable {
        let id: Kind
        let count: Int

        func title(in language: CabinLanguage) -> String {
            let label: String
            switch id {
            case .incoming: label = language.select("Incoming", "着信中", "来电", "來電")
            case .connected: label = language.select("Connected", "通話中", "通话中", "通話中")
            case .held: label = language.select("On hold", "保留中", "保留中", "保留中")
            case .outgoing: label = language.select("Dialing", "発信中", "拨号中", "撥號中")
            }
            let number = String(count)
            return label + " · " + language.select(number, number + "件", number + " 通", number + " 通")
        }
    }

    let rows: [Row]

    init?(_ state: CompanionCallPause, card: UUID, verified: Bool, localPriority: Bool,
          at now: ContinuousClock.Instant) {
        guard verified, !localPriority, state.card(at: now) == card, state.countStatus == .sharing,
              let counts = state.currentCounts(at: now), counts.total > 0 else { return nil }
        rows = [
            Row(id: .incoming, count: counts.incoming),
            Row(id: .connected, count: counts.connected),
            Row(id: .held, count: counts.held),
            Row(id: .outgoing, count: counts.outgoing)
        ].filter { $0.count > 0 }
    }
}

#if os(iOS)
import SwiftUI

private extension CompanionCallPause.Status {
    var caption: String {
        switch self {
        case .off:
            return cabinText("Off", "オフ", "已关闭", "已關閉")
        case .requesting:
            return cabinText("Checking support on the iPhone…", "iPhoneの対応状況を確認中…",
                             "正在检查 iPhone 是否支持…", "正在檢查 iPhone 是否支援…")
        case .unsupported:
            return cabinText("This iPhone did not confirm support. Check the version of MusePad on both devices.",
                             "iPhone側の対応を確認できません。両端末のMusePadのバージョンを確認してください。",
                             "此 iPhone 未确认支持。请检查两端的 MusePad 版本。",
                             "此 iPhone 未確認支援。請檢查兩端的 MusePad 版本。")
        case .waiting:
            return cabinText("Allow sharing in MusePad on your iPhone to finish setup.",
                             "iPhoneのMusePadでも共有を許可してください。",
                             "请在 iPhone 上的 MusePad 中允许共享。", "請在 iPhone 上的 MusePad 中允許分享。")
        case .listening:
            return cabinText("Enabled for this connection. No call detected on the iPhone.",
                             "この接続中だけ有効です。iPhoneで通話を検知していません。",
                             "本次连接已启用。iPhone 未检测到通话。", "本次連線已啟用。iPhone 未偵測到通話。")
        case .observed:
            return cabinText("Call activity detected on iPhone", "iPhoneで通話を検知しました",
                             "iPhone 检测到通话", "iPhone 偵測到通話")
        case .checking:
            return cabinText("Checking the iPhone again…", "iPhoneの状況を再確認中…",
                             "正在重新检查 iPhone 的状态…", "正在重新檢查 iPhone 的狀態…")
        case .manual:
            return cabinText("Audio paused. Call status is unknown.", "音声は一時停止中です。通話状況は不明です。",
                             "音频已暂停。通话状态未知。", "音訊已暫停。通話狀態不明。")
        }
    }
}

struct CompanionCallSettings: View {
    @ObservedObject var phone: MusePhone
    @ObservedObject var radio: PhoneRadio

    var body: some View {
        Section {
            let current = phone.companionPause
            Text(current.status.caption)
                .font(.headline)
                .accessibilityIdentifier("phone.companion.status")
            if let manual = current.manual {
                if phone.calls.busy {
                    Text(cabinText("An iPad call still has priority.", "iPadの通話を優先しています。",
                                   "仍优先处理 iPad 通话。", "仍優先處理 iPad 通話。"))
                } else {
                    ResumeCompanionAudio(phone: phone, id: manual, onCard: false)
                        .disabled(!phone.canReduceAccess || phone.ending != nil)
                }
            } else if let request = current.scope {
                if current.question?.id == request {
                    Text(CompanionCallQuestion.guidance()).font(.callout)
                }
                Button(cabinText("Stop checking iPhone calls", "iPhoneの通話確認を停止",
                                 "停止检查 iPhone 通话", "停止檢查 iPhone 通話"), role: .destructive) {
                    phone.stopCompanionPause(request)
                }
                .frame(minHeight: 44)
                .disabled(!phone.canReduceAccess)
                .accessibilityIdentifier("phone.companion.stop")
            } else if radio.verified, let connection = phone.companionConnection {
                Text(cabinText(
                    "This permission shares only whether the iPhone detects a call. Call counts need separate approval. Anyone in the room may see the pause. No caller details or audio are shared and the status is not saved. If a call interrupts an invitation, Muse is told why.",
                    "この許可でiPhoneから受け取るのは通話の有無だけです。件数の共有には別の許可が必要です。停止表示は周囲からも見えます。相手の情報や音声は共有せず、状況は保存しません。招待が中断された場合は、通話による中断とMuseに伝えます。",
                    "此权限仅共享 iPhone 是否检测到通话。共享通话数量需要另行允许。房间内的人都能看到暂停提示。不会共享对方信息或音频，也不会保存通话状态。如果通话打断了邀请，Muse 会收到中断原因。",
                    "此權限只分享 iPhone 有無偵測到通話。分享通話數量需另行允許。房間裡的人都能看見暫停提示。不會分享對方資訊或音訊，也不會儲存通話狀態。若通話中斷邀請，Muse 會收到中斷原因。"))
                let access = phone.companionPauseAccess
                if let reason = access.explanation() {
                    Text(reason).font(.callout)
                        .accessibilityIdentifier("phone.companion.wait")
                }
                Button(cabinText("Allow for this connection only", "この接続中だけ許可",
                                 "仅允许本次连接", "只允許本次連線")) {
                    guard let settings = access.session, phone.dialSettingsSession == settings else { return }
                    phone.requestCompanionPause(connection: connection)
                }
                .frame(minHeight: 44)
                .disabled(access.session == nil)
                .accessibilityIdentifier("phone.companion.allow")
            } else {
                Text(cabinText("Connect your registered iPhone first.", "先に登録したiPhoneに接続してください。",
                               "请先连接已配对的 iPhone。", "請先連接已配對的 iPhone。"))
            }
        } header: {
            Text(cabinText("Pause MusePad audio for iPhone calls", "iPhoneの通話中にMusePadの音声を停止",
                           "iPhone 通话时暂停 MusePad 音频", "iPhone 通話時暫停 MusePad 音訊"))
        } footer: {
            Text(cabinText(
                "Approve on both devices each time you connect. Keep both apps open and unlocked. Short calls and full-screen alerts can be missed. If sharing stops during a pause, resume manually after checking the iPhone.",
                "接続のたびに両端末で許可し、両アプリを開いてロックしないでください。短い通話や全画面の着信は検知できないことがあります。音声の停止中に共有が途切れたら、iPhoneを確認して手動で解除してください。",
                "每次连接都须在两端允许，并保持应用打开、设备解锁。短暂通话或全屏来电可能无法检测到。若暂停期间共享中断，请检查 iPhone 后手动解除暂停。",
                "每次連線都須在兩端允許，並保持 App 開啟、裝置解鎖。短暫通話或全螢幕來電可能無法偵測。若暫停期間分享中斷，請檢查 iPhone 後手動解除暫停。"))
        }
        if let scope = phone.companionPause.scope,
           [CompanionCallPause.Status.listening, .observed, .checking].contains(phone.companionPause.status) {
            CompanionCountSettings(phone: phone, scope: scope)
        }
    }
}

private extension CompanionCallPause.CountStatus {
    var caption: String {
        switch self {
        case .off:
            return cabinText("Off. Sharing call activity only.", "オフ。通話の有無だけを共有しています。",
                             "已关闭。仅共享是否有通话。", "已關閉。只分享是否有通話。")
        case .requesting:
            return cabinText("Checking whether the iPhone supports counts…", "iPhoneが件数の共有に対応しているか確認中…",
                             "正在检查 iPhone 是否支持共享通话数量…", "正在檢查 iPhone 是否支援分享通話數量…")
        case .waiting:
            return cabinText("Allow or decline call counts in MusePad on your iPhone.",
                             "iPhoneのMusePadで件数の共有を許可するか拒否してください。",
                             "请在 iPhone 的 MusePad 中允许或拒绝共享通话数量。",
                             "請在 iPhone 的 MusePad 中允許或拒絕分享通話數量。")
        case .sharing:
            return cabinText("Counts enabled for this connection.", "この接続中だけ件数を表示できます。",
                             "本次连接已启用通话数量。", "本次連線已啟用通話數量。")
        case .unsupported:
            return cabinText("Counts unavailable. Check the MusePad version on both devices. Call activity is still shared.",
                             "件数を確認できません。両端末のMusePadのバージョンを確認してください。通話の有無の共有は続きます。",
                             "无法获取数量。请检查两端的 MusePad 版本。仍会共享是否有通话。",
                             "無法取得數量。請檢查兩端的 MusePad 版本。仍會分享是否有通話。")
        case .stopped:
            return cabinText("Counts stopped. Sharing call activity only.", "件数の共有を停止しました。通話の有無だけを共有しています。",
                             "已停止共享数量。仅共享是否有通话。", "已停止分享數量。只分享是否有通話。")
        }
    }
}

private struct CompanionCountSettings: View {
    @ObservedObject var phone: MusePhone
    let scope: UUID

    var body: some View {
        Section {
            let current = phone.companionPause
            Text(current.countStatus.caption)
                .font(.headline)
                .accessibilityIdentifier("phone.counts.status")
            if let request = current.countScope {
                if current.question?.id == request {
                    Text(CompanionCallQuestion.guidance()).font(.callout)
                }
                Button(cabinText("Stop sharing counts", "件数の共有を停止", "停止共享数量", "停止分享數量"),
                       role: .destructive) {
                    phone.stopCompanionCounts(request)
                }
                .frame(minHeight: 44)
                .disabled(!phone.canReduceAccess)
                .accessibilityIdentifier("phone.counts.stop")
            } else if let session = phone.companionCountSettingsSession {
                Text(cabinText(
                    "Anyone near this iPad may see how many iPhone calls are incoming, dialing, connected or on hold. No names, numbers or times are shared. Counts are never saved or sent to Muse.",
                    "iPhoneの着信中・発信中・通話中・保留中の件数を表示します。周囲からも見えます。氏名・番号・時刻は共有しません。件数は保存せず、Museにも送りません。",
                    "此 iPad 周围的人都能看到 iPhone 上的来电、拨号中、通话中和保留中的数量。不会共享姓名、号码或时间，也不会保存数量或发送给 Muse。",
                    "此 iPad 周圍的人都能看見 iPhone 上的來電、撥號中、通話中和保留中的數量。不會分享姓名、號碼或時間，也不會儲存數量或傳送給 Muse。"))
                Button(cabinText("Request counts for this connection", "この接続で件数を要求",
                                 "请求在本次连接中共享数量", "要求在本次連線中分享數量")) {
                    phone.requestCompanionCounts(scope, settings: session)
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("phone.counts.request")
            } else {
                Text(cabinText("Wait for calls to end and the connection to be verified.",
                               "すべての通話が終わり、接続を確認できるまでお待ちください。",
                               "请等待所有通话结束并完成连接验证。", "請等候所有通話結束並完成連線驗證。"))
            }
        } header: {
            Text(cabinText("iPhone call counts", "iPhoneの通話件数", "iPhone 通话数量", "iPhone 通話數量"))
        } footer: {
            Text(cabinText(
                "Approve on both devices for each connection. A new incoming call can bring back a hidden card. iPad calls take priority. Counts only affect the display.",
                "接続ごとに両端末で許可してください。新しい着信で、隠したカードを再表示することがあります。iPadの通話を優先し、件数は表示だけに使います。",
                "每次连接都须在两端允许。新来电可让隐藏的卡片再次显示。优先显示 iPad 通话。数量仅用于显示。",
                "每次連線都須在兩端允許。新來電可讓隱藏的卡片再次顯示。優先顯示 iPad 通話。數量僅用於顯示。"))
        }
    }
}

/// This card is never used to infer a local CallKit event or offer controls
/// for the call. A real local call or its closing card takes precedence.
struct CompanionPauseCard: View {
    @ObservedObject var phone: MusePhone
    let id: UUID

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "iphone").font(.largeTitle).accessibilityHidden(true)
                Text(phone.companionPause.status.caption).font(.title2.bold())
                if let counts = phone.companionCounts(for: id) {
                    VStack(spacing: 10) {
                        ForEach(counts.rows) { row in
                            Text(row.title(in: .current))
                                .font(.headline.monospacedDigit())
                                .frame(maxWidth: .infinity)
                                .padding(12)
                                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 16))
                                .accessibilityIdentifier("phone.counts." + row.id.rawValue)
                        }
                    }
                }
                if phone.companionPause.manual != nil {
                    if phone.bus?.passcodeSet == false {
                        ResumeCompanionAudio(phone: phone, id: id, onCard: true)
                    } else {
                        Text(cabinText(
                            "Check the call on your iPhone, hide this card and release the pause in Settings → Phone.",
                            "iPhoneで通話を確認し、このカードを隠して「設定」→「スマートフォン」で一時停止を解除してください。",
                            "请在 iPhone 上确认通话状态，隐藏此卡片，再到「设置」→「手机」中解除暂停。",
                            "請在 iPhone 上確認通話狀態，隱藏此卡片後前往「設定」→「手機」解除暫停。"))
                    }
                } else {
                    Text(cabinText(
                        "MusePad audio is paused. Handle calls on your iPhone. Hiding this card keeps the pause in place.",
                        "MusePadの音声を一時停止しています。通話の操作はiPhoneで行ってください。カードを隠しても一時停止は続きます。",
                        "MusePad 音频已暂停。请在 iPhone 上操作通话。隐藏卡片后仍会保持暂停。",
                        "MusePad 音訊已暫停。請在 iPhone 上操作通話。隱藏卡片後仍會保持暫停。"))
                }
                Button {
                    phone.hideCompanionCard(id)
                } label: {
                    Label(cabinText("Hide this card", "このカードを隠す", "隐藏此卡片", "隱藏此卡片"),
                          systemImage: "eye.slash")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .accessibilityIdentifier("phone.companion.hide")
            }
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center)
            .foregroundStyle(.white)
            .padding(24)
        }
        .privacySensitive()
        .accessibilityIdentifier("phone.companion.card")
    }
}

private struct ResumeCompanionAudio: View {
    @ObservedObject var phone: MusePhone
    let id: UUID
    let onCard: Bool

    var body: some View {
        Text(cabinText(
            "Check the iPhone first. Releasing this pause may resume music or wake listening if you previously enabled them.",
            "先にiPhoneを確認してください。解除すると、設定に応じて音楽や合言葉の待受が再開することがあります。",
            "请先检查 iPhone。解除暂停后，先前启用的音乐或唤醒词监听可能会恢复。",
            "請先檢查 iPhone。解除暫停後，先前啟用的音樂或喚醒詞聆聽可能會恢復。"))
        Button {
            phone.resumeCompanionAudio(id, onCard: onCard)
        } label: {
            Text(cabinText("I checked · release audio pause", "確認して音声の一時停止を解除",
                           "已确认，解除音频暂停", "已確認，解除音訊暫停"))
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("phone.companion.resume")
    }
}
#endif
