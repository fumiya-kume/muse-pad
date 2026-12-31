import Foundation
import XCTest
#if os(iOS)
import AVFoundation
#endif
@testable import MusePad

final class LinkRecordingConversionTests: XCTestCase {
    func testOnlyBoundedLocalAudioContainersAndDurationsEnterConversion() throws {
        let wav = Data("RIFFxxxxWAVEfmt ".utf8)
        let m4a = Data("xxxxftypM4A xxxx".utf8)
        try LinkRecordingSource.inspect(extension: "WaV", prefix: wav, bytes: LinkRecordingSource.maximumBytes)
        try LinkRecordingSource.inspect(extension: "M4A", prefix: m4a, bytes: 1_024)
        for (suffix, prefix) in [("wav", m4a), ("m4a", wav), ("wav", Data(wav.prefix(11))),
                                 ("mp4", m4a), ("m4a", Data("#EXTM3U\n#EXTINF".utf8))] {
            XCTAssertThrowsError(try LinkRecordingSource.inspect(extension: suffix, prefix: prefix, bytes: 1_024))
        }
        for size in [0, -1, 15, LinkRecordingSource.maximumBytes + 1, Int.max] {
            XCTAssertThrowsError(try LinkRecordingSource.inspect(extension: "wav", prefix: wav, bytes: size))
        }
        XCTAssertEqual(try LinkRecordingSource.duration(3_840), LinkOggOpus.callSamples)
        XCTAssertEqual(try LinkRecordingSource.duration(0.5), 24_000)
        for seconds in [0, -1, Double.nan, Double.infinity, 3_840.00001] {
            XCTAssertThrowsError(try LinkRecordingSource.duration(seconds))
        }
    }

    /// Independently recover packet boundaries and check stream flags. The
    /// native integration tests below also decode the recovered packets.
    private func packets(_ file: Data) throws -> [Data] {
        var cursor = 0
        var sequence = 0
        var id: Data?
        var result = [Data]()
        while cursor < file.count {
            guard file.count - cursor >= 27, file[cursor..<(cursor + 4)].elementsEqual("OggS".utf8) else {
                throw LinkFailure.invalid
            }
            let pageID = Data(file[(cursor + 14)..<(cursor + 18)])
            if id == nil { id = pageID }
            XCTAssertEqual(pageID, id)
            XCTAssertEqual(file[cursor + 18], UInt8(truncatingIfNeeded: sequence))
            let table = cursor + 27
            let end = table + Int(file[cursor + 26])
            guard end <= file.count else { throw LinkFailure.invalid }
            let flags = file[cursor + 5]
            cursor = end
            var packet = Data()
            for length in file[table..<end] {
                let next = cursor + Int(length)
                guard next <= file.count else { throw LinkFailure.invalid }
                packet.append(file[cursor..<next])
                cursor = next
                if length < 255 {
                    result.append(packet)
                    packet = Data()
                }
            }
            XCTAssertTrue(packet.isEmpty)
            XCTAssertEqual(flags, sequence == 0 ? 2 : cursor == file.count ? 4 : 0)
            sequence += 1
        }
        return result
    }

    // Synthetic TOCs exercise framing only. The codec fixtures are separate.
    private func packet(_ size: Int) -> Data {
        var bytes = Data(repeating: 0x55, count: size)
        bytes[0] = 0xf8
        return bytes
    }

    func testFramingHandlesExactLacingMultiplesPageEndsPrimingAndTailTrim() throws {
        let sizes = [3, 254, 255, 256, 510, 1_275]
        for count in [1, 39, 40, 41, 80, 81] {
            var writer = LinkOggOpus.Writer()
            let input = (0..<count).map { packet(sizes[$0 % sizes.count]) }
            for packet in input { try writer.append(packet) }
            let samples = count * 960 - 312 - 17
            let file = try writer.finish(samples: samples, priming: 312)
            let extracted = try packets(file)
            XCTAssertEqual(extracted.first?.prefix(8), Data("OpusHead".utf8))
            XCTAssertEqual(extracted[0][9], 1)
            XCTAssertEqual(extracted[0][10], 56)
            XCTAssertEqual(extracted[0][11], 1)
            XCTAssertTrue(extracted[1].starts(with: "OpusTags".utf8))
            XCTAssertEqual(Array(extracted.dropFirst(2)), input)
            XCTAssertEqual(try LinkOggOpus.samples(in: file), samples)
            var corrupt = file
            corrupt[corrupt.count - 1] ^= 1
            XCTAssertThrowsError(try LinkOggOpus.samples(in: corrupt))
        }
    }

    func testByteLimitCanRequireSplittingBeforeEightMinutes() throws {
        var writer = LinkOggOpus.Writer()
        let largePacket = packet(1_275)
        while writer.fits(samples: (writer.packets + 1) * 960, priming: 0) {
            try writer.append(largePacket)
        }
        let samples = writer.packets * 960
        XCTAssertGreaterThan(samples, 0)
        XCTAssertLessThan(samples, LinkOggOpus.partSamples)
        let bytes = try writer.finish(samples: samples, priming: 0)
        XCTAssertLessThanOrEqual(bytes.count, LinkRecordingLimits.part)
        XCTAssertGreaterThan(bytes.count, LinkRecordingLimits.part - 2_048)
        XCTAssertEqual(try LinkOggOpus.samples(in: bytes), samples)
    }

    func testExactEightMinutePartAndUnrepresentableLengths() throws {
        var writer = LinkOggOpus.Writer()
        let silence = Data([0xf8, 0xff, 0xfe])
        for _ in 0...24_000 { try writer.append(silence) }
        let samples = LinkOggOpus.partSamples
        let file = try writer.finish(samples: samples, priming: 312)
        XCTAssertEqual(try LinkOggOpus.samples(in: file), samples)
        XCTAssertFalse(writer.fits(samples: samples + 1, priming: 312))
        XCTAssertThrowsError(try writer.finish(samples: samples + 1, priming: 312))
        XCTAssertThrowsError(try writer.finish(samples: samples, priming: 0))
        XCTAssertThrowsError(try writer.finish(samples: samples, priming: 961))
        XCTAssertThrowsError(try writer.finish(samples: Int.max, priming: Int.max))
    }

    func testEmptyStereoMalformedOrOversizedPacketsCannotCreateARecording() throws {
        var writer = LinkOggOpus.Writer()
        for bytes in [Data(), Data([0xfc]), Data([0]), Data([0xfb]), packet(1_276)] {
            XCTAssertThrowsError(try writer.append(bytes))
        }
        XCTAssertEqual(writer.packets, 0)
        XCTAssertThrowsError(try writer.finish(samples: 1, priming: 0))
        XCTAssertFalse(writer.fits(samples: 1, priming: -1))
        XCTAssertFalse(writer.fits(samples: 1, priming: 65_536))
    }
}

#if os(iOS)
extension LinkRecordingConversionTests {
    private func fixture(_ suffix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("source-" + UUID().uuidString)
            .appendingPathExtension(suffix)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        // A sequence of isolated bipolar test pulses. No recorded material.
        if suffix == "wav" {
            let samples: [Int16] = (0..<20_803).map { index in
                index % 83 < 5 ? 10_000 : index % 83 < 10 ? -10_000 : 0
            }
            try VoicePCM.waveFile(samples, at: 16_000).write(to: url)
        } else {
            try writeAAC(url)
        }
        return url
    }

    private func writeAAC(_ url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 2,
            AVSampleRateKey: 44_100.0,
            AVEncoderBitRateKey: 128_000
        ])
        let samples = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 57_330))
        samples.frameLength = samples.frameCapacity
        let channels = try XCTUnwrap(samples.floatChannelData)
        for index in 0..<Int(samples.frameLength) {
            let value: Float = index % 227 < 14 ? 0.4 : index % 227 < 28 ? -0.4 : 0
            channels[0][index] = 0
            channels[1][index] = value
        }
        try file.write(from: samples)
    }

    @MainActor func testWAVAndStereoM4AConvertToSeparateDecodableOpusPartsWithoutChangingSource() async throws {
        for suffix in ["wav", "m4a"] {
            let url = try fixture(suffix)
            let before = try Data(contentsOf: url)
            var progress = [Double]()
            let access = LinkTransferAccess { true }
            let parts = try await LinkRecordingConversion.convert(url, partSamples: 24_000) { fraction in
                progress.append(fraction)
                return access.permits()
            }
            XCTAssertEqual(progress.first, 0)
            XCTAssertEqual(progress.last, 1)
            XCTAssertEqual(progress, progress.sorted())
            XCTAssertEqual(try Data(contentsOf: url), before)
            XCTAssertEqual(parts.count, 3)
            XCTAssertEqual(parts.prefix(2).map(\.samples), [24_000, 24_000])
            let frames = parts.reduce(0) { $0 + $1.samples }
            XCTAssertEqual(Double(frames) / 48_000, 1.30, accuracy: suffix == "wav" ? 0.001 : 0.08)
            if suffix == "wav" {
                XCTAssertEqual(frames, 20_803 * 3)
                XCTAssertEqual(parts.last?.samples, 14_409)
            }
            for (index, part) in parts.enumerated() {
                XCTAssertEqual(part.source.name, String(format: "call-%03d.ogg", index + 1))
                XCTAssertEqual(part.source.mime, "audio/ogg")
                XCTAssertLessThanOrEqual(part.source.bytes.count, LinkRecordingLimits.part)
                XCTAssertNil(part.source.bytes.range(of: Data(url.lastPathComponent.utf8)))
                let decoder = try VideoOpus()
                var decoded = [Int16]()
                for packet in try packets(part.source.bytes).dropFirst(2) {
                    if let buffer = try decoder.decode(packet) { decoded += VoicePCM.samples(buffer) }
                }
                XCTAssertGreaterThan(decoded.count, 1_000)
                XCTAssertTrue(decoded.contains { abs(Int($0)) > 100 })
            }
            // The prepared files go through the normal one-use, text-mode
            // review. Conversion permission alone must never start a post.
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let client = LinkChatClient(mux: peer.mux, node: "fixture")
            let review = try LinkRecordingReview(parts: parts, date: Date(timeIntervalSince1970: 123),
                seconds: 2, owner: "fixture", destination: .main, client: client, access: access)
            XCTAssertEqual(review.count, parts.count)
            for (index, material) in review.documents.enumerated() {
                let request = try material.request(node: "fixture")
                let object = try LinkWire.object(request.body)
                XCTAssertTrue(object["session_id"] is NSNull)
                XCTAssertEqual(object["output_modality"] as? String, "text")
                XCTAssertEqual(material.attachment.bytes, parts[index].source.bytes)
                XCTAssertEqual(material.attachment.file, parts[index].source.name)
                XCTAssertTrue(material.note.contains("\(index + 1)/\(parts.count)"))
                XCTAssertNil(request.body.range(of: Data(url.lastPathComponent.utf8)))
            }
            do {
                try await review.submit(approved: false, scope: "fixture", client: client,
                                        current: .main, authorized: { true })
                XCTFail("Local conversion is not submission approval")
            } catch LinkFailure.refused {}
            XCTAssertTrue(peer.seen.isEmpty)
            XCTAssertTrue(review.documents.isEmpty)
            XCTAssertFalse(access.permits())
        }
    }

    @MainActor func testRateConversionPreservesPulsesAtBothEndsAndAcrossAReadBoundary() async throws {
        for rate in [16_000, 44_100, 48_000, 96_000] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            defer { try? FileManager.default.removeItem(at: url) }
            // Only the final millisecond contains the last marker. Extending
            // an already truncated decode with silence cannot satisfy this.
            let width = rate / 1_000
            let count = rate + 3
            var wave = [Int16](repeating: 0, count: count)
            for index in 0..<width {
                wave[index] = 12_000
                wave[rate / 2 - width + index] = -12_000
                wave[rate / 2 + index] = 12_000
                wave[count - width + index] = -12_000
            }
            try VoicePCM.waveFile(wave, at: rate).write(to: url)
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let pcm = try LinkRecordingConversion.PCM(asset: asset, track: XCTUnwrap(tracks.first), rate: Double(rate))
            defer { pcm.stop() }
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            var converted = [Float]()
            while try pcm.ready() {
                let request = converted.count < 24_000 ? 960 : 317
                let read = try pcm.read(request, into: buffer)
                guard read > 0 else { throw LinkFailure.invalid }
                converted.append(contentsOf: UnsafeBufferPointer(start: samples, count: read))
            }
            let expected = Int((Double(count) * 48_000 / Double(rate)).rounded())
            XCTAssertEqual(converted.count, expected, "Input rate \(rate)")
            guard converted.count >= 24_048 else { throw LinkFailure.invalid }
            XCTAssertGreaterThan(converted.prefix(48).filter { $0 > 0.15 }.count, 24)
            XCTAssertGreaterThan(converted[23_952..<24_000].filter { $0 < -0.15 }.count, 24)
            XCTAssertGreaterThan(converted[24_000..<24_048].filter { $0 > 0.15 }.count, 24)
            XCTAssertGreaterThan(converted.suffix(48).filter { $0 < -0.15 }.count, 24)
            XCTAssertFalse(try pcm.ready())
        }
    }

    @MainActor func testInterruptedConversionCannotReturnAnEarlierPartOrResumeFromAStaleApproval() async throws {
        let url = try fixture("wav")
        let before = try Data(contentsOf: url)
        var approved = true
        let access = LinkTransferAccess { approved }
        var reachedNextPart = false
        do {
            _ = try await LinkRecordingConversion.convert(url, partSamples: 24_000) { fraction in
                if fraction > 0 {
                    reachedNextPart = true
                    approved = false
                }
                return access.permits()
            }
            XCTFail("Returned a partial selection after losing permission")
        } catch LinkFailure.refused {}
        XCTAssertTrue(reachedNextPart)
        approved = true
        XCTAssertFalse(access.permits())
        do {
            _ = try await LinkRecordingConversion.convert(url) { _ in access.permits() }
            XCTFail("Reused the interrupted decision")
        } catch LinkFailure.refused {}
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    @MainActor func testCancellationAndAFalseWAVNeverReturnAudio() async throws {
        let url = try fixture("wav")
        let job = Task {
            try await LinkRecordingConversion.convert(url, partSamples: 24_000) { fraction in
                if fraction > 0 { withUnsafeCurrentTask { $0?.cancel() } }
                return true
            }
        }
        do {
            _ = try await job.value
            XCTFail("Cancellation returned a recording")
        } catch is CancellationError {}
        try Data("unrelated plain text".utf8).write(to: url)
        do {
            _ = try await LinkRecordingConversion.convert(url) { _ in true }
            XCTFail("Renaming a file does not supply audio")
        } catch LinkFailure.invalid {}
    }
}
#endif
