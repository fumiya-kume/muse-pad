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

    var needsReview: Bool {
        !finished || uncertain != nil || (accepted > 0 && remaining > 0)
    }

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

/// This identifies a visit for generic help only. It contains no file,
/// destination, operation or authorization that can be resumed.
@MainActor struct LinkRecordingVisit {
    let owner: String
    let session: UUID
    private let previousReceipt: UUID?

    init(owner: String, in room: RoomController) {
        self.owner = owner
        session = room.accessSession
        previousReceipt = room.bus.recordingNotice?.id
    }

    func sameSettings(in room: RoomController) -> Bool {
        guard session == room.accessSession, owner == room.bus.link.verifiedMediaOwner,
              room.settingsAllowed, let route = room.overlay, room.destination(for: route) == .settings
        else { return false }
        return true
    }

    enum End { case cancelled, interrupted, submitted }

    func retained(after end: End, in room: RoomController) -> Self? {
        guard end == .interrupted, sameSettings(in: room),
              room.bus.recordingNotice?.id == previousReceipt,
              room.bus.recordingNotice?.needsReview != true else { return nil }
        return self
    }
}

enum LinkRecordingGuidance: Equatable {
    case phone, reconnect, destination, interrupted

    @MainActor static func visible(in room: RoomController) -> Bool {
        let bus = room.bus
        guard room.foreground, room.settingsAllowed, let route = room.overlay,
              room.destination(for: route) == .settings, let owner = bus.link.verifiedMediaOwner,
              bus.conditions.owner == owner, bus.conditions.modal, bus.conditions.authorized, bus.conditions.foreground,
              !bus.phoneBusy, !bus.conditions.phoneBusy, !bus.phoneCardVisible, !bus.phonePromptVisible,
              !bus.trainingVisible, !bus.browserVisible, bus.spokenPromptID == nil else { return false }
        return true
    }

    @MainActor static func current(in room: RoomController, interrupted: LinkRecordingVisit? = nil) -> Self? {
        guard visible(in: room) else { return nil }
        let bus = room.bus
        // Connection help remains safe if a receipt is hidden by the phone
        // requirement. Never infer delivery from loss of the connection.
        if !bus.chatAllowed { return .phone }
        if bus.link.status != .ready { return .reconnect }
        if bus.link.chatStorage != .ready { return .destination }
        guard !bus.link.sending, interrupted?.retained(after: .interrupted, in: room) != nil else { return nil }
        return .interrupted
    }

    func message(in language: CabinLanguage = .current) -> String {
        switch self {
        case .phone:
            return language.select(
                "File selection is paused. Open Settings → Phone. If an iPhone is required, allow presence on the registered iPhone and reconnect it on this iPad.",
                "会話が停止中のためファイルを選べません。「設定」→「スマートフォン」を開いてください。iPhoneが必要な場合は、登録したiPhoneで在席確認を許可し、このiPadで再接続してください。",
                "对话已暂停，暂时无法选择文件。请打开“设置”→“手机”。如果需要 iPhone，请在已配对的 iPhone 上允许确认在附近，然后在这台 iPad 上重新连接。",
                "對話已暫停，暫時無法選擇檔案。請開啟「設定」→「手機」。如果需要 iPhone，請在已配對的 iPhone 上允許確認在附近，然後在這部 iPad 上重新連線。")
        case .reconnect:
            return language.select(
                "File selection needs a connection to Muse. Go back to Settings and choose Reconnect.",
                "ファイルを選ぶにはMuseとの接続が必要です。「設定」に戻り、「再接続」を選んでください。",
                "选择文件需要连接 Muse。请返回“设置”，选择“重新连接”。",
                "選擇檔案需要連線至 Muse。請返回「設定」，選擇「重新連線」。")
        case .destination:
            return language.select(
                "Check Settings → Chat destination before choosing a recording.",
                "通話記録を選ぶ前に「設定」→「会話の保存先」を確認してください。",
                "选择录音前，请检查“设置”→“对话目标”。", "選擇錄音前，請檢查「設定」→「對話目標」。")
        case .interrupted:
            return language.select(
                "File selection was interrupted. Nothing from this selection was sent. Check Settings → Chat destination, then verify your identity and choose the files again.",
                "ファイルの選択が中断されました。今回の選択分は送信していません。「設定」→「会話の保存先」を確認し、本人確認をしてファイルを選び直してください。",
                "文件选择已中断。本次所选文件均未发送。请检查“设置”→“对话目标”，验证身份后重新选择文件。",
                "檔案選擇已中斷。本次所選檔案均未傳送。請檢查「設定」→「對話目標」，驗證身分後重新選擇檔案。")
        }
    }
}

/// Start observing the connection at the original tap, before either the
/// conversion question or device-owner verification. A restored connection
/// cannot turn an answer to the old question into permission to open Files.
@MainActor final class LinkRecordingChoice {
    let visit: LinkRecordingVisit
    var owner: String { visit.owner }
    private let access: LinkTransferAccess
    private let protection: UUID
    private weak var room: RoomController?
    private var used = false
    private var cancelled = false
    private(set) var accessChanged = false

    init(in room: RoomController, observing access: LinkTransferAccess) throws {
        guard let owner = room.bus.link.verifiedMediaOwner else {
            access.invalidate()
            throw LinkFailure.refused
        }
        visit = LinkRecordingVisit(owner: owner, in: room)
        self.room = room
        self.access = access
        protection = room.protection.revision
        guard current else { cancel(); throw LinkFailure.refused }
    }

    private var current: Bool {
        guard let room, !Task.isCancelled, visit.sameSettings(in: room),
              room.protection.revision == protection, room.foreground, room.settingsAllowed,
              room.bus.link.verifiedMediaOwner == owner, room.bus.chatAllowed,
              !room.bus.link.sending, room.bus.recordingNotice?.finished != false else { return false }
        return access.permits()
    }

    func verify() async -> LinkTransferAccess? {
        guard !used else { return nil }
        used = true
        guard current else { accessChanged = !Task.isCancelled; cancel(); return nil }
        let allowed = await room?.bus.authorizeOwner?() == true
        guard current else { accessChanged = !cancelled && !Task.isCancelled; cancel(); return nil }
        guard allowed else { cancel(); return nil }
        return access
    }

    func cancel() {
        cancelled = true
        used = true
        access.invalidate()
    }
}

/// This route is advice only. A settings change never starts an import.
struct LinkRecordingPasscodeHelp: View {
    var language: CabinLanguage = .current

    @MainActor static func needed(in room: RoomController) -> Bool {
        let bus = room.bus
        return !bus.passcodeSet && !room.verifiedOwner && LinkRecordingGuidance.visible(in: room) &&
            bus.chatAllowed && bus.link.status == .ready &&
            bus.link.chatStorage == .ready && bus.recordingNotice?.needsReview != true
    }

    var steps: String {
        language.select(
            "Go back to Settings. Under System, choose Set a passcode and save a 4–8 digit code. Close Settings, then reopen and unlock it. Once Muse reconnects, go to Send a file › Share an approved call recording. Choose the files again and review the chat before sending.",
            "設定に戻り、「システム」の「パスコードを設定」で4〜8桁の数字を保存します。設定を閉じ、もう一度開いてロックを解除します。Museに再接続したら「ファイルを送る」›「許可済みの通話記録を提出」でファイルを選び直し、送信前に会話先を確認してください。",
            "返回“设置”，在“系统”中选择“设置密码”，保存 4 至 8 位数字密码。关闭设置，再重新打开并解锁。Muse 重新连接后，前往“发送文件”›“分享已获许可的通话录音”，重新选择文件，发送前核对目标对话。",
            "返回「設定」，在「系統」中選擇「設定密碼」，儲存 4 至 8 位數字密碼。關閉設定，再重新開啟並解鎖。Muse 重新連線後，前往「傳送檔案」›「分享已獲許可的通話錄音」，重新選擇檔案，並在傳送前核對對話。")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(language.select("If iPad verification interrupts the connection", "iPadの本人確認で接続が切れる場合",
                                 "如果 iPad 身份验证导致连接中断", "如果 iPad 身分驗證造成連線中斷"))
                .font(.headline).accessibilityAddTraits(.isHeader)
            Text(verbatim: steps).font(.callout)
                .accessibilityIdentifier("recording.passcodeHelp")
        }
        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor struct LinkRecordingScreen: View {
    @ObservedObject var bus: RoomBus
    let link: MuseLink
    @EnvironmentObject private var room: RoomController
    @State private var choosing = false
    @State private var confirmConversion = false
    @State private var conversionChoice: LinkRecordingChoice?
    @State private var converting = false
    @State private var progress: Int?
    @State private var sourceName: String?
    @State private var selectionAccess: LinkTransferAccess?
    @State private var preparing: LinkRecordingVisit?
    @State private var interrupted: LinkRecordingVisit?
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
        return selectionAccess?.revoked == false && owner == bus.link.verifiedMediaOwner && owner == bus.conditions.owner &&
            room.foreground && room.settingsAllowed && bus.chatAllowed && !bus.phoneBusy && !bus.phoneCardVisible
    }

    private var recordingForm: some View {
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
            if let guidance = LinkRecordingGuidance.current(in: room, interrupted: interrupted) {
                Section {
                    Text(verbatim: guidance.message())
                        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("recording.guidance")
                }
            }
            if selectionVisible {
                if let review { contents(review) }
                else if progress == nil { editing.disabled(operation != nil || bus.recordingNotice?.finished == false) }
                if !status.isEmpty { Text(status) }
                if let progress {
                    ProgressView(value: Double(progress), total: 100) {
                        Text(cabinText("Converting on this iPad", "このiPadで変換中", "正在此 iPad 上转换", "正在這部 iPad 上轉換"))
                    } currentValueLabel: {
                        Text(verbatim: "\(progress)%").monospacedDigit()
                    }.accessibilityIdentifier("recording.converting")
                } else if operation != nil { ProgressView() }
                if review == nil && (operation != nil || !parts.isEmpty) {
                    Button(cabinText("Cancel and discard selection", "取消して選択を破棄", "取消并清除所选文件", "取消並清除所選檔案"), role: .cancel) { clear() }
                }
            }
        }
        .navigationTitle(cabinText("Call recording", "通話記録の提出", "提交通话录音", "提交通話錄音"))
        .privacySensitive()
        .alert(cabinText("Convert a recording on this iPad?", "このiPadで通話記録を変換しますか？",
                         "在此 iPad 上转换录音？", "要在這部 iPad 上轉換錄音嗎？"),
               isPresented: $confirmConversion, presenting: conversionChoice) { choice in
            Button(cabinText("I have permission. Choose file", "許可を得たファイルを選ぶ",
                             "我已获许可，选择文件", "我已獲許可，選擇檔案")) {
                guard choice === conversionChoice else { return }
                conversionChoice = nil
                choose(choice, convert: true)
            }
            Button(cabinText("Cancel", "キャンセル", "取消", "取消"), role: .cancel) {
                choice.cancel()
                if choice === conversionChoice { conversionChoice = nil }
            }
        } message: { _ in
            Text(cabinText(
                "Only choose audio both parties have agreed you may use. MusePad will convert the file to mono Ogg Opus in memory and split it into parts. You can review or discard them before sending.",
                "双方から使用の許可を得た音声だけを選んでください。端末のメモリ内でモノラルのOgg Opusに変換・分割します。送信前に内容を確認し、破棄することもできます。",
                "请仅选择双方均同意使用的音频。MusePad 将在本机内存中转换为单声道 Ogg Opus 并分段。发送前可检查或舍弃片段。",
                "請只選擇雙方均同意使用的音訊。MusePad 會在本機記憶體中轉為單聲道 Ogg Opus 並分段。傳送前可以檢查或捨棄片段。"))
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: converting ? [.mpeg4Audio, .wav] : [.data],
                      allowsMultipleSelection: !converting) { [id = attempt, access = selectionAccess] result in
            guard id == attempt, let access, access === selectionAccess, operation == nil else { return }
            guard let urls = try? result.get(), !urls.isEmpty else { clear(); return }
            guard selectionVisible, owner != nil, access.permits() else { clear(.interrupted); return }
            load(urls, access: access, convert: converting)
        } onCancellation: { [id = attempt, access = selectionAccess] in
            guard id == attempt, let access, access === selectionAccess, operation == nil else { return }
            clear()
        }
    }

    var body: some View {
        recordingForm
            .onChange(of: parts.map(\.id)) { _, _ in permitted = false }
            .onChange(of: duration) { _, _ in permitted = false }
            .onChange(of: start) { _, _ in permitted = false }
            .onChange(of: bus.link.owner) { _, _ in clear() }
            .onChange(of: bus.link.verifiedMediaOwner) { _, _ in clear() }
            .onChange(of: room.accessSession) { _, _ in clear() }
            .onChange(of: bus.conditions.foreground) { _, active in if !active { clear(.interrupted) } }
            .onChange(of: bus.conditions.authorized) { _, active in
                if !active { clear(room.foreground ? .cancelled : .interrupted) }
            }
            .onChange(of: bus.chatPermissionRevision) { _, _ in clear(.interrupted) }
            .onChange(of: bus.link.status) { _, state in if state != .ready { clear(.interrupted) } }
            .onChange(of: bus.link.selectionID) { _, _ in clear(.interrupted) }
            .onChange(of: bus.link.selection) { _, _ in clear(.interrupted) }
            .onChange(of: bus.link.chatGeneration) { _, _ in clear(.interrupted) }
            .onChange(of: selectionAccess?.revoked) { _, revoked in if revoked == true { clear(.interrupted) } }
            .onDisappear { clear() }
    }

    private var minimumSeconds: Int {
        let samples = parts.reduce(0) { $0 + $1.samples }
        return (samples + LinkOggOpus.rate - 1) / LinkOggOpus.rate
    }

    private var limitsText: String {
        cabinText("Use only the first 64 minutes of one call. Select one M4A or WAV up to 1 GiB for automatic splitting, or select existing Ogg Opus parts in order. Each submitted part must fit 8 minutes and 2 MiB, with up to 128 parts and 32 MiB total. Originals stay unchanged. MusePad cannot record system calls or read the system call log.",
                  "同じ通話の最初の64分以内が対象です。自動分割するM4AかWAVを1件（1 GiBまで）、または既存のOgg Opusを順番に選びます。提出は1件8分・2 MiBまで、合計128件・32 MiBまでです。元のファイルは変更しません。電話の録音やシステムの通話履歴の読み取りはできません。",
                  "仅限同一次通话的前 64 分钟。选择一个不超过 1 GiB 的 M4A 或 WAV 自动分段，或按顺序选择已有的 Ogg Opus 片段。提交的每段不超过 8 分钟、2 MiB，总计最多 128 段、32 MiB。原文件不会改变。MusePad 无法录制系统电话或读取系统通话记录。",
                  "僅限同一次通話的前 64 分鐘。選擇一個不超過 1 GiB 的 M4A 或 WAV 自動分段，或依序選擇現有的 Ogg Opus 片段。提交的每段不超過 8 分鐘、2 MiB，合計最多 128 段、32 MiB。原始檔案不會改變。MusePad 無法錄製系統電話或讀取系統通話記錄。")
    }

    @ViewBuilder private var fileSharingNotice: some View {
        if let sourceName {
            LabeledContent(cabinText("Original on this iPad", "端末内の元ファイル", "本机原文件", "本機原始檔案")) {
                Text(verbatim: sourceName)
            }
            Text(cabinText(
                "For M4A or WAV, MusePad sends the listed mono Ogg Opus parts only. The original file and its name aren’t sent.",
                "M4A・WAVから変換した一覧のモノラルOgg Opusだけを送ります。元のファイルやその名前は送りません。",
                "仅发送由 M4A 或 WAV 转换而成的所列单声道 Ogg Opus 片段。不会发送原文件及其名称。",
                "只傳送由 M4A 或 WAV 轉換而成的所列單聲道 Ogg Opus 片段。不會傳送原始檔案及其名稱。"))
                .font(.footnote).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
        } else if !parts.isEmpty || review != nil {
            Text(cabinText(
                "Each existing Ogg Opus file is sent in full, including any embedded descriptions or images. Check the files before sharing.",
                "既存のOgg Opusは、埋め込まれた説明文や画像も含めてファイルごと送ります。共有前に内容をご確認ください。",
                "已有的 Ogg Opus 文件会完整发送，包括其中可能嵌入的说明或图片。请在分享前检查文件内容。",
                "現有的 Ogg Opus 檔案會完整傳送，包含其中可能嵌入的說明或圖片。請在分享前檢查檔案內容。"))
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var mayChoose: Bool {
        bus.chatAllowed && room.settingsAllowed && bus.link.status == .ready &&
            bus.link.chatStorage == .ready && !bus.link.sending
    }

    @ViewBuilder private var editing: some View {
        if owner == nil, LinkRecordingPasscodeHelp.needed(in: room) {
            Section { LinkRecordingPasscodeHelp() }
        }
        Section {
            Button(cabinText("Verify and convert an M4A or WAV", "本人確認してM4A・WAVを変換",
                             "验证身份并转换 M4A 或 WAV", "驗證身分並轉換 M4A 或 WAV")) { requestSelection(convert: true) }
                .disabled(!mayChoose)
                .accessibilityIdentifier("recording.convert")
            Button(cabinText("Verify and choose Ogg Opus files", "本人確認してOgg Opusを選ぶ",
                             "验证身份并选择 Ogg Opus 文件", "驗證身分並選擇 Ogg Opus 檔案")) { requestSelection(convert: false) }
                .disabled(!mayChoose)
                .accessibilityIdentifier("recording.ogg")
            fileSharingNotice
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
                    Button(role: .destructive) {
                        parts.removeAll { $0.id == row.id }
                        if parts.isEmpty { clear() }
                    } label: {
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
            fileSharingNotice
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

    private func requestSelection(convert: Bool) {
        guard mayChoose, operation == nil, !choosing, review == nil, conversionChoice == nil else { return }
        do {
            let chat = try link.chats.destination()
            let access = try link.transferAccess(.chat(chat, ""), in: room)
            let choice = try LinkRecordingChoice(in: room, observing: access)
            interrupted = nil
            if convert {
                conversionChoice = choice
                confirmConversion = true
            } else {
                choose(choice, convert: false)
            }
        } catch {
            status = cabinText("Check the connection and chat.", "接続と会話先を確認してください。", "请检查连接和目标对话。", "請檢查連線和目標對話。")
        }
    }

    private func choose(_ choice: LinkRecordingChoice, convert: Bool) {
        clear()
        preparing = choice.visit
        let id = attempt
        operation = Task { @MainActor in
            defer { if attempt == id { operation = nil } }
            guard let access = await choice.verify(), !Task.isCancelled, attempt == id, access.permits() else {
                choice.cancel()
                if attempt == id {
                    if choice.accessChanged { clear(.interrupted); return }
                    clear()
                    status = cabinText("Verification did not finish. No files were selected.",
                                       "本人確認が完了しなかったため、ファイルは選択されていません。",
                                       "身份验证未完成，未选择文件。", "身分驗證未完成，未選擇檔案。")
                }
                return
            }
            selectionAccess = access
            owner = choice.owner
            converting = convert
            choosing = true
        }
    }

    private func load(_ urls: [URL], access: LinkTransferAccess, convert: Bool) {
        let id = attempt
        operation = Task { @MainActor in
            defer {
                if attempt == id {
                    operation = nil
                    progress = nil
                }
            }
            do {
                guard !urls.isEmpty, urls.count <= LinkRecordingLimits.files else { throw LinkFailure.tooLarge }
                var selected: [LinkRecordingPart] = []
                if convert {
                    guard urls.count == 1, let url = urls.first else { throw LinkFailure.invalid }
                    selected = try await LinkRecordingConversion.read(url) { value in
                        guard !Task.isCancelled, attempt == id, access === selectionAccess, access.permits(),
                              selectionVisible, !bus.link.sending else { return false }
                        let percent = Int(100 * value)
                        if progress != percent { progress = percent }
                        return true
                    }
                } else {
                    var limits = LinkRecordingLimits()
                    for url in urls {
                        try Task.checkCancellation()
                        guard attempt == id, access.permits() else { throw LinkFailure.refused }
                        let file = try await LinkRecordingPart.read(url, maximum: min(LinkRecordingLimits.part, limits.remaining))
                        try limits.include(file)
                        selected.append(file)
                    }
                }
                try Task.checkCancellation()
                guard attempt == id, access === selectionAccess, access.permits(), selectionVisible,
                      owner != nil, owner == bus.link.verifiedMediaOwner else { throw LinkFailure.refused }
                sourceName = convert ? urls.first?.lastPathComponent : nil
                parts = selected
                status = ""
            } catch {
                guard attempt == id else { return }
                if !access.permits() || (error as? LinkFailure) == .refused {
                    clear(.interrupted)
                    return
                }
                clear()
                if error is CancellationError { return }
                if (error as? LinkFailure) == .storage {
                    status = cabinText("This file could not be opened. Check access in Files and choose it again.",
                                       "ファイルを開けません。「ファイル」でアクセスを確認し、選び直してください。",
                                       "无法打开文件。请在“文件”中检查访问权限并重新选择。",
                                       "無法開啟檔案。請在「檔案」中檢查取用權限並重新選擇。")
                } else if convert, (error as? LinkFailure) == .unavailable {
                    status = cabinText("This iPad could not convert the audio. You can still choose existing Ogg Opus parts.",
                                       "このiPadで音声を変換できませんでした。既存のOgg Opusを選ぶ方法もあります。",
                                       "此 iPad 无法转换音频。仍可选择已有的 Ogg Opus 片段。",
                                       "這部 iPad 無法轉換音訊。仍可選擇現有的 Ogg Opus 片段。")
                } else if convert {
                    status = cabinText("Choose an unprotected M4A or WAV with one mono or stereo audio track at 8–96 kHz. Check its length and size.",
                                       "保護されていない、音声1トラック（モノラルまたはステレオ、8〜96 kHz）のM4A・WAVを選び、長さと容量も確認してください。",
                                       "请选择未受保护的 M4A 或 WAV，需为单条单声道或立体声音轨，采样率 8–96 kHz。请检查时长和大小。",
                                       "請選擇未受保護的 M4A 或 WAV，需為單條單聲道或立體聲音軌，取樣率 8–96 kHz。請檢查長度和大小。")
                } else {
                    status = cabinText("Nothing was selected. Check the format, length and size of each file and the totals.",
                                       "選択を取りやめました。各ファイルの形式・長さ・容量と全体の合計を確認してください。",
                                       "未选择任何文件。请检查各文件的格式、时长、大小及合计。",
                                       "未選取任何檔案。請檢查各檔案的格式、長度、大小及總計。")
                }
            }
        }
    }

    private func prepare() {
        guard permitted, operation == nil, let seconds = Int(duration) else { return }
        guard let owner, owner == bus.link.verifiedMediaOwner, let access = selectionAccess,
              access.permits() else { clear(.interrupted); return }
        do {
            let chat = try link.chats.destination()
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
            clear()
        })
        guard operation != nil else { clear(.interrupted); return }
        // From this point only the receipt may describe delivery, even if
        // the first upload has not yet left the iPad.
        interrupted = preparing?.retained(after: .submitted, in: room)
        preparing = nil
    }

    private func revokeReview() {
        if review != nil { clear() }
    }

    private func clear(_ reason: LinkRecordingVisit.End = .cancelled) {
        // Multiple observations can describe the same interruption. Keep
        // only its generic guidance, never the review, grant, or a URL.
        let visit = conversionChoice?.visit ?? preparing ?? interrupted
        interrupted = visit?.retained(after: reason, in: room)
        preparing = nil
        attempt = UUID()
        operation?.cancel()
        operation = nil
        review?.revoke()
        review = nil
        selectionAccess?.invalidate()
        selectionAccess = nil
        progress = nil
        sourceName = nil
        converting = false
        confirmConversion = false
        conversionChoice?.cancel()
        conversionChoice = nil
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
