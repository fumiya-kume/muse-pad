#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

struct ContentSettings: View {
    @ObservedObject var model: MuseContent
    @Environment(\.dynamicTypeSize) private var typography
    @Environment(\.horizontalSizeClass) private var widthClass
    let session: UUID
    @State private var destination = 0
    @State private var action = ""
    @State private var selecting = false
    @State private var picked: RoomSlot = .day
    @State private var selectingEpoch: UUID?
    @State private var status: String?
    @State private var pending: Removal?
    @State private var saveDenied = false
    @State private var failure = false

    private enum Removal {
        case background(String, UUID)
        case action(String, UUID)
        case panel(String, UUID)
        case notice(String, UUID)

        var name: String {
            switch self {
            case .background(let key, _): return key == "day" ? cabinText("Day", "昼", "白天", "白天") : cabinText("Night", "夜", "夜晚", "夜晚")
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
        let films = SpaceInput.movieFormats.compactMap { UTType(filenameExtension: $0) }
        return destination == 2 ? films : [.png, .jpeg, .webP] + films
    }

    var body: some View {
        if model.epoch == session, model.archive != nil || model.problem {
            editor
        } else {
            Label(cabinText("Reopen room settings", "部屋の設定を開き直してください", "重新打开房间设置", "重新開啟房間設定"),
                  systemImage: "lock.shield").padding()
        }
    }

    private var editor: some View {
        Form {
            if model.problem {
                Section {
                    Label(cabinText("Private storage is unavailable.", "保護された保存領域を開けません。", "无法访问私密储存空间。", "無法存取私人儲存空間。"),
                          systemImage: "lock.trianglebadge.exclamationmark")
                    Button(cabinText("Retry", "再試行", "重试", "重試")) { if session == model.epoch { model.retry() } }
                }
            } else {
                if model.widgetStopsPending {
                    Section {
                        Label(model.widgetStopExplanation, systemImage: "lock.shield")
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("content.stop.pending")
                        Button(cabinText("Retry saving denials", "拒否の設定を再保存",
                                         "重新保存拒绝决定", "重新儲存拒絕決定")) {
                            guard model.epoch == session, model.settingsAuthority != nil else { return }
                            do { try model.retryWidgetStops() }
                            catch { saveDenied = true }
                        }
                        .accessibilityIdentifier("content.stop.retry")
                    }
                }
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
                status = cabinText("No file imported.", "ファイルを読み込みませんでした。", "未导入文件。", "未匯入檔案。")
                return
            }
            Task {
                guard model.epoch == epoch else { return }
                do {
                    let asset = try await model.receive(picked, source: .picker(url))
                    guard model.epoch == epoch else { return }
                    status = cabinText("Saved on this iPad", "このiPadに保存しました", "已保存在这台 iPad 上", "已儲存在這部 iPad 上") +
                        "  \(asset.pixels?.width ?? 0) × \(asset.pixels?.height ?? 0)"
                } catch {
                    guard model.epoch == epoch else { return }
                    if (error as? RoomFailure)?.reason == SpaceInput.unsupportedMovie.reason {
                        status = cabinText("Unsupported movie format. Export a new H.264 MP4 and try again.",
                                           "対応していない動画形式です。H.264のMP4に書き出し直してお試しください。",
                                           "不支持此视频格式。请重新导出为 H.264 编码的 MP4 后重试。",
                                           "不支援此影片格式。請重新輸出為 H.264 編碼的 MP4 後再試。")
                        return
                    }
                    status = cabinText("Couldn’t import. Check the size, shape, file type and free space. Movies need visible movement.",
                                       "読み込めませんでした。容量・比率・形式と空き領域を確認してください。動画には動きが必要です。",
                                       "无法导入。请检查大小、比例、文件类型和可用空间。视频需要有清晰可见的动作。", "無法匯入。請檢查大小、比例、檔案類型和可用空間。影片需要有清晰可見的動作。")
                }
            }
        }
        .confirmationDialog(cabinText("Remove \(pending?.name ?? "")?", "「\(pending?.name ?? "")」を削除しますか？",
                "要移除“\(pending?.name ?? "")”吗？", "要移除「\(pending?.name ?? "")」嗎？"),
                            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { removal in
            Button(cabinText("Remove", "削除", "移除", "移除"), role: .destructive) { remove(removal) }
            Button(cabinText("Cancel", "キャンセル", "取消", "取消"), role: .cancel) {}
        }
        .alert(model.widgetStopExplanation, isPresented: $saveDenied) {
            Button(cabinText("OK", "確認", "确定", "確定")) {}
        }
        .alert(cabinText("Couldn’t save this change. Check the latest revision and storage.",
                         "変更を保存できませんでした。最新の内容と空き容量を確認してください。", "无法保存更改。请检查最新版本和储存空间。", "無法儲存更改。請檢查最新版本和儲存空間。"),
               isPresented: $failure) { Button(cabinText("OK", "確認", "确定", "確定")) {} }
    }

    private var design: some View {
        Section {
            Label(cabinText("2:1 room panorama", "2:1 のパノラマ", "2:1 房间全景图", "2:1 房間全景圖"), systemImage: "pano")
                .accessibilityIdentifier("content.panorama")
            Text(cabinText("Review the empty room, then the room with Muse. Confirm the price before each movie or remake.",
                           "まず背景だけの絵、次にMuseがいる部屋の絵を確認してください。動画の作成や作り直しは、その都度料金を確認してから依頼します。",
                           "先查看空房间，再查看加入 Muse 后的画面。每次制作或重制视频前请确认价格。", "先檢視空房間，再檢視加入 Muse 後的畫面。每次製作或重製影片前請確認價格。"))
        } header: {
            Text(cabinText("Ask Muse to design a room", "Museに部屋を作ってもらう", "请 Muse 设计房间", "請 Muse 設計房間"))
        } footer: {
            Text(cabinText("Compare the start, middle and end with the motion sample. Check the furniture, circles, proportions and color. Look for missing edges near the ceiling, floor, head and feet. Stop after two retries.",
                           "動きの見本と完成動画の冒頭・中盤・末尾で、家具や円の形、頭身、色を比べ、天井・床・頭・足先の欠けを確認します。やり直しは2回までにします。",
                           "对照动作样片检查开头、中间和结尾。核对家具、圆形、比例和颜色，检查天花板、地板、头部和脚部附近是否有裁切。重试两次后请停止。",
                           "對照動作範例影片檢查開頭、中間和結尾。核對家具、圓形、比例和顏色，檢查天花板、地板、頭部和腳部附近是否有裁切。重試兩次後請停止。"))
        }
    }

    private var importer: some View {
        Section {
            let title = cabinText("Destination", "保存先", "保存位置", "儲存位置")
            let picker = Picker(title, selection: $destination) {
                Text(cabinText("Day", "昼", "白天", "白天")).tag(0)
                Text(cabinText("Night", "夜", "夜晚", "夜晚")).tag(1)
                Text(cabinText("Action", "動作", "动作", "動作")).tag(2)
            }
            .accessibilityIdentifier("content.target")
            if typography.isAccessibilitySize || widthClass == .compact {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).accessibilityHidden(true)
                    picker.labelsHidden().pickerStyle(.menu).frame(minHeight: 44)
                }
            } else {
                picker.pickerStyle(.segmented)
            }
            if destination == 2 {
                TextField(cabinText("Name, e.g. wave or listen-night", "動作名（例 wave、listen-night）",
                        "动作名称，例如 wave 或 listen-night", "動作名稱，例如 wave 或 listen-night"), text: $action)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("content.action.name")
                if let name = slot?.reaction {
                    LabeledContent(cabinText("Save as", "保存名", "保存名称", "儲存名稱"), value: name)
                } else {
                    Text(cabinText("Use 1–32 letters a–z, digits, hyphens or underscores.",
                                   "半角英数字・ハイフン・下線を1〜32文字で入力します。",
                                   "请输入 1 至 32 个字符，可使用 a–z、数字、连字符或下划线。", "請輸入 1 至 32 個字元，可使用 a–z、數字、連字號或底線。"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if destination == 0 && model.library.night != nil {
                Label(cabinText("Saving a new day view also removes the old night view.",
                                "新しい昼の背景を保存すると古い夜の背景も削除されます。", "保存新的白天背景也会移除旧的夜晚背景。", "儲存新的白天背景也會移除舊的夜晚背景。"),
                      systemImage: "moon.badge.minus")
                    .font(.callout)
            }
            if model.transfer != nil {
                HStack {
                    ProgressView()
                    Text(cabinText("Checking the file…", "ファイルを確認中…", "正在检查文件…", "正在檢查檔案…"))
                }
            }
            Button {
                guard let slot, session == model.epoch, model.available else { return }
                picked = slot
                selectingEpoch = session
                status = nil
                selecting = true
            } label: {
                Label(cabinText("Choose from Files", "ファイルから選ぶ", "从“文件”中选择", "從「檔案」選取"), systemImage: "folder")
            }
            .disabled(slot == nil || model.transfer != nil)
            .accessibilityIdentifier("content.import")
            if let status { Text(status).font(.callout).foregroundStyle(.secondary) }
        } header: {
            Text(cabinText("Import your own panorama", "自分のパノラマを読み込む", "导入自己的全景图", "匯入自己的全景圖"))
        } footer: {
            VStack(alignment: .leading, spacing: 5) {
                if destination != 2 {
                    Text(cabinText("PNG, JPEG or WebP up to 8 MiB and 40 megapixels.",
                                   "PNG・JPEG・WebP は8 MiBかつ4,000万画素まで。",
                                   "支持 PNG、JPEG 或 WebP，最大 8 MiB、4000 万像素。", "支援 PNG、JPEG 或 WebP，最大 8 MiB、4000 萬像素。"))
                }
                Text(cabinText("H.264 MP4, M4V or 3GP up to 24 MiB, 32 megapixels and 15 minutes. Playback is silent. MusePad keeps a private copy of your 2:1 or 3:1 panorama.",
                               "H.264のMP4・M4V・3GPは24 MiB、3,200万画素、15分まで。音声は再生しません。比率2:1か3:1の素材をこのiPadにコピーします。",
                               "支持 H.264 编码的 MP4、M4V 或 3GP，最大 24 MiB、3200 万像素，最长 15 分钟。视频静音播放。MusePad 会私密保存 2:1 或 3:1 全景图的副本。",
                               "支援 H.264 編碼的 MP4、M4V 或 3GP，最大 24 MiB、3200 萬像素，最長 15 分鐘。影片靜音播放。MusePad 會私密儲存 2:1 或 3:1 全景圖的副本。"))
                Text(SpaceInput.movieAdvice(in: .current))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("content.movie.exportAdvice")
            }
        }
    }

    @ViewBuilder private var collection: some View {
        if model.library.day != nil || model.library.night != nil || !model.library.actions.isEmpty {
            Section {
                if let day = model.library.day {
                    assetRow(day, title: cabinText("Day", "昼", "白天", "白天"), removal: .background("day", day.id))
                }
                if let night = model.library.night {
                    assetRow(night, title: cabinText("Night", "夜", "夜晚", "夜晚"), removal: .background("night", night.id))
                }
                ForEach(model.library.actions.keys.sorted(), id: \.self) { name in
                    if let movie = model.library.actions[name] {
                        assetRow(movie, title: name, removal: .action(name, movie.id))
                    }
                }
            } header: { Text(cabinText("Saved here", "保存済みの素材", "已保存在本机", "已儲存在本機")) }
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
                               "天気予報や夕方の予定、買い物メモのウィジェットをMuseに頼んでみましょう。", "请 Muse 制作天气卡片、晚间日程或购物备忘。", "請 Muse 製作天氣卡片、晚間行程或購物備忘。"))
                    .foregroundStyle(.secondary)
            }
            ForEach(model.library.panels) { panel in
                panelRow(panel)
            }
        } header: {
            Text(cabinText("Widgets and access", "ウィジェットと通信許可", "小组件和访问权限", "小工具與存取權限"))
        } footer: {
            Text(cabinText("Only small public HTTPS data requests to approved hosts are available. No sign-in, redirects or WebSockets. Removing a widget forgets all its choices and keeps its preparation schedule.",
                           "許可したホストから少量の公開データをHTTPSで取得できます。ログイン・転送・WebSocketには対応しません。ウィジェットの削除時は通信設定だけを消去し、更新予約は残します。",
                           "只可通过 HTTPS 向获准的主机请求少量公开数据。不支持登录、重定向或 WebSocket。移除小组件会清除相关权限设置，但会保留更新计划。",
                           "只可透過 HTTPS 向獲准的主機要求少量公開資料。不支援登入、重新導向或 WebSocket。移除小工具會清除相關權限設定，但會保留更新排程。"))
        }
    }

    private func panelDescription(_ panel: SavedPanel) -> String {
        let schedule: String = panel.window?.localized ?? cabinText("Manual", "手動", "手动", "手動")
        let side: String = panel.layout.side == "left" ? cabinText("Left", "左", "左侧", "左側") : cabinText("Right", "右", "右侧", "右側")
        let canvas = "\(CardLayout.width) × \(panel.layout.height)"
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
                Label(cabinText("Offline", "通信なし", "离线", "離線"), systemImage: "lock.fill")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(panel.access.hosts, id: \.self) { host in
                Divider()
                HostPermission(model: model, session: session, panel: panel, host: host,
                               failure: $failure, saveDenied: $saveDenied)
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
                            Text(notice.span.localized + " · " + localizedDays(notice.weekdays))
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
                    Label(cabinText("Add a schedule", "更新を予約", "添加计划", "加入排程"), systemImage: "calendar.badge.plus")
                }
                .accessibilityIdentifier("content.notice.add")
            }
            if model.owner != nil { RoomReminderLink() }
        } header: {
            Text(cabinText("Fresh content", "情報の更新予約", "定时更新", "定時更新"))
        } footer: {
            Text(cabinText("MusePad asks Muse ten minutes before each display time. Keep this app open and connected for on-time updates. A schedule never starts a call. Removing it keeps the widget.",
                           "表示の10分前にMuseへ依頼します。時刻どおりの更新にはアプリを前面に開いて接続を維持してください。会話は開始しません。予約を削除してもウィジェットは残ります。",
                           "MusePad 会在每次显示前 10 分钟向 Muse 发出请求。请保持应用打开并联网以便按时更新。计划不会发起通话。删除计划后仍保留小组件。",
                           "MusePad 會在每次顯示前 10 分鐘向 Muse 發出要求。請保持 App 開啟並連上網路以便準時更新。排程不會發起通話。刪除排程後仍保留小工具。"))
        }
    }

    private func removeButton(_ removal: Removal) -> some View {
        Button(role: .destructive) { pending = removal } label: {
            Image(systemName: "trash").frame(width: 44, height: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(cabinText("Remove \(removal.name)", "「\(removal.name)」を削除", "移除 \(removal.name)", "移除 \(removal.name)"))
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
    @Binding var saveDenied: Bool
    @State private var appearance: UUID?

    var body: some View {
        let shown = appearance
        let access = model.settingsAuthority
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: host).font(.system(.body, design: .monospaced))
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            Menu {
                Button(cabinText("Deny and stop access", "拒否して通信を停止",
                        "拒绝并停止访问", "拒絕並停止存取")) { set(.decline, shown: shown, access: access) }
                Button(cabinText("Allow this version", "この版だけ許可", "允许此版本", "允許此版本")) { set(.revision, shown: shown, access: access) }
                    .disabled(model.stopPending(panel, host: host))
                Button(cabinText("Always allow", "常に許可", "始终允许", "始終允許")) { set(.remember, shown: shown, access: access) }
                    .disabled(model.stopPending(panel, host: host))
            } label: {
                Label(label, systemImage: panel.access.allowed.contains(host) ? "checkmark.shield" : "lock.shield")
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("content.host")
            .accessibilityLabel(panel.name + " · " + host)
            .accessibilityValue(label)
        }
        .onAppear { appearance = UUID() }
        .onDisappear { appearance = nil }
    }

    private var label: String {
        if model.stopPending(panel, host: host) {
            return cabinText("Denied · save pending", "拒否済み・保存待ち", "已拒绝 · 待保存", "已拒絕 · 待儲存")
        }
        switch panel.access.choices[host] {
        case .decline: return cabinText("Denied", "拒否", "已拒绝", "已拒絕")
        case .revision: return cabinText("This version only", "この版のみ許可", "仅此版本", "僅此版本")
        case .remember: return cabinText("Always allowed", "常に許可", "始终允许", "始終允許")
        case nil: return cabinText("Review access", "通信を確認", "查看访问权限", "檢視存取權限")
        }
    }

    private func set(_ choice: WidgetAccess.Choice, shown: UUID?, access: WidgetAuthority?) {
        guard let shown, appearance == shown, model.epoch == session else { return }
        do { try model.setAccess(choice, panel: panel, host: host, displayed: access) }
        catch {
            if choice == .decline && model.stopPending(panel, host: host) { saveDenied = true }
            else { failure = true }
        }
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
                             "音声は2秒後からです。マイクの表示を待つか、今すぐタップで選べます。", "两秒后开始语音确认。请等待麦克风图标出现，或立即轻点选择。", "兩秒後開始語音確認。請等候麥克風圖示出現，或立即點選。")
        case .listening:
            return cabinText("Listening on this iPad. Say “yes” for this version, “always allow” or “no”.",
                             "このiPadで確認中です。「はい」でこの版だけ許可、「常に許可」で今後も許可、「いいえ」で拒否します。",
                             "这台 iPad 正在聆听。说“是”仅允许此版本，或说“始终允许”或“否”。", "這部 iPad 正在聆聽。說「是」僅允許此版本，或說「始終允許」或「否」。")
        case .processing:
            return cabinText("Checking your answer on this iPad…", "このiPadで返事を確認中です…", "正在这台 iPad 上确认你的回答…", "正在這部 iPad 上確認你的回答…")
        default:
            return cabinText("Choose below to decide.", "下のボタンで選んでください。", "请在下方选择。", "請在下方選擇。")
        }
    }

    @ViewBuilder private var approval: some View {
        if let prompt = model.prompt, model.available, !bus.conditions.modal, bus.conditions.foreground,
           !bus.phonePromptVisible, !bus.trainingVisible, !bus.phoneCardVisible, !bus.phoneBusy {
            GeometryReader { box in
                let width = max(0, min(460, box.size.width - 32))
                ScrollView {
                    VStack(alignment: .leading, spacing: 15) {
                        Label(cabinText("Allow public data?", "通信を許可しますか？",
                                "允许访问公开数据吗？", "允許存取公開資料嗎？"), systemImage: "lock.shield.fill")
                            .font(.title2.bold()).foregroundStyle(CabinPaint.honey)
                        Text(cabinText("Allow “\(prompt.name)” to contact this host over HTTPS?",
                                       "「\(prompt.name)」に次の通信先へのHTTPS接続を許可しますか？",
                                       "允许“\(prompt.name)”通过 HTTPS 连接此主机吗？", "允許「\(prompt.name)」透過 HTTPS 連接此主機嗎？"))
                        Text(verbatim: prompt.host).font(.system(.body, design: .monospaced).bold())
                            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("content.host.requested")
                        if let access = model.library.panel(prompt.name)?.access, access.pending.count > 1 {
                            DisclosureGroup(cabinText("Other hosts to review separately", "個別に確認するほかの通信先",
                                    "需另行确认的其他主机", "需另外確認的其他主機")) {
                                ForEach(access.pending.filter { $0 != prompt.host }, id: \.self) { host in
                                    Text(verbatim: host).font(.system(.body, design: .monospaced))
                                        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        Text(cabinText("A host can see your IP address and the request. This version keeps access across data refreshes. Always allows future versions too.",
                                       "通信先にはIPアドレスとリクエスト内容が伝わります。この版への許可はデータの更新後も続きます。常に許可すると次の版にも適用されます。",
                                       "主机可以看到你的 IP 地址和请求内容。此版本的权限在数据更新后保留。始终允许还会授权未来版本。",
                                       "主機可以看到你的 IP 位址和要求內容。此版本的權限在資料更新後保留。始終允許也會授權未來版本。"))
                            .font(.callout).foregroundStyle(.white.opacity(0.85))
                        Label(answerHint, systemImage: bus.widgetVoiceStatus == .listening ? "mic.fill" : "hand.tap")
                            .font(.callout.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("content.answerStatus")
                        Button(cabinText("Allow this version", "この版だけ許可", "允许此版本", "允許此版本")) { model.choose(.revision, for: prompt) }
                            .buttonStyle(CabinPill(wrap: true)).accessibilityIdentifier("content.allow.once")
                        Button(cabinText("Always allow", "常に許可", "始终允许", "始終允許")) { model.choose(.remember, for: prompt) }
                            .buttonStyle(CabinPill(primary: false, wrap: true)).accessibilityIdentifier("content.allow.always")
                        RoomActionPair {
                            Button(cabinText("Decline", "拒否", "拒绝", "拒絕")) { model.choose(.decline, for: prompt) }
                                .buttonStyle(CabinPill(primary: false, wrap: true)).accessibilityIdentifier("content.decline")
                            Button(cabinText("Later", "あとで", "稍后", "稍後")) { model.later(prompt) }
                                .buttonStyle(.plain).frame(minHeight: 44).padding(.horizontal)
                                .accessibilityIdentifier("content.later")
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
    if values.isEmpty { return cabinText("Every day", "毎日", "每天", "每天") }
    return values.map { PanelNotice.weekday($0, short: true) }.joined(separator: " · ")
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
                TextField(cabinText("Widget name", "ウィジェット名", "小组件名称", "小工具名稱"), text: $name)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .disabled(original != nil)
                    .accessibilityIdentifier("content.notice.name")
                TextField(cabinText("What should Muse prepare?", "Museに依頼する内容",
                        "希望 Muse 准备什么？", "希望 Muse 準備什麼？"), text: $request, axis: .vertical)
                    .lineLimit(3...7)
                    .accessibilityIdentifier("content.notice.request")
                Text("\(request.count) / 600").foregroundStyle(.secondary).monospacedDigit()
            } footer: {
                Text(cabinText("Use a unique schedule name of 1–32 letters a–z, digits, hyphens or underscores. It identifies the matching widget. Your request will be sent to Muse automatically.",
                               "予約名は半角英数字・ハイフン・下線を1〜32文字で入力してください。同じ名前のウィジェットを更新します。依頼内容は自動的にMuseへ送られます。",
                               "请输入唯一的计划名称。可使用 a–z、数字、连字符或下划线，共 1 至 32 个字符。名称用于匹配小组件。系统会自动向 Muse 发送请求。",
                               "請輸入唯一的排程名稱。可使用 a–z、數字、連字號或底線，共 1 至 32 個字元。名稱用於配對小工具。系統會自動向 Muse 傳送要求。"))
            }
            Section {
                DatePicker(cabinText("Start", "開始", "开始", "開始"), selection: $start, displayedComponents: .hourAndMinute)
                    .environment(\.timeZone, zone)
                DatePicker(cabinText("End", "終了", "结束", "結束"), selection: $end, displayedComponents: .hourAndMinute)
                    .environment(\.timeZone, zone)
                DisclosureGroup(localizedDays(weekdays.sorted())) {
                    ForEach(1...7, id: \.self) { index in
                        Toggle(PanelNotice.weekday(index), isOn: Binding(
                            get: { weekdays.contains(index) }, set: { value in
                                if value { weekdays.insert(index) } else { weekdays.remove(index) }
                            }))
                            .accessibilityIdentifier("content.notice.day.\(index)")
                    }
                }
                Picker(cabinText("Side", "表示位置", "位置", "位置"), selection: $side) {
                    Text(cabinText("Left", "左", "左侧", "左側")).tag("left")
                    Text(cabinText("Right", "右", "右侧", "右側")).tag("right")
                }
                Picker(cabinText("Height", "高さ", "高度", "高度"), selection: $size) {
                    Text(cabinText("Card", "カード", "卡片", "卡片")).tag("card")
                    Text(cabinText("Full", "全面", "全高", "全高")).tag("full")
                }
            } footer: {
                Text(cabinText("Uses local time. Use different start and end times. Leave all weekdays off to repeat every day.",
                               "現地時刻を使います。開始と終了には異なる時刻を設定してください。曜日を選ばない場合は毎日繰り返します。",
                               "使用当地时间。开始和结束时间不能相同。不选星期几则每天重复。", "使用當地時間。開始和結束時間不可相同。不選星期幾則每天重複。"))
            }
            Section {
                Button(cabinText("Save schedule", "予約を保存", "保存计划", "儲存排程")) { save() }
                    .disabled(!canSave)
                    .accessibilityIdentifier("content.notice.save")
                if failure {
                    Text(cabinText("The schedule changed or couldn’t be saved. Reopen it to try again.",
                                   "予約が変更されたか保存できませんでした。開き直してお試しください。", "计划已更改或无法保存。请重新打开后再试。", "排程已更改或無法儲存。請重新開啟後再試。"))
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle(cabinText("Preparation schedule", "更新予約", "更新计划", "更新排程"))
    }

    private func save() {
        guard canSave, model.available else { return }
        var fields: RoomCommand.Object = ["name": name, "request": request, "side": side, "size": size,
                                           "time": time(start), "until": time(end)]
        if !weekdays.isEmpty { fields["days"] = PanelNotice.dayList(weekdays.sorted()) }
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
