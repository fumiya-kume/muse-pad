#if os(iOS) && DEBUG
import SwiftUI
import UIKit
import XCTest
@testable import MusePad

final class RoomPreviewTests: XCTestCase {
    /// Render the same view as the canvas without creating a UIWindow, installing
    /// a device service or storing images on disk.
    @MainActor private func render(_ canvas: RoomCanvas, size: CGSize) throws -> Data {
        let image = ImageRenderer(content: canvas.frame(width: size.width, height: size.height))
        image.scale = 0.25
        let bitmap = try XCTUnwrap(image.uiImage)
        let pixels = try XCTUnwrap(bitmap.cgImage)
        XCTAssertEqual(pixels.width, Int(size.width * image.scale))
        XCTAssertEqual(pixels.height, Int(size.height * image.scale))
        return try XCTUnwrap(bitmap.pngData())
    }

    @MainActor func testDayAndNightUseDistinctArtAndIndependentRealRoomModels() throws {
        let day = RoomCanvas(.day)
        let night = RoomCanvas(.night)
        XCTAssertFalse(day.room.isNight)
        XCTAssertTrue(night.room.isNight)
        XCTAssertFalse(day.room === night.room)
        XCTAssertFalse(day.room.bus === night.room.bus)
        XCTAssertEqual(day.room.bus.panel, .center)
        XCTAssertEqual(night.room.bus.panel, .center)
        XCTAssertEqual(day.room.tour, .off)
        XCTAssertEqual(night.room.tour, .off)
        XCTAssertNotNil(UIImage(named: "Day"))
        XCTAssertNotNil(UIImage(named: "Night"))
        // Keep the clock identical so the scene must account for the difference.
        night.room.now = day.room.now
        let landscape = CGSize(width: 1024, height: 768)
        XCTAssertNotEqual(try render(day, size: landscape), try render(night, size: landscape))
        day.room.timer.choose(17)
        day.room.light = .night
        XCTAssertEqual(day.room.timer.minutes, 17)
        XCTAssertEqual(night.room.timer.minutes, 5)
        let another = RoomCanvas(.day)
        XCTAssertEqual(another.room.timer.minutes, 5)
        XCTAssertFalse(another.room.isNight)
    }

    @MainActor func testPortraitSampleAndTourShareOnlyNavigationBehavior() throws {
        let widgets = RoomCanvas(.widgets)
        let sample = RoomCanvas(.sample)
        XCTAssertEqual(widgets.room.tour, .widgets)
        XCTAssertEqual(widgets.room.bus.panel, .widgets)
        XCTAssertEqual(widgets.room.chosen, NativeCard.today)
        XCTAssertEqual(sample.room.tour, .sample)
        XCTAssertEqual(sample.room.sampleAnswer, 0)
        XCTAssertEqual(sample.room.bus.panel, .chat)
        XCTAssertTrue(sample.room.bus.lines.isEmpty)
        let portrait = CGSize(width: 768, height: 1024)
        XCTAssertNotEqual(try render(widgets, size: portrait), try render(sample, size: portrait))
        widgets.room.sample()
        XCTAssertEqual(widgets.room.bus.panel, .chat)
        XCTAssertNil(widgets.room.sampleAnswer)
        sample.room.move(to: .center)
        XCTAssertEqual(sample.room.tour, .off)
        XCTAssertEqual(widgets.room.tour, .sample)
    }

    @MainActor func testCanvasDoesNotInstallPrivateStorageOrDeviceServices() {
        for scene in RoomPreviewScene.allCases {
            let room = RoomCanvas(scene).room
            let bus = room.bus
            XCTAssertTrue(room.protection.previewOnly)
            XCTAssertFalse(room.protection.authenticatingDeviceOwner)
            XCTAssertFalse(room.foreground)
            XCTAssertTrue(room.local)
            XCTAssertNil(bus.link.owner)
            XCTAssertEqual(bus.link.status, .unpaired)
            XCTAssertTrue(bus.commands.isEmpty)
            XCTAssertTrue(bus.ownerEraseAreas.isEmpty)
            XCTAssertFalse(bus.media.capturing)
            XCTAssertFalse(bus.media.wakeListening)
            XCTAssertNil(bus.startPairing)
            XCTAssertNil(bus.authorizeOwner)
            XCTAssertNil(bus.sendText)
            XCTAssertNil(bus.postDevice)
            XCTAssertNil(bus.voiceNote)
            XCTAssertNil(bus.startCall)
            XCTAssertNil(bus.saveMemo)
            XCTAssertNil(bus.setBrightness)
            XCTAssertEqual(room.displayBrightness.percent, 50)
            room.present(.setup)
            room.present(.settings)
            XCTAssertNil(room.overlay)
        }
        let isolated = RoomPreviewDefaults.isolated()
        let key = UUID().uuidString
        isolated.set("sample", forKey: key)
        isolated.set(17, forKey: key)
        isolated.set(true, forKey: key)
        XCTAssertNil(isolated.object(forKey: key))
    }
}
#endif
