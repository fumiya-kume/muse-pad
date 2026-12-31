#if os(iOS)
import SwiftUI

struct TalkPane: View {
    var showSettings = false
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    var body: some View {
        VStack(alignment: .leading, spacing: bus.media.inCall ? 6 : 12) {
            HStack(spacing: 10) {
                if room.local && room.tour == .sample {
                    Label(cabinText("Sample chat", "サンプル会話", "示例对话", "範例對話"), systemImage: "sparkles")
                        .font(.headline).foregroundStyle(CabinPaint.honey)
                        .lineLimit(1).minimumScaleFactor(0.65)
                } else {
                    Text(room.local ? cabinText("Conversation", "会話", "对话", "對話") : bus.link.name)
                        .font(.title2.bold()).lineLimit(1)
                }
                Spacer()
                if bus.media.inCall {
                    Label(bus.media.video ? cabinText("Video", "映像通話", "视频", "視訊") : cabinText("Voice", "音声通話", "语音", "語音"),
                          systemImage: bus.media.video ? "video.fill" : "phone.fill")
                        .font(.subheadline.bold())
                        .lineLimit(1)
                        .dynamicTypeSize(...DynamicTypeSize.xLarge)
                        .foregroundStyle(CabinPaint.honey)
                        .layoutPriority(1)
                        .accessibilityIdentifier("chat.method")
                }
                if bus.media.inCall, bus.switchChat != nil {
                    Button { room.present(.nextChat) } label: {
                        Image(systemName: "bubble.left.and.bubble.right")
                    }
                    .buttonStyle(CabinOrb(size: 44))
                    .accessibilityLabel(cabinText("Next chat", "次のチャット", "下次对话", "下次對話"))
                }
                if !room.rightOccupied {
                    if room.local && room.tour == .sample {
                        let source = room.sampleBackWidget
                        RoomPanelActions(showSettings: showSettings, closeID: "chat.close",
                                         backToWidgets: source != nil, close: room.sampleExitAction(backTo: source))
                    } else {
                        RoomPanelActions(showSettings: showSettings, closeID: "chat.close") {
                            room.move(to: .center)
                        }
                    }
                }
            }
            if bus.link.awaitingCallEnd, bus.media.inCall {
                Label(cabinText("Call end pending · Listening paused", "終話確認中・待受停止", "正在确认通话是否结束 · 暂停聆听", "正在確認通話是否結束 · 暫停聆聽"),
                      systemImage: "phone.down.fill")
                    .font(.callout.bold()).foregroundStyle(CabinPaint.honey)
                    .accessibilityIdentifier("chat.pendingEnd")
            }
            if room.local {
                if room.tour == .sample { SampleDialogue() }
                else { localIntro }
            } else if let invitation = bus.media.invitation {
                InviteCard(topic: invitation)
            } else {
                Transcript()
                if bus.media.inCall { ConversationControls() }
                else if bus.link.chatStorage != .ready {
                    Text(cabinText("Check Chat destination in Settings before sending or calling.",
                                   "送信や通話の前に、設定で会話の保存先を確認してください。", "发送消息或通话前，请在设置中检查对话目标。", "傳送訊息或通話前，請在設定中檢查對話目標。"))
                        .font(.callout)
                } else if let destination = room.draftDestination {
                    TextTurn(destination: destination).id(destination)
                } else if !bus.chatAllowed {
                    ScrollView {
                        Text(bus.chatPhoneHelp())
                            .font(.callout)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("chat.phoneHelp")
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
        }
        .padding(.vertical, bus.media.inCall ? 10 : 20).padding(.horizontal, bus.media.inCall ? 16 : 24)
        .foregroundStyle(.white)
    }

    private var localIntro: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.system(size: 38, weight: .light)).foregroundStyle(CabinPaint.honey)
                Text(cabinText("Your latest conversation will appear here.",
                               "直近の会話をここに表示します。", "最近的对话会显示在这里。", "最近的對話會顯示在這裡。")).font(.title2.bold())
                Text(cabinText("Pair your Muse to talk, or explore a short example without a microphone.",
                               "Museを接続して話すか、マイクを使わずに短いサンプルを試せます。", "配对 Muse 即可交谈，或先试试无需麦克风的简短示例。", "配對 Muse 即可交談，或先試試不用麥克風的簡短範例。"))
                    .font(.body).foregroundStyle(.white.opacity(0.86))
                Button(action: room.sampleButtonAction) {
                    Text(cabinText("Try a sample", "サンプルを試す", "试用示例", "試用範例"))
                }.buttonStyle(CabinPill()).accessibilityIdentifier("chat.sample")
                Button { room.present(.setup) } label: {
                    Text(cabinText("Pair Muse", "Museと接続", "配对 Muse", "配對 Muse"))
                }.buttonStyle(CabinPill(primary: false))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }.scrollBounceBehavior(.basedOnSize)
    }
}

struct ConversationControls: View {
    @EnvironmentObject var bus: RoomBus

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: bus.media.capturing ? "mic.fill" : "mic.slash")
                .font(.system(size: 20, weight: .semibold))
                .accessibilityLabel(bus.media.capturing ? cabinText("Microphone on", "マイク使用中", "麦克风已开启", "麥克風已開啟") :
                                         cabinText("Microphone off", "マイク停止中", "麦克风已关闭", "麥克風已關閉"))
            VStack(alignment: .leading, spacing: 6) {
                Text(bus.media.phase.title).font(.headline).lineLimit(2).minimumScaleFactor(0.62)
                if bus.media.capturing {
                    ProgressView(value: min(1, max(0, bus.media.level)))
                        .accessibilityLabel(cabinText("Microphone level", "マイクレベル", "麦克风音量", "麥克風音量"))
                }
            }
            Spacer(minLength: 0)
            if let left = bus.media.countdown {
                Text("\(left)").font(.title2.monospacedDigit()).foregroundStyle(CabinPaint.honey)
            }
            Button(action: bus.endCall) {
                Image(systemName: "phone.down.fill").font(.system(size: 22, weight: .semibold))
            }
            .buttonStyle(CabinPill(warning: true))
            .fixedSize()
            .layoutPriority(2)
            .accessibilityLabel(cabinText("End conversation", "会話を終了", "结束对话", "結束對話"))
            .accessibilityIdentifier("chat.end")
            .keyboardShortcut(.cancelAction)
        }
    }
}

private struct SampleDialogue: View {
    @EnvironmentObject var room: RoomController
    private var samples: [(String, String)] {[
        (cabinText("What can I pack for the beach?", "海へ行くときの持ち物は？", "去海边可以带些什么？", "去海邊可以帶些什麼？"),
         cabinText("A towel, a hat and a bottle of water. Leave a little room for a book, too.",
                   "タオル、帽子、水筒がおすすめ。本を一冊入れる余裕も残してね。", "带条毛巾、一顶帽子和一瓶水。别忘了留点地方放本书。", "帶條毛巾、一頂帽子和一瓶水。別忘了留點空間放本書。")),
        (cabinText("Give me a moment to unwind.", "ちょっとひと休みしたいな。", "我想放松一下。", "我想放鬆一下。"),
         cabinText("Let your shoulders drop. Find the furthest boat on the horizon and take three slow breaths.",
                   "肩の力を抜いてみて。水平線のいちばん遠くにいる船を見つけて、ゆっくり3回深呼吸しましょう。", "放松双肩，看看海平线上最远的那艘船，慢慢深呼吸三次。", "放鬆雙肩，看看海平線上最遠的那艘船，慢慢深呼吸三次。"))
    ]}
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                Label(cabinText("Offline · microphone off", "オフライン・マイク不使用", "离线 · 麦克风已关闭", "離線 · 麥克風已關閉"), systemImage: "mic.slash")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.8))
                    .accessibilityIdentifier("sample.offline")
                if let index = room.sampleAnswer, samples.indices.contains(index) {
                    Text(samples[index].0).font(.body)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .accessibilityIdentifier("sample.prompt")
                    Text(samples[index].1).font(.title2.weight(.medium)).lineSpacing(4)
                        .accessibilityIdentifier("sample.answer")
                    Button(cabinText("Try another", "ほかの例を見る", "换一个", "換一個"), action: room.sampleChoiceAction(nil))
                        .buttonStyle(CabinPill(primary: false))
                        .accessibilityIdentifier("sample.again")
                } else {
                    Text(cabinText("Pick a question to see a sample reply.", "質問を選んで応答例を見てみましょう。", "选择一个问题，看看示例回答。", "選擇一個問題，看看範例回答。"))
                        .font(.title3.weight(.medium))
                    ForEach(samples.indices, id: \.self) { index in
                        Button(action: room.sampleChoiceAction(index)) {
                            HStack {
                                Text(samples[index].0).font(.body.weight(.medium))
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                Image(systemName: "arrow.up.right").accessibilityHidden(true)
                            }
                            .padding(15)
                            .background(.white.opacity(0.13), in: RoundedRectangle(cornerRadius: 17))
                        }
                        .buttonStyle(.plain).accessibilityIdentifier("sample.choice.\(index)")
                        .accessibilityLabel(samples[index].0)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(room.sampleAnswer)
        .scrollBounceBehavior(.basedOnSize)
        Button(cabinText("Finish tour", "体験を終える", "结束导览", "結束導覽"), action: room.sampleExitAction())
            .buttonStyle(CabinPill()).accessibilityIdentifier("sample.finish")
    }
}

private struct InviteCard: View {
    @EnvironmentObject var bus: RoomBus
    let topic: String
    var body: some View {
        // Bind both buttons to this invitation before SwiftUI delivers a tap.
        let answer = bus.answer
        let presentation = bus.media.invitationPresentation
        ScrollView {
            VStack(spacing: 14) {
                if bus.link.vaultAccess == .ready, let url = bus.link.avatar, let image = UIImage(contentsOfFile: url.path) {
                    Image(uiImage: image).resizable().scaledToFit()
                        .frame(maxWidth: 180, maxHeight: 154)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 58)).foregroundStyle(CabinPaint.cream)
                        .accessibilityHidden(true)
                }
                Text(topic).font(.title2.bold()).multilineTextAlignment(.center)
                    .accessibilityIdentifier("invitation.topic")
                if let detail = bus.media.invitationDetail {
                    if presentation == .clarify {
                        Label(detail, systemImage: "questionmark.bubble.fill")
                            .font(.headline).foregroundStyle(.black)
                            .padding(14)
                            .background(.yellow, in: RoundedRectangle(cornerRadius: 15))
                            .accessibilityIdentifier("invitation.clarify")
                    } else {
                        Text(detail).font(.headline).multilineTextAlignment(.center)
                    }
                }
            }.frame(maxWidth: .infinity)
        }
        if presentation == .connecting {
            ProgressView().tint(.white).frame(maxWidth: .infinity, minHeight: 49)
                .accessibilityLabel(cabinText("Connecting", "接続中", "连接中", "連線中"))
        } else {
            RoomActionPair {
                Button(cabinText("Decline", "辞退", "拒绝", "拒絕")) { answer?(false) }
                    .buttonStyle(CabinPill(warning: true))
                    .accessibilityIdentifier("invitation.decline")
                Button(cabinText("Answer", "応答", "接听", "接聽")) { answer?(true) }
                    .font(.headline).padding(.horizontal, 20).frame(minHeight: 49)
                    .foregroundStyle(.white).background(Color(red: 0.01, green: 0.47, blue: 0.31), in: Capsule())
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("invitation.answer")
            }
        }
    }
}

struct TranscriptPosition {
    private(set) var following = true
    private(set) var dragging = false
    private var height: CGFloat = 0
    private var bottom: CGFloat?
    private var viewport: CGSize?
    private var document: CGRect?
    private var deferredFollow = false

    var shouldScroll: Bool { following && !dragging }

    @discardableResult mutating func drag(_ value: Bool) -> Bool {
        dragging = value
        guard !value else { return false }
        defer { deferredFollow = false }
        return deferredFollow && shouldScroll
    }

    mutating func latest() {
        following = true
        dragging = false
        deferredFollow = false
        // The button disappears and the viewport grows. Measure this jump
        // afresh instead of comparing its first frame with the reading offset.
        document = nil
        bottom = nil
    }

    mutating func resize(_ visible: CGFloat) {
        height = visible
        reconcile(earlier: false)
    }

    /// A scroll in an unchanged document. An indirect device or deceleration
    /// may move the viewport without a simultaneous DragGesture.
    mutating func move(to edge: CGFloat, towardEarlier: Bool? = nil) {
        let earlier = towardEarlier ?? (bottom.map { edge > $0 } ?? dragging)
        bottom = edge
        reconcile(earlier: earlier)
    }

    /// Return true only when a layout change calls for a new bottom anchor.
    /// Measure both edges together. An arriving caption extends the document,
    /// whereas scrolling back shifts the existing document toward the bottom.
    @discardableResult mutating func measure(_ frame: CGRect, in size: CGSize) -> Bool {
        guard size.height > 0, size.width > 0, frame.height > 0, frame.width > 0,
              size.height.isFinite, size.width.isFinite, frame.width.isFinite,
              frame.minY.isFinite, frame.maxY.isFinite else { return false }
        // Elastic overscroll does not change the line being read. Retain only
        // the offset within the document, including when all text fits.
        var content = frame
        content.origin.y = min(0, max(frame.minY, size.height - frame.height))
        let resized = viewport != size
        let reflow = document?.size != content.size
        if resized {
            // Compare the new viewport with its own bottom, never a stale one.
            bottom = content.maxY
            resize(size.height)
        } else if reflow {
            // An append and an indirect scroll can arrive in one layout pass.
            // Appending alone cannot move the first line down.
            let earlier = document.map { content.width == $0.width && content.minY > $0.minY } ?? false
            move(to: content.maxY, towardEarlier: earlier)
        } else {
            move(to: content.maxY)
        }
        viewport = size
        document = content
        guard following, content.maxY > height + 1, resized || reflow else { return false }
        if dragging { deferredFollow = true }
        return shouldScroll
    }

    private mutating func reconcile(earlier: Bool) {
        guard let bottom, height > 0 else { return }
        if bottom <= height + 1 {
            following = true
            deferredFollow = false
        } else if earlier {
            following = false
            deferredFollow = false
        }
    }
}

private struct Transcript: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    @State private var position = TranscriptPosition()
    @GestureState private var readingGesture = false
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    if bus.lines.isEmpty {
                        Text(cabinText("Tap to start talking.", "タップして会話を始めましょう。", "轻点开始交谈。", "點一下開始交談。"))
                            .font(.title3).foregroundStyle(.white.opacity(0.82))
                    }
                    ForEach(bus.lines) { line in
                        let owner = line.speaker == .owner
                        let latest = line.id == bus.lines.last(where: { $0.speaker == .muse })?.id
                        Text(line.text)
                            .font(latest ? .title3.weight(.medium) : .body)
                            .lineSpacing(3)
                            .foregroundStyle(.white.opacity(owner ? 0.82 : 1))
                            .multilineTextAlignment(owner ? .trailing : .leading)
                            .frame(maxWidth: .infinity, alignment: owner ? .trailing : .leading)
                            .accessibilityLabel((owner ? cabinText("You", "あなた", "你", "你") : bus.link.name) + " " + line.text)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(GeometryReader { document in
                    Color.clear.preference(key: TranscriptPreference.self, value: TranscriptMeasurement(
                        document: document.frame(in: .named("transcript"))))
                })
            }
            .coordinateSpace(name: "transcript")
            .background(GeometryReader { viewport in
                Color.clear.preference(key: TranscriptPreference.self,
                                       value: TranscriptMeasurement(viewport: viewport.size))
            })
            .onPreferenceChange(TranscriptPreference.self) { measurement in
                guard let frame = measurement.document, let size = measurement.viewport else { return }
                if position.measure(frame, in: size) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 8).updating($readingGesture) { _, active, _ in
                active = true
            })
            .onChange(of: readingGesture) { _, active in
                if position.drag(active) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .simultaneousGesture(TapGesture().onEnded { if !room.rightOccupied { room.tapMuse() } })
            .onAppear {
                if position.shouldScroll { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            if !position.following {
                Button {
                    position.latest()
                    proxy.scrollTo("bottom", anchor: .bottom)
                } label: {
                    Label(cabinText("Latest", "最新へ", "最新", "最新"), systemImage: "arrow.down.circle.fill")
                        .font(.headline).foregroundStyle(CabinPaint.pine)
                        .padding(.horizontal, 18).frame(minHeight: 44)
                        .background(CabinPaint.cream, in: Capsule())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("chat.latest")
            }
        }
    }
}

private struct TranscriptMeasurement: Equatable {
    var viewport: CGSize? = nil
    var document: CGRect? = nil
}

private struct TranscriptPreference: PreferenceKey {
    static var defaultValue: TranscriptMeasurement { TranscriptMeasurement() }
    static func reduce(value: inout TranscriptMeasurement, nextValue: () -> TranscriptMeasurement) {
        let next = nextValue()
        if let size = next.viewport { value.viewport = size }
        if let frame = next.document { value.document = frame }
    }
}

enum ConversationInput: Equatable {
    case idle, editing, recording

    init(focused: Bool, recording: Bool) {
        self = recording ? .recording : (focused ? .editing : .idle)
    }
}

private struct TextTurn: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    let destination: DraftDestination
    @State private var editor = UUID()
    @State private var waiting = false
    @FocusState private var focus: Bool
    private var draft: String { room.draft(for: destination)?.text ?? "" }

    var body: some View {
        let input = ConversationInput(focused: focus, recording: bus.media.noteRecording)
        HStack(spacing: 10) {
            if input == .idle {
                Button(action: room.tapMuse) { Image(systemName: "mic.fill") }
                    .buttonStyle(CabinOrb(size: 44))
                    .accessibilityLabel(cabinText("Talk", "話しかける", "交谈", "交談"))
            }
            // Preserve the same controls across permission and recording.
            // An in-flight focus change must never hide Discard or Send.
            if let note = bus.voiceNote, input != .editing { note() }
            if input != .recording { textInput }
        }
        .onChange(of: focus, initial: true) { _, active in
            if active && bus.media.noteRecording { focus = false }
            room.editorChanged(editor, destination: destination, active: active && !bus.media.noteRecording)
        }
        .onChange(of: bus.media.noteRecording) { _, active in
            if active { focus = false }
        }
        .onDisappear { room.editorChanged(editor, destination: destination, active: false) }
    }

    @ViewBuilder private var textInput: some View {
        if focus {
            Button { focus = false } label: { Image(systemName: "keyboard.chevron.compact.down") }
                .buttonStyle(CabinOrb(size: 44))
                .accessibilityLabel(cabinText("Finish editing", "入力を終了", "完成编辑", "完成編輯"))
                .keyboardShortcut(.cancelAction)
        }
        TextField(cabinText("Message", "メッセージ", "消息", "訊息"), text: Binding(
            get: { draft },
            set: { if !bus.media.noteRecording { room.editDraft($0, for: destination) } }
        ), axis: .vertical)
            .lineLimit(1...3).padding(.horizontal, 13).frame(minHeight: 44)
            .background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 17))
            .focused($focus)
            .accessibilityIdentifier("chat.input")
        Button(action: send) {
            Image(systemName: "arrow.up.circle.fill").font(.title).frame(width: 44, height: 44)
        }
        .disabled(waiting || !bus.chatAllowed || bus.link.chatCreating || bus.media.noteRecording ||
                  bus.link.sending || bus.link.status != .ready ||
                  draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .accessibilityLabel(cabinText("Send", "送信", "发送", "傳送"))
        .accessibilityIdentifier("chat.send")
    }

    private func send() {
        guard !waiting, !bus.media.noteRecording, let permission = try? bus.chatPermission(),
              let send = bus.sendText, let message = room.draft(for: destination) else { return }
        waiting = true
        focus = false
        Task {
            defer { waiting = false }
            do {
                guard permission(), room.draft(for: destination) == message, room.foreground,
                      !bus.phoneBusy, !bus.media.noteRecording, !bus.link.sending,
                      bus.link.status == .ready else { return }
                try await send(message.text)
                room.sentDraft(message, for: destination)
            } catch {
                guard room.draftDestination == destination else { return }
                room.show(cabinText("Couldn’t confirm delivery. Check the conversation before retrying.",
                                    "送信を確認できません。再送する前に会話を確認してください。", "无法确认是否送达。请先查看对话再重试。", "無法確認是否送達。請先查看對話再重試。"))
            }
        }
    }
}

extension RoomPhase {
    var title: String {
        switch self {
        case .connect: return cabinText("Connecting", "接続中", "连接中", "連線中")
        case .listen: return cabinText("Listening", "聞いています", "正在聆听", "正在聆聽")
        case .think: return cabinText("Thinking", "考えています", "正在思考", "正在思考")
        case .speak: return cabinText("Speaking", "話しています", "正在说话", "正在說話")
        case .wait: return cabinText("Waiting", "待機中", "正在等待", "正在等待")
        case .incoming: return cabinText("Incoming", "着信", "来电", "來電")
        case .music: return cabinText("Playing", "再生中", "正在播放", "正在播放")
        case .sleep: return cabinText("Resting", "休止中", "休息中", "休息中")
        case .idle: return cabinText("Ready", "待機中", "准备就绪", "準備就緒")
        }
    }
}
#endif
