import Foundation
import XCTest
@testable import MusePad

@MainActor private final class SyntheticPhoneListener: PhoneVoiceListener {
    var appended = 0
    var stops = 0
    let callback: PhoneVoiceInput.Callback
    init(_ callback: @escaping PhoneVoiceInput.Callback) { self.callback = callback }
    func append(_ frame: [Int16]) { appended += 1 }
    func stop() { stops += 1 }
}

final class PhoneVoiceTests: XCTestCase {
    func testConsentStartsOffAndOlderEncryptedPreferencesDoNotOptIn() throws {
        let original = PhonePreferences()
        XCTAssertNotEqual(original.spokenDecisions, true)
        let data = try JSONEncoder().encode(original)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(encoded["spokenDecisions"])
        let restored = try JSONDecoder().decode(PhonePreferences.self, from: data)
        XCTAssertNotEqual(restored.spokenDecisions, true)
        var approved = restored
        approved.spokenDecisions = true
        let copy = try JSONDecoder().decode(PhonePreferences.self, from: JSONEncoder().encode(approved))
        XCTAssertEqual(copy.spokenDecisions, true)
    }

    func testOnlyOneFinalConfidentShortUnambiguousWord() {
        func parse(_ text: String, alternatives: [String] = [], final: Bool = true, segments: Int = 1,
                   duration: Double = 0.4, confidence: Float = 0.92) -> PhoneVoiceWord? {
            PhoneVoiceWord.recognize(text, alternatives: alternatives, final: final,
                                     segments: segments, duration: duration, confidence: confidence)
        }
        XCTAssertEqual(parse("Yes", alternatives: ["yes", "YES"]), .yes)
        XCTAssertEqual(parse("ＮＯ"), .no)
        XCTAssertEqual(parse("はい"), .yes)
        XCTAssertEqual(parse("いいえ"), .no)
        for text in ["", "yes?", "yes!", "yesterday", "nope", "yes no", "yes yes", "yes, please",
                     "はい？", "はいはい", "はい、お願いします", "はい、いいえ", "いいえはい", "いいですよ",
                     "承認", "always", "yes\n", "yes\u{200B}", "ok"] {
            XCTAssertNil(parse(text), text)
        }
        XCTAssertNil(parse("yes", alternatives: ["no"]))
        XCTAssertNil(parse("はい", alternatives: ["灰"]))
        XCTAssertNil(parse("no", final: false))
        XCTAssertNil(parse("yes", segments: 2))
        XCTAssertNil(parse("yes", duration: 0.01))
        XCTAssertNil(parse("yes", duration: 1.5))
        XCTAssertNil(parse("yes", confidence: 0.5))
        XCTAssertNil(parse("yes", confidence: .nan))
    }

    func testOnlyCurrentUnlockedReviewCanShareOnceOrHandOffOneNumber() throws {
        let person = PhoneChoice(destination: try XCTUnwrap(PhoneDestination("+12025550100")))
        let second = PhoneChoice(destination: try XCTUnwrap(PhoneDestination("+12025550101")))
        let reads: [PhoneOperation] = [.notifications(limit: 1), .calls(kind: nil, query: nil, limit: 1),
                                       .contacts(query: "unit")]
        for op in reads {
            let prompt = PhoneReview(operation: op, choices: [], locked: false)
            XCTAssertEqual(prompt.spokenAnswer(.yes, id: prompt.id, passcodeSet: false), .once)
            XCTAssertEqual(prompt.spokenAnswer(.no, id: prompt.id, passcodeSet: false), .declined)
            XCTAssertNil(prompt.spokenAnswer(.yes, id: UUID(), passcodeSet: false))
            XCTAssertNil(prompt.spokenAnswer(.yes, id: prompt.id, passcodeSet: true))
        }
        let single = PhoneReview(operation: .call(to: "unit"), choices: [person], locked: false)
        XCTAssertEqual(single.spokenAnswer(.yes, id: single.id, passcodeSet: false), .dial(person))
        XCTAssertEqual(single.spokenAnswer(.no, id: single.id, passcodeSet: false), .declined)
        XCTAssertNil(single.spokenAnswer(.yes, id: single.id, passcodeSet: true))
        let denied = [
            PhoneReview(operation: nil, choices: [person], locked: false),
            PhoneReview(operation: .call(to: "unit"), choices: [], locked: false),
            PhoneReview(operation: .call(to: "unit"), choices: [person, second], locked: false),
            PhoneReview(operation: .call(to: "unit"), choices: [person], locked: true),
            PhoneReview(operation: .hangUp, choices: [], locked: false),
            PhoneReview(operation: .recording(index: 1), choices: [], locked: false),
            PhoneReview(operation: .contacts(query: "unit"), choices: [], locked: false,
                        created: Date.now.addingTimeInterval(-45))
        ]
        for prompt in denied {
            XCTAssertNil(prompt.spokenAnswer(.yes, id: prompt.id, passcodeSet: false))
            XCTAssertNil(prompt.spokenAnswer(.no, id: prompt.id, passcodeSet: false))
        }
    }

    func testQuietBoundariesAndSpeechAfterTheFirstAnswer() {
        var input = PhoneVoiceWindow()
        for _ in 0..<30 { XCTAssertEqual(input.feed(level: 700), .wait) }
        for _ in 0..<14 { XCTAssertEqual(input.feed(level: 20), .wait) }
        XCTAssertEqual(input.feed(level: 20), .ready)
        for _ in 0..<10 { XCTAssertEqual(input.feed(level: 700), .append) }
        for _ in 0..<34 { XCTAssertEqual(input.feed(level: 20), .append) }
        XCTAssertEqual(input.feed(level: 20), .finish)
        XCTAssertTrue(input.ending)
        XCTAssertEqual(input.feed(level: 500), .reject)

        var long = PhoneVoiceWindow()
        for _ in 0..<15 { _ = long.feed(level: 0) }
        for _ in 0..<70 { XCTAssertEqual(long.feed(level: 500), .append) }
        XCTAssertEqual(long.feed(level: 500), .reject)

        var second = PhoneVoiceWindow()
        for _ in 0..<15 { _ = second.feed(level: 0) }
        for _ in 0..<10 { _ = second.feed(level: 500) }
        for _ in 0..<17 { _ = second.feed(level: 0) }
        XCTAssertEqual(second.feed(level: 500), .reject)
    }

    @MainActor func testOldResultsCannotAnswerNewPromptsOrSurviveCancellationAndPlayback() async throws {
        let frame = [Int16](repeating: 600, count: 480)
        var opened = [SyntheticPhoneListener]()
        let input = PhoneVoiceInput { callback in
            let listener = SyntheticPhoneListener(callback)
            opened.append(listener)
            return listener
        }
        var access = true
        var mode = PhoneVoiceInput.Readiness.ready
        input.readiness = { mode }
        var events = [PhoneVoiceEvent]()
        let report: PhoneVoiceInput.Callback = { events.append($0) }
        let first = UUID()
        input.begin(first, permitted: { true }, report: report)
        input.route(frame)
        XCTAssertTrue(opened.isEmpty)
        input.visibility(true)
        input.begin(first, permitted: { access }, report: report)
        mode = .waiting
        input.route(frame)
        XCTAssertTrue(opened.isEmpty)
        mode = .ready
        input.route(frame)
        let previous = try XCTUnwrap(opened.last)
        XCTAssertEqual(previous.appended, 1)
        input.cancel(first)
        XCTAssertEqual(previous.stops, 1)
        // Even an accidental second presentation of the same view identity
        // cannot transfer callbacks from the retired recognizer.
        input.begin(first, permitted: { access }, report: report)
        input.route(frame)
        previous.callback(.answer(.yes))
        XCTAssertFalse(events.contains(.answer(.yes)))
        input.playback()
        opened.last?.callback(.answer(.yes))
        XCTAssertFalse(events.contains(.answer(.yes)))
        input.begin(UUID(), permitted: { access }, report: report)
        input.route(frame)
        access = false
        opened.last?.callback(.answer(.yes))
        XCTAssertFalse(events.contains(.answer(.yes)))
        access = true
        input.begin(UUID(), permitted: { access }, report: report)
        input.route(frame)
        mode = .blocked
        opened.last?.callback(.answer(.yes))
        XCTAssertFalse(events.contains(.answer(.yes)))
        mode = .ready
        input.begin(UUID(), permitted: { access }, report: report)
        input.route(frame)
        input.visibility(false)
        opened.last?.callback(.answer(.yes))
        XCTAssertFalse(events.contains(.answer(.yes)))

        input.visibility(true)
        input.begin(UUID(), permitted: { true }, report: report)
        input.route(frame)
        opened.last?.callback(.answer(.no))
        opened.last?.callback(.answer(.yes))
        XCTAssertEqual(events.filter { $0 == .answer(.no) }.count, 1)
        XCTAssertFalse(events.contains(.answer(.yes)))
        XCTAssertTrue(opened.allSatisfy { $0.stops == 1 })
    }

    @MainActor func testNoListenerFallsBackToTouch() async {
        let input = PhoneVoiceInput { _ in nil }
        input.visibility(true)
        input.readiness = { .ready }
        var events = [PhoneVoiceEvent]()
        input.begin(UUID(), permitted: { true }) { events.append($0) }
        input.route([Int16](repeating: 0, count: 480))
        XCTAssertEqual(events, [.waiting, .touch])
    }
}

#if os(iOS)
import Combine

@MainActor private final class PhoneVoiceTestSession: LinkVoiceSession {
    var discarded = 0
    var sends = 0
    var closes = 0
    var onClose: (() -> Void)?
    func discardInput() { discarded += 1 }
    func send(_ frame: Data) { sends += 1 }
    func close() {
        closes += 1
        onClose?()
    }
    func interrupt() {}
}

extension PhoneVoiceTests {
    @MainActor func testOnlyTheReviewedNumberEndsMuseAudioBeforeOneSystemHandoff() async throws {
        for confirm in [false, true] {
            let source = RegistrationFixture()
            source.record?.trust = nil
            source.record?.preferences.spokenDecisions = false
            let (bus, phone) = source.make()
            let media = MuseMedia(bus: bus)
            // Install the product end-call handler without starting a device
            // stream, a speech recognizer or a transport.
            media.device.gain = 0
            media.bind()
            bus.link.activeChat = bus.link.selection
            let run = LiveAudioCall(origin: .tap, video: false, now: media.now, chat: bus.link.selection,
                                    previous: [], wait: .standard, chatGeneration: bus.link.chatGeneration)
            let session = PhoneVoiceTestSession()
            run.session = session
            run.ready = true
            media.call = run
            media.attachPhoneVoice(to: run)
            bus.media.phase = .listen
            bus.media.capturing = true
            bus.media.level = 0.5
            let sample = [Int16](repeating: 480, count: 480)
            run.pacer.add(sample)
            XCTAssertEqual(run.pacer.count, 1)
            run.bufferedAnswer = [.audio(Data(count: 48))]
            session.onClose = { [weak bus, weak media, weak run] in
                XCTAssertTrue(source.handoffs.isEmpty)
                XCTAssertNil(media?.call)
                XCTAssertEqual(run?.pacer.count, 0)
                XCTAssertEqual(run?.bufferedAnswer.isEmpty, true)
                XCTAssertNil(bus?.phoneVoiceInput)
                XCTAssertNil(bus?.widgetVoiceInput)
                bus?.link.activeChat = nil
            }
            // Observe the synchronous publication from finishCall. The
            // simulated system opener must still have no URL at this point.
            var idle = 0
            let observer = bus.$media.dropFirst().sink { state in
                guard state.phase == .idle else { return }
                idle += 1
                XCTAssertEqual(session.closes, 1)
                XCTAssertNil(run.session)
                XCTAssertFalse(state.capturing)
                XCTAssertEqual(state.level, 0)
                XCTAssertTrue(source.handoffs.isEmpty)
            }
            defer { observer.cancel(); session.onClose = nil }

            let number = "+12025550158"
            let task = Task { @MainActor in try await phone.perform(.call(to: number)) }
            defer { task.cancel() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while phone.review == nil && ContinuousClock.now < deadline { await Task.yield() }
            let question = try XCTUnwrap(phone.review)
            let choice = try XCTUnwrap(question.choices.first)
            XCTAssertEqual(choice.destination.number, number)
            XCTAssertTrue(bus.phonePromptVisible)
            XCTAssertTrue(run.privacyHeld)
            XCTAssertEqual(session.discarded, 1)
            XCTAssertFalse(bus.media.capturing)
            media.microphone(sample, in: run)
            XCTAssertEqual(run.pacer.count, 0)
            let other = PhoneChoice(destination: try XCTUnwrap(PhoneDestination("+12025550159")))
            phone.answer(.dial(other), id: question.id)
            phone.answer(.dial(choice), id: UUID())
            XCTAssertEqual(phone.review?.id, question.id)
            XCTAssertTrue(media.call === run && bus.media.inCall)
            XCTAssertFalse(run.bufferedAnswer.isEmpty)
            XCTAssertEqual(session.closes, 0)
            XCTAssertTrue(source.handoffs.isEmpty)

            phone.answer(confirm ? .dial(choice) : .declined, id: question.id)
            phone.answer(.dial(choice), id: question.id)
            do {
                let reply = try await task.value
                reply.finish()
                XCTFail("A handoff must never report a placed call")
            } catch let failure as RoomFailure {
                XCTAssertTrue(failure.reason.hasPrefix(confirm ? "System handoff only." : "declined:"))
            }
            XCTAssertFalse(bus.phonePromptVisible)
            XCTAssertNil(phone.review)
            XCTAssertEqual(session.closes, confirm ? 1 : 0)
            XCTAssertEqual(idle, confirm ? 1 : 0)
            XCTAssertEqual(source.handoffs.map(\.absoluteString), confirm ? ["tel:" + number] : [])
            if confirm {
                XCTAssertNil(media.call)
                XCTAssertNil(bus.link.activeChat)
                media.microphone(sample, in: run)
                media.device.gain = 1
                media.play(Data(count: 48), in: run) { _, _ in
                    XCTFail("A reply for the closed conversation must not restart output")
                }
                XCTAssertEqual(run.pacer.count, 0)
                XCTAssertTrue(run.bufferedAnswer.isEmpty)
                XCTAssertFalse(bus.media.capturing || bus.media.inCall)
            } else {
                XCTAssertTrue(media.call === run && bus.media.inCall)
                XCTAssertNotNil(run.session)
            }
            XCTAssertEqual(session.sends, 0)
            XCTAssertEqual(source.speechRequests, 0)
        }
    }

    @MainActor func testDisplayingEvenATouchOnlyPromptImmediatelyClosesBothRemoteAudioQueues() async {
        let bus = RoomBus()
        let media = MuseMedia(bus: bus)
        let run = LiveAudioCall(origin: .tap, video: false, now: 0, chat: "Main", previous: [], wait: .standard)
        let session = PhoneVoiceTestSession()
        run.session = session
        run.ready = true
        media.call = run
        media.attachPhoneVoice(to: run)
        let sample = [Int16](repeating: 480, count: 480)
        run.pacer.add(sample)
        var widgetDecisions = 0
        bus.consumeSpokenAnswer = { _, _ in widgetDecisions += 1; return true }
        bus.phonePromptVisible = true
        XCTAssertTrue(run.privacyHeld)
        XCTAssertEqual(run.pacer.count, 0)
        XCTAssertEqual(session.discarded, 1)
        media.synchronizePrivacy(run, held: false)
        XCTAssertTrue(run.privacyHeld)
        media.microphone(sample, in: run)
        bus.spokenPromptID = UUID()
        media.ownerCaption("yes", id: "stale", in: run)
        XCTAssertEqual(widgetDecisions, 0)
        XCTAssertTrue(run.log.lines.isEmpty)
        XCTAssertEqual(run.pacer.count, 0)
        XCTAssertEqual(session.sends, 0)
        bus.spokenPromptID = nil
        bus.phonePromptVisible = false
        media.synchronizePrivacy(run, held: false)
        XCTAssertFalse(run.privacyHeld)
        XCTAssertEqual(session.discarded, 2)
        XCTAssertEqual(session.sends, 0)
    }

    @MainActor func testBusRevocationsInvalidateEvenAlreadyRecognizedSpeech() async throws {
        let interrupt: [(RoomBus) -> Void] = [
            { $0.phonePromptVisible = false }, { $0.passcodeSet = true }, { $0.media.phase = .speak },
            { $0.media.playing = true }, { $0.conditions.muted = true }, { $0.conditions.phoneBusy = true },
            { $0.conditions.foreground = false }, { $0.conditions.presenceAllowed = false },
            { $0.presenceAllowed = false }, { $0.phoneBusy = true }, { $0.phoneCardVisible = true },
            { $0.browserVisible = true }, { $0.trainingVisible = true }, { $0.spokenPromptID = UUID() },
            { $0.discardOwner() }
        ]
        for change in interrupt {
            let bus = RoomBus()
            var listener: SyntheticPhoneListener?
            let input = PhoneVoiceInput { callback in
                listener = SyntheticPhoneListener(callback)
                return listener
            }
            input.readiness = { .ready }
            bus.conditions = RoomConditions(foreground: true)
            bus.media.phase = .wait
            bus.phoneVoiceInput = input
            bus.phonePromptVisible = true
            var events = [PhoneVoiceEvent]()
            input.begin(UUID(), permitted: { true }) { events.append($0) }
            input.route([Int16](repeating: 0, count: 480))
            let started = try XCTUnwrap(listener)
            change(bus)
            started.callback(.answer(.yes))
            XCTAssertEqual(started.stops, 1)
            XCTAssertEqual(events, [.waiting, .touch])
        }
    }
}
#endif

extension PhoneVoiceTests {
    @MainActor func testDisplayGuardStartsAfterPresentationAndRestartsOnReplacement() throws {
        let frame = [Int16](repeating: 650, count: 480)
        var time = 17.0
        var opened = [SyntheticPhoneListener]()
        var cutoffs = [Double]()
        var events = [PhoneVoiceEvent]()
        let input = PhoneVoiceInput(uptime: { time }) { callback in
            let listener = SyntheticPhoneListener(callback)
            opened.append(listener)
            return listener
        }
        input.discardBefore = { cutoffs.append($0) }
        input.readiness = { .ready }
        input.visibility(true)
        input.displayed(UUID(), permitted: { true }) { events.append($0) }
        input.route(frame)
        time = 18.999
        input.route(frame)
        XCTAssertEqual(cutoffs, [19])
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(events, [.waiting])
        time = 19
        input.route(frame)
        let old = try XCTUnwrap(opened.first)
        XCTAssertEqual(old.appended, 1)
        input.visibility(false)
        input.visibility(true)
        time = 24
        input.displayed(UUID(), permitted: { true }) { events.append($0) }
        old.callback(.answer(.yes))
        time = 25.999
        input.route(frame)
        XCTAssertEqual(cutoffs, [19, 26])
        XCTAssertEqual(opened.count, 1)
        XCTAssertFalse(events.contains(.answer(.yes)))
        time = 26
        input.route(frame)
        XCTAssertEqual(opened.count, 2)
        opened[1].callback(.answer(.no))
        opened[1].callback(.answer(.yes))
        XCTAssertEqual(events, [.waiting, .touch, .waiting, .answer(.no)])
    }
}

extension PhoneVoiceTests {
    func testWidgetConfirmationRequiresExplicitScopeAndNoOtherConversation() {
        func decision(_ words: String, alternatives: [String] = []) -> WidgetVoiceWord? {
            WidgetVoiceWord.recognize(words, alternatives: alternatives, final: true, segments: 2,
                                      duration: 0.8, confidence: 0.95)
        }
        XCTAssertEqual(decision("はい"), .once)
        XCTAssertEqual(decision("ＡＬＬＯＷ ＯＮＣＥ"), .once)
        XCTAssertEqual(decision("この版だけ許可"), .once)
        XCTAssertEqual(decision("常に許可"), .remember)
        XCTAssertEqual(decision("always allow"), .remember)
        XCTAssertEqual(decision("許可しない"), .decline)
        XCTAssertNil(decision("yes", alternatives: ["no"]))
        XCTAssertNil(decision("はい", alternatives: ["常に許可"]))
        for words in ["はい？", "はい、でも許可しない", "常に許可はしない", "次回から許可して",
                      "yes when I get home", "allow once and dial", "always", "yesterday", "remember",
                      "話したら「はい」と答えて", "は い", "yes yes", "y-e-s"] {
            XCTAssertNil(decision(words), words)
        }
    }
}

extension PhoneVoiceTests {
    func testBothChineseScriptsRequireAnUnqualifiedStandaloneDecisionForEachPurpose() {
        func phone(_ text: String, _ count: Int = 1) -> PhoneVoiceWord? {
            PhoneVoiceWord.recognize(text, alternatives: [], final: true, segments: count,
                                     duration: 0.6, confidence: 0.93)
        }
        func widget(_ text: String) -> WidgetVoiceWord? {
            WidgetVoiceWord.recognize(text, alternatives: [], final: true, segments: 2,
                                      duration: 0.7, confidence: 0.91)
        }
        XCTAssertEqual(phone("是"), .yes)
        XCTAssertEqual(phone("是的", 2), .yes)
        XCTAssertEqual(phone("否"), .no)
        XCTAssertEqual(phone("不是", 2), .no)
        for text in ["允许", "允許", "只允许一次", "僅此一次"] {
            XCTAssertNil(phone(text))
            XCTAssertEqual(widget(text), .once)
        }
        for text in ["一律允許", "始终允许", "總是允許"] {
            XCTAssertNil(phone(text))
            XCTAssertEqual(widget(text), .remember)
        }
        for text in ["拒绝", "拒絕", "不允许", "不允許"] { XCTAssertEqual(widget(text), .decline) }
        for text in ["是吗", "是嗎", "『是』", "是，等等", "是不是", "好像是", "是的，不过别打",
                     "如果是", "始终允许吗", "如果允許", "不一定允许", "允许然后打电话", "好", "结束通话"] {
            XCTAssertNil(phone(text), text)
            XCTAssertNil(widget(text), text)
        }
    }
}
