#if os(iOS)
import SwiftUI

struct TrainerSettings: View {
    @ObservedObject var media: MuseMedia
    @State private var destination = TrainerDestination.pairedVM
    @State private var manual = false
    @State private var receipt = ""
    @State private var phrase = ""
    @State private var reading = ""
    @State private var file = ""
    private struct Removal<Value> {
        let access: TrainingReviewAccess
        let item: Value
    }
    @State private var pendingSet: Removal<UUID>?
    @State private var pendingDetector: Removal<Data>?
    @State private var deletingSet = false
    @State private var deletingDetector = false

    private var approved: Bool {
        media.trainerReady && media.approvedTrainer?.receipt.destination == destination &&
        (destination == .pairedVM || manual)
    }

    private var ready: Bool {
        media.owner != nil && media.conditions.ready && !media.damaged &&
        media.physicalAccess && media.training == nil && !media.permissionWaiting &&
        !media.bus.link.sending && media.bus.link.activeChat == nil
    }

    var body: some View {
        Form {
            Section {
                Text(cabinText("Train a wake detector on equipment you trust. Only these training recordings can leave this iPad. Private practice stays separate.",
                               "信頼できる機器で呼びかけを学習します。この機能で録音した学習用の音声だけが転送対象です。端末内の練習データは共有しません。"))
                if !ready {
                    Label(cabinText("Connect to Muse, unlock the microphone and finish other calls or prompts. You can also use private practice in Conversation settings.",
                                    "Museに接続し、マイクのロックを解除してください。ほかの通話や確認を終えてから開始できます。会話の設定で端末内の練習も選べます。"),
                          systemImage: "info.circle").font(.callout)
                }
                if let notice = media.trainingNotice { Text(notice).font(.callout) }
                if let warning = media.warning { Text(warning).font(.callout) }
            }
            if let installed = media.choices.trained { detector(installed) }
            if let set = media.choices.enrollment { recordings(set) }
            destinationCheck
            TrainerRegistration(media: media, bus: media.bus)
            recording
        }
        .navigationTitle(cabinText("Wake training", "呼びかけの学習"))
        .onAppear {
            destination = media.approvedTrainer?.receipt.destination ??
                media.choices.enrollment?.route.destination ?? .pairedVM
            manual = media.approvedTrainer?.manual == true
        }
        .onChange(of: destination) { _, selected in
            guard selected != media.approvedTrainer?.receipt.destination else { return }
            clearCheck()
            manual = false
        }
        .onChange(of: manual) { _, confirmed in
            if !confirmed && destination == .ownerComputer { clearCheck() }
        }
        .alert(cabinText("Erase training recordings?", "学習用の録音を消去しますか？"),
               isPresented: $deletingSet, presenting: pendingSet) { removal in
            Button(cabinText("Erase", "消去"), role: .destructive) {
                guard media.trainingSettingsAccess == removal.access, media.choices.enrollment?.id == removal.item else {
                    media.trainingNotice = TrainingProblem.changed.message
                    return
                }
                do {
                    try media.eraseTrainingRecordings(approvedBy: removal.access, id: removal.item)
                    media.trainingNotice = cabinText("Erased on this iPad. Remove remote copies separately.",
                                                     "このiPadから消去しました。送信先のコピーは別途消去してください。")
                } catch { media.trainingNotice = TrainingProblem.storage.message }
            }
            Button(cabinText("Cancel", "キャンセル"), role: .cancel) {}
        } message: { _ in
            Text(cabinText("A result can only be checked while its original recordings remain here.",
                           "元の録音を消去すると、学習結果との照合ができなくなります。"))
        }
        .alert(cabinText("Remove trained detector?", "学習した検出方法を削除しますか？"),
               isPresented: $deletingDetector, presenting: pendingDetector) { removal in
            Button(cabinText("Remove", "削除"), role: .destructive) {
                media.removeTrained(approvedBy: removal.access, digest: removal.item)
            }
            Button(cabinText("Cancel", "キャンセル"), role: .cancel) {}
        } message: { _ in
            Text(cabinText("Removing an active detector stops listening until you choose a replacement.",
                           "使用中の検出方法を削除すると、別の方法を選択するまで待ち受けを停止します。"))
        }
    }

    private func clearCheck() {
        receipt = ""
        media.approvedTrainer = nil
        media.trainingNotice = nil
    }

    private var destinationCheck: some View {
        Section {
            Picker(cabinText("Check equipment", "学習環境の確認"), selection: $destination) {
                Text(TrainerDestination.pairedVM.displayName).tag(TrainerDestination.pairedVM)
                Text(TrainerDestination.ownerComputer.displayName).tag(TrainerDestination.ownerComputer)
            }
            if destination == .ownerComputer {
                Toggle(destination.handoff, isOn: $manual)
                Text(cabinText("The ZIP still goes to the paired chat. MusePad does not connect directly to this computer.",
                               "ZIPはペアリングしたチャットに送信します。MusePadからこのPCへの直接接続はありません。")).font(.footnote)
            }
            Text(cabinText("Use the supplied MusePad helper on that device with Python 3.10–3.14, 3 GB free disk and 1.5 GB free memory. Allow about 1 GB for materials and runtime. The helper downloads nothing.",
                           "学習先で付属のMusePadツールを使います。Python 3.10〜3.14、空きディスク3GB、空きメモリ1.5GBが必要です。教材や実行環境の目安は約1GBです。ツールはダウンロードを行いません。"))
            Text("python3 -I -B musepad_trainer.py preflight --destination \(destination.rawValue)")
                .textSelection(.enabled).font(.system(.callout, design: .monospaced))
            TextField(cabinText("Paste the successful JSON report", "成功時のJSONを貼り付け"), text: $receipt, axis: .vertical)
                .textInputAutocapitalization(.never).autocorrectionDisabled().lineLimit(2...5)
                .privacySensitive()
                .accessibilityIdentifier("training.receipt")
            Button(cabinText("Check report", "確認する")) {
                media.verifyTrainer(receipt, destination: destination, manual: manual)
                receipt = ""
            }.disabled(receipt.isEmpty || !ready || (destination == .ownerComputer && !manual))
            if approved, let checked = media.approvedTrainer?.receipt.checkedAt {
                Label(cabinText("Checked for one hour", "確認から1時間有効"), systemImage: "checkmark.circle")
                Text(checked, style: .time)
                Button(cabinText("Forget this check", "確認情報を破棄")) { clearCheck() }
            }
        } header: {
            Text(cabinText("Compatibility", "互換性"))
        } footer: {
            Text(cabinText("This checks compatibility only. Recording, sending and changing your wake phrase each need a separate tap.",
                           "互換性だけを確認します。録音、送信、呼びかけの変更にはそれぞれ別の承認が必要です。"))
        }
    }

    private var recording: some View {
        Section {
            if !DeviceAudio.microphoneGranted {
                Button(cabinText("Allow microphone", "マイクを許可")) {
                    media.requestAccess(microphone: true, transcription: false) {}
                }.disabled(!ready || !approved)
            }
            TextField(cabinText("Wake phrase", "呼びかけの言葉"), text: $phrase)
                .privacySensitive().autocorrectionDisabled()
            TextField(cabinText("Kana reading", "ひらがな・カタカナで読み方"), text: $reading)
                .privacySensitive().autocorrectionDisabled()
            LabeledContent(cabinText("Selected chat", "選択したチャット"), value: media.bus.link.selection)
            Button(cabinText("Review recording", "録音内容の確認へ")) {
                present { access in
                    _ = try media.requestEnrollment(phrase: phrase, reading: reading, settingsAccess: access)
                }
            }
            .disabled(!ready || !approved || !DeviceAudio.microphoneGranted || WakeLabel(phrase, reading: reading) == nil)
            .accessibilityIdentifier("training.recordReview")
        } header: {
            Text(cabinText("New enrollment", "新たに録音"))
        } footer: {
            Text(cabinText("Use 1–20 characters with a distinctive reading of 4–12 beats. Common words or short names can trigger by mistake. Allow about three minutes for 25 lines in a quiet room.",
                           "1〜20文字、読み方は4〜12拍の特徴的な言葉をおすすめします。日常の言葉や短い名前は誤反応しやすくなります。静かな部屋で25件、約3分かかります。"))
        }
    }

    private func detector(_ value: ApprovedWake) -> some View {
        Section {
            LabeledContent(cabinText("Phrase", "言葉"), value: value.label.phrase).privacySensitive()
            if media.choices.method != .trained {
                Button(cabinText("Use this detector", "この検出方法を使う")) { media.selectTrained() }
            } else {
                Label(cabinText("Selected", "選択中"), systemImage: "checkmark")
            }
            Picker(cabinText("Detection sensitivity", "検出感度"), selection: $media.sensitivity) {
                Text(cabinText("Low", "低")).tag(WakeSensitivity.low)
                Text(cabinText("Normal", "標準")).tag(WakeSensitivity.normal)
                Text(cabinText("High", "高")).tag(WakeSensitivity.high)
            }
            Button(cabinText("Remove trained detector", "学習した検出方法を削除"), role: .destructive) {
                guard let access = media.trainingSettingsAccess else { return }
                pendingDetector = Removal(access: access, item: value.digest)
                deletingDetector = true
            }
        } header: {
            Text(cabinText("Saved detector", "保存済みの検出方法"))
        } footer: {
            Text(cabinText("Lives on this iPad. Similar voices or recordings may match. Higher sensitivity may cause more false starts. You can return to standard wake or tap to talk in Conversation settings.",
                           "このiPadに保存しています。似た声や録音でも反応します。感度を上げると誤反応が増える場合があります。会話の設定で標準の呼びかけやタップでの開始に戻せます。"))
        }
    }

    private func recordings(_ set: WakeEnrollment) -> some View {
        Section {
            LabeledContent(cabinText("Phrase", "言葉"), value: set.route.label.phrase).privacySensitive()
            LabeledContent(cabinText("Chat", "チャット"), value: set.route.chatName).privacySensitive()
            LabeledContent(cabinText("Destination", "学習先"), value: set.route.destination.displayName)
            if set.transfer == .unconfirmed {
                Label(TrainingProblem.uncertain.message, systemImage: "exclamationmark.triangle")
            }
            if set.transfer != .sent {
                Button(cabinText("Review sending", "送信内容の確認へ")) {
                    present { _ in _ = try media.requestTrainingSend() }
                }.disabled(!ready || !approved || set.route.destination != destination || set.route.chatName != media.bus.link.selection)
                Text(cabinText("Check the same destination and select the original chat before sending.",
                               "送信前に同じ学習先の互換性を確認し、元のチャットを選択してください。")).font(.footnote)
            }
            if set.transfer != .recorded {
                if set.transfer == .sent {
                    Label(cabinText("Sent to the chat", "チャットに送信済み"), systemImage: "checkmark.circle")
                }
                Text(cabinText("On the approved device, train the received ZIP. Allow about 20 minutes or over an hour on a VM. Place the result in the paired VM.",
                               "承認した学習先で受信したZIPを学習します。約20分、VMでは1時間以上かかる場合があります。学習結果はペアリングしたVMに置いてください。"))
                Text("python3 -I -B musepad_trainer.py train --destination \(set.route.destination.rawValue) wake-word-voice.zip result.mrwake")
                    .textSelection(.enabled).font(.system(.callout, design: .monospaced))
                TextField(cabinText("VM path, e.g. result.mrwake", "VMのパス（例 result.mrwake）"), text: $file)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                Button(cabinText("Check result", "学習結果を照合")) {
                    present { _ in _ = try media.requestTrainingResult(file: file) }
                }.disabled(!ready || !file.hasSuffix(".mrwake") || set.route.chatName != media.bus.link.selection)
            }
            Button(cabinText("Erase training recordings", "学習用の録音を消去"), role: .destructive) {
                guard let access = media.trainingSettingsAccess else { return }
                pendingSet = Removal(access: access, item: set.id)
                deletingSet = true
            }
        } header: {
            Text(cabinText("25 protected recordings", "保護された録音25件"))
        } footer: {
            Text(cabinText("A failed check keeps this set and the current detector. Try training or recording again. Remove remote copies separately.",
                           "照合できなかった場合も録音と現在の検出方法は残ります。再学習や録り直しができます。送信済みのコピーは別途消去してください。"))
        }
    }

    private func present(_ start: (TrainingReviewAccess) throws -> Void) {
        guard ready, let access = media.trainingSettingsAccess,
              media.bus.leaveTrainingSettings(), access.permits(media.bus) else { return }
        do { try start(access) }
        catch {
            let message = cabinText("Check your connection, training destination and selected chat.",
                                    "接続状況、学習先、選択したチャットを確認してください。")
            media.trainingNotice = message
            media.bus.notify(message)
        }
    }
}

/// An acknowledged menu can lag the iPad's current choices. Reconnecting is
/// optional and never grants recording, sending or activation consent.
private struct TrainerRegistration: View {
    @ObservedObject var media: MuseMedia
    @ObservedObject var bus: RoomBus

    private func summary(_ names: Set<String>) -> String {
        let items = [
            (TrainingAvailability.status, cabinText("Status", "状態確認")),
            (TrainingAvailability.record, cabinText("Record", "録音")),
            (TrainingAvailability.send, cabinText("Send", "送信")),
            (TrainingAvailability.add, cabinText("Review result", "結果の照合")),
            (TrainingAvailability.erase, cabinText("Erase recordings", "録音の消去"))
        ]
        let labels = items.compactMap { names.contains($0.0) ? $0.1 : nil }
        return labels.isEmpty ? cabinText("None", "なし") : labels.joined(separator: cabinText(", ", "、"))
    }

    var body: some View {
        let next = bus.availableTraining()
        let online = bus.link.status == .ready
        Section {
            LabeledContent(cabinText("Current connection", "現在の接続で公開済み"),
                           value: online ? summary(bus.registeredTraining) : cabinText("Offline", "未接続"))
            if !online || next != bus.registeredTraining {
                LabeledContent(cabinText("Next connection", "次の接続で公開"), value: summary(next))
                if online {
                    Button(cabinText("Reconnect to update actions", "再接続して操作一覧を更新")) {
                        guard !media.permissionWaiting, media.training == nil, media.call == nil,
                              !media.waitingForClose, media.owner == bus.link.owner,
                              bus.refreshTrainingRegistration() else {
                            media.trainingNotice = cabinText("The connection is busy. Try again after current activity finishes.",
                                                             "通信中です。現在の処理が終わってからお試しください。")
                            return
                        }
                        media.trainingNotice = nil
                    }
                    .disabled(!bus.canRefreshTraining || media.permissionWaiting || media.training != nil)
                }
            }
        } header: {
            Text(cabinText("Requests from Muse", "Museからの操作"))
        } footer: {
            Text(cabinText("Muse receives this list when connecting. Expired or unavailable actions stop working immediately. Reconnect when idle to update the list, or wait for the next connection.",
                           "操作一覧は接続時にMuseに伝わります。期限が切れた操作や使えなくなった操作はすぐに拒否します。通信が終わってから再接続するか、次の接続をお待ちください。"))
        }
    }
}
#endif
