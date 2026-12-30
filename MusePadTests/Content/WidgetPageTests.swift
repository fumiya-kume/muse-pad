import XCTest
@testable import MusePad

final class WidgetPageTests: XCTestCase {
    func testSeparateOriginsAndControlledDocument() throws {
        let text = "<meta name=viewport content='width=300'><meta http-equiv=refresh content='0'><p>風</p>"
        let site = try WidgetSite(html: Data(text.utf8))
        let layout = try CardLayout(["size": "full"])
        let a = WidgetPage(site, layout: layout)
        let b = WidgetPage(site, layout: layout)
        XCTAssertNotEqual(a.home, b.home)
        XCTAssertNil(a.file(b.home))
        XCTAssertNil(a.file(try XCTUnwrap(URL(string: "file:///index.html"))))
        XCTAssertNil(a.file(try XCTUnwrap(URL(string: "https://example.org/index.html"))))
        XCTAssertNil(a.resource(a.home, main: false))
        let rendered = try XCTUnwrap(a.resource(a.home, main: true))
        let document = String(decoding: rendered.0, as: UTF8.self)
        XCTAssertEqual(rendered.1, "text/html")
        XCTAssertTrue(document.contains("風"))
        XCTAssertEqual(document.components(separatedBy: "viewport").count, 2)
        XCTAssertFalse(document.contains("refresh"))
        for directive in ["base-uri", "form-action", "frame-src", "worker-src", "connect-src", "object-src"] {
            XCTAssertTrue(document.contains(directive + " 'none'"))
        }
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(WidgetPage.rules.utf8)))
    }

    func testEmbeddedImageLiteralsBecomeLocalResourcesWithoutChangingAdjacentText() throws {
        let html = """
        <img srcset="DATA:IMAGE/PNG;BASE64,+/8= 1x, data:image/png;base64,%2B%2F8%3D 2x">
        <style>p{background:url(data:image/webp,%00%ff%2B)}</style>
        <img src='data:image/svg+xml,%3Csvg%2F%3E'>
        <p>空</p><script>let prefix = 'data:image/png;base64,'</script>
        """
        var images = [Data]()
        let mapped = WidgetInlineImage.map(Data(html.utf8)) { data, kind in
            images.append(data)
            return "/asset\(images.count).\(kind)"
        }
        XCTAssertEqual(images, [Data([251, 255]), Data([251, 255]), Data([0, 255, 43]), Data("<svg/>".utf8)])
        XCTAssertEqual(String(decoding: mapped, as: UTF8.self), """
        <img srcset="/asset1.png 1x, /asset2.png 2x">
        <style>p{background:url(/asset3.webp)}</style>
        <img src='/asset4.svg'>
        <p>空</p><script>let prefix = 'data:image/png;base64,'</script>
        """)
        let original = Data(html.utf8)
        XCTAssertEqual(WidgetInlineImage.map(original) { _, _ in nil }, original)
        XCTAssertTrue(WidgetPage.policy.components(separatedBy: "; ").contains("img-src muse-panel:"))
        XCTAssertFalse(WidgetPage.rules.contains("data:image/"))
        XCTAssertTrue(WidgetPage.policy.contains("font-src muse-panel: data:"))
    }

    func testEncodedResourceNames() throws {
        let data = ["index.html": Data("<h1>欄</h1>".utf8), "style/main file.css": Data("p{margin:0}".utf8)]
        let bytes = try PropertyListEncoder().encode(["files": data])
        let site = try PropertyListDecoder().decode(WidgetSite.self, from: bytes)
        let page = try WidgetPage(site, layout: CardLayout([:]))
        let base = WidgetPage.scheme + "://" + page.origin + "/"
        let url = try XCTUnwrap(URL(string: base + "style/main%20file.css?v=2"))
        XCTAssertEqual(page.resource(url, main: false)?.1, "text/css")
        for key in ["style%2Fmain%20file.css", "style/%2E%2E/index.html", "../index.html",
                    "style/%252fnot.css", "other.css"] {
            XCTAssertNil(page.file(try XCTUnwrap(URL(string: base + key))))
        }
    }
}
