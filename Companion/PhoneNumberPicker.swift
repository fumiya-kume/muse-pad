#if os(iOS)
@preconcurrency import Contacts
@preconcurrency import ContactsUI
import SwiftUI

/// The owner taps a single phone property in the system UI. Never request
/// address-book access, retain a CNContact, or read identifiers and names.
struct PhoneNumberPicker: UIViewControllerRepresentable {
    enum Result {
        case cancelled, invalid
        case chosen(String, PhonePerson.Label)
    }

    let complete: (Result) -> Void

    func makeCoordinator() -> Delegate { Delegate(complete) }

    func makeUIViewController(context: Context) -> CNContactPickerViewController {
        makeController(delegate: context.coordinator)
    }

    @MainActor func makeController(delegate: Delegate) -> CNContactPickerViewController {
        let controller = CNContactPickerViewController()
        controller.delegate = delegate
        controller.displayedPropertyKeys = [CNContactPhoneNumbersKey]
        controller.predicateForEnablingContact = NSPredicate(format: "phoneNumbers.@count > 0")
        controller.predicateForSelectionOfContact = NSPredicate(value: false)
        controller.predicateForSelectionOfProperty = NSPredicate(format: "key == %@", CNContactPhoneNumbersKey)
        return controller
    }

    func updateUIViewController(_ uiViewController: CNContactPickerViewController, context: Context) {}

    final class Delegate: NSObject, CNContactPickerDelegate {
        private var callback: ((Result) -> Void)?

        init(_ complete: @escaping (Result) -> Void) { callback = complete }

        private func finish(_ result: Result) {
            let send = callback
            callback = nil
            send?(result)
        }

        func contactPickerDidCancel(_ picker: CNContactPickerViewController) { finish(.cancelled) }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect field: CNContactProperty) {
            receive(key: field.key, value: field.value, label: field.label)
        }

        func receive(key: String, value: Any?, label: String?) {
            guard key == CNContactPhoneNumbersKey, let phone = value as? CNPhoneNumber else {
                finish(.invalid)
                return
            }
            let kind: PhonePerson.Label
            switch label {
            case CNLabelPhoneNumberMobile, CNLabelPhoneNumberiPhone: kind = .mobile
            case CNLabelHome: kind = .home
            case CNLabelWork: kind = .work
            default: kind = .other
            }
            finish(.chosen(phone.stringValue, kind))
        }
    }
}
#endif
