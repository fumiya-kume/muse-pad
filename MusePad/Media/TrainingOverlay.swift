#if os(iOS)
import SwiftUI

extension TrainerDestination {
    var displayName: String {
        switch self {
        case .pairedVM: return cabinText("Paired VM", "ペアリング済みのVM",
                 "已配对的虚拟机", "已配對的虛擬機器")
        case .ownerComputer: return cabinText("My approved computer", "承認済みの自分のPC",
                 "我已批准的电脑", "我已核准的電腦")
        }
    }

    var handoff: String {
        cabinText("I can retrieve this ZIP from the selected chat. I will train on my approved computer and place the .mrwake result in the paired VM.",
                  "選択したチャットからZIPを取り出せます。承認した自分のPCで学習し、.mrwake をペアリング済みのVMに置きます。",
                 "我可以从所选聊天获取此 ZIP，在我批准的电脑上训练，并将 .mrwake 结果放入已配对的虚拟机。", "我可以從所選聊天取得此 ZIP，在我核准的電腦上訓練，並將 .mrwake 結果放入已配對的虛擬機器。")
    }
}

struct TrainingOverlay: View {
    @ObservedObject var media: MuseMedia

    var body: some View {
        if let flow = media.training {
            TrainingPanel(media: media, flow: flow)
        }
    }
}

private struct TrainingPanel: View {
    @ObservedObject var media: MuseMedia
    @ObservedObject var flow: TrainingFlow

    var body: some View {
        if flow.stage == .waiting && media.bus?.trainingVisible == false {
            VStack {
                HStack {
                    Label(cabinText("Record after this call", "通話後に録音",
                 "通话结束后录音", "通話結束後錄音"), systemImage: "mic.badge.plus")
                    Button(cabinText("Cancel", "中止",
                 "取消", "取消"), role: .cancel) {
                        media.cancelTraining(flow, error: .interrupted)
                    }
                }.padding(12).background(.regularMaterial, in: Capsule())
                Spacer()
            }.padding(.top, 12)
        } else {
            ZStack {
                Color.black.opacity(0.4).ignoresSafeArea()
                ScrollView {
                    TrainingStep(media: media, flow: flow, decision: flow.decision)
                        .id(flow.decision)
                        .frame(maxWidth: 620, alignment: .leading)
                        .padding(26)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26))
                        .padding(.horizontal, 18)
                        .padding(.vertical, media.bus?.media.inCall == true ? 78 : 28)
                }.scrollBounceBehavior(.basedOnSize)
            }
            .privacySensitive()
            .accessibilityAddTraits(.isModal)
        }
    }
}

private struct TrainingStep: View {
    @ObservedObject var media: MuseMedia
    @ObservedObject var flow: TrainingFlow
    let decision: UUID
    @State private var manual = false
    @State private var checkedChat = false

    private var route: LinkTrainingRoute { flow.route }
    private var uncertain: Bool { media.choices.enrollment?.transfer == .unconfirmed }
    private var manualRequired: Bool { route.destination == .ownerComputer }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label(cabinText("Wake phrase training", "呼びかけの学習",
                 "唤醒短语训练", "喚醒詞訓練"), systemImage: "waveform")
                    .font(.headline)
                Spacer()
                if flow.seconds > 0 && flow.stage != .completion {
                    Text(cabinText("\(flow.seconds)s", "\(flow.seconds)秒",
                 "\(flow.seconds) 秒", "\(flow.seconds) 秒"))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if flow.stage.review && !flow.verified {
                if flow.reviewExpired {
                    Text(cabinText("Access expired. Please verify again.", "確認の有効期限が切れました。もう一度本人確認をしてください。",
                 "权限已过期。请重新验证。", "權限已過期。請重新驗證。"))
                        .font(.headline)
                }
                Text(cabinText("Unlock to review a training request. You decide separately before each step.",
                               "学習の依頼を確認するにはロックを解除してください。操作は一つずつ承認できます。",
                 "请解锁以查看训练请求。每一步都由你单独决定。", "請解鎖以查看訓練請求。每一步都由你個別決定。"))
                Button(cabinText("Review request", "依頼を確認",
                 "查看请求", "查看請求")) { media.unlockTraining(flow, decision: decision) }
                    .buttonStyle(.borderedProminent).disabled(flow.verifying)
                    .accessibilityIdentifier("training.review")
            } else {
                stage
            }
            if flow.stage != .completion {
                Button(cancelTitle, role: .cancel) {
                    guard flow.decision == decision else { return }
                    let declined = flow.stage == .changeReview && flow.verified
                    media.cancelTraining(flow, error: declined ? .declined : .interrupted)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("training.cancel")
            }
        }
        .controlSize(.large)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var cancelTitle: String {
        switch flow.stage {
        case .sendReview: return cabinText("Later · Keep on this iPad", "あとで・このiPadに残す",
                 "稍后处理 · 保留在此 iPad 上", "稍後處理 · 保留在此 iPad 上")
        case .changeReview: return cabinText("Keep current setting", "変更しない",
                 "保留当前设置", "保留目前設定")
        case .sending: return cabinText("Stop transfer and check chat", "転送を中止してチャットを確認",
                 "停止传输并检查聊天", "停止傳輸並檢查聊天")
        default: return cabinText("Cancel", "中止",
                 "取消", "取消")
        }
    }

    @ViewBuilder private var stage: some View {
        switch flow.stage {
        case .recordReview:
            recordReview
        case .waiting:
            Label(cabinText("Preparing the microphone", "マイクを準備しています",
                 "正在准备麦克风", "正在準備麥克風"), systemImage: "mic")
                .font(.title2.weight(.semibold))
            if !flow.hint.isEmpty { Text(flow.hint) }
            Text(cabinText("Stay in the room. Recording starts after the call ends and the microphone is free.",
                           "この画面のままお待ちください。通話が終了してマイクが使えるようになると録音を開始します。",
                 "请留在房间里。通话结束且麦克风空闲后会开始录音。", "請留在房間裡。通話結束且麥克風可用後會開始錄音。"))
        case .recording:
            recording
        case .completion:
            Label(cabinText("All 25 lines recorded", "25件の録音が完了しました",
                 "已录完 25 条", "已錄完 25 則"), systemImage: "checkmark.circle.fill")
                .font(.title2.bold())
        case .preparing:
            ProgressView(cabinText("Checking the ZIP on this iPad…", "このiPadでZIPを確認中…",
                 "正在此 iPad 上检查 ZIP…", "正在此 iPad 上檢查 ZIP…"))
            Text(cabinText("Nothing is sent without your approval.", "承認するまで送信されません。",
                 "未经你批准，不会发送任何内容。", "未經你核准，不會傳送任何內容。"))
        case .sendReview:
            if let ticket = flow.ticket { sendReview(ticket) }
        case .sending:
            ProgressView(cabinText("Sending to the selected chat…", "選択したチャットに送信中…",
                 "正在发送到所选聊天…", "正在傳送至所選聊天…"))
            Text(cabinText("If interrupted, check the chat before trying again.",
                           "中断した場合は、再試行する前にチャットを確認してください。",
                 "如果中断，再次尝试前请先检查聊天。", "如果中斷，再次嘗試前請先檢查聊天。"))
        case .validating:
            ProgressView(cabinText("Checking the result against all 25 recordings…", "学習結果を録音25件と照合中…",
                 "正在用全部 25 条录音检查结果…", "正在用全部 25 則錄音檢查結果…"))
        case .changeReview:
            changeReview
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(route.label.phrase).font(.largeTitle.bold())
            Text(route.label.reading).font(.title3)
            LabeledContent(cabinText("Chat", "チャット",
                 "聊天", "聊天"), value: route.chatDestination.label)
            LabeledContent(cabinText("Train on", "学習先",
                 "训练设备", "訓練裝置"), value: route.destination.displayName)
            LabeledContent(cabinText("Trainer", "学習ツール",
                 "训练工具", "訓練工具"), value: route.trainerVersion)
        }
    }

    private var recordReview: some View {
        Group {
            details
            Text(cabinText("Confirm the phrase and reading. Choose a quiet room. Allow three minutes for 25 short lines, first nearby and then about two meters away.",
                           "言葉と読み方を確認してください。静かな場所で約3分、短い言葉を25回録音します。途中で約2メートル離れます。",
                 "请确认短语和读音。在安静的房间里先靠近录音，再退到约两米外。录完 25 句短语约需三分钟。", "請確認詞語和讀音。在安靜的房間裡先靠近錄音，再退到約兩公尺外。錄完 25 句短語約需三分鐘。"))
            if media.choices.enrollment != nil {
                Text(cabinText("Starting the microphone will replace the previous training set.",
                               "マイクが録音を開始すると、以前の学習用録音は消去されます。",
                 "启用麦克风录音会替换上一组训练录音。", "啟用麥克風錄音會取代上一組訓練錄音。")).font(.headline)
            }
            Text(cabinText("Protected on this iPad. Only Send shares this set with the chat. The current detector stays until you choose Change.",
                           "このiPadで保護して保存します。「送信」を押した場合だけチャットに共有します。「変更」を選ぶまで現在の検出方法を使います。",
                 "录音受此 iPad 保护。只有点按“发送”才会共享到聊天。选取“更改”前将继续使用当前检测器。", "錄音受此 iPad 保護。只有點選「傳送」才會分享到聊天。選取「更改」前將繼續使用目前的偵測器。"))
            if manualRequired { Text(route.destination.handoff) }
            Button(cabinText("Record", "録音",
                 "录音", "錄音")) { media.approveRecording(flow, decision: decision) }
                .buttonStyle(.borderedProminent).accessibilityIdentifier("training.record")
        }
    }

    @ViewBuilder private var recording: some View {
        ProgressView(value: Double(flow.progress), total: 25) {
            Text(cabinText("\(flow.progress) of 25 recorded", "録音済み \(flow.progress) / 25",
                 "已录制 \(flow.progress) / 25", "已錄製 \(flow.progress) / 25")).monospacedDigit()
        }
        if flow.moving {
            Label(cabinText("Move about two meters away", "約2メートル離れてください",
                 "退到约两米外", "退到約兩公尺外"),
                  systemImage: "figure.walk").font(.title2.bold())
            Text(cabinText("Tap Continue, then take five seconds to step back.",
                           "「続ける」をタップした後、5秒ほどで離れてください。",
                 "轻点“继续”，然后用五秒钟退到指定距离。", "點一下「繼續」，然後用五秒鐘退到指定距離。"))
            Button(cabinText("Continue", "続ける",
                 "继续", "繼續")) { media.movedForRecording(flow, decision: decision) }
                .buttonStyle(.borderedProminent).accessibilityIdentifier("training.move")
        } else if TrainerLine.plan.indices.contains(flow.progress) {
            let line = TrainerLine.plan[flow.progress]
            Text(line.far ? cabinText("About two meters away", "約2メートル離れて",
                 "约两米外", "約兩公尺外") : cabinText("Nearby", "近くで",
                 "近处", "近處"))
                .font(.headline)
            Text(line.prompt(phrase: route.label.phrase, language: .current))
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                .accessibilityIdentifier("training.line")
            if line.group == .talk {
                Text(cabinText("Say an everyday phrase without your wake word.", "呼びかけを含まない日常の言葉を話してください。",
                 "请说一句不含唤醒短语的日常用语。", "請說一句不含喚醒詞的日常用語。"))
            }
            Label(flow.hint, systemImage: flow.listening ? "mic.fill" : "hourglass")
                .font(.title2.bold()).foregroundStyle(flow.listening ? Color.accentColor : Color.primary)
                .accessibilityIdentifier("training.hint")
        }
    }

    @ViewBuilder private func sendReview(_ ticket: LinkTrainingTicket) -> some View {
        details
        Text("\(TrainerArchive.filename) · \(ticket.byteCount) " + cabinText("bytes", "バイト",
                 "字节", "位元組"))
            .font(.headline)
        Text(cabinText("Send 25 voice recordings to this chat. The service may retain a copy. Deleting locally cannot remove it.",
                       "音声25件をこのチャットに送信します。サービス側で保存される場合があります。iPadから消去しても相手のコピーは残ります。",
                 "将 25 条录音发送到此聊天。服务可能保留副本。在本机删除不会清除该副本。", "將 25 則錄音傳送至此聊天。服務可能保留副本。在本機刪除不會清除該副本。"))
        Text(ticket.note).font(.callout)
            .padding(14).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
        if manualRequired { Toggle(route.destination.handoff, isOn: $manual) }
        if uncertain {
            Toggle(cabinText("I checked that the earlier attachment did not arrive.",
                             "前の添付ファイルが届いていないことを確認しました。",
                 "我已确认之前的附件未送达。", "我已確認先前的附件未送達。"), isOn: $checkedChat)
        }
        Button(cabinText("Send", "送信",
                 "发送", "傳送")) {
            media.approveTransfer(flow, decision: decision, manual: manual, checkedChat: checkedChat)
        }
        .disabled((manualRequired && !manual) || (uncertain && !checkedChat))
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("training.send")
        Button(cabinText("Decline and erase recordings", "辞退して録音を消去",
                 "拒绝并清除录音", "拒絕並清除錄音"), role: .destructive) {
            media.refuseTransfer(flow, decision: decision)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("training.decline")
    }

    private var changeReview: some View {
        Group {
            details
            Text(cabinText("This result passed the recording checks. Change replaces the selected detector and erases these 25 recordings. Your listening switch stays as it is.",
                           "録音との照合を通過しました。「変更」で検出方法を切り替え、学習用の録音25件を消去します。待ち受けスイッチは変わりません。",
                 "结果已通过录音检查。点按“更改”会替换所选检测器并清除这 25 条录音。待机聆听开关保持不变。", "結果已通過錄音檢查。點選「更改」會取代所選偵測器並清除這 25 則錄音。待機聆聽開關保持不變。"))
            Text(cabinText("Similar voices or recordings can start a conversation. The detector cannot verify identity. A continuous request may include up to 80 ms of the phrase ending to keep your first word.",
                           "似た声や録音でも会話が始まる場合があります。本人確認はできません。続けて話した用件の冒頭を残すため、呼びかけの末尾を最大80ミリ秒含む場合があります。",
                 "相似的声音或录音可能会开始对话。检测器无法验证身份。为保留请求的第一个字，连续说话时可能包含唤醒短语末尾最多 80 毫秒的声音。", "相似的聲音或錄音可能會開始對話。偵測器無法驗證身分。為保留請求的第一個字，連續說話時可能包含喚醒詞末尾最多 80 毫秒的聲音。"))
            Text(cabinText("Delete the ZIP, recordings and temporary model from the chat and trainer after import.",
                           "取り込み後はチャットと学習先のZIP、録音、一時モデルを消去してください。",
                 "导入后，请从聊天和训练设备中删除 ZIP、录音和临时模型。", "匯入後，請從聊天和訓練裝置中刪除 ZIP、錄音和暫存模型。"))
            Button(cabinText("Change", "変更",
                 "更改", "更改")) { media.approveChange(flow, decision: decision) }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("training.change")
        }
    }
}
#endif
