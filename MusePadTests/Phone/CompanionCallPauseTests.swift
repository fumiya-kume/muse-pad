import XCTest
#if os(iOS)
import Combine
#endif
@testable import MusePad

final class CompanionCallPauseTests: XCTestCase {
    private let start = ContinuousClock.now

    private func reply(_ scope: UUID, _ active: Bool?) -> NearbyFrame {
        NearbyFrame(accepted: true, pauseScope: scope, callActivity: active)
    }

    func testPhoneNeverSamplesUntilApprovedAndAReplacementCannotInheritApproval() throws {
        let first = UUID(), second = UUID()
        var phone = CompanionCallConsent()
        var reads = 0
        func sample() -> Bool? { reads += 1; return true }
        phone.allow(first)
        XCTAssertNil(phone.activity(sample))
        phone.update(first)
        phone.allow(second)
        XCTAssertNil(phone.activity(sample))
        XCTAssertEqual(reads, 0)
        phone.allow(first)
        XCTAssertEqual(phone.activity(sample), true)
        phone.update(first)
        XCTAssertTrue(phone.approved)
        phone.stop(second)
        XCTAssertTrue(phone.approved)
        phone.stop(first)
        phone.allow(first)
        XCTAssertNil(phone.activity(sample))
        phone.update(second)
        phone.allow(first)
        XCTAssertNil(phone.activity(sample))
        phone.allow(second)
        XCTAssertEqual(phone.activity(sample), true)
        phone.update(nil)
        XCTAssertNil(phone.activity(sample))
        XCTAssertEqual(reads, 2)
    }

    func testLegacyFramesAndRequestDirectionDoNotImplyCallAuthorization() throws {
        let scope = UUID()
        let legacy = try JSONDecoder().decode(NearbyFrame.self, from: Data(#"{"a":true,"b":false}"#.utf8))
        XCTAssertNil(legacy.pauseScope)
        XCTAssertNil(legacy.callActivity)
        XCTAssertTrue(legacy.valid(fromTablet: true))
        XCTAssertTrue(legacy.valid(fromTablet: false))
        XCTAssertFalse(NearbyFrame(accepted: false, pauseScope: scope).valid(fromTablet: true))
        XCTAssertFalse(NearbyFrame(accepted: false, pauseScope: scope).valid(fromTablet: false))
        XCTAssertFalse(NearbyFrame(accepted: true, callActivity: false).valid(fromTablet: false))
        let request = NearbyFrame(accepted: true, pauseScope: scope)
        XCTAssertTrue(request.valid(fromTablet: true))
        XCTAssertNil(request.noteScope)
        let active = reply(scope, true)
        XCTAssertFalse(active.valid(fromTablet: true))
        XCTAssertTrue(active.valid(fromTablet: false))
        let sent = try JSONEncoder().encode(active)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: sent) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["a", "b", "p", "c"])

        var tablet = CompanionCallPause()
        tablet.receive(active, requested: scope, at: start)
        XCTAssertEqual(tablet.status, .off)
        tablet.request()
        let ticket = try XCTUnwrap(tablet.scope)
        tablet.receive(legacy, requested: ticket, at: start)
        XCTAssertEqual(tablet.status, .unsupported)
        XCTAssertNil(tablet.scope)
        XCTAssertFalse(tablet.blocking)
    }

    func testDismissalAndRepeatedActivityDoNotReopenTheCardOrReleaseAudio() throws {
        var tablet = CompanionCallPause()
        tablet.request()
        let scope = try XCTUnwrap(tablet.scope)
        tablet.receive(reply(scope, nil), requested: scope, at: start)
        XCTAssertEqual(tablet.status, .waiting)
        XCTAssertFalse(tablet.blocking)
        tablet.receive(reply(scope, false), requested: scope, at: start)
        XCTAssertEqual(tablet.status, .listening)
        tablet.receive(reply(scope, true), requested: scope, at: start)
        let original = try XCTUnwrap(tablet.card)
        tablet.hide(original)
        tablet.resume(original)
        XCTAssertTrue(tablet.blocking)
        XCTAssertNil(tablet.card)
        tablet.receive(reply(scope, false), requested: scope, at: start)
        XCTAssertEqual(tablet.status, .checking)
        tablet.receive(reply(scope, true), requested: scope, at: start.advanced(by: .seconds(7)))
        XCTAssertEqual(tablet.status, .observed)
        XCTAssertNil(tablet.card)
        let empty = start.advanced(by: .seconds(8))
        tablet.receive(reply(scope, false), requested: scope, at: empty)
        tablet.receive(reply(scope, false), requested: scope, at: empty.advanced(by: .milliseconds(7_999)))
        XCTAssertTrue(tablet.blocking)
        tablet.receive(reply(scope, false), requested: scope, at: empty.advanced(by: .seconds(8)))
        XCTAssertEqual(tablet.status, .listening)
        XCTAssertFalse(tablet.blocking)
        XCTAssertNil(tablet.manual)
        tablet.receive(reply(scope, true), requested: scope, at: empty.advanced(by: .seconds(9)))
        XCTAssertNotNil(tablet.card)
        XCTAssertNotEqual(tablet.card, original)
        tablet.hide(original)
        XCTAssertNotNil(tablet.card)
    }

    func testLossAndRevocationRequireANewLocalDecisionEvenDuringTheQuietWindow() throws {
        for reason in 0...3 {
            var tablet = CompanionCallPause()
            tablet.request()
            let scope = try XCTUnwrap(tablet.scope)
            tablet.receive(reply(scope, true), requested: scope, at: start)
            let previous = try XCTUnwrap(tablet.card)
            tablet.hide(previous)
            if reason != 0 { tablet.receive(reply(scope, false), requested: scope, at: start) }
            switch reason {
            case 0: tablet.withdraw()
            case 1: tablet.receive(reply(scope, nil), requested: scope, at: start)
            case 2: tablet.receive(reply(UUID(), false), requested: scope, at: start)
            default: tablet.receive(NearbyFrame(accepted: true), requested: scope, at: start)
            }
            let hold = try XCTUnwrap(tablet.manual)
            XCTAssertNotEqual(hold, previous)
            XCTAssertEqual(tablet.card, hold)
            XCTAssertNil(tablet.scope)
            tablet.hide(previous)
            tablet.resume(previous)
            tablet.withdraw()
            tablet.request()
            tablet.receive(reply(scope, false), requested: scope, at: start.advanced(by: .seconds(90)))
            XCTAssertEqual(tablet.manual, hold)
            XCTAssertNil(tablet.scope)
            XCTAssertTrue(tablet.blocking)
            tablet.hide(hold)
            XCTAssertTrue(tablet.blocking)
            tablet.resume(hold)
            XCTAssertEqual(tablet.status, .off)
            XCTAssertFalse(tablet.blocking)
            tablet.request()
            let next = try XCTUnwrap(tablet.scope)
            XCTAssertNotEqual(next, scope)
            tablet.receive(reply(scope, true), requested: scope, at: start)
            XCTAssertEqual(tablet.status, .requesting)
            tablet.receive(reply(next, false), requested: next, at: start)
            tablet.withdraw()
            XCTAssertFalse(tablet.blocking)
        }
    }

    func testAQuestionRequiresTheOriginalSettingsAndTheShorterRestDeadline() throws {
        let visit = UUID()
        var tablet = CompanionCallPause()
        let seconds = RoomReviewTimer.minutes(for: 1) * 60
        tablet.request(settings: visit, at: start, limit: .seconds(seconds))
        let first = try XCTUnwrap(tablet.question)
        XCTAssertTrue(first.current(in: visit, at: start))
        XCTAssertFalse(first.current(in: nil, at: start))
        XCTAssertFalse(first.current(in: UUID(), at: start))
        XCTAssertEqual(first.deadline, start.advanced(by: .seconds(60)))
        XCTAssertFalse(first.current(in: visit, at: first.deadline))
        tablet.receive(reply(first.id, true), requested: first.id, at: first.deadline)
        XCTAssertNil(tablet.scope)
        XCTAssertFalse(tablet.blocking)

        let nextVisit = UUID()
        tablet.request(settings: nextVisit, at: first.deadline)
        let second = try XCTUnwrap(tablet.question)
        XCTAssertNotEqual(second.id, first.id)
        tablet.cancelQuestion(first.id)
        tablet.receive(reply(first.id, true), requested: first.id, at: first.deadline)
        XCTAssertEqual(tablet.question, second)
        XCTAssertFalse(tablet.blocking)
        tablet.cancelQuestion(second.id)
        tablet.receive(reply(second.id, true), requested: second.id, at: first.deadline)
        XCTAssertNil(tablet.question)
        XCTAssertNil(tablet.scope)
        XCTAssertFalse(tablet.blocking)
    }

    func testClosingAnUnansweredCountRequestCannotUndoAPauseOrLeakALateCount() throws {
        var tablet = CompanionCallPause()
        let visit = UUID()
        tablet.request(settings: visit, at: start)
        let audio = try XCTUnwrap(tablet.scope)
        tablet.receive(reply(audio, false), requested: audio, at: start)
        XCTAssertNil(tablet.question)
        tablet.requestCounts(settings: visit, at: start, limit: .seconds(60))
        let request = try XCTUnwrap(tablet.question)
        XCTAssertEqual(request.deadline, start.advanced(by: .seconds(60)))
        var incoming = reply(audio, true)
        incoming.callCounts = .waiting
        tablet.receive(incoming, requested: audio, requestedCounts: request.id, at: start)
        let pause = try XCTUnwrap(tablet.pause)
        tablet.cancelQuestion(request.id)
        XCTAssertNil(tablet.question)
        XCTAssertNil(tablet.countScope)
        XCTAssertEqual(tablet.scope, audio)
        XCTAssertEqual(tablet.pause, pause)

        var counts = CompanionCallCounts()
        counts.observe(outgoing: false, connected: false, held: false, ended: false)
        incoming.callCounts = counts
        tablet.receive(incoming, requested: audio, requestedCounts: request.id, at: start)
        XCTAssertNil(tablet.currentCounts(at: start))
        XCTAssertEqual(tablet.pause, pause)
        tablet.withdraw()
        let hold = try XCTUnwrap(tablet.manual)
        tablet.receive(reply(audio, false), requested: audio, requestedCounts: request.id, at: request.deadline)
        XCTAssertEqual(tablet.manual, hold)
    }

    func testClosingSettingsAfterBothApprovalsDoesNotRevokeEitherOne() throws {
        var tablet = CompanionCallPause()
        let visit = UUID()
        tablet.request(settings: visit, at: start)
        let audio = try XCTUnwrap(tablet.scope)
        tablet.receive(reply(audio, false), requested: audio, at: start)
        tablet.requestCounts(settings: visit, at: start, limit: .seconds(60))
        let request = try XCTUnwrap(tablet.question)
        var idle = reply(audio, false)
        idle.callCounts = CompanionCallCounts()
        tablet.receive(idle, requested: audio, requestedCounts: request.id, at: start)
        XCTAssertNil(tablet.question)
        tablet.cancelQuestion(audio)
        tablet.cancelQuestion(request.id)
        for second in 1...901 {
            tablet.receive(idle, requested: audio, requestedCounts: request.id, at: start.advanced(by: .seconds(second)))
        }
        XCTAssertEqual(tablet.scope, audio)
        XCTAssertEqual(tablet.countScope, request.id)
        XCTAssertEqual(tablet.countStatus, .sharing)
        XCTAssertEqual(tablet.status, .listening)
    }

    func testBothDevicesAndTheMaximumWaitAreExplainedInEveryLanguage() {
        for language in CabinLanguage.allCases {
            let text = CompanionCallQuestion.guidance(in: language)
            XCTAssertTrue(text.contains("iPad"))
            XCTAssertTrue(text.contains("iPhone"))
            XCTAssertTrue(text.contains("15"))
            XCTAssertTrue(text.contains(language.select("Phone settings", "「スマートフォン」設定", "“手机”设置", "「手機」設定")))
            XCTAssertTrue(text.contains(language.select("Rest after", "自動休止", "自动休息", "自動休息")))
        }
    }

    func testActivityApprovalExplainsCallChecksAndHowToRetryInEveryLanguage() {
        XCTAssertNil(CompanionPauseAccess.checkingCalls.session)
        XCTAssertNil(CompanionPauseAccess.settingsUnavailable.session)
        for language in CabinLanguage.allCases {
            let waiting = CompanionPauseAccess.checkingCalls.explanation(in: language) ?? ""
            let reopen = CompanionPauseAccess.settingsUnavailable.explanation(in: language) ?? ""
            XCTAssertTrue(waiting.contains("iPad"))
            XCTAssertTrue(waiting.contains(language.select("all calls have ended", "すべての通話が終わり", "所有通话结束", "所有通話結束")))
            XCTAssertTrue(waiting.contains(language.select("check is complete", "確認が完了", "检查完成", "檢查完成")))
            XCTAssertTrue(reopen.contains(language.select("Phone settings", "「スマートフォン」設定", "“手机”设置", "「手機」設定")))
            XCTAssertNil(CompanionPauseAccess.ready(UUID()).explanation(in: language))
        }
    }

    func testInitialPairingAndReconnectionExplainDifferentIdentityChecks() {
        let first = PhoneConnectionGuide(registered: false)
        let saved = PhoneConnectionGuide(registered: true)
        for language in CabinLanguage.allCases {
            let compare = language.select("Compare all five", "5組のコードをすべて照合", "核对全部五组代码", "比對兩部裝置上的全部五組代碼")
            let stored = language.select("saved pairing", "保存した登録情報", "已保存的配对信息", "已儲存的配對資訊")
            let firstOnly = language.select("only during initial pairing", "初回登録時だけ", "仅首次配对时", "只有首次配對時")
            XCTAssertTrue(first.setup(in: language).contains(compare))
            XCTAssertFalse(first.setup(in: language).contains(stored))
            XCTAssertTrue(saved.setup(in: language).contains(stored))
            XCTAssertTrue(saved.setup(in: language).contains(firstOnly))
            XCTAssertFalse(saved.setup(in: language).contains(compare))
        }
    }

    func testRequiredPhoneAdviceWaitsForManualReleaseEvenAfterTheCardIsHidden() throws {
        let saved = PhoneConnectionGuide(registered: true)
        let removed = PhoneConnectionGuide(registered: false)
        var pause = CompanionCallPause()
        pause.request()
        let scope = try XCTUnwrap(pause.scope)
        pause.receive(reply(scope, true), requested: scope, at: start)
        pause.receive(reply(scope, false), requested: scope, at: start.advanced(by: .seconds(1)))
        XCTAssertEqual(pause.status, .checking)
        pause.withdraw()
        let hold = try XCTUnwrap(pause.manual)
        pause.hide(hold)
        pause.receive(reply(scope, false), requested: scope, at: start.advanced(by: .seconds(20)))
        XCTAssertNil(pause.card)
        XCTAssertNil(saved.restriction(required: false, verified: false, pause: pause, callInProgress: true))
        XCTAssertNil(saved.restriction(required: true, verified: true, pause: pause, callInProgress: true))
        for language in CabinLanguage.allCases {
            let calls = language.select("all calls have ended", "すべての通話が終わ", "所有通话", "所有通話")
            let manual = language.select("Manually release", "手動で解除", "手动解除", "手動解除")
            let reconnect = language.select("reconnect your iPhone", "再接続", "重新连接 iPhone", "重新連接 iPhone")
            let register = language.select("pair an iPhone", "iPhoneを登録", "配对 iPhone", "配對 iPhone")
            let message = try XCTUnwrap(saved.restriction(required: true, verified: false, pause: pause,
                                                           callInProgress: true, in: language))
            let check = try XCTUnwrap(message.range(of: calls))
            let release = try XCTUnwrap(message.range(of: manual))
            let restore = try XCTUnwrap(message.range(of: reconnect))
            XCTAssertLessThanOrEqual(check.upperBound, release.lowerBound)
            XCTAssertLessThanOrEqual(release.upperBound, restore.lowerBound)
            let unpaired = try XCTUnwrap(removed.restriction(required: true, verified: false, pause: pause,
                                                              callInProgress: true, in: language))
            XCTAssertTrue(unpaired.contains(manual))
            XCTAssertTrue(unpaired.contains(register))
            XCTAssertFalse(unpaired.contains(reconnect))

            var released = pause
            released.resume(hold)
            let local = try XCTUnwrap(saved.restriction(required: true, verified: false, pause: released,
                                                        callInProgress: true, in: language))
            XCTAssertTrue(local.contains(calls))
            XCTAssertFalse(local.contains(manual))
            let idle = try XCTUnwrap(saved.restriction(required: true, verified: false, pause: released,
                                                       callInProgress: false, in: language))
            XCTAssertTrue(idle.contains(reconnect))
            XCTAssertFalse(idle.contains(calls))
            XCTAssertFalse(idle.contains(manual))
        }
        XCTAssertEqual(pause.manual, hold)
        XCTAssertTrue(pause.blocking)
    }

    func testFullRecoveryNoteAndActivityFitTogetherWithoutLosingTheirSeparatePermissions() throws {
        let pauseID = UUID(), noteID = UUID()
        let date = Date(timeIntervalSinceReferenceDate: 800_000)
        var note = NearbyNote(id: UUID(), text: "x", source: "test.sender", recovery: noteID, created: date)
        let room = 350 - (try JSONEncoder().encode(note).count) + 1
        XCTAssertGreaterThan(room, 0)
        note.text = String(repeating: "x", count: room)
        XCTAssertTrue(note.valid)
        let frame = NearbyFrame(accepted: true, note: note, pauseScope: pauseID, callActivity: true)
        XCTAssertTrue(frame.valid(fromTablet: false))
        XCTAssertEqual(NoteReceipt.review(note, requested: noteID, current: noteID) { $0 == note }, .confirmed(note.id))
        XCTAssertEqual(NoteReceipt.review(note, requested: noteID, current: pauseID) { _ in true }, .unauthorized)
        let normal = NearbyWire.interval
        XCTAssertEqual(CompanionCallPause.interval(for: frame, requested: pauseID, current: pauseID,
                                                    noteDelay: normal), .milliseconds(500))
        XCTAssertEqual(CompanionCallPause.interval(for: frame, requested: pauseID, current: nil,
                                                    noteDelay: normal), normal)
        XCTAssertEqual(CompanionCallPause.interval(for: frame, requested: noteID, current: noteID,
                                                    noteDelay: normal), normal)
        XCTAssertEqual(CompanionCallPause.interval(for: frame, requested: pauseID, current: pauseID,
                                                    noteDelay: .milliseconds(100)), .milliseconds(100))
        XCTAssertEqual(CompanionCallPause.interval(for: reply(pauseID, nil), requested: pauseID, current: pauseID,
                                                    noteDelay: normal), normal)
        #if canImport(CryptoKit)
        let first = NearbyHandshake(role: .tablet, saved: nil)
        let second = NearbyHandshake(role: .phone, saved: nil)
        var tablet = try first.accept(second.hello)
        var phone = try second.accept(first.hello)
        let poll = NearbyFrame(accepted: true, acceptsNotes: true, receipt: UUID(),
                               noteScope: noteID, pauseScope: pauseID)
        let request = try tablet.seal(poll)
        XCTAssertEqual(try phone.open(request), poll)
        let bytes = try phone.seal(frame)
        XCTAssertLessThanOrEqual(bytes.count, NearbyWire.maximum)
        XCTAssertEqual(try tablet.open(bytes), frame)
        #endif
    }

    #if os(iOS)
    @MainActor func testDisconnectionNoticeAgreesWithPhoneSettingsAndOnlyAppearsForRequiredAccess() throws {
        for required in [false, true] {
            let source = RegistrationFixture()
            source.record?.preferences.requiresPhone = required
            let (bus, phone) = source.make()
            var notices = [String]()
            bus.notify = { notices.append($0) }
            XCTAssertTrue(phone.connectionGuide.registered)
            phone.radio.stopped()
            if required {
                let message = try XCTUnwrap(phone.requiredPhoneMessage)
                XCTAssertEqual(notices, [message])
            } else {
                XCTAssertNil(phone.requiredPhoneMessage)
                XCTAssertTrue(notices.isEmpty)
            }
            XCTAssertEqual(phone.archive.preferences.requiresPhone, required)
            XCTAssertFalse(bus.trustedDevicePresent)
            XCTAssertFalse(phone.radio.running)
        }
    }

    @MainActor func testActivityButtonWaitsForTheLastCallCheckEvenWithoutACardAndRequiresTheSameVisit() throws {
        let source = RegistrationFixture()
        let (room, phone) = source.makePhoneRoom()
        let bus = room.bus
        let visible = bus.conditions
        let call = PhoneObservation(id: UUID(), outgoing: false, connected: true, held: false, ended: false)
        source.current = [call]
        let observe = try XCTUnwrap(source.changed)
        observe(call)
        phone.dismissCall(call.id)
        var away = visible
        away.foreground = false
        bus.update(away)
        source.current = []
        bus.update(visible)
        room.overlay = .settings
        var sheet = visible
        sheet.modal = true
        bus.update(sheet)
        phone.enterSettings(in: room)
        let visit = try XCTUnwrap(phone.dialSettingsSession)
        XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
        XCTAssertTrue(phone.canReduceAccess)
        XCTAssertEqual(phone.companionPauseAccess, .checkingCalls)
        // Removing the old return card cannot end the separate audio check.
        phone.disconnect()
        XCTAssertTrue(phone.awaitingCallCheck)
        XCTAssertFalse(phone.calls.hasPendingReturns)
        XCTAssertEqual(phone.companionPauseAccess, .checkingCalls)
        XCTAssertNil(phone.companionPauseAccess.session)

        var updates = 0
        let observation = phone.objectWillChange.sink { _ in updates += 1 }
        phone.reconcileObservedCalls(at: ContinuousClock.now.advanced(by: .seconds(9)))
        observation.cancel()
        XCTAssertGreaterThan(updates, 0)
        XCTAssertFalse(phone.awaitingCallCheck)
        XCTAssertEqual(phone.companionPauseAccess, .ready(visit))
        // The current OS snapshot can change before its callback arrives.
        source.current = [call]
        XCTAssertEqual(phone.companionPauseAccess, .checkingCalls)
        source.current = []
        room.overlay = nil
        room.overlay = .settings
        XCTAssertEqual(phone.companionPauseAccess, .settingsUnavailable)
        phone.enterSettings(in: room)
        XCTAssertNotEqual(room.accessSession, visit)
        XCTAssertEqual(phone.companionPauseAccess, .ready(room.accessSession))
        XCTAssertNil(phone.companionPause.scope)
        XCTAssertNil(phone.radio.pauseRequest())
        phone.leaveSettings()
    }

    @MainActor func testSavedTrustAndNotePermissionCannotEnableObservationWithoutLiveApproval() {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        phone.enterSettings()
        XCTAssertTrue(phone.archive.preferences.receivesNotes)
        XCTAssertNotNil(phone.archive.trust)
        let old = phone.archive.history
        let request = UUID()
        phone.requestCompanionPause(connection: request)
        XCTAssertNil(phone.radio.pauseRequest())
        phone.radio.pauseReply(reply(request, true), request)
        XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
        XCTAssertEqual(phone.archive.history, old)
        XCTAssertEqual(phone.companionPause.status, .off)
        phone.leaveSettings()
    }

    @MainActor func testAggregatePriorityPersistsAfterOneObservationEnds() throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        let archive = phone.archive
        var stops = 0
        bus.enforcePhonePriority = { stops += 1 }
        var pause = CompanionCallPause()
        pause.request()
        let scope = try XCTUnwrap(pause.scope)
        func publish(local: Bool) {
            PhonePriority.apply(archive, liveProof: true, busy: local || pause.blocking, to: bus)
        }
        pause.receive(reply(scope, true), requested: scope, at: start)
        publish(local: false)
        publish(local: true)
        pause.withdraw()
        publish(local: false)
        XCTAssertTrue(bus.phoneBusy)
        XCTAssertEqual(stops, 1)
        pause.resume(try XCTUnwrap(pause.manual))
        publish(local: true)
        XCTAssertTrue(bus.phoneBusy)
        publish(local: false)
        XCTAssertFalse(bus.phoneBusy)
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(archive.history, phone.archive.history)
    }
    #endif
}
