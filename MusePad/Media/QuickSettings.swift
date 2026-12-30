#if os(iOS)
import SwiftUI

struct QuickSettings: View {
    @ObservedObject var media: MuseMedia
    private var book: QuickBook { media.choices.shortcuts }
    var body: some View {
        Form {
            Section {
                Toggle(cabinText("Voice shortcuts", "音声ショートカット"),
                       isOn: Binding(get: { book.enabled }, set: { value in media.edit { $0.shortcuts.enabled = value } }))
                if media.owner == nil { Text(cabinText("Pair Muse to set up shortcuts.", "Museを接続すると設定できます。")) }
            } footer: {
                Text(cabinText("Only your first request after a wake phrase can run a shortcut. Muse may already have received your words. A tap or an invitation starts a normal conversation.",
                               "呼びかけ直後の最初のひと言だけが対象です。音声がMuseに届いている場合があります。タップやお誘いへの返事では実行しません。"))
            }
            Section {
                ForEach([SpokenAction.play, .pause, .next, .previous, .restart, .queue], id: \.self) { action in
                    toggle(action)
                }
            } header: {
                Text(cabinText("Music", "ミュージック"))
            } footer: {
                Text(cabinText("Connect Music and allow voice control in Music settings.",
                               "ミュージックを接続し、音声による操作を許可してください。"))
            }
            Section {
                ForEach([SpokenAction.louder, .quieter, .brighter, .dimmer], id: \.self) { action in
                    toggle(action)
                }
            } header: {
                Text(cabinText("Volume and screen", "音量と画面"))
            } footer: {
                Text(cabinText("Enable volume or brightness changes separately. Add “a little” for a smaller step.",
                               "音量や明るさの変更はそれぞれ別の設定で許可します。「少し」で小さく変えます。"))
            }
            Section {
                toggle(.show)
                toggle(.hide)
                WidgetQuickSettings(media: media, bus: media.bus)
            } header: {
                Text(cabinText("Widgets", "ウィジェット"))
            }
            Section {
                if book.saved.isEmpty {
                    Text(cabinText("Ask Muse to save a short phrase with up to five actions.",
                                   "Museに、短い言葉と5つまでの操作の登録を依頼できます。"))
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
                        Button(cabinText("Remove phrase", "言葉を削除"), role: .destructive) {
                            media.edit { _ = try? $0.shortcuts.remove(saved.phrase) }
                        }.buttonStyle(.borderless)
                    }.privacySensitive()
                }
            } header: {
                Text(cabinText("Saved phrases", "登録した言葉"))
            } footer: {
                Text(cabinText("A saved phrase takes priority over a built-in example. The master switch controls both.",
                               "登録した言葉は標準の操作より優先します。最上部のスイッチで両方を停止できます。"))
            }
        }
        .disabled(media.owner == nil || media.damaged)
        .navigationTitle(cabinText("Voice shortcuts", "音声ショートカット"))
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
        if step.action == .show { result += " · \(step.seconds ?? 60)" + cabinText(" s", "秒") }
        if let percent = step.percent { result += " · \(percent)%" }
        if step.small == true { result += cabinText(" · a little", "・少し") }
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
