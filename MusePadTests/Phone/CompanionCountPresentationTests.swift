import Foundation
import XCTest
@testable import MusePad

final class CompanionCountPresentationTests: XCTestCase {
    private let start = ContinuousClock.now

    private func request(at instant: ContinuousClock.Instant) throws -> (CompanionCallPause, UUID, UUID) {
        var state = CompanionCallPause()
        state.request()
        let pause = try XCTUnwrap(state.scope)
        state.receive(NearbyFrame(accepted: true, pauseScope: pause, callActivity: false),
                      requested: pause, at: instant)
        state.requestCounts()
        return (state, pause, try XCTUnwrap(state.countScope))
    }

    private func activity(_ id: UUID, _ counts: CompanionCallCounts?) -> NearbyFrame {
        NearbyFrame(accepted: true, pauseScope: id, callActivity: true, callCounts: counts)
    }

    private func show(_ state: CompanionCallPause, on card: UUID, at instant: ContinuousClock.Instant,
                      verified: Bool = true, local: Bool = false) -> CompanionCountPresentation? {
        CompanionCountPresentation(state, card: card, verified: verified, localPriority: local, at: instant)
    }

    func testOneSnapshotPerCardAndOnlyNonemptyRowsInAllFourLanguages() throws {
        let (initial, pause, counts) = try request(at: start)
        var state = initial
        var first = CompanionCallCounts()
        for _ in 0..<2 { first.observe(outgoing: false, connected: false, held: false, ended: false) }
        first.observe(outgoing: true, connected: true, held: false, ended: false)
        first.observe(outgoing: true, connected: true, held: true, ended: false)
        first.observe(outgoing: true, connected: false, held: false, ended: false)
        first.observe(outgoing: false, connected: true, held: false, ended: true)
        state.receive(activity(pause, first), requested: pause, requestedCounts: counts, at: start)
        let card = try XCTUnwrap(state.card(at: start))
        let rows = try XCTUnwrap(show(state, on: card, at: start)).rows
        XCTAssertEqual(rows.map { $0.id }, [.incoming, .connected, .held, .outgoing])
        XCTAssertEqual(rows.map { $0.count }, [2, 1, 1, 1])
        XCTAssertEqual(rows.map { $0.title(in: .english) }, ["Incoming · 2", "Connected · 1", "On hold · 1", "Dialing · 1"])
        XCTAssertEqual(rows.map { $0.title(in: .japanese) }, ["着信中 · 2件", "通話中 · 1件", "保留中 · 1件", "発信中 · 1件"])
        XCTAssertEqual(rows.map { $0.title(in: .simplified) }, ["来电 · 2 通", "通话中 · 1 通", "保留中 · 1 通", "拨号中 · 1 通"])
        XCTAssertEqual(rows.map { $0.title(in: .traditional) }, ["來電 · 2 通", "通話中 · 1 通", "保留中 · 1 通", "撥號中 · 1 通"])

        let now = start.advanced(by: .seconds(1))
        var second = CompanionCallCounts()
        second.observe(outgoing: false, connected: true, held: true, ended: false)
        state.receive(activity(pause, second), requested: pause, requestedCounts: counts, at: now)
        let remaining = try XCTUnwrap(show(state, on: card, at: now)).rows
        XCTAssertEqual(remaining, [.init(id: .held, count: 1)])
        XCTAssertEqual(state.pause, card)
    }

    func testHiddenCardNeverReceivesNewCountsAndLocalCallsAlwaysTakePriority() throws {
        let (initial, pause, counts) = try request(at: start)
        var state = initial
        var sample = CompanionCallCounts()
        sample.observe(outgoing: false, connected: true, held: false, ended: false)
        state.receive(activity(pause, sample), requested: pause, requestedCounts: counts, at: start)
        let first = try XCTUnwrap(state.card(at: start))
        state.hide(first, at: start)
        XCTAssertNil(show(state, on: first, at: start))

        let now = start.advanced(by: .seconds(2))
        sample.observe(outgoing: false, connected: false, held: false, ended: false)
        state.receive(activity(pause, sample), requested: pause, requestedCounts: counts, at: now)
        let second = try XCTUnwrap(state.card(at: now))
        XCTAssertNotEqual(second, first)
        XCTAssertNil(show(state, on: first, at: now))
        XCTAssertNil(show(state, on: second, at: now, local: true))
        XCTAssertNil(show(state, on: second, at: now, verified: false))
        let visible = try XCTUnwrap(show(state, on: second, at: now))
        XCTAssertEqual(visible.rows, [.init(id: .incoming, count: 1), .init(id: .connected, count: 1)])
        XCTAssertNil(show(state, on: second, at: now.advanced(by: NearbyWire.lease)))
        XCTAssertEqual(state.pause, first)
        state.stopCounts(counts)
        XCTAssertNil(show(state, on: second, at: now))
        XCTAssertNil(state.card(at: now))
        XCTAssertEqual(state.pause, first)
        XCTAssertTrue(state.blocking)
    }

    func testIncompleteAuthorizationNeverRendersRowsEvenWithAnActiveCard() throws {
        var sample = CompanionCallCounts()
        sample.observe(outgoing: true, connected: false, held: false, ended: false)
        let replies: [CompanionCallCounts?] = [nil, .waiting, .declined, sample]
        for reply in replies {
            let (initial, pause, counts) = try request(at: start)
            var state = initial
            let sent = reply == sample ? UUID() : counts
            state.receive(activity(pause, reply), requested: pause, requestedCounts: sent, at: start)
            let id = try XCTUnwrap(state.card(at: start))
            XCTAssertNil(show(state, on: id, at: start))
            XCTAssertTrue(state.blocking)
            state.withdraw()
            let manual = try XCTUnwrap(state.manual)
            state.receive(activity(pause, sample), requested: pause, requestedCounts: counts, at: start)
            XCTAssertNil(show(state, on: manual, at: start))
            XCTAssertNil(state.countScope)
            XCTAssertEqual(state.manual, manual)
        }
    }

    #if os(iOS)
    @MainActor func testSavedTrustAndAnAuthorizedSettingsScreenCannotStandInForLiveConsent() throws {
        let source = RegistrationFixture()
        let (room, phone) = source.makePhoneRoom()
        let bus = room.bus
        room.overlay = .settings
        var visible = bus.conditions
        visible.modal = true
        bus.update(visible)
        phone.enterSettings(in: room)
        let settings = try XCTUnwrap(phone.dialSettingsSession)
        XCTAssertNotNil(phone.archive.trust)
        let archive = phone.archive
        let pause = UUID()
        var sample = CompanionCallCounts()
        sample.observe(outgoing: false, connected: false, held: false, ended: false)
        XCTAssertNil(phone.companionCountSettingsSession)
        phone.requestCompanionCounts(pause, settings: settings)
        XCTAssertNil(phone.radio.countRequest(pause))
        XCTAssertNil(phone.radio.requestedCounts)
        phone.radio.pauseReply(activity(pause, sample), pause)
        XCTAssertNil(phone.companionPause.countScope)
        XCTAssertNil(phone.companionCounts(for: pause))
        XCTAssertNil(phone.companionCard)
        XCTAssertFalse(bus.phoneBusy || bus.phoneCardVisible)
        XCTAssertEqual(phone.archive, archive)
        phone.leaveSettings()
    }
    #endif
}
