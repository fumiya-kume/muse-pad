#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

@MainActor struct LinkRecordingScreen: View {
    @ObservedObject var bus: RoomBus
    let link: MuseLink
    @EnvironmentObject private var room: RoomController
    @State private var choosing = false
    @State private var parts: [LinkRecordingPart] = []
    @State private var start = Date()
    @State private var duration = ""
    @State private var permitted = false
    @State private var owner: String?
    @State private var operation: Task<Void, Never>?
    @State private var review: LinkRecordingReview?
    @State private var status = ""
    @State private var attempt = UUID()

    var body: some View {
        Form {
            if let review { contents(review) }
            else { editing.disabled(operation != nil) }
            if !status.isEmpty { Text(status) }
            if operation != nil { ProgressView() }
            if review == nil && (operation != nil || !parts.isEmpty) {
                Button(cabinText("Cancel and discard selection", "取消して選択を破棄", "取消并清除所选文件", "取消並清除所選檔案"), role: .cancel) { clear() }
            }
        }
        .navigationTitle(cabinText("Call recording", "通話記録の提出", "提交通话录音", "提交通話錄音"))
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            guard let urls = try? result.get(), !urls.isEmpty, owner != nil,
                  owner == bus.link.verifiedMediaOwner, room.settingsAllowed, room.foreground else { return }
            load(urls)
        }
        .onChange(of: parts.map(\.id)) { _, _ in permitted = false }
        .onChange(of: duration) { _, _ in permitted = false }
        .onChange(of: start) { _, _ in permitted = false }
        .onChange(of: bus.link.owner) { _, _ in clear() }
        .onChange(of: bus.conditions.foreground) { _, active in if !active && owner != nil { clear() } }
        .onChange(of: bus.conditions.authorized) { _, active in if !active && owner != nil { clear() } }
        .onChange(of: bus.chatPermissionRevision) { _, _ in clear() }
        .onChange(of: bus.link.status) { _, state in if state != .ready { revokeReview() } }
        .onChange(of: bus.link.selectionID) { _, _ in revokeReview() }
        .onChange(of: bus.link.selection) { _, _ in revokeReview() }
        .onDisappear { clear() }
    }

    private var minimumSeconds: Int {
        let samples = parts.reduce(0) { $0 + $1.samples }
        return (samples + LinkOggOpus.rate - 1) / LinkOggOpus.rate
    }

    private var limitsText: String {
        cabinText("Select existing Ogg Opus files from the first 64 minutes of one call, in order. Each file may be up to 8 minutes and 2 MiB. Up to 128 files and 32 MiB in total. MusePad leaves your originals intact and cannot record phone calls or read system call history.",
                  "同じ通話の最初の64分以内に収まる既存のOgg Opus音声を順番に選んでください。1件8分・2 MiBまで、合計128件・32 MiBまでです。元のファイルは変更しません。MusePadは電話の録音やシステムの通話履歴の読み取りはできません。",
                  "请按顺序选择同一次通话前 64 分钟内已有的 Ogg Opus 音频。每个文件不超过 8 分钟和 2 MiB，合计不超过 128 个文件和 32 MiB。MusePad 不会改动原文件，也无法录制电话通话或读取系统通话记录。",
                  "請依序選擇同一次通話前 64 分鐘內已有的 Ogg Opus 音訊。每個檔案不超過 8 分鐘和 2 MiB，合計不超過 128 個檔案和 32 MiB。MusePad 不會改動原始檔案，也無法錄製電話通話或讀取系統通話記錄。")
    }

    @ViewBuilder private var editing: some View {
        Section {
            Button(cabinText("Verify and choose files", "本人確認してファイルを選ぶ", "验证身份并选择文件", "驗證身分並選擇檔案"), action: choose)
                .disabled(!bus.chatAllowed || !room.settingsAllowed || bus.link.status != .ready)
            ForEach(Array(parts.enumerated()), id: \.element.id) { index, part in
                HStack {
                    VStack(alignment: .leading) {
                        Text("\(index + 1). " + part.source.name)
                        Text(part.length + " · " + CabinLanguage.current.byteCount(part.source.bytes.count)).font(.caption.monospacedDigit())
                    }
                    Spacer()
                    if index > 0 {
                        Button { parts.swapAt(index - 1, index) } label: { Image(systemName: "arrow.up") }
                            .accessibilityLabel(cabinText("Move up", "上へ移動", "上移", "上移")).buttonStyle(.borderless)
                    }
                    Button(role: .destructive) { parts.removeAll { $0.id == part.id } } label: {
                        Image(systemName: "minus.circle")
                    }.buttonStyle(.borderless).accessibilityLabel(cabinText("Remove", "一覧から外す", "移除", "移除"))
                }
            }
        } footer: {
            Text(limitsText)
        }
        Section {
            DatePicker(cabinText("Call started", "開始日時", "通话开始时间", "通話開始時間"), selection: $start, in: ...Date.now)
            TextField(cabinText("Total duration in seconds", "通話全体の長さ（秒）", "总时长（秒）", "總長度（秒）"), text: $duration)
                .keyboardType(.numberPad)
            if !parts.isEmpty {
                Text(cabinText("Enter at least \(minimumSeconds) seconds to cover the selected files. Round up to a whole second.",
                               "選択分を含む通話全体の長さを、端数を切り上げて\(minimumSeconds)秒以上で入力してください。",
                               "请输入包括所选文件在内的通话总时长，向上取整，至少 \(minimumSeconds) 秒。",
                               "請輸入包括所選檔案在內的通話總長度，無條件進位，至少 \(minimumSeconds) 秒。"))
                    .font(.footnote)
            }
            Toggle(cabinText("Both parties were informed and I have permission to share all selected parts. They are from the first 64 minutes of this call.",
                             "双方に知らせたうえで、選んだ全件の共有許可を得ています。すべて通話開始から64分以内の記録です。",
                             "双方均已知情，我已获得分享所有所选片段的许可。所有片段均来自此次通话的前 64 分钟。",
                             "雙方均已知情，我已取得分享所有選取片段的許可。所有片段均來自此次通話的前 64 分鐘。"), isOn: $permitted)
                .disabled(parts.isEmpty || (Int(duration) ?? 0) < minimumSeconds)
            Button(cabinText("Review this submission", "提出先と内容を確認", "核对提交内容", "核對提交內容"), action: prepare)
                .disabled(!permitted || parts.isEmpty || (Int(duration) ?? 0) < minimumSeconds || bus.link.sending ||
                          !bus.chatAllowed || bus.link.status != .ready || bus.link.chatStorage != .ready)
        }
    }

    @ViewBuilder private func contents(_ item: LinkRecordingReview) -> some View {
        Section {
            LabeledContent(cabinText("Recipient", "相手", "接收方", "接收者"), value: bus.link.name)
            LabeledContent(cabinText("Chat", "会話先", "对话", "對話"), value: item.destination.label)
            Text(cabinText("These files will be shared in this chat. We ask the recipient to delete copies after use. Remote deletion is not guaranteed and summaries may remain. Receiving a file does not confirm transcription.",
                           "この会話でファイルを共有し、使用後にコピーを削除するよう依頼します。送信先での削除は保証できず、要約が残る場合があります。受領されても文字起こしができるとは限りません。",
                           "文件会在此对话中分享，并请求接收方在使用后删除副本。无法保证远端删除，摘要也可能保留。接收文件并不代表能完成转写。",
                           "檔案會在此對話中分享，並請求接收者在使用後刪除副本。無法保證遠端刪除，摘要也可能保留。接收檔案並不代表能完成轉錄。"))
        } header: { Text(cabinText("Review before sending", "送信前の確認", "发送前核对", "傳送前核對")) }
        ForEach(item.documents.indices, id: \.self) { index in
            let document = item.documents[index]
            Section {
                Text(document.attachment.file ?? "").font(.headline)
                Text(CabinLanguage.current.byteCount(document.attachment.bytes.count) + " · audio/ogg").font(.caption.monospacedDigit())
                Text(document.note)
            }
        }
        Section {
            Button(cabinText("Send all parts once", "今回のみ全件送る", "仅本次发送所有片段", "僅本次傳送所有片段")) { submit(item) }
                .disabled(operation != nil)
            Button(cabinText("Cancel", "キャンセル", "取消", "取消"), role: .cancel) { revokeReview() }
        }
    }

    private func choose() {
        clear()
        let id = attempt
        let binding = bus.link.verifiedMediaOwner
        operation = Task { @MainActor in
            defer { if attempt == id { operation = nil } }
            guard let binding, await bus.authorizeOwner?() == true,
                  !Task.isCancelled, attempt == id, bus.link.verifiedMediaOwner == binding,
                  bus.chatAllowed, room.foreground, room.settingsAllowed else {
                if attempt == id { status = cabinText("Verify your identity first.", "先に本人確認を完了してください。", "请先验证身份。", "請先驗證身分。") }
                return
            }
            owner = binding
            choosing = true
        }
    }

    private func load(_ urls: [URL]) {
        let id = attempt
        operation = Task { @MainActor in
            defer { if attempt == id { operation = nil } }
            do {
                guard urls.count <= LinkRecordingLimits.files else { throw LinkFailure.tooLarge }
                var selected: [LinkRecordingPart] = []
                var limits = LinkRecordingLimits()
                for url in urls {
                    try Task.checkCancellation()
                    let file = try await LinkRecordingPart.read(url, maximum: min(LinkRecordingLimits.part, limits.remaining))
                    try limits.include(file)
                    selected.append(file)
                }
                guard !Task.isCancelled, id == attempt, room.foreground, room.settingsAllowed,
                      owner != nil, owner == bus.link.verifiedMediaOwner else { return }
                parts = selected
                status = ""
            } catch {
                if attempt == id {
                    status = cabinText("Nothing was selected. Check the format, length and size of each file and the totals. ",
                                       "選択を取りやめました。各ファイルの形式・長さ・容量と全体の合計を確認してください。",
                                       "未选择任何文件。请检查各文件的格式、时长、大小及合计。",
                                       "未選取任何檔案。請檢查各檔案的格式、長度、大小及總計。") + limitsText
                }
            }
        }
    }

    private func prepare() {
        guard permitted, let owner, owner == bus.link.verifiedMediaOwner, let seconds = Int(duration) else { return }
        do {
            let chat = try link.chats.destination()
            let access = try link.transferAccess(.chat(chat, ""), in: room)
            review = try LinkRecordingReview(parts: parts, date: start, seconds: seconds, owner: owner,
                                             destination: chat, client: link.chats.client(), access: access)
            status = ""
        } catch { status = cabinText("Check the connection and chat.", "接続と会話先を確認してください。", "请检查连接和目标对话。", "請檢查連線和目標對話。") }
    }

    private func submit(_ item: LinkRecordingReview) {
        guard item === review, operation == nil else { return }
        let id = attempt
        operation = Task { @MainActor in
            defer {
                if attempt == id {
                    operation = nil
                    review = nil
                    permitted = false
                    parts.removeAll()
                    duration = ""
                }
            }
            do {
                try await link.chats.shareRecording(item) { accepted in
                    if attempt == id { status = cabinText("Received \(accepted)/\(item.documents.count)", "受領 \(accepted)/\(item.documents.count)件",
                              "已接收 \(accepted)/\(item.documents.count) 个片段", "已接收 \(accepted)/\(item.documents.count) 個片段") }
                }
                if attempt == id {
                    status = cabinText("All \(item.accepted) parts received. Later processing is unconfirmed.",
                                       "\(item.accepted)件すべて受領されました。受領後の処理は未確認です。",
                              "全部 \(item.accepted) 个片段均已接收。后续处理尚未确认。", "全部 \(item.accepted) 個片段均已接收。後續處理尚未確認。")
                }
            } catch {
                guard attempt == id else { return }
                let pending = item.uncertain.map {
                    cabinText(" Part \($0) is unconfirmed. Check Muse before sharing again.",
                              " \($0)件目の受領は不明です。再提出の前にMuseで確認してください。",
                              "第 \($0) 个片段是否已接收尚不确定。再次分享前请先到 Muse 核对。", "第 \($0) 個片段是否已接收尚未確定。再次分享前請先到 Muse 核對。")
                } ?? ""
                status = cabinText("Received \(item.accepted). Not delivered \(item.remaining).",
                                   "受領 \(item.accepted)件、未達 \(item.remaining)件。",
                          "已接收 \(item.accepted) 个，未送达 \(item.remaining) 个。", "已接收 \(item.accepted) 個，未送達 \(item.remaining) 個。") + pending
            }
        }
    }

    private func revokeReview() {
        guard let review else { return }
        review.revoke()
        if operation != nil { operation?.cancel() }
        else { clear() }
    }

    private func clear() {
        attempt = UUID()
        operation?.cancel()
        operation = nil
        review?.revoke()
        review = nil
        parts = []
        owner = nil
        permitted = false
        choosing = false
        duration = ""
        status = ""
    }
}
#endif
