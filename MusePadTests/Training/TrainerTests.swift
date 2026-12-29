import Foundation
import XCTest
@testable import MusePad
#if canImport(CryptoKit)
import CryptoKit
#endif

final class TrainerTests: XCTestCase {
    private func label() throws -> WakeLabel {
        try XCTUnwrap(WakeLabel("そらのこえ", reading: "そらの こえ"))
    }

    private func receipt(_ changes: [String: Any] = [:]) throws -> Data {
        var fields: [String: Any] = [
            "version": "musepad-1", "extractor": "musepad-mel-1", "destination": "paired-vm",
            "python": [3, 12], "disk_mb": 3000, "memory_mb": 1500, "self_test": true, "checked_at": 10000
        ]
        fields.merge(changes, uniquingKeysWith: { _, new in new })
        return try JSONSerialization.data(withJSONObject: fields)
    }

    func testLocalPreflightBindingResourcesAndClock() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let data = try receipt()
        let status = try TrainerPreflight.verify(data, destination: .pairedVM, now: now)
        XCTAssertEqual(status.destination, .pairedVM)
        XCTAssertTrue(status.isCurrent(now: now.addingTimeInterval(3_600)))
        XCTAssertFalse(status.isCurrent(now: now.addingTimeInterval(3_601)))
        XCTAssertTrue(status.isCurrent(now: now.addingTimeInterval(-60)))
        XCTAssertThrowsError(try TrainerPreflight.verify(data, destination: .ownerComputer, now: now))
        let invalid: [[String: Any]] = [
            ["version": "other"], ["extractor": "other"], ["python": [3, 9]], ["python": [3, 15]],
            ["python": [4, 12]], ["disk_mb": 2999], ["memory_mb": 1499], ["self_test": false],
            ["checked_at": 6_399], ["checked_at": 10_061], ["self_test": 1], ["python": [true, 11]]
        ]
        for change in invalid {
            let bad = try receipt(change)
            XCTAssertThrowsError(try TrainerPreflight.verify(bad, destination: .pairedVM, now: now))
        }
        var duplicated = Data("{\"version\":\"musepad-1\",".utf8)
        duplicated.append(data.dropFirst())
        XCTAssertThrowsError(try TrainerPreflight.verify(duplicated, destination: .pairedVM, now: now))
    }

    func testCaptureOrderAndNaming() {
        let plan = TrainerLine.plan
        XCTAssertEqual(plan.count, 25)
        XCTAssertTrue(plan.prefix(13).allSatisfy { !$0.far })
        XCTAssertTrue(plan.suffix(12).allSatisfy { $0.far })
        for group in TrainerLine.Group.allCases {
            let lines = plan.filter { $0.group == group }
            XCTAssertEqual(lines.map(\.number), Array(1...(group == .talk ? 5 : 10)))
        }
        XCTAssertEqual(plan[0].path, "word/01.wav")
        XCTAssertEqual(plan[17].path, "word/10.wav")
        XCTAssertEqual(plan[22].path, "sentences/10.wav")
        XCTAssertEqual(plan[24].path, "talk/05.wav")
        XCTAssertEqual(TrainerArchive.filename, "wake-word-voice.zip")
        XCTAssertEqual(TrainerArchive.mimeType, "application/zip")
        for japanese in [true, false] {
            let requests = plan.filter { $0.group == .sentences }.map {
                $0.prompt(phrase: "そらのこえ", japanese: japanese)
            }
            XCTAssertEqual(Set(requests).count, 5)
            XCTAssertTrue(requests.allSatisfy { $0.hasPrefix("そらのこえ") })
        }
    }

    func testIndependentReferenceAndFeatureInputLimits() throws {
        XCTAssertTrue(TrainerFeatures.verified)
        let rows = (1...76).map { [Double](repeating: Double($0), count: 32) }
        let expected = [74.5, 66.5, 30.5].flatMap { [Double](repeating: $0, count: 32) }
        XCTAssertEqual(TrainerFeatures.embedding(rows), expected)
        XCTAssertNil(TrainerFeatures.embedding(Array(rows.dropLast())))
        var bad = rows
        bad[2][7] = .nan
        XCTAssertNil(TrainerFeatures.embedding(bad))
        bad[2] = []
        XCTAssertNil(TrainerFeatures.embedding(bad))
        XCTAssertTrue(TrainerFeatures.mel([1]).isEmpty)
        let dc = [Int16](repeating: 950, count: 480)
        XCTAssertEqual(TrainerFeatures.sample16(dc[...]), [Int16](repeating: 950, count: 320))
    }

    func testWarmupRequiresContiguousFramesAndRealStride() {
        var stream = TrainerFeatureStream()
        let quiet = [Int16](repeating: 0, count: 320)
        for _ in 1...135 { XCTAssertNil(stream.append(quiet)) }
        XCTAssertEqual(stream.append(quiet)?.count, 1536)
        for _ in 1...3 { XCTAssertNil(stream.append(quiet)) }
        XCTAssertEqual(stream.append(quiet)?.count, 1536)
        XCTAssertNil(stream.append([]))
        for _ in 1...135 { XCTAssertNil(stream.append(quiet)) }
        XCTAssertNotNil(stream.append(quiet))
    }

    func testConsecutiveThresholdAndCooldown() {
        var gate = TrainerDecision()
        func advance(_ score: Double, _ count: Int = 2) -> Bool {
            gate.step(score: score, threshold: 0.61, inARow: count)
        }
        XCTAssertFalse(advance(0.8))
        XCTAssertFalse(advance(.nan))
        XCTAssertFalse(advance(0.8))
        XCTAssertFalse(advance(0.60))
        XCTAssertFalse(advance(0.61))
        XCTAssertTrue(advance(0.61))
        for _ in 1...24 { XCTAssertFalse(advance(1.0, 1)) }
        XCTAssertTrue(advance(1.0, 1))
    }

    private func tone(_ frequency: Int) -> [Int16] {
        let period = Double(24_000) / Double(frequency)
        return (0..<480).map { Int16(4_800 * sin(2 * Double.pi * Double($0) / period)) }
    }

    private func clips() -> [Data] {
        let wake = VoicePCM.bytes(Array(repeating: tone(1_000), count: 30).flatMap { $0 })
        let other = VoicePCM.bytes(Array(repeating: tone(250), count: 30).flatMap { $0 })
        return TrainerLine.plan.map { $0.group == .talk ? other : wake }
    }

    #if canImport(zlib)
    func testStoredZipHasExactlyBoundedWavesAndMetadata() throws {
        let recordings = clips()
        let data = try TrainerArchive.make(label: label(), recordings: recordings)
        XCTAssertLessThanOrEqual(data.count, 2 * 1024 * 1024)
        func little(_ offset: Int, width: Int = 4) -> Int {
            var value = 0
            for i in 0..<width { value += Int(data[offset + i]) << (i * 8) }
            return value
        }
        var cursor = 0
        let names = ["about.json"] + TrainerLine.plan.map(\.path)
        for name in names {
            XCTAssertEqual(little(cursor), 0x04034b50)
            XCTAssertEqual(little(cursor + 8, width: 2), 0)
            let size = little(cursor + 18)
            XCTAssertEqual(little(cursor + 22), size)
            XCTAssertEqual(little(cursor + 26, width: 2), name.utf8.count)
            XCTAssertEqual(little(cursor + 28, width: 2), 0)
            cursor += 30
            XCTAssertEqual(Data(data[cursor..<(cursor + name.utf8.count)]), Data(name.utf8))
            cursor += name.utf8.count
            if name == "about.json" {
                let bytes = Data(data[cursor..<(cursor + size)])
                let about = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                XCTAssertEqual(Set(about.keys), ["phrase", "reading", "version"])
                XCTAssertEqual(about["phrase"] as? String, "そらのこえ")
                XCTAssertEqual(about["reading"] as? String, "そらの こえ")
                XCTAssertEqual(about["version"] as? Int, 1)
            } else {
                XCTAssertEqual(size, 44 + 30 * 640)
                XCTAssertEqual(little(cursor), 0x46464952)
                XCTAssertEqual(little(cursor + 20, width: 2), 1)
                XCTAssertEqual(little(cursor + 22, width: 2), 1)
                XCTAssertEqual(little(cursor + 24), 16_000)
                XCTAssertEqual(little(cursor + 34, width: 2), 16)
                XCTAssertEqual(little(cursor + 40), size - 44)
            }
            cursor += size
        }
        XCTAssertEqual(little(cursor), 0x02014b50)
        XCTAssertEqual(little(data.count - 22), 0x06054b50)
        XCTAssertEqual(little(data.count - 12, width: 2), 26)
        XCTAssertEqual(little(data.count - 6), cursor)
    }

    func testIncompleteSilentClippedAndMalformedSamples() throws {
        var recordings = clips()
        let name = try label()
        XCTAssertThrowsError(try TrainerArchive.make(label: name, recordings: Array(recordings.dropLast())))
        for bad in [Data(count: 16_798), Data(count: 16_801), Data(count: 120_002),
                    Data(count: 20_000), VoicePCM.bytes([Int16](repeating: .min, count: 10_000))] {
            recordings[0] = bad
            XCTAssertThrowsError(try TrainerArchive.make(label: name, recordings: recordings))
        }
    }
    #endif

    /// Small analytical detector used in Xcode even without the Python process.
    /// It only measures one band four feature steps behind the latest input.
    private func specimen(digest: String = String(repeating: "0", count: 64),
                          weight: Float = 15, bias: Float = -2.5,
                          changes: [String: Any] = [:]) throws -> Data {
        let layout: [[Any]] = [
            ["b2", 1], ["scale", 1536], ["w2", 1], ["w1", 1536], ["mean", 1536], ["b1", 1]
        ]
        var fields: [String: Any] = [
            "version": 1, "steps": 16, "size": 96, "hidden": 1, "in_a_row": 2,
            "trainer": "musepad-1", "extractor": "musepad-mel-1", "sample_sha256": digest,
            "phrase": "そらのこえ", "reading": "そらの こえ", "blocks": layout,
            "thresholds": ["low": 0.82, "default": 0.68, "high": 0.52]
        ]
        fields.merge(changes, uniquingKeysWith: { _, new in new })
        let json = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        var data = Data("MRWAKE1\n".utf8)
        func append(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(UInt32(json.count))
        data.append(json)
        append(bias.bitPattern)
        for _ in 0..<1537 { append(Float(1).bitPattern) }
        for i in 0..<1536 { append(i == 11 * 96 + 14 ? weight.bitPattern : 0) }
        for _ in 0..<1537 { append(0) }
        return data
    }

    func testBlockOrderDimensionsAndFiniteChronologicalScores() throws {
        let model = try TrainerModel(specimen(), label: label())
        XCTAssertEqual(model.threshold(.low), 0.82)
        XCTAssertEqual(model.threshold(.normal), 0.68)
        XCTAssertEqual(model.threshold(.high), 0.52)
        XCTAssertEqual(model.inARow, 2)
        var window = [Double](repeating: 0, count: 1536)
        XCTAssertEqual(try XCTUnwrap(model.score(window)), 0.0758581800, accuracy: 1e-8)
        window[11 * 96 + 14] = 0.2
        XCTAssertEqual(try XCTUnwrap(model.score(window)), 0.6224593312, accuracy: 1e-8)
        window[2] = .infinity
        XCTAssertNil(model.score(window))
        XCTAssertNil(model.score([0]))
    }

    func testMalformedAndIncompatibleFilesAreRefused() throws {
        let name = try label()
        let invalid: [[String: Any]] = [
            ["phrase": "べつのことば"], ["reading": "ちがうこえ"], ["extractor": "unknown"],
            ["trainer": "other"], ["version": true], ["version": 2], ["hidden": 0], ["hidden": 257],
            ["steps": 15], ["size": 95], ["in_a_row": 0], ["in_a_row": 11],
            ["blocks": [["mean", -1] as [Any]]], ["blocks": Array(repeating: ["b1", 1] as [Any], count: 6)],
            ["thresholds": ["low": 1.01, "default": 0.7, "high": 0.41]],
            ["thresholds": ["low": 0.9, "default": 0.7, "high": 0.29]],
            ["thresholds": ["low": 0.9, "default": 0.7]]
        ]
        for change in invalid {
            let bytes = try specimen(changes: change)
            XCTAssertThrowsError(try TrainerModel(bytes, label: name))
        }
        let valid = try specimen()
        var badLength = valid
        badLength[11] = 255
        let malformed = [Data(), Data(valid.dropLast()), valid + Data([1]), badLength, Data(count: 1_000_001),
                         try specimen(weight: .infinity), try specimen(bias: .nan)]
        for bytes in malformed { XCTAssertThrowsError(try TrainerModel(bytes, label: name)) }
    }

    #if canImport(CryptoKit) && canImport(zlib)
    #if os(iOS)
    // The native end-to-end approval tests use these same synthetic signals.
    func enrollmentFixture() throws -> (label: WakeLabel, recordings: [Data], file: Data) {
        let examples = clips()
        var hash = SHA256()
        try TrainerArchive.forEachWave(examples) { _, wave in hash.update(data: wave) }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        return (try label(), examples, try specimen(digest: digest))
    }
    #endif

    func testValidationRequiresReplayAndPairingWithActualRecordings() throws {
        let name = try label()
        let recordings = clips()
        var hash = SHA256()
        try TrainerArchive.forEachWave(recordings) { _, wave in hash.update(data: wave) }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        let valid = try specimen(digest: digest)
        let checked = try TrainedWakeProfile.validated(valid, label: name, recordings: recordings)
        let restored = try TrainedWakeProfile.restore(valid, label: name, digest: checked.digest)
        var listener = TrainedWakeListener(profile: restored, sensitivity: .normal)
        let wake = tone(1000)
        let other = tone(250)
        let silence = [Int16](repeating: 0, count: 480)
        for _ in 0..<135 { XCTAssertFalse(listener.feed(wake)) }
        XCTAssertFalse(listener.feed([])) // discontinuity discards all prior history
        for _ in 0..<136 { XCTAssertFalse(listener.feed(silence)) }
        for _ in 0..<160 { XCTAssertFalse(listener.feed(other)) }
        var count = 0
        for _ in 0..<30 where listener.feed(wake) { count += 1 }
        XCTAssertEqual(count, 1)
        var changed = valid
        changed[changed.count - 1] ^= 1
        XCTAssertThrowsError(try TrainedWakeProfile.restore(changed, label: name, digest: checked.digest))
        XCTAssertThrowsError(try TrainedWakeProfile.validated(specimen(), label: name, recordings: recordings)) {
            XCTAssertEqual($0 as? TrainerIssue, .enrollment)
        }
        let constant = try specimen(digest: digest, weight: 0, bias: 20)
        XCTAssertThrowsError(try TrainedWakeProfile.validated(constant, label: name, recordings: recordings)) {
            XCTAssertEqual($0 as? TrainerIssue, .replay)
        }
    }
    #endif
}
