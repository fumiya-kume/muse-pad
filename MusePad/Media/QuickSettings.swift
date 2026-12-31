#if os(iOS)
import SwiftUI

struct QuickSettings: View {
    @ObservedObject var media: MuseMedia
    private var book: QuickBook { media.choices.shortcuts }
    var body: some View {
        Form {
            Group {
                MediaSaveNotice(media: media)
                if media.damaged {
                    Section {
                        Button(cabinText("Keep shortcuts off after recovery", "設定の復旧後もショートカットを停止する",
                                         "设置恢复后仍停用快捷操作", "設定恢復後仍停用快捷操作"), role: .destructive) {
                            media.revoke([.shortcuts])
                        }
                    }
                } else {
                    settings
                }
            }
            .disabled(media.owner == nil)
        }
    }

    @ViewBuilder private var settings: some View {
            Section {
                let title = RoomSettings.AccessPage.shortcuts.title
                Toggle(title, isOn: Binding(get: { book.enabled }, set: { value in
                    media.edit { $0.shortcuts.enabled = value }
                }))
                .accessibilityLabel(Text(verbatim: title))
                .accessibilityIdentifier("shortcuts.master")
                if media.owner == nil { Text(cabinText("Pair Muse to set up shortcuts.", "Museを接続すると設定できます。",
                 "请先配对 Muse，再设置快捷操作。", "請先配對 Muse，再設定快捷操作。")) }
            } footer: {
                Text(cabinText("Only your first request after a wake phrase can run a shortcut. Muse may already have received your words. A tap or an invitation starts a normal conversation.",
                               "呼びかけ直後の最初のひと言だけが対象です。音声がMuseに届いている場合があります。タップやお誘いへの返事では実行しません。",
                 "只有唤醒后的第一个请求可触发快捷操作。Muse 可能已经收到你的话。轻点或接受邀请会开始普通对话。", "只有喚醒後的第一個請求可觸發快捷操作。Muse 可能已經收到你說的話。點一下或接受邀請會開始一般對話。"))
            }
            Section {
                ForEach([SpokenAction.play, .pause, .next, .previous, .restart, .queue], id: \.self) { action in
                    toggle(action)
                }
            } header: {
                Text(cabinText("Music", "ミュージック",
                 "音乐", "音樂"))
            } footer: {
                Text(cabinText("Connect Music and allow voice control in Music settings.",
                               "ミュージックを接続し、音声による操作を許可してください。",
                 "请在“音乐”设置中连接音乐并允许语音控制。", "請在「音樂」設定中連接音樂並允許語音控制。"))
            }
            Section {
                ForEach([SpokenAction.louder, .quieter, .brighter, .dimmer], id: \.self) { action in
                    toggle(action)
                }
            } header: {
                Text(cabinText("Volume and screen", "音量と画面",
                 "音量和屏幕", "音量與螢幕"))
            } footer: {
                Text(cabinText("Enable volume or brightness changes separately. Add “a little” for a smaller step.",
                               "音量や明るさの変更はそれぞれ別の設定で許可します。「少し」で小さく変えます。",
                 "请分别允许调整音量和亮度。说“一点”可减小调整幅度。", "請分別允許調整音量和亮度。說「一點」可減小調整幅度。"))
            }
            Section {
                toggle(.show)
                toggle(.hide)
                if let bus = media.bus { WidgetQuickSettings(media: media, bus: bus) }
            } header: {
                Text(cabinText("Widgets", "ウィジェット",
                 "小组件", "小工具"))
            }
            Section {
                if book.saved.isEmpty {
                    Text(cabinText("Ask Muse to save a short phrase with up to five actions.",
                                   "Museに、短い言葉と5つまでの操作の登録を依頼できます。",
                 "请让 Muse 保存一句短语，最多包含五个操作。", "請讓 Muse 儲存一個詞語，最多包含五個操作。"))
                }
                ForEach(book.saved, id: \.phrase) { saved in
                    VStack(alignment: .leading, spacing: 7) {
                        Toggle(isOn: Binding(get: { saved.disabled != true }, set: { value in
                            media.edit { $0.shortcuts.setEnabled(value, phrase: saved.phrase) }
                        })) {
                            Text(verbatim: saved.phrase).font(.headline)
                        }
                        ForEach(saved.steps.indices, id: \.self) { index in
                            Text("\(index + 1). " + explain(saved.steps[index])).font(.subheadline)
                        }
                        Button(cabinText("Remove phrase", "言葉を削除",
                 "删除短语", "刪除詞語"), role: .destructive) {
                            media.edit { _ = try? $0.shortcuts.remove(saved.phrase) }
                        }.buttonStyle(.borderless)
                    }.privacySensitive()
                }
            } header: {
                Text(cabinText("Saved phrases", "登録した言葉",
                 "已保存的短语", "已儲存的詞語"))
            } footer: {
                Text(cabinText("A saved phrase takes priority over a built-in example. The master switch controls both.",
                               "登録した言葉は標準の操作より優先します。最上部のスイッチで両方を停止できます。",
                 "已保存的短语优先于内置示例。总开关控制两者。", "已儲存的詞語優先於內建範例。總開關可控制兩者。"))
            }
    }
    private func toggle(_ action: SpokenAction) -> some View {
        Toggle(action.example, isOn: Binding(get: { !book.disabled.contains(action) }, set: { value in
            media.edit { next in
                if value { next.shortcuts.disabled.remove(action) }
                else { next.shortcuts.disabled.insert(action) }
            }
        }))
    }
    private func explain(_ step: QuickStep) -> String {
        var result = step.action.example
        if let name = step.name { result += " · " + name }
        if step.action == .show { result += " · \(step.seconds ?? 60)" + cabinText(" s", "秒",
                 " 秒", " 秒") }
        if let percent = step.percent { result += " · \(percent)%" }
        if step.small == true { result += cabinText(" · a little", "・少し",
                 " · 一点", " · 一點") }
        return result
    }
}

private struct WidgetQuickSettings: View {
    @ObservedObject var media: MuseMedia
    @ObservedObject var bus: RoomBus
    var body: some View {
        ForEach(bus.widgets) { widget in
            Toggle(isOn: Binding(get: { !media.choices.shortcuts.disabledWidgets.contains(widget.name) },
                                 set: { enabled in
                media.edit { next in
                    if enabled { next.shortcuts.disabledWidgets.remove(widget.name) }
                    else { next.shortcuts.disabledWidgets.insert(widget.name) }
                }
            })) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(cabinText("Show \(widget.name)", "\(widget.name)を見せて",
                                   "显示\(widget.name)", "顯示\(widget.name)"))
                    if !widget.words.isEmpty {
                        Text(verbatim: widget.words.joined(separator: " · "))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }.privacySensitive()
            }
        }
    }
}
#endif
