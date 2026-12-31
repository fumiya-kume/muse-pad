#if os(iOS)
import Foundation
import SwiftUI

enum TrainingProblem {
    case busy, unavailable, missing, expired, changed, interrupted, declined, timeout
    case budget, invalid, download, uncertain, storage, mismatch, unsupported
    var failure: RoomFailure {
        switch self {
        case .busy: return RoomFailure("Training busy. Finish the call or pending decision first.")
        case .unavailable: return RoomFailure("Check the training destination and microphone in Conversation settings.")
        case .missing: return RoomFailure("No complete training set. Record a new set first.")
        case .expired: return RoomFailure("Refresh the trainer check in Conversation settings.")
        case .changed: return RoomFailure("The owner, destination or session changed.")
        case .interrupted: return RoomFailure("Training stopped. Review progress on the iPad.")
        case .declined: return RoomFailure("Owner declined. Do not repeat this request.")
        case .timeout: return RoomFailure("No answer. A new local decision is required.")
        case .budget: return RoomFailure("Training archive too large. Record shorter examples.")
        case .invalid: return RoomFailure("Profile unusable. Check the trainer version and sample set.")
        case .download: return RoomFailure("Cannot retrieve the trained profile from this workspace.")
        case .uncertain: return RoomFailure("Transfer unconfirmed. Check chat before another request.")
        case .storage: return RoomFailure("Unable to save protected data on this iPad.")
        case .mismatch: return RoomFailure("The profile does not match the approved enrollment.")
        case .unsupported: return RoomFailure("Unsupported trainer version or extractor.")
        }
    }
    var message: String {
        switch self {
        case .busy: return cabinText("Finish the current call or decision first.", "現在の通話や確認を終了してください。",
                 "请先结束当前通话或完成确认。", "請先結束目前通話或完成確認。")
        case .unavailable: return cabinText("Check the trainer and microphone in Conversation settings.",
                                            "会話の設定で学習先とマイクを確認してください。",
                 "请在“对话”设置中检查训练设备和麦克风。", "請在「對話」設定中檢查訓練裝置和麥克風。")
        case .missing: return cabinText("Complete all 25 recordings.", "25件の録音を完了してください。",
                 "请完成全部 25 条录音。", "請完成全部 25 則錄音。")
        case .expired: return cabinText("Run the compatibility check again.", "学習環境を再確認してください。",
                 "请重新检查兼容性。", "請重新檢查相容性。")
        case .changed: return cabinText("The session or chat changed. Nothing else will be sent.",
                                        "接続先またはチャットが変わったため、処理を停止しました。",
                 "会话或聊天已更改。不会再发送任何内容。", "工作階段或聊天已更改。不會再傳送任何內容。")
        case .interrupted: return cabinText("Stopped. Unfinished recordings were erased.",
                                            "中止しました。途中の録音を消去しました。",
                 "已停止。未完成的录音已清除。", "已停止。未完成的錄音已清除。")
        case .declined: return cabinText("Declined. Your wake setting is unchanged.", "辞退しました。呼びかけの設定は変わりません。",
                 "已拒绝。唤醒设置保持不变。", "已拒絕。喚醒設定保持不變。")
        case .timeout: return cabinText("Time expired. A completed set stays on this iPad.",
                                        "時間切れです。完了済みの録音はこのiPadに残ります。",
                 "已超时。完整的录音组会保留在此 iPad 上。", "已逾時。完整的錄音組會保留在此 iPad 上。")
        case .budget: return cabinText("The file is too large. Try shorter phrases.", "容量が上限を超えました。短めに録り直してください。",
                 "文件太大。请尝试录制较短的语句。", "檔案太大。請嘗試錄製較短的語句。")
        case .invalid: return cabinText("The result did not pass local checks. Your current wake setting is unchanged.",
                                        "学習結果を確認できません。現在の設定は変わりません。",
                 "结果未通过设备端检查。当前唤醒设置保持不变。", "結果未通過裝置端檢查。目前的喚醒設定保持不變。")
        case .download: return cabinText("Could not download the training result.", "学習結果を取得できません。",
                 "无法下载训练结果。", "無法下載訓練結果。")
        case .uncertain: return cabinText("The file may already be in the chat. Check before sending again.",
                                          "すでに届いている可能性があります。再送前にチャットを確認してください。",
                 "文件可能已在聊天中。再次发送前请先检查。", "檔案可能已在聊天中。再次傳送前請先檢查。")
        case .storage: return cabinText("Unable to update protected storage.", "保護されたデータを更新できません。",
                 "无法更新受保护的存储。", "無法更新受保護的儲存空間。")
        case .mismatch: return cabinText("This result belongs to another phrase or recording set.",
                                         "呼びかけの言葉または録音セットが一致しません。",
                 "此结果对应其他短语或录音组。", "此結果對應其他詞語或錄音組。")
        case .unsupported: return cabinText("The trainer version is incompatible.", "学習ツールのバージョンが一致しません。",
                 "训练工具版本不兼容。", "訓練工具版本不相容。")
        }
    }
}

/// A flow is tied to a single foreground epoch and one route. Each transition
/// issues a new local decision ID, so a delayed tap from a dismissed card cannot
/// approve a later action even if its wording happens to be identical.
@MainActor final class TrainingFlow: ObservableObject {
    enum Stage {
        case recordReview, waiting, recording, completion, preparing, sendReview, sending, validating, changeReview
        var mayShareCall: Bool { self == .recordReview || self == .waiting }
        var review: Bool { self == .recordReview || self == .sendReview || self == .changeReview }
        var dependsOnApproval: Bool { self == .waiting || self == .recording || self == .sending }
    }

    let owner: String
    let generation: UUID
    let route: LinkTrainingRoute
    private let selectionRevision: UInt64
    private let permissionRevision: UInt64
    var setID: UUID?
    @Published private(set) var stage: Stage
    @Published private(set) var decision = UUID()
    @Published private(set) var access: TrainingReviewAccess?
    @Published private(set) var reviewExpired = false
    var verified: Bool { access != nil }
    @Published var verifying = false
    @Published var progress = 0
    @Published var moving = false
    @Published var listening = false
    @Published var hint = ""
    @Published var seconds: Int = 0

    var deadline: Double
    var nextTry: Double?
    var transferDeadline = Double.infinity
    var capture: EnrollmentCapture?
    var ticket: LinkTrainingTicket?
    var candidate: ApprovedWake?
    var work: Task<Void, Never>?
    var verification: Task<Void, Never>?
    var result: Result<RoomCommand.Object, RoomFailure>?
    var claimed = false

    init(owner: String, generation: UUID, route: LinkTrainingRoute, stage: Stage, deadline: Double, bus: RoomBus) {
        self.owner = owner
        self.generation = generation
        self.route = route
        self.stage = stage
        self.deadline = deadline
        selectionRevision = bus.shortcutDestinationRevision
        permissionRevision = bus.chatPermissionRevision
    }

    func stillSelected(in bus: RoomBus) -> Bool {
        // Recording may wait for the current call to end. Leaving that
        // same chat for a different one retires all stages of this request.
        selectionRevision == bus.shortcutDestinationRevision && permissionRevision == bus.chatPermissionRevision &&
            bus.link.verifiedChatSelection == route.chatDestination &&
            (bus.link.activeChat == nil ||
                (bus.link.activeChat == route.chatName && bus.link.activeChatID == route.chatDestination.id))
    }
    func review(using access: TrainingReviewAccess?) {
        guard stage.review else { return }
        self.access = access
        reviewExpired = false
        // Also reset the view's local acknowledgements, including manual
        // handoff and any confirmation of an earlier uncertain upload.
        decision = UUID()
    }

    func expireReview() {
        guard stage.review else { return }
        review(using: nil)
        reviewExpired = true
    }

    func enter(_ stage: Stage, until deadline: Double, access: TrainingReviewAccess? = nil) {
        self.stage = stage
        self.deadline = deadline
        reviewExpired = false
        if !stage.dependsOnApproval { self.access = access }
        decision = UUID()
        seconds = 0
        hint = ""
        listening = false
    }

    func release() {
        access = nil
        verifying = false
        verification?.cancel()
        verification = nil
        work?.cancel()
        work = nil
        ticket?.cancel()
        ticket = nil
        candidate = nil
        capture?.erase()
        capture = nil
    }
}

extension MuseMedia {
    var trainingSettingsAccess: TrainingReviewAccess? { TrainingSettingsStatus(self).access }

    var trainerReady: Bool {
        hasCurrentOwner && approvedTrainer?.current(owner: owner, generation: generation) == true
    }

    func verifyTrainer(_ input: String, destination: TrainerDestination, manual: Bool) {
        guard let bus, training == nil, let owner, trainingSettingsAccess != nil,
              !conditions.pendingDecision, !bus.browserVisible, !bus.phoneBusy, !bus.phonePromptVisible else { return }
        approvedTrainer = nil
        do {
            guard destination != .ownerComputer || manual else { throw TrainerIssue.preflight }
            let check = try TrainerPreflight.verify(Data(input.utf8), destination: destination)
            approvedTrainer = ApprovedTrainer(receipt: check, owner: owner, generation: generation,
                                               manual: destination == .ownerComputer && manual)
            trainingNotice = cabinText("Compatibility checked. Recording still needs your approval.",
                                       "学習環境を確認しました。録音には別の承認が必要です。",
                 "已检查兼容性。录音仍需你另行同意。", "已檢查相容性。錄音仍需你另行同意。")
        } catch TrainerIssue.expired {
            trainingNotice = TrainingProblem.expired.message
        } catch {
            trainingNotice = cabinText("Check the destination, version, available space and self-test result.",
                                       "学習先、バージョン、空き容量と動作テストの結果を確認してください。",
                 "请检查目标设备、版本、可用空间和自检结果。", "請檢查目標裝置、版本、可用空間和自我測試結果。")
        }
    }

    func trainedUnavailable() {
        stopStandby()
        damaged = true
        warning = cabinText("This trained detector is unavailable. Choose another method or remove it.",
                            "学習した検出方法を利用できません。別の方法を選ぶか削除してください。",
                 "此训练完成的检测器不可用。请改用其他方式或移除它。", "此訓練完成的偵測器無法使用。請改用其他方式或移除它。")
    }

    func selectTrained() {
        guard let access = trainingSettingsAccess, let trained = choices.trained else { return }
        selectTrained(approvedBy: access, digest: trained.digest)
    }

    func selectTrained(approvedBy access: TrainingReviewAccess, digest: Data) {
        guard trainingSettingsAccess == access, training == nil,
              let trained = choices.trained, trained.digest == digest else { return }
        guard (try? trained.restore()) != nil else {
            trainedUnavailable()
            return
        }
        stopStandby()
        var update = choices
        update.method = .trained
        if save(update, recover: true) { warning = nil; recognitionFailures = 0 }
    }

    func eraseTrainingRecordings(approvedBy access: TrainingReviewAccess, id: UUID) throws {
        guard trainingSettingsAccess == access, choices.enrollment?.id == id else { throw TrainingProblem.changed.failure }
        _ = try deleteEnrollment()
    }

    func removeTrained(approvedBy access: TrainingReviewAccess, digest: Data) {
        guard trainingSettingsAccess == access, choices.trained?.digest == digest, training == nil else { return }
        stopStandby()
        var update = choices
        update.trained = nil
        if update.method == .trained { update.method = .paused; update.enabled = false }
        if save(update, recover: true) { warning = nil }
    }

    /// Keep the current owner, protected chat and VM binding through every
    /// suspended operation, including the final local button press.
    func trainingAllowed(_ run: TrainingFlow, starting: Bool = false) -> Bool {
        guard let bus, (starting ? training == nil : training === run), run.result == nil, run.generation == generation,
              run.owner == owner, owner == bus.link.owner, physicalAccess, conditions.ready,
              conditions.linked, !conditions.autoRest, bus.link.status == .ready,
              run.stillSelected(in: bus), !bus.browserVisible, !bus.phoneCardVisible,
              !bus.phonePromptVisible, bus.spokenPromptID == nil, !recordingNote, sound == nil,
              call == nil || (call?.chat == run.route.chatName && call?.thread == run.route.chatDestination.id),
              speechID == nil, practice == nil, !testing, pendingAction == nil,
              !conditions.modal || run.verifying, !bus.link.sending || run.stage == .sending,
              run.stage.mayShareCall || (call == nil && bus.link.activeChat == nil),
              bus.linkAudio.training?.matchesCurrentChat(run.route) == true else { return false }
        if run.stage.dependsOnApproval, run.access?.permits(bus) != true { return false }
        if let setID = run.setID {
            guard choices.enrollment?.id == setID, choices.enrollment?.route == run.route else { return false }
        }
        return true
    }

    func showTraining(_ flow: TrainingFlow) {
        guard let bus else { return }
        stopStandby()
        training = flow
        trainingNotice = nil
        bus.trainingVisible = true
        if let call { synchronizePrivacy(call, held: true) }
        bus.activity()
    }

    func endTraining(_ run: TrainingFlow, result: Result<RoomCommand.Object, RoomFailure>, message: String?) {
        guard training === run, run.result == nil else { return }
        run.result = result
        run.release()
        if call == nil {
            device.stop()
            closingCueUntil = 0
            bus?.media.capturing = false
            bus?.media.level = 0
        }
        blockedUntil = now + 1
        training = nil
        bus?.trainingVisible = false
        trainingNotice = message
        if let message, run.generation == generation, run.owner == owner, conditions.foreground {
            bus?.notify(message)
        }
    }

    func cancelTraining(_ run: TrainingFlow, error: TrainingProblem) {
        let problem: TrainingProblem = run.stage == .sending ? .uncertain : error
        endTraining(run, result: .failure(problem.failure), message: problem.message)
    }

    func recheckTrainingAuthority() {
        guard let bus, let run = training, let access = run.access, !access.hasAuthority(bus) else { return }
        if run.stage.review {
            // The request can still be reviewed afresh, within its original
            // deadline. It is not a refusal and must not erase recordings.
            run.expireReview()
        } else if run.stage.dependsOnApproval {
            cancelTraining(run, error: .interrupted)
        }
    }

    func unlockTraining(_ run: TrainingFlow, decision: UUID) {
        guard let bus, trainingAllowed(run), run.stage.review, !run.verifying, run.decision == decision,
              !run.verified, bus.trainingVisible, now < run.deadline, now < run.transferDeadline,
              let authorize = bus.reviewTraining else { return }
        let phone = bus.trainingPhoneRevision
        let policy = bus.trainingPolicyRevision
        run.verifying = true
        run.verification = Task { @MainActor [weak self, weak run] in
            guard !Task.isCancelled, let run, self?.training === run, run.decision == decision else { return }
            let access = await authorize()
            // Let the native approval sheet relinquish its presentation slot.
            for _ in 0..<10 {
                guard self?.conditions.modal == true, !Task.isCancelled else { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let self, !Task.isCancelled, self.training === run, run.decision == decision else { return }
            run.verifying = false
            run.verification = nil
            guard let bus = self.bus, let access, self.trainingAllowed(run), bus.trainingVisible,
                  self.now < run.deadline, self.now < run.transferDeadline else {
                self.cancelTraining(run, error: .interrupted)
                return
            }
            guard policy == bus.trainingPolicyRevision, access.permits(bus) else {
                run.expireReview()
                return
            }
            if case .trustedPhone(let accepted) = access.basis, phone != accepted {
                run.expireReview()
                return
            }
            run.review(using: access)
        }
    }

    func validPress(_ run: TrainingFlow, decision: UUID, stage: TrainingFlow.Stage) -> Bool {
        guard let bus else { return false }
        return trainingAllowed(run) && run.stage == stage && run.access?.permits(bus) == true && !run.verifying &&
        decision == run.decision && now < run.deadline && now < run.transferDeadline && bus.trainingVisible
    }

    func updateTraining(_ run: TrainingFlow, now time: Double) {
        recheckTrainingAuthority()
        guard let bus, trainingAllowed(run) else { cancelTraining(run, error: .changed); return }
        guard time < run.transferDeadline else { cancelTraining(run, error: .timeout); return }
        if run.stage == .completion && time >= run.deadline {
            device.stop()
            beginPreparation(run)
            return
        }
        guard time < run.deadline else { cancelTraining(run, error: .timeout); return }
        let remaining = Int(ceil(run.deadline - time))
        if remaining != run.seconds { run.seconds = remaining }
        switch run.stage {
        case .waiting:
            guard call == nil, bus.link.activeChat == nil, !bus.media.inCall else {
                run.nextTry = nil
                return
            }
            if !bus.trainingVisible { bus.trainingVisible = true }
            if run.nextTry == nil { run.nextTry = time + 2 }
            guard let instant = run.nextTry, time >= instant, time >= closingCueUntil else { return }
            beginEnrollmentRecording(run)
        case .sendReview:
            if run.ticket?.isCurrent != true { cancelTraining(run, error: .timeout) }
        default: break
        }
    }
}
#endif
