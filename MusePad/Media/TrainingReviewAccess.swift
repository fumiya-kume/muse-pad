#if os(iOS)
import Foundation

/// A review can be opened by a real local unlock, by the owner's authorized
/// phone, or on an intentionally unprotected iPad. None authorizes the final
/// action. A phone reconnection can never revive a previous review.
struct TrainingReviewAccess: Equatable {
    enum Basis: Equatable {
        case unprotected
        case localOwner
        case trustedPhone(UInt64)
    }
    let basis: Basis
    private let owner: String
    private let policy: UInt64
    private let gate: UInt64
    private let settingsSession: UUID?

    @MainActor init?(_ bus: RoomBus, locallyUnlocked: Bool, settingsSession: UUID? = nil) {
        guard let owner = bus.link.verifiedMediaOwner, bus.conditions.owner == owner,
              bus.conditions.foreground, bus.chatAllowed else { return nil }
        self.owner = owner
        self.settingsSession = settingsSession
        policy = bus.trainingPolicyRevision
        gate = bus.chatPermissionRevision
        if !bus.passcodeSet { basis = .unprotected }
        else if locallyUnlocked { basis = .localOwner }
        else if bus.trustedDevicePresent { basis = .trustedPhone(bus.trainingPhoneRevision) }
        else { return nil }
    }

    /// This check may run inside Phone's link observer. Do not read link
    /// until its assignment has completed.
    @MainActor func hasAuthority(_ bus: RoomBus) -> Bool {
        guard bus.trainingPolicyRevision == policy, bus.chatAllowed,
              bus.chatPermissionRevision == gate else { return false }
        switch basis {
        case .unprotected: return !bus.passcodeSet
        case .localOwner: return bus.passcodeSet
        case .trustedPhone(let revision):
            return bus.passcodeSet && bus.trustedDevicePresent && bus.trainingPhoneRevision == revision
        }
    }

    @MainActor func permits(_ bus: RoomBus) -> Bool {
        hasAuthority(bus) && bus.conditions.foreground && bus.conditions.owner == owner &&
            bus.link.verifiedMediaOwner == owner
    }

    @MainActor static func unprotected(_ bus: RoomBus) -> Self? {
        guard !bus.passcodeSet else { return nil }
        return Self(bus, locallyUnlocked: false)
    }
}

/// Local detector changes require the current settings authorization.
/// Recording checks microphone input and the live Muse connection separately.
enum TrainingSettingsStatus: Equatable {
    case available(TrainingReviewAccess)
    case verification, phone, call, busy

    @MainActor init(_ media: MuseMedia) {
        guard let bus = media.bus, media.hasCurrentOwner, bus.conditions.foreground,
              bus.conditions.authorized, bus.conditions.modal,
              !bus.conditions.manualRest, !bus.conditions.autoRest else {
            self = .verification
            return
        }
        if bus.phoneBusy || bus.conditions.phoneBusy || bus.phoneCardVisible ||
            media.call != nil || bus.media.inCall || bus.media.invitation != nil ||
            bus.conditions.inCall || bus.conditions.preserveCall {
            self = .call
            return
        }
        guard bus.chatAllowed else { self = .phone; return }
        guard let access = bus.trainingSettingsAccess(), access.permits(bus) else {
            self = .verification
            return
        }
        if media.training != nil || media.practicing || media.testing || media.permissionWaiting ||
            media.recordingNote || bus.conditions.pendingDecision || bus.phonePromptVisible ||
            bus.spokenPromptID != nil || bus.browserVisible || bus.trainingVisible {
            self = .busy
            return
        }
        self = .available(access)
    }

    var access: TrainingReviewAccess? {
        if case .available(let access) = self { return access }
        return nil
    }

    func message(in language: CabinLanguage = .current) -> String? {
        switch self {
        case .available: return nil
        case .verification:
            return language.select(
                "Return to the room, unlock this iPad and reopen Settings. Verify your identity if asked.",
                "部屋に戻り、iPadのロックを解除して「設定」を開き直してください。本人確認を求められたら、確認を済ませてください。",
                "请返回房间，解锁这台 iPad 并重新打开“设置”。如有提示，请验证身份。",
                "請返回房間，解鎖這部 iPad 並重新開啟「設定」。如有提示，請驗證身分。")
        case .phone:
            return language.select(
                "Check “Require iPhone to talk” in Settings → Phone. If required and no iPhone is paired, start pairing in MusePad on iPhone and tap “Find an iPhone” on iPad. If already paired, allow presence on iPhone and tap “Reconnect” on iPad if needed.",
                "「設定」→「スマートフォン」で「会話にはiPhoneが必要」を確認してください。必須で未登録の場合は、iPhone版MusePadで登録を開始し、iPadで「iPhoneを探す」を選びます。登録済みの場合はiPhoneで在席確認を許可し、必要に応じてiPadで「再接続」を選んでください。",
                "请在“设置”→“手机”中检查“对话时必须有 iPhone 在附近”。如果已开启且尚未配对，请在 iPhone 版 MusePad 上开始配对，再在 iPad 上轻点“查找 iPhone”。如果已配对，请在 iPhone 上允许确认在附近，必要时在 iPad 上轻点“重新连接”。",
                "請在「設定」→「手機」中檢查「對話時必須有 iPhone 在附近」。若已開啟且尚未配對，請在 iPhone 版 MusePad 上開始配對，再於 iPad 上點一下「尋找 iPhone」。若已配對，請在 iPhone 上允許確認在附近，必要時在 iPad 上點一下「重新連線」。")
        case .call:
            return language.select(
                "Wait for all calls to end. If audio stays paused, check your iPhone before manually releasing the pause in Settings → Phone.",
                "すべての通話が終わるまでお待ちください。音声の一時停止が続く場合は、iPhoneで終話を確認してから「設定」→「スマートフォン」で手動で解除してください。",
                "请等待所有通话结束。如果音频仍处于暂停状态，请先在 iPhone 上确认通话已结束，再到“设置”→“手机”中手动解除暂停。",
                "請等待所有通話結束。若音訊仍處於暫停狀態，請先在 iPhone 上確認通話已結束，再到「設定」→「手機」中手動解除暫停。")
        case .busy:
            return language.select(
                "Finish the current recording, test or review, then return to Wake training.",
                "進行中の録音、テスト、確認を終えてから「呼びかけの学習」に戻ってください。",
                "请先结束当前的录音、测试或确认，再返回唤醒训练。",
                "請先結束目前的錄音、測試或確認，再返回喚醒訓練。")
        }
    }
}
#endif
