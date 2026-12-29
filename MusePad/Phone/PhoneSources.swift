#if os(iOS)
import CallKit
@preconcurrency import Contacts
@preconcurrency import ContactsUI
import SwiftUI
import UIKit

enum PhoneBook {
    enum Permission {
        case undecided, limited, allowed, denied, restricted

        var canLookUp: Bool { self == .limited || self == .allowed }
    }

    static var permission: Permission {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        if #available(iOS 18.0, *), status == .limited { return .limited }
        switch status {
        case .authorized: return .allowed
        case .notDetermined: return .undecided
        case .denied: return .denied
        default: return .restricted
        }
    }

    /// Only a direct Settings action may request system directory access.
    static func request() async {
        guard permission == .undecided else { return }
        _ = try? await CNContactStore().requestAccess(for: .contacts)
    }

    /// Fetch exactly the owner's allowlist. The picker itself never grants
    /// future lookup permission. In limited mode missing people stay absent.
    static func fetch(_ identifiers: Set<String>) async throws -> [PhonePerson] {
        guard permission.canLookUp, !identifiers.isEmpty, identifiers.count <= 32 else {
            throw RoomFailure("Select accessible contacts in Phone settings.")
        }
        let result = try await Task.detached(priority: .userInitiated) {
            let keys: [CNKeyDescriptor] = [
                CNContactIdentifierKey as NSString, CNContactPhoneNumbersKey as NSString,
                CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                CNContactPhoneticFamilyNameKey as NSString, CNContactPhoneticGivenNameKey as NSString
            ]
            let predicate = CNContact.predicateForContacts(withIdentifiers: Array(identifiers))
            let contacts = try CNContactStore().unifiedContacts(matching: predicate, keysToFetch: keys)
            return contacts.compactMap { record -> PhonePerson? in
                guard identifiers.contains(record.identifier) else { return nil }
                return person(record)
            }
        }.value
        try Task.checkCancellation()
        guard permission.canLookUp else { throw RoomFailure("Contact permission changed.") }
        return result
    }

    static func person(_ record: CNContact) -> PhonePerson? {
        guard record.isKeyAvailable(CNContactPhoneNumbersKey), !record.identifier.isEmpty else { return nil }
        let name: String
        if record.areKeysAvailable([CNContactFormatter.descriptorForRequiredKeys(for: .fullName)]) {
            name = CNContactFormatter.string(from: record, style: .fullName) ?? ""
        } else {
            let family = record.isKeyAvailable(CNContactFamilyNameKey) ? record.familyName : ""
            let given = record.isKeyAvailable(CNContactGivenNameKey) ? record.givenName : ""
            name = [family, given].joined(separator: " ").trimmingCharacters(in: .whitespaces)
        }
        let reading: String
        if record.isKeyAvailable(CNContactPhoneticFamilyNameKey), record.isKeyAvailable(CNContactPhoneticGivenNameKey) {
            reading = [record.phoneticFamilyName, record.phoneticGivenName]
                .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        } else { reading = "" }
        let lines = record.phoneNumbers.compactMap { field -> PhonePerson.Line? in
            let type: PhonePerson.Label
            switch field.label {
            case CNLabelPhoneNumberMobile, CNLabelPhoneNumberiPhone: type = .mobile
            case CNLabelHome: type = .home
            case CNLabelWork: type = .work
            default: type = .other
            }
            let source = field.value.stringValue
            guard source.utf8.count <= 256,
                  !source.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            let value = source.trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { return nil }
            return PhonePerson.Line(number: value, kind: type)
        }
        guard !lines.isEmpty else { return nil }
        return PhonePerson(identifier: record.identifier, name: PhoneText.capped(name, bytes: 300),
                           reading: reading.isEmpty ? nil : PhoneText.capped(reading, bytes: 300), numbers: lines)
    }
}

/// A one-off phone picker needs no general Contacts authorization.
struct PhoneContactPicker: UIViewControllerRepresentable {
    let complete: (PhonePerson?) -> Void
    func makeCoordinator() -> Delegate { Delegate(complete) }

    func makeUIViewController(context: Context) -> CNContactPickerViewController {
        let picker = CNContactPickerViewController()
        picker.delegate = context.coordinator
        picker.displayedPropertyKeys = [CNContactPhoneNumbersKey]
        picker.predicateForEnablingContact = NSPredicate(format: "phoneNumbers.@count > 0")
        picker.predicateForSelectionOfContact = NSPredicate(value: true)
        return picker
    }

    func updateUIViewController(_ controller: CNContactPickerViewController, context: Context) {}

    final class Delegate: NSObject, CNContactPickerDelegate {
        private var callback: ((PhonePerson?) -> Void)?
        init(_ complete: @escaping (PhonePerson?) -> Void) { callback = complete }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
            let result = callback
            callback = nil
            result?(PhoneBook.person(contact))
        }

        func contactPickerDidCancel(_ picker: CNContactPickerViewController) {
            let result = callback
            callback = nil
            result?(nil)
        }
    }
}

/// CallKit delivers this delegate on the main queue passed to setDelegate.
@MainActor final class PhoneObserver: NSObject, @preconcurrency CXCallObserverDelegate {
    private let observer = CXCallObserver()
    var changed: (PhoneObservation) -> Void = { _ in }

    func start() { observer.setDelegate(self, queue: .main) }
    var current: [PhoneObservation] { observer.calls.map(Self.read) }

    private static func read(_ call: CXCall) -> PhoneObservation {
        PhoneObservation(id: call.uuid, outgoing: call.isOutgoing, connected: call.hasConnected,
                         held: call.isOnHold, ended: call.hasEnded)
    }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        guard callObserver === observer else { return }
        changed(Self.read(call))
    }
}
#endif
