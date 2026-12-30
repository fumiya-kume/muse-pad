#if os(iOS)
import CallKit
@preconcurrency import Contacts
@preconcurrency import ContactsUI
import Speech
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

@MainActor protocol PhoneCallSource: AnyObject {
    var current: [PhoneObservation] { get }
    func start(_ changed: @escaping (PhoneObservation) -> Void)
    func stop()
}

/// A new observer per verified foreground interval keeps a late callback
/// from an old account out of the next account's call history.
@MainActor final class PhoneObserver: NSObject, PhoneCallSource, @preconcurrency CXCallObserverDelegate {
    private var observer: CXCallObserver?
    private var changed: ((PhoneObservation) -> Void)?

    func start(_ changed: @escaping (PhoneObservation) -> Void) {
        stop()
        self.changed = changed
        let next = CXCallObserver()
        observer = next
        next.setDelegate(self, queue: .main)
    }

    func stop() {
        let old = observer
        observer = nil
        changed = nil
        old?.setDelegate(nil, queue: .main)
    }

    var current: [PhoneObservation] { observer?.calls.map(Self.read) ?? [] }

    private static func read(_ call: CXCall) -> PhoneObservation {
        PhoneObservation(id: call.uuid, outgoing: call.isOutgoing, connected: call.hasConnected,
                         held: call.isOnHold, ended: call.hasEnded)
    }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        guard callObserver === observer else { return }
        changed?(Self.read(call))
    }
}

enum PhoneSpeechPermission: Equatable {
    case undecided, denied, allowed

    static var current: Self {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .notDetermined: return .undecided
        case .authorized: return .allowed
        default: return .denied
        }
    }
}

/// Keep storage and system reads at the boundary. Tests exercise the actual
/// admission, teardown and restoration paths with in-memory sources.
@MainActor struct PhoneDevice {
    let calls: any PhoneCallSource
    let load: @MainActor () throws -> PhoneArchive?
    let save: @MainActor (PhoneArchive) throws -> Void
    let erase: @MainActor () throws -> Void
    let readRestriction: @MainActor () throws -> PhoneRestriction?
    let recordRestriction: @MainActor (PhoneRestriction) throws -> Void
    let clearRestriction: @MainActor () throws -> Void
    let protectedData: @MainActor () -> Bool
    let foreground: @MainActor () -> Bool
    let speechPermission: @MainActor () -> PhoneSpeechPermission
    let requestSpeech: @MainActor () async -> Void
    let supportsSpeech: @MainActor () -> Bool
    let canDial: @MainActor (URL) -> Bool
    let handoff: @MainActor (URL) async -> Bool
    let contacts: @MainActor () -> PhoneBook.Permission
    let fetch: @MainActor (Set<String>) async throws -> [PhonePerson]

    static func current() -> PhoneDevice {
        let storage = NearbyStorage(scope: .iPadOwner)
        return PhoneDevice(calls: PhoneObserver(), load: { try storage.load(PhoneArchive.self) },
                           save: { try storage.save($0) }, erase: { try storage.erase() },
                           readRestriction: { try storage.readRestriction(PhoneRestriction.self) },
                           recordRestriction: { change in
                               try storage.recordRestriction(change) {
                                   try storage.save(PhoneArchive(owner: change.owner))
                               }
                           },
                           clearRestriction: { try storage.clearRestriction() },
                           protectedData: { UIApplication.shared.isProtectedDataAvailable },
                           foreground: { UIApplication.shared.applicationState == .active },
                           speechPermission: { PhoneSpeechPermission.current },
                           requestSpeech: { _ = await AppleListener.permission() },
                           supportsSpeech: { AppleListener.supported() },
                           canDial: { UIApplication.shared.canOpenURL($0) },
                           handoff: { await UIApplication.shared.open($0, options: [:]) },
                           contacts: { PhoneBook.permission }, fetch: { try await PhoneBook.fetch($0) })
    }
}
#endif
