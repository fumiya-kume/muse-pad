#if os(macOS) && SWIFT_PACKAGE
import Foundation
import XCTest
@testable import MusePad

/// The Python test driver prepares a new model, never test credentials or audio.
/// Swift creates its own raw 24 kHz signals from this integer definition.
final class TrainerInteropTests: XCTestCase {
    private func signal(_ line: TrainerLine) -> [Int16] {
        let peaks = [
            [380, 1350, 2440], [590, 2110, 2820], [330, 1090, 2280],
            [775, 1670, 2650], [415, 2470, 3160], [815, 1210, 2340],
            [260, 1810, 2210], [530, 1020, 3080], [640, 1890, 2390]
        ]
        let word = 32 + 2 * ((line.number - 1) % 5)
        let count = word + (line.group == .sentences ? 20 + line.number : 0)
        let offset = (line.number * 13) % 23
        var audio = [Int16]()
        for row in 0..<count {
            var segment = row * 5 / word
            if line.group == .talk {
                segment = (segment * 2 + line.number + 3) % 9
            } else if row >= word {
                segment = 5 + (line.number + (row - word) / 6) % 4
            }
            for sample in (row * 480)..<((row + 1) * 480) {
                var value = (sample * 37 + line.number * 113) % 173 - 86
                for j in 0..<3 {
                    let frequency = peaks[segment][j] + offset
                    let phase = sample * frequency * 4096 / 24_000 % 4096
                    value += (4 - j) * (abs(phase - 2048) - 1024)
                }
                audio.append(Int16(line.far ? (value >> 1) : value))
            }
        }
        return audio
    }

    func testFreshPythonProfileAndSwiftAttachment() throws {
        guard let path = ProcessInfo.processInfo.environment["MUSEPAD_TRAINER_DIRECTORY"] else {
            throw XCTSkip("Set MUSEPAD_TRAINER_DIRECTORY with the synthetic Trainer/test_trainer.py prepare output.")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let profile = try Data(contentsOf: root.appendingPathComponent("reference.mrwake"))
        let predictions = try Data(contentsOf: root.appendingPathComponent("expected.json"))
        let expected = try JSONDecoder().decode([String: [Double]].self, from: predictions)
        XCTAssertEqual(Set(expected.keys), ["word/01.wav", "sentences/08.wav", "talk/04.wav"])
        let label = try XCTUnwrap(WakeLabel("そらのこえ", reading: "そらの こえ"))
        let recordings = TrainerLine.plan.map { VoicePCM.bytes(signal($0)) }
        let valid = try TrainedWakeProfile.validated(profile, label: label, recordings: recordings)
        let restored = try TrainedWakeProfile.restore(profile, label: label, digest: valid.digest)
        let model = try TrainerModel(profile, label: label)
        for (line, recording) in zip(TrainerLine.plan, recordings) {
            guard let reference = expected[line.path] else { continue }
            var stream = TrainerFeatureStream()
            var listener = TrainedWakeListener(profile: restored, sensitivity: .normal)
            var scores = [Double]()
            var triggers = 0
            let pcm = VoicePCM.samples(recording)
            // Feed time-aligned explicit quiet input to both live streams.
            for row in -136..<(pcm.count / 480 + 16) {
                let frame: [Int16]
                if row >= 0 && (row + 1) * 480 <= pcm.count {
                    frame = Array(pcm[(row * 480)..<((row + 1) * 480)])
                } else {
                    frame = [Int16](repeating: 0, count: 480)
                }
                if listener.feed(frame) { triggers += 1 }
                if let window = stream.append(TrainerFeatures.sample16(frame[...])) {
                    scores.append(try XCTUnwrap(model.score(window)))
                }
            }
            XCTAssertEqual(triggers, line.group == .talk ? 0 : 1)
            XCTAssertEqual(scores.count, reference.count)
            for (value, prediction) in zip(scores, reference) {
                XCTAssertEqual(value, prediction, accuracy: 0.000_001)
            }
        }
        let archive = try TrainerArchive.make(label: label, recordings: recordings)
        try archive.write(to: root.appendingPathComponent(TrainerArchive.filename), options: .withoutOverwriting)
    }
}
#endif
