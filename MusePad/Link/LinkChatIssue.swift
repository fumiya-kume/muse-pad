import Foundation

enum LinkChatIssue: String, Error, Equatable {
    case invalidName = "invalid_name"
    case duplicate = "duplicate_chat"
    case unknown = "unknown_chat"
    case invalidChats = "invalid_chats"
    case confirmation = "confirmation_required"
    case unconfirmed = "create_unconfirmed"
    case storage = "storage_error"
    case changed = "vm_changed"
    case busy, unpaired, disconnected

    var explanation: String {
        switch self {
        case .invalidName:
            return cabinText("Use 1–32 characters and a name other than Main.", "主会話の名称を避け、1〜32文字で入力してください。",
                      "请输入 1 到 32 个字符，不能使用主对话的名称。", "請輸入 1 到 32 個字元，不能使用主對話的名稱。")
        case .duplicate:
            return cabinText("That chat already exists. Choose it from the list.", "同じ名前の会話があります。一覧から選んでください。",
                      "此对话已存在，请从列表中选择。", "此對話已存在，請從列表中選擇。")
        case .unknown:
            return cabinText("This chat isn’t on this iPad. Check the list.", "この端末にない会話です。一覧を確認してください。",
                      "这台 iPad 上没有此对话，请检查列表。", "這部 iPad 上沒有此對話，請檢查列表。")
        case .invalidChats:
            return cabinText("Check the saved chat list before continuing.", "続ける前に、保存された会話の一覧を確認してください。",
                      "请先检查已保存的对话列表。", "請先檢查已儲存的對話列表。")
        case .confirmation:
            return cabinText("Review and approve the first message before sending.", "送信前に最初の投稿内容を確認し、許可してください。",
                      "请先核对并批准发送第一条消息。", "請先核對並同意傳送第一則訊息。")
        case .unconfirmed:
            return cabinText("This chat may already exist. Check Muse on your phone for the first message before creating another.",
                             "すでに作成された可能性があります。再度作成する前に、スマートフォンのMuseで最初の投稿を確認してください。",
                      "此对话可能已存在。请先在手机上的 Muse 中查看是否收到了第一条消息，再决定是否新建。", "此對話可能已存在。請先在手機上的 Muse 中查看是否已收到第一則訊息，再決定是否新增。")
        case .storage:
            return cabinText("Couldn’t save the change. Check storage and the chat in Muse before sending again.",
                             "変更を保存できませんでした。再送前に空き容量とMuseの会話を確認してください。",
                      "无法保存更改。再次发送前，请检查存储空间和 Muse 中的对话。", "無法儲存變更。再次傳送前，請檢查儲存空間和 Muse 中的對話。")
        case .changed:
            return cabinText("The connected destination changed. Check the pairing and choose again.", "接続先が変わりました。登録を確認し、選び直してください。",
                      "连接目标已更改，请检查配对并重新选择。", "連線對象已變更，請檢查配對並重新選擇。")
        case .busy:
            return cabinText("Wait for the current change to finish.", "進行中の変更が終わるまでお待ちください。", "请等待当前更改完成。", "請等候目前的變更完成。")
        case .unpaired:
            return cabinText("Pair this iPad again to manage chats.", "会話を管理するには、このiPadをもう一度接続してください。",
                      "请重新配对这台 iPad 以管理对话。", "請重新配對這部 iPad 以管理對話。")
        case .disconnected:
            return cabinText("Reconnect before creating a chat.", "新しい会話を作る前に、再接続してください。", "请重新连接后再新建对话。", "請重新連線後再新增對話。")
        }
    }
}

extension LinkChatIssue {
    /// Only the settings picker may make a selection on a disconnected iPad.
    static func check(owner: String?, scope: String?, registered: Bool, localChoice: Bool,
                      verified: Bool, busy: Bool, state: LinkChatStorage.State) throws {
        guard let owner, let scope else { throw Self.unpaired }
        guard owner == scope else { throw Self.changed }
        guard verified else { throw Self.unpaired }
        guard !busy else { throw Self.busy }
        guard state == .ready else { throw state == .unavailable ? Self.storage : Self.invalidChats }
        guard localChoice || registered else { throw Self.disconnected }
    }

    static func classify(_ error: Error, state: LinkChatStorage.State?) -> Self {
        if let known = error as? Self { return known }
        if state?.canRepair == true { return .invalidChats }
        if error is CocoaError || state == .unavailable { return .storage }
        switch error {
        case LinkFailure.busy: return .busy
        case LinkFailure.locked, LinkFailure.storage, LinkFailure.noSpace: return .storage
        case LinkFailure.uncertain: return .unconfirmed
        case LinkFailure.revoked: return .unpaired
        default: return .disconnected
        }
    }
}
