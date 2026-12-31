#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

final class LinkChatPhoneRecoveryTests: XCTestCase {
    @MainActor func testForgettingARequiredIPhoneGivesAnAvailableActionWithoutOpeningTheGate() throws {
        let source = RegistrationFixture()
        source.record?.preferences.requiresPhone = true
        let (bus, phone) = source.make()
        phone.enterSettings()
        defer { phone.leaveSettings() }
        XCTAssertNotNil(phone.archive.trust)
        phone.forget()
        XCTAssertNil(phone.archive.trust)
        XCTAssertTrue(phone.archive.preferences.requiresPhone)
        XCTAssertFalse(bus.chatAllowed)
        let revision = bus.chatPermissionRevision
        XCTAssertThrowsError(try bus.chatPermission()) { error in
            guard let reason = error as? RoomFailure else { return XCTFail("Expected a phone restriction") }
            XCTAssertTrue(reason.reason.contains(cabinText("Find an iPhone", "iPhoneを探す", "查找 iPhone", "尋找 iPhone")))
            XCTAssertTrue(reason.reason.contains(cabinText("Require iPhone to talk", "会話にはiPhoneが必要",
                                                        "对话时必须有 iPhone 在附近", "對話時必須有 iPhone 在附近")))
        }
        XCTAssertEqual(bus.chatPermissionRevision, revision)
        XCTAssertFalse(bus.chatAllowed || phone.radio.running || bus.link.sending)
        XCTAssertTrue(source.handoffs.isEmpty)
    }
}
#endif
