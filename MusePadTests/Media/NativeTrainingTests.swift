#if os(iOS) && canImport(zlib) && canImport(CryptoKit)
import Foundation
import XCTest
@testable import MusePad

@MainActor private final class TrainingRoom {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let bus: RoomBus
    let peer = LinkTestService()
    let owner = UUID().uuidString
    let revision = UUID()
    var chat = LinkDestination.main
    var sends = 0
    var archive = Data()
    enum Receipt {
        case identified, empty(Int), noResponse, interrupted
    }
    var receipt = Receipt.identified
    lazy var media = MuseMedia(bus: bus, storage: MediaStorage(container: directory))

    init(bus supplied: RoomBus? = nil) {
        bus = supplied ?? RoomBus()
        bus.link.vaultAccess = .ready
        bus.link.owner = owner
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, authorized: true, linked: true, ready: true, owner: owner))
        media.owner = owner
        media.registerTrainingCommands()
        bus.trainingDestination = { [weak self] in self?.chat }
        bus.linkAudio.training = LinkTrainingService(target: { [weak self] in
            guard let self else { throw LinkFailure.closed }
            return LinkTrainingTarget(scope: self.owner, chat: self.chat, revision: self.revision,
                                      client: LinkChatClient(mux: self.peer.mux, node: "training-test"))
        }, begin: { [weak self] _ in
            guard let self else { throw LinkFailure.closed }
            XCTAssertEqual(self.media.choices.enrollment?.transfer, .unconfirmed)
            self.bus.link.sending = true
            self.sends += 1
        }, finish: { [weak self] _ in self?.bus.link.sending = false })
        peer.handle = { [weak self] event in
            guard let self, event.kind != 5 else { return }
            if event.path == "/chat/subscribe" {
                try self.peer.send(event.stream, status: 200)
                return
            }
            self.archive.append(event.body)
            guard event.closed else { return }
            switch self.receipt {
            case .identified:
                let response = try LinkWire.encode(["result": ["message_id": "approved"]])
                try self.peer.send(event.stream, status: 200, body: response, end: true)
            case .empty(let status):
                try self.peer.send(event.stream, status: status, end: true)
            case .noResponse:
                try self.peer.reset(event.stream)
            case .interrupted:
                try self.peer.send(event.stream, status: 200, end: false)
                try self.peer.reset(event.stream)
            }
        }
    }

    func clear() {
        media.halt()
        peer.mux.close()
        try? FileManager.default.removeItem(at: directory)
    }

    func queuedDuringCall(_ route: LinkTrainingRoute) throws -> TrainingFlow {
        let conversation = LiveAudioCall(origin: .tap, video: false, now: media.now,
                                         chat: route.chatName, previous: [], wait: .standard)
        conversation.ready = true
        media.call = conversation
        bus.link.activeChat = route.chatName
        bus.media.phase = .listen
        bus.conditions.inCall = true
        // Waiting is a transition of an existing review, never a new command.
        XCTAssertThrowsError(try media.newTraining(route: route, stage: .waiting, timeout: 600))
        let flow = try media.newTraining(route: route, stage: .recordReview, timeout: 120)
        flow.review(using: TrainingReviewAccess.unprotected(bus))
        media.showTraining(flow)
        XCTAssertTrue(bus.trainingVisible)
        XCTAssertTrue(conversation.privacyHeld)
        XCTAssertTrue(media.validPress(flow, decision: flow.decision, stage: .recordReview))
        _ = try media.currentPreflight(for: route)
        if DeviceAudio.microphoneGranted {
            media.approveRecording(flow, decision: flow.decision)
        } else {
            // Exercise the post-approval queue without requesting simulator
            // microphone permission or changing the real capture checks.
            flow.enter(.waiting, until: media.now + 600)
            bus.trainingVisible = false
        }
        XCTAssertEqual(flow.stage, .waiting)
        XCTAssertFalse(bus.trainingVisible)
        return flow
    }

    func prepare(_ label: WakeLabel, samples: [Data], destination: TrainerDestination = .pairedVM,
                 transfer: WakeEnrollment.Transfer = .recorded) throws -> WakeEnrollment {
        let report = try LinkWire.encode([
            "version": TrainerPreflight.version, "extractor": TrainerPreflight.extractor,
            "checked_at": Int64(Date().timeIntervalSince1970), "destination": destination.rawValue,
            "python": [3, 11], "memory_mb": 2_400, "disk_mb": 4_000, "self_test": true
        ])
        let check = try TrainerPreflight.verify(report, destination: destination)
        let manual = destination == .ownerComputer
        media.approvedTrainer = ApprovedTrainer(receipt: check, owner: owner, generation: media.generation, manual: manual)
        let route = try bus.linkAudio.trainingRoute(label, check, manualHandoffApproved: manual)
        let set = WakeEnrollment(id: UUID(), route: route, recordings: samples, transfer: transfer)
        var updated = media.choices
        updated.enrollment = set
        XCTAssertTrue(media.save(updated))
        return set
    }
}

extension TrainerTests {
    @MainActor func testTrainingSettingsExplainTheLiveRestrictionBeforeOfferingActions() throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let media = room.media
        let bus = room.bus
        bus.conditions.modal = true
        bus.trainingSettingsAccess = { [weak bus] in
            guard let bus else { return nil }
            return TrainingReviewAccess(bus, locallyUnlocked: false)
        }
        let initial = try XCTUnwrap(media.trainingSettingsAccess)
        XCTAssertEqual(TrainingSettingsStatus(media), .available(initial))
        XCTAssertNil(TrainingSettingsStatus(media).message())
        bus.passcodeSet = true
        XCTAssertEqual(TrainingSettingsStatus(media), .verification)
        bus.trustedDevicePresent = true
        XCTAssertNotNil(media.trainingSettingsAccess)
        bus.conditions.authorized = false
        XCTAssertEqual(TrainingSettingsStatus(media), .verification)
        bus.conditions.authorized = true
        bus.conditions.presenceAllowed = false
        XCTAssertEqual(TrainingSettingsStatus(media), .phone)
        bus.phoneBusy = true
        XCTAssertEqual(TrainingSettingsStatus(media), .call)
        bus.phoneBusy = false
        bus.conditions.presenceAllowed = true
        bus.conditions.phoneBusy = true
        XCTAssertEqual(TrainingSettingsStatus(media), .call)
        bus.conditions.phoneBusy = false
        bus.conditions.inCall = true
        XCTAssertEqual(TrainingSettingsStatus(media), .call)
        bus.conditions.inCall = false
        bus.conditions.pendingDecision = true
        XCTAssertEqual(TrainingSettingsStatus(media), .busy)
        bus.conditions.pendingDecision = false
        media.testing = true
        XCTAssertEqual(TrainingSettingsStatus(media), .busy)
        media.testing = false
        XCTAssertNotNil(media.trainingSettingsAccess)
        XCTAssertFalse(media.device.installed || media.permissionWaiting || bus.media.wakeListening)

        for language in CabinLanguage.allCases {
            let pairing = try XCTUnwrap(TrainingSettingsStatus.phone.message(in: language))
            let calls = try XCTUnwrap(TrainingSettingsStatus.call.message(in: language))
            let unlock = try XCTUnwrap(TrainingSettingsStatus.verification.message(in: language))
            let wait = try XCTUnwrap(TrainingSettingsStatus.busy.message(in: language))
            let path = language.select("Settings → Phone", "「設定」→「スマートフォン」", "“设置”→“手机”", "「設定」→「手機」")
            let find = language.select("Find an iPhone", "iPhoneを探す", "查找 iPhone", "尋找 iPhone")
            let reconnect = language.select("Reconnect", "再接続", "重新连接", "重新連線")
            XCTAssertTrue(pairing.contains(path) && pairing.contains(find) && pairing.contains(reconnect))
            XCTAssertTrue(pairing.contains(language.select("allow presence", "在席確認を許可", "允许确认在附近", "允許確認在附近")))
            XCTAssertTrue(calls.contains(path) && !calls.contains(find) && !calls.contains(reconnect))
            XCTAssertTrue(calls.contains(language.select("manually releasing", "手動で解除", "手动解除", "手動解除")))
            XCTAssertTrue(unlock.contains(language.select("Verify your identity", "本人確認", "验证身份", "驗證身分")))
            XCTAssertTrue(wait.contains(language.select("Wake training", "呼びかけの学習", "唤醒训练", "喚醒訓練")))
        }
    }

    @MainActor func testSavedDetectorAndRecordingActionsNeedFreshAccessAfterPhoneLoss() throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let media = room.media
        let bus = room.bus
        let sample = try enrollmentFixture()
        let set = try room.prepare(sample.label, samples: sample.recordings)
        let checked = try TrainedWakeProfile.validated(sample.file, label: sample.label, recordings: sample.recordings)
        let detector = ApprovedWake(label: sample.label, bytes: sample.file, digest: checked.digest)
        var saved = media.choices
        saved.trained = detector
        saved.enabled = true
        XCTAssertTrue(media.save(saved))
        bus.conditions.modal = true
        bus.trainingSettingsAccess = { [weak bus] in
            guard let bus else { return nil }
            return TrainingReviewAccess(bus, locallyUnlocked: true)
        }
        let earlier = try XCTUnwrap(media.trainingSettingsAccess)
        bus.presenceAllowed = false
        XCTAssertEqual(TrainingSettingsStatus(media), .phone)
        XCTAssertNil(media.trainingSettingsAccess)
        media.selectTrained(approvedBy: earlier, digest: detector.digest)
        media.removeTrained(approvedBy: earlier, digest: detector.digest)
        XCTAssertThrowsError(try media.eraseTrainingRecordings(approvedBy: earlier, id: set.id))
        XCTAssertEqual(media.choices, saved)

        media.setWake(false)
        XCTAssertFalse(media.choices.enabled)
        bus.presenceAllowed = true
        bus.link.status = .offline
        bus.conditions.ready = false
        bus.conditions.muted = true
        let current = try XCTUnwrap(media.trainingSettingsAccess)
        XCTAssertNotEqual(current, earlier)
        media.selectTrained(approvedBy: earlier, digest: detector.digest)
        media.removeTrained(approvedBy: earlier, digest: detector.digest)
        XCTAssertThrowsError(try media.eraseTrainingRecordings(approvedBy: earlier, id: set.id))
        media.selectTrained(approvedBy: current, digest: Data())
        XCTAssertEqual(media.choices.method, saved.method)
        XCTAssertEqual(media.choices.trained, detector)
        XCTAssertEqual(media.choices.enrollment, set)
        media.selectTrained(approvedBy: current, digest: detector.digest)
        XCTAssertEqual(media.choices.method, .trained)
        XCTAssertFalse(media.choices.enabled || media.device.installed || bus.media.wakeListening)
        try media.eraseTrainingRecordings(approvedBy: current, id: set.id)
        XCTAssertNil(media.choices.enrollment)
        XCTAssertEqual(media.choices.trained, detector)
        media.removeTrained(approvedBy: current, digest: detector.digest)
        XCTAssertNil(media.choices.trained)
        XCTAssertEqual(media.choices.method, .paused)
        XCTAssertFalse(media.choices.enabled || media.device.installed || media.permissionWaiting)
        XCTAssertEqual(room.sends, 0)
    }

    @MainActor func testSelectingApprovedDetectorIgnoresOnlyTheSpeechRetryDeadline() throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let bus = room.bus
        let media = room.media
        let sample = try enrollmentFixture()
        let checked = try TrainedWakeProfile.validated(sample.file, label: sample.label, recordings: sample.recordings)
        media.choices.trained = ApprovedWake(label: sample.label, bytes: sample.file, digest: checked.digest)
        media.choices.enabled = true
        media.recognitionFailures = 5
        media.speechRetryAfter = media.now + 60
        bus.conditions.modal = true
        bus.trainingSettingsAccess = { [weak bus] in
            guard let bus else { return nil }
            return TrainingReviewAccess(bus, locallyUnlocked: true)
        }
        media.selectTrained()
        XCTAssertEqual(media.choices.method, .trained)
        XCTAssertEqual(media.recognitionFailures, 0)
        XCTAssertFalse(media.eligibleForStandby(microphoneGranted: true))
        bus.conditions.modal = false
        XCTAssertTrue(media.eligibleForStandby(microphoneGranted: true))
        XCTAssertFalse(media.eligibleForStandby(microphoneGranted: false))
        media.blockedUntil = media.now + 60
        XCTAssertFalse(media.eligibleForStandby(microphoneGranted: true))
        XCTAssertFalse(media.device.installed || bus.media.wakeListening)
    }

    @MainActor func testRegistrationUsesTheCurrentOwnerChatAndRetainedSet() async throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let media = room.media
        let bus = room.bus
        XCTAssertEqual(bus.availableTraining(), ["wakeword.status"])
        XCTAssertEqual(bus.commands.count, 5)
        let fixture = try enrollmentFixture()
        _ = try room.prepare(fixture.label, samples: fixture.recordings, destination: .ownerComputer)
        XCTAssertEqual(media.currentTraining(microphone: true),
                       ["wakeword.status", "wakeword.record", "wakeword.send", "wakeword.delete_recordings"])
        let check = try XCTUnwrap(media.approvedTrainer)
        let afterExpiry = check.receipt.checkedAt.addingTimeInterval(3_601)
        XCTAssertEqual(media.currentTraining(microphone: true, now: afterExpiry),
                       ["wakeword.status", "wakeword.delete_recordings"])
        media.choices.enrollment?.transfer = .sent
        media.approvedTrainer = nil
        bus.download = { _, _ in Data() }
        XCTAssertEqual(bus.availableTraining(), ["wakeword.status", "wakeword.add", "wakeword.delete_recordings"])
        room.chat = LinkDestination(name: LinkDestination.main.name, id: UUID())
        XCTAssertEqual(bus.availableTraining(), ["wakeword.status", "wakeword.delete_recordings"])
        room.chat = .main
        _ = try media.deleteEnrollment()
        XCTAssertEqual(bus.availableTraining(), ["wakeword.status"])
        bus.link.owner = UUID().uuidString
        XCTAssertTrue(bus.availableTraining().isEmpty)
        XCTAssertTrue(room.peer.seen.isEmpty)
    }

    @MainActor func testOnlyAnIdleSettingsSessionCanRequestAChangedMenu() {
        let room = TrainingRoom()
        defer { room.clear() }
        let bus = room.bus
        XCTAssertFalse(bus.canRefreshTraining)
        bus.conditions.modal = true
        XCTAssertTrue(bus.canRefreshTraining)
        bus.link.sending = true
        XCTAssertFalse(bus.canRefreshTraining)
        bus.link.sending = false
        bus.media.phase = .listen
        XCTAssertFalse(bus.canRefreshTraining)
        bus.media.phase = .idle
        bus.spokenPromptID = UUID()
        XCTAssertFalse(bus.canRefreshTraining)
        bus.spokenPromptID = nil
        bus.phoneBusy = true
        XCTAssertFalse(bus.canRefreshTraining)
        bus.phoneBusy = false
        bus.trainingVisible = true
        XCTAssertFalse(bus.canRefreshTraining)
        bus.trainingVisible = false
        bus.conditions.authorized = false
        XCTAssertFalse(bus.canRefreshTraining)
        bus.conditions.authorized = true
        XCTAssertTrue(bus.canRefreshTraining)
        bus.registeredTraining = bus.availableTraining()
        XCTAssertFalse(bus.canRefreshTraining)
        bus.discardOwner()
        XCTAssertTrue(bus.registeredTraining.isEmpty)
    }

    @MainActor func testRegistrationLossCancelsTrainingApprovalAndLeavesSavedSamplesPrivate() async throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let media = room.media
        let bus = room.bus
        media.bind()
        let sample = try enrollmentFixture()
        let saved = try room.prepare(sample.label, samples: sample.recordings)
        let offer = try media.requestTrainingSend()
        await offer.work?.value
        let ticket = try XCTUnwrap(offer.ticket)
        let approval = offer.decision
        XCTAssertTrue(ticket.isCurrent)
        XCTAssertTrue(bus.trainingVisible)
        bus.link.vaultAccess = .locked
        XCTAssertNil(media.training)
        XCTAssertNil(media.approvedTrainer)
        XCTAssertNil(media.choices.enrollment)
        XCTAssertFalse(bus.trainingVisible)
        XCTAssertFalse(ticket.isCurrent)
        XCTAssertTrue(media.currentTraining(microphone: true).isEmpty)
        XCTAssertThrowsError(try media.requestTrainingSend())
        bus.link.vaultAccess = .ready
        XCTAssertEqual(media.choices.enrollment, saved)
        XCTAssertEqual(media.currentTraining(microphone: true), ["wakeword.status", "wakeword.delete_recordings"])
        media.approveTransfer(offer, decision: approval, manual: false, checkedChat: false)
        XCTAssertThrowsError(try media.requestTrainingSend())
        XCTAssertEqual(room.sends, 0)
        XCTAssertTrue(room.peer.seen.isEmpty)
    }

    @MainActor func testRoomReleaseDuringReviewOrBeforeTransferLeavesNoSubmitAuthority() async throws {
        let sample = try enrollmentFixture()
        for approved in [false, true] {
            var room: TrainingRoom? = TrainingRoom()
            let observedBus = { [weak bus = room?.bus] in bus }
            let media = try XCTUnwrap(room?.media)
            let peer = try XCTUnwrap(room?.peer)
            let directory = try XCTUnwrap(room?.directory)
            defer {
                media.halt()
                peer.mux.close()
                try? FileManager.default.removeItem(at: directory)
            }
            let owner = try XCTUnwrap(room?.owner)
            media.bind()
            room?.bus.passcodeSet = !approved
            let saved = try XCTUnwrap(room?.prepare(sample.label, samples: sample.recordings))
            let offer = try media.requestTrainingSend()
            await offer.work?.value
            let ticket = try XCTUnwrap(offer.ticket)
            let decision = offer.decision
            let pending: Task<Void, Never>
            if approved {
                media.approveTransfer(offer, decision: decision, manual: false, checkedChat: false)
                pending = try XCTUnwrap(offer.work)
                XCTAssertEqual(offer.stage, .sending)
            } else {
                let proof = try XCTUnwrap(TrainingReviewAccess(try XCTUnwrap(observedBus()), locallyUnlocked: true))
                var opened = false
                room?.bus.reviewTraining = {
                    opened = true
                    try? await Task.sleep(for: .seconds(5))
                    return proof // Even a late successful proof must be ignored.
                }
                media.unlockTraining(offer, decision: decision)
                pending = try XCTUnwrap(offer.verification)
                for _ in 0..<100 where !opened { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertTrue(opened)
            }
            XCTAssertEqual(observedBus()?.link.verifiedMediaOwner, owner)
            XCTAssertTrue(media.bus === room?.bus)
            XCTAssertTrue(media.training === offer)
            XCTAssertTrue(ticket.isCurrent)
            XCTAssertFalse(pending.isCancelled)
            room = nil
            XCTAssertNil(observedBus())
            XCTAssertNil(media.bus)
            for _ in 0..<100 where media.owner != nil { try await Task.sleep(for: .milliseconds(5)) }
            await pending.value
            XCTAssertNil(media.training)
            XCTAssertNil(media.owner)
            XCTAssertNil(offer.verification)
            XCTAssertNil(offer.work)
            XCTAssertNil(offer.access)
            XCTAssertNil(offer.ticket)
            XCTAssertFalse(ticket.isCurrent)
            media.approveTransfer(offer, decision: decision, manual: true, checkedChat: true)
            media.refuseTransfer(offer, decision: decision)
            XCTAssertTrue(peer.seen.isEmpty)
            let retained = try XCTUnwrap(media.storage.read(owner: owner).enrollment)
            XCTAssertEqual(retained.id, saved.id)
            XCTAssertEqual(retained.transfer, approved ? .unconfirmed : .recorded)
        }
    }

    @MainActor func testPhoneBasedSendAndDeclineRequireANewReviewEvenAfterReconnect() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let screen = RoomController(defaults: defaults, installFeatures: { _, _ in })
        screen.foreground = true
        let room = TrainingRoom(bus: screen.bus)
        defer { room.clear(); screen.phaseChanged(.background) }
        let media = room.media
        let bus = room.bus
        media.bind()
        bus.passcodeSet = true
        bus.trustedDevicePresent = true
        let sample = try enrollmentFixture()
        let set = try room.prepare(sample.label, samples: sample.recordings)
        let flow = try media.requestTrainingSend()
        await flow.work?.value
        media.unlockTraining(flow, decision: flow.decision)
        await flow.verification?.value
        let original = flow.decision
        let deadline = flow.deadline
        XCTAssertTrue(media.validPress(flow, decision: original, stage: .sendReview))
        XCTAssertFalse(screen.unlocked)
        XCTAssertEqual(flow.access?.basis, .trustedPhone(bus.trainingPhoneRevision))
        // Phone proof is optional for a conversation. No conditions update
        // occurs between loss, a stale tap and a new proof.
        bus.trustedDevicePresent = false
        XCTAssertTrue(bus.presenceAllowed)
        XCTAssertFalse(flow.verified)
        XCTAssertNotEqual(flow.decision, original)
        media.refuseTransfer(flow, decision: original)
        media.approveTransfer(flow, decision: original, manual: true, checkedChat: true)
        bus.trustedDevicePresent = true
        XCTAssertFalse(flow.verified)
        media.refuseTransfer(flow, decision: flow.decision)
        media.approveTransfer(flow, decision: flow.decision, manual: true, checkedChat: true)
        XCTAssertEqual(media.choices.enrollment, set)
        XCTAssertEqual(room.sends, 0)
        media.unlockTraining(flow, decision: flow.decision)
        await flow.verification?.value
        XCTAssertTrue(flow.verified)
        XCTAssertEqual(flow.deadline, deadline)
        media.refuseTransfer(flow, decision: original)
        XCTAssertEqual(media.choices.enrollment, set)
        media.refuseTransfer(flow, decision: flow.decision)
        XCTAssertNil(media.choices.enrollment)
        XCTAssertNil(media.training)
        XCTAssertTrue(room.peer.seen.isEmpty)
    }

    @MainActor func testLocalPasscodeReviewSurvivesOptionalPhoneLossButNotARequiredGate() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let screen = RoomController(defaults: defaults, installFeatures: { _, _ in })
        screen.foreground = true
        let room = TrainingRoom(bus: screen.bus)
        defer { room.clear(); screen.phaseChanged(.background) }
        let media = room.media
        let bus = room.bus
        media.bind()
        bus.passcodeSet = true
        let sample = try enrollmentFixture()
        let set = try room.prepare(sample.label, samples: sample.recordings)
        let flow = try media.requestTrainingSend()
        await flow.work?.value
        media.unlockTraining(flow, decision: flow.decision)
        for _ in 0..<100 where screen.approval == nil { await Task.yield() }
        let sheet = try XCTUnwrap(screen.approval)
        XCTAssertTrue(sheet.training)
        // Simulate a successful local passcode result, not an actual PIN.
        // A phone connecting before the press must not replace that proof.
        screen.unlocked = true
        bus.trustedDevicePresent = true
        screen.resolveApproval(true, id: sheet.id)
        screen.sync()
        await flow.verification?.value
        XCTAssertFalse(screen.unlocked)
        XCTAssertEqual(flow.access?.basis, .localOwner)
        let decision = flow.decision
        bus.trustedDevicePresent = false
        screen.sync()
        XCTAssertFalse(bus.conditions.authorized)
        XCTAssertTrue(media.validPress(flow, decision: decision, stage: .sendReview))
        bus.presenceAllowed = false
        bus.enforcePhonePriority()
        bus.presenceAllowed = true
        XCTAssertNil(media.training)
        XCTAssertFalse(media.validPress(flow, decision: decision, stage: .sendReview))
        media.refuseTransfer(flow, decision: decision)
        XCTAssertEqual(media.choices.enrollment, set)
        XCTAssertTrue(room.peer.seen.isEmpty)
    }

    @MainActor func testLatePhoneProofCannotUnlockARecordingOrStartQueuedInput() async throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let media = room.media
        let bus = room.bus
        media.bind()
        bus.passcodeSet = true
        bus.trustedDevicePresent = true
        let sample = try enrollmentFixture()
        let set = try room.prepare(sample.label, samples: sample.recordings)
        let flow = try media.newTraining(route: set.route, stage: .recordReview, timeout: 120)
        media.showTraining(flow)
        bus.reviewTraining = { [weak bus] in
            guard let bus else { return nil }
            let stale = TrainingReviewAccess(bus, locallyUnlocked: false)
            bus.trustedDevicePresent = false
            bus.trustedDevicePresent = true
            return stale
        }
        let request = flow.decision
        media.unlockTraining(flow, decision: request)
        await flow.verification?.value
        XCTAssertFalse(flow.verified)
        XCTAssertFalse(flow.verifying)
        XCTAssertNotEqual(flow.decision, request)
        bus.reviewTraining = { [weak bus] in
            guard let bus else { return nil }
            return TrainingReviewAccess(bus, locallyUnlocked: false)
        }
        media.unlockTraining(flow, decision: flow.decision)
        // The asynchronous verifier has not run yet. It must not take a
        // different phone proof as authorization for the original tap.
        bus.trustedDevicePresent = false
        bus.trustedDevicePresent = true
        await flow.verification?.value
        XCTAssertFalse(flow.verified)
        media.unlockTraining(flow, decision: flow.decision)
        await flow.verification?.value
        let approved = flow.decision
        XCTAssertTrue(media.validPress(flow, decision: approved, stage: .recordReview))
        bus.trustedDevicePresent = false
        media.approveRecording(flow, decision: approved)
        XCTAssertFalse(flow.verified)
        XCTAssertEqual(flow.stage, .recordReview)
        bus.trustedDevicePresent = true
        media.unlockTraining(flow, decision: flow.decision)
        await flow.verification?.value
        XCTAssertTrue(media.validPress(flow, decision: flow.decision, stage: .recordReview))
        // Exercise the authorized waiting state without starting hardware.
        flow.enter(.waiting, until: media.now + 600)
        XCTAssertTrue(media.trainingAllowed(flow))
        bus.trustedDevicePresent = false
        bus.trustedDevicePresent = true
        XCTAssertNil(media.training)
        XCTAssertFalse(bus.media.capturing)
        XCTAssertEqual(media.choices.enrollment, set)
        XCTAssertTrue(room.peer.seen.isEmpty)
    }

    @MainActor func testLostProofCancelsApprovedTransferBeforeDispatchAndCannotRestartIt() async throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let media = room.media
        let bus = room.bus
        media.bind()
        bus.passcodeSet = true
        bus.trustedDevicePresent = true
        bus.reviewTraining = { [weak bus] in
            guard let bus else { return nil }
            return TrainingReviewAccess(bus, locallyUnlocked: false)
        }
        let sample = try enrollmentFixture()
        let set = try room.prepare(sample.label, samples: sample.recordings)
        let flow = try media.requestTrainingSend()
        await flow.work?.value
        media.unlockTraining(flow, decision: flow.decision)
        await flow.verification?.value
        let decision = flow.decision
        media.approveTransfer(flow, decision: decision, manual: false, checkedChat: false)
        let worker = try XCTUnwrap(flow.work)
        XCTAssertEqual(flow.stage, .sending)
        bus.trustedDevicePresent = false
        bus.trustedDevicePresent = true
        await worker.value
        XCTAssertNil(media.training)
        XCTAssertEqual(media.choices.enrollment?.id, set.id)
        XCTAssertEqual(media.choices.enrollment?.transfer, .unconfirmed)
        let retry = try media.requestTrainingSend()
        await retry.work?.value
        media.unlockTraining(retry, decision: retry.decision)
        await retry.verification?.value
        media.approveTransfer(retry, decision: decision, manual: false, checkedChat: true)
        media.approveTransfer(retry, decision: retry.decision, manual: false, checkedChat: false)
        XCTAssertEqual(retry.stage, .sendReview)
        XCTAssertEqual(room.sends, 0)
        XCTAssertTrue(room.peer.seen.isEmpty)
    }

    @MainActor func testSettingsReviewRetainsItsOriginalBasisAndCannotEraseAfterReentry() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let screen = RoomController(defaults: defaults, installFeatures: { _, _ in })
        screen.foreground = true
        let room = TrainingRoom(bus: screen.bus)
        defer { room.clear(); screen.phaseChanged(.background) }
        let media = room.media
        let bus = room.bus
        media.bind()
        bus.passcodeSet = true
        bus.trustedDevicePresent = true
        let sample = try enrollmentFixture()
        let set = try room.prepare(sample.label, samples: sample.recordings)
        screen.present(.settings)
        let first = try XCTUnwrap(media.trainingSettingsAccess)
        XCTAssertTrue(bus.leaveTrainingSettings())
        let flow = try media.newTraining(route: set.route, stage: .recordReview, timeout: 120)
        flow.review(using: first)
        media.showTraining(flow)
        XCTAssertTrue(media.validPress(flow, decision: flow.decision, stage: .recordReview))
        bus.trustedDevicePresent = false
        bus.trustedDevicePresent = true
        XCTAssertFalse(flow.verified)
        media.cancelTraining(flow, error: .interrupted)
        screen.present(.settings)
        let second = try XCTUnwrap(media.trainingSettingsAccess)
        XCTAssertThrowsError(try media.eraseTrainingRecordings(approvedBy: first, id: set.id))
        bus.trustedDevicePresent = false
        bus.trustedDevicePresent = true
        XCTAssertThrowsError(try media.eraseTrainingRecordings(approvedBy: second, id: set.id))
        XCTAssertEqual(media.choices.enrollment, set)
        let current = try XCTUnwrap(media.trainingSettingsAccess)
        XCTAssertThrowsError(try media.eraseTrainingRecordings(approvedBy: current, id: UUID()))
        XCTAssertNoThrow(try media.eraseTrainingRecordings(approvedBy: current, id: set.id))
        XCTAssertNil(media.choices.enrollment)
    }

    @MainActor func testNativeTrainingSeparateApprovalsAndProtectedReplacement() async throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let sample = try enrollmentFixture()
        let saved = try room.prepare(sample.label, samples: sample.recordings, destination: .ownerComputer)
        let media = room.media
        let bus = room.bus
        bus.passcodeSet = true
        bus.reviewTraining = { [weak bus] in
            guard let bus else { return nil }
            return TrainingReviewAccess(bus, locallyUnlocked: true)
        }
        let offer = try media.requestTrainingSend()
        await offer.work?.value
        XCTAssertEqual(offer.stage, .sendReview)
        XCTAssertFalse(offer.verified)
        XCTAssertTrue(bus.trainingVisible)
        XCTAssertTrue(room.peer.seen.isEmpty)
        XCTAssertThrowsError(try media.deleteEnrollment())
        XCTAssertThrowsError(try media.requestTrainingResult(file: "result.mrwake"))
        media.approveTransfer(offer, decision: offer.decision, manual: true, checkedChat: false)
        XCTAssertEqual(offer.stage, .sendReview)
        media.unlockTraining(offer, decision: offer.decision)
        await offer.verification?.value
        XCTAssertTrue(offer.verified)
        media.approveTransfer(offer, decision: UUID(), manual: true, checkedChat: false)
        media.approveTransfer(offer, decision: offer.decision, manual: false, checkedChat: false)
        XCTAssertEqual(offer.stage, .sendReview)
        XCTAssertTrue(room.peer.seen.isEmpty)
        let firstDecision = offer.decision
        media.approveTransfer(offer, decision: firstDecision, manual: true, checkedChat: false)
        await offer.work?.value
        XCTAssertEqual(room.sends, 1)
        XCTAssertFalse(bus.trainingVisible)
        XCTAssertNil(media.training)
        XCTAssertEqual(media.choices.enrollment?.transfer, .sent)
        XCTAssertEqual(media.choices.enrollment?.id, saved.id)
        let wire = try LinkWire.object(room.archive)
        let payload = try XCTUnwrap((wire["items"] as? [LinkObject])?.last)
        let encoded = try XCTUnwrap(payload["data_base64"] as? String)
        let expected = try TrainerArchive.make(label: sample.label, recordings: sample.recordings)
        XCTAssertEqual(Data(base64Encoded: encoded), expected)
        XCTAssertThrowsError(try media.requestTrainingSend())
        XCTAssertEqual(media.choices.method, .standard)
        media.approvedTrainer = nil
        bus.download = { path, limit in
            XCTAssertEqual(path, "result.mrwake")
            XCTAssertEqual(limit, 1_000_000)
            return sample.file
        }
        let result = try media.requestTrainingResult(file: "result.mrwake")
        await result.work?.value
        XCTAssertEqual(result.stage, .changeReview)
        XCTAssertFalse(result.verified)
        XCTAssertNotNil(result.candidate)
        XCTAssertEqual(media.choices.method, .standard)
        media.approveChange(result, decision: result.decision)
        XCTAssertNil(media.choices.trained)
        media.unlockTraining(result, decision: result.decision)
        await result.verification?.value
        media.approveChange(result, decision: firstDecision)
        XCTAssertNil(media.choices.trained)
        media.approveChange(result, decision: result.decision)
        XCTAssertEqual(media.choices.method, .trained)
        XCTAssertFalse(media.choices.enabled)
        XCTAssertNil(media.choices.enrollment)
        XCTAssertNil(media.training)
        let persisted = try media.storage.read(owner: room.owner)
        XCTAssertEqual(persisted.trained?.bytes, sample.file)
        XCTAssertNil(persisted.enrollment)
        let trained = try XCTUnwrap(persisted.trained)
        XCTAssertNoThrow(try trained.restore())
        XCTAssertThrowsError(try ApprovedWake(label: sample.label, bytes: trained.bytes + Data([1]), digest: trained.digest).restore())
        XCTAssertEqual(media.trainingStatus()["setup"] as? String, "in_use")
        _ = try media.deleteEnrollment()
        XCTAssertEqual(media.trainingStatus()["setup"] as? String, "in_use")
        XCTAssertEqual(media.choices.trained, trained)
        bus.conditions.modal = true
        bus.trainingSettingsAccess = { [weak bus] in
            guard let bus else { return nil }
            return TrainingReviewAccess(bus, locallyUnlocked: true)
        }
        let proof = try XCTUnwrap(media.trainingSettingsAccess)
        bus.passcodeSet = false
        bus.passcodeSet = true
        media.removeTrained(approvedBy: proof, digest: trained.digest)
        XCTAssertEqual(media.choices.trained, trained)
        let fresh = try XCTUnwrap(media.trainingSettingsAccess)
        media.removeTrained(approvedBy: fresh, digest: trained.digest)
        XCTAssertNil(media.choices.trained)
        XCTAssertEqual(media.choices.method, .paused)
    }

    @MainActor func testNativeTrainingNeedsACompleteReceiptButNoReplyIdentifier() async throws {
        let sample = try enrollmentFixture()
        let cases: [(TrainingRoom.Receipt, WakeEnrollment.Transfer)] = [
            (.empty(200), .sent), (.empty(204), .sent), (.interrupted, .unconfirmed)
        ]
        for (receipt, expected) in cases {
            let room = TrainingRoom()
            defer { room.clear() }
            let set = try room.prepare(sample.label, samples: sample.recordings)
            room.receipt = receipt
            let media = room.media
            let flow = try media.requestTrainingSend()
            await flow.work?.value
            let approval = flow.decision
            media.approveTransfer(flow, decision: approval, manual: false, checkedChat: false)
            await flow.work?.value
            XCTAssertEqual(room.sends, 1)
            XCTAssertNil(media.training)
            XCTAssertEqual(media.choices.enrollment?.transfer, expected)
            let saved = try media.storage.read(owner: room.owner)
            XCTAssertEqual(saved.enrollment?.id, set.id)
            XCTAssertEqual(saved.enrollment?.transfer, expected)
            XCTAssertNil(saved.trained)
            XCTAssertEqual(media.trainingStatus()["setup"] as? String, expected == .sent ? "sent" : "recorded")
            media.approveTransfer(flow, decision: approval, manual: false, checkedChat: true)
            XCTAssertEqual(room.sends, 1)
            XCTAssertEqual(room.peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
            if expected == .sent { XCTAssertThrowsError(try media.requestTrainingSend()) }
        }
    }

    @MainActor func testNativeTransferLossNeedsFreshDecisionAndChatCheck() async throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let sample = try enrollmentFixture()
        _ = try room.prepare(sample.label, samples: sample.recordings)
        let media = room.media
        room.receipt = .noResponse
        let send = try media.requestTrainingSend()
        await send.work?.value
        media.approveTransfer(send, decision: send.decision, manual: false, checkedChat: false)
        await send.work?.value
        XCTAssertEqual(room.sends, 1)
        XCTAssertNil(media.training)
        XCTAssertEqual(media.choices.enrollment?.transfer, .unconfirmed)
        XCTAssertEqual(try media.storage.read(owner: room.owner).enrollment?.transfer, .unconfirmed)
        XCTAssertNotNil(media.trainingStatus()["next"])
        let retry = try media.requestTrainingSend()
        await retry.work?.value
        media.approveTransfer(retry, decision: retry.decision, manual: false, checkedChat: false)
        XCTAssertEqual(retry.stage, .sendReview)
        XCTAssertEqual(room.sends, 1)
        media.updateTraining(retry, now: retry.deadline)
        XCTAssertFalse(room.bus.trainingVisible)
        XCTAssertEqual(media.choices.enrollment?.transfer, .unconfirmed)
        XCTAssertNil(retry.ticket)
        XCTAssertEqual(room.sends, 1)
    }

    @MainActor func testSameNameThreadRoundTripRetiresRecordingSendAndChangeDecisions() async throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let bus = room.bus
        let media = room.media
        let sample = try enrollmentFixture()
        let previous = try room.prepare(sample.label, samples: sample.recordings)
        let other = LinkDestination(name: previous.route.chatName, id: UUID())
        bus.link.chatDestinations = [.main, other]
        bus.link.chatNames = bus.link.chatDestinations.map(\.name)
        @MainActor func selectOtherAndReturn() {
            room.chat = other
            bus.link.selectionID = other.id
            XCTAssertEqual(bus.link.verifiedChatSelection, other)
            room.chat = .main
            bus.link.selectionID = nil
            XCTAssertEqual(bus.link.verifiedChatSelection, LinkDestination.main)
        }

        let queued = try room.queuedDuringCall(previous.route)
        selectOtherAndReturn()
        media.finishCall(cue: false)
        bus.conditions.inCall = false
        bus.link.activeChat = nil
        media.updateTraining(queued, now: media.now)
        XCTAssertNil(media.training)
        XCTAssertFalse(bus.media.capturing)
        XCTAssertEqual(media.choices.enrollment, previous)

        let preparing = try media.requestTrainingSend()
        selectOtherAndReturn()
        await preparing.work?.value
        XCTAssertNil(preparing.ticket)
        XCTAssertNil(media.training)

        let offered = try media.requestTrainingSend()
        await offered.work?.value
        let oldDecision = offered.decision
        XCTAssertTrue(media.validPress(offered, decision: oldDecision, stage: .sendReview))
        selectOtherAndReturn()
        media.approveTransfer(offered, decision: oldDecision, manual: false, checkedChat: false)
        media.refuseTransfer(offered, decision: oldDecision)
        media.updateTraining(offered, now: media.now)
        XCTAssertNil(media.training)
        XCTAssertNil(offered.ticket)
        XCTAssertEqual(media.choices.enrollment, previous)
        XCTAssertEqual(room.sends, 0)
        XCTAssertTrue(room.peer.seen.isEmpty)

        let fresh = try media.requestTrainingSend()
        await fresh.work?.value
        media.approveTransfer(fresh, decision: oldDecision, manual: false, checkedChat: false)
        XCTAssertEqual(fresh.stage, .sendReview)
        media.approveTransfer(fresh, decision: fresh.decision, manual: false, checkedChat: false)
        await fresh.work?.value
        XCTAssertEqual(room.sends, 1)
        XCTAssertEqual(media.choices.enrollment?.transfer, .sent)
        bus.download = { _, _ in sample.file }
        let change = try media.requestTrainingResult(file: "checked.mrwake")
        await change.work?.value
        XCTAssertEqual(change.stage, .changeReview)
        selectOtherAndReturn()
        media.approveChange(change, decision: change.decision)
        media.updateTraining(change, now: media.now)
        XCTAssertNil(media.training)
        XCTAssertNil(media.choices.trained)
        XCTAssertEqual(media.choices.enrollment?.id, previous.id)
        XCTAssertEqual(room.sends, 1)
    }

    @MainActor func testNativeRefusalAndDestinationLossKeepOnlyAuthorizedData() async throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let sample = try enrollmentFixture()
        let set = try room.prepare(sample.label, samples: sample.recordings)
        let media = room.media
        let initial = try media.requestTrainingSend()
        await initial.work?.value
        room.chat = LinkDestination(name: set.route.chatName, id: UUID())
        media.approveTransfer(initial, decision: initial.decision, manual: false, checkedChat: false)
        media.updateTraining(initial, now: media.now)
        XCTAssertNil(initial.ticket)
        XCTAssertEqual(media.choices.enrollment, set)
        XCTAssertThrowsError(try media.requestTrainingSend())
        room.chat = .main
        let refused = try media.requestTrainingSend()
        await refused.work?.value
        media.refuseTransfer(refused, decision: refused.decision)
        XCTAssertNil(media.choices.enrollment)
        XCTAssertEqual(media.trainingStatus()["setup"] as? String, "declined")
        XCTAssertTrue(room.peer.seen.isEmpty)
        let reply = try media.deleteEnrollment()
        XCTAssertEqual(reply["deleted"] as? Int, 0)
        XCTAssertEqual(media.trainingStatus()["setup"] as? String, "none")
    }
    @MainActor func testTrainingRejectsCompetingChoicesAndCannotAuthorizeAnotherPrompt() async throws {
        let f = RoomFixture()
        defer { f.close() }
        let browser = MuseBrowser()
        browser.bus = f.bus
        f.bus.trainingVisible = true
        XCTAssertThrowsError(try browser.present())
        XCTAssertNil(browser.web)
        XCTAssertFalse(f.bus.browserVisible)
        f.source["card.html"] = Data("<p>Test</p>".utf8)
        let args: RoomCommand.Object = ["name": "local", "path": "card.html", "hosts": ["weather.example.org"]]
        _ = try await f.command(.save, args)
        XCTAssertNil(f.model.prompt)
        XCTAssertNil(f.bus.spokenPromptID)
        f.bus.trainingVisible = false
        f.model.updatePrompt()
        let question = try XCTUnwrap(f.model.prompt)
        f.model.promptAppeared(question)
        f.bus.trainingVisible = true
        XCTAssertFalse(f.bus.consumeSpokenAnswer?("Yes", question.id) ?? true)
        f.model.updatePrompt()
        XCTAssertNil(f.bus.spokenPromptID)
        XCTAssertNil(f.model.prompt)
        XCTAssertTrue(f.model.library.panel("local")?.access.allowed.isEmpty == true)
    }

    @MainActor func testTrainingInvalidRequestAndQueuedTimeoutKeepOriginalSetWithoutInput() async throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let media = room.media
        let bus = room.bus
        XCTAssertThrowsError(try media.requestEnrollment(phrase: "Invalid", reading: "bad"))
        XCTAssertThrowsError(try media.requestEnrollment(phrase: "そらのこえ", reading: "そらのこえ"))
        XCTAssertFalse(bus.media.capturing)
        XCTAssertTrue(room.peer.seen.isEmpty)
        let sample = try enrollmentFixture()
        let previous = try room.prepare(sample.label, samples: sample.recordings)
        let flow = try room.queuedDuringCall(previous.route)
        XCTAssertEqual(media.trainingStatus()["setup"] as? String, "waiting")
        media.updateTraining(flow, now: flow.deadline - 1)
        XCTAssertNil(flow.nextTry)
        XCTAssertEqual(media.choices.enrollment, previous)
        XCTAssertThrowsError(try media.requestTrainingSend())
        XCTAssertThrowsError(try media.requestEnrollment(phrase: "そらのこえ", reading: "そらのこえ"))
        media.updateTraining(flow, now: flow.deadline)
        XCTAssertNil(media.training)
        XCTAssertEqual(media.choices.enrollment, previous)
        XCTAssertFalse(bus.media.capturing)
        XCTAssertFalse(bus.trainingVisible)
        media.finishCall(cue: false)
        bus.link.activeChat = nil
        bus.conditions.inCall = false
        bus.spokenPromptID = UUID()
        XCTAssertThrowsError(try media.requestTrainingSend())
        bus.spokenPromptID = nil
        bus.browserVisible = true
        XCTAssertThrowsError(try media.requestTrainingSend())
        bus.browserVisible = false
        bus.phonePromptVisible = true
        XCTAssertThrowsError(try media.requestTrainingSend())
        bus.phonePromptVisible = false
        let pending = try media.requestTrainingSend()
        await pending.work?.value
        bus.link.owner = UUID().uuidString
        media.approveTransfer(pending, decision: pending.decision, manual: false, checkedChat: false)
        media.updateTraining(pending, now: media.now)
        XCTAssertNil(media.training)
        XCTAssertTrue(room.peer.seen.isEmpty)
        media.bind()
        for area in RoomBus.OwnerDataArea.allCases where area != .media { bus.onOwnerErase(area) {} }
        bus.discardOwner()
        try bus.eraseOwnerData()
        XCTAssertNil(media.approvedTrainer)
        XCTAssertEqual(media.choices, MediaChoices())
        XCTAssertEqual(try media.storage.read(owner: room.owner), MediaChoices())
    }

    @MainActor func testQueuedRecordingWaitsForReleaseAndRechecksTheOriginalThreadBeforeCapture() async throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let sample = try enrollmentFixture()
        let previous = try room.prepare(sample.label, samples: sample.recordings)
        let media = room.media
        let bus = room.bus
        let flow = try room.queuedDuringCall(previous.route)
        let release = media.now
        media.finishCall(cue: false)
        bus.conditions.inCall = false
        media.updateTraining(flow, now: release)
        XCTAssertNil(flow.nextTry)
        XCTAssertFalse(bus.trainingVisible)
        bus.link.activeChat = nil
        media.updateTraining(flow, now: release + 1)
        XCTAssertEqual(try XCTUnwrap(flow.nextTry), release + 3, accuracy: 0.001)
        XCTAssertTrue(bus.trainingVisible)
        XCTAssertFalse(bus.media.capturing)
        room.chat = LinkDestination(name: previous.route.chatName, id: UUID())
        media.updateTraining(flow, now: release + 3)
        XCTAssertNil(media.training)
        XCTAssertEqual(media.choices.enrollment, previous)
        XCTAssertFalse(bus.media.capturing)
        XCTAssertFalse(bus.trainingVisible)
        XCTAssertTrue(room.peer.seen.isEmpty)
    }

    @MainActor func testNativeChangeChecksModelBeforeReviewAndRetainsCurrentChoiceOnTimeout() async throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let sample = try enrollmentFixture()
        let media = room.media
        let set = try room.prepare(sample.label, samples: sample.recordings, transfer: .sent)
        var current = media.choices
        current.method = .text
        current.personalText = "先の言葉"
        XCTAssertTrue(media.save(current))
        XCTAssertThrowsError(try media.requestTrainingResult(file: "../another.mrwake"))
        XCTAssertThrowsError(try media.requestTrainingResult(file: "profile.js"))
        room.bus.download = { _, _ in sample.file + Data([7]) }
        let invalid = try media.requestTrainingResult(file: "bad.mrwake")
        await invalid.work?.value
        XCTAssertNil(invalid.candidate)
        XCTAssertNil(media.training)
        XCTAssertEqual(media.choices, current)
        media.bind()
        let bus = room.bus
        bus.passcodeSet = true
        bus.trustedDevicePresent = true
        bus.reviewTraining = { [weak bus] in
            guard let bus else { return nil }
            return TrainingReviewAccess(bus, locallyUnlocked: false)
        }
        room.bus.download = { _, _ in sample.file }
        let proposal = try media.requestTrainingResult(file: "valid.mrwake")
        await proposal.work?.value
        XCTAssertEqual(proposal.stage, .changeReview)
        XCTAssertLessThanOrEqual(proposal.deadline, media.now + 60)
        media.unlockTraining(proposal, decision: proposal.decision)
        await proposal.verification?.value
        let first = proposal.decision
        let deadline = proposal.deadline
        XCTAssertTrue(proposal.verified)
        bus.trustedDevicePresent = false
        bus.trustedDevicePresent = true
        XCTAssertFalse(proposal.verified)
        media.approveChange(proposal, decision: first)
        media.approveChange(proposal, decision: proposal.decision)
        XCTAssertEqual(media.choices, current)
        XCTAssertEqual(proposal.deadline, deadline)
        media.updateTraining(proposal, now: proposal.deadline)
        media.approveChange(proposal, decision: proposal.decision)
        XCTAssertNil(proposal.candidate)
        XCTAssertEqual(media.choices.enrollment?.id, set.id)
        XCTAssertEqual(media.choices, current)
        XCTAssertEqual(try media.storage.read(owner: room.owner), current)
        XCTAssertFalse(room.bus.trainingVisible)
    }
}
#endif
