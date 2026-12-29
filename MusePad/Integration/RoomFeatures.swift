#if os(iOS)
import SwiftUI

/// Install each complete service here once. All callbacks are populated before
/// the first foreground event, including when Link restores a saved enrollment.
@MainActor enum RoomFeatures {
    static func install(in bus: RoomBus) {
        MuseLink().install(in: bus)
        MuseMedia.install(in: bus)
    }
}
#endif
