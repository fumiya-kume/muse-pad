#if os(iOS)
import SwiftUI
import UIKit

struct VoiceSettings: View {
    @ObservedObject var media: MuseMedia
    var showPhraseFirst = false
    @Environment(\.openURL) private var openURL
    @State private var phrase = ""
    @State private var deleting = false
    @State private var speechOptions = [CabinLanguage]()
    @Environment(\.scenePhase) private var phase
    private var method: String {
        switch media.choices.method {
        case .standard: return cabinText("Hey Muse", "ねえミューズ", "你好缪斯", "你好繆斯")
        case .text: return media.choices.personalText
        case .practice: return media.choices.profile?.label.phrase ?? "—"
        case .trained: return media.choices.trained?.label.phrase ?? "—"
        case .paused: return cabinText("Paused", "停止中",
                 "已暂停", "已暫停")
        }
    }
    var body: some View {
        Form {
            MediaSaveNotice(media: media)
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
                        Button(cabinText("Open iPad Settings", "iPadの設定を開く",
                 "打开 iPad 设置", "開啟 iPad 設定")) { openURL(url) }
                    }
                }
            }
        }
        .navigationTitle(showPhraseFirst ? cabinText("Choose a wake phrase", "合言葉の選択",
                 "选择唤醒短语", "選擇喚醒詞") :
                         cabinText("Conversation", "会話",
                 "对话", "對話"))
        .onAppear { phrase = media.choices.personalText; refreshLanguages() }
        .onDisappear {
            media.leaveVoiceSettings()
            if !showPhraseFirst { media.cancelGainRequest() }
        }
        .onChange(of: phase) { _, now in if now == .active { refreshLanguages() } }
        .onChange(of: media.permissionWaiting) { _, waiting in if !waiting { refreshLanguages() } }
        .alert(cabinText("Delete private practice?", "端末内の練習データを消去しますか？",
                 "删除个人练习？", "要刪除個人練習嗎？"), isPresented: $deleting) {
            Button(cabinText("Delete", "消去",
                 "删除", "刪除"), role: .destructive) { media.deleteProfile() }
            Button(cabinText("Cancel", "キャンセル",
                 "取消", "取消"), role: .cancel) {}
        } message: {
            Text(cabinText("If in use, listening stops until you choose another method.",
                           "使用中の場合は、別の方法を選択するまで待ち受けを停止します。",
                 "如果正在使用，聆听会停止，直到你选择其他方式。", "如果正在使用，聆聽會停止，直到你選擇其他方式。"))
        }
    }
    private var conversation: some View {
        Section {
            Picker(cabinText("Next conversation", "次の会話",
                 "下次对话", "下次對話"), selection: $media.prefersVideo) {
                Text(cabinText("Voice", "音声",
                 "语音", "語音")).tag(false)
                Text(cabinText("Video", "ビデオ",
                 "视频", "視訊")).tag(true)
                    .disabled(media.installedVideo?.available != true)
            }
            if media.installedVideo?.available != true {
                Text(cabinText("Live video unavailable. You can use voice or text.", "ライブ映像は利用できません。音声か文字で会話できます。",
                 "实时视频不可用。可以使用语音或文字。", "即時視訊無法使用。可以使用語音或文字。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Picker(cabinText("Time to answer", "返事を待つ時間",
                 "等待回复的时间", "等候回覆的時間"), selection: $media.wait) {
                Text(cabinText("Short", "短め",
                 "较短", "較短")).tag(AnswerWait.short)
                Text(cabinText("Standard", "標準",
                 "标准", "標準")).tag(AnswerWait.standard)
                Text(cabinText("Long", "長め",
                 "较长", "較長")).tag(AnswerWait.long)
            }
        } footer: {
            let w = media.wait
            let initial = Int(w.seconds(first: true, question: false))
            let ordinary = Int(w.seconds(first: false, question: false))
            let question = Int(w.seconds(first: false, question: true))
            Text(cabinText("First words \(initial)s · Replies \(ordinary)s · Questions \(question)s",
                           "話し始め \(initial)秒・通常 \(ordinary)秒・質問のあと \(question)秒",
                 "开始说话 \(initial) 秒 · 回复 \(ordinary) 秒 · 提问后 \(question) 秒", "開始說話 \(initial) 秒 · 回覆 \(ordinary) 秒 · 提問後 \(question) 秒"))
        }
    }

    private var listening: some View {
        Section {
            if media.damaged {
                Label(cabinText("Listening is paused. You can revoke permission before the settings recover.",
                                "待ち受けを停止中です。設定が復旧する前でも許可を取り消せます。",
                                "已暂停聆听。设置恢复前也可以撤销权限。", "已暫停聆聽。設定恢復前也可以撤銷權限。"),
                      systemImage: "mic.slash")
            } else if media.choices.enabled {
                Label(cabinText("Wake listening allowed", "待ち受けを許可済み",
                 "已允许待机聆听", "已允許待機聆聽"), systemImage: "checkmark.circle")
                Text(cabinText("Tap the moon to rest. Hold it to lock or unlock the app microphone. You can also use Lock microphone in Settings.",
                               "月をタップすると休止します。長押しでアプリのマイクをロック・解除できます。設定の「マイクをロック」でも切り替えられます。",
                 "轻点月亮即可休息。长按可锁定或解锁 App 的麦克风，也可在设置中选择“锁定麦克风”。", "點一下月亮即可休息。按住可鎖定或解鎖 App 的麥克風，也可在設定中選擇「鎖定麥克風」。"))
                    .font(.callout)
            }
            if media.choices.enabled || media.damaged {
                Button(cabinText("Revoke listening permission", "待ち受けの許可を取り消す",
                 "撤销聆听权限", "撤銷聆聽權限"), role: .destructive) {
                    media.setWake(false)
                }.accessibilityIdentifier("voice.revokeWake")
            } else {
                Button(cabinText("Allow wake listening on this iPad", "このiPadで待ち受けを許可",
                 "允许此 iPad 在待机时聆听唤醒短语", "允許此 iPad 在待機時聆聽喚醒詞")) {
                    media.setWake(true)
                }
                .disabled(media.owner == nil || media.permissionWaiting || media.damaged)
                .accessibilityIdentifier("voice.allowWake")
            }
            LabeledContent(cabinText("Selected phrase", "選択中の言葉",
                 "所选短语", "所選詞語"), value: method)
            if let bus = media.bus { ListeningStatus(bus: bus) }
            if media.cleanupPending {
                Label(cabinText("The last call end is unconfirmed. Automatic listening is paused.",
                                "前回の通話の終了を確認できません。待ち受けを一時停止しました。",
                 "尚未确认上次通话结束。自动聆听已暂停。", "尚未確認上次通話結束。自動聆聽已暫停。"), systemImage: "exclamationmark.triangle")
            }
            if media.recognitionFailures >= 5 && media.choices.enabled {
                Button(cabinText("Retry listening", "待ち受けを再試行",
                 "重试聆听", "重試聆聽")) { media.setWake(true) }
            }
            if media.owner == nil { Text(cabinText("Pair Muse first.", "先にMuseを接続してください。",
                 "请先配对 Muse。", "請先配對 Muse。")) }
        } header: {
            Label(cabinText("Wake phrase", "呼びかけ",
                 "唤醒短语", "喚醒詞"), systemImage: "waveform")
        } footer: {
            Text(cabinText("Detection stays on this iPad. A match starts a conversation and sends speech or a confirmed request to Muse. Other people or recordings may trigger it. Listening pauses during settings, manual rest and when this app leaves the foreground.",
                           "検出はこのiPad内で行います。一致すると会話が始まり、音声または確定した依頼文がMuseへ送られます。他の人の声や録音でも反応することがあります。設定中・手動休止中・バックグラウンドでは待ち受けません。",
                 "检测仅在此 iPad 上进行。匹配后会开始对话，向 Muse 发送语音或已确认的请求。其他人的声音或录音也可能触发。在设置中、手动休息时或 App 离开前台后，聆听会暂停。", "偵測僅在此 iPad 上進行。符合時會開始對話，向 Muse 傳送語音或已確認的請求。其他人的聲音或錄音也可能觸發。在設定中、手動休息時或 App 離開前景後，聆聽會暫停。"))
        }
    }
    private func refreshLanguages() {
        speechOptions = AppleListener.authorized ? CabinLanguage.allCases.filter { AppleListener.onDevice(for: $0) != nil } : []
    }

    private var languageGuidance: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(cabinText("On-device recognition", "端末内での音声認識", "设备端语音识别", "裝置端語音辨識"))
                .font(.headline)
            if !AppleListener.authorized {
                Text(cabinText("Allow Speech Recognition to check supported languages.",
                               "音声認識を許可すると対応言語を確認できます。",
                               "允许语音识别后可查看支持的语言。", "允許語音辨識後可查看支援的語言。"))
            } else if speechOptions.isEmpty {
                Text(cabinText("No supported language is currently available. Tap to talk or use local practice.",
                               "現在利用できる言語がありません。タップか端末内の練習をご利用ください。",
                               "目前没有可用的语言。请轻点发起对话或在设备上练习。", "目前沒有可用的語言。請點一下開始對話或在裝置上練習。"))
            } else {
                Text(speechOptions.map(\.recognitionName).joined(separator: " · "))
                let language = CabinLanguage.current.recognitionLanguage(for: phrase.isEmpty ? nil : phrase)
                if !speechOptions.contains(language) {
                    Text(cabinText("Unavailable for this phrase", "この呼びかけでは利用できません",
                                   "此唤醒短语无法使用", "此喚醒詞無法使用") + " · " + language.recognitionName)
                        .foregroundStyle(.secondary)
                }
            }
            Text(cabinText("Practice and training accept a 1–20 character phrase with a Japanese kana reading of 4–12 beats. Room audio never switches to online recognition.",
                           "練習と学習は、1〜20文字の言葉と4〜12拍のかなの読み方を受け付けます。待ち受け音声をオンライン認識に切り替えることはありません。",
                           "练习和训练需要 1 至 20 个字符的短语，日语假名读音为 4 至 12 拍。待机语音不会切换到在线识别。",
                           "練習和訓練需要 1 至 20 個字元的詞語，日文假名讀音為 4 至 12 拍。待機語音不會切換到線上辨識。"))
        }.font(.callout)
    }

    private var methodSettings: some View {
        Section {
            languageGuidance
            Button(cabinText("Restore standard wake phrase", "標準の呼びかけに戻す",
                 "恢复标准唤醒短语", "恢復標準喚醒詞")) { media.chooseText(nil) }
            TextField(cabinText("Custom spoken phrase", "好きな呼びかけの言葉",
                 "自定唤醒短语", "自訂喚醒詞"), text: $phrase)
                .privacySensitive().autocorrectionDisabled()
            Button(cabinText("Use on-device text matching", "端末内の音声認識で言葉を照合",
                 "使用设备端文字匹配", "使用裝置端文字比對")) {
                media.chooseText(phrase)
            }.disabled(phrase.isEmpty || phrase.count > 20)
            NavigationLink {
                PracticeView(media: media)
            } label: {
                Label(cabinText("Practice only on this iPad", "このiPadだけで覚える",
                 "仅在此 iPad 上练习", "僅在此 iPad 上練習"), systemImage: "ipad")
            }
            NavigationLink {
                TrainerSettings(media: media)
            } label: {
                Label(cabinText("Train on an approved computer or VM", "承認したPCまたはVMで学習",
                 "在已批准的电脑或虚拟机上训练", "在已核准的電腦或虛擬機器上訓練"), systemImage: "desktopcomputer")
            }
            if let profile = media.choices.profile {
                LabeledContent(cabinText("Practiced phrase", "練習した言葉",
                 "练习过的短语", "練習過的詞語"), value: profile.label.phrase).privacySensitive()
                if media.choices.method != .practice {
                    Button(cabinText("Use this practiced phrase", "練習した呼びかけを使う",
                 "使用练习过的短语", "使用練習過的詞語")) {
                        media.edit { $0.method = .practice }
                    }
                }
                Picker(cabinText("Practice sensitivity", "端末内での検出感度",
                 "设备端检测灵敏度", "裝置端偵測靈敏度"), selection: $media.sensitivity) {
                    Text(cabinText("Low", "低",
                 "低", "低")).tag(WakeSensitivity.low)
                    Text(cabinText("Normal", "標準",
                 "标准", "標準")).tag(WakeSensitivity.normal)
                    Text(cabinText("High", "高",
                 "高", "高")).tag(WakeSensitivity.high)
                }
                Text(cabinText("High may trigger more often.", "「高」では誤反応が増えることがあります。",
                 "高灵敏度可能更容易误触发。", "高靈敏度可能更容易誤觸發。")).font(.footnote)
                if let bus = media.bus { PrivateTestControls(media: media, bus: bus) }
            }
            if media.choices.profile != nil || media.damaged {
                Button(cabinText("Delete private practice", "練習データを消去",
                 "删除个人练习", "刪除個人練習"), role: .destructive) { deleting = true }
            }
        } header: {
            Text(cabinText("Choose a method", "呼びかけ方法",
                 "选择方式", "選擇方式"))
        } footer: {
            Text(cabinText("Text matching requires on-device Speech Recognition. Private practice uses just the microphone. External learning requires a checked trainer and separate approvals. No wake phrase verifies the speaker’s identity.",
                           "言葉の照合には端末内の音声認識が必要です。端末内の練習にはマイクだけで十分です。外部学習には学習環境の確認と個別の承認が必要です。どの方法も本人確認には使えません。",
                 "文字匹配需要设备端语音识别。个人练习只需麦克风。外部训练需要已检查的训练设备和单独批准。唤醒短语无法验证说话人的身份。", "文字比對需要裝置端語音辨識。個人練習只需麥克風。外部訓練需要已檢查的訓練裝置和個別核准。喚醒詞無法驗證說話者的身分。"))
        }
        .disabled(media.owner == nil || media.permissionWaiting)
        .onDisappear { if media.testing { media.endTest(matched: false) } }
    }
    private var privacy: some View {
        Section {
            if media.damaged {
                Button(cabinText("Revoke hands-free answers", "音声で返事する許可を取り消す",
                                 "撤销语音回复邀请权限", "撤銷語音回覆邀請權限"), role: .destructive) {
                    media.revoke([.handsFree])
                }.accessibilityIdentifier("voice.revokeInvitationAnswers")
            } else {
                Toggle(cabinText("Allow hands-free answers", "お誘いに声で返事する",
                 "允许语音回复邀请", "允許語音回覆邀請"),
                       isOn: Binding(get: { media.choices.handsFree }, set: { on in media.edit { $0.handsFree = on } }))
                .disabled(media.owner == nil || (!media.choices.enabled && !media.choices.handsFree))
                .accessibilityIdentifier("voice.invitationAnswers")
            }
        } header: {
            Text(cabinText("Incoming invitations", "Museからのお誘い",
                 "收到的邀请", "收到的邀請"))
        } footer: {
            Text(cabinText("After the invitation, the microphone sends your answer to Muse. Each answer has 15 seconds, plus up to 6 seconds for a reply in progress. MusePad can ask twice more. Leave off for buttons only.",
                           "案内のあと、マイクでお返事をMuseに送ります。1回15秒で、返事の途中なら最長6秒延長します。聞き直しは2回までです。オフではボタンだけで応答できます。",
                 "邀请播放完毕后，麦克风会把回复发送给 Muse。每次有 15 秒，正在处理的回复最多可延长 6 秒。MusePad 最多可再询问两次。关闭后只能用按钮回复。", "邀請播放完畢後，麥克風會把回覆傳送給 Muse。每次有 15 秒，處理中的回覆最多可延長 6 秒。MusePad 最多可再詢問兩次。關閉後只能用按鈕回覆。"))
        }
    }
    private var output: some View {
        Section {
            LabeledContent(cabinText("MusePad volume", "MusePadの音量",
                 "MusePad 音量", "MusePad 音量"), value: "\(media.volume)%")
            Slider(value: Binding(get: { Double(media.volume) }, set: { media.applyGain(Int($0.rounded()), feedback: false) }),
                   in: 0...100, step: 1)
            .accessibilityLabel(cabinText("MusePad volume", "MusePadの音量",
                 "MusePad 音量", "MusePad 音量"))
            Toggle(cabinText("Allow Muse and shortcuts to adjust this volume", "Museとショートカットによる音量調整を許可",
                 "允许 Muse 和快捷操作调整此音量", "允許 Muse 和快捷操作調整此音量"),
                   isOn: Binding(get: { media.choices.allowVolume }, set: media.allowGain))
                .disabled(media.owner == nil)
            Toggle(cabinText("Request spoken replies to voice notes", "音声メモに音声での返信を希望",
                 "请求用语音回复语音留言", "要求以語音回覆語音留言"),
                   isOn: Binding(get: { media.choices.spokenNotes }, set: { on in media.edit { $0.spokenNotes = on } }))
                .disabled(media.owner == nil)
            Toggle(cabinText("Use synthetic iPad speech if reply audio is missing", "音声がない場合にiPadの合成音声で読み上げる",
                 "没有回复音频时使用 iPad 合成语音", "沒有回覆音訊時使用 iPad 合成語音"),
                   isOn: Binding(get: { media.choices.syntheticBackup }, set: { on in media.edit { $0.syntheticBackup = on } }))
                .disabled(!media.choices.spokenNotes || media.owner == nil)
        } header: {
            Text(cabinText("Audio output", "音声出力",
                 "音频输出", "音訊輸出"))
        } footer: {
            Text(cabinText("System volume remains under your control. Voice notes and conversations go to the paired service. Deleting data on this iPad cannot erase remote copies.",
                           "システム音量は変わりません。音声メモと会話は接続先のサービスに届きます。このiPadで削除しても、送信先のデータは消去されません。",
                 "系统音量仍由你控制。语音留言和对话会发送到已配对的服务。删除此 iPad 上的数据无法清除远程副本。", "系統音量仍由你控制。語音留言和對話會傳送至已配對的服務。刪除此 iPad 上的資料無法清除遠端副本。"))
        }
    }
}

private struct PrivateTestControls: View {
    @ObservedObject var media: MuseMedia
    @ObservedObject var bus: RoomBus

    var body: some View {
        let restriction = media.privateTestRestriction
        Button(media.testing ? cabinText("Stop private test", "テストを停止",
                                         "停止个人测试", "停止個人測試") :
               cabinText("Test privately for 15 seconds", "15秒間、端末内でテスト",
                         "在设备上测试 15 秒", "在裝置上測試 15 秒")) {
            if media.testing { media.endTest(matched: false) } else { media.tryOffline() }
        }.disabled(restriction != nil)
        if let restriction {
            Text(restriction.message()).font(.callout).fixedSize(horizontal: false, vertical: true)
        } else if !media.practiceHint.isEmpty {
            Text(media.practiceHint).font(.callout)
        }
    }
}

private struct ListeningStatus: View {
    @ObservedObject var bus: RoomBus
    var body: some View {
        LabeledContent(cabinText("Current status", "現在の状態",
                 "当前状态", "目前狀態"),
                       value: bus.media.wakeListening ? cabinText("Listening", "待ち受け中",
                 "正在聆听", "正在聆聽") :
                        cabinText("Wake listening paused", "待ち受け停止中",
                 "待机聆听已暂停", "待機聆聽已暫停"))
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
                Button(cabinText("Cancel and erase these examples", "中止して今回の記録を消去",
                 "取消并清除这些样本", "取消並清除這些樣本"), role: .cancel) {
                    media.cancelPractice()
                }
            } else {
                Section {
                    Text(cabinText("Choose a distinctive phrase of 4–12 Japanese beats. Use a display label of up to 20 characters and write the reading in kana.",
                                   "聞き分けやすい4〜12拍の言葉を選んでください。表示名は20文字まで、読みはかなで入力します。",
                 "请选择读音为 4 至 12 拍、易于区分的日语短语。显示名称最多可用 20 个字符，请用假名填写读音。", "請選擇讀音為 4 至 12 拍、容易區分的日文詞語。顯示名稱最多可用 20 個字元，請用假名填寫讀音。"))
                    TextField(cabinText("Display label", "表示名",
                 "显示名称", "顯示名稱"), text: $phrase).autocorrectionDisabled()
                    TextField(cabinText("Reading in kana", "読み（かな）",
                 "假名读音", "假名讀音"), text: $reading).autocorrectionDisabled()
                    if (!reading.isEmpty || !phrase.isEmpty) && label == nil {
                        Text(cabinText("Check the label and kana. Small vowels and small ya, yu and yo do not add a beat.",
                                       "表示名と読みを確認してください。小さい母音や「ゃゅょ」は拍数に含めません。",
                 "请检查名称和假名。小写元音及小写的「ゃ」「ゅ」「ょ」不另计一拍。", "請檢查名稱和假名。小寫母音及小寫的「ゃ」「ゅ」「ょ」不另計一拍。"))
                        .font(.footnote).foregroundStyle(.secondary)
                    }
                }.privacySensitive()
                Section {
                    Text(cabinText("Practice 5 times nearby and 5 times at your usual distance. Add 5 ordinary phrases, then try 7 fresh checks. No internet or language model is needed.",
                                   "近くで5回、普段の距離で5回、そのほかの言葉を5回練習し、新しい発話で7回確認します。通信や言語モデルは不要です。",
                 "近距离和常用距离各练习 5 次，再说 5 句日常用语，最后进行 7 次新测试。无需互联网或语言模型。", "近距離和常用距離各練習 5 次，再說 5 句日常用語，最後進行 7 次新測試。無需網際網路或語言模型。"))
                    Text(cabinText("Only this iPad uses the microphone during practice. It stores a protected sound description after you choose Use. Raw audio is discarded. You can delete the description in Settings.",
                                   "練習中のマイク音声はこのiPadだけで処理します。「使う」を選ぶと保護された音の特徴だけが残り、録音は破棄されます。特徴は設定で削除できます。",
                 "练习时只有此 iPad 使用麦克风。选择“使用”后，设备会保存受保护的声音特征，并丢弃原始录音。你可以在设置中删除声音特征。", "練習時只有此 iPad 使用麥克風。選擇「使用」後，裝置會儲存受保護的聲音特徵，並捨棄原始錄音。你可以在設定中刪除聲音特徵。"))
                    Text(cabinText("Short words, distance, another microphone or TV audio can cause errors. This is not identity verification. After activation, a match can start a connected conversation that sends audio to Muse.",
                                   "短い言葉・距離・別のマイク・テレビの音で誤反応することがあります。本人確認には使えません。有効にした後、一致すると接続中のMuseへ会話の音声を送ります。",
                 "短词、距离、麦克风变化或电视声音可能导致误判。此功能无法验证身份。启用后，匹配可能会开始在线对话并向 Muse 发送音频。", "短詞、距離、麥克風變化或電視聲音可能導致誤判。此功能無法驗證身分。啟用後，符合時可能會開始線上對話並向 Muse 傳送音訊。"))
                    Button(cabinText("Agree and begin private practice", "同意して端末内の練習を開始",
                 "同意并开始个人练习", "同意並開始個人練習")) {
                        if let label { media.startPractice(label) }
                    }.disabled(label == nil || media.permissionWaiting || !media.canPractice)
                    if !media.canPractice {
                        Text(cabinText("Check microphone lock and presence settings.",
                                       "マイクのロックと必要な端末の接続を確認してください。",
                 "请检查麦克风锁定和在场设置。", "請檢查麥克風鎖定和在場設定。"))
                    }
                    if !media.practiceHint.isEmpty { Text(media.practiceHint) }
                    if let warning = media.warning { Text(warning) }
                }
            }
        }
        .navigationTitle(cabinText("Private practice", "このiPadだけで覚える",
                 "个人练习", "個人練習"))
        .onDisappear {
            media.cancelPractice()
            media.leaveVoiceSettings()
        }
    }

    private func guide(_ session: LocalPractice) -> some View {
        let stage = session.stage
        let far = stage == .far || stage == .checkFar
        let index = session.position + 1
        return Section {
            Text(stage.isTrial ? cabinText("Silent check", "静かなテスト",
                 "静音测试", "靜音測試") : cabinText("Practice", "練習",
                 "练习", "練習"))
                .font(.title3.bold())
            if stage.isPositive {
                Text(far ? cabinText("Move to your usual distance", "普段の距離へ移動してください",
                 "移到常用距离", "移到常用距離")
                         : cabinText("Stay near the iPad", "iPadの近くで話してください",
                 "请靠近 iPad", "請靠近 iPad"))
                Text(session.label.phrase).font(.title.bold()).privacySensitive()
                Text(session.label.reading).foregroundStyle(.secondary).privacySensitive()
            } else {
                Text(cabinText("Say a different everyday phrase without your wake phrase.",
                               "呼びかけの言葉を含まない日常のひと言を、毎回変えて話してください。",
                 "请另说一句不含唤醒短语的日常用语。", "請另說一句不含喚醒詞的日常用語。"))
                if index == 1 { Text(cabinText("Choose one that sounds similar.", "今回は似た音の言葉にしてください。",
                 "请选择发音相似的词语。", "請選擇發音相似的詞語。")) }
            }
            ProgressView(value: Double(session.position), total: Double(stage.count))
            Text(cabinText("Example \(index) of \(stage.count)", "\(stage.count)回中 \(index)回目",
                 "第 \(index) 个样本，共 \(stage.count) 个", "第 \(index) 個樣本，共 \(stage.count) 個")).monospacedDigit()
            if media.practicing {
                Label(cabinText("Microphone on · private", "録音中・端末内のみ",
                 "麦克风已开启 · 仅限此设备", "麥克風已開啟 · 僅限此裝置"), systemImage: "mic.fill")
            } else {
                Button(cabinText("Record this example", "今回のひと言を録音",
                 "录制此样本", "錄製此樣本")) { media.nextExample() }
            }
        } footer: {
            Text(cabinText("Wait for Speak now. Pause after the phrase. No calls, replies, shortcuts or uploads. Stops after 90 seconds without a usable recording.",
                           "「話してください」の表示を待ち、言葉のあとで少し間を空けます。通話・応答・ショートカット・送信は行いません。90秒間録音できないと終了します。",
                 "等待“现在请说话”的提示，说完短语后请停顿。不会发起通话、回复、执行快捷操作或上传。90 秒内没有可用录音时会停止。", "等候「現在請說話」的提示，說完詞語後請停頓。不會發起通話、回覆、執行快捷操作或上傳。90 秒內沒有可用錄音時會停止。"))
        }
    }
    private func result(_ session: LocalPractice) -> some View {
        Section {
            let score = session.score
            Text(score.passes ? cabinText("Check passed", "確認に合格",
                 "测试通过", "測試通過") : cabinText("Try the check again", "再確認してください",
                 "重新测试", "重新測試"))
                .font(.headline)
            Text(cabinText("Nearby \(score.near)/2 · Usual distance \(score.far)/2 · False matches \(score.falseAlarms)/3",
                           "近く \(score.near)/2・普段の距離 \(score.far)/2・誤反応 \(score.falseAlarms)/3",
                 "近距离 \(score.near)/2 · 常用距离 \(score.far)/2 · 误匹配 \(score.falseAlarms)/3", "近距離 \(score.near)/2 · 常用距離 \(score.far)/2 · 誤判 \(score.falseAlarms)/3"))
            if score.passes {
                Button(cabinText("Use this wake phrase", "この呼びかけを使う",
                 "使用此唤醒短语", "使用此喚醒詞")) {
                    media.usePractice()
                    if media.practice == nil { dismiss() }
                }
            } else {
                Button(cabinText("Repeat the seven checks", "7回のテストをやり直す",
                 "重新进行七次测试", "重新進行七次測試")) {
                    media.practice?.retryCheck()
                    media.practiceDeadline = media.now + 90
                    media.practiceHint = ""
                }
            }
        } footer: {
            Text(cabinText("Only Use changes the detector. Wake listening needs separate permission.",
                           "「使う」を選ぶまでは検出方法は変わりません。待ち受けには別に許可が必要です。",
                 "只有点按“使用”才会更改检测器。待机聆听需要单独授权。", "只有點選「使用」才會更改偵測器。待機聆聽需要另行授權。"))
        }
    }
}
#endif
