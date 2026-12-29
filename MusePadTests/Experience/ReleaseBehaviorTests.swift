import Foundation
import XCTest
@testable import MusePad

final class ReleaseBehaviorTests: XCTestCase {
    func testCatalogAcceptsPublishedSameProductOnlyAndSortsNumerically() throws {
        func entry(_ version: String, draft: Bool = false, beta: Bool = false,
                   route: String = ReleaseCatalog.page) -> [String: Any] {
            [
                "tag_name": version, "published_at": "2025-02-20T12:00:00Z",
                "draft": draft, "prerelease": beta, "html_url": route + "/tag/" + version,
                "body": "One fix\nAnother improvement"
            ]
        }
        let bytes = try JSONSerialization.data(withJSONObject: [
            entry("v1.2.0"), entry("v1.10.0"), entry("1.2.0"), entry("v2.0.0", draft: true),
            entry("9.9", beta: true), entry("v900", route: "https://example.invalid/releases")
        ])
        let builds = try ReleaseCatalog.parse(bytes)
        XCTAssertEqual(builds.map(\.id), ["1.10.0", "1.2.0"])
        XCTAssertEqual(builds[0].date, "2025-02-20")
        XCTAssertEqual(builds[0].changes.count, 2)
        XCTAssertEqual(try ReleaseCatalog.history(builds, exact: nil, since: "1.2").map(\.id), ["1.10.0"])
        XCTAssertEqual(try ReleaseCatalog.history(builds, exact: "v1.2", since: nil).map(\.id), ["1.2.0"])
        XCTAssertThrowsError(try ReleaseCatalog.history(builds, exact: "next", since: nil))
        XCTAssertThrowsError(try ReleaseCatalog.history(builds, exact: nil, since: "2.0"))
    }

    func testRejectsMalformedReleaseDataWithoutReportingCurrent() {
        for invalid in ["", "v", "1.2.", "-1", "1.0+test", "0.1.2.3", "1.0002", "１.２"] {
            XCTAssertNil(CabinVersion(invalid))
        }
        XCTAssertThrowsError(try ReleaseCatalog.parse(Data("{".utf8)))
        XCTAssertThrowsError(try ReleaseCatalog.parse(Data(repeating: 32, count: 1_048_577)))
    }

    func testBrightnessRequiresWholeNumberAndHasRecoverableMinimum() throws {
        XCTAssertEqual(try CabinPercentage.parse(0), 0)
        XCTAssertEqual(try CabinPercentage.parse(100.0), 100)
        for bad in [true as Any, 1.1, -1, 101, "48", NSNull(), Double.nan] {
            XCTAssertThrowsError(try CabinPercentage.parse(bad))
        }
        XCTAssertEqual(CabinPercentage.level(0), 1)
        XCTAssertEqual(CabinPercentage.level(100), 255)
    }
}
