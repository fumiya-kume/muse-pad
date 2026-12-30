#if os(iOS) && DEBUG
import Foundation
import SwiftUI

enum RoomPreviewScene: CaseIterable {
    case day, night, widgets, sample

    var light: CabinLight {
        switch self {
        case .day, .widgets: return .day
        case .night, .sample: return .night
        }
    }

    var time: Date {
        let today = Date()
        return Calendar.autoupdatingCurrent.date(bySettingHour: light == .night ? 21 : 10,
                                                 minute: 8, second: 0, of: today) ?? today
    }
}

/// Room state lives on the preview controller itself. Ignore persistence for
/// the timer, light and switches, even during interactive canvas navigation.
final class RoomPreviewDefaults: UserDefaults {
    static func isolated() -> RoomPreviewDefaults {
        guard let result = RoomPreviewDefaults(suiteName: "MusePad.Preview." + UUID().uuidString) else {
            preconditionFailure("Cannot isolate the preview")
        }
        return result
    }

    var unusedRecord: URL { FileManager.default.temporaryDirectory.appending(path: UUID().uuidString) }
    override func set(_ value: Any?, forKey defaultName: String) {}
    override func set(_ value: Bool, forKey defaultName: String) {}
    override func set(_ value: Int, forKey defaultName: String) {}
}

@MainActor final class RoomPreviewScreen: BrightnessDisplay {
    var brightness: CGFloat = 0.5
}

/// No app scene, registration, foreground service, permission or sheet host.
/// The same RoomSurface used on the iPad observes its own unpaired model.
struct RoomCanvas: View {
    let room: RoomController

    init(_ scene: RoomPreviewScene) {
        room = RoomController(preview: scene)
    }

    var body: some View {
        RoomSurface()
            .environmentObject(room)
            .environmentObject(room.bus)
    }
}

#Preview("Day", traits: .landscapeLeft) { RoomCanvas(.day) }
#Preview("Night", traits: .portrait) { RoomCanvas(.night) }
#Preview("Widget tour", traits: .portrait) { RoomCanvas(.widgets) }
#Preview("Sample chat", traits: .landscapeLeft) { RoomCanvas(.sample) }
#endif
