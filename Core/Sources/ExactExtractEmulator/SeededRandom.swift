import Foundation

/// A reproducible pseudo-random source.
///
/// Fault injection is only useful if a failure can be replayed. `SystemRandom`
/// gives a test that fails once and passes on rerun, which is worse than no
/// fault injection at all — it trains you to hit rerun. Every fault in
/// ``FaultProfile`` is drawn from one of these, seeded from a value the test
/// chose, so a red run reproduces exactly from its seed.
///
/// SplitMix64 (Steele, Lea & Flood 2014). Chosen because it is eight lines, has
/// no state beyond a `UInt64`, and passes the statistical bar for "decide
/// whether to drop this packet" many times over. It is **not** cryptographic and
/// must never be used as if it were.
public struct SeededRandom: RandomNumberGenerator, Sendable {

    private var state: UInt64

    public init(seed: UInt64) {
        self.state = seed
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// A uniform draw in `0..<1`, for probability comparisons.
    ///
    /// 53 bits of mantissa, the same construction `Double.random(in:)` uses, so
    /// `probability <= 0` never fires and `probability >= 1` always does.
    public mutating func unitInterval() -> Double {
        Double(next() >> 11) * (1.0 / 9_007_199_254_740_992.0)
    }

    /// True with probability `probability`, consuming one draw.
    public mutating func chance(_ probability: Double) -> Bool {
        guard probability > 0 else { return false }
        guard probability < 1 else { return true }
        return unitInterval() < probability
    }
}
