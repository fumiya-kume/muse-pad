#if os(iOS) && canImport(zlib) && canImport(CryptoKit)
import Foundation
import XCTest
@testable import MusePad

@MainActor private final class TrainingRoom {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let bus = RoomBus()
    let peer = LinkTestService()
    let owner = UUID().uuidString
    let revision = UUID()
    var chat = LinkDestination.main
    var sends = 0
    var archive = Data()
    var loseReceipt = false
    lazy var media = MuseMedia(bus: bus, storage: MediaStorage(container: directory))

    init() {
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
            let response: Data
            if self.loseReceipt { response = Data() }
            else { response = try LinkWire.encode(["result": ["message_id": "approved"]]) }
            try self.peer.send(event.stream, status: 200, body: response, end: true)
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
        flow.verified = !bus.passcodeSet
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

    @MainActor func testNativeTrainingSeparateApprovalsAndProtectedReplacement() async throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let sample = try enrollmentFixture()
        let saved = try room.prepare(sample.label, samples: sample.recordings, destination: .ownerComputer)
        let media = room.media
        let bus = room.bus
        bus.passcodeSet = true
        bus.reviewTraining = { true }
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
        media.removeTrained()
        XCTAssertNil(media.choices.trained)
        XCTAssertEqual(media.choices.method, .paused)
    }

    @MainActor func testNativeTransferLossNeedsFreshDecisionAndChatCheck() async throws {
        let room = TrainingRoom()
        defer { room.clear() }
        let sample = try enrollmentFixture()
        _ = try room.prepare(sample.label, samples: sample.recordings)
        let media = room.media
        room.loseReceipt = true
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
        media.discardOwner()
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
        room.bus.download = { _, _ in sample.file }
        let proposal = try media.requestTrainingResult(file: "valid.mrwake")
        await proposal.work?.value
        XCTAssertEqual(proposal.stage, .changeReview)
        XCTAssertLessThanOrEqual(proposal.deadline, media.now + 60)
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
