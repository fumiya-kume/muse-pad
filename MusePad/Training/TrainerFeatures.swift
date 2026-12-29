import Foundation

/// MusePad's fixed, distributable speech feature model. Each 80 ms step pools
/// the current envelope, recent transition and longer context into 3 x 32 values.
/// There is no executable payload, downloadable model or user-specific state.
enum TrainerFeatures {
    static let frameCount = 76
    static let bandCount = 32
    static let width = 96
    static let steps = 16

    // Two phases of a Hann-windowed sinc, cutoff 6840 Hz. The integer weights
    // each sum to 2^14, giving identical sample bytes across devices.
    private static let phases = [
        [-6, 61, -5, -291, 237, 657, -1090, -1004, 4964, 9338,
         4964, -1004, -1090, 657, 237, -291, -5, 61, -6, 0],
        [-3, 16, 77, -175, -165, 656, -17, -1731, 1446, 8088,
         8088, 1446, -1731, -17, 656, -165, -175, 77, 16, -3]
    ]

    static func sample16(_ frame: ArraySlice<Int16>) -> [Int16] {
        guard !frame.isEmpty, frame.count <= 480 else { return [] }
        var output = [Int16]()
        output.reserveCapacity(frame.count * 2 / 3)
        frame.withUnsafeBufferPointer { input in
            for n in 0..<(input.count * 2 / 3) {
                let origin = n * 3 / 2 - 9
                let weights = phases[n % 2]
                var value = 0
                for k in weights.indices {
                    let position = min(input.count - 1, max(0, origin + k))
                    value += weights[k] * Int(input[position])
                }
                output.append(Int16(clamping: (value + 8_192) >> 14))
            }
        }
        return output
    }

    private static let window: [Double] = (0..<320).map {
        0.5 - 0.5 * cos(2 * Double.pi * Double($0) / 319)
    }
    private static let coefficients: [Double] = (2..<76).map {
        2 * cos(2 * Double.pi * Double($0) / 320)
    }
    private static let filters: [[(bin: Int, weight: Double)]] = {
        var edges = [Double]()
        for i in 0..<34 {
            edges.append(760 * pow(4_500.0 / 760.0, Double(i) / 33) - 700)
        }
        var bank = [[(Int, Double)]]()
        for j in 0..<32 {
            let lo = edges[j], center = edges[j + 1], hi = edges[j + 2]
            var taps = [(Int, Double)]()
            var total = 0.0
            for bin in 2..<76 {
                let hz = Double(bin * 50)
                guard lo < hz, hz < hi else { continue }
                let weight = min((hz - lo) / (center - lo), (hi - hz) / (hi - center))
                taps.append((bin - 2, weight))
                total += weight
            }
            bank.append(taps.map { ($0.0, $0.1 / total) })
        }
        return bank
    }()

    static func mel(_ frame: [Int16]) -> [Double] {
        guard frame.count == 320 else { return [] }
        var energy = 0.0
        var prior = Double(frame[0])
        var signal = [Double](repeating: 0, count: frame.count)
        for i in frame.indices {
            let sample = Double(frame[i])
            energy += sample * sample
            signal[i] = (sample - 0.94 * prior) * window[i]
            prior = sample
        }
        if energy <= 800_000 { return [Double](repeating: 0, count: bandCount) }
        var powers = [Double]()
        powers.reserveCapacity(coefficients.count)
        signal.withUnsafeBufferPointer { samples in
            for coefficient in coefficients {
                var old = 0.0
                var recent = 0.0
                for sample in samples {
                    let next = sample + coefficient * recent - old
                    old = recent
                    recent = next
                }
                let power = old * old + recent * recent - coefficient * old * recent
                powers.append(max(0, power))
            }
        }
        var bands = [Double]()
        for filter in filters {
            var total = 0.0
            for tap in filter { total += powers[tap.bin] * tap.weight }
            bands.append(total)
        }
        let floor = max(100_000, (bands.max() ?? 0) * 0.0003)
        let logged = bands.map { log($0 + floor) }
        let average = logged.reduce(0, +) / Double(bandCount)
        let centered = logged.map { $0 - average }
        let strength = min(1, (sqrt(energy / 320) - 50) / 140)
        let factor = strength / sqrt(centered.reduce(4.0) { $0 + $1 * $1 })
        return centered.map { $0 * factor }
    }

    static func embedding(_ frames: [[Double]]) -> [Double]? {
        guard frames.count == frameCount else { return nil }
        var output = [Double]()
        output.reserveCapacity(width)
        for span in [72..<76, 60..<72, 0..<60] {
            var sums = [Double](repeating: 0, count: bandCount)
            for i in span {
                let row = frames[i]
                guard row.count == bandCount else { return nil }
                for j in row.indices { sums[j] += row[j] }
            }
            output += sums.map { $0 / Double(span.count) }
        }
        return output.allSatisfy(\.isFinite) ? output : nil
    }

    /// Called before offering enrollment and when loading a trained profile.
    /// These expected values use a separate direct complex DFT and direct
    /// averages (Trainer/test_trainer.py), independent of this recurrence.
    static let verified: Bool = {
        var frames = [[Double]]()
        for t in 0..<76 {
            var samples = [Int16]()
            for i in (t * 320)..<((t + 1) * 320) {
                let a = (i * (17 + (t / 4) * 5)) % 251 - 125
                let b = (i * (31 + (t % 7) * 19)) % 4_093 - 2_046
                samples.append(Int16(a * 40 + b))
            }
            frames.append(mel(samples))
        }
        guard let actual = embedding(frames), actual.count == reference.count else { return false }
        for i in actual.indices where abs(actual[i] - reference[i]) > 0.000_001 { return false }
        return true
    }()

    private static let reference: [Double] = [
        -0.333216140, -0.328856294, -0.193261732, -0.047893764, -0.056176651, -0.062980110,
        -0.058790251, -0.002503692, -0.038503283, -0.116273493, -0.168290252, -0.048136424,
        -0.055983181, -0.075286519, 0.028846121, -0.025344022, -0.135775096, -0.009188005,
        -0.003297881, 0.011246453, 0.036531928, 0.067366981, 0.079402117, 0.242668861,
        0.298066080, 0.408588692, 0.182356414, 0.118366629, 0.096262027, 0.084502131,
        0.031363921, 0.074188438, -0.254387297, -0.204325189, -0.179508266, -0.169562733,
        -0.188429242, -0.098353287, -0.032368285, -0.008448750, 0.002557154, -0.055196677,
        -0.155433495, -0.105429898, -0.103496683, -0.059312105, 0.059500027, 0.084502705,
        -0.056830689, -0.084965226, 0.015392469, 0.123143959, 0.077425774, -0.030584666,
        0.002146036, 0.082773212, 0.041016907, 0.082827547, 0.233770204, 0.113732897,
        0.173002170, 0.217181117, 0.179352696, 0.298307613, -0.266520626, -0.188863759,
        -0.168718241, -0.125908909, -0.110368799, -0.068592528, -0.072786787, -0.068304990,
        -0.027532886, -0.028059436, -0.110509340, -0.076188651, -0.068805130, -0.059795853,
        0.015551806, 0.021997027, -0.003480658, 0.029749689, 0.008708177, -0.013169977,
        0.032968487, 0.025868162, 0.062725170, 0.118778441, 0.145678654, 0.122604101,
        0.106900849, 0.125905243, 0.145794577, 0.144450204, 0.169570158, 0.180355822,
    ]
}
