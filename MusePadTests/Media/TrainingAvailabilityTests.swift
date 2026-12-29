import Foundation
import XCTest
@testable import MusePad

final class TrainingAvailabilityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_850_000_000)
    private let generation = UUID()
    private let owner = UUID().uuidString
    private let chat = LinkDestination(name: "Workshop", id: UUID())

    private func approval(_ destination: TrainerDestination, manual: Bool = false) throws -> ApprovedTrainer {
        let report: LinkObject = [
            "checked_at": Int64(now.timeIntervalSince1970), "self_test": true, "python": [3, 10],
            "disk_mb": 4_200, "memory_mb": 2_048, "destination": destination.rawValue,
            "version": TrainerPreflight.version, "extractor": TrainerPreflight.extractor
        ]
        let receipt = try TrainerPreflight.verify(LinkWire.encode(report), destination: destination, now: now)
        return ApprovedTrainer(receipt: receipt, owner: owner, generation: generation, manual: manual)
    }

    private func names(_ check: ApprovedTrainer?, mic: Bool = true, set: WakeEnrollment? = nil,
                       age: Double = 0, destination: LinkDestination? = nil, canImport: Bool = true) -> Set<String> {
        TrainingAvailability.commands(owner: owner, generation: generation, chat: destination ?? chat,
            approval: check, microphone: mic, enrollment: set, download: canImport, now: now.addingTimeInterval(age))
    }

    func testRecordingRequiresTheSelectedEquipmentAndAnUnexpiredLocalCheck() throws {
        let vm = try approval(.pairedVM)
        let status: Set<String> = ["wakeword.status"]
        XCTAssertEqual(names(nil), status)
        XCTAssertEqual(names(vm, mic: false), status)
        XCTAssertEqual(names(vm), status.union(["wakeword.record"]))
        XCTAssertEqual(names(vm, age: 3601), status)
        XCTAssertEqual(names(try approval(.ownerComputer)), status)
        XCTAssertEqual(names(try approval(.ownerComputer, manual: true)), names(vm))
        XCTAssertEqual(TrainingAvailability.commands(owner: owner, generation: UUID(), chat: chat,
            approval: vm, microphone: true, enrollment: nil, download: true, now: now), status)
        XCTAssertEqual(TrainingAvailability.commands(owner: owner, generation: generation, chat: nil,
            approval: vm, microphone: true, enrollment: nil, download: true, now: now), status)
    }

    @MainActor func testRetainedRecordingsAndResultsHaveIndependentCapabilities() async throws {
        let peer = LinkTestService()
        defer { peer.mux.close() }
        let target = LinkTrainingTarget(scope: owner, chat: chat, revision: UUID(),
                                        client: LinkChatClient(mux: peer.mux, node: "room"))
        let service = LinkTrainingService(target: { target }, now: { self.now }, begin: { _ in }, finish: { _ in })
        let vm = try approval(.pairedVM)
        let computer = try approval(.ownerComputer, manual: true)
        let label = try XCTUnwrap(WakeLabel("森の朝", reading: "もりのあさ"))
        let route = try service.route(label, vm.receipt)
        let samples = [Data](repeating: Data(count: 24 * 960), count: 25)
        var set = WakeEnrollment(id: UUID(), route: route, recordings: samples)
        let saved: Set<String> = ["wakeword.status", "wakeword.delete_recordings"]
        XCTAssertEqual(names(nil, set: set), saved)
        XCTAssertEqual(names(vm, set: set), saved.union(["wakeword.record", "wakeword.send"]))
        XCTAssertEqual(names(vm, mic: false, set: set), saved.union(["wakeword.send"]))
        XCTAssertEqual(names(computer, set: set), saved.union(["wakeword.record"]))
        XCTAssertEqual(names(vm, set: set, age: 3601), saved)
        set.transfer = .unconfirmed
        XCTAssertEqual(names(vm, set: set), saved.union(["wakeword.record", "wakeword.send", "wakeword.add"]))
        set.transfer = .sent
        XCTAssertEqual(names(vm, set: set), saved.union(["wakeword.record", "wakeword.add"]))
        XCTAssertEqual(names(vm, set: set, age: 3601), saved.union(["wakeword.add"]))
        XCTAssertEqual(names(nil, set: set, canImport: false), saved)
        let other = LinkDestination(name: chat.name, id: UUID())
        XCTAssertEqual(names(nil, set: set, destination: other), saved)
        XCTAssertEqual(TrainingAvailability.commands(owner: UUID().uuidString, generation: generation, chat: chat,
            approval: vm, microphone: true, enrollment: set, download: true, now: now), ["wakeword.status"])
        XCTAssertEqual(names(nil, set: nil), ["wakeword.status"])
        XCTAssertTrue(peer.seen.isEmpty)
    }
}
