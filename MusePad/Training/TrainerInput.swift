import Foundation
#if canImport(zlib)
import zlib
#endif

enum TrainerIssue: Error, Equatable {
    case preflight, expired, unavailable, recordings, budget
    case malformed, unsupported, phrase, enrollment, replay, damaged
}

/// All fields are required. Count members outside strings so duplicate keys
/// cannot be silently merged by the platform decoder.
enum TrainerJSON {
    static func decode<T: Decodable>(_ type: T.Type, from data: Data, members: Int) -> T? {
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else { return nil }
        var quoted = false
        var escaped = false
        var count = 0
        for byte in data {
            if escaped { escaped = false }
            else if quoted && byte == 92 { escaped = true }
            else if byte == 34 { quoted.toggle() }
            else if !quoted && byte == 58 { count += 1 }
        }
        guard !quoted && count == members else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

enum TrainerDestination: String, Codable {
    case pairedVM = "paired-vm"
    case ownerComputer = "owner-computer"
}

/// Evidence from the owner's local prerequisite check. This contains no identity
/// and cannot authenticate a destination or authorize recording or transfer.
struct TrainerPreflight {
    static let version = "musepad-1"
    static let extractor = "musepad-mel-1"
    let destination: TrainerDestination
    let checkedAt: Date

    private struct Receipt: Decodable {
        let version: String
        let extractor: String
        let destination: TrainerDestination
        let python: [Int]
        let disk_mb: Int
        let memory_mb: Int
        let self_test: Bool
        let checked_at: Int64
    }

    private init(destination: TrainerDestination, checkedAt: Date) {
        self.destination = destination
        self.checkedAt = checkedAt
    }

    func isCurrent(now: Date = Date()) -> Bool {
        (-60.0...3_600.0).contains(now.timeIntervalSince(checkedAt))
    }

    static func verify(_ data: Data, destination: TrainerDestination,
                       now: Date = Date()) throws -> TrainerPreflight {
        guard data.count <= 1_024,
              let report = TrainerJSON.decode(Receipt.self, from: data, members: 8),
              report.destination == destination, report.version == version,
              report.extractor == extractor, report.self_test,
              report.python.count == 2, report.python[0] == 3,
              (10...14).contains(report.python[1]),
              report.disk_mb >= 3_000, report.memory_mb >= 1_500
        else { throw TrainerIssue.preflight }
        let checked = Date(timeIntervalSince1970: Double(report.checked_at))
        let result = TrainerPreflight(destination: destination, checkedAt: checked)
        guard result.isCurrent(now: now) else { throw TrainerIssue.expired }
        guard TrainerFeatures.verified else { throw TrainerIssue.unavailable }
        return result
    }
}

struct TrainerLine: Equatable {
    enum Group: String, CaseIterable { case word, sentences, talk }
    let group: Group
    let number: Int
    let far: Bool

    var path: String {
        group.rawValue + "/" + (number < 10 ? "0" : "") + String(number) + ".wav"
    }

    private init(_ group: Group, number: Int, far: Bool) {
        self.group = group
        self.number = number
        self.far = far
    }

    static let plan: [TrainerLine] = {
        var lines = [TrainerLine]()
        for far in [false, true] {
            for group in Group.allCases {
                let count = group == .talk ? (far ? 2 : 3) : 5
                let offset = far ? (group == .talk ? 3 : 5) : 0
                for i in 1...count {
                    lines.append(TrainerLine(group, number: offset + i, far: far))
                }
            }
        }
        return lines
    }()

    func prompt(phrase: String, japanese: Bool) -> String {
        switch group {
        case .word: return phrase
        case .sentences:
            let requests = japanese ?
                ["今何時？", "明日の天気は？", "音楽をかけて", "音量を上げて", "画面を暗くして"] :
                ["what time is it?", "how is the weather?", "play music", "turn it up", "dim the screen"]
            return phrase + (japanese ? "、" : ", ") + requests[(number - 1) % 5]
        case .talk:
            let lines = japanese ?
                ["お茶にしましょう", "今日はいい日ですね", "鍵はどこかな", "次の駅で降ります", "窓を閉めよう"] :
                ["Let's have some tea", "It's a lovely day", "Where are the keys?",
                 "I'm getting off here", "Let's close the window"]
            let line = lines[number - 1]
            if line.localizedCaseInsensitiveContains(phrase) {
                return japanese ? "呼びかけを含まない、別の短い日常の言葉" : "A short everyday remark without your phrase"
            }
            return line
        }
    }
}

/// Only transferred enrollment recordings enter this type. No practice profile,
/// database, file URL, chat, microphone or network access is available here.
enum TrainerArchive {
    static let filename = "wake-word-voice.zip"
    static let mimeType = "application/zip"
    static let limit = 2 * 1_024 * 1_024

    static func make(label: WakeLabel, recordings: [Data]) throws -> Data {
        guard WakeLabel(label.phrase, reading: label.reading) == label,
              label.phrase.utf8.count <= 512 else { throw TrainerIssue.phrase }
        let about = try JSONSerialization.data(withJSONObject: [
            "version": 1, "phrase": label.phrase, "reading": label.reading
        ], options: [.sortedKeys, .withoutEscapingSlashes])
        var zip = StoredZIP()
        try zip.add("about.json", about)
        try forEachWave(recordings) { line, wave in try zip.add(line.path, wave) }
        return try zip.finish()
    }

    static func forEachWave(_ recordings: [Data], _ body: (TrainerLine, Data) throws -> Void) throws {
        guard recordings.count == TrainerLine.plan.count else { throw TrainerIssue.recordings }
        for (line, raw) in zip(TrainerLine.plan, recordings) {
            try Task.checkCancellation()
            guard (16_800...120_000).contains(raw.count), raw.count.isMultiple(of: 2)
            else { throw TrainerIssue.recordings }
            let samples = VoicePCM.samples(raw)
            let clips = samples.reduce(into: 0) { if abs(Int($1)) >= 32_600 { $0 += 1 } }
            guard clips * 200 <= samples.count, VoicePCM.rms(samples) >= 40 else {
                throw TrainerIssue.recordings
            }
            try body(line, wave(samples))
        }
    }

    private static func wave(_ input: [Int16]) -> Data {
        // Keep the same 20 ms filter boundary in the recorder and live detector.
        let length = (input.count * 2 / 3) * 2
        var wav = Data("RIFF".utf8)
        wav.reserveCapacity(44 + length)
        wav.le32(36 + length)
        wav.append(contentsOf: "WAVEfmt ".utf8)
        wav.le32(16)
        wav.le16(1)
        wav.le16(1)
        wav.le32(16_000)
        wav.le32(32_000)
        wav.le16(2)
        wav.le16(16)
        wav.append(contentsOf: "data".utf8)
        wav.le32(length)
        for start in stride(from: 0, to: input.count, by: 480) {
            let block = input[start..<min(start + 480, input.count)]
            wav.append(VoicePCM.bytes(TrainerFeatures.sample16(block)))
        }
        return wav
    }

    /// Fixed-name ZIP32 with no compression, directory records, timestamps
    /// from the device, comments or extra attributes.
    private struct StoredZIP {
        private var file = Data()
        private var directory = Data()
        private var count = 0

        mutating func add(_ name: String, _ data: Data) throws {
            #if canImport(zlib)
            let checksum = data.withUnsafeBytes { raw in
                Int(crc32(0, raw.bindMemory(to: UInt8.self).baseAddress, uInt(raw.count)))
            }
            let offset = file.count
            var common = Data()
            common.le16(20)
            common.le16(0)
            common.le16(0)
            common.le16(0)
            common.le16(33) // 1980-01-01
            common.le32(checksum)
            common.le32(data.count)
            common.le32(data.count)
            common.le16(name.utf8.count)
            common.le16(0)
            file.le32(0x04034b50)
            file.append(common)
            file.append(contentsOf: name.utf8)
            file.append(data)
            directory.le32(0x02014b50)
            directory.le16(20)
            directory.append(common)
            directory.le16(0)
            directory.le16(0)
            directory.le16(0)
            directory.le32(0)
            directory.le32(offset)
            directory.append(contentsOf: name.utf8)
            count += 1
            guard file.count + directory.count + 22 <= TrainerArchive.limit else { throw TrainerIssue.budget }
            #else
            throw TrainerIssue.unavailable
            #endif
        }

        mutating func finish() throws -> Data {
            guard count == TrainerLine.plan.count + 1 else { throw TrainerIssue.recordings }
            let size = file.count
            file.append(directory)
            file.le32(0x06054b50)
            file.le16(0)
            file.le16(0)
            file.le16(count)
            file.le16(count)
            file.le32(directory.count)
            file.le32(size)
            file.le16(0)
            guard file.count <= TrainerArchive.limit else { throw TrainerIssue.budget }
            return file
        }
    }
}

private extension Data {
    mutating func le16(_ value: Int) {
        append(UInt8(truncatingIfNeeded: value))
        append(UInt8(truncatingIfNeeded: value >> 8))
    }
    mutating func le32(_ value: Int) {
        le16(value)
        le16(value >> 16)
    }
}
