import Foundation

/// The Bluetooth SIG Illuminance characteristic (0x2AFB) is a uint24
/// little-endian count of hundredths of a lux. The all-ones value is
/// unknown. No other sensor, screen setting or image can supply this field.
struct Illuminance: Equatable, Sendable {
    static let characteristic = "2AFB"
    let hundredths: Int

    init?(bytes: Data) {
        guard bytes.count == 3 else { return nil }
        let raw = bytes.reversed().reduce(0) { ($0 << 8) | Int($1) }
        guard raw != 0xFF_FFFF else { return nil }
        hundredths = raw
    }

    init?(lux: Double) {
        guard lux.isFinite, (0...167_772.14).contains(lux) else { return nil }
        hundredths = Int((lux * 100).rounded())
    }

    var lux: Double { Double(hundredths) / 100 }

    /// The history must always be comma-separated, even in a locale with a
    /// decimal comma. Keep exact sensor precision without a grouping mark.
    var csv: String {
        let fraction = hundredths % 100
        let whole = String(hundredths / 100)
        guard fraction != 0 else { return whole }
        let suffix = fraction % 10 == 0 ? String(fraction / 10) : String(format: "%02d", fraction)
        return whole + "." + suffix
    }
}
