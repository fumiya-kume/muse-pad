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

    @MainActor private func expectNoQuestion(_ target: String, using command: RoomCommand, from phone: MusePhone,
                                            reason: String) async throws {
        // Cancel a regressed prompt promptly instead of waiting for the real
        // 40-second timer to produce a misleading no_answer.
        let watch = Task { @MainActor in
            while !Task.isCancelled {
                if phone.review != nil {
                    XCTFail("Repeated request presented a second question")
                    phone.finish(.cancelled)
                    return
                }
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
            }
        }
        defer { watch.cancel() }
        do {
            let reply = try await command.prepare(["to": target])
            reply.finish()
            XCTFail("A refusal cannot return contacts or a successful call")
        } catch let failure as RoomFailure {
            XCTAssertEqual(failure.reason, reason)
        }
        XCTAssertNil(phone.review)
        XCTAssertNil(phone.operationID)
    }

    @MainActor
    func testNameNumberAndFormattingChangesKeepTheSameDeclineOrTimeoutPrivate() async throws {
        for outcome in [PhoneAnswer.declined, .timeout] {
            let source = RegistrationFixture()
            source.addressBook = matches(1)
            source.record?.preferences.reads.contacts = .blocked
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            let commands = PhoneOperation.commands { try await phone.perform($0) }
            let command = try XCTUnwrap(commands.first { $0.name == "phone.call" })
            let original = outcome == .declined ? "Sample" : "+12025550100"
            let first = Task { @MainActor in try await command.prepare(["to": original]) }
            defer { first.cancel() }
            let question = try await review(phone)
            let chosen = try XCTUnwrap(question.choices.first)
            XCTAssertEqual(question.choices.count, 1)
            XCTAssertEqual(chosen.destination.number, "+12025550100")
            if outcome == .declined { phone.answer(.declined, id: question.id) }
            else { phone.finish(.timeout) }
            let reason: String
            do {
                let reply = try await first.value
                reply.finish()
                return XCTFail("Call refusal cannot disclose data")
            } catch let failure as RoomFailure {
                reason = failure.reason
                XCTAssertTrue(reason.hasPrefix(outcome == .declined ? "declined:" : "no_answer:"))
                XCTAssertFalse(reason.contains("Sample"))
                XCTAssertFalse(reason.contains("555"))
            }

            for alias in [original, "Sample", "ＳＡＭＰＬＥ", "amp", "+12025550100", "＋１ (２０２) ５５５－０１００"] {
                try await expectNoQuestion(alias, using: command, from: phone, reason: reason)
                XCTAssertFalse(bus.phonePromptVisible)
            }
            XCTAssertTrue(source.handoffs.isEmpty)
            XCTAssertEqual(source.record?.preferences.reads.contacts, .blocked)

            // Do not drop the refused candidate and turn the other one into
            // an unrequested one-number call. Sharing remains independently off.
            source.addressBook = matches(2)
            try await expectNoQuestion("Sample", using: command, from: phone,
                                       reason: "Read access disabled. The owner can review Phone settings. Do not repeat.")
            XCTAssertTrue(source.handoffs.isEmpty)
            XCTAssertFalse(bus.phonePromptVisible)

            // The same display name may now resolve to a different number.
            source.addressBook = [PhonePerson(identifier: "selection", name: "Sample", numbers: [
                .init(number: "+12025550101", kind: .mobile)])]
            let different = Task { @MainActor in try await command.prepare(["to": "Sample"]) }
            defer { different.cancel() }
            let newQuestion = try await review(phone)
            XCTAssertNotEqual(newQuestion.id, question.id)
            let replacement = try XCTUnwrap(newQuestion.choices.first)
            XCTAssertEqual(replacement.destination.number, "+12025550101")
            phone.answer(.dial(chosen), id: question.id)
            phone.answer(.dial(chosen), id: newQuestion.id)
            XCTAssertTrue(source.handoffs.isEmpty)
            XCTAssertEqual(phone.review?.id, newQuestion.id)
            phone.answer(.dial(replacement), id: newQuestion.id)
            do {
                let reply = try await different.value
                reply.finish()
                XCTFail("A system handoff cannot establish calling")
            } catch let failure as RoomFailure {
                XCTAssertTrue(failure.reason.hasPrefix("System handoff only."))
                XCTAssertFalse(failure.reason.contains("Sample"))
                XCTAssertFalse(failure.reason.contains("555"))
            }
            XCTAssertEqual(source.handoffs.map(\.absoluteString), ["tel:+12025550101"])
            XCTAssertEqual(source.record?.preferences.reads.contacts, .blocked)
        }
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

    @MainActor
    func testIncomingCallOrLostAuthorityBeforeHandoffKeepsMuseConversation() async throws {
        enum Block: CaseIterable { case atApproval, beforeLaunch, locked, inactive, newPolicy, unavailable }
        for block in Block.allCases {
            let source = RegistrationFixture()
            let (bus, phone) = source.make()
            bus.link.activeChat = "Main"
            bus.media.phase = .listen
            var stops = 0
            bus.endCall = { [weak bus] in
                stops += 1
                bus?.media.phase = .idle
            }
            let request = Task { @MainActor in try await phone.perform(.call(to: "+12025550100")) }
            defer { request.cancel() }
            let question = try await review(phone)
            let choice = try XCTUnwrap(question.choices.first)
            let ringing = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
            // Deliberately withhold the delegate callback. Either the tap
            // or the next main-actor turn sees the call, never both.
            if block == .atApproval { source.current = [ringing] }
            phone.answer(.dial(choice), id: question.id)
            switch block {
            case .atApproval: source.current = []
            case .beforeLaunch: source.current = [ringing]
            case .locked: source.protectedData = false
            case .inactive: source.foreground = false
            case .newPolicy:
                bus.passcodeSet = true
                bus.passcodeSet = false
            case .unavailable: source.canDial = false
            }
            do { _ = try await request.value; XCTFail("Unexpected dial result") }
            catch let error as RoomFailure { XCTAssertFalse(error.reason.hasPrefix("System handoff only.")) }
            XCTAssertTrue(source.handoffs.isEmpty, String(describing: block))
            XCTAssertEqual(stops, 0, String(describing: block))
            XCTAssertTrue(bus.media.inCall)
            XCTAssertFalse(bus.phonePromptVisible || phone.dialInProgress)
            XCTAssertNil(phone.operationID)
        }
    }

    @MainActor private func showPhoneSettings(_ phone: MusePhone, in room: RoomController) {
        room.overlay = .settings
        var sheet = room.bus.conditions
        sheet.modal = true
        room.bus.update(sheet)
        phone.enterSettings(in: room)
        XCTAssertEqual(phone.dialSettingsSession, room.accessSession)
    }

    @MainActor
    func testEmptyOptionalSearchKeepsOneTimeIPadPickerAndHandoffInTheSameSettings() async throws {
        enum Stage: CaseIterable { case picking, reviewing, handingOff, dismissing }
        for stage in Stage.allCases {
            let source = RegistrationFixture()
            source.record?.preferences.selectedContacts = []
            source.record?.preferences.reads.contacts = .ask
            let (room, phone) = source.makePhoneRoom()
            defer { withExtendedLifetime(room) {} }
            showPhoneSettings(phone, in: room)
            defer { phone.leaveSettings() }
            let target = try XCTUnwrap(phone.archive.trust)
            phone.choose(.once)
            let picker = try XCTUnwrap(phone.choosing)
            if stage == .picking { phone.radio.searchExpired(target) }
            XCTAssertEqual(phone.choosing?.id, picker.id)
            phone.picked(try XCTUnwrap(matches(1).first), selection: picker)
            let question = try XCTUnwrap(phone.review)
            let choice = try XCTUnwrap(question.choices.first)
            XCTAssertNil(phone.companionOption(choice))
            XCTAssertTrue(source.handoffs.isEmpty)
            if stage == .dismissing {
                room.overlay = nil
                phone.radio.searchExpired(target)
                XCTAssertNil(phone.review)
                room.overlay = .settings
                phone.enterSettings(in: room)
                room.bus.activity = { XCTFail("The dismissed review survived reopening Settings") }
                phone.answer(.dial(choice), id: question.id)
                XCTAssertTrue(source.handoffs.isEmpty)
                continue
            }
            if stage == .reviewing { phone.radio.searchExpired(target) }
            XCTAssertEqual(phone.review?.id, question.id)
            XCTAssertEqual(phone.review?.limit, question.limit)
            phone.answer(.dial(choice), id: question.id)
            if stage == .handingOff { phone.radio.searchExpired(target) }
            XCTAssertNil(phone.review)
            phone.answer(.dial(choice), id: question.id)
            for _ in 0..<400 {
                if phone.feedback != nil { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(source.handoffs.map(\.absoluteString), ["tel:+12025550100"], String(describing: stage))
            XCTAssertEqual(source.record?.preferences.selectedContacts.isEmpty, true)
            XCTAssertEqual(source.record?.preferences.reads.contacts, .ask)
        }
    }

    @MainActor
    func testLateIPadApprovalDuringSettingsDismissalIsCancelledAtTheTap() throws {
        let source = RegistrationFixture()
        source.record?.owner = nil
        let (room, phone) = source.makePhoneRoom()
        defer { withExtendedLifetime(room) {} }
        showPhoneSettings(phone, in: room)
        phone.localNumber("+12025550100")
        let question = try XCTUnwrap(phone.review)
        let choice = try XCTUnwrap(question.choices.first)
        XCTAssertTrue(phone.available(choice))
        room.overlay = nil
        // Neither the conditions update nor onDisappear has run.
        XCTAssertTrue(phone.canConfigure && room.bus.conditions.modal)
        XCTAssertNil(phone.dialSettingsSession)
        room.bus.activity = { XCTFail("A dismissed approval was accepted") }
        phone.answer(.dial(choice), id: question.id)
        XCTAssertNil(phone.review)
        XCTAssertNotNil(phone.feedback)
        XCTAssertTrue(source.handoffs.isEmpty)
        phone.leaveSettings()
    }

    @MainActor
    func testQueuedIPadHandoffNeedsTheSameSettingsSessionBeforeAndAfterClosingMuse() async throws {
        enum Change: CaseIterable { case none, dismiss, reopen, duringClose }
        for change in Change.allCases {
            let source = RegistrationFixture()
            let (room, phone) = source.makePhoneRoom()
            defer { withExtendedLifetime(room) {} }
            let bus = room.bus
            let visible = bus.conditions
            showPhoneSettings(phone, in: room)
            let original = room.accessSession
            var stops = 0
            bus.media.phase = .listen
            bus.endCall = { [weak room] in
                stops += 1
                room?.bus.media.phase = .idle
                if change == .duringClose { room?.overlay = nil }
            }
            phone.localNumber("+12025550100")
            let question = try XCTUnwrap(phone.review)
            let choice = try XCTUnwrap(question.choices.first)
            phone.answer(.dial(choice), id: question.id)
            XCTAssertNil(phone.review)
            XCTAssertNil(phone.feedback)
            XCTAssertTrue(source.handoffs.isEmpty)
            // Stay on the main actor until the dismissal has taken effect.
            if change == .dismiss {
                room.overlay = nil
                bus.update(visible)
            } else if change == .reopen {
                room.overlay = nil
                room.overlay = .settings
                XCTAssertNotEqual(room.accessSession, original)
            }
            XCTAssertTrue(phone.canConfigure)
            for _ in 0..<400 {
                if phone.feedback != nil { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertNotNil(phone.feedback, String(describing: change))
            XCTAssertFalse(phone.dialInProgress)
            XCTAssertEqual(stops, change == .none || change == .duringClose ? 1 : 0)
            if change == .none {
                XCTAssertEqual(source.handoffs.map(\.absoluteString), ["tel:+12025550100"])
            } else {
                XCTAssertTrue(source.handoffs.isEmpty, String(describing: change))
            }
            phone.leaveSettings()
            room.overlay = nil
        }
    }

    @MainActor
    func testSettingsDialChecksHeldCallBeforeHandoffAndAllowsEndedSnapshot() async throws {
        for ended in [false, true] {
            let source = RegistrationFixture()
            let (room, phone) = source.makePhoneRoom()
            defer { withExtendedLifetime(room) {} }
            showPhoneSettings(phone, in: room)
            phone.localNumber("+12025550100")
            let question = try XCTUnwrap(phone.review)
            let choice = try XCTUnwrap(question.choices.first)
            phone.answer(.dial(choice), id: question.id)
            source.current = [.init(id: UUID(), outgoing: true, connected: true, held: !ended, ended: ended)]
            for _ in 0..<400 {
                if phone.feedback != nil { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertNotNil(phone.feedback)
            XCTAssertNil(phone.review)
            XCTAssertEqual(source.handoffs.map(\.absoluteString), ended ? ["tel:+12025550100"] : [])
            phone.leaveSettings()
        }
    }

    @MainActor
    func testEmptySnapshotWhileRecheckingInterruptedCallCannotAuthorizeSettingsDial() throws {
        let source = RegistrationFixture()
        let (room, phone) = source.makePhoneRoom()
        let bus = room.bus
        defer { withExtendedLifetime(room) {} }
        let original = bus.conditions
        var away = original
        away.foreground = false
        let call = PhoneObservation(id: UUID(), outgoing: false, connected: true, held: false, ended: false)
        source.current = [call]
        source.changed?(call)
        bus.update(away)
        source.current = []
        bus.update(original)
        XCTAssertTrue(phone.awaitingCallCheck || phone.calls.hasPendingReturns)
        XCTAssertFalse(bus.phoneBusy)
        showPhoneSettings(phone, in: room)
        phone.localNumber("+12025550100")
        let question = try XCTUnwrap(phone.review)
        phone.answer(.dial(try XCTUnwrap(question.choices.first)), id: question.id)
        XCTAssertNil(phone.review)
        XCTAssertNotNil(phone.feedback)
        XCTAssertTrue(source.handoffs.isEmpty)
        phone.leaveSettings()
    }

    @MainActor
    func testHandoffRechecksCallLockAndAuthorizationAfterClosingMuse() async throws {
        enum Scenario: CaseIterable {
            case normal, incoming, locked, inactive, newPolicy, newChat, replacedCall, contacts, stillTalking
        }
        for scenario in Scenario.allCases {
            let source = RegistrationFixture()
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            bus.link.activeChat = "Main"
            let other = LinkDestination(name: "Side", id: UUID())
            if scenario == .replacedCall {
                var link = bus.link
                link.chatNames.append(other.name)
                link.chatDestinations.append(other)
                bus.link = link
            }
            bus.media.phase = .listen
            var stops = 0
            bus.endCall = { [weak bus] in
                stops += 1
                guard let bus, scenario != .stillTalking else { return }
                bus.media.phase = .idle
                bus.link.activeChat = nil
                switch scenario {
                case .incoming:
                    source.current = [.init(id: UUID(), outgoing: false, connected: false, held: false, ended: false)]
                case .locked: source.protectedData = false
                case .inactive: source.foreground = false
                case .newPolicy:
                    bus.passcodeSet = true
                    bus.passcodeSet = false
                case .newChat: bus.link.chatGeneration += 1
                case .replacedCall:
                    var link = bus.link
                    link.activeChat = other.name
                    link.activeChatID = other.id
                    bus.link = link
                case .contacts: source.contactAccess = .denied
                case .normal, .stillTalking: break
                }
            }
            let request = Task { @MainActor in try await phone.perform(.call(to: "Sample")) }
            defer { request.cancel() }
            let question = try await review(phone)
            phone.answer(.dial(try XCTUnwrap(question.choices.first)), id: question.id)
            do { _ = try await request.value; XCTFail("Cannot report a placed call") }
            catch let error as RoomFailure {
                XCTAssertEqual(error.reason.hasPrefix("System handoff only."), scenario == .normal, String(describing: scenario))
            }
            XCTAssertEqual(stops, 1)
            XCTAssertEqual(source.handoffs.map(\.absoluteString), scenario == .normal ? ["tel:+12025550100"] : [],
                           String(describing: scenario))
            XCTAssertNil(phone.review)
            XCTAssertNil(phone.operationID)
            XCTAssertFalse(phone.dialInProgress)
        }
    }

    @MainActor
    func testNamedDialRechecksLimitedSetEvenWhenOnlyTheOtherContactChanges() async throws {
        let person = try XCTUnwrap(matches(1).first)
        let other = PhonePerson(identifier: "second", name: "Other", numbers: [
            .init(number: "+12025550199", kind: .home)])
        for initial in [PhoneAccess.ask, .ongoing] {
            let source = RegistrationFixture()
            source.record?.preferences.selectedContacts = ["selection", "second"]
            source.record?.preferences.reads.contacts = initial
            if initial == .ongoing {
                source.record?.preferences.reads.contactGrant = .limited(["selection", "second"])
            }
            source.addressBook = [person, other]
            let (bus, phone) = source.make()
            bus.media.phase = .listen
            var stops = 0
            bus.endCall = { stops += 1 }
            let request = Task { @MainActor in try await phone.perform(.call(to: person.name)) }
            defer { request.cancel() }
            let question = try await review(phone)
            let choice = try XCTUnwrap(question.choices.first)
            XCTAssertEqual(choice.contact, person.identifier)
            source.addressBook = [person]
            phone.answer(.dial(choice), id: question.id)
            do { _ = try await request.value; XCTFail("The original contact scope is no longer valid") }
            catch let error as RoomFailure { XCTAssertFalse(error.reason.contains(choice.destination.number)) }
            XCTAssertEqual(source.fetches, 2)
            XCTAssertEqual(stops, 0)
            XCTAssertTrue(bus.media.inCall)
            XCTAssertTrue(source.handoffs.isEmpty)
            XCTAssertEqual(phone.archive.preferences.reads.contacts, .ask)
            XCTAssertNil(phone.operationID)
        }
    }

    @MainActor
    func testTypedNumberHandoffNeverRequestsDirectoryOrNearbyAccess() async throws {
        let source = RegistrationFixture()
        source.record?.trust = nil
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let checks = source.permissionChecks
        let request = Task { @MainActor in try await phone.perform(.call(to: "+12025550100")) }
        defer { request.cancel() }
        let question = try await review(phone)
        let choice = try XCTUnwrap(question.choices.first)
        XCTAssertNil(choice.contact)
        source.contactAccess = .denied
        phone.answer(.dial(choice), id: question.id)
        do { _ = try await request.value; XCTFail("Cannot report a placed call") }
        catch let error as RoomFailure { XCTAssertTrue(error.reason.hasPrefix("System handoff only.")) }
        XCTAssertEqual(source.handoffs.map(\.absoluteString), ["tel:+12025550100"])
        XCTAssertEqual(source.permissionChecks, checks)
        XCTAssertEqual(source.fetches, 0)
        XCTAssertFalse(phone.radio.running)
    }

    @MainActor
    func testCachedPresenceCannotAuthorizeDialWithoutLiveProof() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        bus.passcodeSet = true
        bus.trustedDevicePresent = true
        XCTAssertNotNil(phone.archive.trust)
        XCTAssertFalse(phone.radio.verifies(phone.archive.trust))
        let commands = PhoneOperation.commands { try await phone.perform($0) }
        let command = try XCTUnwrap(commands.first { $0.name == "phone.call" })
        try await expectNoQuestion("+12025550100", using: command, from: phone,
                                   reason: "busy: keep the room open and check the current phone connection.")
        XCTAssertTrue(source.handoffs.isEmpty)
        // An independently unlocked settings session can still remove the
        // unavailable phone and keep using the iPad's local capabilities.
        phone.enterSettings()
        phone.forget()
        XCTAssertNil(phone.archive.trust)
        XCTAssertFalse(bus.trustedDevicePresent)
        phone.localNumber("+12025550100")
        let choice = try XCTUnwrap(phone.review?.choices.first)
        XCTAssertTrue(phone.available(choice))
        phone.leaveSettings()
    }
}
#endif
