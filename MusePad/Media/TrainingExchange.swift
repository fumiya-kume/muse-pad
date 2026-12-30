#if os(iOS)
import Foundation

extension MuseMedia {
    func requestTrainingSend() throws -> TrainingFlow {
        try authorizedCommand()
        guard let bus, call == nil, !bus.media.inCall, bus.link.activeChat == nil else { throw TrainingProblem.busy.failure }
        if let pending = training {
            // The automatic offer after recording can have one waiting command.
            // A second request cannot extend the same ticket or create another.
            guard !pending.claimed, pending.stage == .preparing || pending.stage == .sendReview,
                  trainingAllowed(pending), now < pending.deadline else { throw TrainingProblem.busy.failure }
            return pending
        }
        guard let set = choices.enrollment, set.valid else { throw TrainingProblem.missing.failure }
        guard set.transfer != .sent else { throw RoomFailure("Already sent. Wait for the trainer result.") }
        _ = try currentPreflight(for: set.route)
        let run = try newTraining(route: set.route, stage: .preparing, timeout: 179)
        run.setID = set.id
        showTraining(run)
        beginPreparation(run)
        return run
    }

    func beginPreparation(_ run: TrainingFlow) {
        guard let bus, trainingAllowed(run), let set = choices.enrollment, run.setID == set.id, set.valid,
              run.stage == .completion || run.stage == .preparing, set.transfer != .sent,
              !bus.media.inCall, bus.link.activeChat == nil else { cancelTraining(run, error: .changed); return }
        guard let check = try? currentPreflight(for: set.route) else { cancelTraining(run, error: .expired); return }
        run.transferDeadline = now + 179
        run.enter(.preparing, until: now + 59)
        run.work = Task { @MainActor [weak self, weak run] in
            guard let self, let run else { return }
            guard let port = self.bus?.linkAudio, !Task.isCancelled, self.trainingAllowed(run) else {
                self.cancelTraining(run, error: .changed)
                return
            }
            do {
                let ticket = try await port.prepareTraining(set.route, check, set.recordings)
                guard let bus = self.bus, !Task.isCancelled, self.trainingAllowed(run), self.now < run.deadline,
                      ticket.route == run.route, ticket.isCurrent else {
                    ticket.cancel()
                    self.cancelTraining(run, error: .changed)
                    return
                }
                run.ticket = ticket
                let window = min(120, ticket.expiresAt.timeIntervalSinceNow)
                guard window > 0 else { self.cancelTraining(run, error: .expired); return }
                run.enter(.sendReview, until: self.now + window, access: TrainingReviewAccess.unprotected(bus))
                run.work = nil
                bus.activity()
            } catch TrainerIssue.budget {
                self.cancelTraining(run, error: .budget)
            } catch TrainerIssue.expired {
                self.cancelTraining(run, error: .expired)
            } catch {
                self.cancelTraining(run, error: .changed)
            }
        }
    }

    func refuseTransfer(_ run: TrainingFlow, decision: UUID) {
        guard validPress(run, decision: decision, stage: .sendReview),
              run.ticket?.isCurrent == true, run.setID == choices.enrollment?.id else { return }
        var update = choices
        update.enrollment = nil
        update.declinedTransfer = true
        guard save(update) else { cancelTraining(run, error: .storage); return }
        endTraining(run, result: .failure(TrainingProblem.declined.failure),
                    message: cabinText("Declined. Local training recordings erased. Remove remote copies separately.",
                                       "辞退しました。端末内の学習用録音は消去しました。送信済みのコピーは別途消去してください。",
                 "已拒绝，设备上的训练录音已清除。请另行删除远程副本。", "已拒絕，裝置上的訓練錄音已清除。請另行刪除遠端副本。"))
    }

    func approveTransfer(_ run: TrainingFlow, decision: UUID, manual: Bool, checkedChat: Bool) {
        guard let bus, validPress(run, decision: decision, stage: .sendReview), let ticket = run.ticket,
              ticket.route == run.route, ticket.isCurrent, !bus.media.inCall, call == nil,
              bus.link.activeChat == nil, !bus.link.sending,
              run.route.destination != .ownerComputer || manual,
              let set = choices.enrollment, set.id == run.setID, set.transfer != .sent,
              set.transfer != .unconfirmed || checkedChat,
              (try? currentPreflight(for: run.route)) != nil else { return }
        // Persist uncertainty before the first possible network side effect.
        // A crash, lock or lost receipt can never cause an automatic retry.
        var inFlight = choices
        inFlight.enrollment?.transfer = .unconfirmed
        guard save(inFlight) else { cancelTraining(run, error: .storage); return }
        run.enter(.sending, until: min(now + 55, run.transferDeadline))
        run.work = Task { @MainActor [weak self, weak run] in
            guard let self, let run else { ticket.cancel(); return }
            guard !Task.isCancelled, self.trainingAllowed(run), self.bus?.link.sending == false,
                  self.bus?.media.inCall == false, self.now < run.deadline, ticket.isCurrent else {
                self.cancelTraining(run, error: .changed)
                return
            }
            do {
                try await ticket.sendAfterLocalApproval(manualHandoffApproved: manual)
                guard !Task.isCancelled, self.trainingAllowed(run), run.stage == .sending,
                      self.choices.enrollment?.transfer == .unconfirmed, self.now < run.deadline else {
                    self.cancelTraining(run, error: .uncertain)
                    return
                }
                var sent = self.choices
                sent.enrollment?.transfer = .sent
                guard self.save(sent) else { self.cancelTraining(run, error: .uncertain); return }
                self.endTraining(run, result: .success([
                    "result": "sent",
                    "note": "Wait for training. When ready invite the owner before Change. Leave a message if absent. Remove copies after use."
                ]), message: cabinText("Sent to the selected chat. The current wake setting is unchanged.",
                                       "選択したチャットに送信しました。現在の呼びかけ設定は変わりません。",
                 "已发送到所选聊天。当前唤醒设置未更改。", "已傳送至所選聊天。目前的喚醒設定未更改。"))
            } catch {
                self.cancelTraining(run, error: .uncertain)
            }
        }
    }

    func requestTrainingResult(file: String) throws -> TrainingFlow {
        try authorizedCommand()
        guard let bus, training == nil, call == nil, !bus.media.inCall, bus.link.activeChat == nil else {
            throw TrainingProblem.busy.failure
        }
        let path = try AudioInput.path(file)
        guard path.hasSuffix(".mrwake"), (path as NSString).lastPathComponent != ".mrwake" else {
            throw RoomFailure("Use a .mrwake file in the current workspace.")
        }
        guard let set = choices.enrollment, set.valid else { throw TrainingProblem.missing.failure }
        guard set.transfer != .recorded else { throw RoomFailure("Send approval is required before importing a result.") }
        guard let download = bus.download else { throw TrainingProblem.download.failure }
        let run = try newTraining(route: set.route, stage: .validating, timeout: 59)
        run.transferDeadline = now + 119
        run.setID = set.id
        showTraining(run)
        run.work = Task { @MainActor [weak self, weak run] in
            guard let self, let run else { return }
            guard self.trainingAllowed(run), !Task.isCancelled else {
                self.cancelTraining(run, error: .changed)
                return
            }
            let data: Data
            do {
                data = try await download(path, 1_000_000)
            } catch {
                self.cancelTraining(run, error: .download)
                return
            }
            guard self.trainingAllowed(run), !Task.isCancelled, self.now < run.deadline else {
                self.cancelTraining(run, error: .changed)
                return
            }
            guard !data.isEmpty, data.count <= 1_000_000 else {
                self.cancelTraining(run, error: .invalid)
                return
            }
            do {
                let candidate = try await Self.checkedWake(data, set: set)
                guard let bus = self.bus, self.trainingAllowed(run), !Task.isCancelled, self.now < run.deadline,
                      run.stage == .validating, candidate.label == run.route.label else {
                    self.cancelTraining(run, error: .changed)
                    return
                }
                run.candidate = candidate
                run.enter(.changeReview, until: self.now + 60, access: TrainingReviewAccess.unprotected(bus))
                run.work = nil
                bus.activity()
            } catch TrainerIssue.unsupported {
                self.cancelTraining(run, error: .unsupported)
            } catch TrainerIssue.phrase, TrainerIssue.enrollment {
                self.cancelTraining(run, error: .mismatch)
            } catch {
                self.cancelTraining(run, error: .invalid)
            }
        }
        return run
    }

    /// Run replay away from the display actor, inheriting cancellation.
    nonisolated private static func checkedWake(_ data: Data, set: WakeEnrollment) async throws -> ApprovedWake {
        try Task.checkCancellation()
        let profile = try TrainedWakeProfile.validated(data, label: set.route.label, recordings: set.recordings)
        try Task.checkCancellation()
        return ApprovedWake(label: set.route.label, bytes: data, digest: profile.digest)
    }

    func approveChange(_ run: TrainingFlow, decision: UUID) {
        guard let bus, validPress(run, decision: decision, stage: .changeReview), let candidate = run.candidate,
              candidate.label == run.route.label, let set = choices.enrollment, set.id == run.setID,
              set.transfer != .recorded, !bus.media.inCall else { return }
        guard (try? candidate.restore()) != nil else { cancelTraining(run, error: .invalid); return }
        var update = choices
        update.trained = candidate
        update.method = .trained
        update.enrollment = nil
        update.declinedTransfer = nil
        // A failed protected write must leave both the previous detector and
        // the exact recordings used for validation available for another attempt.
        guard save(update) else { cancelTraining(run, error: .storage); return }
        recognitionFailures = 0
        warning = nil
        endTraining(run, result: .success([
            "result": "in use", "wake_word": candidate.label.phrase,
            "note": "Local enrollment erased. Remove the ZIP, recordings and temporary model from the trainer and chat."
        ]), message: cabinText("Wake phrase changed. Remove the ZIP, samples and temporary model from the trainer and chat.",
                               "呼びかけを変更しました。学習先とチャットのZIP、録音、一時モデルを消去してください。",
                 "唤醒短语已更改。请从训练设备和聊天中删除 ZIP、样本及临时模型。", "喚醒詞已更改。請從訓練裝置和聊天中刪除 ZIP、樣本及暫存模型。"))
    }
}
#endif
