#if os(iOS)
import Foundation

extension MuseMedia {
    func requestEnrollment(phrase: String, reading: String,
                           settingsAccess: TrainingReviewAccess? = nil) throws -> RoomCommand.Object {
        try authorizedCommand()
        guard let label = WakeLabel(phrase, reading: reading) else {
            throw RoomFailure("Use 1–20 characters and a kana reading of 4–12 beats.")
        }
        guard training == nil else { throw TrainingProblem.busy.failure }
        guard let approvedTrainer, trainerReady, DeviceAudio.microphoneGranted else {
            throw TrainingProblem.unavailable.failure
        }
        guard let bus, let route = try? bus.linkAudio.trainingRoute(
            label, approvedTrainer.receipt, manualHandoffApproved: approvedTrainer.manual
        ) else { throw TrainingProblem.changed.failure }
        let flow = try newTraining(route: route, stage: .recordReview, timeout: 120)
        if let settingsAccess, !settingsAccess.permits(bus) { throw TrainingProblem.changed.failure }
        flow.review(using: settingsAccess ?? TrainingReviewAccess.unprotected(bus))
        showTraining(flow)
        return ["result": "Awaiting local Record approval. Recording starts after the conversation.",
                "phrase": label.phrase, "lines": TrainerLine.plan.count,
                "note": "Allow three minutes in a quiet place. Move once to two meters. Send and Change require separate local decisions."]
    }

    func approveRecording(_ run: TrainingFlow, decision: UUID) {
        guard let bus, validPress(run, decision: decision, stage: .recordReview) else { return }
        guard (try? currentPreflight(for: run.route)) != nil, DeviceAudio.microphoneGranted else {
            cancelTraining(run, error: .expired)
            return
        }
        run.enter(.waiting, until: now + 600)
        if call != nil {
            bus.trainingVisible = false
        } else {
            run.nextTry = now + 2
        }
        bus.activity()
    }

    func beginEnrollmentRecording(_ run: TrainingFlow) {
        guard let bus, trainingAllowed(run), run.stage == .waiting, now < run.deadline, bus.trainingVisible,
              call == nil, bus.link.activeChat == nil, !bus.media.inCall, !waitingForClose, !cleanupPending else { return }
        guard (try? currentPreflight(for: run.route)) != nil else { cancelTraining(run, error: .expired); return }
        guard DeviceAudio.microphoneGranted else { cancelTraining(run, error: .unavailable); return }
        do {
            try capture(.recording)
        } catch {
            device.stop()
            run.hint = cabinText("Waiting for the microphone. Check your input device.",
                                 "マイクが空くのを待っています。接続を確認してください。",
                 "正在等待麦克风。请检查输入设备。", "正在等候麥克風。請檢查輸入裝置。")
            run.nextTry = now + 3
            return
        }
        guard trainingAllowed(run), device.capturing else { cancelTraining(run, error: .changed); return }
        // A queued replacement keeps the last set until the new input is running.
        if choices.enrollment != nil || choices.declinedTransfer != nil {
            var replacement = choices
            replacement.enrollment = nil
            replacement.declinedTransfer = nil
            guard save(replacement) else { cancelTraining(run, error: .storage); return }
        }
        let length = enrollmentCue()
        let start = now
        run.enter(.recording, until: start + 90)
        run.hint = cabinText("A moment of quiet…", "少し静かにしてください…",
                 "请安静片刻…", "請安靜片刻…")
        run.capture = EnrollmentCapture(now: start, cueLength: length)
        bus.media.capturing = true
        bus.activity()
    }

    private func enrollmentCue() -> Double {
        let duration = device.cue()
        let span = duration > 0 ? duration + device.outputLatency + device.inputLatency : 0
        device.discardCaptured(before: now + span + 0.070)
        return span
    }

    func movedForRecording(_ run: TrainingFlow, decision: UUID) {
        guard let bus, trainingAllowed(run), run.stage == .recording, run.moving, run.decision == decision,
              now < run.deadline, run.capture?.waitingToMove == true else { return }
        let length = enrollmentCue()
        run.capture?.moved(now: now + 5, cueLength: length)
        run.moving = false
        run.hint = cabinText("Step back now. Wait for the microphone symbol.", "離れてからマイクの表示をお待ちください。",
                 "请退后，等到麦克风图标出现。", "請退後，等到麥克風圖示出現。")
        bus.activity()
    }

    func trainingInput(_ block: [Int16], flow run: TrainingFlow) {
        guard let bus, trainingAllowed(run), run.stage == .recording, bus.trainingVisible, DeviceAudio.microphoneGranted else {
            cancelTraining(run, error: .interrupted)
            return
        }
        let time = now
        guard let event = run.capture?.append(block, now: time) else {
            cancelTraining(run, error: .interrupted)
            return
        }
        switch event {
        case .settling: return
        case .timedOut: cancelTraining(run, error: .timeout)
        case .speaking:
            if !run.listening {
                run.listening = true
                run.hint = cabinText("Speak now", "話してください",
                 "现在请说话", "現在請說話")
            }
        case .retry(let problem):
            run.listening = false
            switch problem {
            case .short: run.hint = cabinText("Too short. Say the whole line.", "短すぎます。最後まで話してください。",
                 "太短了。请说完整句话。", "太短了。請說完整句話。")
            case .long: run.hint = cabinText("Too long. Pause when you finish.", "長すぎます。言い終えたら少し間を空けてください。",
                 "太长了。说完后请停顿。", "太長了。說完後請停頓。")
            case .clipped: run.hint = cabinText("Too loud. Move back a little.", "音が大きすぎます。少し離れてください。",
                 "声音太大。请离远一点。", "聲音太大。請離遠一點。")
            }
        case .accepted, .changeDistance:
            let length = enrollmentCue()
            run.capture?.cue(now: now, length: length)
            run.deadline = time + 90
            run.progress = run.capture?.count ?? run.progress
            run.listening = false
            run.moving = event == .changeDistance
            run.hint = cabinText("Recorded", "録音できました",
                 "已录制", "已錄製")
            bus.activity()
        case .completed:
            finishEnrollment(run)
        }
    }

    private func finishEnrollment(_ run: TrainingFlow) {
        device.stopInput()
        bus?.media.capturing = false
        bus?.media.level = 0
        guard let recordings = run.capture?.recordings, trainingAllowed(run) else {
            cancelTraining(run, error: .changed)
            return
        }
        let completed = WakeEnrollment(id: UUID(), route: run.route, recordings: recordings)
        guard completed.valid else { cancelTraining(run, error: .invalid); return }
        var next = choices
        next.enrollment = completed
        next.declinedTransfer = nil
        guard save(next) else { cancelTraining(run, error: .storage); return }
        run.capture?.erase()
        run.capture = nil
        run.setID = completed.id
        run.progress = completed.recordings.count
        let duration = device.cue(ending: true)
        run.enter(.completion, until: now + max(0.85, duration + device.outputLatency))
        bus?.activity()
    }
}
#endif
