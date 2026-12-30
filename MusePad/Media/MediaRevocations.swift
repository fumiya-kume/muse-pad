#if os(iOS)
import Foundation
import SwiftUI
import UIKit

/// A second, small protected record can only narrow an existing choice.
/// It never contains recordings, profile data or a replacement operation.
struct MediaRevocations: Codable, Equatable {
    enum Kind: String, Codable {
        case wake, handsFree, connect, share, control, volume, shortcuts, replies, backup
    }
    var revoked = Set<Kind>()
    var actions = Set<SpokenAction>()
    var widgets = Set<String>()
    var disabled = Set<String>()
    var removed = Set<String>()

    init(_ kinds: Set<Kind> = []) { revoked = kinds }

    init(from old: MediaChoices, to next: MediaChoices) {
        if old.enabled && !next.enabled { revoked.insert(.wake) }
        if old.handsFree && !next.handsFree { revoked.insert(.handsFree) }
        if old.musicConnected && !next.musicConnected { revoked.insert(.connect) }
        if old.shareMusic && !next.shareMusic { revoked.insert(.share) }
        if old.controlMusic && !next.controlMusic { revoked.insert(.control) }
        if old.allowVolume && !next.allowVolume { revoked.insert(.volume) }
        if old.spokenNotes && !next.spokenNotes { revoked.insert(.replies) }
        if old.syntheticBackup && !next.syntheticBackup { revoked.insert(.backup) }
        if old.shortcuts.enabled && !next.shortcuts.enabled { revoked.insert(.shortcuts) }
        actions = next.shortcuts.disabled.subtracting(old.shortcuts.disabled)
        widgets = next.shortcuts.disabledWidgets.subtracting(old.shortcuts.disabledWidgets)
        let retained = Set(next.shortcuts.saved.map { QuickBook.revocationKey($0.phrase) })
        let silenced = Set(next.shortcuts.saved.filter { $0.disabled == true }.map { QuickBook.revocationKey($0.phrase) })
        for saved in old.shortcuts.saved {
            let key = QuickBook.revocationKey(saved.phrase)
            if !retained.contains(key) { removed.insert(key) }
            else if saved.disabled != true && silenced.contains(key) { disabled.insert(key) }
        }
    }

    var isEmpty: Bool { self == MediaRevocations() }

    mutating func merge(_ other: Self) {
        revoked.formUnion(other.revoked)
        actions.formUnion(other.actions)
        widgets.formUnion(other.widgets)
        disabled.formUnion(other.disabled)
        removed.formUnion(other.removed)
    }

    func applying(to saved: MediaChoices) -> MediaChoices {
        guard !isEmpty else { return saved }
        var result = saved
        if revoked.contains(.wake) { result.enabled = false }
        if revoked.contains(.handsFree) { result.handsFree = false }
        if revoked.contains(.connect) {
            result.musicConnected = false
            result.shareMusic = false
            result.controlMusic = false
        }
        if revoked.contains(.share) { result.shareMusic = false }
        if revoked.contains(.control) { result.controlMusic = false }
        if revoked.contains(.volume) { result.allowVolume = false }
        if revoked.contains(.replies) { result.spokenNotes = false }
        if revoked.contains(.backup) { result.syntheticBackup = false }
        if revoked.contains(.shortcuts) { result.shortcuts.enabled = false }
        result.shortcuts.disabled.formUnion(actions)
        result.shortcuts.disabledWidgets.formUnion(widgets)
        for item in saved.shortcuts.saved {
            let key = QuickBook.revocationKey(item.phrase)
            let legacy = QuickBook.key(item.phrase)
            if removed.contains(key) || removed.contains(legacy) {
                _ = try? result.shortcuts.remove(item.phrase)
            } else if disabled.contains(key) || disabled.contains(legacy) {
                result.shortcuts.setEnabled(false, phrase: item.phrase)
            }
        }
        return result
    }
}

enum MediaSaveIssue: Equatable {
    case notSaved, restrictionsSaved, untilQuit

    var guidance: String {
        switch self {
        case .notSaved:
            return cabinText(
                "The change couldn’t be saved. Check storage on your iPad, then choose the setting again.",
                "変更を保存できません。iPadの空き容量を確認して、もう一度設定してください。",
                "无法保存更改。请检查 iPad 的可用储存空间，然后重新设置。",
                "無法儲存變更。請檢查 iPad 的可用儲存空間，然後重新設定。")
        case .restrictionsSaved:
            return cabinText(
                "Restrictions are saved separately and remain in effect. Retry saving them to your audio settings when available. Repeat any other changes that failed.",
                "停止や取消は別に保存し、反映しています。音声設定の復旧後に再保存してください。それ以外の変更で失敗したものは、もう一度操作してください。",
                "已单独保存并应用停用或撤销的选择。音频设置恢复后，请重试保存。其他未保存的更改需要重新操作。",
                "已另外儲存並套用停用或撤銷的選擇。音訊設定恢復後，請重試儲存。其他未儲存的變更需要重新操作。")
        case .untilQuit:
            return cabinText(
                "Your restrictions apply until MusePad quits. Previous permissions may return on restart. Free up storage and retry before closing. You can also turn off microphone or music access in iPad Settings.",
                "停止や取消を保存できず、再起動すると以前の許可に戻る場合があります。MusePadを閉じる前に空き容量を確認し、再保存してください。iPadの設定でもマイクやミュージックの許可を取り消せます。",
                "停用或撤销的选择仅在退出 MusePad 前生效。重启后原权限可能恢复。请先腾出空间并重试保存。也可以在 iPad 设置中关闭麦克风或音乐访问权限。",
                "停用或撤銷的選擇僅在結束 MusePad 前生效。重新啟動後原權限可能恢復。請先騰出空間並重試儲存。也可以在 iPad 設定中關閉麥克風或音樂取用權限。")
        }
    }
}

struct MediaSaveNotice: View {
    @ObservedObject var media: MuseMedia
    @Environment(\.openURL) private var openURL

    var body: some View {
        if let issue = media.saveIssue {
            Section {
                Label(issue.guidance, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("media.storageWarning")
                if issue != .notSaved {
                    Button(cabinText("Retry saving", "再保存", "重试保存", "重試儲存")) {
                        media.retryMediaSave()
                    }.accessibilityIdentifier("media.retrySave")
                }
                if issue == .untilQuit, let url = URL(string: UIApplication.openSettingsURLString) {
                    Button(cabinText("Open iPad Settings", "iPadの設定を開く", "打开 iPad 设置", "開啟 iPad 設定")) {
                        openURL(url)
                    }
                }
            }
        }
    }
}
#endif
