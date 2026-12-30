#if os(iOS)
import XCTest
@testable import MusePad

final class PhoneCandidateTests: XCTestCase {
    private func matches(_ count: Int) -> [PhonePerson] {
        let lines: [PhonePerson.Line] = (0..<count).map {
            .init(number: "+1202555010\($0)", kind: $0 == 0 ? .home : .mobile)
        }
        return [PhonePerson(identifier: "selection", name: "Sample", numbers: lines + [
                    .init(number: "911", kind: .other), .init(number: "*123#", kind: .work)]),
                PhonePerson(identifier: "outside", name: "Sample", numbers: [
                    .init(number: "+12025550199", kind: .work)])]
    }

    @MainActor private func review(_ phone: MusePhone) async throws -> PhoneReview {
        for _ in 0..<400 {
            if let prompt = phone.review { return prompt }
            try await Task.sleep(for: .milliseconds(5))
        }
        return try XCTUnwrap(phone.review)
    }

    @MainActor
    func testMultipleNumbersRequireSeparateConsentThenOneFreshFinalReview() async throws {
        let source = RegistrationFixture()
        source.record?.preferences.reads.contacts = .ask
        source.addressBook = matches(2)
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let call = Task { @MainActor in try await phone.perform(.call(to: "Sample")) }
        defer { call.cancel() }
        let prompt = try await review(phone)
        XCTAssertEqual(prompt.operation?.readScope, .contacts)
        XCTAssertTrue(prompt.choices.isEmpty)
        guard case let .candidates(name, numbers)? = prompt.operation else { return XCTFail("Missing candidate review") }
        XCTAssertEqual(name, "Sample")
        XCTAssertEqual(numbers.count, 2)
        let first = try XCTUnwrap(numbers.first)
        phone.answer(.dial(first), id: prompt.id)
        XCTAssertTrue(source.handoffs.isEmpty)
        XCTAssertEqual(phone.review?.id, prompt.id)
        phone.answer(.once, id: prompt.id)
        let response = try await call.value
        XCTAssertTrue(response.authorized && response.isProtected)
        let check = await response.revalidate?()
        XCTAssertEqual(check, true)
        XCTAssertEqual(Set(response.payload.keys), ["people", "result", "note"])
        XCTAssertEqual(response.payload["result"] as? String, "choose")
        let people = try XCTUnwrap(response.payload["people"] as? [RoomCommand.Object])
        XCTAssertEqual(people.count, 2)
        XCTAssertEqual(people.compactMap { $0["kind"] as? String }, ["home", "mobile"])
        XCTAssertEqual(people.compactMap { $0["number"] as? String }, ["+12025550100", "+12025550101"])
        XCTAssertTrue(people.allSatisfy { Set($0.keys) == ["name", "number", "kind"] })
        XCTAssertTrue(source.handoffs.isEmpty)
        response.finish()
        XCTAssertEqual(source.record?.preferences.reads.contacts, .ask)
        let target = try XCTUnwrap(people.last?["number"] as? String)
        let final = Task { @MainActor in try await phone.perform(.call(to: target)) }
        defer { final.cancel() }
        let dial = try await review(phone)
        XCTAssertEqual(dial.choices.count, 1)
        let selected = try XCTUnwrap(dial.choices.first)
        XCTAssertEqual(selected.destination.number, target)
        phone.answer(.dial(selected), id: prompt.id)
        phone.answer(.once, id: dial.id)
        phone.answer(.dial(first), id: dial.id)
        XCTAssertTrue(source.handoffs.isEmpty)
        phone.answer(.dial(selected), id: dial.id)
        do { _ = try await final.value; XCTFail("A system handoff cannot establish calling") }
        catch let failure as RoomFailure {
            XCTAssertTrue(failure.reason.hasPrefix("System handoff only."))
            XCTAssertFalse(failure.reason.contains(target))
        }
        XCTAssertEqual(source.handoffs.map(\.absoluteString), ["tel:" + target])
    }

    @MainActor
    func testRefusedPermissionRevocationAndContactChangesCannotRevealCandidates() async throws {
        let source = RegistrationFixture()
        source.addressBook = matches(8)
        source.record?.preferences.reads.contacts = .ask
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let refused = Task { @MainActor in try await phone.perform(.call(to: "Sample")) }
        let request = try await review(phone)
        phone.answer(.declined, id: request.id)
        do { _ = try await refused.value; XCTFail("Refused") }
        catch let failure as RoomFailure { XCTAssertTrue(failure.reason.hasPrefix("declined")) }
        XCTAssertEqual(source.record?.preferences.reads.contacts, .blocked)
        do { _ = try await phone.perform(.call(to: "Sample")); XCTFail("Blocked") } catch {}
        XCTAssertNil(phone.review)
        phone.enterSettings()
        phone.allowPrompts(.contacts, enabled: true)
        phone.leaveSettings()
        let allowed = Task { @MainActor in try await phone.perform(.call(to: "Sample")) }
        let again = try await review(phone)
        phone.answer(.ongoing, id: again.id)
        let pending = try await allowed.value
        XCTAssertEqual((pending.payload["people"] as? [RoomCommand.Object])?.count, 8)
        source.addressBook = matches(1)
        let fresh = await pending.revalidate?()
        XCTAssertEqual(fresh, false)
        phone.enterSettings()
        phone.allowPrompts(.contacts, enabled: false)
        phone.leaveSettings()
        XCTAssertFalse(pending.authorized)
        pending.finish()
        XCTAssertTrue(source.handoffs.isEmpty)
    }

    @MainActor
    func testMissingAmbiguousEmergencyAndDisabledDestinationsStayClosed() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        for (count, reason) in [(0, "not_found"), (9, "ambiguous")] {
            source.addressBook = matches(count)
            do { _ = try await phone.perform(.call(to: "Sample")); XCTFail("Unexpected handoff") }
            catch let failure as RoomFailure { XCTAssertTrue(failure.reason.hasPrefix(reason)) }
            XCTAssertNil(phone.review)
        }
        for raw in ["911", "１１９", "+81110", "*123#"] {
            do { _ = try await phone.perform(.call(to: raw)); XCTFail("Unsafe destination") } catch {}
        }
        phone.enterSettings()
        phone.setSystemDialing(false)
        phone.leaveSettings()
        do { _ = try await phone.perform(.call(to: "+12025550100")); XCTFail("Handoff disabled") } catch {}
        XCTAssertFalse(phone.available(PhoneChoice(destination: try XCTUnwrap(PhoneDestination("+12025550100")))))
        XCTAssertNil(phone.review)
        XCTAssertTrue(source.handoffs.isEmpty)
    }

    @MainActor
    func testLateAnswerAfterIncomingCallOrDecisionExpiryCannotDial() async throws {
        for incoming in [true, false] {
            let source = RegistrationFixture()
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            let operation = Task { @MainActor in try await phone.perform(.call(to: "+12025550100")) }
            let request = try await review(phone)
            let choice = try XCTUnwrap(request.choices.first)
            if incoming {
                source.changed?(.init(id: UUID(), outgoing: false, connected: false, held: false, ended: false))
            } else {
                phone.finish(.timeout)
            }
            phone.answer(.dial(choice), id: request.id)
            do { _ = try await operation.value; XCTFail("Stale call confirmation") }
            catch let failure as RoomFailure {
                if !incoming { XCTAssertTrue(failure.reason.hasPrefix("no_answer")) }
            }
            XCTAssertTrue(source.handoffs.isEmpty)
        }
    }
}
#endif
