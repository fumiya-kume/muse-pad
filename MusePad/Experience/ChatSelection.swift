#if os(iOS)
import SwiftUI

struct ChatSelection: View {
    @EnvironmentObject var bus: RoomBus
    @State private var name = ""
    @State private var choice = true
    @State private var working = false
    @State private var confirm = false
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
                    .disabled(working || bus.switchChat == nil)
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
                Button(cabinText("Review first message", "最初のメッセージを確認")) { confirm = true }
                    .disabled(!valid || working || bus.createChat == nil ||
                              bus.link.status != .ready || bus.link.greeting.isEmpty)
            } header: { Text(cabinText("New chat", "新しいチャット")) }
            footer: {
                if !trimmed.isEmpty && !valid {
                    Text(cabinText("Use a unique name of 1–32 characters, other than Main.",
                                   "メイン以外で、重複しない1〜32文字の名前を入力してください。"))
                } else {
                    Text(cabinText("The greeting above creates the chat. Its name stays on this iPad.",
                                   "上記の挨拶を送信して作成します。名前はこのiPadだけに保存します。"))
                }
            }
            if let issue { Text(issue).foregroundStyle(.red) }
        }
        .navigationTitle(cabinText("Chat destination", "会話の保存先"))
        .alert(cabinText("Send this first message?", "この挨拶を送信しますか？"), isPresented: $confirm) {
            Button(cabinText("Cancel", "キャンセル"), role: .cancel) {}
            Button(cabinText("Send and create", "送信して作成")) {
                let label = trimmed, select = choice
                perform {
                    guard let create = bus.createChat else { throw RoomFailure("Chat unavailable") }
                    try await create(label, select)
                    name = ""
                }
            }
        } message: { Text(bus.link.greeting) }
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
#endif
