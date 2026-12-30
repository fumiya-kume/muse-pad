#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

struct ContentSettings: View {
    @ObservedObject var model: MuseContent
    let session: UUID
    @State private var destination = 0
    @State private var action = ""
    @State private var selecting = false
    @State private var picked: RoomSlot = .day
    @State private var selectingEpoch: UUID?
    @State private var status: String?
    @State private var pending: Removal?
    @State private var failure = false

    private enum Removal {
        case background(String, UUID)
        case action(String, UUID)
        case panel(String, UUID)
        case notice(String, UUID)

        var name: String {
            switch self {
            case .background(let key, _): return key == "day" ? cabinText("Day", "昼") : cabinText("Night", "夜")
            case .action(let name, _), .panel(let name, _), .notice(let name, _): return name
            }
        }
    }

    private var slot: RoomSlot? {
        if destination == 0 { return .day }
        if destination == 1 { return .night }
        return (try? SpaceInput.action(action)).map { RoomSlot.action($0) }
    }

    private var types: [UTType] {
        let films = ["mp4", "m4v", "3gp"].compactMap { UTType(filenameExtension: $0) }
        return destination == 2 ? films : [.png, .jpeg, .webP] + films
    }

    var body: some View {
        if model.epoch == session, model.archive != nil || model.problem {
            editor
        } else {
            Label(cabinText("Reopen room settings", "部屋の設定を開き直してください"),
                  systemImage: "lock.shield").padding()
        }
    }

    private var editor: some View {
        Form {
            if model.problem {
                Section {
                    Label(cabinText("Private storage is unavailable.", "保護された保存領域を開けません。"),
                          systemImage: "lock.trianglebadge.exclamationmark")
                    Button(cabinText("Retry", "再試行")) { if session == model.epoch { model.retry() } }
                }
            } else {
                design
                importer
                collection
                panels
                notices
            }
        }
        .fileImporter(isPresented: $selecting, allowedContentTypes: types) { result in
            guard let epoch = selectingEpoch, epoch == model.epoch else { return }
            guard case .success(let url) = result else {
                status = cabinText("No file imported.", "ファイルを読み込みませんでした。")
                return
            }
            Task {
                guard model.epoch == epoch else { return }
                do {
                    let asset = try await model.receive(picked, source: .picker(url))
                    guard model.epoch == epoch else { return }
                    status = cabinText("Saved on this iPad", "このiPadに保存しました") +
                        "  \(asset.pixels?.width ?? 0) × \(asset.pixels?.height ?? 0)"
                } catch {
                    guard model.epoch == epoch else { return }
                    status = cabinText("Couldn’t import. Check the size, shape, file type and free space. Movies need visible movement.",
                                       "読み込めませんでした。容量・比率・形式と空き領域を確認してください。動画には動きが必要です。")
                }
            }
        }
        .confirmationDialog(cabinText("Remove \(pending?.name ?? "")?", "「\(pending?.name ?? "")」を削除しますか？"),
                            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { removal in
            Button(cabinText("Remove", "削除"), role: .destructive) { remove(removal) }
            Button(cabinText("Cancel", "キャンセル"), role: .cancel) {}
        }
        .alert(cabinText("Couldn’t save this change. Check the latest revision and storage.",
                         "変更を保存できませんでした。最新の内容と空き容量を確認してください。"),
               isPresented: $failure) { Button("OK") {} }
    }

    private var design: some View {
        Section {
            Label(cabinText("2:1 room panorama", "2:1 のパノラマ"), systemImage: "pano")
                .accessibilityIdentifier("content.panorama")
            Text(cabinText("Review the empty room, then the room with Muse. Confirm the price before each movie or remake.",
                           "まず背景だけの絵、次にMuseがいる部屋の絵を確認してください。動画の作成や作り直しは、その都度料金を確認してから依頼します。"))
        } header: {
            Text(cabinText("Ask Muse to design a room", "Museに部屋を作ってもらう"))
        } footer: {
            Text(cabinText("Compare the start, middle and end with the motion sample. Check the furniture, circles, proportions and color. Look for missing edges near the ceiling, floor, head and feet. Stop after two retries.",
                           "動きの見本と完成動画の冒頭・中盤・末尾で、家具や円の形、頭身、色を比べ、天井・床・頭・足先の欠けを確認します。やり直しは2回までにします。"))
        }
    }

    private var importer: some View {
        Section {
            Picker(cabinText("Destination", "保存先"), selection: $destination) {
                Text(cabinText("Day", "昼")).tag(0)
                Text(cabinText("Night", "夜")).tag(1)
                Text(cabinText("Action", "動作")).tag(2)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("content.target")
            if destination == 2 {
                TextField(cabinText("Name, e.g. wave or listen-night", "動作名（例 wave、listen-night）"), text: $action)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("content.action.name")
                if let name = slot?.reaction {
                    LabeledContent(cabinText("Save as", "保存名"), value: name)
                } else {
                    Text(cabinText("Use 1–32 letters a–z, digits, hyphens or underscores.",
                                   "半角英数字・ハイフン・下線を1〜32文字で入力します。"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if destination == 0 && model.library.night != nil {
                Label(cabinText("Saving a new day view also removes the old night view.",
                                "新しい昼の背景を保存すると古い夜の背景も削除されます。"),
                      systemImage: "moon.badge.minus")
                    .font(.callout)
            }
            if model.transfer != nil {
                HStack {
                    ProgressView()
                    Text(cabinText("Checking the file…", "ファイルを確認中…"))
                }
            }
            Button {
                guard let slot, session == model.epoch, model.available else { return }
                picked = slot
                selectingEpoch = session
                status = nil
                selecting = true
            } label: {
                Label(cabinText("Choose from Files", "ファイルから選ぶ"), systemImage: "folder")
            }
            .disabled(slot == nil || model.transfer != nil)
            .accessibilityIdentifier("content.import")
            if let status { Text(status).font(.callout).foregroundStyle(.secondary) }
        } header: {
            Text(cabinText("Import your own panorama", "自分のパノラマを読み込む"))
        } footer: {
            VStack(alignment: .leading, spacing: 5) {
                if destination != 2 {
                    Text(cabinText("PNG, JPEG or WebP up to 8 MiB and 40 megapixels.",
                                   "PNG・JPEG・WebP は8 MiBかつ4,000万画素まで。"))
                }
                Text(cabinText("H.264 MP4, M4V or 3GP up to 24 MiB, 32 megapixels and 15 minutes. Playback is silent. MusePad keeps a private copy of your 2:1 or 3:1 panorama.",
                               "H.264のMP4・M4V・3GPは24 MiB、3,200万画素、15分まで。音声は再生しません。比率2:1か3:1の素材をこのiPadにコピーします。"))
            }
        }
    }

    @ViewBuilder private var collection: some View {
        if model.library.day != nil || model.library.night != nil || !model.library.actions.isEmpty {
            Section {
                if let day = model.library.day {
                    assetRow(day, title: cabinText("Day", "昼"), removal: .background("day", day.id))
                }
                if let night = model.library.night {
                    assetRow(night, title: cabinText("Night", "夜"), removal: .background("night", night.id))
                }
                ForEach(model.library.actions.keys.sorted(), id: \.self) { name in
                    if let movie = model.library.actions[name] {
                        assetRow(movie, title: name, removal: .action(name, movie.id))
                    }
                }
            } header: { Text(cabinText("Saved here", "保存済みの素材")) }
        }
    }

    private func assetRow(_ asset: RoomAsset, title: String, removal: Removal) -> some View {
        HStack(spacing: 12) {
            Image(systemName: asset.kind == .video ? "film" : "photo").foregroundStyle(CabinPaint.action)
            VStack(alignment: .leading) {
                Text(title).font(.headline)
                if let size = asset.pixels {
                    Text("\(size.width) × \(size.height)").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer()
            removeButton(removal)
        }
    }

    private var panels: some View {
        Section {
            if model.library.panels.isEmpty {
                Text(cabinText("Ask Muse for a weather panel, an evening agenda or a shopping note.",
                               "天気予報や夕方の予定、買い物メモのウィジェットをMuseに頼んでみましょう。"))
                    .foregroundStyle(.secondary)
            }
            ForEach(model.library.panels) { panel in
                panelRow(panel)
            }
        } header: {
            Text(cabinText("Widgets and access", "ウィジェットと通信許可"))
        } footer: {
            Text(cabinText("Only small public HTTPS data requests to approved hosts are available. No sign-in, redirects or WebSockets. Removing a widget forgets all its choices and keeps its preparation schedule.",
                           "許可したホストから少量の公開データをHTTPSで取得できます。ログイン・転送・WebSocketには対応しません。ウィジェットの削除時は通信設定だけを消去し、更新予約は残します。"))
        }
    }

    private func panelDescription(_ panel: SavedPanel) -> String {
        let schedule: String = panel.window?.description ?? cabinText("Manual", "手動")
        let side: String = panel.layout.side == "left" ? cabinText("Left", "左") : cabinText("Right", "右")
        let canvas: String = panel.layout.canvas
        return [schedule, side, canvas].joined(separator: " · ")
    }

    private func panelRow(_ panel: SavedPanel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(panel.name).font(.headline)
                Spacer()
                removeButton(.panel(panel.name, panel.access.revision))
            }
            Text(verbatim: panelDescription(panel))
                .foregroundStyle(.secondary).font(.footnote)
            if !panel.words.isEmpty {
                Label(panel.words.joined(separator: " · "), systemImage: "waveform").font(.subheadline)
            }
            if panel.access.hosts.isEmpty {
                Label(cabinText("Offline", "通信なし"), systemImage: "lock.fill")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(panel.access.hosts, id: \.self) { host in
                Divider()
                HostPermission(model: model, session: session, panel: panel, host: host, failure: $failure)
            }
        }
    }

    private var notices: some View {
        Section {
            ForEach(model.library.notices) { notice in
                HStack {
                    NavigationLink {
                        NoticeForm(model: model, session: session, original: notice)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(notice.name).font(.headline)
                            Text(notice.span.description + " · " + localizedDays(notice.weekdays))
                                .font(.subheadline).foregroundStyle(.secondary)
                            Text(verbatim: notice.request).lineLimit(2).font(.callout)
                        }
                    }
                    removeButton(.notice(notice.name, notice.id))
                }
            }
            if model.owner != nil && model.library.notices.count < 8 {
                NavigationLink {
                    NoticeForm(model: model, session: session, original: nil)
                } label: {
                    Label(cabinText("Add a schedule", "更新を予約"), systemImage: "calendar.badge.plus")
                }
                .accessibilityIdentifier("content.notice.add")
            }
        } header: {
            Text(cabinText("Fresh content", "情報の更新予約"))
        } footer: {
            Text(cabinText("MusePad asks Muse ten minutes before each display time. Keep this app open and connected for on-time updates. A schedule never starts a call. Removing it keeps the widget.",
                           "表示の10分前にMuseへ依頼します。時刻どおりの更新にはアプリを前面に開いて接続を維持してください。会話は開始しません。予約を削除してもウィジェットは残ります。"))
        }
    }

    private func removeButton(_ removal: Removal) -> some View {
        Button(role: .destructive) { pending = removal } label: {
            Image(systemName: "trash").frame(width: 44, height: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(cabinText("Remove \(removal.name)", "「\(removal.name)」を削除"))
    }

    private func remove(_ selection: Removal) {
        guard session == model.epoch else { return }
        do {
            switch selection {
            case .background(let key, let id):
                guard (key == "day" ? model.library.day : model.library.night)?.id == id else { return }
                try model.clear(key)
            case .action(let name, let id):
                guard model.library.actions[name]?.id == id else { return }
                try model.forgetAction(name)
            case .panel(let name, let revision):
                guard model.library.panel(name)?.access.revision == revision else { return }
                try model.deleteWidget(name)
            case .notice(let name, let id):
                guard model.library.notices.contains(where: { $0.id == id }) else { return }
                try model.cancelNotice(name)
            }
        } catch { failure = true }
    }
}

private struct HostPermission: View {
    @ObservedObject var model: MuseContent
    let session: UUID
    let panel: SavedPanel
    let host: String
    @Binding var failure: Bool
    @State private var appearance: UUID?

    var body: some View {
        let shown = appearance
        let access = model.settingsAuthority
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: host).font(.system(.body, design: .monospaced))
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            Menu {
                Button(cabinText("Deny and stop access", "拒否して通信を停止")) { set(.decline, shown: shown, access: access) }
                Button(cabinText("Allow this version", "この版だけ許可")) { set(.revision, shown: shown, access: access) }
                Button(cabinText("Always allow", "常に許可")) { set(.remember, shown: shown, access: access) }
            } label: {
                Label(label, systemImage: panel.access.allowed.contains(host) ? "checkmark.shield" : "lock.shield")
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("content.host")
        }
        .onAppear { appearance = UUID() }
        .onDisappear { appearance = nil }
    }

    private var label: String {
        switch panel.access.choices[host] {
        case .decline: return cabinText("Denied", "拒否")
        case .revision: return cabinText("This version only", "この版のみ許可")
        case .remember: return cabinText("Always allowed", "常に許可")
        case nil: return cabinText("Review access", "通信を確認")
        }
    }

    private func set(_ choice: WidgetAccess.Choice, shown: UUID?, access: WidgetAuthority?) {
        guard let shown, appearance == shown, model.epoch == session else { return }
        do { try model.setAccess(choice, panel: panel, host: host, displayed: access) }
        catch { failure = true }
    }
}

struct WidgetApproval: View {
    @ObservedObject var model: MuseContent
    @EnvironmentObject private var bus: RoomBus

    var body: some View {
        Group { approval }
            .onChange(of: bus.phonePromptVisible) { _, _ in model.updatePrompt() }
            .onChange(of: bus.trainingVisible) { _, _ in model.updatePrompt() }
    }

    private var answerHint: String {
        switch bus.widgetVoiceStatus {
        case .waiting:
            return cabinText("Voice opens after two seconds. Wait for the microphone or tap now.",
                             "音声は2秒後からです。マイクの表示を待つか、今すぐタップで選べます。")
        case .listening:
            return cabinText("Listening on this iPad. Say “yes” for this version, “always allow” or “no”.",
                             "このiPadで確認中です。「はい」でこの版だけ許可、「常に許可」で今後も許可、「いいえ」で拒否します。")
        case .processing:
            return cabinText("Checking your answer on this iPad…", "このiPadで返事を確認中です…")
        default:
            return cabinText("Choose below to decide.", "下のボタンで選んでください。")
        }
    }

    @ViewBuilder private var approval: some View {
        if let prompt = model.prompt, model.available, !bus.conditions.modal, bus.conditions.foreground,
           !bus.phonePromptVisible, !bus.trainingVisible, !bus.phoneCardVisible, !bus.phoneBusy {
            GeometryReader { box in
                let width = max(0, min(460, box.size.width - 32))
                ScrollView {
                    VStack(alignment: .leading, spacing: 15) {
                        Label(cabinText("Allow public data?", "通信を許可しますか？"), systemImage: "lock.shield.fill")
                            .font(.title2.bold()).foregroundStyle(CabinPaint.honey)
                        Text(cabinText("Allow “\(prompt.name)” to contact this host over HTTPS?",
                                       "「\(prompt.name)」に次の通信先へのHTTPS接続を許可しますか？"))
                        Text(verbatim: prompt.host).font(.system(.body, design: .monospaced).bold())
                            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("content.host.requested")
                        if let access = model.library.panel(prompt.name)?.access, access.pending.count > 1 {
                            DisclosureGroup(cabinText("Other hosts to review separately", "個別に確認するほかの通信先")) {
                                ForEach(access.pending.filter { $0 != prompt.host }, id: \.self) { host in
                                    Text(verbatim: host).font(.system(.body, design: .monospaced))
                                        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        Text(cabinText("A host can see your IP address and the request. This version keeps access across data refreshes. Always allows future versions too.",
                                       "通信先にはIPアドレスとリクエスト内容が伝わります。この版への許可はデータの更新後も続きます。常に許可すると次の版にも適用されます。"))
                            .font(.callout).foregroundStyle(.white.opacity(0.85))
                        Label(answerHint, systemImage: bus.widgetVoiceStatus == .listening ? "mic.fill" : "hand.tap")
                            .font(.callout.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("content.answerStatus")
                        Button(cabinText("Allow this version", "この版だけ許可")) { model.choose(.revision, for: prompt) }
                            .buttonStyle(CabinPill()).accessibilityIdentifier("content.allow.once")
                        Button(cabinText("Always allow", "常に許可")) { model.choose(.remember, for: prompt) }
                            .buttonStyle(CabinPill(primary: false)).accessibilityIdentifier("content.allow.always")
                        HStack {
                            Button(cabinText("Decline", "拒否")) { model.choose(.decline, for: prompt) }
                                .buttonStyle(CabinPill(primary: false)).accessibilityIdentifier("content.decline")
                            Button(cabinText("Later", "あとで")) { model.later(prompt) }
                                .buttonStyle(.plain).frame(minHeight: 44).padding(.horizontal)
                                .keyboardShortcut(.cancelAction)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(22)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(width: width, height: min(550, max(100, box.size.height - 120)))
                .foregroundStyle(.white)
                .cabinGlass()
                .padding(16)
                .onAppear { model.promptAppeared(prompt) }
                .onDisappear { model.promptDisappeared(prompt) }
                .id(prompt.id)
            }
        }
    }
}

private func localizedDays(_ values: [Int]) -> String {
    if values.isEmpty { return cabinText("Every day", "毎日") }
    let symbols = Calendar.autoupdatingCurrent.shortWeekdaySymbols
    return values.map { symbols[$0 % 7] }.joined(separator: " · ")
}
#endif

#if os(iOS)
private struct NoticeForm: View {
    @ObservedObject var model: MuseContent
    let original: PanelNotice?
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var request: String
    @State private var start: Date
    @State private var end: Date
    @State private var weekdays: Set<Int>
    @State private var side: String
    @State private var size: String
    @State private var failure = false
    let session: UUID

    init(model: MuseContent, session: UUID, original: PanelNotice?) {
        self.session = session
        self.model = model
        self.original = original
        _name = State(initialValue: original?.name ?? "")
        _request = State(initialValue: original?.request ?? "")
        _start = State(initialValue: Date(timeIntervalSinceReferenceDate: Double(original?.span.from.minutes ?? 420) * 60))
        _end = State(initialValue: Date(timeIntervalSinceReferenceDate: Double(original?.span.to.minutes ?? 600) * 60))
        _weekdays = State(initialValue: Set(original?.weekdays ?? []))
        _side = State(initialValue: original?.layout.side ?? "left")
        _size = State(initialValue: original?.layout.size ?? "card")
    }

    private var zone: TimeZone { TimeZone(secondsFromGMT: 0)! }

    private func time(_ value: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return RoomMinute(at: value, calendar: calendar).description
    }

    private var validName: Bool {
        guard let key = try? SpaceInput.name(name) else { return false }
        return !model.library.notices.contains { $0.name == key && $0.id != original?.id }
    }

    private var canSave: Bool {
        validName && (1...600).contains(request.trimmingCharacters(in: .whitespacesAndNewlines).count) &&
            time(start) != time(end) && session == model.epoch && model.archive != nil && model.owner != nil
    }

    var body: some View {
        if session == model.epoch, model.archive != nil, model.owner != nil {
            editor
        }
    }

    private var editor: some View {
        Form {
            Section {
                TextField(cabinText("Widget name", "ウィジェット名"), text: $name)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .disabled(original != nil)
                    .accessibilityIdentifier("content.notice.name")
                TextField(cabinText("What should Muse prepare?", "Museに依頼する内容"), text: $request, axis: .vertical)
                    .lineLimit(3...7)
                    .accessibilityIdentifier("content.notice.request")
                Text("\(request.count) / 600").foregroundStyle(.secondary).monospacedDigit()
            } footer: {
                Text(cabinText("Use a unique schedule name of 1–32 letters a–z, digits, hyphens or underscores. It identifies the matching widget. Your request will be sent to Muse automatically.",
                               "予約名は半角英数字・ハイフン・下線を1〜32文字で入力してください。同じ名前のウィジェットを更新します。依頼内容は自動的にMuseへ送られます。"))
            }
            Section {
                DatePicker(cabinText("Start", "開始"), selection: $start, displayedComponents: .hourAndMinute)
                    .environment(\.timeZone, zone)
                DatePicker(cabinText("End", "終了"), selection: $end, displayedComponents: .hourAndMinute)
                    .environment(\.timeZone, zone)
                DisclosureGroup(localizedDays(weekdays.sorted())) {
                    ForEach(1...7, id: \.self) { index in
                        Toggle(Calendar.autoupdatingCurrent.weekdaySymbols[index % 7], isOn: Binding(
                            get: { weekdays.contains(index) }, set: { value in
                                if value { weekdays.insert(index) } else { weekdays.remove(index) }
                            }))
                    }
                }
                Picker(cabinText("Side", "表示位置"), selection: $side) {
                    Text(cabinText("Left", "左")).tag("left")
                    Text(cabinText("Right", "右")).tag("right")
                }
                Picker(cabinText("Height", "高さ"), selection: $size) {
                    Text(cabinText("Card", "カード")).tag("card")
                    Text(cabinText("Full", "全面")).tag("full")
                }
            } footer: {
                Text(cabinText("Uses local time. Use different start and end times. Leave all weekdays off to repeat every day.",
                               "現地時刻を使います。開始と終了には異なる時刻を設定してください。曜日を選ばない場合は毎日繰り返します。"))
            }
            Section {
                Button(cabinText("Save schedule", "予約を保存")) { save() }
                    .disabled(!canSave)
                    .accessibilityIdentifier("content.notice.save")
                if failure {
                    Text(cabinText("The schedule changed or couldn’t be saved. Reopen it to try again.",
                                   "予約が変更されたか保存できませんでした。開き直してお試しください。"))
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle(cabinText("Preparation schedule", "更新予約"))
    }

    private func save() {
        guard canSave, model.available else { return }
        var fields: RoomCommand.Object = ["name": name, "request": request, "side": side, "size": size,
                                           "time": time(start), "until": time(end)]
        if !weekdays.isEmpty { fields["days"] = weekdays.sorted().map { PanelNotice.dayNames[$0 - 1] }.joined(separator: ",") }
        do {
            let revised = try PanelNotice(fields, at: model.now())
            guard model.library.notices.first(where: { $0.name == revised.name }) == original else {
                failure = true
                return
            }
            try model.commit { try $0.put(revised) }
            model.tick()
            dismiss()
        } catch { failure = true }
    }
}
#endif
