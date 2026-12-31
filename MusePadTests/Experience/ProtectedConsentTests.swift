import Foundation
import XCTest
#if os(iOS)
import SwiftUI
import UIKit
#endif
@testable import MusePad

/// Supply final recognition candidates at the on-device listener boundary.
private struct ConsentWords {
    let language: CabinLanguage
    let yes: String
    let no: String
    let version: String
    let always: String
    let uncertain: [String]

    static let samples: [Self] = [
        .init(language: .english, yes: "yes", no: "no", version: "allow once", always: "always allow",
              uncertain: ["“yes”", "yes if safe", "yesterday", "yes, wait", "yes, no", "always allow?"]),
        .init(language: .japanese, yes: "はい", no: "いいえ", version: "この版だけ許可", always: "常に許可",
              uncertain: ["「はい」", "安全ならはい", "はいる", "はい、待って", "はい、いいえ", "常に許可？"]),
        .init(language: .simplified, yes: "是", no: "否", version: "仅此一次", always: "始终允许",
              uncertain: ["“是”", "如果安全就是", "我是", "是，等等", "是，不是", "始终允许吗"]),
        .init(language: .traditional, yes: "是", no: "否", version: "僅此一次", always: "始終允許",
              uncertain: ["「是」", "如果安全就是", "我是", "是，等一下", "是，不是", "始終允許嗎"])
    ]

    func phone(_ text: String, alternative: String? = nil) -> PhoneVoiceWord? {
        PhoneVoiceWord.recognize(text, alternatives: [alternative ?? text], final: true,
                                 segments: 1, duration: 0.55, confidence: 0.98)
    }

    func widget(_ text: String, alternative: String? = nil) -> WidgetVoiceWord? {
        WidgetVoiceWord.recognize(text, alternatives: [alternative ?? text], final: true,
                                  segments: text == yes || text == no ? 1 : 2, duration: 0.55, confidence: 0.98)
    }
}

final class ProtectedConsentTests: XCTestCase {
    func testFourLanguagesKeepPrivateReadCallAndWidgetScopesDistinct() throws {
        XCTAssertEqual(Set(ConsentWords.samples.map(\.language)), Set(CabinLanguage.allCases))
        let line = PhonePerson.Line(number: "+12025550128", kind: .mobile)
        let person = PhonePerson(identifier: "selected", name: "試験 · 語言", numbers: [line])
        let sameNumber = PhonePerson(identifier: "other", name: "同名候補", numbers: [line])
        let chosen = try XCTUnwrap(PhoneChoice(person: person, line: line))
        let wrongPerson = try XCTUnwrap(PhoneChoice(person: sameNumber, line: line))
        let wrongNumber = try XCTUnwrap(PhoneChoice(person: person, line: .init(number: "+12025550129", kind: .work)))
        let reads: [(PhoneOperation, PhoneScope)] = [
            (.contacts(query: person.name), .contacts), (.notifications(limit: 2), .notifications),
            (.calls(kind: nil, query: nil, limit: 1), .calls), (.lightLog, .light), (.nearby, .proximity)
        ]
        for words in ConsentWords.samples {
            let tag = words.language.rawValue
            let yes = try XCTUnwrap(words.phone(words.yes), tag)
            let no = try XCTUnwrap(words.phone(words.no), tag)
            XCTAssertEqual(words.widget(words.yes), .once, tag)
            XCTAssertEqual(words.widget(words.version), .once, tag)
            XCTAssertEqual(words.widget(words.always), .remember, tag)
            XCTAssertEqual(words.widget(words.no), .decline, tag)
            XCTAssertNil(words.phone(words.always), tag)
            XCTAssertNil(words.phone(words.version), tag)
            XCTAssertNil(words.phone(words.yes, alternative: words.no), tag)
            XCTAssertNil(words.widget(words.yes, alternative: words.always), tag)
            XCTAssertNil(words.widget(words.always, alternative: words.no), tag)
            for text in words.uncertain {
                XCTAssertNil(words.phone(text), text)
                XCTAssertNil(words.widget(text), text)
            }
            let call = PhoneReview(operation: .call(to: person.name), choices: [chosen], locked: false)
            XCTAssertEqual(call.spokenAnswer(yes, id: call.id, passcodeSet: false), .dial(chosen), tag)
            XCTAssertEqual(call.spokenAnswer(no, id: call.id, passcodeSet: false), .declined, tag)
            XCTAssertNil(call.spokenAnswer(yes, id: call.id, passcodeSet: true), tag)
            for other in [PhoneAnswer.once, .ongoing, .dial(wrongNumber), .dial(wrongPerson)] {
                XCTAssertFalse(call.permits(other, id: call.id), tag)
            }
            for (operation, scope) in reads {
                let read = PhoneReview(operation: operation, choices: [], locked: false)
                XCTAssertEqual(read.operation?.readScope, scope, tag)
                XCTAssertEqual(read.spokenAnswer(yes, id: read.id, passcodeSet: false), .once, tag)
                XCTAssertEqual(read.spokenAnswer(no, id: read.id, passcodeSet: false), .declined, tag)
                XCTAssertNil(call.spokenAnswer(yes, id: read.id, passcodeSet: false), tag)
                XCTAssertNil(read.spokenAnswer(yes, id: call.id, passcodeSet: false), tag)
                XCTAssertFalse(read.permits(.dial(chosen), id: read.id), tag)
                var grants = PhonePermissions()
                grants.record(.once, for: scope)
                XCTAssertEqual(grants[scope], .ask, tag)
                grants.record(.ongoing, for: scope)
                XCTAssertEqual(grants[scope], .ongoing, tag)
                grants.record(.declined, for: scope)
                XCTAssertEqual(grants[scope], .blocked, tag)
                XCTAssertTrue(PhoneScope.allCases.filter { $0 != scope }.allSatisfy { grants[$0] == .ask }, tag)
            }
        }
    }
}

#if os(iOS)
@MainActor private final class ConsentListener: PhoneVoiceListener {
    var clock = 100.0
    var received = 0
    var callback: PhoneVoiceInput.Callback?
    func append(_ frame: [Int16]) { received += 1 }
    func stop() { callback = nil }
}

extension ProtectedConsentTests {
    @MainActor private func waitForDecision(_ ready: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(3))
        while !ready() && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(ready())
    }

    @MainActor private func pending(_ phone: MusePhone) async throws -> PhoneReview {
        try await waitForDecision { phone.review != nil }
        return try XCTUnwrap(phone.review)
    }

    /// Use MusePhone's real protected operations and a fake local device. A
    /// returned payload still has to pass the delivery check before retirement.
    @MainActor func testFourLanguagesSingleReadCannotAuthorizeLaterReadOrDial() async throws {
        for words in ConsentWords.samples {
            let source = RegistrationFixture()
            source.record?.preferences.reads = PhonePermissions()
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            let speech = ConsentListener()
            let input = PhoneVoiceInput(uptime: { speech.clock }) { callback in
                speech.callback = callback
                return speech
            }
            input.readiness = { .ready }
            bus.phoneVoiceInput = input
            bus.media.phase = .listen
            bus.link.activeChat = "Main"
            // This phone-only fixture has no media service. Close the
            // simulated conversation only when the reviewed handoff asks.
            var stops = 0
            bus.endCall = { [weak bus] in
                stops += 1
                guard let bus, bus.media.inCall, bus.phoneVoiceInput === input,
                      bus.link.activeChat == "Main", bus.link.activeChatID == nil else {
                    XCTFail("Unexpected conversation at handoff in " + words.language.rawValue)
                    return
                }
                XCTAssertTrue(source.handoffs.isEmpty, words.language.rawValue)
                input.cancel()
                bus.phoneVoiceInput = nil
                bus.link.activeChat = nil
                bus.media.phase = .idle
            }
            defer { input.cancel() }
            let request = PhoneOperation.notifications(limit: 1)
            let read = Task { @MainActor in try await phone.perform(request) }
            defer { read.cancel() }
            let first = try await pending(phone)
            let yes = try XCTUnwrap(words.phone(words.yes))
            let no = try XCTUnwrap(words.phone(words.no))
            let grant = try XCTUnwrap(first.spokenAnswer(yes, id: first.id, passcodeSet: bus.passcodeSet))
            phone.displayed(first.id)
            let frame = [Int16](repeating: 0, count: 480)
            speech.clock = 101.99
            input.route(frame)
            XCTAssertEqual(speech.received, 0)
            speech.clock = 102
            input.route(frame)
            let late = speech.callback
            if UIAccessibility.isVoiceOverRunning {
                XCTAssertEqual(phone.voiceEvent, .touch)
                XCTAssertNil(late)
                phone.answer(.once, id: first.id)
            } else {
                let delivered = try XCTUnwrap(late)
                XCTAssertEqual(speech.received, 1)
                delivered(.answer(yes))
            }
            XCTAssertNil(phone.review)
            phone.answer(.ongoing, id: first.id)
            let payload = try await read.value
            XCTAssertTrue(payload.authorized && payload.isProtected)
            XCTAssertEqual(payload.payload["count"] as? Int, 1)
            payload.finish()
            XCTAssertEqual(source.record?.preferences.reads.notifications, .ask)

            let again = Task { @MainActor in try await phone.perform(request) }
            defer { again.cancel() }
            let second = try await pending(phone)
            XCTAssertNotEqual(second.id, first.id)
            phone.displayed(second.id)
            late?(.answer(yes))
            phone.answer(grant, id: first.id)
            XCTAssertEqual(phone.review?.id, second.id)
            let refusal = try XCTUnwrap(second.spokenAnswer(no, id: second.id, passcodeSet: bus.passcodeSet))
            speech.clock = 104
            input.route(frame)
            if UIAccessibility.isVoiceOverRunning { phone.answer(refusal, id: second.id) }
            else {
                let delivered = try XCTUnwrap(speech.callback)
                delivered(.answer(no))
                delivered(.answer(yes))
            }
            XCTAssertNil(phone.review)
            do { _ = try await again.value; XCTFail("Refusal returned a protected payload") }
            catch let error as RoomFailure { XCTAssertTrue(error.reason.hasPrefix("declined")) }
            XCTAssertEqual(source.record?.preferences.reads.notifications, .blocked)
            XCTAssertEqual(source.record?.preferences.reads.contacts, .ask)

            // Ongoing private access is available only by an explicit tap.
            let history = Task { @MainActor in
                try await phone.perform(.calls(kind: nil, query: nil, limit: 1))
            }
            defer { history.cancel() }
            let category = try await pending(phone)
            XCTAssertEqual(category.operation?.readScope, .calls)
            XCTAssertNil(words.phone(words.always))
            phone.answer(.ongoing, id: category.id)
            let log = try await history.value
            XCTAssertTrue(log.isProtected && log.authorized)
            log.finish()
            XCTAssertEqual(source.record?.preferences.reads.calls, .ongoing)
            XCTAssertEqual(source.record?.preferences.reads.notifications, .blocked)
            XCTAssertEqual(source.record?.preferences.reads.contacts, .ask)

            let dial = Task { @MainActor in try await phone.perform(.call(to: "Sample")) }
            defer { dial.cancel() }
            let target = try await pending(phone)
            let match = try XCTUnwrap(target.choices.first)
            XCTAssertEqual(match.name, "Sample")
            XCTAssertEqual(match.destination.number, "+12025550100")
            phone.displayed(target.id)
            speech.clock = 106
            input.route(frame)
            if !UIAccessibility.isVoiceOverRunning {
                let callback = try XCTUnwrap(speech.callback)
                let quoted = try XCTUnwrap(words.uncertain.first)
                callback(words.phone(quoted).map(PhoneVoiceEvent.answer) ?? .touch)
                callback(.answer(yes))
            }
            XCTAssertEqual(phone.voiceEvent, .touch)
            phone.answer(grant, id: target.id)
            phone.answer(.dial(match), id: first.id)
            XCTAssertEqual(phone.review?.id, target.id)
            XCTAssertTrue(source.handoffs.isEmpty)
            XCTAssertEqual(stops, 0, words.language.rawValue)
            let lookups = source.fetches
            let confirmed = try XCTUnwrap(target.spokenAnswer(yes, id: target.id, passcodeSet: bus.passcodeSet))
            phone.answer(confirmed, id: target.id)
            phone.answer(confirmed, id: target.id)
            do { _ = try await dial.value; XCTFail("A simulated system handoff cannot establish calling") }
            catch let error as RoomFailure { XCTAssertTrue(error.reason.hasPrefix("System handoff only.")) }
            XCTAssertEqual(source.handoffs.map(\.absoluteString), ["tel:+12025550100"])
            XCTAssertGreaterThan(source.fetches, lookups, words.language.rawValue)
            XCTAssertEqual(stops, 1, words.language.rawValue)
            XCTAssertFalse(bus.media.inCall, words.language.rawValue)
            XCTAssertNil(bus.link.activeChat, words.language.rawValue)
            XCTAssertEqual(source.record?.preferences.reads.contacts, .ask)
        }
    }

    @MainActor func testFourLanguagesWidgetAnswersStayWithHostAndRevision() async throws {
        let hosts = ["calendar-a.example.org", "calendar-b.example.org", "calendar-c.example.org"]
        let fields: RoomCommand.Object = ["path": "sample.zip", "name": "calendar", "hosts": hosts]
        for words in ConsentWords.samples {
            let room = RoomFixture()
            defer { room.close() }
            room.source["sample.zip"] = WidgetFixtureFile.zip([WidgetFixtureFile("index.html", "<p>日历</p>")])
            room.source["data.json"] = Data("[1]".utf8)
            _ = try await room.command(.save, fields)
            let initial = try XCTUnwrap(room.model.prompt)
            let answers: [(String, WidgetAccess.Choice)] = [(words.yes, .revision), (words.always, .remember), (words.no, .decline)]
            for (index, pair) in answers.enumerated() {
                let prompt = try XCTUnwrap(room.model.prompt)
                room.model.promptAppeared(prompt)
                XCTAssertEqual(prompt.host, hosts[index])
                XCTAssertEqual(prompt.revision, initial.revision)
                let respond = room.bus.beginWidgetAnswer(prompt.id)
                for phrase in words.uncertain {
                    if let recognized = words.widget(phrase) { _ = respond(recognized.rawValue) }
                    XCTAssertEqual(room.model.prompt?.id, prompt.id, phrase)
                    XCTAssertNil(room.model.library.panel("calendar")?.access.choices[prompt.host], phrase)
                }
                let recognized = try XCTUnwrap(words.widget(pair.0))
                XCTAssertTrue(respond(recognized.rawValue))
                XCTAssertFalse(respond(WidgetVoiceWord.remember.rawValue))
                let access = try XCTUnwrap(room.model.library.panel("calendar")?.access)
                XCTAssertEqual(access.choices[prompt.host], pair.1)
                XCTAssertEqual(access.pending, Array(hosts.dropFirst(index + 1)))
            }
            _ = try await room.command(.refresh, ["path": "data.json", "name": "calendar"])
            let refreshed = try XCTUnwrap(room.model.library.panel("calendar")?.access)
            XCTAssertEqual(refreshed.revision, initial.revision)
            XCTAssertEqual(refreshed.allowed, Array(hosts.prefix(2)))
            XCTAssertEqual(refreshed.denied, [hosts[2]])
            _ = try await room.command(.save, fields)
            let next = try XCTUnwrap(room.model.library.panel("calendar")?.access)
            XCTAssertNotEqual(next.revision, initial.revision)
            XCTAssertEqual(next.pending, [hosts[0]])
            XCTAssertEqual(next.allowed, [hosts[1]])
            XCTAssertEqual(next.denied, [hosts[2]])
            room.model.choose(.remember, for: initial)
            XCTAssertEqual(room.model.library.panel("calendar")?.access, next)
        }
    }

    /// The app reads Bundle.main at launch. Assertions on actual rendered
    /// prompts and verification copy therefore use this process's language.
    @MainActor func testOwnerVerificationIdentifiesReadCategoryAndExactWidgetScope() async throws {
        let language = CabinLanguage.current
        let source = RegistrationFixture()
        source.record?.preferences.reads = PhonePermissions()
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        bus.passcodeSet = true
        var confirmation: OwnerQuestion?
        bus.authorizeQuestion = { request in
            XCTAssertTrue(request.valid())
            confirmation = request
            return false
        }
        let request = Task { @MainActor in try await phone.perform(.contacts(query: "Sample")) }
        defer { request.cancel() }
        let locked = try await pending(phone)
        XCTAssertTrue(locked.locked)
        phone.answer(.once, id: locked.id)
        XCTAssertEqual(phone.review?.id, locked.id)
        phone.unlock(locked.id)
        try await waitForDecision { phone.review == nil }
        let read = try XCTUnwrap(confirmation)
        XCTAssertEqual(read.id, locked.id)
        XCTAssertEqual(read.kind, .phone)
        XCTAssertEqual(read.title, language.select("Selected contacts", "選択した連絡先", "已选联系人", "所選聯絡人"))
        XCTAssertEqual(read.action, language.select("Review request", "依頼内容を確認", "查看请求", "查看要求"))
        XCTAssertFalse(read.valid())
        XCTAssertFalse(read.message.contains("Sample"))
        do { _ = try await request.value; XCTFail("Cancelling review shared private information") }
        catch let error as RoomFailure { XCTAssertTrue(error.reason.hasPrefix("declined")) }
        XCTAssertEqual(source.record?.preferences.reads.contacts, .blocked)
        XCTAssertEqual(source.fetches, 0)
        XCTAssertTrue(source.handoffs.isEmpty)

        let entry = language.select("Widget network access", "ウィジェットの通信許可", "小组件网络访问", "小工具網路存取")
        let options: [(WidgetAccess.Choice, String)] = [
            (.revision, language.select("Allow this version", "この版だけ許可", "允许此版本", "允許此版本")),
            (.remember, language.select("Always allow", "常に許可", "始终允许", "始終允許"))
        ]
        XCTAssertNotEqual(options[0].1, options[1].1)
        for (choice, title) in options {
            let room = RoomFixture()
            defer { room.close() }
            room.bus.passcodeSet = true
            let host = "calendar.example.org"
            room.source["local.html"] = Data("<p>予定</p>".utf8)
            _ = try await room.command(.save, ["name": "calendar", "path": "local.html", "hosts": [host]])
            let question = try XCTUnwrap(room.model.prompt)
            room.model.promptAppeared(question)
            confirmation = nil
            room.bus.authorizeQuestion = { request in
                XCTAssertTrue(request.valid())
                confirmation = request
                return false
            }
            room.model.choose(choice, for: question)
            try await waitForDecision { room.model.prompt == nil }
            let widget = try XCTUnwrap(confirmation)
            XCTAssertEqual(widget.id, question.id)
            XCTAssertEqual(widget.kind, .widget)
            XCTAssertEqual(widget.title, entry)
            XCTAssertEqual(widget.action, title)
            XCTAssertEqual(widget.message, "calendar\n\n" + host)
            XCTAssertFalse(widget.valid())
            XCTAssertEqual(room.model.library.panel("calendar")?.access.denied, [host])
        }
    }

    @MainActor private func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for child in view.subviews {
            if let scroll = scrollView(in: child) { return scroll }
        }
        return nil
    }

    /// Lay out the actual panel, including its own insets. Scroll all the way
    /// to the bottom of the content. Call the production decline handler while
    /// that question is mounted. This does not synthesize a physical touch.
    @MainActor private func withCompactPanel<V: View>(_ panel: V, in bus: RoomBus,
                                                      decline: () throws -> Void) async throws {
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 520)
        let root = panel.environmentObject(bus)
            .environment(\.horizontalSizeClass, .compact)
            .environment(\.dynamicTypeSize, .accessibility5)
        let host = UIHostingController(rootView: root)
        host.safeAreaRegions = []
        // A detached hosting controller can answer sizeThatFits without
        // mounting the UIKit scroll view. Present an actual child of the
        // foreground scene and constrain only that child to the test size.
        try await waitForDecision {
            UIApplication.shared.connectedScenes.contains {
                $0 is UIWindowScene && $0.activationState == .foregroundActive
            }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        window.rootViewController = container
        container.addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        container.view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.widthAnchor.constraint(equalToConstant: bounds.width),
            host.view.heightAnchor.constraint(equalToConstant: bounds.height),
            host.view.centerXAnchor.constraint(equalTo: container.view.centerXAnchor),
            host.view.centerYAnchor.constraint(equalTo: container.view.centerYAnchor)
        ])
        host.didMove(toParent: container)
        window.isHidden = false
        defer {
            window.isHidden = true
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        container.view.layoutIfNeeded()
        XCTAssertTrue(host.view.window === window)
        XCTAssertEqual(host.view.bounds.size, bounds.size)
        let size = host.sizeThatFits(in: bounds.size)
        XCTAssertGreaterThan(size.width, 0)
        XCTAssertGreaterThanOrEqual(size.height, 44)
        XCTAssertLessThanOrEqual(size.width, bounds.width + 1)
        XCTAssertLessThanOrEqual(size.height, bounds.height + 1)
        try await waitForDecision {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            guard let scroll = self.scrollView(in: host.view), scroll.window === window else { return false }
            return scroll.bounds.height > 0 && scroll.contentSize.height > scroll.bounds.height
        }
        let scroll = try XCTUnwrap(scrollView(in: host.view), "The mounted consent panel needs a vertical scroll view")
        XCTAssertTrue(scroll.window === window)
        XCTAssertTrue(scroll.isScrollEnabled && scroll.isUserInteractionEnabled)
        let visible = scroll.convert(scroll.bounds, to: host.view).intersection(bounds)
        XCTAssertGreaterThanOrEqual(visible.width, 200)
        XCTAssertGreaterThanOrEqual(visible.height, 100)
        XCTAssertLessThanOrEqual(scroll.contentSize.width, visible.width + 1)
        let insets = scroll.adjustedContentInset
        let end = scroll.contentSize.height - scroll.bounds.height + insets.bottom
        XCTAssertGreaterThan(end, 0)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: end), animated: false)
        host.view.layoutIfNeeded()
        XCTAssertGreaterThanOrEqual(scroll.bounds.maxY - insets.bottom + 1, scroll.contentSize.height)
        try decline()
    }

    @MainActor func testNarrowPhoneReviewDeclinesLongContactRequestAndSingleDialWithoutSharing() async throws {
        let longName = "試験用の連絡先 · 測試聯絡人 · 测试联系人 · Sample"
        let source = RegistrationFixture()
        source.record?.preferences.reads = PhonePermissions()
        source.addressBook = [.init(identifier: "selection", name: longName,
                                    numbers: [.init(number: "+12025550128", kind: .mobile)])]
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        for operation in [PhoneOperation.contacts(query: longName), .call(to: longName)] {
            let request = Task { @MainActor in try await phone.perform(operation) }
            do {
                let prompt = try await pending(phone)
                XCTAssertTrue(phone.usable)
                XCTAssertEqual(prompt.operation, operation)
                if operation.readScope == nil {
                    XCTAssertEqual(prompt.choices.map(\.name), [longName])
                    XCTAssertEqual(prompt.choices.map(\.destination.number), ["+12025550128"])
                }
                try await withCompactPanel(PhoneOverlay(phone: phone), in: bus) {
                    XCTAssertTrue(bus.phonePromptVisible)
                    XCTAssertEqual(phone.review?.id, prompt.id)
                    XCTAssertFalse(phone.verificationPending)
                    phone.answer(.declined, id: prompt.id)
                    XCTAssertNil(phone.review)
                    XCTAssertFalse(bus.phonePromptVisible)
                }
            } catch {
                // Keep the room alive until the operation and any approval
                // continuation finish, even if mounting the panel failed.
                phone.invalidate()
                request.cancel()
                if case .success(let reply) = await request.result {
                    reply.finish()
                    XCTFail("A cancelled review released a result")
                }
                throw error
            }
            do { _ = try await request.value; XCTFail("Decline permitted the operation") }
            catch let error as RoomFailure { XCTAssertTrue(error.reason.hasPrefix("declined")) }
            XCTAssertTrue(source.handoffs.isEmpty)
            XCTAssertEqual(source.record?.preferences.reads.contacts, .blocked)
        }
    }

    @MainActor func testNarrowWidgetReviewDeclineIsNotPostponementOrPermissionForSiblingHost() async throws {
        let room = RoomFixture()
        defer { room.close() }
        let prefix = String(repeating: "long-label-", count: 5)
        let hosts = [prefix + "a.example.org", prefix + "b.example.org"]
        let name = "calendar_with_a_long_name"
        room.source["local.htm"] = Data("<p>予定</p>".utf8)
        _ = try await room.command(.save, ["name": name, "path": "local.htm", "hosts": hosts])
        let question = try XCTUnwrap(room.model.prompt)
        XCTAssertEqual(question.host, hosts[0])
        room.model.promptAppeared(question)
        let respond = room.bus.beginWidgetAnswer(question.id)
        try await withCompactPanel(WidgetApproval(model: room.model), in: room.bus) {
            XCTAssertEqual(room.bus.spokenPromptID, question.id)
            XCTAssertEqual(room.model.prompt?.id, question.id)
            room.model.choose(.decline, for: question)
            XCTAssertFalse(respond(WidgetVoiceWord.remember.rawValue))
        }
        let current = try XCTUnwrap(room.model.library.panel(name)?.access)
        XCTAssertEqual(current.denied, [hosts[0]])
        XCTAssertEqual(current.pending, [hosts[1]])
        XCTAssertTrue(current.allowed.isEmpty)
        XCTAssertEqual(room.model.prompt?.host, hosts[1])
        let next = try XCTUnwrap(room.model.prompt)
        room.model.later(next)
        XCTAssertNil(room.model.prompt)
        XCTAssertEqual(room.model.library.panel(name)?.access, current)
    }
}
#endif
