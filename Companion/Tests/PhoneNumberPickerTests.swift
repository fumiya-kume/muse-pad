import Contacts
import ContactsUI
import XCTest
@testable import MusePadPhone

final class PhoneNumberPickerTests: XCTestCase {
    @MainActor func testOnlyAnIndividualPhonePropertyCanBeSelected() {
        let picker = PhoneNumberPicker { _ in XCTFail("Configuring the picker selected a number.") }
        let delegate = picker.makeCoordinator()
        let controller = picker.makeController(delegate: delegate)
        XCTAssertTrue(controller.delegate === delegate)
        XCTAssertEqual(controller.displayedPropertyKeys, [CNContactPhoneNumbersKey])
        let contact = CNMutableContact()
        XCTAssertEqual(controller.predicateForEnablingContact?.evaluate(with: contact), false)
        contact.phoneNumbers = [CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+12025550171"))]
        XCTAssertEqual(controller.predicateForEnablingContact?.evaluate(with: contact), true)
        XCTAssertEqual(controller.predicateForSelectionOfContact?.evaluate(with: contact), false)
        let property = controller.predicateForSelectionOfProperty
        XCTAssertEqual(property?.evaluate(with: ["key": CNContactPhoneNumbersKey]), true)
        XCTAssertEqual(property?.evaluate(with: ["key": CNContactEmailAddressesKey]), false)
    }

    @MainActor func testOnlyNumberAndGeneralLabelAreReturnedOnce() throws {
        let labels: [(String?, PhonePerson.Label)] = [
            (CNLabelPhoneNumberMobile, .mobile), (CNLabelPhoneNumberiPhone, .mobile),
            (CNLabelHome, .home), (CNLabelWork, .work), ("custom", .other), (nil, .other)
        ]
        let phone = CNPhoneNumber(stringValue: "+12025550172")
        for (label, expected) in labels {
            var results = [PhoneNumberPicker.Result]()
            let delegate = PhoneNumberPicker.Delegate { results.append($0) }
            delegate.receive(key: CNContactPhoneNumbersKey, value: phone, label: label)
            delegate.receive(key: CNContactPhoneNumbersKey, value: phone, label: CNLabelWork)
            delegate.contactPickerDidCancel(CNContactPickerViewController())
            XCTAssertEqual(results.count, 1)
            guard case .chosen(let value, let kind) = try XCTUnwrap(results.first) else {
                return XCTFail("Expected the single selected phone property.")
            }
            XCTAssertEqual(value, phone.stringValue)
            XCTAssertEqual(kind, expected)
        }
    }

    @MainActor func testCancellationOrInvalidPropertyRetiresTheCallback() throws {
        let phone = CNPhoneNumber(stringValue: "+12025550173")
        let invalid: [(String, Any?)] = [(CNContactEmailAddressesKey, phone),
                                         (CNContactPhoneNumbersKey, phone.stringValue),
                                         (CNContactPhoneNumbersKey, nil)]
        for (key, value) in invalid {
            var results = [PhoneNumberPicker.Result]()
            let delegate = PhoneNumberPicker.Delegate { results.append($0) }
            delegate.receive(key: key, value: value, label: CNLabelHome)
            delegate.receive(key: CNContactPhoneNumbersKey, value: phone, label: CNLabelHome)
            XCTAssertEqual(results.count, 1)
            guard case .invalid = try XCTUnwrap(results.first) else { return XCTFail("Invalid property accepted.") }
        }
        var results = [PhoneNumberPicker.Result]()
        let delegate = PhoneNumberPicker.Delegate { results.append($0) }
        delegate.contactPickerDidCancel(CNContactPickerViewController())
        delegate.receive(key: CNContactPhoneNumbersKey, value: phone, label: nil)
        XCTAssertEqual(results.count, 1)
        guard case .cancelled = try XCTUnwrap(results.first) else { return XCTFail("Late selection accepted.") }
    }
}
