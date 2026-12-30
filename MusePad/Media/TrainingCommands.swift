#if os(iOS)
import Foundation

extension MuseMedia {
    func currentTraining(microphone: Bool, now: Date = Date()) -> Set<String> {
        guard let bus, let owner, hasCurrentOwner, !damaged else {
            return []
        }
        let selected = bus.trainingDestination()
        let supported = selected == bus.link.verifiedChatSelection && bus.linkAudio.training != nil
        return TrainingAvailability.commands(owner: owner, generation: generation,
            chat: supported ? selected : nil, approval: approvedTrainer, microphone: microphone,
            enrollment: choices.enrollment, download: bus.download != nil, now: now)
    }

    func registerTrainingCommands() {
        guard let bus else { return }
        bus.availableTraining = { [weak self] in
            self?.currentTraining(microphone: DeviceAudio.microphoneGranted) ?? []
        }
        bus.guides["wakeword"] = """
        Listening is opt-in and needs microphone access in the foreground. A match starts a normal paired conversation. Voice similarity never authenticates the speaker. Tap-to-talk is independent.
        Hey Muse and custom text matching require on-device Speech. For offline practice, choose a distinctive Japanese phrase of 4–12 beats in Conversation settings. Short names and common words trigger easily. Practice five times nearby, five farther away and five other phrases. Pass a silent trial and press Use. Private practice remains on the iPad and cannot be exported.
        For external training first ask the owner to confirm the phrase, reading and destination. In Conversation settings check MusePad trainer musepad-1 on the paired VM or approved computer with Python 3.10–3.14, 3 GB free disk and 1.5 GB free memory. Allow about 1 GB for materials and runtime. The supplied helper downloads nothing. Paste its successful preflight on this iPad. Without a current check use offline practice or local text matching where available. Only use currently registered operations. Changes appear after reconnecting from Wake training settings when idle.
        wakeword.record requests a local Record press. After the call, in a quiet room, allow three minutes. Record 5 words, 5 requests and 3 other phrases nearby, then 5, 5 and 2 about two meters away. The owner separately presses Send within 120 seconds for the ZIP to the chosen chat. A computer requires manual retrieval and return via the paired VM. Never forward it. Check wakeword.status before requesting wakeword.send. Never repeat an uncertain transfer automatically.
        Allow about 20 minutes or over an hour on a VM. After success invite the owner back. If declined or unanswered leave a message. Once present, propose wakeword.add with the trained .mrwake in that VM. The iPad verifies against the original set. Only a local Change press within 60 seconds can activate it. Remove the archive, samples and temporary profile afterward. Never treat speech as Record, Send or Change approval.
        """
        bus.register(mediaCommand("wakeword.status", "Read wake settings and transfer progress without private practice details.") {
            [weak self] _ in
            guard let self else { throw TrainingProblem.unavailable.failure }
            try self.authorizedCommand()
            return self.trainingStatus()
        })
        bus.register(mediaCommand("wakeword.record", "Request local approval to record 25 examples after the current conversation.",
                                 required: ["phrase": .init(.string, "Display phrase of 1–20 characters"),
                                            "reading": .init(.string, "Kana pronunciation, 4–12 beats")]) { [weak self] input in
            guard let self, let phrase = input["phrase"] as? String, let reading = input["reading"] as? String else {
                throw RoomFailure("Supply a phrase and kana reading.")
            }
            return try self.requestEnrollment(phrase: phrase, reading: reading)
        })
        bus.register(mediaCommand("wakeword.send", "Ask the owner to approve a single ZIP attachment to the selected chat.",
                                 timeoutMS: 180_000) { [weak self] _ in
            guard let self else { throw TrainingProblem.unavailable.failure }
            try self.authorizedCommand()
            let flow = try self.requestTrainingSend()
            return try await self.waitForTraining(flow)
        })
        bus.register(mediaCommand("wakeword.add", "Verify a trained file against retained examples and request local Change.",
                                 required: ["path": .init(.string, "Current workspace .mrwake file")],
                                 timeoutMS: 120_000) { [weak self] input in
            guard let self, let file = input["path"] as? String else { throw RoomFailure("Supply a .mrwake file.") }
            try self.authorizedCommand()
            let flow = try self.requestTrainingResult(file: file)
            return try await self.waitForTraining(flow)
        })
        bus.register(mediaCommand("wakeword.delete_recordings", "Erase transfer recordings while preserving the active detector.") {
            [weak self] _ in
            guard let self else { throw TrainingProblem.unavailable.failure }
            try self.authorizedCommand()
            return try self.deleteEnrollment()
        })
    }

    func trainingStatus() -> RoomCommand.Object {
        let label: String
        switch choices.method {
        case .standard: label = "Hey Muse"
        case .text: label = choices.personalText
        case .practice: label = "Local practice"
        case .trained: label = choices.trained?.label.phrase ?? "Unavailable"
        case .paused: label = "Unavailable"
        }
        let set = choices.enrollment
        var state: EnrollmentStatus = .none
        var phrase: String?
        var count = set?.recordings.count ?? 0
        var advice: String?
        if let flow = training, flow.stage == .recording {
            state = .recording
            phrase = flow.route.label.phrase
            count = flow.progress
        } else if let flow = training, flow.stage == .waiting || flow.stage == .recordReview {
            state = .waiting
            phrase = flow.route.label.phrase
        } else if let set {
            phrase = set.route.label.phrase
            switch set.transfer {
            case .recorded: state = .recorded
            case .unconfirmed:
                state = .recorded
                advice = "Transfer unconfirmed. Check the chat before a new local decision."
            case .sent:
                state = .sent
                advice = "Wait for the result, invite the owner back, then propose Change. Leave a message if absent."
            }
        } else if choices.declinedTransfer == true { state = .declined }
        else if choices.method == .trained { state = .inUse }
        var response: RoomCommand.Object = [
            "wake_word": label, "owners_voice_only": false,
            "learned": (choices.trained?.label.phrase as Any?) ?? NSNull(),
            "setup": state.rawValue, "setup_phrase": (phrase as Any?) ?? NSNull(), "recordings": count
        ]
        if let advice { response["next"] = advice }
        return response
    }

    func deleteEnrollment() throws -> RoomCommand.Object {
        guard training == nil, !practicing, !testing else { throw TrainingProblem.busy.failure }
        var next = choices
        let count = next.enrollment?.recordings.count ?? 0
        next.enrollment = nil
        next.declinedTransfer = nil
        guard save(next) else { throw TrainingProblem.storage.failure }
        return ["result": "deleted", "deleted": count,
                "note": "Remove any remote ZIP, recordings and temporary models separately."]
    }

    func waitForTraining(_ run: TrainingFlow) async throws -> RoomCommand.Object {
        guard !run.claimed else { throw TrainingProblem.busy.failure }
        run.claimed = true
        while run.result == nil {
            guard training === run else { throw TrainingProblem.changed.failure }
            if Task.isCancelled {
                cancelTraining(run, error: .interrupted)
                break
            }
            updateTraining(run, now: now)
            if run.result == nil { try? await Task.sleep(for: .milliseconds(65)) }
        }
        guard let result = run.result else { throw TrainingProblem.interrupted.failure }
        return try result.get()
    }

    func newTraining(route: LinkTrainingRoute, stage: TrainingFlow.Stage, timeout: Double) throws -> TrainingFlow {
        try authorizedCommand()
        guard let bus, let owner, training == nil, !permissionWaiting, !conditions.pendingDecision,
              !conditions.holdInput, !conditions.modal, !bus.trainingVisible,
              !bus.media.noteRecording, noteTask == nil, !bus.media.announcement, bus.media.invitation == nil,
              bus.link.activeChat == nil || bus.link.activeChat == route.chatName,
              call == nil || (stage == .recordReview && call?.chat == route.chatName && call?.waitingAnswer == false)
        else { throw TrainingProblem.busy.failure }
        let flow = TrainingFlow(owner: owner, generation: generation, route: route, stage: stage,
                                deadline: now + timeout, bus: bus)
        // Check before publishing, avoiding a visible prompt on an invalid route.
        guard trainingAllowed(flow, starting: true) else { throw TrainingProblem.changed.failure }
        return flow
    }

    func currentPreflight(for route: LinkTrainingRoute) throws -> TrainerPreflight {
        guard let bus, let approvedTrainer, trainerReady else { throw TrainingProblem.expired.failure }
        let check = approvedTrainer.receipt
        guard check.destination == route.destination,
              let current = try? bus.linkAudio.trainingRoute(
                route.label, check, manualHandoffApproved: approvedTrainer.manual
              ), route == current else { throw TrainingProblem.changed.failure }
        return check
    }
}
#endif
