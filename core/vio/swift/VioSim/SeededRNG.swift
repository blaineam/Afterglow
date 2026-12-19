// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// SplitMix64: small, seedable, the same numbers on every platform. Every simulator run takes
/// its randomness from named streams of one seed, so changing how one part draws does not shift
/// another part.
public struct SeededRNG: Sendable {
    private var state: UInt64
    public init(seed: UInt64, stream: UInt64 = 0) {
        state = seed &* 0x9E37_79B9_7F4A_7C15 &+ stream &* 0xD1B5_4A32_D192_ED03 &+ 0x2545_F491_4F6C_DD1D
        _ = next(); _ = next()
    }
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// Uniform in [0, 1).
    public mutating func unit() -> Double { Double(next() >> 11) * (1.0 / 9007199254740992.0) }
    public mutating func uniform(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * unit() }
    public mutating func logUniform(_ lo: Double, _ hi: Double) -> Double { exp(uniform(log(lo), log(hi))) }
    public mutating func int(_ n: Int) -> Int { Int(next() % UInt64(n)) }
    public mutating func chance(_ p: Double) -> Bool { unit() < p }
    public mutating func sign() -> Double { chance(0.5) ? 1 : -1 }
    /// Standard normal (Box-Muller, one value per two draws).
    public mutating func gauss() -> Double {
        let u = max(unit(), 1e-300), v = unit()
        return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
    }
    public mutating func gauss3() -> V3 { V3(gauss(), gauss(), gauss()) }
    public mutating func uniform3(_ r: Double) -> V3 { V3(uniform(-r, r), uniform(-r, r), uniform(-r, r)) }
}
