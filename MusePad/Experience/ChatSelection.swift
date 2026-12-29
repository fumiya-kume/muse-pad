#if os(iOS)
import SwiftUI

struct ChatSelection: View {
    @EnvironmentObject var bus: RoomBus
    @State private var name = ""
    @State private var choice = true
    @State private var working = false
    private struct Greeting: Identifiable {
        let id = UUID()
        let owner: String
        let generation: UInt64
        let permission: UInt64
        let label: String
        let select: Bool
        let text: String
    }
    @State private var confirm: Greeting?
    @State private var issue: String?
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        !trimmed.isEmpty && trimmed.count <= 32 &&
            trimmed.rangeOfCharacter(from: .controlCharacters) == nil &&
            !bus.link.chatNames.contains(trimmed) &&
            !["main", "main chat", "メイン", "メインチャット"].contains(trimmed.lowercased())
    }

    var body: some View {
        Form {
            if bus.link.chatStorage == .ready {
                destinations
            } else {
                ChatRecovery()
            }
            if let issue { Text(issue).foregroundStyle(.red) }
        }
        .navigationTitle(cabinText("Chat destination", "会話の保存先"))
        .alert(item: $confirm) { item in
            Alert(title: Text(cabinText("Send this first message?", "この挨拶を送信しますか？")),
                  message: Text(item.text),
                  primaryButton: .default(Text(cabinText("Send and create", "送信して作成"))) {
                perform {
                    guard let create = bus.createChat, bus.link.owner == item.owner,
                          bus.link.chatStorage == .ready, bus.link.chatGeneration == item.generation,
                          bus.chatAllowed, item.permission == bus.chatPermissionRevision,
                          bus.link.greeting == item.text else { throw RoomFailure("Chat unavailable") }
                    try await create(item.label, item.select)
                    name = ""
                }
            }, secondaryButton: .cancel())
        }
        .onChange(of: bus.link.owner) { _, _ in name = ""; confirm = nil }
        .onChange(of: bus.link.chatStorage) { _, _ in confirm = nil }
        .onChange(of: bus.chatPermissionRevision) { _, _ in confirm = nil }
    }

    @ViewBuilder private var destinations: some View {
        Section {
            if let current = bus.link.activeChat {
                LabeledContent(cabinText("In progress", "会話中"), value: current)
            }
            ForEach(bus.link.chatNames, id: \.self) { chat in
                Button {
                    perform {
                        guard let select = bus.switchChat else { throw RoomFailure("No selection available") }
                        try await select(chat)
                    }
                } label: {
                    HStack {
                        Text(chat == "Main" ? cabinText("Main", "メイン") : chat)
                        Spacer()
                        if bus.link.selection == chat { Image(systemName: "checkmark") }
                    }
                }
                .disabled(working || bus.link.chatCreating || bus.switchChat == nil)
                .accessibilityAddTraits(bus.link.selection == chat ? .isSelected : [])
            }
        } header: {
            Text(cabinText("Next conversation", "次の会話"))
        } footer: {
            Text(cabinText("A call already in progress stays in its original chat.",
                           "進行中の会話は元のチャットで続きます。"))
        }
        Section {
            TextField(cabinText("Chat name", "チャット名"), text: $name)
                .autocorrectionDisabled()
                .accessibilityIdentifier("chat.name")
            Toggle(cabinText("Use for next conversation", "次の会話で使う"), isOn: $choice)
            Text(bus.link.greeting).italic()
            Button(cabinText("Review first message", "最初のメッセージを確認")) {
                guard let owner = bus.link.owner, bus.chatAllowed else { return }
                confirm = Greeting(owner: owner, generation: bus.link.chatGeneration,
                                   permission: bus.chatPermissionRevision,
                                   label: trimmed, select: choice, text: bus.link.greeting)
            }
            .disabled(!valid || working || !bus.chatAllowed || bus.createChat == nil || bus.link.chatCreating ||
                      bus.link.status != .ready || bus.link.greeting.isEmpty || bus.link.sending)
        } header: { Text(cabinText("New chat", "新しいチャット")) }
        footer: {
            if !bus.chatAllowed {
                Text(cabinText("Reconnect the required phone before sending a first message.",
                               "最初のメッセージを送るには、指定したスマートフォンを再接続してください。"))
            } else if !trimmed.isEmpty && !valid {
                Text(cabinText("Use a unique name of 1–32 characters, other than Main.",
                               "メイン以外で、重複しない1〜32文字の名前を入力してください。"))
            } else {
                Text(cabinText("The greeting above creates the chat. Its name stays on this iPad.",
                               "上記の挨拶を送信して作成します。名前はこのiPadだけに保存します。"))
            }
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        working = true
        issue = nil
        Task {
            defer { working = false }
            do { try await operation() }
            catch {
                issue = cabinText("The change wasn’t confirmed. Check your connection and chats before trying again.",
                                  "変更を確認できません。再試行の前に接続とチャットを確認してください。")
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
            return cabinText("The chat list is missing from this iPad.", "このiPadに会話の保存先一覧が見つかりません。")
        case .damaged:
            return cabinText("The saved chat list is damaged.", "保存していた会話の一覧が破損しています。")
        case .unknownSelection:
            return cabinText("The selected chat is missing from the saved list.", "選択した会話が保存先一覧にありません。")
        default:
            return cabinText("Unlock your iPad and try reading the chat list again.",
                             "iPadのロックを解除して保存先を再読み込みしてください。")
        }
    }

    var body: some View {
        Section {
            Text(reason)
            Button(cabinText("Read again", "再読み込み")) {
                do { try bus.reloadChats?(); failed = false }
                catch { failed = true }
            }.disabled(working || bus.reloadChats == nil)
            if bus.link.chatStorage.canRepair {
                Button(cabinText("Review recovery", "復旧方法を確認")) {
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
                    Text(cabinText("End the current call before recovery.", "復旧するには、通話を終了してください。"))
                }
            }
            if failed {
                Text(cabinText("Recovery was not confirmed. Read the list again.",
                               "復旧を確認できませんでした。一覧を再読み込みしてください。"))
                    .foregroundStyle(.red)
            }
        } footer: {
            Text(cabinText("New conversations are paused until the destination is confirmed.",
                           "保存先を確認するまで、新しい会話を開始できません。"))
        }
        .alert(item: $review) { item in
            let message: String = item.state == .unknownSelection
                ? cabinText("Keep saved chat names and use Main for the next conversation. No message will be sent.",
                            "保存先一覧を残して、次の会話をメインに戻します。メッセージは送信されません。")
                : cabinText("Replace the local list with Main only. You may lose access to other chats from this iPad. Remote messages will stay on the service. Nothing will be sent.",
                            "このiPadの一覧をメインだけに作り直します。ほかの会話にはこのiPadから戻れなくなる可能性があります。サービス上の履歴は消えず、メッセージも送信されません。")
            return Alert(title: Text(cabinText("Use Main?", "メインに戻しますか？")),
                         message: Text(message),
                         primaryButton: .destructive(Text(cabinText("Use Main", "メインに戻す"))) {
                guard let repair = bus.repairChats else { return }
                do { try repair(item, true) }
                catch { failed = true }
            }, secondaryButton: .cancel { bus.cancelChatRepair() })
        }
        .onDisappear { bus.cancelChatRepair() }
    }
}
#endif
