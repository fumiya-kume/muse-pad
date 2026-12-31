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
                Button(cabinText("Stop checking iPhone calls", "iPhoneの通話確認を停止",
                                 "停止检查 iPhone 通话", "停止檢查 iPhone 通話"), role: .destructive) {
                    phone.stopCompanionPause(request)
                }
                .frame(minHeight: 44)
                .disabled(!phone.canReduceAccess)
                .accessibilityIdentifier("phone.companion.stop")
            } else if radio.verified, let connection = phone.companionConnection {
                Text(cabinText(
                    "The iPhone shares only whether it detects a call. Anyone in the room may see the pause. No caller details or audio are shared and the status is not saved. If a call interrupts an invitation, Muse is told why.",
                    "iPhoneから受け取るのは通話を検知したかどうかだけです。停止表示は周囲からも見えます。相手の情報や音声は共有せず、状況は保存しません。招待が中断された場合は、通話による中断とMuseに伝えます。",
                    "iPhone 仅共享是否检测到通话。房间内的人都能看到暂停提示。不会共享对方信息或音频，也不会保存通话状态。如果通话打断了邀请，Muse 会收到中断原因。",
                    "iPhone 只分享有無偵測到通話。房間裡的人都能看見暫停提示。不會分享對方資訊或音訊，也不會儲存通話狀態。若通話中斷邀請，Muse 會收到中斷原因。"))
                Button(cabinText("Allow for this connection only", "この接続中だけ許可",
                                 "仅允许本次连接", "只允許本次連線")) {
                    phone.requestCompanionPause(connection: connection)
                }
                .frame(minHeight: 44)
                .disabled(!phone.canConfigure)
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
