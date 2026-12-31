import XCTest
#if os(iOS)
import CoreBluetooth
#endif
@testable import MusePad

final class NearbyTests: XCTestCase {
    func testThePhoneSearchExpiresAtEitherOriginalDeadline() {
        let now = ContinuousClock.now
        let date = Date(timeIntervalSinceReferenceDate: 1_000)
        for automatic in [true, false] {
            let window = PhoneSearchWindow(automatic: automatic, at: now, date: date)
            let seconds = automatic ? 15 : 120
            XCTAssertEqual(window.displayDeadline, date.addingTimeInterval(Double(seconds)))
            XCTAssertEqual(window.deadline, now.advanced(by: .seconds(seconds)))
            XCTAssertFalse(window.expired(at: now.advanced(by: .seconds(seconds - 1)),
                                          date: window.displayDeadline.addingTimeInterval(-1)))
            XCTAssertTrue(window.expired(at: window.deadline, date: date.addingTimeInterval(-600)))
            XCTAssertTrue(window.expired(at: now, date: window.displayDeadline))
        }
    }

    func testStopTitleNamesEveryChangeForTheCurrentConnectionAndSetting() {
        for language in CabinLanguage.allCases {
            let off = language.select("turn off automatic reconnection", "自動再接続をオフ", "关闭自动重新连接", "關閉自動重新連線")
            for live in [false, true] {
                let action = live ? language.select("Disconnect", "切断", "断开连接", "中斷連線")
                                  : language.select("Stop verification", "確認を中止", "停止验证", "停止驗證")
                let plain = PhoneConnectionGuide.stopTitle(live: live, autoConnect: false, in: language)
                let both = PhoneConnectionGuide.stopTitle(live: live, autoConnect: true, in: language)
                XCTAssertEqual(plain, action)
                XCTAssertTrue(both.hasPrefix(action))
                XCTAssertTrue(both.contains(off))
            }
        }
    }

    #if os(iOS)
    @MainActor func testWithdrawingAnAutomaticAttemptReleasesTheTargetWithoutReportingLossOrExpiry() {
        let radio = PhoneRadio()
        let target = PhoneTrust(identity: .init(key: Data(count: 32)), routingHint: UUID(), lastProof: .now)
        let automatic = PhoneSearchWindow(automatic: true, at: .now)
        let manual = PhoneSearchWindow(automatic: false, at: .now)
        var losses = 0
        radio.stopped = { losses += 1 }
        radio.searchExpired = { _ in XCTFail("Disabling retries is not an expired search") }

        // Reserve the same pending state as start(), without a Bluetooth manager.
        XCTAssertFalse(radio.reserveSearch(automatic, saved: nil))
        XCTAssertTrue(radio.reserveSearch(automatic, saved: target))
        XCTAssertTrue(radio.running && radio.accepted && !radio.live)
        XCTAssertTrue(radio.reservedForPhone(target.routingHint))
        XCTAssertEqual(radio.deadline, automatic.displayDeadline)
        XCTAssertFalse(radio.reserveSearch(manual, saved: target))
        radio.cancelAutomaticSearch()
        XCTAssertFalse(radio.running || radio.accepted || radio.live || radio.verified)
        XCTAssertNil(radio.search)
        XCTAssertNil(radio.deadline)
        XCTAssertFalse(radio.reservedForPhone(target.routingHint))
        XCTAssertEqual(losses, 0)

        XCTAssertTrue(radio.reserveSearch(manual, saved: target))
        radio.cancelAutomaticSearch()
        XCTAssertTrue(radio.running && radio.accepted)
        XCTAssertEqual(radio.search?.deadline, manual.deadline)
        XCTAssertEqual(radio.deadline, manual.displayDeadline)
        XCTAssertEqual(losses, 0)
        radio.stop()
        XCTAssertEqual(losses, 1)
    }

    @MainActor func testBluetoothRefusalDoesNotStartDiscoveryAndOnlyDenialOffersSettings() {
        let radio = PhoneRadio()
        var stops = 0
        radio.stopped = { stops += 1 }
        let outcomes: [(CBManagerAuthorization, NearbyBluetoothIssue)] = [
            (.denied, .denied), (.restricted, .restricted), (.notDetermined, .undecided),
            (.allowedAlways, .unavailable)
        ]
        for (authorization, issue) in outcomes {
            radio.reportBluetoothRefusal(authorization)
            XCTAssertEqual(radio.status, issue.explanation(on: .iPad))
            XCTAssertEqual(radio.needsSettings, authorization == .denied)
            XCTAssertFalse(radio.running)
            XCTAssertFalse(radio.live)
            XCTAssertNil(radio.deadline)
        }
        radio.reportBluetoothRefusal(.denied)
        radio.reportBluetoothExpiry()
        XCTAssertFalse(radio.needsSettings)
        XCTAssertEqual(radio.status, NearbyBluetoothIssue.expired)
        XCTAssertFalse(radio.running)
        radio.reportBluetoothRefusal(.denied)
        radio.stop()
        XCTAssertFalse(radio.needsSettings)
        XCTAssertNotEqual(radio.status, NearbyBluetoothIssue.denied.explanation(on: .iPad))
        XCTAssertEqual(stops, 0)
    }

    func testManualDiscoveryMayAskOnlyWhileUndecidedAndGuidanceSeparatesRadioPower() {
        for manual in [true, false] {
            XCTAssertNil(NearbyBluetoothIssue.beforeUse(.allowedAlways, mayRequest: manual))
            XCTAssertEqual(NearbyBluetoothIssue.beforeUse(.denied, mayRequest: manual), .denied)
            XCTAssertEqual(NearbyBluetoothIssue.beforeUse(.restricted, mayRequest: manual), .restricted)
            XCTAssertEqual(NearbyBluetoothIssue.beforeUse(.notDetermined, mayRequest: manual), manual ? nil : .undecided)
        }
        let issues: [NearbyBluetoothIssue] = [.denied, .restricted, .undecided, .off, .unavailable]
        for language in CabinLanguage.allCases {
            let settings = language.select("Settings", "設定", "设置", "設定")
            let restriction = language.select("restricted", "制限", "限制", "限制")
            let descriptions = issues.map { $0.explanation(on: .iPad, in: language) }
            XCTAssertEqual(Set(descriptions).count, issues.count)
            for (issue, text) in zip(issues, descriptions) {
                XCTAssertEqual(text.contains(settings), issue == .denied)
                XCTAssertEqual(text.contains(restriction), issue == .restricted)
                XCTAssertTrue(text.contains(language.select("Bluetooth", "Bluetooth", "蓝牙", "藍牙")))
                XCTAssertFalse(text.contains("iPhone"))
            }
        }
    }
    #endif

    func testSmallMTUAndOrder() throws {
        let data = Data(repeating: 0x8D, count: 512)
        let parts = try NearbyWire.split(data, writeLimit: 20)
        XCTAssertEqual(parts.count, 29)
        XCTAssertTrue(parts.allSatisfy { $0.count <= 20 })
        var decoder = NearbyWire.Inbox()
        XCTAssertThrowsError(try decoder.receive(parts[1]))
        for part in parts.dropLast() { XCTAssertNil(try decoder.receive(part)) }
        XCTAssertEqual(try decoder.receive(parts.last!), data)
        XCTAssertThrowsError(try NearbyWire.split(Data(repeating: 1, count: 513), writeLimit: 20))
        XCTAssertThrowsError(try decoder.receive(Data([0, 30, 0])))
        XCTAssertThrowsError(try decoder.receive(Data()))
    }

    func testNoStalePresence() throws {
        let start = ContinuousClock.now
        var lease = NearbyLease()
        XCTAssertFalse(lease.present(at: start))
        XCTAssertThrowsError(try lease.prove(sent: start, received: start.advanced(by: .seconds(5))))
        try lease.prove(sent: start, received: start)
        XCTAssertTrue(lease.present(at: start.advanced(by: .seconds(6))))
        XCTAssertFalse(lease.present(at: start.advanced(by: .seconds(7))))
        let later = start.advanced(by: .seconds(10))
        XCTAssertThrowsError(try lease.prove(sent: later, received: later))
        lease.revoke()
        XCTAssertFalse(lease.present(at: start))
    }

    func testCurrentPhoneStateRetiresProofBeforeBluetoothCallbacks() throws {
        enum Loss: CaseIterable { case inactive, authorization, power, connection, replyDeadline }
        let start = ContinuousClock.now
        let sent = start.advanced(by: .milliseconds(500))
        let before = sent.advanced(by: .milliseconds(4999))
        let deadline = sent.advanced(by: NearbyWire.responseLimit)
        for loss in Loss.allCases {
            var lease = NearbyLease()
            try lease.prove(sent: start, received: start)
            XCTAssertTrue(lease.verifyPhone(active: true, authorized: true, powered: true, connected: true,
                                            awaitingReplySince: sent, at: before))
            XCTAssertTrue(lease.present(at: deadline))
            let valid = lease.verifyPhone(active: loss != .inactive, authorized: loss != .authorization,
                                          powered: loss != .power, connected: loss != .connection,
                                          awaitingReplySince: sent, at: loss == .replyDeadline ? deadline : before)
            XCTAssertFalse(valid, String(describing: loss))
            XCTAssertNil(lease.confirmed)
            // Restoring the radio cannot bring the previous proof back.
            XCTAssertFalse(lease.verifyPhone(active: true, authorized: true, powered: true, connected: true,
                                             awaitingReplySince: nil, at: deadline))
        }
    }

    func testCurrentProofDoesNotRequireASignalMeasurement() throws {
        let start = ContinuousClock.now
        var lease = NearbyLease()
        try lease.prove(sent: start, received: start)
        var preferences = PhonePreferences()
        preferences.requiresPhone = true
        preferences.allowOwnerAccess = true
        XCTAssertEqual(PhoneRange.measure([], previous: nil), .unknown)
        let live = lease.verifyPhone(active: true, authorized: true, powered: true, connected: true,
                                     awaitingReplySince: nil, at: start.advanced(by: .seconds(6)))
        let admitted = PhoneAdmission(preferences: preferences, pinned: true, liveProof: live, passcode: true)
        XCTAssertTrue(admitted.conversationAllowed && admitted.ownerVerified)
        XCTAssertFalse(lease.verifyPhone(active: true, authorized: true, powered: true, connected: true,
                                         awaitingReplySince: nil, at: start.advanced(by: NearbyWire.lease)))
        preferences.requiresPhone = false
        let independent = PhoneAdmission(preferences: preferences, pinned: true, liveProof: false, passcode: true)
        XCTAssertTrue(independent.conversationAllowed)
        XCTAssertFalse(independent.ownerVerified)
    }

    func testOnlyAnUninterruptedEmptyAutomaticSearchExpiresWithoutALostPhone() {
        enum State: CaseIterable { case empty, candidate, live, inactive, locked, denied, poweredOff, notScanning }
        let start = ContinuousClock.now
        let automatic = PhoneSearchWindow(automatic: true, at: start)
        let manual = PhoneSearchWindow(automatic: false, at: start)
        XCTAssertEqual(automatic.deadline, start.advanced(by: .seconds(15)))
        XCTAssertEqual(manual.deadline, start.advanced(by: .seconds(120)))

        func missed(_ window: PhoneSearchWindow, at now: ContinuousClock.Instant, _ state: State) -> Bool {
            window.expiredWithoutPeer(at: now, candidate: state == .candidate, live: state == .live,
                                      active: state != .inactive, unlocked: state != .locked, authorized: state != .denied,
                                      powered: state != .poweredOff, scanning: state != .notScanning)
        }
        XCTAssertFalse(missed(automatic, at: start.advanced(by: .milliseconds(14_999)), .empty))
        XCTAssertTrue(missed(automatic, at: automatic.deadline, .empty))
        let late = manual.deadline.advanced(by: .seconds(1))
        for state in State.allCases {
            XCTAssertFalse(missed(manual, at: late, state), String(describing: state))
            XCTAssertEqual(missed(automatic, at: late, state), state == .empty, String(describing: state))
        }
        var interrupted = automatic
        interrupted.interrupt()
        XCTAssertFalse(missed(interrupted, at: automatic.deadline, .empty))
    }

    #if os(iOS)
    @MainActor func testOptionalPhoneSearchPreservesOnlyTheSamePasscodeUnlockedVisit() throws {
        enum Change: CaseIterable { case none, relocked, phoneOnly, newVisit, wrongTarget }
        for change in Change.allCases {
            let source = RegistrationFixture()
            source.record?.preferences.allowOwnerAccess = true
            let room = RoomController(installFeatures: { _, _ in })
            let bus = room.bus
            room.foreground = true
            bus.link.owner = source.record?.owner
            bus.link.status = .ready
            bus.link.vaultAccess = .ready
            bus.passcodeSet = true
            let phone = source.installPhone(in: bus)
            bus.update(room.currentConditions())
            room.expectedOverlay = .settings
            room.overlay = .unlock
            XCTAssertTrue(room.acceptUnlock(try XCTUnwrap(room.unlockTarget)))
            bus.update(room.currentConditions())
            phone.enterSettings(in: room)
            defer { phone.leaveSettings(); room.overlay = nil }
            XCTAssertTrue(phone.archive.preferences.allowOwnerAccess)
            XCTAssertTrue(bus.chatAllowed && room.unlocked && !bus.trustedDevicePresent)
            XCTAssertEqual(phone.dialSettingsSession, room.accessSession)
            let original = try XCTUnwrap(phone.archive.trust)
            var target = original
            phone.choose(.once)
            let picker = try XCTUnwrap(phone.choosing)
            switch change {
            case .none: break
            case .relocked: room.unlocked = false
            case .phoneOnly:
                room.unlocked = false
                bus.trustedDevicePresent = true
                XCTAssertTrue(room.settingsAllowed)
            case .newVisit:
                room.overlay = nil
                room.overlay = .unlock
                XCTAssertTrue(room.acceptUnlock(try XCTUnwrap(room.unlockTarget)))
            case .wrongTarget:
                target = PhoneTrust(identity: original.identity, routingHint: UUID(), lastProof: original.lastProof)
            }
            phone.radio.searchExpired(target)
            if change == .none {
                XCTAssertEqual(phone.choosing?.id, picker.id)
                XCTAssertTrue(room.settingsAllowed)
                phone.radio.stopped()
            }
            XCTAssertNil(phone.choosing, String(describing: change))
            XCTAssertFalse(bus.trustedDevicePresent)
            XCTAssertEqual(phone.archive.trust, original)
            XCTAssertTrue(source.handoffs.isEmpty)
        }
    }
    #endif

    func testHelperNotesAreBoundedAndDirectional() {
        let note = NearbyNote(id: UUID(), text: "お知らせ", source: "test.source")
        XCTAssertTrue(note.valid)
        XCTAssertFalse(NearbyNote(id: UUID(), text: String(repeating: "文", count: 200), source: "test").valid)
        XCTAssertFalse(NearbyNote(id: UUID(), text: "bad\u{202E}", source: "test").valid)
        XCTAssertFalse(NearbyFrame(accepted: false, note: note).valid(fromTablet: false))
        XCTAssertFalse(NearbyFrame(accepted: true, note: note).valid(fromTablet: true))
        XCTAssertFalse(NearbyFrame(accepted: true, receipt: UUID()).valid(fromTablet: false))
        XCTAssertTrue(NearbyFrame(accepted: true, note: note).valid(fromTablet: false))
    }

    #if canImport(CryptoKit)
    func testAgreementMutualProofAndNewSession() throws {
        let client = NearbyHandshake(role: .tablet, saved: nil)
        let helper = NearbyHandshake(role: .phone, saved: nil)
        var tablet = try client.accept(helper.hello)
        var phone = try helper.accept(client.hello)
        XCTAssertEqual(tablet.comparison, phone.comparison)
        XCTAssertEqual(tablet.identity, phone.identity)
        XCTAssertThrowsError(try client.accept(client.hello))
        let poll = try tablet.seal(NearbyFrame(accepted: true))
        XCTAssertThrowsError(try tablet.open(poll))
        XCTAssertThrowsError(try tablet.seal(NearbyFrame(accepted: true)))
        XCTAssertTrue(try phone.open(poll).accepted)
        let reply = try phone.seal(NearbyFrame(accepted: true))
        var tampered = reply
        tampered[tampered.startIndex] ^= 1
        XCTAssertThrowsError(try tablet.open(tampered))
        XCTAssertTrue(try tablet.open(reply).accepted)
        _ = try tablet.seal(NearbyFrame(accepted: true))
        XCTAssertThrowsError(try tablet.open(reply))
        let reconnect = NearbyHandshake(role: .tablet, saved: tablet.identity)
        let returning = NearbyHandshake(role: .phone, saved: phone.identity)
        var next = try returning.accept(reconnect.hello)
        var live = try reconnect.accept(returning.hello)
        XCTAssertNotEqual(live.comparison, tablet.comparison)
        XCTAssertEqual(live.identity.label, tablet.identity.label)
        XCTAssertThrowsError(try next.open(poll))
        let request = try live.seal(NearbyFrame(accepted: true, acceptsNotes: true))
        XCTAssertTrue(try next.open(request).acceptsNotes)
        let note = NearbyNote(id: UUID(), text: "一言", source: "test.source")
        let packet = try next.seal(NearbyFrame(accepted: true, note: note))
        XCTAssertEqual(try live.open(packet).note, note)
    }

    func testImposterCannotProveSameIdentity() throws {
        let client = NearbyHandshake(role: .tablet, saved: nil)
        let real = NearbyHandshake(role: .phone, saved: nil)
        let different = NearbyHandshake(role: .phone, saved: nil)
        let known = try client.accept(real.hello)
        let stranger = try client.accept(different.hello)
        XCTAssertNotEqual(known.comparison, stranger.comparison)
        let attempt = NearbyHandshake(role: .tablet, saved: known.identity)
        let unknown = NearbyHandshake(role: .phone, saved: stranger.identity)
        var tablet = try attempt.accept(unknown.hello)
        var other = try unknown.accept(attempt.hello)
        let message = try tablet.seal(NearbyFrame(accepted: true))
        XCTAssertThrowsError(try other.open(message))
    }
    #endif
}

#if os(iOS)
extension NearbyTests {
    func testBluetoothReturnOnlyConsumesTheFirstResultForTheOriginalSettingsVisit() {
        let now = ContinuousClock.now
        let visit = UUID()
        let window = PhoneSearchWindow(automatic: false, at: now)
        var pending = PhoneBluetoothReturn()
        var reads = 0
        func answer(_ result: CBManagerAuthorization) -> CBManagerAuthorization {
            reads += 1
            return result
        }

        let results: [CBManagerAuthorization] = [.denied, .restricted, .notDetermined]
        for result in results {
            pending.begin(.notDetermined, visit: visit, window: window)
            guard case .refusal(let reported)? = pending.consume(visit: visit, at: now, authorization: answer(result)) else {
                XCTFail("A refusal must not continue the search.")
                continue
            }
            XCTAssertEqual(reported, result)
            XCTAssertNil(pending.consume(visit: visit, at: now, authorization: answer(.allowedAlways)))
        }
        XCTAssertEqual(reads, results.count)

        for current in [nil, UUID()] as [UUID?] {
            pending.begin(.notDetermined, visit: visit, window: window)
            XCTAssertNil(pending.consume(visit: current, at: now, authorization: answer(.allowedAlways)))
            XCTAssertNil(pending.consume(visit: visit, at: now, authorization: answer(.allowedAlways)))
        }
        pending.begin(.notDetermined, visit: visit, window: window)
        pending.cancel()
        XCTAssertNil(pending.consume(visit: visit, at: now, authorization: answer(.allowedAlways)))
        for result in [CBManagerAuthorization.denied, .restricted, .allowedAlways] {
            pending.begin(result, visit: visit, window: window)
            XCTAssertNil(pending.consume(visit: visit, at: now, authorization: answer(.allowedAlways)))
        }
        pending.begin(.notDetermined, visit: visit, window: nil)
        XCTAssertNil(pending.consume(visit: visit, at: now, authorization: answer(.allowedAlways)))
        pending.begin(.notDetermined, visit: visit, window: PhoneSearchWindow(automatic: true, at: now))
        XCTAssertNil(pending.consume(visit: visit, at: now, authorization: answer(.allowedAlways)))
        XCTAssertEqual(reads, results.count)
    }

    @MainActor func testExpiredFirstPairingLeavesManualDiscoveryAvailableWithoutStartingIt() throws {
        let source = RegistrationFixture()
        source.record = PhoneArchive(owner: "owner")
        let (room, phone) = source.makePhoneRoom()
        room.overlay = .settings
        room.bus.update(room.currentConditions())
        phone.enterSettings(in: room)
        defer { phone.leaveSettings(); room.overlay = nil }

        let visit = try XCTUnwrap(phone.dialSettingsSession)
        let window = PhoneSearchWindow(automatic: false, at: .now)
        var pending = PhoneBluetoothReturn()
        pending.begin(.notDetermined, visit: visit, window: window)
        guard case .expired? = pending.consume(visit: visit, at: window.deadline, date: window.displayDeadline,
                                               authorization: .allowedAlways) else {
            XCTFail("The approval arrived after the initial pairing deadline.")
            return
        }
        phone.radio.reportBluetoothExpiry()
        XCTAssertEqual(phone.radio.status, NearbyBluetoothIssue.expired)
        XCTAssertFalse(phone.radio.needsSettings)
        XCTAssertFalse(phone.radio.running)
        XCTAssertNil(phone.radio.search)
        XCTAssertNil(phone.radio.deadline)
        XCTAssertNil(phone.archive.trust)
        XCTAssertTrue(phone.canConfigure)
        XCTAssertEqual(phone.dialSettingsSession, visit)
        XCTAssertFalse(room.bus.trustedDevicePresent)
    }

    func testBluetoothApprovalCannotExtendTheOriginalSearchOrTheDisplayedDeadline() {
        let now = ContinuousClock.now
        let date = Date(timeIntervalSinceReferenceDate: 400_000)
        let visit = UUID()
        let window = PhoneSearchWindow(automatic: false, at: now, date: date)
        var pending = PhoneBluetoothReturn()
        pending.begin(.notDetermined, visit: visit, window: window)
        let almost = now.advanced(by: .seconds(119))
        guard case .resume(let resumed)? = pending.consume(visit: visit, at: almost, date: date.addingTimeInterval(119),
                                                         authorization: .allowedAlways) else {
            XCTFail("One second of the original search remains.")
            return
        }
        XCTAssertEqual(resumed.deadline, almost.advanced(by: .seconds(1)))
        XCTAssertEqual(resumed.displayDeadline, date.addingTimeInterval(120))
        XCTAssertNil(pending.consume(visit: visit, at: almost, date: date.addingTimeInterval(119),
                                     authorization: .allowedAlways))
        for (elapsed, displayed) in [(120, 119), (119, 120), (121, 121)] {
            pending.begin(.notDetermined, visit: visit, window: window)
            let result = pending.consume(visit: visit, at: now.advanced(by: .seconds(elapsed)),
                                         date: date.addingTimeInterval(Double(displayed)), authorization: .allowedAlways)
            guard case .expired? = result else {
                XCTFail("Expiry on either clock must end this attempt.")
                continue
            }
            XCTAssertNil(pending.consume(visit: visit, at: almost, date: date.addingTimeInterval(119),
                                         authorization: .allowedAlways))
        }
    }
}
#endif
