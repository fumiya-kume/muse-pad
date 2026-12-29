#if os(iOS)
import SwiftUI

extension TrainerDestination {
    var displayName: String {
        switch self {
        case .pairedVM: return cabinText("Paired VM", "ペアリング済みのVM")
        case .ownerComputer: return cabinText("My approved computer", "承認済みの自分のPC")
        }
    }

    var handoff: String {
        cabinText("I can retrieve this ZIP from the selected chat. I will train on my approved computer and place the .mrwake result in the paired VM.",
                  "選択したチャットからZIPを取り出せます。承認した自分のPCで学習し、.mrwake をペアリング済みのVMに置きます。")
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
        if flow.stage == .waiting && !media.bus.trainingVisible {
            VStack {
                HStack {
                    Label(cabinText("Record after this call", "通話後に録音"), systemImage: "mic.badge.plus")
                    Button(cabinText("Cancel", "中止"), role: .cancel) {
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
                        .padding(.vertical, media.bus.media.inCall ? 78 : 28)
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
                Label(cabinText("Wake phrase training", "呼びかけの学習"), systemImage: "waveform")
                    .font(.headline)
                Spacer()
                if flow.seconds > 0 && flow.stage != .completion {
                    Text(cabinText("\(flow.seconds)s", "\(flow.seconds)秒"))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if flow.stage.review && !flow.verified {
                if flow.reviewExpired {
                    Text(cabinText("Access expired. Please verify again.", "確認の有効期限が切れました。もう一度本人確認をしてください。"))
                        .font(.headline)
                }
                Text(cabinText("Unlock to review a training request. You decide separately before each step.",
                               "学習の依頼を確認するにはロックを解除してください。操作は一つずつ承認できます。"))
                Button(cabinText("Review request", "依頼を確認")) { media.unlockTraining(flow, decision: decision) }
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
        case .sendReview: return cabinText("Later · Keep on this iPad", "あとで・このiPadに残す")
        case .changeReview: return cabinText("Keep current setting", "変更しない")
        case .sending: return cabinText("Stop transfer and check chat", "転送を中止してチャットを確認")
        default: return cabinText("Cancel", "中止")
        }
    }

    @ViewBuilder private var stage: some View {
        switch flow.stage {
        case .recordReview:
            recordReview
        case .waiting:
            Label(cabinText("Preparing the microphone", "マイクを準備しています"), systemImage: "mic")
                .font(.title2.weight(.semibold))
            if !flow.hint.isEmpty { Text(flow.hint) }
            Text(cabinText("Stay in the room. Recording starts after the call ends and the microphone is free.",
                           "この画面のままお待ちください。通話が終了してマイクが使えるようになると録音を開始します。"))
        case .recording:
            recording
        case .completion:
            Label(cabinText("All 25 lines recorded", "25件の録音が完了しました"), systemImage: "checkmark.circle.fill")
                .font(.title2.bold())
        case .preparing:
            ProgressView(cabinText("Checking the ZIP on this iPad…", "このiPadでZIPを確認中…"))
            Text(cabinText("Nothing is sent without your approval.", "承認するまで送信されません。"))
        case .sendReview:
            if let ticket = flow.ticket { sendReview(ticket) }
        case .sending:
            ProgressView(cabinText("Sending to the selected chat…", "選択したチャットに送信中…"))
            Text(cabinText("If interrupted, check the chat before trying again.",
                           "中断した場合は、再試行する前にチャットを確認してください。"))
        case .validating:
            ProgressView(cabinText("Checking the result against all 25 recordings…", "学習結果を録音25件と照合中…"))
        case .changeReview:
            changeReview
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(route.label.phrase).font(.largeTitle.bold())
            Text(route.label.reading).font(.title3)
            LabeledContent(cabinText("Chat", "チャット"), value: route.chatName)
            LabeledContent(cabinText("Train on", "学習先"), value: route.destination.displayName)
            LabeledContent(cabinText("Trainer", "学習ツール"), value: route.trainerVersion)
        }
    }

    private var recordReview: some View {
        Group {
            details
            Text(cabinText("Confirm the phrase and reading. Choose a quiet room. Allow three minutes for 25 short lines, first nearby and then about two meters away.",
                           "言葉と読み方を確認してください。静かな場所で約3分、短い言葉を25回録音します。途中で約2メートル離れます。"))
            if media.choices.enrollment != nil {
                Text(cabinText("Starting the microphone will replace the previous training set.",
                               "マイクが録音を開始すると、以前の学習用録音は消去されます。")).font(.headline)
            }
            Text(cabinText("Protected on this iPad. Only Send shares this set with the chat. The current detector stays until you choose Change.",
                           "このiPadで保護して保存します。「送信」を押した場合だけチャットに共有します。「変更」を選ぶまで現在の検出方法を使います。"))
            if manualRequired { Text(route.destination.handoff) }
            Button(cabinText("Record", "録音")) { media.approveRecording(flow, decision: decision) }
                .buttonStyle(.borderedProminent).accessibilityIdentifier("training.record")
        }
    }

    @ViewBuilder private var recording: some View {
        ProgressView(value: Double(flow.progress), total: 25) {
            Text(cabinText("\(flow.progress) of 25 recorded", "録音済み \(flow.progress) / 25")).monospacedDigit()
        }
        if flow.moving {
            Label(cabinText("Move about two meters away", "約2メートル離れてください"),
                  systemImage: "figure.walk").font(.title2.bold())
            Text(cabinText("Tap Continue, then take five seconds to step back.",
                           "「続ける」をタップした後、5秒ほどで離れてください。"))
            Button(cabinText("Continue", "続ける")) { media.movedForRecording(flow, decision: decision) }
                .buttonStyle(.borderedProminent).accessibilityIdentifier("training.move")
        } else if TrainerLine.plan.indices.contains(flow.progress) {
            let line = TrainerLine.plan[flow.progress]
            Text(line.far ? cabinText("About two meters away", "約2メートル離れて") : cabinText("Nearby", "近くで"))
                .font(.headline)
            Text(line.prompt(phrase: route.label.phrase, japanese: cabinText("en", "ja") == "ja"))
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                .accessibilityIdentifier("training.line")
            if line.group == .talk {
                Text(cabinText("Say an everyday phrase without your wake word.", "呼びかけを含まない日常の言葉を話してください。"))
            }
            Label(flow.hint, systemImage: flow.listening ? "mic.fill" : "hourglass")
                .font(.title2.bold()).foregroundStyle(flow.listening ? Color.accentColor : Color.primary)
                .accessibilityIdentifier("training.hint")
        }
    }

    @ViewBuilder private func sendReview(_ ticket: LinkTrainingTicket) -> some View {
        details
        Text("\(TrainerArchive.filename) · \(ticket.byteCount) " + cabinText("bytes", "バイト"))
            .font(.headline)
        Text(cabinText("Send 25 voice recordings to this chat. The service may retain a copy. Deleting locally cannot remove it.",
                       "音声25件をこのチャットに送信します。サービス側で保存される場合があります。iPadから消去しても相手のコピーは残ります。"))
        Text(ticket.note).font(.callout)
            .padding(14).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
        if manualRequired { Toggle(route.destination.handoff, isOn: $manual) }
        if uncertain {
            Toggle(cabinText("I checked that the earlier attachment did not arrive.",
                             "前の添付ファイルが届いていないことを確認しました。"), isOn: $checkedChat)
        }
        Button(cabinText("Send", "送信")) {
            media.approveTransfer(flow, decision: decision, manual: manual, checkedChat: checkedChat)
        }
        .disabled((manualRequired && !manual) || (uncertain && !checkedChat))
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("training.send")
        Button(cabinText("Decline and erase recordings", "辞退して録音を消去"), role: .destructive) {
            media.refuseTransfer(flow, decision: decision)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("training.decline")
    }

    private var changeReview: some View {
        Group {
            details
            Text(cabinText("This result passed the recording checks. Change replaces the selected detector and erases these 25 recordings. Your listening switch stays as it is.",
                           "録音との照合を通過しました。「変更」で検出方法を切り替え、学習用の録音25件を消去します。待ち受けスイッチは変わりません。"))
            Text(cabinText("Similar voices or recordings can start a conversation. The detector cannot verify identity. A continuous request may include up to 80 ms of the phrase ending to keep your first word.",
                           "似た声や録音でも会話が始まる場合があります。本人確認はできません。続けて話した用件の冒頭を残すため、呼びかけの末尾を最大80ミリ秒含む場合があります。"))
            Text(cabinText("Delete the ZIP, recordings and temporary model from the chat and trainer after import.",
                           "取り込み後はチャットと学習先のZIP、録音、一時モデルを消去してください。"))
            Button(cabinText("Change", "変更")) { media.approveChange(flow, decision: decision) }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("training.change")
        }
    }
}
#endif
