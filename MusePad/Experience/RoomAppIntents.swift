#if os(iOS)
import AppIntents
import Foundation

/// A shortcut can be invoked by an automation. It can offer a local
/// destination, but cannot act on behalf of a person or return room data.
struct ShowMusePadTimer: AppIntent {
    static let title: LocalizedStringResource = "Show timer controls"
    static let description = IntentDescription("Open MusePad and tap to view the timer. The shortcut does not start or change it.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    static let openAppWhenRun = true

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground }
    #endif

    @MainActor func perform() async throws -> some IntentResult {
        try Task.checkCancellation()
        RoomShortcutEntry.shared.request(.timer)
        return .result()
    }
}

struct ShowMusePadUpdates: AppIntent {
    static let title: LocalizedStringResource = "Show the updates page"
    static let description = IntentDescription("Open MusePad and tap to view Versions and updates. You decide when to check for updates.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    static let openAppWhenRun = true

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground }
    #endif

    @MainActor func perform() async throws -> some IntentResult {
        try Task.checkCancellation()
        RoomShortcutEntry.shared.request(.updates)
        return .result()
    }
}

struct MusePadAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ShowMusePadTimer(),
                    phrases: ["Show the timer in \(.applicationName)"],
                    shortTitle: "Show timer controls", systemImageName: "timer")
        AppShortcut(intent: ShowMusePadUpdates(),
                    phrases: ["Show the updates page in \(.applicationName)"],
                    shortTitle: "Show the updates page", systemImageName: "arrow.triangle.2.circlepath")
    }
}
#endif
