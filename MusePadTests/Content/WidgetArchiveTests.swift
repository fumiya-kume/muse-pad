import XCTest
@testable import MusePad
#if canImport(Compression)
import Compression
#endif

private extension Data {
    mutating func zip16(_ number: Int) {
        append(UInt8(truncatingIfNeeded: number))
        append(UInt8(truncatingIfNeeded: number >> 8))
    }

    mutating func zip32(_ number: Int) {
        zip16(number)
        zip16(number >> 16)
    }
}

struct WidgetFixtureFile {
    let path: String
    let body: Data
    var mode = 0x81a4
    var flags = 0
    var corrupted = false
    var payload: Data?
    var length: Int?
    init(_ name: String, _ text: String) {
        path = name
        body = Data(text.utf8)
    }

    init(_ name: String, bytes: Data) {
        path = name
        body = bytes
    }

    // Build the IEEE checksum by a separate byte lookup table for the synthetic records.
    private var crc: Int {
        let table = (0...255).map { byte -> Int in
            var value = byte
            for _ in 0..<8 {
                if value.isMultiple(of: 2) { value >>= 1 } else { value = (value >> 1) ^ 0xedb88320 }
            }
            return value
        }
        var result = 0xffffffff
        for byte in body { result = table[(result ^ Int(byte)) & 255] ^ (result >> 8) }
        return result ^ 0xffffffff ^ (corrupted ? 2 : 0)
    }

    static func zip(_ values: [Self]) -> Data {
        var result = Data()
        var index = Data()
        for item in values {
            let file = item.payload ?? item.body
            let title = Data(item.path.utf8)
            var header = Data()
            header.zip16(20)
            header.zip16(item.flags)
            header.zip16(item.payload == nil ? 0 : 8)
            header.zip32(0)
            var sizes = Data()
            sizes.zip32(item.crc)
            sizes.zip32(file.count)
            sizes.zip32(item.length ?? item.body.count)
            header += sizes
            header.zip16(title.count)
            header.zip16(0)
            index.zip32(0x02014b50)
            index.zip16(0x0314)
            index += header
            index.zip32(0)
            index.zip16(0)
            index.zip32(item.mode << 16)
            index.zip32(result.count)
            index += title
            result.zip32(0x04034b50)
            result += header
            result += title
            result += file
            if item.flags & 8 != 0 {
                result.zip32(0x08074b50)
                result += sizes
            }
        }
        let offset = result.count
        result += index
        result.zip32(0x06054b50)
        result.zip32(0)
        result.zip16(values.count)
        result.zip16(values.count)
        result.zip32(index.count)
        result.zip32(offset)
        result.zip16(0)
        return result
    }
}

final class WidgetArchiveTests: XCTestCase {
    private let home = WidgetFixtureFile("index.html", "<section>朝の予定</section>")

    func testOneRootAndDataOnlyRevision() throws {
        let members = [WidgetFixtureFile("card/index.html", "<p>朝</p><script src='plan.js'></script>"),
                       WidgetFixtureFile("card/plan.js", "fetch('data.json')"),
                       WidgetFixtureFile("card/css/plan.css", "p { color:white }"),
                       WidgetFixtureFile("card/data.json", "[1]")]
        let site = try WidgetSite(zip: WidgetFixtureFile.zip(members))
        let updated = try site.replacingData(Data("[2,3]".utf8))
        XCTAssertEqual(updated.files["plan.js"], site.files["plan.js"])
        XCTAssertEqual(updated.files["css/plan.css"], members[2].body)
        XCTAssertEqual(updated.files["data.json"], Data("[2,3]".utf8))
        XCTAssertEqual(site.files["data.json"], Data("[1]".utf8))
        XCTAssertThrowsError(try site.replacingData(Data("hello".utf8)))
        XCTAssertThrowsError(try site.replacingData(Data(repeating: 0, count: 262_145)))
        let restored = try PropertyListDecoder().decode(WidgetSite.self, from: updated.payload())
        XCTAssertEqual(restored, updated)
    }

    func testMalformedInputsAndLimits() throws {
        var symlink = WidgetFixtureFile("lib/icon", "other")
        symlink.mode = 0xa1ff
        var damaged = home
        damaged.corrupted = true
        var encrypted = home
        encrypted.flags = 1
        var expansion = home
        expansion.payload = Data([0, 1])
        expansion.length = 12 * 1_048_576 + 1
        var descriptor = home
        descriptor.flags = 8
        XCTAssertEqual(try WidgetSite(zip: WidgetFixtureFile.zip([descriptor])).files.count, 1)
        for invalid in [[home, symlink], [damaged], [encrypted], [expansion], [home, home],
                        [home, WidgetFixtureFile("INDEX.html", "")], [WidgetFixtureFile("missing.html", "<p>a")],
                        [home, WidgetFixtureFile("lib", "x"), WidgetFixtureFile("lib/icon.png", "x")],
                        [WidgetFixtureFile("x/sub/index.html", "<p>a")], [home, WidgetFixtureFile("data.json", "null")]] {
            XCTAssertThrowsError(try WidgetSite(zip: WidgetFixtureFile.zip(invalid)))
        }
        for path in ["..", "a//b", "/index.html", "www/../x", "x%2Fy", "x\\y", "a:", "a/#b", "path/./name"] {
            XCTAssertThrowsError(try WidgetSite(zip: WidgetFixtureFile.zip([home, WidgetFixtureFile(path, "xx")])))
        }
        let full = [home] + (0..<99).map { WidgetFixtureFile("entry\($0)", ".") }
        let site = try WidgetSite(zip: WidgetFixtureFile.zip(full))
        XCTAssertEqual(site.files.count, 100)
        XCTAssertThrowsError(try site.replacingData(Data("[]".utf8)))
        XCTAssertThrowsError(try WidgetSite(zip: WidgetFixtureFile.zip(full + [WidgetFixtureFile("excess", "")])))
        let complete = WidgetFixtureFile.zip([home])
        for count in 0..<complete.count { XCTAssertThrowsError(try WidgetSite(zip: complete.prefix(count))) }
        var mismatch = complete
        mismatch[30] ^= 1
        XCTAssertThrowsError(try WidgetSite(zip: mismatch))
        var truncated = complete
        truncated[18] ^= 1
        XCTAssertThrowsError(try WidgetSite(zip: truncated))
    }

    #if canImport(Compression)
    func testRawDeflateAndTrailingBytes() throws {
        var compressed = WidgetFixtureFile("index.html", String(repeating: "<h1>Evening</h1>", count: 48))
        var payload = Data(repeating: 0, count: 1024)
        let size = payload.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Int in
            compressed.body.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                          src.bindMemory(to: UInt8.self).baseAddress!, src.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        XCTAssertGreaterThan(size, 0)
        XCTAssertLessThan(size, compressed.body.count)
        compressed.payload = payload.prefix(size)
        XCTAssertEqual(try WidgetSite(zip: WidgetFixtureFile.zip([compressed])).files["index.html"], compressed.body)
        compressed.payload?.append(0)
        XCTAssertThrowsError(try WidgetSite(zip: WidgetFixtureFile.zip([compressed])))
        compressed.payload = payload.prefix(max(0, size - 1))
        XCTAssertThrowsError(try WidgetSite(zip: WidgetFixtureFile.zip([compressed])))
    }
    #endif
}

#if os(iOS)
import WebKit

extension WidgetArchiveTests {
    @MainActor
    func testSharedRendererFailureCoalescesAndSpacesRestartsWithBoundedBackoff() throws {
        let clock = WidgetRecovery()
        var time = ContinuousClock.Instant.now
        clock.failed("sky", now: time)
        clock.failed("sky", now: time)
        clock.failed("rain", now: time.advanced(by: .milliseconds(50)))
        let first = time.advanced(by: .seconds(2))
        XCTAssertEqual(clock.deadline("sky"), first)
        XCTAssertEqual(clock.deadline("rain"), first)
        XCTAssertFalse(clock.start("sky", now: time.advanced(by: .seconds(1))))
        XCTAssertTrue(clock.start("sky", now: first))
        XCTAssertFalse(clock.start("rain", now: first))
        time = first.advanced(by: .milliseconds(500))
        XCTAssertTrue(clock.start("rain", now: time))
        clock.loaded("rain", now: time)

        for seconds in [4, 8, 16, 32, 64, 128, 256, 512, 600, 600] {
            clock.failed("rain", now: time)
            time = time.advanced(by: .seconds(seconds))
            XCTAssertEqual(clock.deadline("rain"), time)
            XCTAssertTrue(clock.start("rain", now: time))
            clock.loaded("rain", now: time)
        }
        time = time.advanced(by: .seconds(1800))
        clock.failed("rain", now: time)
        XCTAssertEqual(clock.deadline("rain"), time.advanced(by: .seconds(2)))
        clock.keep(["sky"])
        XCTAssertNil(clock.deadline("rain"))
    }

    @MainActor
    func testRendererTerminationRetiresOnlyCurrentViewAndRetriesAFreshLocalOrigin() async throws {
        let f = RoomFixture()
        defer { f.close() }
        f.source["site.html"] = Data("<p>morning</p>".utf8)
        _ = try await f.command(.save, ["name": "sky", "path": "site.html"])
        let saved = try XCTUnwrap(f.model.library.panel("sky"))
        let archive = try XCTUnwrap(f.model.archive)
        let site = try WidgetSite.open(at: archive.file(saved.asset))
        let page = WidgetPage(site, layout: saved.layout)
        let queue = f.model.widgetRecovery
        var failures = 0
        let sandbox = WidgetSandbox(page: page, panel: saved, network: f.model.network,
                                    recovery: queue, current: { true }, failure: { failures += 1 })
        let view = sandbox.open()
        defer { sandbox.stop() }
        let baseline = ContinuousClock.Instant.now
        sandbox.webViewWebContentProcessDidTerminate(view)
        sandbox.webViewWebContentProcessDidTerminate(view)
        let due = try XCTUnwrap(queue.deadline("sky"))
        XCTAssertGreaterThanOrEqual(due, baseline.advanced(by: .seconds(2)))
        XCTAssertEqual(failures, 1)
        XCTAssertNil(view.navigationDelegate)
        XCTAssertNotNil(f.bus.contentSettings)
        try f.model.pin("available")
        XCTAssertEqual(f.bus.memo, "available")
        XCTAssertFalse(queue.start("sky", now: baseline))
        XCTAssertTrue(queue.start("sky", now: due))
        let replacement = WidgetPage(try WidgetSite.open(at: archive.file(saved.asset)), layout: saved.layout)
        XCTAssertNotEqual(page.origin, replacement.origin)
        XCTAssertNil(replacement.resource(page.home, main: true))
        XCTAssertNotNil(replacement.resource(replacement.home, main: true))
        queue.failed("sky", now: due)
        _ = try await f.command(.delete, ["name": "sky"])
        XCTAssertNil(queue.deadline("sky"))
        f.change(owner: "new")
        XCTAssertFalse(f.model.widgetRecovery === queue)
    }

    @MainActor
    func testSilentWidgetAfterSuccessfulLoadNeedsContinuousVisibleFailures() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        var scene: UIWindowScene?
        repeat {
            scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
            if scene != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        let window = UIWindow(windowScene: try XCTUnwrap(scene))
        let host = UIViewController()
        window.rootViewController = host
        window.isHidden = false
        let layout = try CardLayout([:])
        let html = Data("<html><body><p>Morning</p></body></html>".utf8)
        let panel = SavedPanel(name: "sky", asset: RoomAsset(.html, bytes: html.count), layout: layout,
                               window: nil, words: [], access: WidgetAccess(requesting: []))
        let page = WidgetPage(try WidgetSite(html: html), layout: layout)
        let queue = WidgetRecovery()
        var visible = false
        var failures = 0
        let sandbox = WidgetSandbox(page: page, panel: panel, network: WidgetNetwork(), recovery: queue,
                                    monitorVisible: { visible }, current: { true }, failure: { failures += 1 })
        let view = sandbox.open()
        defer { sandbox.stop(); window.isHidden = true }
        view.frame = host.view.bounds
        host.view.addSubview(view)
        window.layoutIfNeeded()
        let limit = ContinuousClock.now.advanced(by: .seconds(20))
        while !sandbox.loaded && failures == 0 && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(sandbox.loaded)
        XCTAssertTrue(RendererHealth.visible(view))
        let start = ContinuousClock.now
        var probes = 0
        for second in 0...110 {
            visible = second < 20 || second >= 65
            sandbox.checkRenderer(now: start.advanced(by: .seconds(second))) { _, _ in probes += 1 }
            if second < 95 { XCTAssertEqual(failures, 0) }
        }
        XCTAssertEqual(probes, 5)
        XCTAssertEqual(failures, 1)
        XCTAssertNil(view.navigationDelegate)
        XCTAssertNotNil(queue.deadline(panel.name))
    }

    @MainActor
    func testOfflineWebKitPage() async throws {
        let html = """
        <html><head><link rel="stylesheet" href="color.css"></head>
        <body><p id="slot">wait</p><img id="shape" src="dot.svg"><script src="paint.js"></script></body></html>
        """
        let script = """
        fetch('data.json').then(response => response.json()).then(items => {
          document.querySelector('#slot').textContent = items[0];
        }).catch(() => { document.querySelector('#slot').textContent = 'blocked'; });
        """
        let site = try WidgetSite(zip: WidgetFixtureFile.zip([
            WidgetFixtureFile("index.html", html), WidgetFixtureFile("paint.js", script),
            WidgetFixtureFile("color.css", "#slot{color:rgb(90,120,150)}"), WidgetFixtureFile("data.json", "[\"空\"]"),
            WidgetFixtureFile("dot.svg", "<svg xmlns='http://www.w3.org/2000/svg' width='8' height='8'><circle r='2'/></svg>")
        ]))
        let layout = try CardLayout([:])
        let panel = SavedPanel(name: "cloud", asset: RoomAsset(.zip, bytes: 150), layout: layout,
                               window: nil, words: [], access: WidgetAccess(requesting: []))
        var interrupted = false
        let sandbox = WidgetSandbox(page: WidgetPage(site, layout: layout), panel: panel,
                                    network: WidgetNetwork(), current: { true }, failure: { interrupted = true })
        let view = sandbox.open()
        defer { sandbox.stop() }
        let probe = """
        (() => {
          const node = document.querySelector('#slot'), image = document.querySelector('#shape');
          if (!node || !image?.complete) return '';
          return [node.textContent, getComputedStyle(node).color, image.naturalWidth,
                  typeof window.WebSocket, typeof window.RTCPeerConnection, typeof window.open].join('|');
        })()
        """
        let deadline = Date().addingTimeInterval(10)
        var result = ""
        while Date() < deadline && !interrupted {
            try await Task.sleep(for: .milliseconds(100))
            result = (try? await view.evaluateJavaScript(probe)) as? String ?? ""
            if result.hasPrefix("空|") { break }
        }
        XCTAssertFalse(interrupted)
        XCTAssertEqual(result, "空|rgb(90, 120, 150)|8|undefined|undefined|undefined")
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        XCTAssertFalse(view.isUserInteractionEnabled)
    }
}
#endif
