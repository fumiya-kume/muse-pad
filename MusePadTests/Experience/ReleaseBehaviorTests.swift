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

    func testOnlyPublishedVersionsCanBeCurrentAndNoResultClaimsAnInstallation() throws {
        let latest = PublishedBuild(version: try XCTUnwrap(CabinVersion("v2")), date: "2026-06-18", changes: [])
        let previous = PublishedBuild(version: try XCTUnwrap(CabinVersion("1.1")), date: "2025-12-10", changes: [])
        let versions = [latest, previous]
        let current = ReleaseReport(current: "2.0", catalog: versions)
        XCTAssertEqual(current.status, .current)
        XCTAssertEqual(current.update["current_date"] as? String, latest.date)
        XCTAssertTrue(current.update["available"] is NSNull)
        XCTAssertTrue(current.update["available_date"] is NSNull)
        let old = ReleaseReport(current: "1.1.0", catalog: versions)
        XCTAssertEqual(old.status, .newer)
        XCTAssertEqual(old.update["current_date"] as? String, previous.date)
        XCTAssertEqual(old.update["available"] as? String, "2.0.0")
        XCTAssertEqual(old.update["available_date"] as? String, latest.date)
        let development = ReleaseReport(current: "3", catalog: versions)
        let empty = ReleaseReport(current: "2", catalog: [])
        let malformed = ReleaseReport(current: "", catalog: [])
        for report in [development, empty, malformed] {
            XCTAssertEqual(report.status, .unpublished)
            XCTAssertTrue(report.update["current_date"] is NSNull)
            XCTAssertTrue(report.update["available"] is NSNull)
        }
        for report in [current, old, development, empty] {
            XCTAssertEqual(report.update["installing"] as? Bool, false)
            XCTAssertEqual(report.update["automatic"] as? String, "off")
            XCTAssertTrue(JSONSerialization.isValidJSONObject(report.update))
        }
        XCTAssertEqual(ReleaseCatalog.page, "https://github.com/fumiya-kume/muse-pad/releases")
        XCTAssertEqual(ReleaseCatalog.endpoint, "https://api.github.com/repos/fumiya-kume/muse-pad/releases?per_page=100")
    }

    func testReleaseScheduleAndCacheBoundaries() {
        let launch = Date(timeIntervalSinceReferenceDate: 500)
        let first = launch.addingTimeInterval(180)
        XCTAssertEqual(ReleaseCadence.next(launch: launch, lastAttempt: nil), first)
        XCTAssertEqual(ReleaseCadence.next(launch: launch, lastAttempt: first), first.addingTimeInterval(21_600))
        XCTAssertFalse(ReleaseCadence.reuse(completion: nil, now: first))
        XCTAssertFalse(ReleaseCadence.reuse(completion: first, now: launch))
        XCTAssertTrue(ReleaseCadence.reuse(completion: first, now: first.addingTimeInterval(59.9)))
        XCTAssertFalse(ReleaseCadence.reuse(completion: first, now: first.addingTimeInterval(60)))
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
