import Foundation

enum VoicePCM {
    static let rate = 24_000
    static let block = 480

    static func rms(_ samples: [Int16]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(into: 0.0) { sum, x in
            let value = Double(x)
            sum += value * value
        }
        return (sum / Double(samples.count)).squareRoot()
    }

    static func bytes(_ samples: [Int16]) -> Data {
        // All supported iPad architectures are little endian.
        samples.withUnsafeBytes { Data($0) }
    }

    static func samples(_ bytes: Data) -> [Int16] {
        guard !bytes.isEmpty, bytes.count.isMultiple(of: 2) else { return [] }
        var samples = [Int16](repeating: 0, count: bytes.count / 2)
        _ = samples.withUnsafeMutableBytes { bytes.copyBytes(to: $0) }
        return samples
    }

    /// Export at 16 kHz with a low-pass filter, preserving the duration of a note.
    static func note(_ source: [Int16]) -> Data? {
        guard !source.isEmpty, source.count <= rate * 55 else { return nil }
        let length = source.count * 2 / 3
        guard length > 0 else { return nil }
        let phases = [0.0, 0.5].map { offset -> [Double] in
            var kernel = [Double]()
            for tap in -12...12 {
                let x = Double(tap) - offset
                let sinc = x == 0 ? 0.6 : sin(Double.pi * 0.6 * x) / (.pi * x)
                kernel.append(sinc * (0.5 + 0.5 * cos(.pi * x / 13)))
            }
            let total = kernel.reduce(0, +)
            return kernel.map { $0 / total }
        }
        var wave = [Int16]()
        wave.reserveCapacity(length)
        for i in 0..<length {
            let phase = phases[i % 2]
            let middle = i * 3 / 2
            var value = 0.0
            for j in phase.indices {
                let index = max(0, min(source.count - 1, middle + j - 12))
                value += Double(source[index]) * phase[j]
            }
            wave.append(Int16(clamping: Int(value.rounded())))
        }
        return waveFile(wave, at: 16_000)
    }

    static func waveFile(_ wave: [Int16], at sampleRate: Int) -> Data {
        let length = wave.count
        var data = Data("RIFF".utf8)
        func little(_ value: Int, _ count: Int) {
            for shift in 0..<count {
                data.append(UInt8(truncatingIfNeeded: value >> (shift * 8)))
            }
        }
        little(36 + length * 2, 4)
        data += Data("WAVEfmt ".utf8)
        little(16, 4)
        little(1, 2)
        little(1, 2)
        little(sampleRate, 4)
        little(sampleRate * 2, 4)
        little(2, 2)
        little(16, 2)
        data += Data("data".utf8)
        little(length * 2, 4)
        data += bytes(wave)
        return data
    }
}
