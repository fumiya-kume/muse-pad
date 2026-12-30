#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

final class PairingStepTests: XCTestCase {
    private func savedToken() -> RoomLinkState {
        var link = RoomLinkState()
        link.vaultAccess = .ready
        link.tokenSuffix = "demo"
        return link
    }

    func testPhoneAndBrowserNoticeAppearsBeforeEveryStartButNotDuringOrAfterPairing() throws {
        var link = savedToken()
        let step = PairingStep.token.continued(in: link)
        XCTAssertNil(PairingStep.token.startNotice(in: link, waiting: false))
        let notice = try XCTUnwrap(step.startNotice(in: link, waiting: false))
        XCTAssertTrue(notice.contains(cabinText("iPhone link", "iPhone連携", "iPhone 连接", "iPhone 連線")))
        XCTAssertTrue(notice.contains(cabinText("phone data in MusePad", "MusePad内の電話データ", "MusePad 中的手机数据", "MusePad 中的手機資料")))
        XCTAssertTrue(notice.contains(cabinText("Shared browser sign-ins", "共有ブラウザのログイン状態", "共享浏览器登录状态", "共享瀏覽器登入狀態")))
        XCTAssertTrue(notice.contains(cabinText("iPhone helper after pairing", "ペアリング後に登録", "配对后，可重新设置", "配對後，可重新設定")))
        XCTAssertFalse(notice.contains("demo"))

        XCTAssertNil(step.startNotice(in: link, waiting: true))
        link.status = .enrolling
        XCTAssertNil(step.startNotice(in: link, waiting: false))
        link.status = .unpaired
        XCTAssertEqual(step.startNotice(in: link, waiting: false), notice)
        link.vaultAccess = .locked
        XCTAssertNil(step.startNotice(in: link, waiting: false))
        link.vaultAccess = .ready
        link.tokenSuffix = nil
        XCTAssertNil(step.startNotice(in: link, waiting: false))
        link = savedToken()
        link.owner = "new"
        for status in [LinkStatus.offline, .reconnecting, .serviceUnavailable, .ready] {
            link.status = status
            XCTAssertEqual(step.resolved(in: link), .controls("new"))
            XCTAssertNil(step.startNotice(in: link, waiting: false))
        }
    }

    func testStoppedPairingAndRetryDoNotAdvanceUntilRegistrationIsVerified() {
        var link = savedToken()
        let discovery = PairingStep.token.continued(in: link)
        XCTAssertEqual(discovery, .bluetooth)
        link.status = .enrolling
        XCTAssertEqual(discovery.resolved(in: link), .bluetooth)
        link.status = .unpaired // manual stop or expiry keeps the saved token
        XCTAssertEqual(discovery.resolved(in: link), .bluetooth)
        link.tokenSuffix = nil
        XCTAssertEqual(discovery.resolved(in: link), .token)
        XCTAssertEqual(PairingStep.token.continued(in: link), .token)

        link = savedToken()
        link.owner = "A"
        XCTAssertEqual(discovery.resolved(in: link), .token)
        link.status = .reconnecting
        XCTAssertEqual(discovery.resolved(in: link), .controls("A"))
    }

    func testKnownOfflineRegistrationKeepsControlsAndFinishUntilOwnerOrVerificationChanges() {
        var link = savedToken()
        link.owner = "A"
        for status in [LinkStatus.ready, .offline, .reconnecting, .serviceUnavailable] {
            link.status = status
            let controls = PairingStep.token.continued(in: link)
            XCTAssertEqual(controls, .controls("A"))
            let complete = controls.continued(in: link)
            XCTAssertEqual(complete, .complete("A"))
            XCTAssertEqual(complete.resolved(in: link), .complete("A"))
            XCTAssertEqual(link.waitingForService, status != .ready)
        }
        link.owner = "B"
        for previous in [PairingStep.controls("A"), .complete("A")] {
            XCTAssertEqual(previous.resolved(in: link), .token)
            XCTAssertEqual(previous.continued(in: link), .token)
        }
        link.owner = "A"
        for status in [LinkStatus.damaged, .unavailable, .unpaired, .enrolling] {
            link.status = status
            XCTAssertEqual(PairingStep.controls("A").continued(in: link), .token)
            XCTAssertEqual(PairingStep.complete("A").resolved(in: link), .token)
        }
        link.status = .ready
        for access in [LinkVaultAccess.checking, .locked, .corrupt] {
            link.vaultAccess = access
            XCTAssertEqual(PairingStep.controls("A").resolved(in: link), .token)
            XCTAssertEqual(PairingStep.complete("A").resolved(in: link), .token)
        }
    }

    @MainActor func testSynchronousRemovalOrRevocationWhileDeferringPasscodeInvalidatesBothPages() throws {
        let suite = "PairingSteps." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for status in [LinkStatus.unpaired, .damaged] {
            let room = RoomController(defaults: defaults, installFeatures: { _, _ in })
            defer { room.phaseChanged(.background, protectedData: true) }
            let bus = room.bus
            room.foreground = true
            bus.passcodeSet = false
            bus.link = savedToken()
            room.present(.setup)
            let session = room.accessSession
            let search = PairingStep.token.continued(in: bus.link)
            bus.link.status = .enrolling
            bus.link.owner = "A"
            bus.link.status = .ready
            room.sync()
            let options = search.resolved(in: bus.link)
            let finish = options.continued(in: bus.link)
            XCTAssertTrue(options.accepts(.controls("A"), in: room, session: session))
            XCTAssertTrue(finish.accepts(.complete("A"), in: room, session: session))

            // The entire reset happens within one actor turn. No observed
            // vault transition or intermediate SwiftUI redraw is required.
            bus.discardOwner()
            bus.link = RoomLinkState()
            bus.link.status = status
            bus.link.vaultAccess = .ready
            room.sync()
            XCTAssertTrue(room.registrationAvailable)
            XCTAssertEqual(room.overlay, .setup)
            XCTAssertNotEqual(room.accessSession, session)
            XCTAssertEqual(options.resolved(in: bus.link), .token)
            XCTAssertEqual(finish.resolved(in: bus.link), .token)
            XCTAssertFalse(options.accepts(.controls("A"), in: room, session: session))
            XCTAssertFalse(finish.accepts(.complete("A"), in: room, session: session))

            // Even a later pairing with the same opaque owner cannot reuse
            // a callback captured from the previous settings sheet.
            bus.link = savedToken()
            bus.link.owner = "A"
            bus.link.status = .ready
            room.sync()
            XCTAssertFalse(finish.accepts(.complete("A"), in: room, session: session))
            let reopened = PairingStep.token.continued(in: bus.link)
            XCTAssertEqual(reopened, .controls("A"))
            XCTAssertTrue(reopened.accepts(.controls("A"), in: room, session: room.accessSession))
            room.closeOverlay()
            bus.discardOwner()
            XCTAssertNil(room.overlay)
        }
    }
}
#endif
