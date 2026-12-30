#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

/// A submission can outlive its settings sheet. Keep only counts and the
/// registration and request keys in the room, never files or send authority.
struct LinkRecordingNotice: Equatable {
    let id: UUID
    private let owner: String
    let total: Int
    let accepted: Int
    let uncertain: Int?
    let remaining: Int
    let finished: Bool

    @MainActor private init(_ item: LinkRecordingReview, finished: Bool) {
        id = item.id
        owner = item.owner
        total = item.count
        accepted = item.accepted
        uncertain = item.uncertain
        remaining = item.remaining
        self.finished = finished
    }

    @MainActor static func submit(
        _ item: LinkRecordingReview, in bus: RoomBus,
        send: @escaping @MainActor (_ progress: (Int) -> Void) async throws -> Void,
        completion: @escaping @MainActor () -> Void = {}
    ) -> Task<Void, Never>? {
        guard bus.recordingNotice?.finished != false, bus.link.verifiedMediaOwner == item.owner,
              !bus.link.sending, bus.chatAllowed, item.access.permits(), item.documents.count == item.count
        else { return nil }
        bus.recordingNotice = Self(item, finished: false)
        return Task { @MainActor in
            defer {
                // Even cancellation after a partial transfer owes a result.
                item.revoke()
                update(item, finished: true, in: bus)
                completion()
            }
            guard !Task.isCancelled, bus.recordingNotice?.id == item.id, item.access.permits() else { return }
            // The review tracks confirmed, uncertain and undelivered parts
            // separately, including when the transfer throws or is canceled.
            try? await send { _ in update(item, finished: false, in: bus) }
        }
    }

    @MainActor private static func update(_ item: LinkRecordingReview, finished: Bool, in bus: RoomBus) {
        // The view or phone permission may already be gone. A late completion
        // cannot restore a discarded registration or replace a newer result.
        guard let prior = bus.recordingNotice, !prior.finished, prior.id == item.id,
              prior.owner == bus.link.owner else { return }
        bus.recordingNotice = Self(item, finished: finished)
    }

    @MainActor static func current(in room: RoomController) -> Self? {
        let bus = room.bus
        guard let notice = bus.recordingNotice, notice.owner == bus.link.verifiedMediaOwner,
              bus.conditions.owner == notice.owner, room.foreground, room.settingsAllowed,
              let overlay = room.overlay, room.destination(for: overlay) == .settings,
              bus.conditions.foreground, bus.conditions.authorized, bus.conditions.modal, bus.chatAllowed,
              !bus.conditions.phoneBusy, !bus.phoneBusy, !bus.phoneCardVisible, !bus.phonePromptVisible,
              !bus.browserVisible, !bus.trainingVisible, bus.spokenPromptID == nil else { return nil }
        return notice
    }

    // The file picker and review route require a live connection. A finished
    // receipt is local and remains readable in the same authorized settings.
    @MainActor static func offlineResult(in room: RoomController) -> Self? {
        guard room.bus.link.waitingForService, let notice = current(in: room), notice.finished else { return nil }
        return notice
    }

    @MainActor func dismiss(in room: RoomController) {
        guard finished, Self.current(in: room) == self else { return }
        room.bus.recordingNotice = nil
    }

    func message(in language: CabinLanguage = .current) -> String {
        let parts = total == 1 ? "1 part" : "\(total) parts"
        if !finished {
            return language.select("Received \(accepted) of \(parts).", "全\(total)件中\(accepted)件を受領しました。",
                                   "已接收 \(accepted)/\(total) 个片段。", "已接收 \(accepted)/\(total) 個片段。")
        }
        if accepted == total && uncertain == nil {
            let received = total == 1 ? "1 part received." : "All \(total) parts received."
            return language.select(received + " Later processing is unconfirmed.",
                                   "\(total)件すべて受領されました。受領後の処理は未確認です。",
                                   "全部 \(total) 个片段均已接收。后续处理尚未确认。", "全部 \(total) 個片段均已接收。後續處理尚未確認。")
        }
        let counts = language.select(
            "Received \(accepted) of \(parts). \(remaining) did not arrive.",
            "全\(total)件のうち、受領\(accepted)件、未達\(remaining)件です。",
            "共 \(total) 个片段，已接收 \(accepted) 个，未送达 \(remaining) 个。",
            "共 \(total) 個片段，已接收 \(accepted) 個，未送達 \(remaining) 個。")
        guard let uncertain else { return counts }
        return counts + language.select(
            " Receipt of part \(uncertain) is unknown. Check Muse before sharing again.",
            "\(uncertain)件目の受領は不明です。再提出の前にMuseで確認してください。",
            "第 \(uncertain) 个片段是否已接收尚不确定。再次分享前请先到 Muse 核对。",
            "第 \(uncertain) 個片段是否已接收尚未確定。再次分享前請先到 Muse 核對。")
    }
}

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

    // Keep file bytes out of retained rows after a selection is revoked.
    private struct Row: Identifiable {
        let id: UUID
        let index: Int
        let name: String
        let detail: String
    }

    private var rows: [Row] {
        parts.enumerated().map { index, part in
            Row(id: part.id, index: index, name: part.source.name,
                detail: part.length + " · " + CabinLanguage.current.byteCount(part.source.bytes.count))
        }
    }

    private var selectionVisible: Bool {
        guard let owner else { return true }
        return owner == bus.link.verifiedMediaOwner && owner == bus.conditions.owner &&
            room.foreground && room.settingsAllowed && bus.chatAllowed && !bus.phoneBusy && !bus.phoneCardVisible
    }

    var body: some View {
        Form {
            if let notice = LinkRecordingNotice.current(in: room) {
                Section {
                    Text(verbatim: notice.message()).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("recording.receipt")
                    if notice.finished {
                        Button(cabinText("Dismiss", "閉じる", "关闭", "關閉")) { notice.dismiss(in: room) }
                            .accessibilityIdentifier("recording.dismissReceipt")
                    }
                } header: {
                    Text(notice.finished
                         ? cabinText("Last submission", "直近の提出結果", "上次提交结果", "最近一次提交結果")
                         : cabinText("Submission status", "提出状況", "提交状态", "提交狀態"))
                }
            }
            if selectionVisible {
                if let review { contents(review) }
                else { editing.disabled(operation != nil || bus.recordingNotice?.finished == false) }
                if !status.isEmpty { Text(status) }
                if operation != nil { ProgressView() }
                if review == nil && (operation != nil || !parts.isEmpty) {
                    Button(cabinText("Cancel and discard selection", "取消して選択を破棄", "取消并清除所选文件", "取消並清除所選檔案"), role: .cancel) { clear() }
                }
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
        .onChange(of: bus.link.verifiedMediaOwner) { _, current in
            if let owner, owner != current { clear() }
        }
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
            ForEach(rows) { row in
                HStack {
                    VStack(alignment: .leading) {
                        Text(verbatim: "\(row.index + 1). " + row.name)
                        Text(verbatim: row.detail).font(.caption.monospacedDigit())
                    }
                    Spacer()
                    if row.index > 0 {
                        Button {
                            guard parts.indices.contains(row.index), parts[row.index].id == row.id else { return }
                            parts.swapAt(row.index - 1, row.index)
                        } label: { Image(systemName: "arrow.up") }
                            .accessibilityLabel(cabinText("Move up", "上へ移動", "上移", "上移")).buttonStyle(.borderless)
                    }
                    Button(role: .destructive) { parts.removeAll { $0.id == row.id } } label: {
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
            // A deferred row may be evaluated after the review was revoked.
            if item.documents.indices.contains(index) {
                let name = item.documents[index].attachment.file ?? ""
                let size = item.documents[index].attachment.bytes.count
                let note = item.documents[index].note
                Section {
                    Text(verbatim: name).font(.headline)
                    Text(CabinLanguage.current.byteCount(size) + " · audio/ogg").font(.caption.monospacedDigit())
                    Text(verbatim: note)
                }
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
            // The review is now the sole owner of the selected files.
            parts.removeAll()
            status = ""
        } catch { status = cabinText("Check the connection and chat.", "接続と会話先を確認してください。", "请检查连接和目标对话。", "請檢查連線和目標對話。") }
    }

    private func submit(_ item: LinkRecordingReview) {
        guard item === review, operation == nil else { return }
        let id = attempt
        operation = LinkRecordingNotice.submit(item, in: bus, send: { progress in
            try await link.chats.shareRecording(item, progress: progress)
        }, completion: {
            guard attempt == id else { return }
            operation = nil
            review = nil
            owner = nil
            permitted = false
            duration = ""
            start = .now
        })
        if operation == nil { clear() }
    }

    private func revokeReview() {
        if review != nil { clear() }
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
        start = .now
        status = ""
    }
}
#endif
