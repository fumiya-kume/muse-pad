import Foundation

struct LinkTransferFile {
    let name: String
    let mime: String
    let bytes: Data

    static func validType(_ mime: String) -> Bool {
        mime.utf8.count <= 127 && mime.rangeOfCharacter(from: .controlCharacters) == nil &&
        mime.range(of: #"^[a-zA-Z0-9.+_-]+/[a-zA-Z0-9.+_-]+$"#, options: .regularExpression) != nil
    }

    init(name: String, mime: String, bytes: Data) throws {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 255,
              !name.contains("\\"), !name.contains("/"), !name.contains("\""),
              name.rangeOfCharacter(from: .controlCharacters) == nil, Self.validType(mime) else {
            throw LinkFailure.invalid
        }
        guard (1...33_554_432).contains(bytes.count) else { throw LinkFailure.tooLarge }
        self.name = name
        self.mime = mime
        self.bytes = bytes
    }
}

/// Approvals bind the bytes, original name, target, options, session and account.
/// Consume each on the first attempt, including an ambiguous transport failure.
@MainActor final class LinkTransferIntent {
    enum Target {
        case chat(LinkDestination, String)
        case workspace(String, overwrite: Bool)
    }
    let file: LinkTransferFile
    let target: Target
    let scope: String
    private weak var channel: LinkMultiplexer?
    private let access: LinkTransferAccess
    private var used = false
    private var granted = false

    init(file: LinkTransferFile, target: Target, scope: String, channel: LinkMultiplexer,
         access: LinkTransferAccess) throws {
        guard !channel.closed, access.permits() else { throw LinkFailure.refused }
        switch target {
        case .chat(_, let text):
            guard file.bytes.count <= 2_097_152, text.utf8.count <= 65_536 else { throw LinkFailure.tooLarge }
        case .workspace(let path, _):
            guard try LinkPaths.file(path) == path, path.hasPrefix("workspace/") else { throw LinkFailure.invalid }
        }
        self.file = file
        self.target = target
        self.scope = scope
        self.channel = channel
        self.access = access
    }

    func revoke() {
        used = true
        granted = false
        access.invalidate()
    }

    func consume(approved: Bool, owner: String, session: LinkMultiplexer,
                 current: LinkDestination?) throws -> Target {
        guard !used else { throw LinkFailure.refused }
        used = true
        guard approved, scope == owner, channel === session, !session.closed, access.permits() else {
            throw LinkFailure.refused
        }
        if case .chat(let room, _) = target, room != current { throw LinkFailure.refused }
        granted = true
        return target
    }

    /// The transport retains this check while queued and calls it again
    /// for each upload chunk and each encrypted envelope fragment.
    private func start(_ session: LinkMultiplexer) throws -> () -> Bool {
        guard granted, channel === session else { throw LinkFailure.refused }
        granted = false
        guard !session.closed, access.permits() else { throw LinkFailure.refused }
        return { [weak session, access] in session?.closed == false && access.permits() }
    }

    func sendChat(channel: LinkMultiplexer,
                  deliver: @MainActor (String, LinkAttachment, @escaping () -> Bool) async throws -> Void) async throws {
        guard case .chat(_, let text) = target else { throw LinkFailure.refused }
        let authorized = try start(channel)
        defer { revoke() }
        try Task.checkCancellation()
        let item = LinkAttachment(file: file.name, mime: file.mime, bytes: file.bytes)
        try await deliver(text, item, authorized)
        try Task.checkCancellation()
        guard authorized() else { throw LinkFailure.uncertain }
    }

    func upload(_ path: String, overwrite: Bool, channel: LinkMultiplexer) async throws {
        guard granted, self.channel === channel, case .workspace(let approved, let replace) = target,
              approved == path, replace == overwrite else { throw LinkFailure.refused }
        let authorized = try start(channel)
        defer { revoke() }
        try Task.checkCancellation()
        let request = try LinkPaths.upload(path, data: file.bytes, filename: file.name, mime: file.mime,
                                           approved: true, overwrite: overwrite)
        do {
            try Task.checkCancellation()
            let result = try await channel.request(request, timeout: 120, authorized: authorized)
            try Task.checkCancellation()
            guard authorized(), result.success else { throw LinkFailure.refused }
            if !result.body.isEmpty {
                let json = try result.checked()
                if let inner = json["result"] as? LinkObject, !LinkWire.validReply(inner) { throw LinkFailure.refused }
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw LinkFailure.uncertain }
    }
}

#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension LinkTransferFile {
    nonisolated static func read(_ url: URL, maximum: Int = 33_554_432) async throws -> LinkTransferFile {
        guard url.isFileURL, url.startAccessingSecurityScopedResource() else { throw LinkFailure.refused }
        defer { url.stopAccessingSecurityScopedResource() }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey, .contentTypeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize,
              size > 0, size <= maximum else { throw LinkFailure.tooLarge }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while let bytes = try handle.read(upToCount: 131_072), !bytes.isEmpty {
            try Task.checkCancellation()
            guard bytes.count <= size - data.count else { throw LinkFailure.invalid }
            data.append(bytes)
        }
        guard size == data.count else { throw LinkFailure.invalid }
        let mime = info.contentType?.preferredMIMEType ??
            UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return try LinkTransferFile(name: url.lastPathComponent, mime: mime, bytes: data)
    }
}

extension MuseLink {
    func installTransfer(_ bus: RoomBus) {
        bus.fileTransfer = { [weak self, weak bus] in
            guard let self, let bus else { return AnyView(EmptyView()) }
            return AnyView(NavigationLink {
                LinkFileScreen(bus: bus, link: self)
            } label: {
                Label(cabinText("Send a file", "ファイルを送る", "发送文件", "傳送檔案"), systemImage: "doc.badge.arrow.up")
            }.disabled(bus.link.status != .ready))
        }
    }

    func review(_ file: LinkTransferFile, target: LinkTransferIntent.Target,
                in room: RoomController) throws -> LinkTransferIntent {
        guard let registered, let scope else { throw LinkFailure.closed }
        let access = try transferAccess(target, in: room)
        return try LinkTransferIntent(file: file, target: target, scope: scope, channel: registered, access: access)
    }

    func transferAccess(_ target: LinkTransferIntent.Target, in room: RoomController) throws -> LinkTransferAccess {
        guard let registered, let scope, let bus, room.bus === bus else { throw LinkFailure.closed }
        let recipient: LinkDestination?
        if case .chat(let expected, _) = target { recipient = expected }
        else { recipient = nil }
        let session = room.accessSession
        let settings = LinkTransferAccess.Settings(
            foreground: room.$foreground, overlay: room.$overlay, entry: room.overlay,
            destination: { [weak room] in room?.destination(for: $0) },
            unlocked: room.$unlocked, verifiedLocally: room.unlocked)
        let access = try LinkTransferAccess.review(in: bus, settings: settings, owner: scope, target: target) {
            [weak self, weak room, weak registered] in
            guard let self, let registered, self.registered === registered, self.scope == scope,
                  let room, room.accessSession == session, room.foreground,
                  room.settingsAllowed,
                  UIApplication.shared.isProtectedDataAvailable, UIApplication.shared.applicationState == .active
            else { return false }
            if let recipient { return (try? self.chats.destination()) == recipient }
            return true
        }
        return access
    }

    func sendSelected(_ request: LinkTransferIntent) async throws {
        defer { request.revoke() }
        guard let registered, let scope, bus?.link.sending == false else { throw LinkFailure.closed }
        try Task.checkCancellation()
        let current: LinkDestination?
        if case .chat = request.target { current = try chats.destination() }
        else { current = nil }
        let target = try request.consume(approved: true, owner: scope, session: registered, current: current)
        switch target {
        case .chat:
            try await request.sendChat(channel: registered) { text, attachment, authorized in
                try await chats.send(text: text, attachment: attachment, authorized: authorized)
            }
        case .workspace(let path, let replace):
            try await request.upload(path, overwrite: replace, channel: registered)
        }
        guard self.registered === registered, self.scope == scope else { throw LinkFailure.uncertain }
    }
}

/// The conversation gate does not expose whether there is a saved pairing.
/// Both transfer screens can give the actual settings choices without looking
/// up a device, changing the requirement or overriding a call's audio priority.
enum LinkTransferPhoneHelp {
    @MainActor static func current(in bus: RoomBus, language: CabinLanguage = .current) -> String? {
        guard !bus.chatAllowed else { return nil }
        return message(in: language, audioPriority: bus.phoneBusy || bus.conditions.phoneBusy)
    }

    static func message(in language: CabinLanguage = .current, audioPriority: Bool = false) -> String {
        let pause = language.select(
            "New files can’t be shared right now. Open Settings → Phone. If audio remains paused, check on your iPhone that all calls have ended before manually resuming audio.",
            "現在、新しいファイルは共有できません。「設定」→「スマートフォン」を開いてください。音声の一時停止が続く場合は、iPhoneですべての通話が終わったことを確認してから手動で解除します。",
            "目前无法分享新文件。请打开“设置”→“手机”。如果音频仍处于暂停状态，请先在 iPhone 上确认所有通话均已结束，再手动恢复音频。",
            "目前無法分享新檔案。請開啟「設定」→「手機」。如果音訊仍處於暫停狀態，請先在 iPhone 上確認所有通話均已結束，再手動恢復音訊。")
        guard !audioPriority else { return pause }
        return pause + "\n\n" + language.select(
            "Review “Require iPhone to talk”. If it’s on and no iPhone is paired, start pairing in MusePad on iPhone, then choose “Find an iPhone” on iPad. If already paired, allow presence on iPhone and choose “Reconnect” on iPad for a manual connection.",
            "「会話にはiPhoneが必要」を確認してください。オンで未登録の場合は、iPhone版MusePadで登録を開始し、iPadで「iPhoneを探す」を選びます。登録済みの場合は、iPhoneで在席確認を許可し、手動でつなぐにはiPadで「再接続」を選びます。",
            "请检查“对话时必须有 iPhone 在附近”。如果已开启且尚未配对，请在 iPhone 版 MusePad 上开始配对，然后在 iPad 上选择“查找 iPhone”。如果已配对，请在 iPhone 上允许确认在附近。要手动连接，请在 iPad 上选择“重新连接”。",
            "請檢查「對話時必須有 iPhone 在附近」。如果已開啟且尚未配對，請在 iPhone 版 MusePad 上開始配對，然後在 iPad 上選擇「尋找 iPhone」。如果已配對，請在 iPhone 上允許確認在附近。若要手動連線，請在 iPad 上選擇「重新連線」。")
    }
}

@MainActor private struct LinkFileScreen: View {
    @ObservedObject var bus: RoomBus
    @EnvironmentObject private var room: RoomController
    let link: MuseLink
    @State private var selecting = false
    @State private var chat = true
    @State private var overwrite = false
    @State private var note = ""
    @State private var destination = ""
    @State private var file: LinkTransferFile?
    @State private var review: LinkTransferIntent?
    @State private var sending: LinkTransferIntent?
    @State private var confirm = false
    @State private var status = ""
    @State private var operation: Task<Void, Never>?
    @State private var attempt = UUID()
    @State private var selectionOwner: String?

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    LinkRecordingScreen(bus: bus, link: link)
                } label: {
                    Label(cabinText("Share an approved call recording", "許可済みの通話記録を提出", "分享已获许可的通话录音", "分享已獲許可的通話錄音"),
                          systemImage: "waveform.badge.plus")
                }
            } footer: {
                Text(cabinText("Convert a saved M4A or WAV on this iPad, or select Ogg Opus files. Review the recording and destination before sharing.",
                               "保存済みのM4A・WAVをこのiPadで変換するか、Ogg Opusを選びます。記録の内容と会話先を確認してから共有できます。",
                               "在此 iPad 上转换已保存的 M4A 或 WAV，或选择 Ogg Opus 文件。分享前请核对录音内容和接收方。",
                               "在這部 iPad 上轉換已儲存的 M4A 或 WAV，或選擇 Ogg Opus 檔案。分享前請核對錄音內容與接收者。"))
            }
            Section {
                Button {
                    invalidateApproval()
                    selectionOwner = bus.link.owner
                    selecting = true
                } label: {
                    Label(cabinText("Choose from Files", "ファイルから選択", "从“文件”中选取", "從「檔案」中選取"), systemImage: "folder")
                }
                if let file {
                    Text(file.name).font(.headline)
                    Text(file.mime + " · " + CabinLanguage.current.byteCount(file.bytes.count)).font(.caption.monospacedDigit())
                }
            } footer: {
                Text(cabinText("Only the selected file is read. Review its contents and metadata before sharing.",
                               "選択したファイルだけを読み取ります。共有前に内容とメタデータを確認してください。",
                          "只会读取所选文件。分享前请核对内容和元数据。", "只會讀取所選檔案。分享前請核對內容和中繼資料。"))
            }
            Section {
                Picker(cabinText("Destination", "送信先", "发送到", "傳送至"), selection: editing($chat)) {
                    Text(cabinText("Chat", "チャット", "对话", "對話")).tag(true)
                    Text(cabinText("Workspace", "ワークスペース", "工作区", "工作區")).tag(false)
                }.pickerStyle(.segmented)
                if chat {
                    LabeledContent(cabinText("Chat", "チャット", "对话", "對話"),
                                   value: LinkDestination(name: bus.link.selection, id: bus.link.selectionID).label)
                    TextField(cabinText("Optional message", "メッセージ（任意）", "附言（可选）", "附言（選填）"), text: editing($note), axis: .vertical)
                } else {
                    Text("workspace/").font(.caption.monospaced())
                    TextField(cabinText("Folder and filename", "フォルダ名とファイル名", "文件夹和文件名", "檔案夾和檔名"), text: editing($destination))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Toggle(cabinText("Replace an existing file", "同名のファイルを置き換える", "覆盖已有文件", "覆寫現有檔案"), isOn: editing($overwrite))
                }
            } footer: {
                Text(chat ? cabinText("Up to 2 MiB. The attachment becomes part of this conversation.",
                                       "上限は2 MiBです。添付ファイルはこの会話に保存されます。",
                          "最多 2 MiB。附件将保存在此对话中。", "最多 2 MiB。附件將儲存於此對話。") :
                    cabinText("Up to 32 MiB. This saves the file on the paired workspace without starting a chat.",
                              "上限は32 MiBです。チャットを開始せず、接続中のワークスペースに保存します。",
                              "最多 32 MiB。文件将保存到配对的工作区，不会开启对话。", "最多 32 MiB。檔案將儲存至配對的工作區，不會開啟對話。"))
            }
            Section {
                Button(cabinText("Review transfer", "送信内容を確認", "核对传输内容", "核對傳輸內容"), action: prepare)
                    .disabled(file == nil || bus.link.status != .ready || bus.link.sending ||
                              !bus.chatAllowed || !room.settingsAllowed)
                if let help = LinkTransferPhoneHelp.current(in: bus) {
                    Text(verbatim: help)
                        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("transfer.phoneHelp")
                }
                if operation != nil { ProgressView() }
                if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
            }
        }
        .disabled(operation != nil)
        .navigationTitle(cabinText("Send a file", "ファイルを送る", "发送文件", "傳送檔案"))
        .fileImporter(isPresented: $selecting, allowedContentTypes: [.data]) { result in
            guard let url = try? result.get(), let owner = selectionOwner, owner == bus.link.owner,
                  room.foreground, room.settingsAllowed, bus.chatAllowed else { return }
            let id = UUID()
            attempt = id
            file = nil
            operation = Task { @MainActor in
                defer { if attempt == id { operation = nil } }
                do {
                    let selected = try await LinkTransferFile.read(url)
                    guard !Task.isCancelled, id == attempt, owner == bus.link.owner,
                          room.foreground, room.settingsAllowed, bus.chatAllowed else { return }
                    file = selected
                    destination = selected.name
                    status = ""
                } catch {
                    if id == attempt {
                        status = cabinText("Choose a readable file between 1 byte and 32 MiB.",
                                           "1バイトから32 MiBまでの読み取り可能なファイルを選択してください。",
                                  "请选择大小在 1 字节到 32 MiB 之间的可读文件。", "請選擇大小介於 1 位元組至 32 MiB 的可讀取檔案。")
                    }
                }
            }
        }
        .alert(cabinText("Send this file?", "このファイルを送りますか？", "要发送此文件吗？", "要傳送此檔案嗎？"), isPresented: $confirm, presenting: review) { intent in
            Button(cabinText("Cancel", "キャンセル", "取消", "取消"), role: .cancel) { invalidateApproval() }
            Button(cabinText("Send once", "今回のみ送信", "仅发送一次", "僅傳送一次")) { submit(intent) }
        } message: { intent in Text(details(intent)) }
        .onChange(of: bus.link.owner) { _, _ in clear() }
        .onChange(of: bus.conditions.foreground) { _, active in if !active { clear() } }
        .onChange(of: bus.chatPermissionRevision) { _, _ in clear() }
        .onChange(of: bus.conditions.authorized) { _, allowed in if !allowed { clear() } }
        .onChange(of: bus.link.selection) { _, _ in invalidateApproval() }
        .onChange(of: bus.link.selectionID) { _, _ in invalidateApproval() }
        .onDisappear { clear() }
    }

    /// A change followed by an immediate undo still needs a new decision.
    private func editing<Value: Equatable>(_ binding: Binding<Value>) -> Binding<Value> {
        Binding(get: { binding.wrappedValue }, set: { value in
            guard binding.wrappedValue != value else { return }
            invalidateApproval()
            binding.wrappedValue = value
        })
    }

    private func invalidateApproval() {
        review?.revoke()
        review = nil
        confirm = false
        if let sending {
            sending.revoke()
            operation?.cancel()
        }
    }

    private func details(_ intent: LinkTransferIntent) -> String {
        var description = intent.file.name + "\n" + intent.file.mime + " · " + CabinLanguage.current.byteCount(intent.file.bytes.count) + "\n"
        switch intent.target {
        case .chat(let room, let note):
            description += cabinText("Chat", "チャット", "对话", "對話") + " · " + room.label + "\n" + note
        case .workspace(let path, let replace):
            description += path
            if replace { description += cabinText("\nThis can overwrite an existing file.", "\n同名のファイルを置き換えます。",
                      "\n这可能会覆盖已有文件。", "\n這可能會覆寫現有檔案。") }
        }
        return description + cabinText("\nRemoving it here cannot erase a remote copy.",
                                       "\nこのiPadから削除しても送信先には残る場合があります。",
                  "\n在这里移除文件无法删除远端副本。", "\n在此移除檔案無法刪除遠端副本。")
    }

    private func prepare() {
        guard let file, operation == nil else { return }
        invalidateApproval()
        do {
            let target: LinkTransferIntent.Target
            if chat { target = .chat(try link.chats.destination(), note) }
            else { target = .workspace("workspace/" + destination, overwrite: overwrite) }
            review = try link.review(file, target: target, in: room)
            confirm = true
        } catch {
            status = cabinText("Check the file size, connection and destination.",
                               "ファイルのサイズ、接続状態、送信先を確認してください。",
                      "请检查文件大小、连接和发送目标。", "請檢查檔案大小、連線和傳送對象。")
        }
    }

    private func submit(_ intent: LinkTransferIntent) {
        guard review === intent, operation == nil, sending == nil else { return }
        sending = intent
        let id = UUID()
        attempt = id
        review = nil
        status = cabinText("Sending…", "送信中です…", "正在发送…", "正在傳送…")
        operation = Task { @MainActor in
            defer { if attempt == id { operation = nil; sending = nil } }
            do {
                try await link.sendSelected(intent)
                guard id == attempt else { return }
                file = nil
                note = ""
                destination = ""
                overwrite = false
                status = cabinText("Delivery confirmed.", "送信が確認されました。", "已确认送达。", "已確認送達。")
            } catch {
                guard id == attempt else { return }
                status = cabinText("Delivery unconfirmed. Check the destination before choosing to send again.",
                                   "送信を確認できません。再送する前に送信先を確認してください。",
                          "无法确认是否送达。决定是否重新发送前，请先核对接收方。", "無法確認是否送達。決定是否重新傳送前，請先核對接收者。")
            }
        }
    }

    private func clear() {
        attempt = UUID()
        invalidateApproval()
        operation?.cancel()
        operation = nil
        sending = nil
        selectionOwner = nil
        note = ""
        destination = ""
        file = nil
        overwrite = false
        status = ""
    }
}
#endif
