import XCTest
@testable import MusePad

final class PhoneDomainTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private let sample = PhonePerson(identifier: "picked", name: "架空　青葉", reading: "カクウ アオバ",
                                     numbers: [.init(number: "０３－００００－００００", kind: .home),
                                               .init(number: "+1 202 555 0100", kind: .work)])

    func testDestinations() {
        for invalid in ["", "+", "+1", "1 2", "1+23", "11+0", "1++23", "##002#", "*901", "11#",
                        "110", "１１８", "１１９", "1 1 2", "9-1-1", "9-8-8", "+999", "(000)", "+81 110",
                        "184119", "186 110", "001911", "tel:0100", "0000", "123;44", "1*23", "123,456",
                        "1e10", "1234567890123456", "0100\n", "(0123", "１＃３", "#31#110"] {
            XCTAssertNil(PhoneDestination(invalid), invalid)
        }
        XCTAssertEqual(PhoneDestination("＋１ (２０２) ５５５－０１００")?.url?.absoluteString, "tel:+12025550100")
        XCTAssertNotNil(PhoneDestination("345"))
        XCTAssertNotNil(PhoneDestination("+123456789012345"))
        XCTAssertEqual(PhoneChoice.options([sample, sample]).count, 2)
        let invalid = PhonePerson(identifier: "x", name: "", numbers: [.init(number: "911", kind: .other)])
        XCTAssertTrue(PhoneChoice.options([invalid]).isEmpty)
    }

    func testEntireDestinationIsCheckedBeforeLookupOrHandoff() throws {
        let padded = "345" + String(repeating: " ", count: 37)
        XCTAssertEqual(padded.count, 40)
        XCTAssertEqual(PhoneDestination(padded)?.number, "345")
        let malformed = ["345-", "345- ", "345.", "345－", "345--678", "345- -678", "345 -678",
                         "345- 678", "345..678", "345—.678", "345－－678", "345(6)7(8)9",
                         "(34-5)678", "(345-)678", "345()", "(345)()", "345(678)", "34(+5)678",
                         "+ 345", "345\n", "345\t", "345\u{200B}", "345x1", "345;ext=1", "tel:345",
                         padded + "#", padded + "＊", padded + "911", padded + "9", padded + "+"]
        for value in malformed {
            XCTAssertNil(PhoneDestination(value), value)
            XCTAssertThrowsError(try PhoneOperation.parse("phone.call", ["to": value]), value)
            let person = PhonePerson(identifier: "test", name: "sample", numbers: [.init(number: value, kind: .home)])
            XCTAssertTrue(PhoneChoice.options([person]).isEmpty, value)
        }
        for valid in ["03-0000-0000", "(03) 0000-0000", "０３（００００）００００", "03 0000 0000",
                      "03.0000.0000", "03\u{202F}0000\u{202F}0000"] {
            XCTAssertEqual(PhoneDestination(valid)?.number, "0300000000", valid)
            XCTAssertEqual(try PhoneOperation.parse("phone.call", ["to": valid]), .call(to: valid))
        }
        XCTAssertEqual(try PhoneOperation.parse("phone.call", ["to": "  架空 青葉  "]), .call(to: "架空 青葉"))
    }

    func testCountryCodeCannotStartWithZeroOnEitherDialingRoute() throws {
        for invalid in ["+0123456789", "＋０１２３４５６７８９", " +0 (202) 555-0100 ", "+00-81-3-0000-0000"] {
            XCTAssertNil(PhoneDestination(invalid))
            XCTAssertNil(PhoneDestination.forCompanion(invalid))
            XCTAssertThrowsError(try PhoneOperation.parse("phone.call", ["to": invalid]))
            var contact = sample
            contact.numbers.insert(.init(number: invalid, kind: .mobile), at: 0)
            XCTAssertEqual(PhoneChoice.options([contact]), PhoneChoice.options([sample]))
        }
        for (input, expected) in [("０３－００００－００００", "0300000000"), ("＋８１ ３ ００００ ００００", "+81300000000"),
                                  ("+1 (202) 555-0100", "+12025550100")] {
            XCTAssertEqual(PhoneDestination(input)?.number, expected)
            XCTAssertEqual(PhoneDestination.forCompanion(expected)?.number, expected)
            XCTAssertEqual(try PhoneOperation.parse("phone.call", ["to": input]), .call(to: input))
        }
    }

    func testDialRefusalsUseExactNumberAliasesAndExpireWithoutRenewal() throws {
        let instant = ContinuousClock.now
        let choices = PhoneChoice.options([sample])
        let home = try XCTUnwrap(choices.first)
        let work = try XCTUnwrap(choices.last)
        let domestic = try XCTUnwrap(PhoneDestination("03-0000-0000"))
        let international = try XCTUnwrap(PhoneDestination("＋８１ ３ ００００ ００００"))
        let partial = try XCTUnwrap(PhoneDestination("5550100"))
        let homeRequest = PhoneReview(operation: .call(to: sample.name), choices: [home], locked: true)
        let workRequest = PhoneReview(operation: .call(to: work.destination.number), choices: [work], locked: false)
        var memory = PhoneDialRefusals()
        memory.record(.declined, for: homeRequest, at: instant)
        memory.record(.timeout, for: workRequest, at: instant.advanced(by: .seconds(1)))
        XCTAssertEqual(memory.decision(for: international, at: instant.advanced(by: .seconds(2))), .declined)
        XCTAssertNil(memory.decision(for: partial, at: instant.advanced(by: .seconds(3))))
        XCTAssertEqual(memory.decision(for: domestic, at: instant.advanced(by: .milliseconds(119_999))), .declined)
        let deadline = instant.advanced(by: .seconds(120))
        XCTAssertNil(memory.decision(for: international, at: deadline))
        XCTAssertEqual(memory.decision(for: work.destination, at: deadline), .timeout)
        XCTAssertNil(memory.decision(for: work.destination, at: instant.advanced(by: .seconds(121))))
    }

    func testOnlyRefusedOrExpiredRemoteDialCardsPreventAnotherQuestion() throws {
        let now = ContinuousClock.now
        let choices = PhoneChoice.options([sample])
        let first = try XCTUnwrap(choices.first)
        let dial = PhoneReview(operation: .call(to: sample.name), choices: [first], locked: false)
        let lookup = PhoneReview(operation: .candidates(query: sample.name, matches: choices), choices: [], locked: false)
        let local = PhoneReview(operation: nil, choices: [first], locked: false)
        var memory = PhoneDialRefusals()
        memory.record(.declined, for: lookup, at: now)
        memory.record(.timeout, for: local, at: now)
        for other in [PhoneAnswer.cancelled, .once, .ongoing, .dial(first)] {
            memory.record(other, for: dial, at: now)
        }
        XCTAssertNil(memory.decision(for: first.destination, at: now))

        // Filling the bounded memory must not discard all recent decisions.
        for index in 0...32 {
            let number = try XCTUnwrap(PhoneDestination("+12025550" + String(100 + index)))
            let review = PhoneReview(operation: .call(to: number.number), choices: [PhoneChoice(destination: number)],
                                     locked: false)
            memory.record(.declined, for: review, at: now)
        }
        let previous = try XCTUnwrap(PhoneDestination("+1 (202) 555 0131"))
        XCTAssertEqual(memory.decision(for: previous, at: now), .declined)
    }

    func testScopedDirectory() {
        let notPicked = PhonePerson(identifier: "notPicked", name: "架空青葉", numbers: sample.numbers)
        let both = [notPicked, sample]
        XCTAssertTrue(PhonePerson.search("架空", authorized: [], among: both).isEmpty)
        XCTAssertEqual(PhonePerson.search("あおばさん", authorized: ["picked"], among: both), [sample])
        XCTAssertEqual(PhonePerson.search("架 空・青葉 様", authorized: ["picked"], among: both), [sample])
        XCTAssertTrue(PhonePerson.search("555", authorized: ["picked"], among: both).isEmpty)
        let specific = PhonePerson.search("５５５ ０１００", authorized: ["picked"], among: both)
        XCTAssertEqual(specific.first?.numbers.map(\.kind), [.work])
        XCTAssertTrue(PhoneDestination.matches("03 0000 0000", query: "+81 3 0000 0000"))
        XCTAssertTrue(PhoneDestination.matches("+81 3 0000 0000", query: "03 0000 0000"))
        XCTAssertFalse(PhoneDestination.matches("03 0000 0000", query: "0-00"))
        let rows = Array(repeating: sample, count: 11)
        let data = PhoneResults.contacts(rows)
        XCTAssertEqual(data["count"] as? Int, 11)
        XCTAssertEqual((data["contacts"] as? [RoomCommand.Object])?.count, 10)
        XCTAssertNil((data["contacts"] as? [RoomCommand.Object])?.first?["identifier"])
    }

    func testOnlySupportedPhoneCommandsAreAdvertised() throws {
        let options = PhoneOperation.commands { _ in RoomReply([:]) }
        let supported: Set<String> = ["phone.calls", "phone.contacts", "phone.notifications", "phone.call",
                                      "phone.nearby", "phone.nearby_log", "light.now", "light.log"]
        XCTAssertEqual(options.count, supported.count)
        XCTAssertEqual(Set(options.map(\.name)), supported)
        XCTAssertTrue(options.allSatisfy { $0.timeoutMS == ($0.name == "phone.nearby" ? 60_000 : 50_000) })
        let commands = Dictionary(uniqueKeysWithValues: options.map { ($0.name, $0) })
        let envelope = LinkCommands.register(id: UUID().uuidString, node: "test-ipad", commands: commands)
        let params = try XCTUnwrap(envelope["params"] as? RoomCommand.Object)
        let wire = try XCTUnwrap(params["commands_v2"] as? RoomCommand.Object)
        XCTAssertEqual(Set(wire.keys), supported)
        for name in supported {
            let descriptor = try XCTUnwrap(wire[name] as? RoomCommand.Object, name)
            XCTAssertEqual(descriptor["timeout_ms"] as? Int, name == "phone.nearby" ? 60_000 : 50_000, name)
        }
    }

    func testPhoneCommandArguments() throws {
        XCTAssertEqual(try PhoneOperation.parse("phone.calls", [:]), .calls(kind: nil, query: nil, limit: 20))
        XCTAssertEqual(try PhoneOperation.parse("phone.contacts", ["query": "  架空 "]), .contacts(query: "架空"))
        for invalid: Any in [false, 0, 201, -1, 1.1, "20", NSNull()] {
            XCTAssertThrowsError(try PhoneOperation.parse("phone.notifications", ["limit": invalid]))
        }
        XCTAssertThrowsError(try PhoneOperation.parse("phone.calls", ["limit": 101]))
        XCTAssertThrowsError(try PhoneOperation.parse("phone.calls", ["kind": "unknown"]))
        XCTAssertThrowsError(try PhoneOperation.parse("phone.calls", ["query": 1]))
        XCTAssertThrowsError(try PhoneOperation.parse("phone.call", ["to": " "]))
        XCTAssertThrowsError(try PhoneOperation.parse("phone.call", ["to": String(repeating: "絵", count: 41)]))
    }

    func testUnadvertisedControlsAreParsedAndRejectedWithoutAProvider() throws {
        let cases: [(String, RoomCommand.Object, PhoneOperation)] = [
            ("phone.hang_up", [:], .hangUp),
            ("phone.recording", [:], .recording(index: 1)),
            ("phone.recording", ["call": 5], .recording(index: 5)),
            ("phone.delete_recording", [:], .delete(index: 1, all: false)),
            ("phone.delete_recording", ["call": 2, "all": true], .delete(index: 2, all: true)),
            ("phone.auto_record", ["on": true], .autoRecord(true)),
            ("phone.auto_record", ["on": false], .autoRecord(false))
        ]
        let published = Set(PhoneOperation.commands { _ in RoomReply([:]) }.map(\.name))
        for (name, fields, expected) in cases {
            XCTAssertFalse(published.contains(name), name)
            let request = try PhoneOperation.parse(name, fields)
            XCTAssertEqual(request, expected, name)
            XCTAssertNil(request.readScope, name)
            let refusal = try XCTUnwrap(request.unavailable, name)
            XCTAssertFalse(refusal.reason.isEmpty, name)
            XCTAssertThrowsError(try request.requireProvider(), name) { error in
                XCTAssertEqual((error as? RoomFailure)?.reason, refusal.reason, name)
            }
        }
        XCTAssertThrowsError(try PhoneOperation.parse("phone.hang_up", ["value": true]))
        XCTAssertThrowsError(try PhoneOperation.parse("phone.auto_record", ["on": 1]))
        XCTAssertThrowsError(try PhoneOperation.parse("phone.auto_record", [:]))
        XCTAssertThrowsError(try PhoneOperation.parse("phone.recording", ["call": 6]))
        XCTAssertThrowsError(try PhoneOperation.parse("phone.delete_recording", ["call": 0]))
        XCTAssertThrowsError(try PhoneOperation.parse("phone.delete_recording", ["all": "true"]))
    }

    func testObservedRingDismissalAndOverlappingCalls() {
        var tracker = ObservedCalls()
        var ring = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
        var other = PhoneObservation(id: UUID(), outgoing: true, connected: true, held: true, ended: false)
        XCTAssertTrue(tracker.receive(ring, now: start))
        XCTAssertFalse(tracker.receive(ring, now: start))
        XCTAssertTrue(tracker.receive(other, now: start))
        XCTAssertEqual(tracker.card?.id, ring.id)
        tracker.dismiss(ring.id)
        XCTAssertTrue(tracker.busy)
        XCTAssertEqual(tracker.card?.id, other.id)
        XCTAssertNil(tracker.card?.connectedSince)
        other.ended = true
        tracker.receive(other, now: start)
        XCTAssertNil(tracker.card)
        XCTAssertTrue(tracker.busy)
        ring.ended = true
        tracker.receive(ring, now: start)
        XCTAssertFalse(tracker.busy)
        ring.ended = false
        XCTAssertFalse(tracker.receive(ring, now: start))
        let stale = PhoneObservation(id: UUID(), outgoing: false, connected: true, held: false, ended: false)
        tracker.receive(stale, now: start)
        tracker.retain([])
        XCTAssertFalse(tracker.receive(stale, now: start))
        XCTAssertFalse(tracker.busy)
    }

    func testHistorySeparatesCallsFromNotesAndPreservesUnknown() throws {
        var history = PhoneHistory()
        let ended = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: true)
        history.record(ended, now: start)
        XCTAssertEqual(history.calls.first?.kind, .unknown)
        XCTAssertTrue(history.selectedCalls(kind: .missed, query: nil).isEmpty)
        XCTAssertTrue(history.selectedCalls(kind: nil, query: "any").isEmpty)
        XCTAssertTrue(history.notices.isEmpty)
        let result = PhoneResults(now: start.addingTimeInterval(65), zone: TimeZone(secondsFromGMT: 0)!)
        let payload = result.calls(history.calls, limit: 20)
        let item = try XCTUnwrap((payload["calls"] as? [RoomCommand.Object])?.first)
        XCTAssertEqual(Set(item.keys), ["kind", "minutes_ago", "time"])
        XCTAssertEqual(item["minutes_ago"] as? Int, 1)
        XCTAssertEqual(item["time"] as? String, "2023-11-14 22:13")
        let bytes = String(repeating: "a", count: 498) + "春"
        XCTAssertEqual(PhoneText.capped(bytes).utf8.count, 498)
        let long = PhoneNotice(id: UUID(), time: start, title: "test", message: bytes, bundleID: "test")
        history.record(long, now: start)
        history.record(long, now: start)
        XCTAssertEqual(history.notices.count, 1)
        let notes = result.notifications(history.notices, limit: 20)
        XCTAssertNil(notes["calls"])
        let content = try XCTUnwrap((notes["items"] as? [RoomCommand.Object])?.first)
        XCTAssertEqual(content["category"] as? String, "other")
        XCTAssertEqual(content["message"] as? String, PhoneText.capped(bytes))
        for i in 1...501 {
            let date = start.addingTimeInterval(Double(i))
            history.record(PhoneNotice(id: UUID(), time: date, title: "test", message: "", bundleID: "test"), now: date)
        }
        XCTAssertEqual(history.notices.count + history.calls.count, 500)
        XCTAssertTrue(history.calls.isEmpty)
        history.purge(at: start.addingTimeInterval(501 + PhoneHistory.maximumAge))
        XCTAssertTrue(history.notices.isEmpty)
    }

    func testSwitchingLanguageChangesOnlyGeneratedNoteHeadingsEvenAfterRestart() throws {
        let body = "書架 / 书架 · Note from iPhone"
        let source = NearbyNote(id: UUID(), text: body, source: "test.helper")
        let original = PhoneNotice(companion: source, time: start)
        let bytes = try JSONEncoder().encode(original)
        let restored = try JSONDecoder().decode(PhoneNotice.self, from: bytes)
        var legacyFields = try LinkWire.object(bytes)
        legacyFields.removeValue(forKey: "generatedTitle")
        legacyFields["title"] = "iPhoneからのメモ"
        let oldBytes = try JSONSerialization.data(withJSONObject: legacyFields)
        let old = try JSONDecoder().decode(PhoneNotice.self, from: oldBytes)
        let custom = PhoneNotice(id: UUID(), time: start, title: "Note from iPhone",
                                 message: body, bundleID: "test.custom")
        for note in [original, restored, old] {
            XCTAssertEqual(note.heading(in: .english), "Note from iPhone")
            XCTAssertEqual(note.heading(in: .japanese), "iPhoneからのメモ")
            XCTAssertEqual(note.heading(in: .simplified), "来自 iPhone 的备忘录")
            XCTAssertEqual(note.heading(in: .traditional), "來自 iPhone 的備忘錄")
            XCTAssertEqual(note.id, source.id)
            XCTAssertEqual(note.bundleID, source.source)
            XCTAssertEqual(note.message, body)
            let response = PhoneResults(now: start).notifications([note], limit: 1)
            let entry = try XCTUnwrap((response["items"] as? [RoomCommand.Object])?.first)
            XCTAssertEqual(entry["title"] as? String, note.heading())
            XCTAssertEqual(entry["message"] as? String, body)
        }
        for language in CabinLanguage.allCases {
            XCTAssertEqual(custom.heading(in: language), custom.title)
        }
    }

    func testPermissionAndDisplayAreIndependent() {
        var choices = PhonePreferences()
        XCTAssertFalse(choices.accepts("test"))
        XCTAssertFalse(choices.requiresPhone || choices.autoConnect || choices.allowOwnerAccess)
        XCTAssertTrue(PhoneScope.allCases.allSatisfy { choices.reads[$0] == .ask })
        choices.receivesNotes = true
        choices.reads[.calls] = .ongoing
        choices.reads[.contacts] = .blocked
        XCTAssertTrue(choices.accepts("test"))
        XCTAssertEqual(choices.reads[.notifications], .ask)
        choices.mutedSources.insert("test")
        XCTAssertFalse(choices.accepts("test"))
        XCTAssertTrue(choices.accepts("another"))
        var stack = PhoneBannerStack()
        let notices = (0..<3).map { i in
            PhoneNotice(id: UUID(), time: start, title: String(i), message: "", bundleID: "test")
        }
        for notice in notices { stack.show(notice, now: start) }
        XCTAssertEqual(stack.cards.map(\.title), ["1", "2"])
        stack.show(notices[2], now: start)
        XCTAssertEqual(stack.cards.count, 2)
        stack.suppress(at: start)
        stack.show(notices[0], now: start.addingTimeInterval(3))
        XCTAssertTrue(stack.cards.isEmpty)
        stack.show(notices[0], now: start.addingTimeInterval(5))
        XCTAssertEqual(stack.cards.count, 1)
        stack.expire(start.addingTimeInterval(8))
        XCTAssertTrue(stack.cards.isEmpty)
    }
}

extension PhoneDomainTests {
    func testCallWaitingRetainsEachConnectionInstantAndFollowsTheActiveCall() {
        var first = PhoneObservation(id: UUID(), outgoing: true, connected: false, held: false, ended: false)
        var other = PhoneObservation(id: UUID(), outgoing: false, connected: false, held: false, ended: false)
        var state = ObservedCalls()
        state.receive(first, now: start)
        first.connected = true
        state.receive(first, now: start.addingTimeInterval(2))
        state.receive(other, now: start.addingTimeInterval(15))
        XCTAssertEqual(state.card?.id, first.id)
        XCTAssertEqual(state.card?.connectedSince, start.addingTimeInterval(2))
        XCTAssertEqual(state.otherCards.map(\.id), [other.id])
        XCTAssertNil(state.otherCards.first?.connectedSince)
        other.connected = true
        state.receive(other, now: start.addingTimeInterval(20))
        first.held = true
        state.receive(first, now: start.addingTimeInterval(21))
        XCTAssertEqual(state.card?.id, other.id)
        XCTAssertEqual(state.card?.connectedSince, start.addingTimeInterval(20))
        first.held = false
        state.receive(first, now: start.addingTimeInterval(34))
        other.held = true
        state.receive(other, now: start.addingTimeInterval(35))
        XCTAssertEqual(state.card?.id, first.id)
        XCTAssertEqual(state.card?.connectedSince, start.addingTimeInterval(2))
        other.ended = true
        state.receive(other, now: start.addingTimeInterval(40))
        XCTAssertEqual(state.card?.id, first.id)
        XCTAssertTrue(state.otherCards.isEmpty)
        XCTAssertTrue(state.busy)
    }
}
