import Foundation
import XCTest
@testable import MusePad

final class MeterReservationTests: XCTestCase {
    func testOnlyDisconnectedUnclaimedDevicesCanBeUsed() throws {
        var reservations = MeterReservations()
        let id = UUID()
        XCTAssertNil(reservations.begin(id, disconnected: true, hasDelegate: true))
        XCTAssertNil(reservations.begin(id, disconnected: false, hasDelegate: false))
        XCTAssertNil(reservations.begin(id, disconnected: false, hasDelegate: true))
        let fresh = try XCTUnwrap(reservations.begin(id, disconnected: true, hasDelegate: false))
        XCTAssertTrue(reservations.owns(fresh, delegateMatches: true))
        XCTAssertTrue(reservations.end(fresh, delegateMatches: true))
    }

    func testSimultaneousManagersCannotBorrowEachOthersRead() throws {
        var reservations = MeterReservations()
        let id = UUID()
        let first = try XCTUnwrap(reservations.begin(id, disconnected: true, hasDelegate: false))
        let other = try XCTUnwrap(reservations.begin(UUID(), disconnected: true, hasDelegate: false))
        // A second manager can see an apparently idle object for the same device.
        XCTAssertNil(reservations.begin(id, disconnected: true, hasDelegate: false))
        XCTAssertTrue(reservations.end(first, delegateMatches: true))
        let next = try XCTUnwrap(reservations.begin(id, disconnected: true, hasDelegate: false))
        XCTAssertFalse(reservations.owns(first, delegateMatches: true))
        XCTAssertFalse(reservations.end(first, delegateMatches: true))
        XCTAssertTrue(reservations.owns(next, delegateMatches: true))
        XCTAssertTrue(reservations.end(other, delegateMatches: true))
        XCTAssertTrue(reservations.end(next, delegateMatches: true))
    }

    func testLosingTheDelegatePreventsBothUseAndDisconnection() throws {
        var reservations = MeterReservations()
        let id = UUID()
        let original = try XCTUnwrap(reservations.begin(id, disconnected: true, hasDelegate: false))
        XCTAssertFalse(reservations.owns(original, delegateMatches: false))
        XCTAssertFalse(reservations.end(original, delegateMatches: false))
        XCTAssertFalse(reservations.end(original, delegateMatches: true))
        XCTAssertNil(reservations.begin(id, disconnected: true, hasDelegate: true))
        let later = try XCTUnwrap(reservations.begin(id, disconnected: true, hasDelegate: false))
        XCTAssertTrue(reservations.end(later, delegateMatches: true))
    }
}

#if os(iOS)
import CoreBluetooth

/// No Bluetooth manager, physical accessory or system permission prompts.
final class LightMeterTests: XCTestCase {
    func testOnlySensorSearchCanAskForInitialBluetoothAccess() {
        XCTAssertNil(MeterIssue.beforeUse(.notDetermined, searching: true))
        XCTAssertEqual(MeterIssue.beforeUse(.notDetermined, searching: false), .bluetooth(.undecided))
        for searching in [true, false] {
            XCTAssertNil(MeterIssue.beforeUse(.allowedAlways, searching: searching))
            XCTAssertEqual(MeterIssue.beforeUse(.denied, searching: searching), .bluetooth(.denied))
            XCTAssertEqual(MeterIssue.beforeUse(.restricted, searching: searching), .bluetooth(.restricted))
        }
        XCTAssertFalse(MeterIssue.unsupported.offersSettings)
        XCTAssertFalse(MeterIssue.expired.offersSettings)
    }

    @MainActor func testDeniedMeterSettingsWaitForHiddenCallWithoutBlockingRevocation() throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        var call = PhoneObservation(id: UUID(), outgoing: true, connected: true, held: false, ended: false)
        source.current = [call]
        source.changed?(call)
        phone.dismissCall(call.id)
        phone.enterSettings()
        defer { withExtendedLifetime(bus) {} }
        let meter = phone.environment.meter
        let denied = try XCTUnwrap(meter.visibleFailure(for: .denied))
        XCTAssertTrue(phone.canReduceAccess)
        XCTAssertFalse(bus.phoneCardVisible)
        XCTAssertTrue(phone.callInProgress)
        XCTAssertFalse(meter.canOpenSettings(for: .denied, in: phone))
        for language in CabinLanguage.allCases {
            let help = try XCTUnwrap(denied.settingsDelay(duringCall: phone.callInProgress, in: language))
            XCTAssertTrue(help.contains(language.select("iPad Settings", "iPadの設定", "iPad 设置", "iPad 設定")))
            XCTAssertTrue(help.contains(language.select("all calls end", "すべての通話が終わる", "所有通话结束", "所有通話結束")))
            XCTAssertTrue(help.contains(language.select("manually releasing", "手動で解除", "手动解除", "手動解除")))
            XCTAssertNil(MeterIssue.bluetooth(.restricted).settingsDelay(duringCall: true, in: language))
        }
        call.ended = true
        source.current = []
        source.changed?(call)
        XCTAssertTrue(meter.canOpenSettings(for: .denied, in: phone))
        XCTAssertNil(denied.settingsDelay(duringCall: phone.callInProgress))
        for permission in [CBManagerAuthorization.restricted, .notDetermined, .allowedAlways] {
            XCTAssertFalse(meter.canOpenSettings(for: permission, in: phone))
        }
        phone.leaveSettings()
        XCTAssertFalse(meter.canOpenSettings(for: .denied, in: phone))
        XCTAssertTrue(source.handoffs.isEmpty)
        XCTAssertFalse(meter.scanning || meter.testing)
    }

    @MainActor func testSensorRetryReplacesBluetoothGuidanceWithoutSavingOrReadingADevice() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        phone.enterSettings()
        defer { phone.leaveSettings(); withExtendedLifetime(bus) {} }
        let meter = phone.environment.meter
        let sensor = phone.archive.lightSensor
        let option = MeterOption(id: UUID(), advertised: "Lamp")
        XCTAssertNil(meter.visibleFailure(for: .notDetermined))
        XCTAssertNil(meter.visibleFailure(for: .allowedAlways))
        XCTAssertEqual(meter.visibleFailure(for: .denied), .bluetooth(.denied))
        XCTAssertEqual(meter.visibleFailure(for: .restricted), .bluetooth(.restricted))
        phone.environment.source.measure = { _, _, _ in
            XCTFail("A failed search may not initiate a reading")
            throw MeterIssue.timeout
        }
        for issue in [NearbyBluetoothIssue.denied, .restricted, .off, .undecided, .unavailable] {
            meter.discover = { _, _ in throw MeterIssue.bluetooth(issue) }
            meter.scan(phone)
            XCTAssertNil(meter.failure)
            XCTAssertNil(meter.visibleFailure(for: .denied))
            try await waitForMeter { !meter.scanning }
            let failure = try XCTUnwrap(meter.failure)
            XCTAssertEqual(failure, .bluetooth(issue))
            XCTAssertEqual(failure.explanation, issue.explanation(on: .iPad))
            XCTAssertEqual(failure.offersSettings, issue == .denied)
            if [.denied, .restricted, .undecided].contains(issue) {
                XCTAssertNil(meter.visibleFailure(for: .allowedAlways))
                XCTAssertEqual(meter.visibleFailure(for: .notDetermined), .bluetooth(.undecided))
            }
            XCTAssertNil(meter.review)
            XCTAssertTrue(meter.options.isEmpty)
        }
        meter.discover = { _, found in found(option) }
        meter.scan(phone)
        try await waitForMeter { !meter.scanning }
        XCTAssertNil(meter.failure)
        XCTAssertEqual(meter.options, [option])
        XCTAssertEqual(phone.archive.lightSensor, sensor)
    }

    @MainActor private func waitForMeter(_ check: @MainActor () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(2))
        while !check() && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        guard check() else { throw MeterIssue.timeout }
    }

    @MainActor func testCrowdedScanCanFindTheThirtyThirdDeviceWithoutTestingOrRegisteringOthers() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        phone.enterSettings()
        defer { phone.leaveSettings(); withExtendedLifetime(bus) {} }
        let meter = phone.environment.meter
        let devices = try (1...67).map { index in
            let suffix = String(format: "%012X", UInt32(index))
            let id = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-" + suffix))
            return MeterOption(id: id, advertised: index == 33 ? "Desk Light" : nil)
        }
        let target = devices[32]
        var scans = 0
        var reads = [UUID]()
        meter.discover = { [weak meter] permitted, found in
            scans += 1
            XCTAssertTrue(permitted())
            let order = scans.isMultiple(of: 2) ? Array(devices.reversed()) : devices
            for device in order {
                found(device)
                found(device)
                XCTAssertLessThanOrEqual(meter?.options.count ?? 33, 32)
            }
        }
        phone.environment.source.meterAllowed = { true }
        phone.environment.source.measure = { id, _, permitted in
            reads.append(id)
            return MeterReading(amount: try XCTUnwrap(Illuminance(lux: 21.03)), valid: permitted, close: {})
        }

        meter.scan(phone)
        try await waitForMeter { !meter.scanning }
        XCTAssertEqual(meter.options, Array(devices.prefix(32)))
        XCTAssertTrue(meter.hasMore)
        meter.test(target, in: phone)
        XCTAssertFalse(meter.testing)

        // No filter is needed for unnamed devices. A fresh scan can
        // report the devices in any order and still advance by one page.
        meter.scan(phone, nextPage: true)
        try await waitForMeter { !meter.scanning }
        XCTAssertEqual(meter.options, Array(devices[32..<64]))
        XCTAssertTrue(meter.hasMore)
        meter.scan(phone, nextPage: true)
        try await waitForMeter { !meter.scanning }
        XCTAssertEqual(meter.options, Array(devices.suffix(3)))
        XCTAssertFalse(meter.hasMore)
        meter.scan(phone, nextPage: true)
        XCTAssertFalse(meter.scanning)
        XCTAssertEqual(scans, 3)

        // Narrowing the search clears the previous list. A delayed tap
        // on a device from that list cannot start a connection.
        meter.setFilter("  desk  ", in: phone)
        XCTAssertTrue(meter.options.isEmpty)
        meter.test(devices[66], in: phone)
        XCTAssertFalse(meter.testing)
        meter.scan(phone)
        try await waitForMeter { !meter.scanning }
        XCTAssertEqual(meter.options, [target])
        XCTAssertFalse(meter.hasMore)
        XCTAssertEqual(scans, 4)
        XCTAssertTrue(reads.isEmpty)
        XCTAssertNil(source.record?.lightSensor)
        meter.test(target, in: phone)
        try await waitForMeter { meter.review != nil }
        XCTAssertEqual(reads, [target.id])
        XCTAssertTrue(meter.options.isEmpty)
        XCTAssertTrue(meter.filter.isEmpty)
        XCTAssertNil(source.record?.lightSensor)
        let review = try XCTUnwrap(meter.review)
        XCTAssertEqual(review.option, target)
        meter.use(review.id, in: phone)
        XCTAssertEqual(source.record?.lightSensor, target.id)
        XCTAssertNil(meter.review)
    }

    @MainActor func testMeterSearchUsesOnlyThisVisitAndRetiresOldDiscoveries() async throws {
        let source = RegistrationFixture()
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let meter = phone.environment.meter
        let id = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000ABCDEF"))
        let target = MeterOption(id: id, advertised: nil)
        let otherID = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000012"))
        let other = MeterOption(id: otherID, advertised: "Desk")
        var stale: (@MainActor (MeterOption) -> Void)?
        var scans = 0
        meter.discover = { _, found in
            scans += 1
            if scans == 1 {
                stale = found
                found(other)
            } else {
                stale?(target)
                found(other)
            }
        }
        meter.setFilter("Desk", in: phone)
        XCTAssertTrue(meter.filter.isEmpty)
        phone.enterSettings()
        meter.setFilter("Desk", in: phone)
        meter.scan(phone)
        try await waitForMeter { !meter.scanning }
        XCTAssertEqual(meter.options, [other])
        meter.setFilter("abcdef", in: phone)
        meter.scan(phone)
        try await waitForMeter { !meter.scanning }
        XCTAssertTrue(meter.options.isEmpty)
        XCTAssertEqual(meter.failure, .missing)
        meter.discover = { _, found in found(target) }
        meter.scan(phone)
        try await waitForMeter { !meter.scanning }
        XCTAssertEqual(meter.options, [target])
        phone.leaveSettings()
        stale?(target)
        XCTAssertTrue(meter.filter.isEmpty)
        XCTAssertTrue(meter.options.isEmpty)
        XCTAssertFalse(meter.hasMore)
        XCTAssertNil(meter.review)
        XCTAssertNil(source.record?.lightSensor)
        XCTAssertTrue(bus.lines.isEmpty)
    }

    @MainActor private func openMeterSettings(_ source: RegistrationFixture) -> (RoomController, MusePhone) {
        source.record?.preferences.recordsEnvironment = false
        let (room, phone) = source.makePhoneRoom()
        room.overlay = .settings
        var sheet = room.bus.conditions
        sheet.modal = true
        room.bus.update(sheet)
        phone.enterSettings(in: room)
        XCTAssertTrue(phone.canConfigure)
        return (room, phone)
    }

    @MainActor func testOptionalPhoneSearchExpiryKeepsMeterFilterAndDiscoveries() async throws {
        let source = RegistrationFixture()
        let (room, phone) = openMeterSettings(source)
        defer { phone.leaveSettings(); withExtendedLifetime(room) {} }
        let trust = try XCTUnwrap(phone.archive.trust)
        let meter = phone.environment.meter
        let first = MeterOption(id: UUID(), advertised: "Desk East")
        let second = MeterOption(id: UUID(), advertised: "Desk West")
        var resume: CheckedContinuation<Void, Never>?
        defer { resume?.resume() }
        phone.environment.source.meterAllowed = { true }
        meter.discover = { permitted, found in
            found(first)
            await withCheckedContinuation { resume = $0 }
            XCTAssertTrue(permitted())
            found(MeterOption(id: UUID(), advertised: "Hall"))
            found(second)
        }
        meter.setFilter("  Desk  ", in: phone)
        meter.scan(phone)
        try await waitForMeter { resume != nil }
        XCTAssertEqual(meter.options, [first])
        // Deliver the automatic search timeout without starting Core Bluetooth.
        phone.radio.searchExpired(trust)
        XCTAssertTrue(meter.scanning)
        XCTAssertEqual(meter.filter, "Desk")
        XCTAssertEqual(meter.options, [first])
        resume?.resume()
        resume = nil
        try await waitForMeter { !meter.scanning }
        XCTAssertEqual(meter.filter, "Desk")
        XCTAssertEqual(meter.options, [first, second])
        XCTAssertNil(meter.failure)
        XCTAssertNil(meter.review)
        XCTAssertNil(source.record?.lightSensor)
        XCTAssertEqual(source.record?.trust, trust)
    }

    @MainActor func testOptionalPhoneSearchExpiryKeepsMeterTestAndOriginalReviewUntilSelection() async throws {
        for duringMeasurement in [false, true] {
            let source = RegistrationFixture()
            let original = UUID()
            source.record?.lightSensor = original
            source.record?.preferences.reads[.light] = .ongoing
            let (room, phone) = openMeterSettings(source)
            defer { phone.leaveSettings(); withExtendedLifetime(room) {} }
            let trust = try XCTUnwrap(phone.archive.trust)
            let meter = phone.environment.meter
            let option = MeterOption(id: UUID(), advertised: "Desk")
            var reads = [UUID]()
            var closed = 0
            meter.discover = { _, found in found(option) }
            phone.environment.source.meterAllowed = { true }
            phone.environment.source.measure = { [weak phone] id, _, permitted in
                reads.append(id)
                if duringMeasurement {
                    let phone = try XCTUnwrap(phone)
                    XCTAssertTrue(phone.environment.meter.testing)
                    phone.radio.searchExpired(trust)
                }
                XCTAssertTrue(permitted())
                return MeterReading(amount: try XCTUnwrap(Illuminance(lux: 23.5)),
                                    valid: permitted, close: { closed += 1 })
            }
            meter.scan(phone)
            try await waitForMeter { !meter.scanning }
            meter.test(option, in: phone)
            try await waitForMeter { !meter.testing }
            let review = try XCTUnwrap(meter.review)
            if !duringMeasurement { phone.radio.searchExpired(trust) }
            XCTAssertEqual(meter.review?.id, review.id)
            XCTAssertEqual(meter.review?.deadline, review.deadline)
            XCTAssertEqual(meter.review?.amount.lux, 23.5)
            XCTAssertEqual(source.record?.lightSensor, original)
            XCTAssertEqual(source.record?.preferences.reads[.light], .ongoing)
            XCTAssertEqual(closed, 0)
            meter.use(review.id, in: phone)
            XCTAssertEqual(source.record?.lightSensor, option.id)
            XCTAssertEqual(source.record?.preferences.reads[.light], .ask)
            XCTAssertEqual(source.record?.trust, trust)
            XCTAssertNil(source.record?.environment)
            XCTAssertNil(meter.review)
            XCTAssertNil(meter.failure)
            XCTAssertEqual(reads, [option.id])
            XCTAssertEqual(closed, 1)
        }
    }

    @MainActor func testMeterReviewCannotOutlivePhoneStopRequiredPresenceOrLostAccess() async throws {
        enum Interruption: CaseIterable { case stopped, requiredPhone, settings, dismissed, meterAccess, incomingCall }
        for interruption in Interruption.allCases {
            let source = RegistrationFixture()
            source.record?.preferences.requiresPhone = interruption == .requiredPhone
            let (room, phone) = openMeterSettings(source)
            defer { phone.leaveSettings(); withExtendedLifetime(room) {} }
            let trust = try XCTUnwrap(phone.archive.trust)
            let meter = phone.environment.meter
            let option = MeterOption(id: UUID(), advertised: "Desk")
            var allowed = true
            var closed = 0
            meter.discover = { _, found in found(option) }
            phone.environment.source.meterAllowed = { allowed }
            phone.environment.source.measure = { _, _, permitted in
                return MeterReading(amount: try XCTUnwrap(Illuminance(lux: 24)),
                                    valid: permitted, close: { closed += 1 })
            }
            meter.scan(phone)
            try await waitForMeter { !meter.scanning }
            meter.test(option, in: phone)
            try await waitForMeter { !meter.testing }
            let review = try XCTUnwrap(meter.review)
            switch interruption {
            case .stopped:
                // An explicit stop and loss of an established link share this callback.
                phone.radio.stopped()
            case .requiredPhone:
                XCTAssertTrue(phone.archive.preferences.requiresPhone)
                phone.radio.searchExpired(trust)
            case .settings:
                var state = room.bus.conditions
                state.authorized = false
                room.bus.update(state)
                XCTAssertFalse(phone.canConfigure)
            case .dismissed:
                // A swipe can clear the binding before the sheet's onDisappear.
                room.overlay = nil
                phone.radio.searchExpired(trust)
            case .meterAccess:
                allowed = false
            case .incomingCall:
                source.changed?(.init(id: UUID(), outgoing: false, connected: false, held: false, ended: false))
                XCTAssertTrue(phone.callInProgress)
            }
            meter.use(review.id, in: phone)
            XCTAssertNil(meter.review, "\(interruption)")
            XCTAssertEqual(closed, 1, "\(interruption)")
            allowed = true
            meter.use(review.id, in: phone)
            XCTAssertNil(source.record?.lightSensor, "\(interruption)")
            XCTAssertNil(source.record?.environment)
            XCTAssertEqual(source.record?.trust, trust)
        }
    }

    @MainActor func testOnlyExplicitSelectionAfterALiveTestCanChangeTheSource() async throws {
        let source = RegistrationFixture()
        source.record?.trust = nil
        source.record?.preferences.reads[.light] = .ongoing
        source.record?.preferences.reads[.proximity] = .blocked
        let (bus, phone) = source.make()
        let meter = phone.environment.meter
        let option = MeterOption(id: UUID(), advertised: "  Desk\n\u{202E} ")
        XCTAssertEqual(option.name, "Desk")
        var searches = 0
        var tests = 0
        var closed = 0
        var live = true
        meter.discover = { allowed, found in
            XCTAssertTrue(allowed())
            searches += 1
            found(option)
            found(option)
        }
        phone.environment.source.meterAllowed = { true }
        phone.environment.source.measure = { id, seconds, permitted in
            XCTAssertTrue(permitted())
            XCTAssertEqual(id, option.id)
            XCTAssertEqual(seconds, 40)
            tests += 1
            return MeterReading(amount: try XCTUnwrap(Illuminance(lux: 12.34)),
                                valid: { live && permitted() }, close: { closed += 1 })
        }

        meter.scan(phone)
        XCTAssertFalse(meter.scanning)
        phone.enterSettings()
        defer { phone.leaveSettings() }
        meter.test(option, in: phone)
        XCTAssertFalse(meter.testing)
        for index in 1...2 {
            live = true
            meter.scan(phone)
            try await waitForMeter { !meter.scanning }
            XCTAssertEqual(searches, index)
            XCTAssertEqual(tests, index - 1)
            XCTAssertEqual(meter.options, [option])
            meter.test(option, in: phone)
            try await waitForMeter { meter.review != nil }
            let test = try XCTUnwrap(meter.review)
            XCTAssertEqual(test.amount.lux, 12.34)
            XCTAssertEqual(tests, index)
            XCTAssertNil(source.record?.lightSensor)
            XCTAssertNil(source.record?.environment)
            XCTAssertEqual(source.record?.preferences.reads[.light], .ongoing)
            meter.use(UUID(), in: phone)
            XCTAssertNil(source.record?.lightSensor)
            live = index == 2
            meter.use(test.id, in: phone)
            XCTAssertEqual(closed, index)
            XCTAssertTrue(meter.options.isEmpty)
            XCTAssertNil(meter.review)
            if !live {
                XCTAssertEqual(meter.failure, .expired)
                XCTAssertNil(source.record?.lightSensor)
            }
        }
        XCTAssertEqual(source.record?.lightSensor, option.id)
        XCTAssertNil(source.record?.environment)
        XCTAssertEqual(source.record?.preferences.reads[.light], .ask)
        XCTAssertEqual(source.record?.preferences.reads[.proximity], .blocked)
        XCTAssertEqual(source.record?.preferences.reads[.notifications], .ongoing)
        XCTAssertNil(phone.archive.trust)
        XCTAssertFalse(bus.trustedDevicePresent)
        XCTAssertFalse(bus.media.capturing || bus.media.inCall)
        XCTAssertTrue(bus.lines.isEmpty)
        phone.allowPrompts(.light, enabled: false)
        meter.forget(UUID(), in: phone)
        XCTAssertEqual(source.record?.lightSensor, option.id)
        meter.forget(option.id, in: phone)
        XCTAssertNil(source.record?.lightSensor)
        XCTAssertEqual(source.record?.preferences.reads[.light], .blocked)
    }

    @MainActor func testDismissingTestOrLosingPermissionRejectsLateValues() async throws {
        for leave in [false, true] {
            let source = RegistrationFixture()
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            let meter = phone.environment.meter
            let option = MeterOption(id: UUID(), advertised: nil)
            var permission = true
            var resume: CheckedContinuation<Void, Never>?
            var closed = false
            defer { resume?.resume() }
            meter.discover = { _, found in found(option) }
            phone.environment.source.meterAllowed = { permission }
            phone.environment.source.measure = { _, _, allowed in
                await withCheckedContinuation { resume = $0 }
                XCTAssertFalse(allowed())
                return MeterReading(amount: try XCTUnwrap(Illuminance(lux: 30)),
                                    valid: { true }, close: { closed = true })
            }
            phone.enterSettings()
            meter.scan(phone)
            try await waitForMeter { !meter.options.isEmpty }
            meter.test(option, in: phone)
            try await waitForMeter { resume != nil }
            if leave { phone.leaveSettings() } else { permission = false }
            resume?.resume()
            resume = nil
            try await waitForMeter { closed }
            XCTAssertFalse(meter.testing)
            XCTAssertTrue(meter.options.isEmpty)
            XCTAssertNil(meter.review)
            XCTAssertNil(source.record?.lightSensor)
            XCTAssertNil(source.record?.environment)
            if !leave { phone.leaveSettings() }
        }
    }

    @MainActor func testBusyMeterIsOnlyExplainedLocallyAndPreservesBothSelections() async throws {
        let source = RegistrationFixture()
        let sensor = UUID()
        let registered = source.record?.trust
        source.record?.lightSensor = sensor
        source.record?.preferences.reads[.light] = .ongoing
        source.record?.preferences.recordsEnvironment = false
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let monitor = phone.environment
        monitor.source.brightness = { 63 }
        monitor.source.meterAllowed = { true }
        monitor.source.measure = { id, _, current in
            XCTAssertEqual(id, sensor)
            XCTAssertTrue(current())
            throw MeterIssue.busy
        }
        let reply = try await phone.perform(.lightNow)
        XCTAssertTrue(reply.authorized)
        XCTAssertEqual(Set(reply.payload.keys), ["light_lux", "screen_percent"])
        XCTAssertTrue(reply.payload["light_lux"] is NSNull)
        XCTAssertEqual(reply.payload["screen_percent"] as? Int, 63)
        reply.finish()

        phone.enterSettings()
        defer { phone.leaveSettings() }
        monitor.meter.test(MeterOption(id: sensor, advertised: nil), in: phone)
        try await waitForMeter { !monitor.meter.testing }
        XCTAssertEqual(monitor.meter.failure, .busy)
        XCTAssertNil(monitor.meter.review)
        XCTAssertEqual(source.record?.trust, registered)
        XCTAssertEqual(source.record?.lightSensor, sensor)
        XCTAssertEqual(source.record?.preferences.reads[.light], .ongoing)
        XCTAssertNil(source.record?.environment)
    }

    @MainActor func testCurrentReadingsNeverReuseOldLuxOrLoseScreenOnAMissingSensor() async throws {
        let source = RegistrationFixture()
        let sensor = UUID()
        source.record?.lightSensor = sensor
        source.record?.preferences.reads[.light] = .ongoing
        source.record?.preferences.recordsEnvironment = false
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let monitor = phone.environment
        var instant = ContinuousClock.now
        var permission = true
        var live = true
        var count = 0
        var amount: Double? = 0
        monitor.source.instant = { instant }
        monitor.source.brightness = { nil }
        monitor.source.meterAllowed = { permission }
        monitor.source.measure = { id, seconds, allowed in
            count += 1
            XCTAssertEqual(id, sensor)
            XCTAssertEqual(seconds, 8)
            XCTAssertTrue(allowed())
            guard let amount else { throw MeterIssue.timeout }
            return MeterReading(amount: try XCTUnwrap(Illuminance(lux: amount)),
                                valid: { live && allowed() }, close: {})
        }
        let first = try await phone.perform(.lightNow)
        XCTAssertTrue(first.isProtected && first.authorized)
        XCTAssertEqual(Set(first.payload.keys), ["light_lux", "screen_percent"])
        XCTAssertEqual(first.payload["light_lux"] as? Double, 0)
        XCTAssertTrue(first.payload["screen_percent"] is NSNull)
        live = false
        XCTAssertFalse(first.authorized)
        live = true
        XCTAssertFalse(first.authorized)
        first.finish()
        monitor.source.brightness = { 0 }
        amount = 0.01
        let second = try await phone.perform(.lightNow)
        XCTAssertEqual(second.payload["light_lux"] as? Double, 0.01)
        XCTAssertEqual(second.payload["screen_percent"] as? Int, 0)
        instant = instant.advanced(by: .seconds(8))
        XCTAssertFalse(second.authorized)
        second.finish()
        amount = nil
        monitor.source.brightness = { 71 }
        for granted in [true, false] {
            permission = granted
            let missing = try await phone.perform(.lightNow)
            XCTAssertTrue(missing.authorized)
            XCTAssertEqual(missing.payload["screen_percent"] as? Int, 71)
            XCTAssertTrue(missing.payload["light_lux"] is NSNull)
            missing.finish()
        }
        XCTAssertEqual(count, 3)
        permission = true
        live = false
        amount = 5.67
        let disconnected = try await phone.perform(.lightNow)
        XCTAssertTrue(disconnected.authorized)
        XCTAssertTrue(disconnected.payload["light_lux"] is NSNull)
        XCTAssertEqual(disconnected.payload["screen_percent"] as? Int, 71)
        disconnected.finish()
        XCTAssertNil(source.record?.environment)
        let log = try await phone.perform(.lightLog)
        XCTAssertEqual(Set(log.payload.keys), ["logging"])
        XCTAssertEqual(log.payload["logging"] as? Bool, false)
        log.finish()
    }

    @MainActor func testTenMinuteLogRecoversWithoutBackfillingAndDoesNotShareDeniedLux() async throws {
        let source = RegistrationFixture()
        let sensor = UUID()
        source.record?.lightSensor = sensor
        source.record?.preferences.reads[.light] = .ongoing
        source.record?.preferences.reads[.proximity] = .ongoing
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let monitor = phone.environment
        var now = Date.now
        var instant = ContinuousClock.now
        var permission = true
        var count = 0
        var closed = 0
        monitor.source.now = { now }
        monitor.source.instant = { instant }
        monitor.source.connection = { _ in .disconnected }
        monitor.source.brightness = { 20 }
        monitor.source.meterAllowed = { permission }
        monitor.source.measure = { id, seconds, allowed in
            XCTAssertEqual(id, sensor)
            XCTAssertTrue(allowed())
            XCTAssertEqual(seconds, 1)
            count += 1
            if count == 2 { throw MeterIssue.invalid }
            return MeterReading(amount: try XCTUnwrap(Illuminance(lux: count == 1 ? 0 : 56.78)),
                                valid: allowed, close: { closed += 1 })
        }
        monitor.start(phone)
        for index in 0..<4 {
            let delta = index == 0 ? 60 : 600
            now.addTimeInterval(Double(delta))
            instant = instant.advanced(by: .seconds(delta))
            permission = index != 2
            await monitor.record(phone)
        }
        let rows = try XCTUnwrap(source.record?.environment).rows
        XCTAssertEqual(count, 3)
        XCTAssertEqual(closed, 2)
        XCTAssertEqual(rows.map(\.lightLux), [0, nil, nil, 56.78])
        XCTAssertEqual(rows.map(\.screenPercent), [20, 20, 20, 20])
        XCTAssertEqual(rows.map(\.proximity), [.away, .away, .away, .away])
        let disclosed = try await phone.perform(.lightLog)
        let csv = try XCTUnwrap(disclosed.payload["csv"] as? String)
        XCTAssertEqual(disclosed.payload["count"] as? Int, 4)
        XCTAssertTrue(csv.contains(",0,20\n"))
        XCTAssertTrue(csv.hasSuffix(",56.78,20"))
        XCTAssertFalse(csv.contains(sensor.uuidString))
        XCTAssertFalse(csv.contains("away"))
        permission = false
        XCTAssertFalse(disclosed.authorized)
        permission = true
        XCTAssertFalse(disclosed.authorized)
        disclosed.finish()
        permission = false
        let limited = try await phone.perform(.lightLog)
        let sanitized = try XCTUnwrap(limited.payload["csv"] as? String)
        XCTAssertTrue(limited.authorized)
        XCTAssertTrue(sanitized.split(separator: "\n").dropFirst().allSatisfy { $0.hasSuffix(",,20") })
        limited.finish()
        let nearby = try await phone.perform(.nearbyLog)
        XCTAssertTrue(nearby.authorized)
        XCTAssertTrue(try XCTUnwrap(nearby.payload["csv"] as? String).hasSuffix(",away,"))
        nearby.finish()
        phone.enterSettings()
        phone.setEnvironmentLogging(false)
        phone.setEnvironmentLogging(true)
        phone.leaveSettings()
        XCTAssertNil(source.record?.environment)
        XCTAssertEqual(source.record?.lightSensor, sensor)
    }

    @MainActor func testReplyInFlightCannotSurviveOwnerSourceOrAuthorizationChange() async throws {
        enum Change: CaseIterable { case owner, locked, permission, replaced, readRevoked, foreground }
        for change in Change.allCases {
            let source = RegistrationFixture()
            let sensor = UUID()
            source.record?.lightSensor = sensor
            source.record?.preferences.reads[.light] = .ongoing
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            var permission = true
            var resume: CheckedContinuation<Void, Never>?
            var valid: (@MainActor () -> Bool)?
            var closed = false
            defer { resume?.resume() }
            phone.environment.source.meterAllowed = { permission }
            phone.environment.source.measure = { id, _, current in
                XCTAssertEqual(id, sensor)
                valid = current
                await withCheckedContinuation { resume = $0 }
                return MeterReading(amount: try XCTUnwrap(Illuminance(lux: 12)),
                                    valid: { true }, close: { closed = true })
            }
            let read = Task { @MainActor in try await phone.perform(.lightNow) }
            try await waitForMeter { resume != nil }
            XCTAssertTrue(valid?() == true)
            switch change {
            case .owner: bus.link.owner = "another"
            case .locked: bus.link.vaultAccess = .locked
            case .permission: permission = false
            case .replaced: XCTAssertTrue(phone.commit { $0.lightSensor = UUID() })
            case .readRevoked:
                phone.enterSettings()
                phone.allowPrompts(.light, enabled: false)
                phone.leaveSettings()
            case .foreground: source.foreground = false
            }
            XCTAssertFalse(valid?() == true)
            resume?.resume()
            resume = nil
            do {
                _ = try await read.value
                XCTFail("A cancelled meter request disclosed private data")
            } catch {}
            XCTAssertTrue(closed)
            XCTAssertNil(source.record?.environment)
        }
    }

    @MainActor func testAccessoryAndPhoneConnectionChangesDoNotInvalidateTheOtherField() async throws {
        let source = RegistrationFixture()
        source.record?.lightSensor = UUID()
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        let monitor = phone.environment
        var connection = MeasurementLink.connected(UUID())
        var date = Date.now
        var instant = ContinuousClock.now
        monitor.source.instant = { instant }
        monitor.source.now = { date }
        monitor.source.connection = { _ in connection }
        monitor.source.sample = { _, _, _ in [-30, -31, -29] }
        monitor.source.brightness = { 39 }
        monitor.source.meterAllowed = { true }
        var dropPhone = true
        monitor.source.measure = { _, _, _ in
            if dropPhone { connection = .disconnected }
            return MeterReading(amount: try XCTUnwrap(Illuminance(lux: 27.54)),
                                valid: { dropPhone }, close: {})
        }
        monitor.start(phone)
        await monitor.record(phone)
        dropPhone = false
        date.addTimeInterval(600)
        instant = instant.advanced(by: .seconds(600))
        await monitor.record(phone)
        let rows = try XCTUnwrap(source.record?.environment).rows
        XCTAssertEqual(rows.map(\.lightLux), [27.54, nil])
        XCTAssertEqual(rows.map(\.proximity), [nil, .away])
        XCTAssertEqual(rows.map(\.screenPercent), [39, 39])
    }

    @MainActor func testPendingLogCannotReappearAfterRestartOrReselection() async throws {
        for replace in [true, false] {
            let source = RegistrationFixture()
            let sensor = UUID()
            source.record?.lightSensor = sensor
            let (bus, phone) = source.make()
            defer { withExtendedLifetime(bus) {} }
            let monitor = phone.environment
            var resume: CheckedContinuation<Void, Never>?
            var valid: (@MainActor () -> Bool)?
            var closed = false
            defer { resume?.resume() }
            monitor.source.meterAllowed = { true }
            monitor.source.brightness = { 12 }
            monitor.source.connection = { _ in .disconnected }
            monitor.source.measure = { _, _, allowed in
                valid = allowed
                await withCheckedContinuation { resume = $0 }
                return MeterReading(amount: try XCTUnwrap(Illuminance(lux: 22)),
                                    valid: { true }, close: { closed = true })
            }
            let recording = Task { @MainActor in await monitor.record(phone) }
            try await waitForMeter { resume != nil }
            XCTAssertTrue(valid?() == true)
            phone.enterSettings()
            if replace {
                XCTAssertTrue(phone.commit { $0.lightSensor = UUID() })
                XCTAssertTrue(phone.commit { $0.lightSensor = sensor })
            } else {
                phone.setEnvironmentLogging(false)
                phone.setEnvironmentLogging(true)
            }
            phone.leaveSettings()
            XCTAssertFalse(valid?() == true)
            resume?.resume()
            resume = nil
            await recording.value
            XCTAssertTrue(closed)
            XCTAssertNil(source.record?.environment)
        }
    }

    @MainActor func testForgetReplaysAfterWriteFailureAndPreservesUnrelatedMeasurementsAndGrants() throws {
        let source = RegistrationFixture()
        let sensor = UUID()
        let selectedPhone = source.record?.trust
        source.record?.lightSensor = sensor
        source.record?.preferences.reads[.light] = .ongoing
        source.record?.preferences.reads[.proximity] = .ongoing
        let start = Date.now
        var history = EnvironmentHistory()
        history.record(.init(time: start, lightLux: 12.56, screen: 23, range: .away), now: start)
        source.record?.environment = history
        let (bus, phone) = source.make()
        defer { withExtendedLifetime(bus) {} }
        phone.enterSettings()
        source.failSave = true
        phone.environment.meter.forget(sensor, in: phone)
        XCTAssertFalse(phone.usable)
        XCTAssertNotNil(source.restriction)
        source.failSave = false
        phone.recover(erase: false)
        XCTAssertTrue(phone.usable)
        XCTAssertNil(source.restriction)
        XCTAssertNil(source.record?.lightSensor)
        XCTAssertEqual(source.record?.preferences.reads[.light], .ask)
        XCTAssertEqual(source.record?.preferences.reads[.proximity], .ongoing)
        XCTAssertEqual(source.record?.trust, selectedPhone)
        let row = try XCTUnwrap(source.record?.environment?.rows.first)
        XCTAssertNil(row.lightLux)
        XCTAssertEqual(row.screenPercent, 23)
        XCTAssertEqual(row.proximity, .away)
        phone.leaveSettings()
    }

    @MainActor func testOldRevocationMarkerCannotRemoveAReplacementOrModifyAnotherOwner() throws {
        let old = UUID()
        let replacement = UUID()
        var original = PhoneArchive(owner: "first")
        original.lightSensor = old
        var updated = original
        updated.lightSensor = replacement
        let marker = try XCTUnwrap(PhoneRestriction(from: original, to: updated))
        try marker.apply(to: &updated)
        XCTAssertEqual(updated.lightSensor, replacement)
        var other = PhoneArchive(owner: "second")
        other.lightSensor = old
        XCTAssertThrowsError(try marker.apply(to: &other))
        XCTAssertEqual(other.lightSensor, old)
        try marker.apply(to: &original)
        XCTAssertNil(original.lightSensor)
    }
}
#endif
