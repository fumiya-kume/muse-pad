#if os(iOS)
import SwiftUI

struct TrainerSettings: View {
    @ObservedObject var media: MuseMedia
    @EnvironmentObject private var bus: RoomBus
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
        media.trainingSettingsAccess != nil && media.conditions.ready && bus.link.verifiedChatSelection != nil &&
        !media.damaged && media.physicalAccess && !bus.link.sending && bus.link.activeChat == nil
    }

    var body: some View {
        let status = TrainingSettingsStatus(media)
        let access = status.access
        Form {
            Section {
                Text(cabinText("Train a wake detector on equipment you trust. Only these training recordings can leave this iPad. Private practice stays separate.",
                               "信頼できる機器で呼びかけを学習します。この機能で録音した学習用の音声だけが転送対象です。端末内の練習データは共有しません。",
                 "在你信任的设备上训练唤醒检测器。只有本次训练录音可以离开此 iPad。个人练习数据单独保留。", "在你信任的裝置上訓練喚醒偵測器。只有本次訓練錄音可以離開此 iPad。個人練習資料另行保留。"))
                if let reason = status.message() {
                    Label(reason, systemImage: "info.circle")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("training.settings.restriction")
                } else if !ready {
                    Label(cabinText("For new training, connect to Muse, unlock the microphone and finish any transfers. You can also use private practice in Conversation settings.",
                                    "新たに学習するには、Museに接続し、マイクのロックを解除して、進行中の転送を終えてください。「会話」設定で端末内の練習も選べます。",
                                    "如要开始新训练，请连接 Muse，解锁麦克风并完成正在进行的传输。也可以在“对话”设置中使用个人练习。",
                                    "如要開始新訓練，請連接 Muse，解鎖麥克風並完成進行中的傳輸。也可以在「對話」設定中使用個人練習。"),
                          systemImage: "info.circle").font(.callout)
                }
                if let notice = media.trainingNotice { Text(notice).font(.callout) }
                if let warning = media.warning { Text(warning).font(.callout) }
            }
            if let installed = media.choices.trained {
                detector(installed, access: access).disabled(access == nil)
            }
            if let set = media.choices.enrollment {
                recordings(set, access: access).disabled(access == nil)
            }
            destinationCheck
            TrainerRegistration(media: media, bus: bus)
            recording
        }
        .navigationTitle(cabinText("Wake training", "呼びかけの学習",
                 "唤醒训练", "喚醒訓練"))
        .onAppear {
            destination = media.approvedTrainer?.receipt.destination ??
                media.choices.enrollment?.route.destination ?? .pairedVM
            manual = media.approvedTrainer?.manual == true
        }
        .onChange(of: access) { _, current in
            if let pendingDetector, pendingDetector.access != current {
                deletingDetector = false
                self.pendingDetector = nil
            }
            if let pendingSet, pendingSet.access != current {
                deletingSet = false
                self.pendingSet = nil
            }
        }
        .onChange(of: destination) { _, selected in
            guard selected != media.approvedTrainer?.receipt.destination else { return }
            clearCheck()
            manual = false
        }
        .onChange(of: manual) { _, confirmed in
            if !confirmed && destination == .ownerComputer { clearCheck() }
        }
        .alert(cabinText("Erase training recordings?", "学習用の録音を消去しますか？",
                 "清除训练录音？", "要清除訓練錄音嗎？"),
               isPresented: $deletingSet, presenting: pendingSet) { removal in
            Button(cabinText("Erase", "消去",
                 "清除", "清除"), role: .destructive) {
                guard media.trainingSettingsAccess == removal.access, media.choices.enrollment?.id == removal.item else {
                    media.trainingNotice = TrainingProblem.changed.message
                    return
                }
                do {
                    try media.eraseTrainingRecordings(approvedBy: removal.access, id: removal.item)
                    media.trainingNotice = cabinText("Erased on this iPad. Remove remote copies separately.",
                                                     "このiPadから消去しました。送信先のコピーは別途消去してください。",
                 "已从此 iPad 清除。请另行删除远程副本。", "已從此 iPad 清除。請另行刪除遠端副本。")
                } catch { media.trainingNotice = TrainingProblem.storage.message }
            }
            Button(cabinText("Cancel", "キャンセル",
                 "取消", "取消"), role: .cancel) {}
        } message: { _ in
            Text(cabinText("A result can only be checked while its original recordings remain here.",
                           "元の録音を消去すると、学習結果との照合ができなくなります。",
                 "必须在此处保留原始录音，才能检查训练结果。", "必須在這裡保留原始錄音，才能檢查訓練結果。"))
        }
        .alert(cabinText("Remove trained detector?", "学習した検出方法を削除しますか？",
                 "移除已训练的检测器？", "要移除已訓練的偵測器嗎？"),
               isPresented: $deletingDetector, presenting: pendingDetector) { removal in
            Button(cabinText("Remove", "削除",
                 "移除", "移除"), role: .destructive) {
                media.removeTrained(approvedBy: removal.access, digest: removal.item)
            }
            Button(cabinText("Cancel", "キャンセル",
                 "取消", "取消"), role: .cancel) {}
        } message: { _ in
            Text(cabinText("Removing an active detector stops listening until you choose a replacement.",
                           "使用中の検出方法を削除すると、別の方法を選択するまで待ち受けを停止します。",
                 "移除正在使用的检测器后，聆听会停止，直到你选择其他方式。", "移除使用中的偵測器後，聆聽會停止，直到你選擇其他方式。"))
        }
    }

    private func clearCheck() {
        receipt = ""
        media.approvedTrainer = nil
        media.trainingNotice = nil
    }

    private var destinationCheck: some View {
        Section {
            Picker(cabinText("Check equipment", "学習環境の確認",
                 "检查设备", "檢查裝置"), selection: $destination) {
                Text(TrainerDestination.pairedVM.displayName).tag(TrainerDestination.pairedVM)
                Text(TrainerDestination.ownerComputer.displayName).tag(TrainerDestination.ownerComputer)
            }
            if destination == .ownerComputer {
                Toggle(destination.handoff, isOn: $manual)
                Text(cabinText("The ZIP still goes to the paired chat. MusePad does not connect directly to this computer.",
                               "ZIPはペアリングしたチャットに送信します。MusePadからこのPCへの直接接続はありません。",
                 "ZIP 仍会发送到已配对的聊天。MusePad 不会直接连接这台电脑。", "ZIP 仍會傳送至已配對的聊天。MusePad 不會直接連接這台電腦。")).font(.footnote)
            }
            Text(cabinText("Use the supplied MusePad helper on that device with Python 3.10–3.14, 3 GB free disk and 1.5 GB free memory. Allow about 1 GB for materials and runtime. The helper downloads nothing.",
                           "学習先で付属のMusePadツールを使います。Python 3.10〜3.14、空きディスク3GB、空きメモリ1.5GBが必要です。教材や実行環境の目安は約1GBです。ツールはダウンロードを行いません。",
                 "请在该设备上使用随附的 MusePad 辅助工具。需要 Python 3.10–3.14、3 GB 可用磁盘空间和 1.5 GB 可用内存。材料和运行环境约需 1 GB。工具不会下载任何内容。", "請在該裝置上使用隨附的 MusePad 輔助工具。需要 Python 3.10–3.14、3 GB 可用磁碟空間和 1.5 GB 可用記憶體。材料和執行環境約需 1 GB。工具不會下載任何內容。"))
            Text("python3 -I -B musepad_trainer.py preflight --destination \(destination.rawValue)")
                .textSelection(.enabled).font(.system(.callout, design: .monospaced))
            TextField(cabinText("Paste the successful JSON report", "成功時のJSONを貼り付け",
                 "粘贴检查成功的 JSON 报告", "貼上檢查成功的 JSON 報告"), text: $receipt, axis: .vertical)
                .textInputAutocapitalization(.never).autocorrectionDisabled().lineLimit(2...5)
                .privacySensitive()
                .accessibilityIdentifier("training.receipt")
            Button(cabinText("Check report", "確認する",
                 "检查报告", "檢查報告")) {
                media.verifyTrainer(receipt, destination: destination, manual: manual)
                receipt = ""
            }.disabled(receipt.isEmpty || !ready || (destination == .ownerComputer && !manual))
            if approved, let checked = media.approvedTrainer?.receipt.checkedAt {
                Label(cabinText("Checked for one hour", "確認から1時間有効",
                 "检查通过，一小时内有效", "檢查通過，一小時內有效"), systemImage: "checkmark.circle")
                Text(checked, style: .time)
                Button(cabinText("Forget this check", "確認情報を破棄",
                 "清除此检查结果", "清除此檢查結果")) { clearCheck() }
            }
        } header: {
            Text(cabinText("Compatibility", "互換性",
                 "兼容性", "相容性"))
        } footer: {
            Text(cabinText("This checks compatibility only. Recording, sending and changing your wake phrase each need a separate tap.",
                           "互換性だけを確認します。録音、送信、呼びかけの変更にはそれぞれ別の承認が必要です。",
                 "此操作只检查兼容性。录音、发送和更改唤醒短语都需要你分别点按确认。", "此操作只檢查相容性。錄音、傳送和更改喚醒詞都需要你分別點選確認。"))
        }
    }

    private var recording: some View {
        Section {
            if !DeviceAudio.microphoneGranted {
                Button(cabinText("Allow microphone", "マイクを許可",
                 "允许使用麦克风", "允許使用麥克風")) {
                    media.requestAccess(microphone: true, transcription: false) {}
                }.disabled(!ready || !approved)
            }
            TextField(cabinText("Wake phrase", "呼びかけの言葉",
                 "唤醒短语", "喚醒詞"), text: $phrase)
                .privacySensitive().autocorrectionDisabled()
            TextField(cabinText("Kana reading", "ひらがな・カタカナで読み方",
                 "日语假名读音", "日文假名讀音"), text: $reading)
                .privacySensitive().autocorrectionDisabled()
            LabeledContent(cabinText("Selected chat", "選択したチャット",
                 "所选聊天", "所選聊天"), value: media.bus?.link.verifiedChatSelection?.label ??
                     cabinText("Check chat settings", "保存先を確認", "检查对话设置", "檢查對話設定"))
            Button(cabinText("Review recording", "録音内容の確認へ",
                 "查看录音请求", "查看錄音請求")) {
                present { access in
                    _ = try media.requestEnrollment(phrase: phrase, reading: reading, settingsAccess: access)
                }
            }
            .disabled(!ready || !approved || !DeviceAudio.microphoneGranted || WakeLabel(phrase, reading: reading) == nil)
            .accessibilityIdentifier("training.recordReview")
        } header: {
            Text(cabinText("New enrollment", "新たに録音",
                 "新登记", "新增登錄"))
        } footer: {
            Text(cabinText("Use 1–20 characters with a distinctive reading of 4–12 beats. Common words or short names can trigger by mistake. Allow about three minutes for 25 lines in a quiet room.",
                           "1〜20文字、読み方は4〜12拍の特徴的な言葉をおすすめします。日常の言葉や短い名前は誤反応しやすくなります。静かな部屋で25件、約3分かかります。",
                 "请使用 1 至 20 个字符的短语，读音为 4 至 12 拍且易于区分。常用词或短名称可能导致误触发。在安静的房间录完 25 句约需三分钟。", "請使用 1 至 20 個字元的詞語，讀音為 4 至 12 拍且容易區分。常用詞或短名稱可能導致誤觸發。在安靜的房間錄完 25 句約需三分鐘。"))
        }
    }

    private func detector(_ value: ApprovedWake, access: TrainingReviewAccess?) -> some View {
        Section {
            LabeledContent(cabinText("Phrase", "言葉",
                 "短语", "詞語"), value: value.label.phrase).privacySensitive()
            if media.choices.method != .trained {
                Button(cabinText("Use this detector", "この検出方法を使う",
                 "使用此检测器", "使用此偵測器")) {
                    guard let access else { return }
                    media.selectTrained(approvedBy: access, digest: value.digest)
                }
                .accessibilityIdentifier("training.detector.use")
            } else {
                Label(cabinText("Selected", "選択中",
                 "已选择", "已選取"), systemImage: "checkmark")
            }
            Picker(cabinText("Detection sensitivity", "検出感度",
                 "检测灵敏度", "偵測靈敏度"), selection: Binding(get: { media.sensitivity }, set: { setting in
                    guard let access, media.trainingSettingsAccess == access,
                          media.choices.trained?.digest == value.digest else { return }
                    media.sensitivity = setting
                })) {
                Text(cabinText("Low", "低",
                 "低", "低")).tag(WakeSensitivity.low)
                Text(cabinText("Normal", "標準",
                 "标准", "標準")).tag(WakeSensitivity.normal)
                Text(cabinText("High", "高",
                 "高", "高")).tag(WakeSensitivity.high)
            }
            Button(cabinText("Remove trained detector", "学習した検出方法を削除",
                 "移除已训练的检测器", "移除已訓練的偵測器"), role: .destructive) {
                guard let access, media.trainingSettingsAccess == access,
                      media.choices.trained?.digest == value.digest else { return }
                pendingDetector = Removal(access: access, item: value.digest)
                deletingDetector = true
            }
            .accessibilityIdentifier("training.detector.remove")
        } header: {
            Text(cabinText("Saved detector", "保存済みの検出方法",
                 "已保存的检测器", "已儲存的偵測器"))
        } footer: {
            Text(cabinText("Lives on this iPad. Similar voices or recordings may match. Higher sensitivity may cause more false starts. You can return to standard wake or tap to talk in Conversation settings.",
                           "このiPadに保存しています。似た声や録音でも反応します。感度を上げると誤反応が増える場合があります。会話の設定で標準の呼びかけやタップでの開始に戻せます。",
                 "检测器保留在此 iPad 上。相似的声音或录音也可能匹配。灵敏度越高，越可能误触发。可在“对话”设置中恢复标准唤醒方式，或轻点发起对话。", "偵測器保留在此 iPad 上。相似的聲音或錄音也可能符合。靈敏度越高，越可能誤觸發。可在「對話」設定中恢復標準喚醒方式，或點一下開始對話。"))
        }
    }

    private func recordings(_ set: WakeEnrollment, access: TrainingReviewAccess?) -> some View {
        Section {
            LabeledContent(cabinText("Phrase", "言葉",
                 "短语", "詞語"), value: set.route.label.phrase).privacySensitive()
            LabeledContent(cabinText("Chat", "チャット",
                 "聊天", "聊天"), value: set.route.chatDestination.label).privacySensitive()
            LabeledContent(cabinText("Destination", "学習先",
                 "目标设备", "目標裝置"), value: set.route.destination.displayName)
            if set.transfer == .unconfirmed {
                Label(TrainingProblem.uncertain.message, systemImage: "exclamationmark.triangle")
            }
            if set.transfer != .sent {
                Button(cabinText("Review sending", "送信内容の確認へ",
                 "查看发送请求", "查看傳送請求")) {
                    present { _ in _ = try media.requestTrainingSend() }
                }.disabled(!ready || !approved || set.route.destination != destination || set.route.chatDestination != media.bus?.link.verifiedChatSelection)
                Text(cabinText("Check the same destination and select the original chat before sending.",
                               "送信前に同じ学習先の互換性を確認し、元のチャットを選択してください。",
                 "发送前，请检查同一目标设备并选择原来的聊天。", "傳送前，請檢查同一目標裝置並選擇原來的聊天。")).font(.footnote)
            }
            if set.transfer != .recorded {
                if set.transfer == .sent {
                    Label(cabinText("Sent to the chat", "チャットに送信済み",
                 "已发送到聊天", "已傳送至聊天"), systemImage: "checkmark.circle")
                }
                Text(cabinText("On the approved device, train the received ZIP. Allow about 20 minutes or over an hour on a VM. Place the result in the paired VM.",
                               "承認した学習先で受信したZIPを学習します。約20分、VMでは1時間以上かかる場合があります。学習結果はペアリングしたVMに置いてください。",
                 "请在批准的设备上使用收到的 ZIP 进行训练。大约需要 20 分钟，使用虚拟机可能超过一小时。请将结果放入已配对的虚拟机。", "請在核准的裝置上使用收到的 ZIP 進行訓練。大約需要 20 分鐘，使用虛擬機器可能超過一小時。請將結果放入已配對的虛擬機器。"))
                Text("python3 -I -B musepad_trainer.py train --destination \(set.route.destination.rawValue) wake-word-voice.zip result.mrwake")
                    .textSelection(.enabled).font(.system(.callout, design: .monospaced))
                TextField(cabinText("VM path, e.g. result.mrwake", "VMのパス（例 result.mrwake）",
                 "虚拟机路径，例如 result.mrwake", "虛擬機器路徑，例如 result.mrwake"), text: $file)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                Button(cabinText("Check result", "学習結果を照合",
                 "检查结果", "檢查結果")) {
                    present { _ in _ = try media.requestTrainingResult(file: file) }
                }.disabled(!ready || !file.hasSuffix(".mrwake") || set.route.chatDestination != media.bus?.link.verifiedChatSelection)
            }
            Button(cabinText("Erase training recordings", "学習用の録音を消去",
                 "清除训练录音", "清除訓練錄音"), role: .destructive) {
                guard let access, media.trainingSettingsAccess == access,
                      media.choices.enrollment?.id == set.id else { return }
                pendingSet = Removal(access: access, item: set.id)
                deletingSet = true
            }
            .accessibilityIdentifier("training.recordings.erase")
        } header: {
            Text(cabinText("25 protected recordings", "保護された録音25件",
                 "25 条受保护的录音", "25 則受保護的錄音"))
        } footer: {
            Text(cabinText("A failed check keeps this set and the current detector. Try training or recording again. Remove remote copies separately.",
                           "照合できなかった場合も録音と現在の検出方法は残ります。再学習や録り直しができます。送信済みのコピーは別途消去してください。",
                 "检查失败时，这组录音和当前检测器会保留。请重新训练或录音，并另行删除远程副本。", "檢查失敗時，這組錄音和目前的偵測器會保留。請重新訓練或錄音，並另行刪除遠端副本。"))
        }
    }

    private func present(_ start: (TrainingReviewAccess) throws -> Void) {
        guard ready, let bus = media.bus, let access = media.trainingSettingsAccess,
              bus.leaveTrainingSettings(), access.permits(bus) else { return }
        do { try start(access) }
        catch {
            let message = cabinText("Check your connection, training destination and selected chat.",
                                    "接続状況、学習先、選択したチャットを確認してください。",
                 "请检查连接、训练目标设备和所选聊天。", "請檢查連線、訓練目標裝置和所選聊天。")
            media.trainingNotice = message
            bus.notify(message)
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
            (TrainingAvailability.status, cabinText("Status", "状態確認",
                 "状态", "狀態")),
            (TrainingAvailability.record, cabinText("Record", "録音",
                 "录音", "錄音")),
            (TrainingAvailability.send, cabinText("Send", "送信",
                 "发送", "傳送")),
            (TrainingAvailability.add, cabinText("Review result", "結果の照合",
                 "查看结果", "查看結果")),
            (TrainingAvailability.erase, cabinText("Erase recordings", "録音の消去",
                 "清除录音", "清除錄音"))
        ]
        let labels = items.compactMap { names.contains($0.0) ? $0.1 : nil }
        return labels.isEmpty ? cabinText("None", "なし",
                 "无", "無") : labels.joined(separator: cabinText(", ", "、",
                 "、", "、"))
    }

    var body: some View {
        let next = bus.availableTraining()
        let online = bus.link.status == .ready
        Section {
            LabeledContent(cabinText("Current connection", "現在の接続で公開済み",
                 "当前连接", "目前連線"),
                           value: online ? summary(bus.registeredTraining) : cabinText("Offline", "未接続",
                 "离线", "離線"))
            if !online || next != bus.registeredTraining {
                LabeledContent(cabinText("Next connection", "次の接続で公開",
                 "下次连接", "下次連線"), value: summary(next))
                if online {
                    Button(cabinText("Reconnect to update actions", "再接続して操作一覧を更新",
                 "重新连接以更新操作", "重新連線以更新操作")) {
                        guard !media.permissionWaiting, media.training == nil, media.call == nil,
                              !media.waitingForClose, media.owner == bus.link.owner,
                              bus.refreshTrainingRegistration() else {
                            media.trainingNotice = cabinText("The connection is busy. Try again after current activity finishes.",
                                                             "通信中です。現在の処理が終わってからお試しください。",
                 "连接正忙。请在当前操作完成后重试。", "連線忙碌中。請在目前操作完成後重試。")
                            return
                        }
                        media.trainingNotice = nil
                    }
                    .disabled(!bus.canRefreshTraining || media.permissionWaiting || media.training != nil)
                }
            }
        } header: {
            Text(cabinText("Requests from Muse", "Museからの操作",
                 "来自 Muse 的请求", "來自 Muse 的請求"))
        } footer: {
            Text(cabinText("Muse receives this list when connecting. Expired or unavailable actions stop working immediately. Reconnect when idle to update the list, or wait for the next connection.",
                           "操作一覧は接続時にMuseに伝わります。期限が切れた操作や使えなくなった操作はすぐに拒否します。通信が終わってから再接続するか、次の接続をお待ちください。",
                 "连接时 Muse 会收到此列表。已过期或不可用的操作会立即停止。空闲时可重新连接来更新列表，也可等到下次连接。", "連線時 Muse 會收到此清單。已過期或無法使用的操作會立即停止。閒置時可重新連線來更新清單，也可等到下次連線。"))
        }
    }
}
#endif
