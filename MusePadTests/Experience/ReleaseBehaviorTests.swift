import Foundation
import XCTest
@testable import MusePad

/// Synthetic metadata only. No session or network request is created.
final class ReleasePaginationTests: XCTestCase {
    private func catalog(_ numbers: ClosedRange<Int>, draft: Bool = false,
                         date: String = "2026-03-12T12:00:00Z") throws -> Data {
        let rows: [[String: Any]] = numbers.map { number in
            ["tag_name": "v\(number)", "published_at": date,
             "draft": draft, "prerelease": false,
             "html_url": ReleaseCatalog.page + "/tag/v\(number)", "body": "Change \(number)"]
        }
        return try JSONSerialization.data(withJSONObject: rows)
    }

    private func relation(_ name: String, _ page: Int) -> String {
        "<\(ReleaseCatalog.endpoint)&page=\(page)>; rel=\"\(name)\""
    }

    func testNoResultUntilAllPagesAreMergedAndSortedNumerically() throws {
        var scan = ReleaseCatalog.Scan()
        XCTAssertEqual(scan.url?.absoluteString, ReleaseCatalog.endpoint)
        let numberRoute = "<https://api.github.com/repositories/123/releases?page=2&per_page=100>; rel=next"
        let first = try catalog(2...101)
        XCTAssertNil(try scan.include(first, link: numberRoute + ", " + relation("last", 3)))
        XCTAssertEqual(scan.remaining, ReleaseCatalog.maximumBytes - first.count)
        XCTAssertEqual(scan.url?.absoluteString, ReleaseCatalog.endpoint + "&page=2")
        XCTAssertNil(try scan.include(catalog(1...1), link: relation("prev", 1) + ", " + relation("next", 3)))
        XCTAssertEqual(scan.url?.absoluteString, ReleaseCatalog.endpoint + "&page=3")
        let all = try XCTUnwrap(scan.include(catalog(102...102), link: relation("first", 1) + ", " + relation("prev", 2)))
        XCTAssertNil(scan.url)
        XCTAssertEqual(all.count, 102)
        let report = ReleaseReport(current: "101", catalog: all)
        XCTAssertEqual(report.status, .newer)
        XCTAssertEqual(report.available?.id, "102.0.0")
        XCTAssertEqual(try ReleaseCatalog.history(all, exact: "v1", since: nil).map(\.id), ["1.0.0"])
        XCTAssertEqual(try ReleaseCatalog.history(all, exact: nil, since: "101").map(\.id), ["102.0.0"])
        XCTAssertThrowsError(try scan.include(first, link: nil))
    }

    func testFullPagesCountUnpublishedEntriesAndRequireEvidenceOfCompletion() throws {
        let full = try catalog(1...100, draft: true)
        XCTAssertThrowsError(try ReleaseCatalog.parse(full))
        var scan = ReleaseCatalog.Scan()
        XCTAssertNil(try scan.include(full, link: nil))
        let all = try XCTUnwrap(scan.include(catalog(101...101), link: nil))
        XCTAssertEqual(all.map(\.id), ["101.0.0"])
        var exact = ReleaseCatalog.Scan()
        XCTAssertNil(try exact.include(catalog(1...100), link: nil))
        XCTAssertEqual(try exact.include(Data("[]".utf8), link: nil)?.count, 100)
        var final = ReleaseCatalog.Scan()
        XCTAssertNil(try final.include(full, link: relation("next", 2) + ", " + relation("last", 2)))
        XCTAssertEqual(try final.include(catalog(101...200), link: relation("prev", 1))?.count, 100)
        XCTAssertNil(final.url)
    }

    func testAmbiguousOrForeignLinksRetireTheLookupWithoutFollowingAddresses() throws {
        let first = try catalog(1...1)
        let next = relation("next", 2)
        for field in ["", "bad", relation("next", 3), relation("next", 1),
                      relation("last", 3), next + ", " + next,
                      next + ", " + relation("last", 1),
                      next + ", " + relation("last", ReleaseCatalog.maximumPages + 1),
                      next.replacingOccurrences(of: "api.github.com", with: "example.invalid"),
                      next.replacingOccurrences(of: "https://", with: "http://"),
                      next.replacingOccurrences(of: "/repos/", with: "/other/"),
                      next.replacingOccurrences(of: "per_page=100", with: "per_page=50"),
                      next.replacingOccurrences(of: "&page=2", with: "&page=2&page=3")] {
            var scan = ReleaseCatalog.Scan()
            XCTAssertThrowsError(try scan.include(first, link: field), field)
            XCTAssertNil(scan.url)
            XCTAssertThrowsError(try scan.include(first, link: nil))
        }
    }

    func testMissingShiftedOrDamagedPagesNeverConfirmTheInstalledVersion() throws {
        let first = try catalog(1...1)
        let next = relation("next", 2) + ", " + relation("last", 2)
        let later = try catalog(2...2)
        let invalid = try catalog(2...2, date: "unknown")
        let oversized = try catalog(2...102)
        for bad in [Data("[]".utf8), Data("[".utf8), first, invalid, oversized] {
            var scan = ReleaseCatalog.Scan()
            XCTAssertNil(try scan.include(first, link: next))
            XCTAssertThrowsError(try scan.include(bad, link: nil))
            XCTAssertNil(scan.url)
        }
        var shifted = ReleaseCatalog.Scan()
        XCTAssertNil(try shifted.include(first, link: next))
        XCTAssertThrowsError(try shifted.include(later, link: relation("next", 3) + ", " + relation("last", 3)))
        var incomplete = ReleaseCatalog.Scan()
        XCTAssertNil(try incomplete.include(first, link: relation("next", 2) + ", " + relation("last", 3)))
        XCTAssertThrowsError(try incomplete.include(later, link: nil))
    }

    func testPagesShareOneByteBudgetAndCannotContinueIndefinitely() throws {
        var full = try catalog(1...1)
        let last = try catalog(2...2)
        full.append(Data(repeating: 32, count: 1_048_576 - full.count - last.count))
        var exact = ReleaseCatalog.Scan()
        XCTAssertNil(try exact.include(full, link: relation("next", 2)))
        XCTAssertEqual(exact.remaining, last.count)
        var overflow = exact
        XCTAssertThrowsError(try overflow.include(last + Data([32]), link: nil))
        XCTAssertNil(overflow.url)
        XCTAssertEqual(try exact.include(last, link: nil)?.count, 2)
        XCTAssertEqual(exact.remaining, 0)
        var limited = ReleaseCatalog.Scan()
        for number in 1..<ReleaseCatalog.maximumPages {
            XCTAssertNil(try limited.include(catalog(number...number), link: relation("next", number + 1)))
        }
        let cap = ReleaseCatalog.maximumPages
        XCTAssertThrowsError(try limited.include(catalog(cap...cap), link: relation("next", cap + 1)))
        XCTAssertNil(limited.url)
    }
}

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

    func testReleaseDisplayPreservesThePublishersDayAcrossLanguagesAndLeavesProtocolDatesAlone() throws {
        let published = "2024-02-29"
        let build = PublishedBuild(version: try XCTUnwrap(CabinVersion("1")), date: published, changes: [])
        let report = ReleaseReport(current: "1", catalog: [build])
        for language in ["en_US", "ja_JP", "zh_Hans_CN", "zh_Hant_TW"] {
            let label = ReleaseCatalog.displayedDate(published, locale: Locale(identifier: language))
            XCTAssertTrue(label.contains("29"), language)
            XCTAssertTrue(label.contains("2024"), language)
            XCTAssertNotEqual(label, published, language)
            XCTAssertEqual(report.update["current_date"] as? String, published)
        }
        for invalid in ["", "2026-02-29", "2025-12", "unavailable"] {
            XCTAssertEqual(ReleaseCatalog.displayedDate(invalid), invalid)
        }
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

extension ReleaseBehaviorTests {
    func testFailureRetriesAfterTenMinutesAndEveryHandoffReportsInstallationOff() throws {
        let launch = Date(timeIntervalSince1970: 1_800_000_000)
        let attempted = launch.addingTimeInterval(180)
        XCTAssertEqual(ReleaseCadence.next(launch: launch, lastAttempt: attempted, failed: true),
                       attempted.addingTimeInterval(600))
        let build = PublishedBuild(version: try XCTUnwrap(CabinVersion("2.1")), date: "2025-06-01", changes: [])
        let report = ReleaseReport(current: "1", catalog: [build])
        for state in [ReleasePageState.idle, .waiting, .opening, .opened, .failed, .cancelled] {
            let request = report.response(installRequested: true, handoff: state)
            let check = report.response(installRequested: false, handoff: state)
            XCTAssertEqual(request["automatic"] as? String, "off")
            XCTAssertEqual(request["installing"] as? Bool, false)
            XCTAssertEqual(check["installing"] as? Bool, false)
            XCTAssertNotEqual(request["note"] as? String, check["note"] as? String)
            XCTAssertEqual(request["available"] as? String, "2.1.0")
            if state != .idle {
                XCTAssertTrue(try XCTUnwrap(request["note"] as? String).contains(state.report))
            }
        }
    }

    func testObservedVersionIsIndependentOfReceiptsThroughOfflineUpdatesRefusalsAndRollback() throws {
        let grant = ReleaseConsent(owner: "unit", last: "1.0", thread: UUID())
        let legacy = try JSONEncoder().encode(grant)
        XCTAssertNil(try LinkWire.object(legacy)["pendingChange"])
        let baseline = try JSONDecoder().decode(ReleaseConsent.self, from: legacy)
        XCTAssertEqual(baseline.observing("v1.0.0"), baseline)
        let rolledBack = baseline.observing("1.1").observing("1.0")
        XCTAssertEqual(rolledBack, baseline)
        XCTAssertNil(rolledBack.submitted("1"))
        let first = try XCTUnwrap(baseline.observing("1.1").submitted("1.1"))
        let offline = first.observing("1.2")
        XCTAssertEqual(offline.last, "1.1")
        XCTAssertEqual(offline.observing("v1.2.0"), offline)
        let next = offline.observing("1.3")
        let restored = try JSONDecoder().decode(ReleaseConsent.self, from: JSONEncoder().encode(next))
        XCTAssertTrue(restored.notice("1.3").contains("(previously 1.2)"))
        XCTAssertTrue(restored.needsNotice(for: "1.3"))
        XCTAssertEqual(restored.thread, grant.thread)
        let attempt = try XCTUnwrap(restored.submitted("1.3"))
        let retry = try XCTUnwrap(restored.recovering("1.3", saved: attempt, failure: LinkFailure.http(429, 90),
                                                    now: .now, uptime: 50))
        XCTAssertEqual(retry.notice("1.3"), restored.notice("1.3"))
        XCTAssertTrue(retry.needsNotice(for: "1.3"))
        let back = retry.observing("1.1")
        XCTAssertEqual(back.retryWait(at: .init(wall: .now, elapsed: 70)), 70)
        XCTAssertNil(back.submitted("1.1"))
        let upgrade = back.observing("1.4")
        XCTAssertTrue(upgrade.notice("1.4").contains("(previously 1.1)"))
        let sent = try XCTUnwrap(upgrade.submitted("1.4"))
        XCTAssertFalse(sent.needsNotice(for: "1.4"))
        XCTAssertNil(sent.observing("1.1").observing("1.4").submitted("1.4"))
    }

    func testReceiptBoundIncludesTheCutoffAndCannotReplayDisplacedOrUnconfirmedVersions() throws {
        typealias Receipts = ReleaseConsent.Receipts
        let limit = Receipts.capacity
        let past = Set((2...(limit + 1)).map { String($0) + ".0.0" })
        let full = Receipts(versions: past, through: nil)
        XCTAssertTrue(full.valid)
        let fresh = ReleaseConsent(owner: "scope", last: "1", thread: UUID(), receipts: full)
        let submitted = try XCTUnwrap(fresh.submitted(String(limit + 2)))
        let history = try XCTUnwrap(submitted.receipts)
        XCTAssertTrue(history.valid)
        XCTAssertEqual(history.versions.count + 1, limit)
        XCTAssertEqual(history.through, "3.0.0")
        XCTAssertFalse(history.versions.contains("2.0.0"))
        XCTAssertFalse(history.versions.contains("3.0.0"))
        let data = try JSONEncoder().encode(history)
        XCTAssertEqual(Set(try LinkWire.object(data).keys), ["versions", "through"])
        let restored = try JSONDecoder().decode(Receipts.self, from: data)
        let next = ReleaseConsent(owner: fresh.owner, last: "0", thread: UUID(), receipts: restored)
        XCTAssertNotEqual(next.thread, fresh.thread)
        XCTAssertNil(next.submitted("1.0"))
        XCTAssertNil(next.submitted("v2"))
        XCTAssertNil(next.submitted("3.0"))
        XCTAssertNil(next.submitted("4"))
        XCTAssertNil(next.submitted(String(limit + 2)))
        let later = try XCTUnwrap(next.submitted(String(limit + 3)))
        XCTAssertEqual(later.receipts?.through, "4.0.0")
        XCTAssertEqual(later.receipts?.versions.count, limit - 1)
        XCTAssertNil(later.submitted("2.0.0"))
        XCTAssertFalse(Receipts(versions: past, through: "1.0.0").valid)
        XCTAssertFalse(Receipts(versions: ["1.0"], through: nil).valid)
        XCTAssertFalse(Receipts(versions: ["1.0.0"], through: "2.0.0").valid)
        XCTAssertFalse(Receipts(versions: ["1.0.0"], through: "invalid").valid)
    }

    func testVersionReceiptSurvivesRollbackAndOlderConsentWithoutAHistory() throws {
        let grant = ReleaseConsent(owner: "unit", last: "1.0", thread: UUID())
        let original = try JSONEncoder().encode(grant)
        XCTAssertNil(try LinkWire.object(original)["announced"])
        let restored = try JSONDecoder().decode(ReleaseConsent.self, from: original)
        XCTAssertFalse(restored.needsNotice(for: "v1.0.0"))
        XCTAssertFalse(restored.needsNotice(for: "other"))
        let first = try XCTUnwrap(restored.submitted("1.1"))
        let later = try XCTUnwrap(first.submitted("1.2"))
        let cold = try JSONDecoder().decode(ReleaseConsent.self, from: JSONEncoder().encode(later))
        XCTAssertNil(cold.submitted("v1.1.0"))
        XCTAssertNil(cold.submitted("1.2"))
        XCTAssertTrue(cold.needsNotice(for: "1.3"))
        XCTAssertEqual(cold.thread, grant.thread)
        XCTAssertFalse(cold.notice("1.3").contains("unit"))
    }
}

extension ReleaseBehaviorTests {
    func testRefusedVersionKeepsRetryAfterAcrossClockCorrectionsAndDeviceRestart() throws {
        let wall = Date(timeIntervalSinceReferenceDate: 500)
        let choice = ReleaseConsent(owner: "local", last: "1", thread: UUID())
        let sent = try XCTUnwrap(choice.submitted("2"))
        let held = try XCTUnwrap(choice.recovering("2", saved: sent, failure: LinkFailure.http(429, 90),
                                                   now: wall, uptime: 50))
        let cold = try JSONDecoder().decode(ReleaseConsent.self, from: JSONEncoder().encode(held))
        for shift in [3600.0, -3600.0] {
            let corrected = wall.addingTimeInterval(shift)
            let resumed = try XCTUnwrap(cold.restored(at: .init(wall: corrected, elapsed: 55)))
            XCTAssertEqual(resumed.retryWait(at: .init(wall: corrected, elapsed: 55)), 85)
            XCTAssertEqual(resumed.retryWait(at: .init(wall: corrected, elapsed: 140)), 0)
            let reboot = try XCTUnwrap(cold.restored(at: .init(wall: corrected, elapsed: 5)))
            XCTAssertEqual(reboot.retryWait(at: .init(wall: corrected, elapsed: 5)), 85)
            XCTAssertEqual(reboot.retryWait(at: .init(wall: corrected, elapsed: 50)), 40)
            XCTAssertEqual(reboot.retryWait(at: .init(wall: corrected, elapsed: 90)), 0)
        }
        let posted = try XCTUnwrap(cold.submitted("2"))
        XCTAssertNil(posted.serviceDelay)
        XCTAssertNil(posted.retryAfter)
        XCTAssertFalse(posted.needsNotice(for: "2"))
    }

    func testCivilOnlyVersionDelayMigratesOnceWithoutChangingAnnouncedVersionsOrDestination() throws {
        let wall = Date(timeIntervalSinceReferenceDate: 500)
        let grant = ReleaseConsent(owner: "local", last: "1", thread: UUID())
        let choice = try XCTUnwrap(grant.submitted("2"))
        let sent = try XCTUnwrap(choice.submitted("3"))
        let held = try XCTUnwrap(choice.recovering("3", saved: sent, failure: LinkFailure.http(429, 90), now: wall))
        let encoded = try JSONEncoder().encode(held)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "serviceDelay")
        let old = try JSONDecoder().decode(ReleaseConsent.self, from: JSONSerialization.data(withJSONObject: legacy))
        for offset in [90.0, 85, -7200] {
            let clock = LinkInstant(wall: wall.addingTimeInterval(offset), elapsed: 1000)
            let migrated = try XCTUnwrap(old.restored(at: clock))
            let seconds = min(3600, 90 - offset)
            XCTAssertEqual(migrated.retryWait(at: clock), seconds)
            let saved = try JSONDecoder().decode(ReleaseConsent.self, from: JSONEncoder().encode(migrated))
            let later = LinkInstant(wall: wall.addingTimeInterval(-86_400), elapsed: 1000 + seconds)
            let resumed = try XCTUnwrap(saved.restored(at: later))
            XCTAssertEqual(resumed.retryWait(at: later), 0)
            XCTAssertEqual(resumed.thread, choice.thread)
            XCTAssertEqual(resumed.owner, choice.owner)
            XCTAssertFalse(resumed.needsNotice(for: "2"))
            XCTAssertTrue(resumed.needsNotice(for: "3"))
        }
        legacy["serviceDelay"] = ["start": -1, "duration": 30]
        let invalid = try JSONDecoder().decode(ReleaseConsent.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(invalid.restored(at: .init(wall: wall, elapsed: 1)))
    }

    func testOnlyACertainRefusalCanUndoTheExactVersionMarkerAndOnlyMissingThreadsRotate() throws {
        let time = Date(timeIntervalSinceReferenceDate: 500)
        let original = ReleaseConsent(owner: "room", last: "1", thread: UUID())
        let grant = try XCTUnwrap(original.submitted("2"))
        let sent = try XCTUnwrap(grant.submitted("3"))
        for code in [400, 403, 404, 410, 413, 422, 429] {
            let failure = LinkFailure.http(code, 90)
            let retry = try XCTUnwrap(grant.recovering("3", saved: sent, failure: failure, now: time))
            XCTAssertEqual(retry.last, "2")
            XCTAssertTrue(retry.needsNotice(for: "3"))
            XCTAssertNil(retry.submitted("2"))
            XCTAssertEqual(retry.thread == grant.thread, code != 404 && code != 410)
            XCTAssertEqual(retry.retryAfter, code == 429 ? time.addingTimeInterval(90) : nil)
            let cold = try JSONDecoder().decode(ReleaseConsent.self, from: JSONEncoder().encode(retry))
            XCTAssertEqual(cold, retry)
            XCTAssertNil(try XCTUnwrap(cold.submitted("3")).retryAfter)
            XCTAssertNil(grant.recovering("3", saved: original, failure: failure, now: time))
            var other = sent
            other.thread = UUID()
            XCTAssertNil(grant.recovering("3", saved: other, failure: failure, now: time))
        }
        for uncertain: LinkFailure in [.uncertain, .timeout, .closed, .refused, .http(408, nil),
                                       .http(409, nil), .http(500, nil), .http(503, 120)] {
            XCTAssertNil(grant.recovering("3", saved: sent, failure: uncertain, now: time))
        }
        let waiting = grant.recovering("3", saved: grant, failure: LinkFailure.http(503, 12), now: time)
        XCTAssertEqual(waiting?.retryAfter, time.addingTimeInterval(30))
        let throttled = grant.recovering("3", saved: sent, failure: LinkFailure.http(429, 6000), now: time)
        XCTAssertEqual(throttled?.retryAfter, time.addingTimeInterval(3600))
    }
}
