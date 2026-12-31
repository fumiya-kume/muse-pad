#if os(iOS)
import SwiftUI

/// Keep the position controls, header and short cards available for deck
/// swipes. A vertical drag beginning in a longer document belongs to it.
struct CardScrollRegion: PreferenceKey {
    static let space = "room.deck"
    static let defaultValue = CGRect.null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = value.union(nextValue())
    }
}

struct CardScrollRegionReader: View {
    var body: some View {
        GeometryReader { box in
            Color.clear.preference(key: CardScrollRegion.self, value: box.frame(in: .named(CardScrollRegion.space)))
        }
    }
}

struct CardIndicator: Equatable, Identifiable {
    let id: String
    let selected: Bool
    let full: Bool

    @MainActor static func entries(_ room: RoomController) -> [Self] {
        let cards = room.nextCards
        guard cards.count > 1 else { return [] }
        return cards.map { CardIndicator(id: $0, selected: room.chosen == $0, full: room.fullCard($0)) }
    }

    static func position(_ dots: [Self], in language: CabinLanguage = .current) -> String {
        guard let index = dots.firstIndex(where: \.selected) else { return "" }
        let size = dots[index].full ? language.select("Tall", "縦長", "高卡片", "高卡片")
                                    : language.select("Short", "標準", "矮卡片", "矮卡片")
        let page = index + 1
        return language.select("\(page) of \(dots.count), \(size)", "\(dots.count)枚中\(page)枚目、\(size)",
                               "第 \(page) 个，共 \(dots.count) 个，\(size)", "第 \(page) 個，共 \(dots.count) 個，\(size)")
    }

    var height: CGFloat { full ? 11 : 5 }
}

private struct CardScrollView<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var document: CGFloat = 0
    @State private var viewport: CGFloat = 0

    var body: some View {
        ScrollView {
            content().onGeometryChange(for: CGFloat.self) { $0.size.height } action: { document = $0 }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
        .background { if document > viewport + 1 { CardScrollRegionReader() } }
    }
}

struct WidgetPane: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    @Environment(\.dynamicTypeSize) private var typography
    var item: String?
    var showSettings = false
    var key: String { item ?? room.chosen }
    private var title: String {
        switch key {
        case NativeCard.memo: return cabinText("Memo", "メモ", "备忘", "備忘")
        case NativeCard.timer: return cabinText("Timer", "タイマー", "计时器", "計時器")
        case NativeCard.player: return cabinText("Music", "ミュージック", "音乐", "音樂")
        case NativeCard.today: return cabinText("Today", "今日", "今天", "今天")
        default: return bus.widgets.first { $0.id == key }?.name ?? cabinText("Widget", "ウィジェット", "小组件", "小工具")
        }
    }

    var body: some View {
        let dots = item == nil ? CardIndicator.entries(room) : []
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Text(title).font(.title2.bold()).lineLimit(1).minimumScaleFactor(0.65)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("widgets.title")
                    .accessibilityValue(CardIndicator.position(dots))
                if room.tour == .widgets {
                    if typography.isAccessibilitySize {
                        Image(systemName: "sparkles").font(.system(size: 20, weight: .medium))
                            .foregroundStyle(CabinPaint.honey)
                            .accessibilityLabel(cabinText("Tour", "体験中", "导览", "導覽"))
                    } else {
                        Text(cabinText("Tour", "体験中", "导览", "導覽")).font(.subheadline.bold()).foregroundStyle(CabinPaint.honey)
                    }
                }
                Spacer(minLength: 1)
                RoomPanelActions(showSettings: showSettings, closeID: "widgets.close",
                                 close: room.closeAction(for: key))
            }
            HStack(spacing: 9) {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .id(key)
                if !dots.isEmpty { pageControls(dots) }
            }
            if item == nil { WidgetQuickActions(key: key) }
        }
        .padding(.vertical, 16)
        .padding(.horizontal, 21)
        .foregroundStyle(.white)
    }

    @ViewBuilder private var content: some View {
        switch key {
        case NativeCard.today: TodayCard(date: room.now)
        case NativeCard.timer: TimerFace()
        case NativeCard.memo: MemoFace()
        case NativeCard.player:
            if let player = bus.player { player() }
        default:
            if let panel = bus.widget { panel(key) }
        }
    }

    private func pageControls(_ dots: [CardIndicator]) -> some View {
        let shown = RoomCardPosition(room)
        let ideal = dots.reduce(CGFloat(0)) { $0 + $1.height + 5 }
        return VStack(spacing: 0) {
            Button { shown.turn(.previous, in: room) } label: {
                Image(systemName: "chevron.up").font(.system(size: 19, weight: .semibold))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityIdentifier("widgets.previous")
            .accessibilityLabel(cabinText("Previous widget", "前のウィジェット", "上一个小组件", "上一個小工具"))
            GeometryReader { box in
                let scale = min(1, max(0, box.size.height) / max(1, ideal))
                VStack(spacing: 5 * scale) {
                    ForEach(dots) { dot in
                        Capsule()
                            .fill(dot.selected ? CabinPaint.honey : Color.white.opacity(0.55))
                            .frame(width: dot.selected ? 12 : 5, height: dot.height * scale)
                    }
                }
                .frame(width: box.size.width, height: box.size.height)
            }
            .frame(width: 44).frame(idealHeight: ideal, maxHeight: ideal)
            .accessibilityHidden(true)
            Button { shown.turn(.next, in: room) } label: {
                Image(systemName: "chevron.down").font(.system(size: 19, weight: .semibold))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityIdentifier("widgets.next")
            .accessibilityLabel(cabinText("Next widget", "次のウィジェット", "下一个小组件", "下一個小工具"))
        }
        .font(.headline)
        .buttonStyle(.plain)
    }
}

struct WidgetQuickActions: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject private var bus: RoomBus
    let key: String

    var body: some View {
        HStack(spacing: 4) {
            shortcut(NativeCard.today, "calendar", cabinText("Today", "今日", "今天", "今天"))
            shortcut(NativeCard.timer, "timer", cabinText("Timer", "タイマー", "计时器", "計時器"))
            shortcut(NativeCard.memo, "square.and.pencil", cabinText("Memo", "メモ", "备忘", "備忘"))
            if room.tour == .widgets {
                Button(action: room.sampleButtonAction) {
                    Image(systemName: "bubble.left.and.bubble.right.fill")
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: 44, height: 44)
                        .foregroundStyle(CabinPaint.pine)
                        .background(Circle().fill(CabinPaint.honey))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(cabinText("Try a sample conversation", "サンプル会話を試す", "试用示例对话", "試用範例對話"))
                .accessibilityIdentifier("widgets.sample")
            } else if key == bus.selectedWidget, let open = RoomCardPosition(room).conversationAction(in: room) {
                let label = cabinText("Open conversation", "会話を開く", "打开对话", "開啟對話")
                Button(action: open) {
                    shortcutLabel("bubble.left.and.bubble.right.fill", RoomPanel.chat.caption, selected: false)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
                .accessibilityIdentifier("widgets.chat")
                .help(label)
                .keyboardShortcut(.rightArrow, modifiers: .command)
            }
        }
    }

    private func shortcut(_ id: String, _ symbol: String, _ label: String) -> some View {
        let shown = RoomCardPosition(room)
        return Button { shown.open(id, in: room) } label: {
            shortcutLabel(symbol, label, selected: key == id)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityIdentifier("widgets" + id)
        .accessibilityAddTraits(key == id ? .isSelected : [])
    }

    private func shortcutLabel(_ symbol: String, _ label: String, selected: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            Label(label, systemImage: symbol).fixedSize().font(.subheadline.bold())
            Image(systemName: symbol).font(.system(size: 21, weight: .semibold))
        }
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
        .foregroundStyle(selected ? CabinPaint.cream : Color.white.opacity(0.8))
        .background(Capsule().fill(.white.opacity(selected ? 0.18 : 0)))
        .contentShape(Rectangle())
    }
}

private struct TodayCard: View {
    @EnvironmentObject var room: RoomController
    let date: Date

    var body: some View {
        let week = CabinWeek(containing: date)
        CardScrollView {
            VStack(alignment: .leading, spacing: 15) {
                Text(week.heading)
                    .font(.title3.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("widgets.week")
                HStack(spacing: 2) {
                    ForEach(week.days, id: \.self) { day in
                        let selected = Calendar.autoupdatingCurrent.isDate(day, inSameDayAs: date)
                        VStack(spacing: 6) {
                            Text(day.formatted(.dateTime.weekday(.narrow)))
                                .font(.subheadline.weight(.medium))
                            Text(day.formatted(.dateTime.day()))
                                .font(.headline.monospacedDigit())
                        }
                        .lineLimit(1).minimumScaleFactor(0.55)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity)
                        .foregroundStyle(selected ? CabinPaint.pine : Color.white)
                        .background(Capsule().fill(selected ? CabinPaint.honey : Color.clear))
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(day.formatted(date: .complete, time: .omitted))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                if room.tour == .widgets {
                    Text(cabinText("Try a timer or save a memo on this iPad. The speech bubbles open a sample chat.",
                                   "タイマーやメモはこのiPadで使えます。吹き出しをタップするとサンプル会話を開けます。",
                                   "试试计时器，或在这台 iPad 上保存备忘。轻点对话气泡可打开示例对话。", "試試計時器，或在這部 iPad 上儲存備忘。點一下對話泡泡可開啟範例對話。"))
                        .font(.callout).foregroundStyle(.white.opacity(0.87))
                } else if room.local {
                    Text(cabinText("Swipe up for more. Pair Muse to add your own daily panels.",
                                   "上にスワイプして切り替え。Museと接続すると、毎日の予定などを追加できます。",
                                   "向上轻扫查看更多。配对 Muse 后即可添加自己的每日卡片。", "向上滑動檢視更多。配對 Muse 後即可加入自己的每日卡片。"))
                        .font(.callout).foregroundStyle(.white.opacity(0.87))
                } else {
                    Text(cabinText("Ask Muse for a morning forecast, an evening agenda or a shopping reminder.",
                                   "朝の天気予報や夕方の予定、買い物リストをMuseに頼んでみましょう。", "请 Muse 提供早间天气预报、晚间日程或购物提醒。", "請 Muse 提供早晨天氣預報、晚間行程或購物提醒。"))
                        .font(.callout).foregroundStyle(.white.opacity(0.87))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}

struct TimerReadout: View {
    let timer: CabinTimer
    var body: some View {
        TimelineView(.periodic(from: .now, by: timer.running ? 1 : 3600)) { tick in
            let seconds = timer.seconds(at: tick.date)
            Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
                .monospacedDigit().lineLimit(1)
                .minimumScaleFactor(0.45)
                .accessibilityLabel(Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds])))
        }
    }
}

struct TimerStrip: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject private var bus: RoomBus
    var body: some View {
        let shown = RoomCardPosition(room)
        let timer = room.timer
        Button {
            guard timer.started, timer == room.timer, room.attention == nil else { return }
            shown.open(NativeCard.timer, in: room)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: room.expired ? "bell.fill" : "timer").foregroundStyle(CabinPaint.honey)
                if room.expired { Text(cabinText("Time’s up", "時間になりました", "时间到", "時間到")) }
                else { TimerReadout(timer: room.timer) }
            }
            .font(.headline)
            .padding(.horizontal, 20)
            .frame(minHeight: 44)
            .cabinGlass(radius: 25)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("timer.strip")
    }
}

private struct TimerFace: View {
    @EnvironmentObject var room: RoomController
    var body: some View {
        CardScrollView {
            VStack(spacing: 12) {
                if room.expired {
                    Label(cabinText("Time’s up", "時間になりました", "时间到", "時間到"), systemImage: "bell.fill")
                        .font(.title2.bold()).foregroundStyle(CabinPaint.honey)
                } else {
                    HStack(spacing: 7) {
                        if !room.timer.started { minuteControl(-1) }
                        TimerReadout(timer: room.timer)
                            .font(.system(size: 55, weight: .light, design: .rounded))
                            .frame(maxWidth: .infinity)
                        if !room.timer.started { minuteControl(1) }
                    }
                }
                if !room.timer.started {
                    Button { room.timer.start(at: Date()) } label: {
                        Label(cabinText("Start", "開始", "开始", "開始"), systemImage: "play.fill")
                    }.buttonStyle(CabinPill()).accessibilityIdentifier("timer.start")
                } else {
                    RoomActionPair {
                        if room.expired {
                            Button(cabinText("Restart", "もう一度", "重新开始", "重新開始")) {
                                room.timer.reset()
                                room.timer.start(at: Date())
                            }.buttonStyle(CabinPill())
                        } else if room.timer.running {
                            Button(cabinText("Pause", "一時停止", "暂停", "暫停")) { room.timer.pause(at: .now) }
                                .buttonStyle(CabinPill()).accessibilityIdentifier("timer.pause")
                        } else {
                            Button(cabinText("Resume", "再開", "继续", "繼續")) { room.timer.start(at: Date()) }
                                .buttonStyle(CabinPill()).accessibilityIdentifier("timer.resume")
                        }
                        Button(cabinText("Reset", "リセット", "重置", "重設")) { room.timer.reset() }
                            .buttonStyle(CabinPill(primary: false)).accessibilityIdentifier("timer.reset")
                    }
                    Button(cabinText("Cancel timer", "タイマーを取り消す", "取消计时器", "取消計時器")) { room.timer.cancel() }
                        .frame(minHeight: 44).accessibilityIdentifier("timer.cancel")
                }
            }.frame(maxWidth: .infinity)
        }.scrollBounceBehavior(.basedOnSize)
    }

    private func minuteControl(_ step: Int) -> some View {
        Button { room.timer.choose(room.timer.minutes + step) } label: {
            Image(systemName: step > 0 ? "plus" : "minus")
        }
        .buttonStyle(CabinOrb(size: 44))
        .buttonRepeatBehavior(.enabled)
        .accessibilityLabel(step > 0 ? cabinText("Add one minute", "1分増やす",
                "增加一分钟", "增加一分鐘") : cabinText("Subtract one minute", "1分減らす",
                "减少一分钟", "減少一分鐘"))
        .accessibilityIdentifier(step > 0 ? "timer.plus" : "timer.minus")
    }
}

private struct MemoFace: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    var body: some View {
        let note = bus.memo.isEmpty
            ? cabinText("Keep a short note here.", "ここに短いメモを残せます。", "在这里记下简短的备忘。", "在這裡記下簡短的備忘。")
            : bus.memo
        VStack(alignment: .leading, spacing: 8) {
            CardScrollView {
                Text(verbatim: note)
                    .font(.title3).lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("memo.text")
                    .id(bus.memo.isEmpty)
            }
            Button { room.present(.memo) } label: {
                Label(bus.memo.isEmpty ? cabinText("Write a memo", "メモを書く", "写备忘", "寫備忘") : cabinText("Edit", "編集", "编辑", "編輯"),
                      systemImage: "pencil")
            }.buttonStyle(CabinPill()).accessibilityIdentifier("memo.edit")
        }
    }
}

/// Keep both actions outside the scrolling form and the navigation toolbar.
/// One pair serves touch, VoiceOver and hardware keyboards at every width.
struct MemoEditorActions: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    var language = CabinLanguage.current
    let cancel: () -> Void
    let save: () -> Void

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Button(action: cancel) {
                label(language.select("Cancel", "キャンセル", "取消", "取消"))
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("sheet.close")
            .keyboardShortcut(.cancelAction)
            Button(action: save) {
                label(language.select("Save", "保存", "保存", "儲存"))
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("memo.save")
            .keyboardShortcut("s", modifiers: .command)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.regularMaterial)
    }

    private func label(_ title: String) -> some View {
        Text(verbatim: title)
            .font(.headline)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
    }
}

/// Use the existing sheet for both decisions. The two native buttons have
/// their own visible names, activation regions and accessibility identities.
struct MemoDiscardPrompt: View {
    var language = CabinLanguage.current
    let keepEditing: () -> Void
    let discard: () -> Void
    @AccessibilityFocusState private var readingQuestion: Bool

    var body: some View {
        let question = language.select("Discard changes to this memo?", "メモの変更を破棄しますか？",
                                       "要放弃对备忘的更改吗？", "要捨棄對備忘的更改嗎？")
        let keep = language.select("Keep editing", "編集を続ける", "继续编辑", "繼續編輯")
        let remove = language.select("Discard changes", "変更を破棄", "放弃更改", "捨棄更改")
        VStack(spacing: 16) {
            Text(verbatim: question)
                .font(.title2.bold())
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("memo.discardQuestion")
                .accessibilityFocused($readingQuestion)
            Button(role: .cancel, action: keepEditing) { label(keep) }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(Text(verbatim: keep))
                .accessibilityIdentifier("memo.keepEditing")
                .keyboardShortcut(.cancelAction)
            Button(role: .destructive, action: discard) { label(remove) }
                .buttonStyle(.bordered)
                .accessibilityLabel(Text(verbatim: remove))
                .accessibilityIdentifier("memo.discard")
        }
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape, keepEditing)
        .onAppear { readingQuestion = true }
    }

    private func label(_ title: String) -> some View {
        Text(verbatim: title)
            .font(.headline)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
    }
}

@MainActor
struct MemoEditor: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    @Environment(\.dynamicTypeSize) private var typeSize
    @StateObject private var edit = MemoEditingSession()

    private func cancel() { edit.cancel(in: room) }

    // Give Clear its own hit area inside the Form. The count is a separate
    // read-only element, never a second way to erase the draft.
    private var draftControls: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Button(role: .destructive) {
                edit.replace("", in: room)
            } label: {
                Text(cabinText("Clear", "消去", "清除", "清除"))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .disabled(edit.text.isEmpty)
            .accessibilityIdentifier("memo.clear")
            Text(verbatim: "\(edit.text.count) / 200")
                .monospacedDigit().foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: typeSize.isAccessibilitySize ? .leading : .trailing)
                .accessibilityIdentifier("memo.count")
        }
        .accessibilityElement(children: .contain)
    }

    private var form: some View {
        Form {
            Section {
                TextEditor(text: Binding(get: { edit.text }, set: { edit.replace($0, in: room) }))
                    .frame(minHeight: 140)
                    .accessibilityLabel(cabinText("Memo", "メモ", "备忘", "備忘"))
                    .accessibilityIdentifier("memo.input")
                draftControls
            } footer: {
                Text(cabinText("Saved on this iPad and visible in the room.", "このiPadに保存して部屋に表示します。",
                        "保存在这台 iPad 上，房间里的人都能看到。", "儲存在這部 iPad 上，房間裡的人都能看到。"))
            }
            if edit.failed {
                Text(cabinText("Couldn’t save this memo. Check storage and retry.",
                               "保存できませんでした。空き容量を確認して、もう一度お試しください。", "无法保存备忘。请检查储存空间后重试。", "無法儲存備忘。請檢查儲存空間後重試。"))
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("memo.error")
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let displayed = edit.discardQuestion {
                // Remove the editor, Save and its keyboard shortcut while
                // deciding. The draft stays in this sheet's editing session.
                ScrollView {
                    MemoDiscardPrompt(
                        keepEditing: { edit.keepEditing(displayed, in: room) },
                        discard: { edit.discard(displayed, in: room) }
                    )
                    .id(displayed.id)
                    .frame(maxWidth: 480)
                    .padding(20)
                    .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                VStack(spacing: 0) {
                    MemoEditorActions(cancel: cancel) {
                        Task { await edit.save(in: room) }
                    }
                    form
                }
                .accessibilityElement(children: .contain)
                .accessibilityAction(.escape, cancel)
            }
        }
        .disabled(!edit.isCurrent(in: room) || edit.saving)
        .interactiveDismissDisabled(edit.blocksDismissal)
        .onChange(of: room.memoAccess, initial: true) { _, _ in edit.reconcile(in: room) }
        .onChange(of: bus.link.owner) { _, _ in edit.reconcile(in: room) }
        .onDisappear { edit.reconcile(in: room) }
        .navigationTitle(cabinText("Memo", "メモ", "备忘", "備忘"))
    }
}
#endif
