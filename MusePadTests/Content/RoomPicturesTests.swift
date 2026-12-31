#if os(iOS)
import AVFoundation
import Dispatch
import ImageIO
import UniformTypeIdentifiers
import WebKit
import XCTest
@testable import MusePad

final class RoomPicturesTests: XCTestCase {
    /// An encoder workspace, a Files source, and the app's archive are separate.
    /// The support directory keeps the test inbox out of the disposable tmp tree.
    private func inbox() throws -> URL {
        let manager = FileManager.default
        let support = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                      appropriateFor: nil, create: true)
        let folder = support.appendingPathComponent("PictureTest-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false,
                                    attributes: [.protectionKey: FileProtectionType.complete])
        addTeardownBlock { try Self.removeAndVerify(folder) }
        var options = URLResourceValues()
        options.isExcludedFromBackup = true
        var directory = folder
        try directory.setResourceValues(options)
        return folder
    }

    private static func removeAndVerify(_ directory: URL) throws {
        let manager = FileManager.default
        do {
            try manager.removeItem(at: directory)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // A concurrent cleanup can finish first. A successful parent
            // listing below must prove absence, including in this case.
        }
        let siblings = try manager.contentsOfDirectory(atPath: directory.deletingLastPathComponent().path)
        guard !siblings.contains(directory.lastPathComponent) else {
            throw RoomFailure("Picture test directory is still present after cleanup")
        }
    }

    func testInboxCleanupRequiresConfirmedAbsenceAndPreservesSiblings() throws {
        let folder = try inbox()
        let child = folder.appendingPathComponent("owned", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let control = folder.appendingPathComponent("kept")
        let data = Data([4, 5, 6])
        try data.write(to: control, options: [.atomic, .completeFileProtection])
        try data.write(to: child.appendingPathComponent("own"), options: [.atomic, .completeFileProtection])
        try Self.removeAndVerify(child)
        try Self.removeAndVerify(child)
        XCTAssertThrowsError(try Self.removeAndVerify(child.appendingPathComponent("no-readable-parent")))
        XCTAssertEqual(try Data(contentsOf: control), data)
    }

    private func png(width: Int = 320, height: Int = 160) throws -> Data {
        try still(.png, width: width, height: height)
    }

    private func still(_ format: UTType, width: Int, height: Int) throws -> Data {
        let bytes = NSMutableData()
        let canvas = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(red: 0.2, green: 0.42, blue: 0.38, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let output = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, format.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, try XCTUnwrap(canvas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        return bytes as Data
    }

    func testStoredPictureUsesScaleBoundAndNeverExceeds4096() async throws {
        let file = try inbox().appendingPathComponent("large.room")
        try png(width: 4_200, height: 2_100).write(to: file, options: [.atomic, .completeFileProtection])
        let big = await RoomPictures.image(file, maximum: Int.max)
        XCTAssertEqual(big?.width, 4_096)
        XCTAssertEqual(big?.height, 2_048)
        let small = await RoomPictures.image(file, maximum: 512)
        XCTAssertEqual(small?.width, 512)
        XCTAssertEqual(small?.height, 256)
    }

    @MainActor
    func testOversizedHeadersKeepCurrentSceneAndWidgetAndAreSafeToRemoveOnRestart() async throws {
        let f = RoomFixture()
        defer { f.close() }
        let original = try png()
        f.source["room.png"] = original
        _ = try await f.command(.background, ["path": "room.png"])
        _ = try await f.command(.save, ["path": "room.png", "name": "sky"])
        let previous = f.model.library
        for (width, height) in [(9_000, 4_500), (1, 40_000_001), (4_294_967_295, 4_294_967_295)] {
            // Only the size declaration is needed. The pixel check precedes all decoding.
            var bytes = original
            for (i, number) in [width, height].enumerated() {
                let offset = 16 + i * 4
                bytes.replaceSubrange(offset..<(offset + 4), with:
                    [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: number >> $0) })
            }
            f.source["bad.png"] = bytes
            XCTAssertThrowsError(try RoomPictures.inspectSiteImages(["nested/image.png": bytes])) { error in
                XCTAssertEqual((error as? RoomFailure)?.reason, SpaceInput.tooLarge.reason)
            }
            for op in [SpaceOperation.background, .save] {
                var args: RoomCommand.Object = ["path": "bad.png"]
                if op == .save { args["name"] = "sky" }
                do {
                    _ = try await f.command(op, args)
                    XCTFail("Oversized picture replaced valid content")
                } catch let error as RoomFailure {
                    XCTAssertEqual(error.reason, SpaceInput.tooLarge.reason)
                }
                XCTAssertEqual(f.model.library, previous)
            }
        }

        let unsafe = try JSONDecoder().decode(SpacePixels.self, from: Data(#"{"width":9000,"height":4500}"#.utf8))
        let bytes = try XCTUnwrap(f.source["bad.png"])
        let old = RoomAsset(.image, bytes: bytes.count, pixels: unsafe)
        let archive = try XCTUnwrap(f.model.archive)
        let file = try archive.stage(bytes, as: old.id)
        try f.model.commit { $0.day = old }
        f.model.retry()
        XCTAssertFalse(f.bus.customScene)
        XCTAssertTrue(f.model.available)
        XCTAssertNotNil(f.bus.contentSettings)
        let picture = await RoomPictures.image(file, maximum: 512)
        XCTAssertNil(picture)
        try f.model.clear("day")
        XCTAssertNil(f.model.library.day)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(f.model.library.panel("sky"), previous.panel("sky"))
    }

    func testOversizedAnimationCanvasesAreRefusedEvenWithAnotherSuffix() throws {
        var gif = Data("GIF89a".utf8)
        gif.append(contentsOf: [255, 255, 255, 255])
        var webp = Data("RIFF".utf8)
        webp.append(contentsOf: [22, 0, 0, 0])
        webp.append(contentsOf: "WEBPVP8X".utf8)
        webp.append(contentsOf: [10, 0, 0, 0, 2, 0, 0, 0, 255, 255, 255, 0, 0, 0])
        for image in [gif, webp] {
            XCTAssertThrowsError(try RoomPictures.inspectSiteImages(["poster.svg": image])) {
                XCTAssertEqual(($0 as? RoomFailure)?.reason, SpaceInput.tooLarge.reason)
            }
        }
    }

    @MainActor
    func testInvalidWidgetImagesKeepCurrentRevisionAndOldUnsafeContentCanBeRemoved() async throws {
        let f = RoomFixture()
        defer { f.close() }
        let home = WidgetFixtureFile("index.html", "<p>空</p>")
        f.source["old.zip"] = WidgetFixtureFile.zip([home])
        _ = try await f.command(.save, ["name": "sky", "path": "old.zip"])
        _ = try await f.command(.show, ["name": "sky", "seconds": 30])
        let prior = f.model.library
        let panel = try XCTUnwrap(prior.panel("sky"))
        let url = try XCTUnwrap(f.model.archive).file(panel.asset)
        let original = try Data(contentsOf: url)

        var large = Data(try png().prefix(24))
        large.replaceSubrange(16..<24, with: Array(repeating: UInt8.max, count: 8))
        let uri = "data:image/png;base64," + large.base64EncodedString()
        let html = Data("<img src='\(uri)'>".utf8)
        f.source["large.htm"] = html
        f.source["file.zip"] = WidgetFixtureFile.zip([home, WidgetFixtureFile("art/a.png", bytes: large)])
        f.source["style.zip"] = WidgetFixtureFile.zip([home, WidgetFixtureFile("art/w.css", "p{background:url(\(uri))}")])
        f.source["huge.json"] = Data("[\"\(uri)\"]".utf8)
        for path in ["large.htm", "file.zip", "style.zip", "huge.json"] {
            do {
                _ = try await f.command(path.hasSuffix("json") ? .refresh : .save, ["name": "sky", "path": path])
                XCTFail("Accepted an oversized image from \(path)")
            } catch let error as RoomFailure {
                XCTAssertEqual(error.reason, SpaceInput.tooLarge.reason, path)
            }
            XCTAssertEqual(f.model.library, prior)
            XCTAssertEqual(f.bus.selectedWidget, "sky")
            XCTAssertEqual(try Data(contentsOf: url), original)
        }

        // Simulate a persisted revision from before inline images were checked.
        let old = try PropertyListEncoder().encode(["files": ["index.html": html]])
        try old.write(to: url, options: [.atomic, .completeFileProtection])
        f.model.retry()
        XCTAssertTrue(f.model.available)
        XCTAssertNotNil(f.bus.contentSettings)
        XCTAssertThrowsError(try WidgetSite.open(at: url, displayMaximum: 896)) {
            XCTAssertEqual(($0 as? RoomFailure)?.reason, SpaceInput.tooLarge.reason)
        }
        _ = try await f.command(.delete, ["name": "sky"])
        XCTAssertNil(f.model.library.panel("sky"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testWidgetImagesRespectDisplayScaleAndKeepOriginalHTMLAndZIPData() throws {
        let wide = try png(width: 4608, height: 288)
        let photo = try still(.jpeg, width: 4608, height: 288)
        let icon = try png(width: 16, height: 16)
        let uri = "data:image/png;base64," + wide.base64EncodedString()
        let html = "<img src='\(uri)'><img src='art/sky.jpg'><img src='ok.png'>"
        let site = try WidgetSite(zip: WidgetFixtureFile.zip([
            WidgetFixtureFile("index.html", html),
            WidgetFixtureFile("art/sky.jpg", bytes: photo),
            WidgetFixtureFile("ok.png", bytes: icon),
            WidgetFixtureFile("style/a.css", "p{background:url(\"\(uri)\")}")
        ]))
        let url = try inbox().appendingPathComponent("panel")
        try site.payload().write(to: url, options: [.atomic, .completeFileProtection])
        for (request, limit) in [(Int.max, 4096), (448, 448)] {
            let display = try WidgetSite.open(at: url, displayMaximum: request)
            let page = try WidgetPage(display, layout: CardLayout([:]))
            let extra = Set(display.files.keys).subtracting(site.files.keys)
            XCTAssertEqual(extra.count, 1)
            let embedded = try XCTUnwrap(extra.first)
            let document = try XCTUnwrap(page.resource(page.home, main: true))
            let markup = String(decoding: document.0, as: UTF8.self)
            XCTAssertTrue(markup.contains("src='/\(embedded)'"))
            XCTAssertFalse(markup.contains("data:image/"))
            let style = try XCTUnwrap(display.files["style/a.css"])
            XCTAssertEqual(String(decoding: style, as: UTF8.self), "p{background:url(\"/\(embedded)\")}")
            for path in [embedded, "art/sky.jpg"] {
                let local = try XCTUnwrap(URL(string: "/" + path, relativeTo: page.home)?.absoluteURL)
                let item = try XCTUnwrap(page.resource(local, main: false))
                XCTAssertEqual(item.1, "image/png")
                let source = try XCTUnwrap(CGImageSourceCreateWithData(item.0 as CFData, nil))
                let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
                XCTAssertEqual(image.width, limit)
                XCTAssertEqual(image.height, limit / 16)
            }
            XCTAssertEqual(display.files["ok.png"], icon)
            XCTAssertEqual(try WidgetSite.open(at: url), site)
        }
        let refreshed = try WidgetSite.open(at: url).replacingData(Data("[1]".utf8))
        XCTAssertEqual(refreshed.files["index.html"], Data(html.utf8))
        XCTAssertEqual(refreshed.files["art/sky.jpg"], photo)
    }

    @MainActor
    func testWebKitRendersValidatedStandaloneImageAndBlocksNewDataURLs() async throws {
        let picture = try png(width: 512, height: 256)
        let uri = "data:image/png;base64," + picture.base64EncodedString()
        let html = Data("""
        <img id="static" src="\(uri)"><img id="dynamic">
        <script>document.getElementById('dynamic').src='data:'+'image/png;base64,\(picture.base64EncodedString())';</script>
        """.utf8)
        let url = try inbox().appendingPathComponent("standalone")
        try WidgetSite(html: html).payload().write(to: url, options: [.atomic, .completeFileProtection])
        let site = try WidgetSite.open(at: url, displayMaximum: 256)
        let layout = try CardLayout([:])
        let panel = SavedPanel(name: "sky", asset: RoomAsset(.html, bytes: html.count), layout: layout,
                               window: nil, words: [], access: WidgetAccess(requesting: []))
        var failed = false
        let sandbox = WidgetSandbox(page: WidgetPage(site, layout: layout), panel: panel,
                                    network: WidgetNetwork(), current: { true }, failure: { failed = true })
        let view = sandbox.open()
        defer { sandbox.stop() }
        let probe = """
        (() => {
          const a = document.getElementById('static'), b = document.getElementById('dynamic');
          return a?.complete && b?.complete && b.src ? [a.naturalWidth,a.naturalHeight,b.naturalWidth].join('|') : '';
        })()
        """
        let deadline = Date().addingTimeInterval(10)
        var result = ""
        while !failed && result.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
            result = (try? await view.evaluateJavaScript(probe)) as? String ?? ""
        }
        XCTAssertFalse(failed)
        XCTAssertEqual(result, "256|128|0")
    }

    func testStillFormatAndDisguisedMovie() async throws {
        let data = try png()
        let image = try await RoomPictures.inspectImage(data, ext: "png", panorama: true)
        XCTAssertEqual(image.pixels?.width, 320)
        do {
            _ = try await RoomPictures.inspectImage(data, ext: "jpeg", panorama: false)
            XCTFail("Rejected input should retain its type")
        } catch is RoomFailure { }
        let url = try inbox().appendingPathComponent("disguised.mp4")
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        do {
            _ = try await RoomPictures.inspectVideo(url, bytes: data, id: UUID())
            XCTFail("A renamed still should not play")
        } catch is RoomFailure { }
    }

    private func writeMovie(at url: URL, moving: Bool) async throws -> Data {
        let work = url.deletingLastPathComponent().appendingPathComponent("encoded-" + UUID().uuidString + ".mp4")
        try await SyntheticMovie(url: work, moving: moving).write()
        let bytes = try Data(contentsOf: work)
        XCTAssertTrue(bytes.dropFirst(4).prefix(4).elementsEqual("ftyp".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try bytes.write(to: url, options: [.atomic, .completeFileProtection])
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        return bytes
    }

    @MainActor
    func testRoomReplacementDuringOneShotUsesLatestActivityAndOwner() async throws {
        let f = RoomFixture()
        defer { f.close() }
        let archive = try XCTUnwrap(f.model.archive)
        let epoch = f.model.epoch
        f.source["day.png"] = try png()
        _ = try await f.command(.background, ["path": "day.png", "time": "night"])
        let old = try XCTUnwrap(f.model.library.night)
        var state = f.bus.conditions
        state.night = true
        state.phase = .music
        f.bus.update(state)
        let actions = ["music", "connect", "speak", "wave"]
        // Exercise selection independently of the video encoder and audio route.
        for name in actions {
            let asset = RoomAsset(.video, bytes: 1, pixels: try SpacePixels(1024, 512, panorama: true))
            _ = try archive.stage(Data([1]), as: asset.id, movie: true)
            try f.model.commit { try $0.putAction(asset, as: name) }
        }
        XCTAssertEqual(f.model.displayedScene, f.model.library.actions["music"])
        _ = try await f.command(.play, ["name": "wave"])
        let request = try XCTUnwrap(f.model.shot)
        let saved = try await f.command(.background, ["path": "day.png"])
        XCTAssertEqual(saved["shown_now"] as? Bool, false)
        XCTAssertNil(f.model.library.night)
        XCTAssertEqual(f.model.displayedScene, request.asset)
        state.phase = .connect
        f.bus.update(state)
        state.phase = .speak
        f.bus.update(state)
        f.model.sceneEnded(request.asset, request: request.id, epoch: epoch, success: true)
        XCTAssertEqual(f.model.displayedScene, f.model.library.actions["speak"])
        for phase in [RoomPhase.music, .connect, .speak] {
            state.phase = phase
            f.bus.update(state)
            _ = try await f.command(.background, ["path": "day.png"])
            XCTAssertEqual(f.model.displayedScene, f.model.library.actions[phase.rawValue])
        }
        state.phase = .idle
        f.bus.update(state)
        f.model.sceneEnded(old, request: nil, epoch: epoch, success: false)
        XCTAssertEqual(f.model.displayedScene, f.model.library.day)
        XCTAssertNotEqual(f.model.displayedScene, old)
        f.change(owner: "replacement")
        f.model.sceneEnded(request.asset, request: request.id, epoch: epoch, success: true)
        XCTAssertNil(f.model.displayedScene)
        XCTAssertFalse(f.bus.customScene)
    }

    @MainActor
    func testSceneCommandsWithInstalledPictureAndMovie() async throws {
        let fixture = RoomFixture()
        defer { fixture.close() }
        let url = try inbox().appendingPathComponent("gesture.mp4")
        fixture.source["interior.png"] = try png()
        let background: RoomCommand.Object = ["path": "interior.png"]
        let night = try await fixture.command(.background, ["path": "interior.png", "time": "night"])
        XCTAssertEqual(night["kind"] as? String, "image")
        XCTAssertTrue(fixture.bus.customScene)
        XCTAssertTrue(fixture.model.library.day == nil && fixture.model.library.night != nil)
        let day = try await fixture.command(.background, background)
        XCTAssertEqual(day["shown_now"] as? Bool, true)
        XCTAssertNil(fixture.model.library.night)
        let saved = try XCTUnwrap(fixture.model.library.day)
        fixture.source["invalid.mp4"] = fixture.source["interior.png"]
        do {
            _ = try await fixture.command(.background, ["path": "invalid.mp4"])
            XCTFail("Rejected media must never become the background")
        } catch is RoomFailure {}
        XCTAssertEqual(fixture.model.library.day, saved)
        let gesture = try await writeMovie(at: url, moving: true)
        fixture.source["gesture.mp4"] = gesture
        let add = try await fixture.command(.add, ["name": "working", "path": "gesture.mp4"])
        XCTAssertEqual(add["saved"] as? String, "think")
        let inventory = try await fixture.command(.inventory)
        XCTAssertEqual(inventory["actions"] as? [String], ["think"])
        let response = try await fixture.command(.play, ["name": "thinking"])
        XCTAssertEqual(response["plays"] as? String, "once")
        XCTAssertGreaterThan(response["seconds"] as? Double ?? 0, 0)
        let first = try XCTUnwrap(fixture.model.shot)
        let epoch = fixture.model.epoch
        var next = fixture.bus.conditions
        next.phase = .think
        fixture.bus.update(next)
        XCTAssertEqual(fixture.model.shot, first)
        _ = try await fixture.command(.play, ["name": "think"])
        let second = try XCTUnwrap(fixture.model.shot)
        XCTAssertNotEqual(first.id, second.id)
        fixture.model.sceneEnded(first.asset, request: first.id, epoch: epoch, success: true)
        XCTAssertEqual(fixture.model.shot, second)
        fixture.model.sceneEnded(second.asset, request: second.id, epoch: epoch, success: true)
        XCTAssertNil(fixture.model.shot)
        XCTAssertEqual(fixture.model.library.loop(phase: fixture.bus.conditions.phase, dark: false), second.asset)
        let clear = try await fixture.command(.clear)
        XCTAssertEqual(clear["scene"] as? String, "avatar")
        XCTAssertFalse(fixture.bus.customScene)
        XCTAssertEqual(fixture.model.library.actions.count, 1)
        let remove = try await fixture.command(.forget, ["name": "think"])
        XCTAssertEqual(remove["removed"] as? Bool, true)
        XCTAssertTrue(fixture.model.library.actions.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), gesture)
        let archive = try XCTUnwrap(fixture.model.archive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.file(second.asset).path))
    }

    /// Reuse the installed, decoded movie and picture to check both
    /// backgrounds and both action variants in the same populated room.
    @MainActor private func checkRejectedMovieReplacements(_ f: RoomFixture) async throws {
        let archive = try XCTUnwrap(f.model.archive)
        let before = f.model.library
        let displayed = f.model.displayedScene
        let copies = try before.assets.map { asset in
            let url = archive.file(asset)
            return (url, try Data(contentsOf: url))
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: f.root.path).sorted()
        let originalDownload = f.bus.download
        defer { f.bus.download = originalDownload }

        // A synthetic EBML header with a WebM document type. Changing the
        // suffix must still take the bounded read and reject the container.
        let header = Data([0x1a, 0x45, 0xdf, 0xa3, 0x87, 0x42, 0x82, 0x84]) +
            Data("webm".utf8) + Data(repeating: 0, count: 16)
        var downloaded = [String]()
        f.bus.download = { path, limit in
            downloaded.append(path)
            XCTAssertEqual(limit, 24 * SpaceInput.mib)
            return header
        }
        try await f.assertRejected(.background, ["path": "day.webm"])
        try await f.assertRejected(.background, ["time": "night", "path": "night.WEBM"])
        try await f.assertRejected(.add, ["name": "wave", "path": "motion.webm"])
        try await f.assertRejected(.add, ["name": "wave-night", "path": "motion.webm"])
        XCTAssertTrue(downloaded.isEmpty)
        try await f.assertRejected(.background, ["path": "renamed.mp4"])
        try await f.assertRejected(.add, ["name": "wave", "path": "renamed.mp4"])
        XCTAssertEqual(downloaded, ["renamed.mp4", "renamed.mp4"])
        XCTAssertNil(f.model.transfer)
        XCTAssertEqual(f.model.displayedScene, displayed)
        XCTAssertEqual(f.model.library, before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.root.path).sorted(), names)
        for (url, bytes) in copies { XCTAssertEqual(try Data(contentsOf: url), bytes) }
    }

    @MainActor func testRegisteredSceneCommandsKeepTheOtherBackgroundAndActionVariant() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2028, month: 5, day: 12, hour: 12)))
        var clock = noon
        let f = RoomFixture(now: { clock })
        defer { f.close() }
        // Reuse a single encoded clip as input. Each saved slot must still
        // be independently removable, even when the incoming bytes match.
        let original = try inbox().appendingPathComponent("wave.mp4")
        let movie = try await writeMovie(at: original, moving: true)
        f.source["wave.mp4"] = movie
        f.source["night.png"] = try png()
        let night: RoomCommand.Object = ["time": "night", "path": "night.png"]
        _ = try await f.command(.background, ["time": "day", "path": "wave.mp4"])
        _ = try await f.command(.background, night)
        for name in ["wave-night", "wave"] {
            _ = try await f.command(.add, ["name": name, "path": "wave.mp4"])
        }
        let day = try XCTUnwrap(f.model.library.day)
        let actions = f.model.library.actions
        let nightAction = try XCTUnwrap(actions["wave-night"])
        try await checkRejectedMovieReplacements(f)
        let daytime = try await f.command(.inventory)
        XCTAssertEqual(daytime["scene"] as? String, "video")
        XCTAssertEqual(daytime["now"] as? String, "day")
        XCTAssertEqual(daytime["day"] as? Bool, true)
        XCTAssertEqual(daytime["night"] as? Bool, true)
        XCTAssertEqual(daytime["actions"] as? [String], ["wave", "wave-night"])
        try await f.assertRejected(.clear, ["time": "twilight"])
        try await f.assertRejected(.clear, ["time": false])
        try await f.assertRejected(.forget, [:])
        try await f.assertRejected(.forget, ["name": "wave/night"])

        clock = try XCTUnwrap(calendar.date(byAdding: .hour, value: 9, to: noon))
        var state = f.bus.conditions
        state.night = true
        f.bus.update(state)
        let evening = try await f.command(.inventory)
        XCTAssertEqual(evening["now"] as? String, "night")
        XCTAssertEqual(evening["scene"] as? String, "image")
        let clearNight = try await f.command(.clear, ["time": "night"])
        XCTAssertEqual(clearNight["removed"] as? String, "night")
        XCTAssertEqual(clearNight["scene"] as? String, "kept")
        f.model.retry()
        XCTAssertEqual(f.model.displayedScene, day)
        XCTAssertEqual(f.model.library.actions, actions)
        let onlyDay = try await f.command(.inventory)
        XCTAssertEqual(onlyDay["now"] as? String, "night")
        XCTAssertEqual(onlyDay["day"] as? Bool, true)
        XCTAssertEqual(onlyDay["night"] as? Bool, false)
        XCTAssertEqual(onlyDay["scene"] as? String, "video")

        _ = try await f.command(.background, night)
        let retained = try XCTUnwrap(f.model.library.night)
        let clearDay = try await f.command(.clear, ["time": "day"])
        XCTAssertEqual(clearDay["removed"] as? String, "day")
        XCTAssertEqual(clearDay["scene"] as? String, "kept")
        f.model.retry()
        XCTAssertEqual(f.model.displayedScene, retained)
        XCTAssertEqual(f.model.library.actions, actions)

        // Nighttime affects playback selection, never the deletion target.
        let removed = try await f.command(.forget, ["name": " WAVE "])
        XCTAssertEqual(removed["removed"] as? Bool, true)
        let absent = try await f.command(.forget, ["name": "wave"])
        XCTAssertEqual(absent["removed"] as? Bool, false)
        f.model.retry()
        let onlyNight = try await f.command(.inventory)
        XCTAssertEqual(onlyNight["day"] as? Bool, false)
        XCTAssertEqual(onlyNight["night"] as? Bool, true)
        XCTAssertEqual(onlyNight["actions"] as? [String], ["wave-night"])
        XCTAssertEqual(f.model.library.night, retained)
        XCTAssertEqual(f.model.library.actions["wave-night"], nightAction)
        let archive = try XCTUnwrap(f.model.archive)
        XCTAssertEqual(try Data(contentsOf: archive.file(nightAction)), movie)

        _ = try await f.command(.add, ["name": "wave", "path": "wave.mp4"])
        let ordinary = try XCTUnwrap(f.model.library.actions["wave"])
        let removedNight = try await f.command(.forget, ["name": "wave-night"])
        XCTAssertEqual(removedNight["removed"] as? Bool, true)
        f.model.retry()
        XCTAssertEqual(f.model.library.night, retained)
        XCTAssertEqual(f.model.library.actions, ["wave": ordinary])
        let all = try await f.command(.clear)
        XCTAssertEqual(all["removed"] as? String, "all")
        let emptyRoom = try await f.command(.inventory)
        XCTAssertEqual(emptyRoom["scene"] as? String, "avatar")
        XCTAssertEqual(emptyRoom["actions"] as? [String], ["wave"])
    }

    @MainActor
    func testRealMotionAndFrozenMovie() async throws {
        let folder = try inbox()
        let moving = folder.appendingPathComponent("moving.mp4")
        let frozen = folder.appendingPathComponent("frozen.mp4")
        let motionBytes = try await writeMovie(at: moving, moving: true)
        let frozenBytes = try await writeMovie(at: frozen, moving: false)
        XCTAssertNotEqual(motionBytes, frozenBytes)

        // Exercise the same bounded copy and inspection as a Files import. AV
        // validation and playback only see the archive's own private copies.
        let fixture = RoomFixture(local: true)
        defer { fixture.close() }
        let archive = try XCTUnwrap(fixture.model.archive)
        let accepted = try await fixture.model.receive(.day, source: .picker(moving))
        XCTAssertEqual(accepted.kind, .video)
        XCTAssertEqual(accepted.pixels?.width, 320)
        XCTAssertEqual(accepted.pixels?.height, 160)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(accepted.duration), 0.5)
        let installed = archive.file(accepted)
        XCTAssertNotEqual(installed, moving)
        XCTAssertEqual(try Data(contentsOf: installed), motionBytes)

        do {
            _ = try await fixture.model.receive(.day, source: .picker(frozen))
            XCTFail("A stationary video must not replace the installed room")
        } catch let error as RoomFailure {
            XCTAssertEqual(error.reason, "Movie has no visible motion")
        }
        XCTAssertEqual(fixture.model.library.day, accepted)
        XCTAssertEqual(try Data(contentsOf: moving), motionBytes)
        XCTAssertEqual(try Data(contentsOf: frozen), frozenBytes)
        XCTAssertEqual(try Data(contentsOf: installed), motionBytes)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
        XCTAssertEqual(remaining.filter { $0.hasSuffix(".mp4") }, [installed.lastPathComponent])

        let silent = try await RoomPictures.silentTrack(installed)
        let video = try await silent.loadTracks(withMediaType: .video)
        let audio = try await silent.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1)
        let source = RoomPictures.movie(installed)
        let tracks = try await source.loadTracks(withMediaType: .video)
        let lane = try XCTUnwrap(tracks.first)
        let formats = try await lane.load(.formatDescriptions)
        XCTAssertFalse(formats.isEmpty)
        XCTAssertTrue(formats.allSatisfy { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264 })
        XCTAssertTrue(audio.isEmpty)
    }
}

/// One second of original H.264 test material. AVFoundation asks for frames on
/// a single serial queue. The writer, readiness callback and watchdog never
/// mutate state from different queues, even when a finish callback arrives late.
private final class SyntheticMovie: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MusePadTests.picture.encoder", qos: .userInitiated)
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let moving: Bool
    private let count = 15
    private var next = 0
    private var finishing = false
    private var continuation: CheckedContinuation<Void, Error>?
    private var deadline = DispatchTime.now()

    init(url: URL, moving: Bool) throws {
        self.moving = moving
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let compression: [String: Any] = [AVVideoAllowFrameReorderingKey: false, AVVideoMaxKeyFrameIntervalKey: 1]
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 160,
            AVVideoCompressionPropertiesKey: compression
        ]
        let track = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        track.expectsMediaDataInRealTime = false
        input = track
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: track,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                         kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 160])
    }

    func write() async throws {
        defer { withExtendedLifetime(self) {} }
        try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
            queue.async {
                self.continuation = result
                guard self.writer.canAdd(self.input) else { self.fail("cannot add track"); return }
                self.writer.add(self.input)
                guard self.writer.startWriting() else { self.fail("start failed"); return }
                self.writer.startSession(atSourceTime: .zero)
                self.deadline = .now() + .seconds(60)
                self.checkProgress()
                self.input.requestMediaDataWhenReady(on: self.queue) { [weak self] in self?.appendReadyFrames() }
            }
        }
    }

    private func checkProgress() {
        queue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
            guard let self, self.continuation != nil else { return }
            if self.writer.status == .failed || self.writer.status == .cancelled {
                self.fail("writer terminated")
            } else if DispatchTime.now() >= self.deadline {
                self.fail("no progress for 60 seconds")
            } else {
                self.checkProgress()
            }
        }
    }

    private func appendReadyFrames() {
        guard continuation != nil, !finishing else { return }
        guard writer.status == .writing else { fail("unexpected writer state"); return }
        while next < count && input.isReadyForMoreMediaData {
            guard let pool = adaptor.pixelBufferPool else { fail("pixel pool unavailable"); return }
            var output: CVPixelBuffer?
            let allocation = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output)
            guard allocation == kCVReturnSuccess, let buffer = output else {
                fail("pixel allocation \(allocation)")
                return
            }
            guard draw(buffer) else { fail("pixel buffer unavailable"); return }
            let stamp = CMTime(value: Int64(next), timescale: 15)
            guard adaptor.append(buffer, withPresentationTime: stamp) else { fail("frame rejected"); return }
            next += 1
            deadline = .now() + .seconds(60)
        }
        guard next == count else { return }
        finishing = true
        writer.endSession(atSourceTime: CMTime(value: Int64(count), timescale: 15))
        input.markAsFinished()
        writer.finishWriting { [weak self] in
            self?.queue.async { [weak self] in
                guard let self, let result = self.continuation else { return }
                guard self.writer.status == .completed else { self.fail("finalization failed"); return }
                self.continuation = nil
                result.resume(returning: ())
            }
        }
    }

    private func draw(_ buffer: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetWidth(buffer) == 320, CVPixelBufferGetHeight(buffer) == 160,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetBytesPerRow(buffer) >= 320 * 4,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
        guard let bytes = CVPixelBufferGetBaseAddress(buffer) else {
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return false
        }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let center = moving ? next * 16 + 32 : 160
        for y in 0..<160 {
            let row = bytes.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
            row.initialize(repeating: 0xff154131, count: 320)
            if abs(y - 80) < 20 {
                row.advanced(by: center - 20).update(repeating: 0xffffffff, count: 41)
            }
        }
        return CVPixelBufferUnlockBaseAddress(buffer, []) == kCVReturnSuccess
    }

    private func fail(_ reason: String) {
        guard let result = continuation else { return }
        continuation = nil
        let phase = finishing ? "finishing" : "writing"
        let variant = moving ? "motion" : "frozen"
        let status = writer.status
        let detail = writer.error.map { error -> String in
            let failure = error as NSError
            return " \(failure.domain) \(failure.code)"
        } ?? ""
        if status == .writing { writer.cancelWriting() }
        result.resume(throwing: RoomFailure(
            "H.264 \(variant), \(phase) \(next)/\(count), status \(status.rawValue): \(reason)\(detail)"
        ))
    }
}
#endif
