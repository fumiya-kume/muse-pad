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
            return cabinText("Use 1–32 characters and a name other than Main.", "主会話の名称を避け、1〜32文字で入力してください。")
        case .duplicate:
            return cabinText("That chat already exists. Choose it from the list.", "同じ名前の会話があります。一覧から選んでください。")
        case .unknown:
            return cabinText("This chat isn’t on this iPad. Check the list.", "この端末にない会話です。一覧を確認してください。")
        case .invalidChats:
            return cabinText("Check the saved chat list before continuing.", "続ける前に、保存された会話の一覧を確認してください。")
        case .confirmation:
            return cabinText("Review and approve the first message before sending.", "送信前に最初の投稿内容を確認し、許可してください。")
        case .unconfirmed:
            return cabinText("This chat may already exist. Check Muse on your phone for the first message before creating another.",
                             "すでに作成された可能性があります。再度作成する前に、スマートフォンのMuseで最初の投稿を確認してください。")
        case .storage:
            return cabinText("Couldn’t save the change. Check storage and the chat in Muse before sending again.",
                             "変更を保存できませんでした。再送前に空き容量とMuseの会話を確認してください。")
        case .changed:
            return cabinText("The connected destination changed. Check the pairing and choose again.", "接続先が変わりました。登録を確認し、選び直してください。")
        case .busy:
            return cabinText("Wait for the current change to finish.", "進行中の変更が終わるまでお待ちください。")
        case .unpaired:
            return cabinText("Pair this iPad again to manage chats.", "会話を管理するには、このiPadをもう一度接続してください。")
        case .disconnected:
            return cabinText("Reconnect before creating a chat.", "新しい会話を作る前に、再接続してください。")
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
