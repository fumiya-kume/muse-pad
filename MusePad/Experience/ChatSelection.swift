#if os(iOS)
import SwiftUI

/// A closed settings sheet cannot show a transient error. Keep only the
/// request ID and registration, never the chat name, greeting or credentials.
struct ChatCreationNotice: Equatable, Identifiable {
    let id: UUID
    private let owner: String

    func message(in language: CabinLanguage = .current) -> String {
        language.select(
            "An earlier chat may already exist. Check Muse on your phone for its first message before creating it again.",
            "前の会話がすでに作成された可能性があります。もう一度作成する前に、スマートフォンのMuseで最初の投稿を確認してください。",
            "之前的对话可能已创建。请先在手机上的 Muse 中查看是否收到了第一条消息，再决定是否重新创建。",
            "之前的對話可能已建立。請先在手機上的 Muse 中查看是否已收到第一則訊息，再決定是否重新建立。")
    }

    @MainActor static func record(_ error: Error, for review: LinkChatStorage.Confirmation, in bus: RoomBus) {
        guard error as? LinkChatIssue == .unconfirmed, review.owner == bus.link.owner else { return }
        bus.link.chatCreationNotice = Self(id: review.id, owner: review.owner)
    }

    /// Bind a lost remote reply to the registration that approved it, even
    /// while the control channel is offline. No chat content is retained.
    @MainActor static func recordRemote(for owner: String, in bus: RoomBus) {
        guard bus.link.owner == owner else { return }
        let notice = Self(id: UUID(), owner: owner)
        bus.link.chatCreationNotice = notice
        let state = bus.conditions
        guard state.foreground, state.owner == owner, bus.link.verifiedMediaOwner == owner,
              !state.manualRest, !state.autoRest, !state.pendingDecision, !state.modal,
              !state.phoneBusy, !bus.phoneBusy, !bus.phoneCardVisible, !bus.phonePromptVisible,
              !bus.browserVisible, !bus.trainingVisible, bus.spokenPromptID == nil,
              bus.media.invitation == nil else { return }
        bus.notify(notice.message())
    }

    static func immediateMessage(_ error: Error, state: LinkChatStorage.State,
                                 in language: CabinLanguage = .current) -> String {
        if error is LinkGreetingRefusal {
            return language.select("Muse did not accept the first message.",
                                   "最初の投稿はMuseに受け付けられませんでした。",
                                   "Muse 未接受第一条消息。", "Muse 未接受第一則訊息。")
        }
        let issue = LinkChatIssue.classify(error, state: state)
        if issue == .disconnected {
            return language.select("The first message was not sent. Reconnect to create a chat.",
                                   "最初の投稿は送信されていません。再接続してから会話を作成してください。",
                                   "第一条消息未发送。请重新连接后再创建对话。",
                                   "第一則訊息未傳送。請重新連線後再建立對話。")
        }
        return issue.explanation
    }

    @MainActor static func current(in bus: RoomBus) -> Self? {
        // The dedicated Next Chat sheet itself sets pendingDecision to hold
        // the microphone. Only competing prompts should hide this advice.
        guard let notice = bus.link.chatCreationNotice, notice.owner == bus.link.verifiedMediaOwner,
              bus.conditions.owner == notice.owner, bus.conditions.foreground, bus.conditions.modal,
              bus.conditions.authorized, !bus.conditions.phoneBusy,
              !bus.phoneBusy, !bus.phoneCardVisible, !bus.phonePromptVisible, bus.spokenPromptID == nil,
              !bus.browserVisible, !bus.trainingVisible, bus.media.invitation == nil
        else { return nil }
        return notice
    }

    @MainActor func dismiss(in bus: RoomBus) {
        guard Self.current(in: bus) == self else { return }
        bus.link.chatCreationNotice = nil
    }
}

/// Changing a saved destination is local. Only creating a chat needs
/// conversation permission, a connection and a new first-message review.
struct ChatSelectionAvailability {
    let canSelect: Bool
    let canReview: Bool
    let callHelp: String?

    @MainActor init(_ bus: RoomBus, working: Bool, in language: CabinLanguage = .current) {
        let paused = bus.chatSelectionPaused
        let available = !paused && !working && !bus.link.chatCreating && !bus.link.sending &&
            bus.link.chatStorage == .ready && bus.conditions.foreground &&
            bus.conditions.modal && bus.conditions.authorized
        canSelect = available && bus.switchDestination != nil
        canReview = available && bus.chatAllowed && bus.reviewChat != nil && bus.approveChat != nil &&
            bus.link.status == .ready && !bus.link.greeting.isEmpty
        if paused {
            let reason = language.select(
                "You can’t change the chat destination or create a chat during a phone call.",
                "電話の通話中は、会話の保存先の変更や新しいチャットの作成ができません。",
                "电话通话期间，无法更改对话目标或新建对话。",
                "電話通話期間，無法變更對話目標或新增對話。")
            callHelp = reason + "\n" + RoomBus.callRecoveryHelp(in: language)
        } else {
            callHelp = nil
        }
    }
}

struct ChatSelection: View {
    @EnvironmentObject var bus: RoomBus
    @State private var name = ""
    @State private var choice = true
    @State private var working = false
    @State private var confirm: LinkChatStorage.Confirmation?
    @State private var operation: Task<Void, Never>?
    @State private var attempt: UUID?
    @State private var issue: String?
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        !trimmed.isEmpty && trimmed.count <= 32 &&
            trimmed.rangeOfCharacter(from: .controlCharacters) == nil &&
            !bus.link.chatNames.contains(trimmed) &&
            !LinkDestination.isMain(trimmed)
    }

    var body: some View {
        let access = ChatSelectionAvailability(bus, working: working)
        Form {
            if let help = access.callHelp {
                Text(verbatim: help).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat.destination.phoneCall")
            }
            if bus.link.chatStorage == .ready {
                destinations(access)
            } else if access.callHelp == nil {
                creationNotice
                ChatRecovery()
            }
            if let issue, access.callHelp == nil { Text(issue).foregroundStyle(.red) }
        }
        .navigationTitle(cabinText("Chat destination", "会話の保存先", "对话目标", "對話目標"))
        .alert(item: $confirm) { item in
            Alert(title: Text(cabinText("Send this first message?", "この挨拶を送信しますか？", "要发送首条消息吗？", "要傳送首則訊息嗎？")),
                  message: Text(item.request.room.name + "\n\n" + item.greeting),
                  primaryButton: .default(Text(cabinText("Send and create", "送信して作成", "发送并创建", "傳送並建立"))) {
                perform(review: item) {
                    guard let approve = bus.approveChat else { throw LinkChatIssue.unpaired }
                    try await approve(item)
                    guard !Task.isCancelled, bus.link.verifiedMediaOwner == item.owner else { return }
                    name = ""
                }
            }, secondaryButton: .cancel { bus.cancelChat(item) })
        }
        .onChange(of: bus.link.owner) { _, _ in name = ""; cancel() }
        .onChange(of: bus.link.chatStorage) { _, _ in dismissReview() }
        .onChange(of: bus.link.status) { _, next in if next != .ready { dismissReview() } }
        .onChange(of: bus.chatPermissionRevision) { _, _ in dismissReview() }
        .onChange(of: bus.chatSelectionPaused) { _, paused in if paused { cancel() } }
        .onDisappear { cancel() }
    }

    private func dismissReview() {
        if let confirm { bus.cancelChat(confirm) }
        confirm = nil
    }

    private func cancel() {
        operation?.cancel()
        operation = nil
        attempt = nil
        working = false
        issue = nil
        dismissReview()
    }

    @ViewBuilder private var creationNotice: some View {
        if let notice = ChatCreationNotice.current(in: bus) {
            Text(verbatim: notice.message()).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("chat.creationUnconfirmed")
            Button(cabinText("I checked Muse", "Museで確認しました", "已在 Muse 中查看", "已在 Muse 中查看")) {
                notice.dismiss(in: bus)
            }.accessibilityIdentifier("chat.creationChecked")
        }
    }

    @ViewBuilder private func destinations(_ access: ChatSelectionAvailability) -> some View {
        Section {
            if let current = bus.link.activeChat {
                let admitted = LinkDestination(name: current, id: bus.link.activeChatID)
                LabeledContent(cabinText("In progress", "会話中", "进行中", "進行中"), value: admitted.label)
            }
            ForEach(bus.link.chatDestinations, id: \.id) { chat in
                let selected = bus.link.selectionID == chat.id && bus.link.selection == chat.name
                Button {
                    let owner = bus.link.verifiedMediaOwner
                    let revision = bus.link.chatGeneration
                    perform {
                        guard let select = bus.switchDestination else { throw LinkChatIssue.unpaired }
                        guard let owner, owner == bus.link.verifiedMediaOwner else { throw LinkChatIssue.changed }
                        guard revision == bus.link.chatGeneration else { throw LinkChatIssue.invalidChats }
                        try await select(chat)
                    }
                } label: {
                    HStack {
                        Text(verbatim: chat.label).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if selected { Image(systemName: "checkmark").fixedSize() }
                    }
                }
                .disabled(!access.canSelect)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        } header: {
            Text(cabinText("Next conversation", "次の会話", "下次对话", "下次對話"))
        } footer: {
            Text(cabinText("A voice conversation with Muse stays in the chat where it started.",
                           "進行中のMuseとの音声会話は元のチャットで続きます。",
                           "正在与 Muse 进行的语音对话会留在原来的对话中。", "正在與 Muse 進行的語音對話會留在原來的對話中。"))
        }
        Section {
            TextField(cabinText("Chat name", "チャット名", "对话名称", "對話名稱"), text: $name)
                .autocorrectionDisabled()
                .accessibilityIdentifier("chat.name")
            Toggle(cabinText("Use for next conversation", "次の会話で使う", "用于下次对话", "用於下次對話"), isOn: $choice)
            Text(bus.link.greeting).italic()
            creationNotice
            Button(cabinText("Review first message", "最初のメッセージを確認", "查看首条消息", "檢視首則訊息")) {
                guard let review = bus.reviewChat else { return }
                issue = nil
                do { confirm = try review(trimmed, choice) }
                catch { issue = LinkChatIssue.classify(error, state: bus.link.chatStorage).explanation }
            }
            .disabled(!valid || !access.canReview)
        } header: { Text(cabinText("New chat", "新しいチャット", "新对话", "新增對話")) }
        footer: {
            if access.callHelp != nil {
                EmptyView()
            } else if !bus.chatAllowed {
                Text(bus.chatPhoneHelp(firstMessage: true))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat.creation.phoneHelp")
            } else if bus.link.status != .ready {
                Text(LinkChatIssue.disconnected.explanation)
            } else if !trimmed.isEmpty && !valid {
                Text(cabinText("Use a unique name of 1–32 characters, other than Main.",
                               "メイン以外で、重複しない1〜32文字の名前を入力してください。",
                               "请使用 1 至 32 个字符的唯一名称，不可使用主对话的名称。", "請使用 1 至 32 個字元的唯一名稱，不可使用主對話的名稱。"))
            } else {
                Text(cabinText("The greeting above creates the chat. Its name stays on this iPad.",
                               "上記の挨拶を送信して作成します。名前はこのiPadだけに保存します。",
                               "发送上方的问候后将创建对话。名称只保存在这台 iPad 上。", "傳送上方的問候後會建立對話。名稱只儲存在這部 iPad 上。"))
            }
        }
    }

    private func perform(review: LinkChatStorage.Confirmation? = nil,
                         _ operation: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        let visit = ChatSettingsAccess(bus)
        let id = UUID()
        attempt = id
        working = true
        issue = nil
        self.operation = Task { @MainActor in
            defer {
                if attempt == id { working = false; self.operation = nil; attempt = nil }
            }
            guard visit.current, !Task.isCancelled, attempt == id else {
                if let review { bus.cancelChat(review) }
                return
            }
            do { try await operation() }
            catch {
                // Cancellation after the POST is different from withdrawing a
                // review before it was sent. The old task owns no other UI.
                if let review, error as? LinkChatIssue == .unconfirmed {
                    ChatCreationNotice.record(error, for: review, in: bus)
                    return
                }
                guard visit.current, !Task.isCancelled, attempt == id else { return }
                if let review {
                    guard bus.link.verifiedMediaOwner == review.owner else { return }
                    issue = ChatCreationNotice.immediateMessage(error, state: bus.link.chatStorage)
                } else {
                    issue = LinkChatIssue.classify(error, state: bus.link.chatStorage).explanation
                }
            }
        }
    }
}
private struct ChatRecovery: View {
    @EnvironmentObject var bus: RoomBus
    @State private var review: LinkChatStorage.Review?
    @State private var working = false
    @State private var failed = false

    private var reason: String {
        switch bus.link.chatStorage {
        case .missing:
            return cabinText("The chat list is missing from this iPad.", "このiPadに会話の保存先一覧が見つかりません。",
                    "这台 iPad 上找不到对话列表。", "這部 iPad 上找不到對話列表。")
        case .damaged:
            return cabinText("The saved chat list is damaged.", "保存していた会話の一覧が破損しています。", "保存的对话列表已损坏。", "已儲存的對話列表已損壞。")
        case .unknownSelection:
            return cabinText("The selected chat is missing from the saved list.", "選択した会話が保存先一覧にありません。",
                    "保存的列表中没有所选的对话。", "已儲存的列表中沒有選取的對話。")
        default:
            return cabinText("Unlock your iPad and try reading the chat list again.",
                             "iPadのロックを解除して保存先を再読み込みしてください。", "请解锁 iPad 并重新读取对话列表。", "請解鎖 iPad 並重新讀取對話列表。")
        }
    }

    var body: some View {
        Section {
            Text(reason)
            Button(cabinText("Read again", "再読み込み", "重新读取", "重新讀取")) {
                do { try bus.reloadChats?(); failed = false }
                catch { failed = true }
            }.disabled(working || bus.reloadChats == nil)
            if bus.link.chatStorage.canRepair {
                Button(cabinText("Review recovery", "復旧方法を確認", "查看恢复选项", "檢視復原選項")) {
                    guard let check = bus.reviewChatRepair else { return }
                    working = true
                    failed = false
                    Task {
                        defer { working = false }
                        do { review = try await check() }
                        catch { failed = true }
                    }
                }
                .disabled(working || bus.link.activeChat != nil || bus.reviewChatRepair == nil)
                if bus.link.activeChat != nil {
                    Text(cabinText("End the current call before recovery.", "復旧するには、通話を終了してください。", "请先结束当前通话再恢复。", "請先結束目前的通話再復原。"))
                }
            }
            if failed {
                Text(cabinText("Recovery was not confirmed. Read the list again.",
                               "復旧を確認できませんでした。一覧を再読み込みしてください。", "无法确认是否已恢复。请重新读取列表。", "無法確認是否已復原。請重新讀取列表。"))
                    .foregroundStyle(.red)
            }
        } footer: {
            Text(cabinText("New conversations are paused until the destination is confirmed.",
                           "保存先を確認するまで、新しい会話を開始できません。", "在确认目标之前，暂时无法开始新对话。", "在確認目標之前，暫時無法開始新對話。"))
        }
        .alert(item: $review) { item in
            let message: String = item.state == .unknownSelection
                ? cabinText("Keep saved chat names and use Main for the next conversation. No message will be sent.",
                            "保存先一覧を残して、次の会話をメインに戻します。メッセージは送信されません。", "保留所有已保存的对话名称，下次使用主对话。不会发送消息。", "保留所有已儲存的對話名稱，下次使用主對話。不會傳送訊息。")
                : cabinText("Replace the local list with Main only. You may lose access to other chats from this iPad. Remote messages will stay on the service. Nothing will be sent.",
                            "このiPadの一覧をメインだけに作り直します。ほかの会話にはこのiPadから戻れなくなる可能性があります。サービス上の履歴は消えず、メッセージも送信されません。",
                            "本机列表将只保留主对话。你可能无法再从这台 iPad 打开其他对话。服务端的消息会保留，不会发送消息。",
                            "本機列表只會保留主對話。你可能無法再從這部 iPad 開啟其他對話。伺服器上的訊息會保留，不會傳送訊息。")
            return Alert(title: Text(cabinText("Use Main?", "メインに戻しますか？", "要使用主对话吗？", "要使用主對話嗎？")),
                         message: Text(message),
                         primaryButton: .destructive(Text(cabinText("Use Main", "メインに戻す", "使用主对话", "使用主對話"))) {
                guard let repair = bus.repairChats else { return }
                do { try repair(item, true) }
                catch { failed = true }
            }, secondaryButton: .cancel { bus.cancelChatRepair() })
        }
        .onDisappear { bus.cancelChatRepair() }
    }
}
#endif
