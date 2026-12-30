#if os(iOS)
import SwiftUI
import UIKit

struct VoiceSettings: View {
    @ObservedObject var media: MuseMedia
    var showPhraseFirst = false
    @Environment(\.openURL) private var openURL
    @State private var phrase = ""
    @State private var deleting = false
    private var method: String {
        switch media.choices.method {
        case .standard: return "Hey Muse"
        case .text: return media.choices.personalText
        case .practice: return media.choices.profile?.label.phrase ?? "—"
        case .trained: return media.choices.trained?.label.phrase ?? "—"
        case .paused: return cabinText("Paused", "停止中")
        }
    }
    var body: some View {
        Form {
            if showPhraseFirst {
                methodSettings
                listening
            } else {
                conversation
                listening
                methodSettings
                privacy
                output
            }
            if let warning = media.warning {
                Section {
                    Label(warning, systemImage: "exclamationmark.triangle")
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        Button(cabinText("Open iPad Settings", "iPadの設定を開く")) { openURL(url) }
                    }
                }
            }
        }
        .navigationTitle(showPhraseFirst ? cabinText("Choose a wake phrase", "合言葉の選択") :
                         cabinText("Conversation", "会話"))
        .onAppear { phrase = media.choices.personalText }
        .alert(cabinText("Delete private practice?", "端末内の練習データを消去しますか？"), isPresented: $deleting) {
            Button(cabinText("Delete", "消去"), role: .destructive) { media.deleteProfile() }
            Button(cabinText("Cancel", "キャンセル"), role: .cancel) {}
        } message: {
            Text(cabinText("If in use, listening stops until you choose another method.",
                           "使用中の場合は、別の方法を選択するまで待ち受けを停止します。"))
        }
    }
    private var conversation: some View {
        Section {
            Picker(cabinText("Next conversation", "次の会話"), selection: $media.prefersVideo) {
                Text(cabinText("Voice", "音声")).tag(false)
                Text(cabinText("Video", "ビデオ")).tag(true)
                    .disabled(media.installedVideo?.available != true)
            }
            if media.installedVideo?.available != true {
                Text(cabinText("Live video unavailable. You can use voice or text.", "ライブ映像は利用できません。音声か文字で会話できます。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Picker(cabinText("Time to answer", "返事を待つ時間"), selection: $media.wait) {
                Text(cabinText("Short", "短め")).tag(AnswerWait.short)
                Text(cabinText("Standard", "標準")).tag(AnswerWait.standard)
                Text(cabinText("Long", "長め")).tag(AnswerWait.long)
            }
        } footer: {
            let w = media.wait
            let initial = Int(w.seconds(first: true, question: false))
            let ordinary = Int(w.seconds(first: false, question: false))
            let question = Int(w.seconds(first: false, question: true))
            Text(cabinText("First words \(initial)s · Replies \(ordinary)s · Questions \(question)s",
                           "話し始め \(initial)秒・通常 \(ordinary)秒・質問のあと \(question)秒"))
        }
    }

    private var listening: some View {
        Section {
            if media.choices.enabled {
                Label(cabinText("Wake listening allowed", "待ち受けを許可済み"), systemImage: "checkmark.circle")
                Text(cabinText("Tap the moon to rest. Hold it to lock or unlock the app microphone. You can also use Lock microphone in Settings.",
                               "月をタップすると休止します。長押しでアプリのマイクをロック・解除できます。設定の「マイクをロック」でも切り替えられます。"))
                    .font(.callout)
                Button(cabinText("Revoke listening permission", "待ち受けの許可を取り消す"), role: .destructive) {
                    media.setWake(false)
                }.accessibilityIdentifier("voice.revokeWake")
            } else {
                Button(cabinText("Allow wake listening on this iPad", "このiPadで待ち受けを許可")) {
                    media.setWake(true)
                }
                .disabled(media.owner == nil || media.permissionWaiting || media.damaged)
                .accessibilityIdentifier("voice.allowWake")
            }
            LabeledContent(cabinText("Selected phrase", "選択中の言葉"), value: method)
            ListeningStatus(bus: media.bus)
            if media.cleanupPending {
                Label(cabinText("The last call end is unconfirmed. Automatic listening is paused.",
                                "前回の通話の終了を確認できません。待ち受けを一時停止しました。"), systemImage: "exclamationmark.triangle")
            }
            if media.recognitionFailures >= 5 && media.choices.enabled {
                Button(cabinText("Retry listening", "待ち受けを再試行")) { media.setWake(true) }
            }
            if media.owner == nil { Text(cabinText("Pair Muse first.", "先にMuseを接続してください。")) }
        } header: {
            Label(cabinText("Wake phrase", "呼びかけ"), systemImage: "waveform")
        } footer: {
            Text(cabinText("Detection stays on this iPad. A match starts a conversation and sends speech or a confirmed request to Muse. Other people or recordings may trigger it. Listening pauses during settings, manual rest and when this app leaves the foreground.",
                           "検出はこのiPad内で行います。一致すると会話が始まり、音声または確定した依頼文がMuseへ送られます。他の人の声や録音でも反応することがあります。設定中・手動休止中・バックグラウンドでは待ち受けません。"))
        }
    }
    private var methodSettings: some View {
        Section {
            Button(cabinText("Restore standard wake phrase", "標準の呼びかけに戻す")) { media.chooseText(nil) }
            TextField(cabinText("Custom spoken phrase", "好きな呼びかけの言葉"), text: $phrase)
                .privacySensitive().autocorrectionDisabled()
            Button(cabinText("Use on-device text matching", "端末内の音声認識で言葉を照合")) {
                media.chooseText(phrase)
            }.disabled(phrase.isEmpty || phrase.count > 20)
            NavigationLink {
                PracticeView(media: media)
            } label: {
                Label(cabinText("Practice only on this iPad", "このiPadだけで覚える"), systemImage: "ipad")
            }
            NavigationLink {
                TrainerSettings(media: media)
            } label: {
                Label(cabinText("Train on an approved computer or VM", "承認したPCまたはVMで学習"), systemImage: "desktopcomputer")
            }
            if let profile = media.choices.profile {
                LabeledContent(cabinText("Practiced phrase", "練習した言葉"), value: profile.label.phrase).privacySensitive()
                if media.choices.method != .practice {
                    Button(cabinText("Use this practiced phrase", "練習した呼びかけを使う")) {
                        media.edit { $0.method = .practice }
                    }
                }
                Picker(cabinText("Practice sensitivity", "端末内での検出感度"), selection: $media.sensitivity) {
                    Text(cabinText("Low", "低")).tag(WakeSensitivity.low)
                    Text(cabinText("Normal", "標準")).tag(WakeSensitivity.normal)
                    Text(cabinText("High", "高")).tag(WakeSensitivity.high)
                }
                Text(cabinText("High may trigger more often.", "「高」では誤反応が増えることがあります。")).font(.footnote)
                Button(media.testing ? cabinText("Stop private test", "テストを停止") :
                       cabinText("Test privately for 15 seconds", "15秒間、端末内でテスト")) {
                    if media.testing { media.endTest(matched: false) } else { media.tryOffline() }
                }
                if !media.practiceHint.isEmpty { Text(media.practiceHint).font(.callout) }
            }
            if media.choices.profile != nil || media.damaged {
                Button(cabinText("Delete private practice", "練習データを消去"), role: .destructive) { deleting = true }
            }
        } header: {
            Text(cabinText("Choose a method", "呼びかけ方法"))
        } footer: {
            Text(cabinText("Text matching requires on-device Speech Recognition. Private practice uses just the microphone. External learning requires a checked trainer and separate approvals. No wake phrase verifies the speaker’s identity.",
                           "言葉の照合には端末内の音声認識が必要です。端末内の練習にはマイクだけで十分です。外部学習には学習環境の確認と個別の承認が必要です。どの方法も本人確認には使えません。"))
        }
        .disabled(media.owner == nil || media.permissionWaiting)
        .onDisappear { if media.testing { media.endTest(matched: false) } }
    }
    private var privacy: some View {
        Section {
            Toggle(cabinText("Allow hands-free answers", "お誘いに声で返事する"),
                   isOn: Binding(get: { media.choices.handsFree }, set: { on in media.edit { $0.handsFree = on } }))
            .disabled(media.owner == nil || (!media.choices.enabled && !media.choices.handsFree))
            .accessibilityIdentifier("voice.invitationAnswers")
        } header: {
            Text(cabinText("Incoming invitations", "Museからのお誘い"))
        } footer: {
            Text(cabinText("After the invitation, the microphone sends your answer to Muse. Each answer has 15 seconds, plus up to 6 seconds for a reply in progress. MusePad can ask twice more. Leave off for buttons only.",
                           "案内のあと、マイクでお返事をMuseに送ります。1回15秒で、返事の途中なら最長6秒延長します。聞き直しは2回までです。オフではボタンだけで応答できます。"))
        }
    }
    private var output: some View {
        Section {
            LabeledContent(cabinText("MusePad volume", "MusePadの音量"), value: "\(media.volume)%")
            Slider(value: Binding(get: { Double(media.volume) }, set: { media.applyGain(Int($0.rounded()), feedback: false) }),
                   in: 0...100, step: 1)
            .accessibilityLabel(cabinText("MusePad volume", "MusePadの音量"))
            Toggle(cabinText("Allow Muse and shortcuts to adjust this volume", "Museとショートカットによる音量調整を許可"),
                   isOn: Binding(get: { media.choices.allowVolume }, set: media.allowGain))
                .disabled(media.owner == nil)
            Toggle(cabinText("Request spoken replies to voice notes", "音声メモに音声での返信を希望"),
                   isOn: Binding(get: { media.choices.spokenNotes }, set: { on in media.edit { $0.spokenNotes = on } }))
                .disabled(media.owner == nil)
            Toggle(cabinText("Use synthetic iPad speech if reply audio is missing", "音声がない場合にiPadの合成音声で読み上げる"),
                   isOn: Binding(get: { media.choices.syntheticBackup }, set: { on in media.edit { $0.syntheticBackup = on } }))
                .disabled(!media.choices.spokenNotes || media.owner == nil)
        } header: {
            Text(cabinText("Audio output", "音声出力"))
        } footer: {
            Text(cabinText("System volume remains under your control. Voice notes and conversations go to the paired service. Deleting data on this iPad cannot erase remote copies.",
                           "システム音量は変わりません。音声メモと会話は接続先のサービスに届きます。このiPadで削除しても、送信先のデータは消去されません。"))
        }
    }
}

private struct ListeningStatus: View {
    @ObservedObject var bus: RoomBus
    var body: some View {
        LabeledContent(cabinText("Current status", "現在の状態"),
                       value: bus.media.wakeListening ? cabinText("Listening", "待ち受け中") :
                        cabinText("Wake listening paused", "待ち受け停止中"))
    }
}

private struct PracticeView: View {
    @ObservedObject var media: MuseMedia
    @State private var phrase = ""
    @State private var reading = ""
    @Environment(\.dismiss) private var dismiss
    private var label: WakeLabel? { WakeLabel(phrase, reading: reading) }

    var body: some View {
        Form {
            if let session = media.practice {
                if session.finished { result(session) }
                else { guide(session) }
                if !media.practiceHint.isEmpty { Text(media.practiceHint).font(.headline) }
                Button(cabinText("Cancel and erase these examples", "中止して今回の記録を消去"), role: .cancel) {
                    media.cancelPractice()
                }
            } else {
                Section {
                    Text(cabinText("Choose a distinctive phrase of 4–12 Japanese beats. Use a short display label and write the reading in kana.",
                                   "聞き分けやすい4〜12拍の言葉を選んでください。表示名は20文字まで、読みはかなで入力します。"))
                    TextField(cabinText("Display label", "表示名"), text: $phrase).autocorrectionDisabled()
                    TextField(cabinText("Reading in kana", "読み（かな）"), text: $reading).autocorrectionDisabled()
                    if (!reading.isEmpty || !phrase.isEmpty) && label == nil {
                        Text(cabinText("Check the label and kana. Small vowels and small ya, yu and yo do not add a beat.",
                                       "表示名と読みを確認してください。小さい母音や「ゃゅょ」は拍数に含めません。"))
                        .font(.footnote).foregroundStyle(.secondary)
                    }
                }.privacySensitive()
                Section {
                    Text(cabinText("Practice 5 times nearby and 5 times at your usual distance. Add 5 ordinary phrases, then try 7 fresh checks. No internet or language model is needed.",
                                   "近くで5回、普段の距離で5回、そのほかの言葉を5回練習し、新しい発話で7回確認します。通信や言語モデルは不要です。"))
                    Text(cabinText("Only this iPad uses the microphone during practice. It stores a protected sound description after you choose Use. Raw audio is discarded. You can delete the description in Settings.",
                                   "練習中のマイク音声はこのiPadだけで処理します。「使う」を選ぶと保護された音の特徴だけが残り、録音は破棄されます。特徴は設定で削除できます。"))
                    Text(cabinText("Short words, distance, another microphone or TV audio can cause errors. This is not identity verification. After activation, a match can start a connected conversation that sends audio to Muse.",
                                   "短い言葉・距離・別のマイク・テレビの音で誤反応することがあります。本人確認には使えません。有効にした後、一致すると接続中のMuseへ会話の音声を送ります。"))
                    Button(cabinText("Agree and begin private practice", "同意して端末内の練習を開始")) {
                        if let label { media.startPractice(label) }
                    }.disabled(label == nil || media.permissionWaiting || !media.canPractice)
                    if !media.canPractice {
                        Text(cabinText("Check microphone lock and presence settings.",
                                       "マイクのロックと必要な端末の接続を確認してください。"))
                    }
                    if !media.practiceHint.isEmpty { Text(media.practiceHint) }
                    if let warning = media.warning { Text(warning) }
                }
            }
        }
        .navigationTitle(cabinText("Private practice", "このiPadだけで覚える"))
        .onDisappear {
            media.cancelPractice()
            media.permissionID = UUID()
            media.permissionWaiting = false
        }
    }

    private func guide(_ session: LocalPractice) -> some View {
        let stage = session.stage
        let far = stage == .far || stage == .checkFar
        let index = session.position + 1
        return Section {
            Text(stage.isTrial ? cabinText("Silent check", "静かなテスト") : cabinText("Practice", "練習"))
                .font(.title3.bold())
            if stage.isPositive {
                Text(far ? cabinText("Move to your usual distance", "普段の距離へ移動してください")
                         : cabinText("Stay near the iPad", "iPadの近くで話してください"))
                Text(session.label.phrase).font(.title.bold()).privacySensitive()
                Text(session.label.reading).foregroundStyle(.secondary).privacySensitive()
            } else {
                Text(cabinText("Say a different everyday phrase without your wake phrase.",
                               "呼びかけの言葉を含まない日常のひと言を、毎回変えて話してください。"))
                if index == 1 { Text(cabinText("Choose one that sounds similar.", "今回は似た音の言葉にしてください。")) }
            }
            ProgressView(value: Double(session.position), total: Double(stage.count))
            Text(cabinText("Example \(index) of \(stage.count)", "\(stage.count)回中 \(index)回目")).monospacedDigit()
            if media.practicing {
                Label(cabinText("Microphone on · private", "録音中・端末内のみ"), systemImage: "mic.fill")
            } else {
                Button(cabinText("Record this example", "今回のひと言を録音")) { media.nextExample() }
            }
        } footer: {
            Text(cabinText("Wait for Speak now. Pause after the phrase. No calls, replies, shortcuts or uploads. Stops after 90 seconds without a usable recording.",
                           "「話してください」の表示を待ち、言葉のあとで少し間を空けます。通話・応答・ショートカット・送信は行いません。90秒間録音できないと終了します。"))
        }
    }
    private func result(_ session: LocalPractice) -> some View {
        Section {
            let score = session.score
            Text(score.passes ? cabinText("Check passed", "確認に合格") : cabinText("Try the check again", "再確認してください"))
                .font(.headline)
            Text(cabinText("Nearby \(score.near)/2 · Usual distance \(score.far)/2 · False matches \(score.falseAlarms)/3",
                           "近く \(score.near)/2・普段の距離 \(score.far)/2・誤反応 \(score.falseAlarms)/3"))
            if score.passes {
                Button(cabinText("Use this wake phrase", "この呼びかけを使う")) {
                    media.usePractice()
                    if media.practice == nil { dismiss() }
                }
            } else {
                Button(cabinText("Repeat the seven checks", "7回のテストをやり直す")) {
                    media.practice?.retryCheck()
                    media.practiceDeadline = media.now + 90
                    media.practiceHint = ""
                }
            }
        } footer: {
            Text(cabinText("Only Use changes the detector. Wake listening needs separate permission.",
                           "「使う」を選ぶまでは検出方法は変わりません。待ち受けには別に許可が必要です。"))
        }
    }
}
#endif
