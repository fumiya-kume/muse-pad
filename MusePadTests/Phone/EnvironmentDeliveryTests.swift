#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

private enum SampleFixtureError: Error { case timedOut }

final class EnvironmentDeliveryTests: XCTestCase {
    @MainActor private func wait(_ check: @MainActor () -> Bool) async throws {
        for _ in 0..<500 {
            if check() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw SampleFixtureError.timedOut
    }

    @MainActor
    func testOneDecisionIsOneReadAndOngoingCoversBothKindsWithinItsCategory() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        phone.environment.source.brightness = { 0 }
        let first = Task { @MainActor in try await phone.perform(.lightNow) }
        try await wait { phone.review != nil }
        let once = try XCTUnwrap(phone.review)
        XCTAssertEqual(once.operation, .lightNow)
        XCTAssertFalse(once.locked)
        do {
            _ = try await phone.perform(.nearby)
            XCTFail("Concurrent read displaced the first question")
        } catch {}
        XCTAssertEqual(phone.review?.id, once.id)
        phone.answer(.once, id: once.id)
        let result = try await first.value
        XCTAssertTrue(result.isProtected && result.authorized)
        XCTAssertEqual(result.payload["screen_percent"] as? Int, 0)
        XCTAssertTrue(result.payload["light_lux"] is NSNull)
        XCTAssertEqual(Set(result.payload.keys), ["screen_percent", "light_lux"])
        result.finish()
        XCTAssertFalse(result.authorized)
        let history = Task { @MainActor in try await phone.perform(.lightLog) }
        try await wait { phone.review != nil }
        let next = try XCTUnwrap(phone.review)
        phone.answer(.ongoing, id: once.id)
        XCTAssertEqual(phone.review?.id, next.id)
        phone.answer(.ongoing, id: next.id)
        let accepted = try await history.value
        XCTAssertEqual(accepted.payload["count"] as? Int, 0)
        accepted.finish()
        XCTAssertEqual(source.record?.preferences.reads[.light], .ongoing)
        XCTAssertEqual(source.record?.preferences.reads[.proximity], .ask)
        let again = try await phone.perform(.lightNow)
        XCTAssertNil(phone.review)
        XCTAssertTrue(again.authorized)
        phone.environment.source.brightness = { 15 }
        XCTAssertFalse(again.authorized)
        again.finish()
        let other = Task { @MainActor in try await phone.perform(.nearbyLog) }
        try await wait { phone.review != nil }
        phone.finish(.timeout)
        do { _ = try await other.value; XCTFail("No answer must not authorize") } catch {}
        XCTAssertEqual(source.record?.preferences.reads[.proximity], .blocked)
        XCTAssertEqual(source.record?.preferences.reads[.light], .ongoing)
        let queued = try await phone.perform(.lightNow)
        XCTAssertTrue(queued.authorized)
        phone.enterSettings()
        phone.allowPrompts(.light, enabled: false)
        phone.leaveSettings()
        XCTAssertFalse(queued.authorized)
        queued.finish()
    }

    @MainActor
    func testPendingMeasurementCannotPublishAfterStoppingAndStartingLogging() async throws {
        let source = RegistrationFixture()
        source.record?.preferences.reads[.light] = .ongoing
        source.record?.preferences.reads[.proximity] = .ongoing
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let session = UUID()
        phone.environment.source.brightness = { 86 }
        phone.environment.source.connection = { _ in .connected(session) }
        var release: CheckedContinuation<Void, Never>?
        var valid: (@MainActor () -> Bool)?
        defer { release?.resume() }
        phone.environment.source.sample = { _, id, allowed in
            XCTAssertEqual(id, session)
            valid = allowed
            await withCheckedContinuation { release = $0 }
            return [-50, -51, -49, -30, -91]
        }
        let pending = Task { @MainActor in await phone.environment.record(phone) }
        try await wait { release != nil }
        XCTAssertTrue(valid?() == true)
        phone.enterSettings()
        phone.setEnvironmentLogging(false)
        XCTAssertFalse(phone.archive.preferences.logging)
        XCTAssertFalse(valid?() == true)
        phone.setEnvironmentLogging(true)
        XCTAssertFalse(valid?() == true)
        release?.resume()
        release = nil
        await pending.value
        XCTAssertNil(source.record?.environment)
        phone.environment.source.sample = { _, _, _ in [-62, -62, -61] }
        await phone.environment.record(phone)
        XCTAssertEqual(source.record?.environment?.rows.count, 1)
        phone.setEnvironmentLogging(false)
        phone.leaveSettings()
        XCTAssertNil(source.record?.environment)
        for operation: PhoneOperation in [.lightLog, .nearbyLog] {
            let status = try await phone.perform(operation)
            XCTAssertEqual(Set(status.payload.keys), ["logging"])
            XCTAssertEqual(status.payload["logging"] as? Bool, false)
            status.finish()
        }
        let current = try await phone.perform(.nearby)
        XCTAssertEqual(current.payload["owner"] as? String, "near")
        XCTAssertEqual(current.payload["signal_dbm"] as? Int, -62)
        current.finish()
        XCTAssertNil(source.record?.environment)
        let light = try await phone.perform(.lightNow)
        XCTAssertEqual(light.payload["screen_percent"] as? Int, 86)
        light.finish()
        phone.enterSettings()
        phone.setEnvironmentLogging(true)
        phone.leaveSettings()
        XCTAssertNil(source.record?.environment)
    }

    @MainActor
    func testQueuedDisclosureCancelledByReplacementRevocationAndLock() async throws {
        enum Change: CaseIterable { case owner, device, access, permission, lock }
        for change in Change.allCases {
            let source = RegistrationFixture()
            source.record?.preferences.reads[.proximity] = .ongoing
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            let session = UUID()
            phone.environment.source.connection = { _ in .connected(session) }
            var release: CheckedContinuation<Void, Never>?
            var valid: (@MainActor () -> Bool)?
            defer { release?.resume() }
            phone.environment.source.sample = { _, _, allowed in
                valid = allowed
                await withCheckedContinuation { release = $0 }
                return [-50, -51, -49, -30, -91]
            }
            let measurement = Task { @MainActor in try await phone.perform(.nearby) }
            try await wait { release != nil }
            XCTAssertTrue(valid?() == true)
            switch change {
            case .owner: bus.link.owner = "another"
            case .device:
                XCTAssertTrue(phone.commit {
                    $0.trust = PhoneTrust(identity: .init(key: Data(repeating: 1, count: 32)),
                                          routingHint: UUID(), lastProof: .now)
                })
            case .access: phone.environment.source.connection = { _ in .unavailable }
            case .permission:
                phone.enterSettings()
                phone.allowPrompts(.proximity, enabled: false)
                phone.leaveSettings()
            case .lock: bus.link.vaultAccess = .locked
            }
            XCTAssertFalse(valid?() == true)
            release?.resume()
            release = nil
            do {
                _ = try await measurement.value
                XCTFail("A cancelled measurement returned data")
            } catch {}
            XCTAssertNil(source.record?.environment)
        }
    }

    @MainActor
    func testDisconnectedUnknownUnavailableAndCurrentMeasurementsUseOnlyTheirPeer() async throws {
        let source = RegistrationFixture()
        source.record?.preferences.reads[.proximity] = .ongoing
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        var reads = 0
        phone.environment.source.sample = { _, _, _ in
            reads += 1
            return [-60, -60, 127]
        }
        let expected: [(MeasurementLink, String)] = [(.unknown, "unknown"), (.unavailable, "unavailable"),
                                                      (.disconnected, "away"), (.connected(UUID()), "unknown")]
        for (connection, name) in expected {
            phone.environment.source.connection = { _ in connection }
            let reply = try await phone.perform(.nearby)
            XCTAssertTrue(reply.authorized)
            XCTAssertEqual(reply.payload["owner"] as? String, name)
            XCTAssertEqual(Set(reply.payload.keys), ["owner", "note"])
            reply.finish()
        }
        XCTAssertEqual(reads, 1)
        let monitor = phone.environment
        var now = Date.now
        var instant = ContinuousClock.now
        let session = UUID()
        monitor.source.connection = { _ in .connected(session) }
        monitor.source.now = { now }
        monitor.source.instant = { instant }
        var signal = -50
        monitor.source.sample = { _, _, _ in [signal, signal, signal] }
        let paired = try XCTUnwrap(phone.archive.trust)
        let different = PhoneTrust(identity: .init(key: Data(repeating: 2, count: 32)),
                                   routingHint: paired.routingHint, lastProof: .now)
        let first = await monitor.range(paired, allowed: { true })
        XCTAssertEqual(first?.owner, .beside)
        signal = -52
        let second = await monitor.range(paired, allowed: { true })
        XCTAssertEqual(second?.owner, .beside)
        let other = await monitor.range(different, allowed: { true })
        XCTAssertEqual(other?.owner, .near)
        signal = -50
        now = now.addingTimeInterval(601)
        instant = instant.advanced(by: .seconds(601))
        let expired = await monitor.range(different, allowed: { true })
        XCTAssertEqual(expired?.owner, .beside)
        let missing = await monitor.range(nil, allowed: { true })
        XCTAssertEqual(missing, .unavailable)
        let pending = try await phone.perform(.nearby)
        XCTAssertTrue(pending.authorized)
        monitor.source.connection = { _ in .connected(UUID()) }
        XCTAssertFalse(pending.authorized)
        pending.finish()
    }

    @MainActor
    func testReadingsDoNotUnlockOrStartVoiceAndOnlyVetoRequestedAnnouncements() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        let check = try XCTUnwrap(bus.prepareAnnouncement)
        let unrestricted = await check()
        XCTAssertTrue(unrestricted())
        phone.enterSettings()
        phone.setNearbyAnnouncements(true)
        phone.leaveSettings()
        let connection = UUID()
        phone.environment.source.connection = { _ in .connected(connection) }
        phone.environment.source.sample = { _, _, _ in [-80, -90, -98] }
        let far = await check()
        XCTAssertFalse(far())
        phone.environment.source.sample = { _, _, _ in [-40, -42, -44] }
        let near = await check()
        XCTAssertTrue(near())
        XCTAssertFalse(bus.trustedDevicePresent)
        XCTAssertFalse(bus.media.capturing || bus.media.inCall)
        XCTAssertEqual(phone.archive.preferences.reads[.proximity], .ask)
        XCTAssertTrue(bus.lines.isEmpty)
        phone.environment.source.connection = { _ in .disconnected }
        XCTAssertFalse(near())
        let away = await check()
        XCTAssertFalse(away())
        phone.enterSettings()
        phone.setNearbyAnnouncements(false)
        phone.leaveSettings()
        let off = await check()
        XCTAssertTrue(off())
    }

    @MainActor
    func testNextScheduledSampleRecoversOnSameVerifiedSessionAfterAnUnansweredRead() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let monitor = phone.environment
        let session = UUID()
        var now = Date.now
        var instant = ContinuousClock.now
        var reads = PhoneSignalReads()
        monitor.source.now = { now }
        monitor.source.instant = { instant }
        monitor.source.brightness = { 64 }
        monitor.source.connection = { _ in .connected(session) }
        monitor.source.sample = { _, token, allowed in
            XCTAssertEqual(token, session)
            XCTAssertTrue(allowed())
            let id = UUID()
            guard let source = reads.begin(id) else { XCTFail("Window already active"); return [] }
            defer { reads.end(id) }
            XCTAssertTrue(reads.request(id))
            if source == .primary { return [] }
            reads.receive(-22, from: .primary)
            reads.receive(-75, from: source)
            for value in [-80, -60, -79, -74] {
                XCTAssertTrue(reads.request(id))
                reads.receive(value, from: source)
            }
            return reads.samples
        }
        monitor.start(phone)
        for seconds in [60, 600] {
            now.addTimeInterval(Double(seconds))
            instant = instant.advanced(by: .seconds(seconds))
            await monitor.record(phone)
        }
        let samples = try XCTUnwrap(source.record?.environment).rows
        XCTAssertEqual(samples.count, 2)
        XCTAssertEqual(samples.first?.proximity, .unknown)
        XCTAssertEqual(samples.last?.proximity?.owner, .farther)
        XCTAssertEqual(samples.last?.proximity?.signal, -75)
    }

    @MainActor
    func testAutomaticSamplingSurvivesOneFailureAndSkipsClockJumpsRestAndExpiredReads() async throws {
        let source = RegistrationFixture()
        source.record?.preferences.reads[.light] = .ongoing
        source.record?.preferences.reads[.proximity] = .ongoing
        let (bus, phone) = source.make()
        var now = Date.now
        var elapsed = ContinuousClock.now
        let monitor = phone.environment
        monitor.source.brightness = { 65 }
        monitor.source.connection = { _ in .disconnected }
        monitor.source.now = { now }
        monitor.source.instant = { elapsed }
        monitor.start(phone)
        source.failSave = true
        await monitor.record(phone)
        XCTAssertNil(source.record?.environment)
        XCTAssertTrue(phone.usable)
        source.failSave = false
        elapsed = elapsed.advanced(by: .seconds(600))
        now = now.addingTimeInterval(600)
        await monitor.record(phone)
        let original = try XCTUnwrap(source.record?.environment)
        XCTAssertEqual(original.rows.count, 1)
        var state = bus.conditions
        state.manualRest = true
        bus.update(state)
        elapsed = elapsed.advanced(by: .seconds(600))
        now = now.addingTimeInterval(600)
        await monitor.record(phone)
        XCTAssertEqual(source.record?.environment, original)
        state.manualRest = false
        bus.update(state)
        let queued = try await phone.perform(.lightLog)
        XCTAssertEqual(queued.payload["count"] as? Int, 1)
        let unavailable = Date(timeIntervalSince1970: 100)
        let before = now
        now = now.addingTimeInterval(86400 * 30)
        await monitor.record(phone)
        XCTAssertFalse(queued.authorized)
        queued.finish()
        XCTAssertEqual(source.record?.environment, original)
        now = unavailable
        await monitor.record(phone)
        XCTAssertEqual(source.record?.environment, original)
        now = before
        let history = try await phone.perform(.nearbyLog)
        XCTAssertEqual(history.payload["count"] as? Int, 1)
        XCTAssertTrue((history.payload["csv"] as? String)?.hasSuffix(",away,") == true)
        history.finish()
        phone.enterSettings()
        phone.forget()
        XCTAssertNil(source.record?.environment)
        XCTAssertEqual(source.record?.preferences.reads[.light], .ask)
        XCTAssertEqual(source.record?.preferences.reads[.proximity], .ask)
        phone.leaveSettings()
    }

    @MainActor
    func testFailedLoggingRevocationIsReplayedBeforeOpeningARecoveredArchive() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        phone.environment.source.brightness = { 62 }
        phone.environment.source.connection = { _ in .disconnected }
        await phone.environment.record(phone)
        XCTAssertEqual(source.record?.environment?.rows.count, 1)
        phone.enterSettings()
        source.failSave = true
        phone.setEnvironmentLogging(false)
        XCTAssertFalse(phone.usable)
        XCTAssertNotNil(source.restriction)
        source.failSave = false
        phone.recover(erase: false)
        XCTAssertTrue(phone.usable)
        XCTAssertNil(source.restriction)
        XCTAssertFalse(phone.archive.preferences.logging)
        XCTAssertNil(source.record?.environment)
        phone.leaveSettings()
    }
}
#endif

#if os(iOS)
extension EnvironmentDeliveryTests {
    @MainActor func testOnlyANewStableSampleForTheSamePhoneRestoresASecondClockCorrection() async throws {
        enum Action: CaseIterable { case measure, stop, replace, forget }
        let base = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-02-13T21:05:00Z"))
        let today = base.addingTimeInterval(2 * EnvironmentHistory.day)
        for action in Action.allCases {
            let source = RegistrationFixture()
            var history = EnvironmentHistory()
            history.record(.init(time: base, screen: 2, range: .unknown), now: base)
            history.record(.init(time: today, screen: 37, range: .away), now: today,
                           stableClock: true, elapsed: 60)
            source.record?.environment = history
            source.record?.preferences.reads[.light] = .ongoing
            source.record?.preferences.reads[.proximity] = .ongoing
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            let monitor = phone.environment
            var time = base.addingTimeInterval(540)
            var instant = ContinuousClock.now
            monitor.source.now = { time }
            monitor.source.instant = { instant }
            monitor.source.brightness = { 84 }
            monitor.source.connection = { _ in .disconnected }
            monitor.start(phone)
            time.addTimeInterval(60)
            instant = instant.advanced(by: .seconds(60))
            await monitor.record(phone)
            XCTAssertEqual(source.record?.environment?.rows.last?.screenPercent, 84)

            // The clock returns to the newer day. A query and an abrupt
            // clock jump cannot publish either day's readings on their own.
            time = today.addingTimeInterval(600)
            await monitor.record(phone)
            let pending = try await phone.perform(.nearbyLog)
            XCTAssertTrue(pending.authorized)
            XCTAssertEqual(pending.payload["count"] as? Int, 0)
            switch action {
            case .measure: break
            case .stop, .forget:
                phone.enterSettings()
                if action == .stop {
                    phone.setEnvironmentLogging(false)
                    phone.setEnvironmentLogging(true)
                } else { phone.forget() }
                phone.leaveSettings()
            case .replace:
                XCTAssertTrue(phone.commit {
                    $0.trust = PhoneTrust(identity: .init(key: Data(repeating: 5, count: 32)),
                                          routingHint: UUID(), lastProof: .now)
                })
            }
            if action != .measure {
                XCTAssertFalse(pending.authorized)
                XCTAssertNil(source.record?.environment)
                XCTAssertNil(phone.archive.environment)
            }
            monitor.source.brightness = { 39 }
            time.addTimeInterval(600)
            instant = instant.advanced(by: .seconds(600))
            await monitor.record(phone)
            XCTAssertFalse(pending.authorized)
            pending.finish()
            let saved = try XCTUnwrap(source.record?.environment)
            XCTAssertEqual(saved.rows.compactMap(\.screenPercent), action == .measure ? [37, 39] : [39])
            XCTAssertTrue(saved.visible(at: base.addingTimeInterval(1200), proximity: false).isEmpty)
        }
    }

    @MainActor func testLoggingOffAndPhoneReplacementEraseEveryClockRecoveryWindow() async throws {
        for replace in [false, true] {
            let source = RegistrationFixture()
            var history = EnvironmentHistory()
            let today = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-03-24T10:35:00Z"))
            for days in Array(stride(from: -320, through: 0, by: 2)) + [20] {
                let day = today.addingTimeInterval(Double(days) * EnvironmentHistory.day)
                history.record(.init(time: day, screen: 37, range: .away), now: day, stableClock: true, elapsed: 60)
            }
            source.record?.environment = history
            source.record?.preferences.reads[.light] = .ongoing
            source.record?.preferences.reads[.proximity] = .ongoing
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            phone.environment.source.now = { today.addingTimeInterval(600) }
            phone.environment.source.connection = { _ in .disconnected }
            let pending = try await phone.perform(.nearbyLog)
            XCTAssertTrue(pending.authorized)
            XCTAssertEqual(pending.payload["count"] as? Int, 1)
            if replace {
                XCTAssertTrue(phone.commit {
                    $0.trust = PhoneTrust(identity: .init(key: Data(repeating: 5, count: 32)),
                                          routingHint: UUID(), lastProof: .now)
                })
            } else {
                phone.enterSettings()
                phone.setEnvironmentLogging(false)
                phone.setEnvironmentLogging(true)
                phone.leaveSettings()
            }
            XCTAssertFalse(pending.authorized)
            pending.finish()
            XCTAssertNil(source.record?.environment)
            XCTAssertNil(phone.archive.environment)
            let current = try await phone.perform(.lightLog)
            XCTAssertEqual(current.payload["count"] as? Int, 0)
            current.finish()
        }
    }

    @MainActor func testWrongClockAtLaunchPreservesOldReadingsAndBothWindowsObeyOwnerRemoval() async throws {
        enum Action: CaseIterable { case correct, stop, forget }
        let base = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-02-13T21:05:00Z"))
        for action in Action.allCases {
            let source = RegistrationFixture()
            var history = EnvironmentHistory()
            history.record(.init(time: base, screen: 37, range: .away), now: base)
            source.record?.environment = history
            source.record?.preferences.reads[.light] = .ongoing
            source.record?.preferences.reads[.proximity] = .ongoing
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            let monitor = phone.environment
            var now = base.addingTimeInterval(30 * EnvironmentHistory.day)
            var instant = ContinuousClock.now
            monitor.source.now = { now }
            monitor.source.instant = { instant }
            monitor.source.brightness = { 81 }
            monitor.source.connection = { _ in .unknown }
            monitor.start(phone)
            for seconds in [60, 600] {
                instant = instant.advanced(by: .seconds(seconds))
                now.addTimeInterval(Double(seconds))
                await monitor.record(phone)
            }
            let wrong = try await phone.perform(.lightLog)
            XCTAssertEqual(wrong.payload["count"] as? Int, 2)
            XCTAssertFalse(try XCTUnwrap(wrong.payload["csv"] as? String).contains(",37"))
            now = base.addingTimeInterval(660)
            XCTAssertFalse(wrong.authorized)
            wrong.finish()
            for scope: PhoneOperation in [.lightLog, .nearbyLog] {
                let prior = try await phone.perform(scope)
                XCTAssertEqual(prior.payload["count"] as? Int, 1)
                let text = try XCTUnwrap(prior.payload["csv"] as? String)
                XCTAssertTrue(text.hasSuffix(scope == .lightLog ? ",37" : ",away,"))
                prior.finish()
            }
            switch action {
            case .correct:
                // Reject the abrupt change, then accept a normal interval.
                await monitor.record(phone)
                instant = instant.advanced(by: .seconds(600))
                now.addTimeInterval(600)
                monitor.source.brightness = { 39 }
                await monitor.record(phone)
                let readings = try XCTUnwrap(source.record?.environment)
                XCTAssertEqual(readings.rows.map { $0.screenPercent }, [37, 39])
                let visible = try await phone.perform(.lightLog)
                XCTAssertEqual(visible.payload["count"] as? Int, 2)
                XCTAssertFalse(try XCTUnwrap(visible.payload["csv"] as? String).contains(",81"))
                visible.finish()
            case .stop, .forget:
                phone.enterSettings()
                if action == .stop {
                    phone.setEnvironmentLogging(false)
                    phone.setEnvironmentLogging(true)
                } else { phone.forget() }
                XCTAssertNil(source.record?.environment)
                XCTAssertNil(phone.archive.environment)
                phone.leaveSettings()
            }
        }
    }
}
#endif
