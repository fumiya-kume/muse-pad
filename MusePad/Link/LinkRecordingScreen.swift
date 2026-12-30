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
                Button(cabinText("Cancel and discard selection", "取消して選択を破棄"), role: .cancel) { clear() }
            }
        }
        .navigationTitle(cabinText("Call recording", "通話記録の提出"))
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            guard let urls = try? result.get(), !urls.isEmpty, owner != nil,
                  owner == bus.link.verifiedMediaOwner, room.settingsAllowed, room.foreground else { return }
            load(urls)
        }
        .onChange(of: bus.link.owner) { _, _ in clear() }
        .onChange(of: bus.conditions.foreground) { _, active in if !active && owner != nil { clear() } }
        .onChange(of: bus.conditions.authorized) { _, active in if !active && owner != nil { clear() } }
        .onChange(of: bus.chatPermissionRevision) { _, _ in clear() }
        .onChange(of: bus.link.status) { _, state in if state != .ready { revokeReview() } }
        .onChange(of: bus.link.selectionID) { _, _ in revokeReview() }
        .onChange(of: bus.link.selection) { _, _ in revokeReview() }
        .onDisappear { clear() }
    }

    @ViewBuilder private var editing: some View {
        Section {
            Button(cabinText("Verify and choose files", "本人確認してファイルを選ぶ"), action: choose)
                .disabled(!bus.chatAllowed || !room.settingsAllowed || bus.link.status != .ready)
            ForEach(Array(parts.enumerated()), id: \.element.id) { index, part in
                HStack {
                    VStack(alignment: .leading) {
                        Text("\(index + 1). " + part.source.name)
                        Text("\(part.source.bytes.count) bytes").font(.caption.monospacedDigit())
                    }
                    Spacer()
                    if index > 0 {
                        Button { parts.swapAt(index - 1, index) } label: { Image(systemName: "arrow.up") }
                            .accessibilityLabel(cabinText("Move up", "上へ移動")).buttonStyle(.borderless)
                    }
                    Button(role: .destructive) { parts.removeAll { $0.id == part.id } } label: {
                        Image(systemName: "minus.circle")
                    }.buttonStyle(.borderless).accessibilityLabel(cabinText("Remove", "一覧から外す"))
                }
            }
        } footer: {
            Text(cabinText("Select existing Ogg audio for one call, in order. Up to 128 files, 2 MiB each and 32 MiB in total. MusePad cannot record phone calls or access the system call history.",
                           "同じ通話のOgg音声を順番に選択してください。128件まで、1件2 MiB、合計32 MiBが上限です。MusePadは電話の録音やシステムの通話履歴の読み取りはできません。"))
        }
        Section {
            DatePicker(cabinText("Call started", "開始日時"), selection: $start, in: ...Date.now)
            TextField(cabinText("Total duration in seconds", "通話全体の長さ（秒）"), text: $duration)
                .keyboardType(.numberPad)
            Toggle(cabinText("I have permission to share every part of this call.",
                             "この通話のすべての部分を共有する許可があります。"), isOn: $permitted)
            Button(cabinText("Review this submission", "提出先と内容を確認"), action: prepare)
                .disabled(!permitted || parts.isEmpty || (Int(duration) ?? 0) <= 0 || bus.link.sending ||
                          !bus.chatAllowed || bus.link.status != .ready || bus.link.chatStorage != .ready)
        }
    }

    @ViewBuilder private func contents(_ item: LinkRecordingReview) -> some View {
        Section {
            LabeledContent(cabinText("Recipient", "相手"), value: bus.link.name)
            LabeledContent(cabinText("Chat", "会話先"), value: item.destination.label)
            Text(cabinText("These files will become part of this chat. Removing a file here cannot delete remote copies.",
                           "ファイルはこの会話に保存されます。この端末で削除しても、送信先のコピーは削除できません。"))
        } header: { Text(cabinText("Review before sending", "送信前の確認")) }
        ForEach(item.documents.indices, id: \.self) { index in
            let document = item.documents[index]
            Section {
                Text(document.attachment.file ?? "").font(.headline)
                Text("\(document.attachment.bytes.count) bytes · audio/ogg").font(.caption.monospacedDigit())
                Text(document.note)
            }
        }
        Section {
            Button(cabinText("Send all parts once", "今回のみ全件送る")) { submit(item) }
                .disabled(operation != nil)
            Button(cabinText("Cancel", "キャンセル"), role: .cancel) { revokeReview() }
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
                if attempt == id { status = cabinText("Verify your identity first.", "先に本人確認を完了してください。") }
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
                    let file = try await LinkTransferFile.read(url, maximum: min(LinkRecordingLimits.part, limits.remaining))
                    try limits.include(file.bytes.count)
                    selected.append(try LinkRecordingPart(file))
                }
                guard !Task.isCancelled, id == attempt, room.foreground, room.settingsAllowed,
                      owner != nil, owner == bus.link.verifiedMediaOwner else { return }
                parts = selected
                status = ""
            } catch {
                if attempt == id {
                    status = cabinText("Select readable Ogg Opus or Vorbis audio. Up to 128 parts, 2 MiB each and 32 MiB in total.",
                                       "読み取り可能なOgg OpusまたはVorbis音声を選択してください。128件まで、1件2 MiB、合計32 MiBが上限です。")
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
        } catch { status = cabinText("Check the connection and chat.", "接続と会話先を確認してください。") }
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
                    if attempt == id { status = cabinText("Received \(accepted)/\(item.documents.count)", "受領 \(accepted)/\(item.documents.count)件") }
                }
                if attempt == id {
                    status = cabinText("All \(item.accepted) parts received. Later processing is unconfirmed.",
                                       "\(item.accepted)件すべて受領されました。受領後の処理は未確認です。")
                }
            } catch {
                guard attempt == id else { return }
                let pending = item.uncertain.map {
                    cabinText(" Part \($0) is unconfirmed. Check Muse before sharing again.",
                              " \($0)件目の受領は不明です。再提出の前にMuseで確認してください。")
                } ?? ""
                status = cabinText("Received \(item.accepted). Not delivered \(item.remaining).",
                                   "受領 \(item.accepted)件、未達 \(item.remaining)件。") + pending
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
