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
        bus.link.owner = owner
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, authorized: true, linked: true, ready: true, owner: owner))
        media.owner = owner
        media.registerTrainingCommands()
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
}
#endif
