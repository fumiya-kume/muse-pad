#if os(iOS)
import SwiftUI

/// Install each complete service here once. All callbacks are populated before
/// the first foreground event, including when Link restores a saved enrollment.
@MainActor enum RoomFeatures {
    static func install(in bus: RoomBus) {
        MuseLink().install(in: bus)
        bus.linkAudio.video = MuseVideo(bus: bus)
        MuseMedia.install(in: bus)
        MuseContent().install(in: bus)
        MuseBrowser().install(in: bus)
        MusePhone.install(in: bus)
    }
}
#endif
