import Foundation
import simd
import AfterglowTrackingCore

/// Metric name to value. A metric that does not apply to a scenario (no pinches, nothing moving) is
/// absent, not zero.
public typealias Metrics = [String: Double]

public enum Better: Sendable { case lower, higher }

public enum HandEval {
    /// Which way is better, for the regression check. Metrics not listed are reported and not gated.
    public static let direction: [String: Better] = [
        "trackedFraction": .higher, "jointErrP50Mm": .lower, "jointErrP95Mm": .lower, "jitterMm": .lower, "shakeMm": .lower, "trailMs": .lower, "lagMs": .lower, "lostRunMeanMs": .lower,
        "handednessCorrect": .higher, "slotSwaps": .lower, "ghostSeconds": .lower,
        "reacquireMeanMs": .lower, "reacquireNever": .lower,
        "pinchPrecision": .higher, "pinchRecall": .higher, "pinchF1": .higher,
        "onsetLatencyMeanMs": .lower, "onsetLatencyP95Ms": .lower, "onsetMissed": .lower,
        "releaseLatencyMeanMs": .lower, "releaseMissed": .lower,
        "falsePinchesPerMin": .lower, "stuckPinchSeconds": .lower,
    ]

    static let renderHz = 60.0
    static let matchRadius: Float = 0.3

    struct Sample {
        var present = false, inView = false, matched = false, gtPinch = false, predPinch = false
        var isRight = false, outRight = false
        var truthJoints: [SIMD3<Float>] = []
        var outJoints: [SIMD3<Float>] = []
        var slot = -1
    }

    /// Truth index to output index for one frame: the most pairs within 0.3 m (the pipeline's delay puts a fast hand's output that far
    /// behind), and among those the least total wrist distance. Two hands a centimetre apart are told apart by the sum: pairing the
    /// closest pair first (what this did) could take a hand's output for its neighbour's whenever the neighbour's was nearer, and
    /// then call a correct tracker's slots swapped and its pinch false (found 2026-12-18 while fixing the solver's slot assignment).
    static func match(_ frame: Frame) -> [Int: Int] {
        var cost = [[Float?]](repeating: [Float?](repeating: nil, count: frame.output.count), count: frame.truth.count)
        for (ti, t) in frame.truth.enumerated() {
            for (oi, o) in frame.output.enumerated() {
                let d = simd_distance(t.joints[0], o.state.joints[0])
                if d < matchRadius { cost[ti][oi] = d }
            }
        }
        var best: (pairs: Int, cost: Float, choice: [Int?])?
        func search(_ t: Int, _ taken: Set<Int>, _ pairs: Int, _ total: Float, _ choice: [Int?]) {
            if t == frame.truth.count {
                if best == nil || pairs > best!.pairs || (pairs == best!.pairs && total < best!.cost) { best = (pairs, total, choice) }
                return
            }
            search(t + 1, taken, pairs, total, choice + [nil])
            for o in frame.output.indices where !taken.contains(o) {
                if let c = cost[t][o] { search(t + 1, taken.union([o]), pairs + 1, total + c, choice + [o]) }
            }
        }
        search(0, [], 0, 0, [])
        var result: [Int: Int] = [:]
        for (t, o) in (best?.choice ?? []).enumerated() { if let o { result[t] = o } }
        return result
    }

    public static func evaluate(_ frames: [Frame]) -> Metrics {
        var m: Metrics = [:]
        let ids = Set(frames.flatMap { $0.truth.map(\.id) }).sorted()
        var series: [Int: [Sample]] = [:]
        for id in ids { series[id] = [Sample](repeating: Sample(), count: frames.count) }
        var ghostFrames = 0
        var swaps = 0
        var lastTruthOfSlot: [Int: Int] = [:]
        var swapped = Set<Int>()   // truth ids that ever traded slots with another
        for (k, frame) in frames.enumerated() {
            let matches = match(frame)
            let matchedOutputs = Set(matches.values)
            ghostFrames += frame.output.indices.filter { !matchedOutputs.contains($0) }.count
            let presentIDs = Set(frame.truth.map(\.id))
            for (ti, t) in frame.truth.enumerated() {
                var s = Sample()
                s.present = true; s.inView = t.inView; s.gtPinch = t.pinched; s.isRight = t.isRight; s.truthJoints = t.joints
                if let oi = matches[ti] {
                    let o = frame.output[oi]
                    s.matched = true; s.predPinch = o.state.pinched; s.outRight = o.state.isRight; s.outJoints = o.state.joints; s.slot = o.slot
                    if let before = lastTruthOfSlot[o.slot], before != t.id, presentIDs.contains(before) { swaps += 1; swapped.insert(t.id); swapped.insert(before) }
                    lastTruthOfSlot[o.slot] = t.id
                }
                series[t.id]![k] = s
            }
        }
        m["ghostSeconds"] = Double(ghostFrames) / renderHz
        m["slotSwaps"] = Double(swaps)

        // Placement.
        var errors: [Double] = []
        var detectable = 0, tracked = 0, handedOK = 0, handedN = 0
        var jitterSquares = 0.0, jitterN = 0
        var shakeSquares = 0.0, shakeN = 0
        var trailNumerator = 0.0, trailSquares = 0.0
        var lagNumerator = 0.0, lagCount = 0
        for id in ids {
            let s = series[id]!
            for k in s.indices where s[k].present && s[k].inView {
                detectable += 1
                if s[k].matched {
                    tracked += 1
                    errors.append(Double(zip(s[k].truthJoints, s[k].outJoints).map { simd_distance($0, $1) }.reduce(0, +) / 21) * 1000)
                    handedN += 1
                    if s[k].isRight == s[k].outRight { handedOK += 1 }
                }
            }
            // Static jitter: only where the hand barely moves (under 3 cm/s), so motion error is not called noise.
            for k in 1..<max(1, s.count) where s[k].matched && s[k - 1].matched && s[k].slot == s[k - 1].slot
                && Double(simd_distance(s[k].truthJoints[0], s[k - 1].truthJoints[0])) * renderHz < 0.03 {
                var sum: Float = 0
                for j in 0..<21 {
                    let d = (s[k].outJoints[j] - s[k - 1].outJoints[j]) - (s[k].truthJoints[j] - s[k - 1].truthJoints[j])
                    sum += simd_length_squared(d)
                }
                jitterSquares += Double(sum / 21) * 1e6; jitterN += 1
            }
            // Shake: how unevenly a moving hand is drawn. The change of each joint's frame-to-frame step (its second difference)
            // against the truth's, where the wrist moves over 10 cm/s: a hand drawn late but evenly scores near zero, one that
            // jumps at each detector result does not. `jitterMm` leaves a moving hand out, so nothing measured this (2027-01-01).
            for k in 2..<max(2, s.count) where (k - 2...k).allSatisfy({ s[$0].matched && s[$0].slot == s[k].slot })
                && Double(simd_distance(s[k].truthJoints[0], s[k - 1].truthJoints[0])) * renderHz > 0.1 {
                var sum: Float = 0
                for j in 0..<21 {
                    let out = s[k].outJoints[j] - 2 * s[k - 1].outJoints[j] + s[k - 2].outJoints[j]
                    let truth = s[k].truthJoints[j] - 2 * s[k - 1].truthJoints[j] + s[k - 2].truthJoints[j]
                    sum += simd_length_squared(out - truth)
                }
                shakeSquares += Double(sum / 21) * 1e6; shakeN += 1
            }
            // Trail: how long ago a moving hand was where it is drawn: the distance it is behind along its path, over its speed (least
            // squares, over 10 cm/s). `lagMs` lines up steps, not places, so one frame's jump onto the hand reads as no lag there: it
            // gave a hand leaving the picture 0 ms, less than the detector's own 80 (2027-01-01).
            for k in 1..<max(1, s.count) where s[k].matched && s[k].inView && s[k - 1].present {
                let velocity = (s[k].truthJoints[0] - s[k - 1].truthJoints[0]) * Float(renderHz)
                guard simd_length(velocity) > 0.1 else { continue }
                trailNumerator += Double(simd_dot(s[k].truthJoints[0] - s[k].outJoints[0], velocity))
                trailSquares += Double(simd_length_squared(velocity))
            }
            // Lag: how many frames behind the truth the output runs, from the wrist's frame-to-frame
            // displacement (so a constant placement bias does not count), when the hand really moves.
            var speeds: [Double] = []
            for k in 1..<max(1, s.count) where s[k].present && s[k - 1].present {
                speeds.append(Double(simd_distance(s[k].truthJoints[0], s[k - 1].truthJoints[0])) * renderHz)
            }
            // A hand whose slot was swapped is not measured: the swap puts the output on the hand at once, which reads as no lag at all
            // (the clasp rows' 15 ms: 50 ms once the slots stopped swapping, with the output between swaps unchanged; 2026-12-18).
            if !speeds.isEmpty, !swapped.contains(id), (speeds.reduce(0) { $0 + $1 * $1 } / Double(speeds.count)).squareRoot() > 0.15 {
                var bestShift = 0, best = Double.infinity, worst = 0.0
                // The same frames for every shift: those within the longest shift after the truth moved (over 0.1 m/s). Frames of a hand
                // standing still add the output's idle jitter to every shift alike and, where the shifted truth stands still and the
                // output does not, a shift-dependent edge, which flattened the curve and let its minimum wander (2026-12-18).
                let maxShift = 18
                var recentlyMoved = [Bool](repeating: false, count: s.count)
                var lastMoved = -1000
                for k in s.indices {
                    if k > 0, s[k].present, s[k - 1].present, Double(simd_distance(s[k].truthJoints[0], s[k - 1].truthJoints[0])) * renderHz > 0.1 { lastMoved = k }
                    recentlyMoved[k] = k - lastMoved <= maxShift
                }
                for shift in 0...maxShift {
                    var total = 0.0, n = 0
                    for k in (maxShift + 1)..<max(maxShift + 1, s.count) where recentlyMoved[k] && s[k].matched && s[k - 1].matched && s[k - shift].present && s[k - shift - 1].present {
                        let out = s[k].outJoints[0] - s[k - 1].outJoints[0]
                        let truth = s[k - shift].truthJoints[0] - s[k - shift - 1].truthJoints[0]
                        total += Double(simd_distance(out, truth)); n += 1
                    }
                    if n > 30, total / Double(n) < best { best = total / Double(n); bestShift = shift }
                    if n > 30 { worst = max(worst, total / Double(n)) }
                }
                // A curve that stays flat across the shifts says nothing about the lag (a hand briefly moving, or tracked in pieces):
                // its minimum lands anywhere in the noise and a change of slots moved it by 50 ms with no change in the output
                // (found 2026-12-18). Counted only when the best shift is at least 15% better than the worst.
                if best.isFinite, best < 0.85 * worst { lagNumerator += Double(bestShift) / renderHz * 1000; lagCount += 1 }
            }
        }
        if detectable > 0 { m["trackedFraction"] = Double(tracked) / Double(detectable) }
        if !errors.isEmpty {
            m["jointErrP50Mm"] = percentile(errors, 0.5); m["jointErrP95Mm"] = percentile(errors, 0.95)
        }
        if handedN > 0 { m["handednessCorrect"] = Double(handedOK) / Double(handedN) }
        if jitterN > 0 { m["jitterMm"] = (jitterSquares / Double(jitterN)).squareRoot() }
        if shakeN > 0 { m["shakeMm"] = (shakeSquares / Double(shakeN)).squareRoot() }
        if trailSquares > 0 { m["trailMs"] = trailNumerator / trailSquares * 1000 }
        if lagCount > 0 { m["lagMs"] = lagNumerator / Double(lagCount) }

        // Reacquisition: from a hand becoming visible to the first result that tracks it.
        var reacquire: [Double] = [], never = 0
        for id in ids {
            let s = series[id]!
            for k in s.indices where s[k].present && s[k].inView && (k == 0 || !(s[k - 1].present && s[k - 1].inView)) {
                var j = k
                while j < s.count && s[j].present && s[j].inView && !s[j].matched { j += 1 }
                if j < s.count && s[j].present && s[j].inView { reacquire.append(Double(j - k) / renderHz * 1000) } else { never += 1 }
            }
        }
        // Runs of lost tracking of a hand that is in view, after it had been tracked.
        var lostRuns: [Double] = []
        for id in ids {
            let s = series[id]!
            var k = 1
            while k < s.count {
                if s[k - 1].matched && s[k].present && s[k].inView && !s[k].matched {
                    var j = k
                    while j < s.count && s[j].present && s[j].inView && !s[j].matched { j += 1 }
                    lostRuns.append(Double(j - k) / renderHz * 1000)
                    k = j
                } else { k += 1 }
            }
        }
        if !lostRuns.isEmpty { m["lostRunMeanMs"] = lostRuns.reduce(0, +) / Double(lostRuns.count) }
        if !reacquire.isEmpty { m["reacquireMeanMs"] = reacquire.reduce(0, +) / Double(reacquire.count) }
        if !reacquire.isEmpty || never > 0 { m["reacquireNever"] = Double(never) }

        // Pinches.
        var tp = 0, fp = 0, fn = 0, anyTruthPinch = false
        var onset: [Double] = [], onsetMissed = 0, release: [Double] = [], releaseMissed = 0, onsetEvents = 0
        var falsePinches = 0, stuckFrames = 0, presentFrames = 0
        for id in ids {
            let s = series[id]!
            var sinceTruth = Int.max / 2   // frames since the truth was last pinched
            for k in s.indices where s[k].present {
                // A hand out of the picture cannot be judged: it only advances the clock.
                if s[k].gtPinch { sinceTruth = 0 } else { sinceTruth += 1 }
                guard s[k].inView else { continue }
                presentFrames += 1
                if s[k].gtPinch { anyTruthPinch = true }
                if s[k].gtPinch && s[k].predPinch { tp += 1 }
                if !s[k].gtPinch && s[k].predPinch { fp += 1 }
                if s[k].gtPinch && !s[k].predPinch { fn += 1 }
                if s[k].predPinch && !s[k].gtPinch && sinceTruth > 30 { stuckFrames += 1 }
                if k > 0 && s[k].predPinch && !s[k - 1].predPinch && !s[k].gtPinch && sinceTruth > 30 { falsePinches += 1 }
                if k > 0 && s[k - 1].present && s[k - 1].inView {
                    if s[k].gtPinch && !s[k - 1].gtPinch {
                        onsetEvents += 1
                        var j = k
                        while j < s.count && j - k < 300 && s[j].gtPinch && !s[j].predPinch { j += 1 }
                        if j < s.count && j - k < 300 && s[j].gtPinch { onset.append(Double(j - k) / renderHz * 1000) } else { onsetMissed += 1 }
                    }
                    if !s[k].gtPinch && s[k - 1].gtPinch {
                        if !s[k].matched { releaseMissed += 1; continue }
                        var j = k
                        while j < s.count && j - k < 300 && !s[j].gtPinch && s[j].predPinch { j += 1 }
                        if j < s.count && j - k < 300 && !s[j].gtPinch { release.append(Double(j - k) / renderHz * 1000) } else { releaseMissed += 1 }
                    }
                }
            }
        }
        m["stuckPinchSeconds"] = Double(stuckFrames) / renderHz
        if presentFrames > 0 { m["falsePinchesPerMin"] = Double(falsePinches) / (Double(presentFrames) / renderHz / 60) }
        if anyTruthPinch {
            m["pinchRecall"] = tp + fn > 0 ? Double(tp) / Double(tp + fn) : 0
            m["pinchPrecision"] = tp + fp > 0 ? Double(tp) / Double(tp + fp) : 0
            let p = m["pinchPrecision"]!, r = m["pinchRecall"]!
            m["pinchF1"] = p + r > 0 ? 2 * p * r / (p + r) : 0
            m["onsetMissed"] = Double(onsetMissed)
            m["releaseMissed"] = Double(releaseMissed)
            if !onset.isEmpty { m["onsetLatencyMeanMs"] = onset.reduce(0, +) / Double(onset.count); m["onsetLatencyP95Ms"] = percentile(onset, 0.95) }
            if !release.isEmpty { m["releaseLatencyMeanMs"] = release.reduce(0, +) / Double(release.count) }
        }
        return m
    }

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, max(0, Int((p * Double(sorted.count)).rounded(.up)) - 1))]
    }
}
