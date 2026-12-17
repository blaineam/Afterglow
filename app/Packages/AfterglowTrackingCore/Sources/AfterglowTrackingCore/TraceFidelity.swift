import Foundation

/// The sim-fidelity gate (hand-tracking.md, M1b): per statistic, sim over real, and whether it is
/// within the plan's tolerance. The plan fixes three tolerances (jitter PSD 1.5x, chirality flips
/// 2x, baseline proxy metrics 25%) and names the rest without one; the choices for those are
/// marked "(chosen)" in `rule`. At least 6 of the 8 counted statistics must agree, on enough data:
/// a recording shorter than `minDurationSeconds`, with fewer than `minOnsetLabels` usable pinch-start
/// labels or `minJitterSpans` stationary windows, cannot pass (the verdict is "insufficient data", which
/// fails the gate), because a short uneventful trace would otherwise agree on the "none of either" rows.
public struct FidelityRow: Equatable, Sendable {
    public var name: String
    public var sim: Double?
    public var real: Double?
    /// sim / real (nil when either is missing or real is 0).
    public var ratio: Double?
    public var rule: String
    public var agrees: Bool
    /// Counted towards the 6-of-8 gate.
    public var counted: Bool
}

public struct FidelityReport: Equatable, Sendable {
    public static let required = 6
    public var rows: [FidelityRow]
    /// What the real data lacks to decide anything (empty when it has enough); the gate fails while it is not.
    public var insufficient: [String] = []
    /// Things that make the comparison unlike for like (other lenses, image sizes); printed, they do not decide.
    public var warnings: [String] = []
    public var counted: [FidelityRow] { rows.filter(\.counted) }
    public var agreeing: Int { counted.filter(\.agrees).count }
    public var passes: Bool { agreeing >= Self.required && insufficient.isEmpty }

    public func text() -> String {
        func n(_ v: Double?) -> String { v.map { String(format: "%10.3f", $0) } ?? "         -" }
        var out = ["statistic                        sim        real      ratio  verdict  rule"]
        for r in rows {
            let ratio = r.ratio.map { String(format: "%7.2fx", $0) } ?? "      -"
            let verdict = r.counted ? (r.agrees ? "agree   " : "DISAGREE") : (r.agrees ? "(agree) " : "(differs)")
            out.append("\(r.name.padding(toLength: 30, withPad: " ", startingAt: 0)) \(n(r.sim)) \(n(r.real)) \(ratio)  \(verdict) \(r.rule)")
        }
        for w in warnings { out.append("warning: \(w)") }
        for i in insufficient { out.append("insufficient data: \(i)") }
        out.append("\(agreeing) of \(counted.count) counted statistics agree (need \(Self.required)): "
                   + (passes ? "GATE PASSES" : insufficient.isEmpty ? "GATE FAILS: the sim is direction-only until refit" : "GATE FAILS: not enough real data to judge (record more, see docs/RECORDING.md)"))
        return out.joined(separator: "\n")
    }
}

public enum TraceFidelity {
    /// Per-minute rates under this on both sides count as the same (a handful of events in a short trace is not a difference).
    public static let rateFloorPerMinute = 0.5
    /// The least real data a verdict rests on.
    public static let minDurationSeconds = 120.0
    public static let minOnsetLabels = 10
    public static let minJitterSpans = 15

    public static func compare(sim: TraceStatistics, real: TraceStatistics) -> FidelityReport {
        var rows: [FidelityRow] = []
        func ratio(_ s: Double?, _ r: Double?) -> Double? { guard let s, let r, r != 0 else { return nil }; return s / r }

        func within(_ s: Double?, _ r: Double?, factor: Double) -> Bool {
            guard let s, let r else { return false }
            if s == 0 && r == 0 { return true }
            guard s > 0, r > 0 else { return false }
            return s / r <= factor && r / s <= factor
        }
        /// Within a share of the real value, either side.
        func near(_ s: Double?, _ r: Double?, share: Double) -> Bool {
            guard let s, let r else { return false }
            return abs(s - r) <= share * abs(r)
        }
        func add(_ name: String, _ s: Double?, _ r: Double?, rule: String, counted: Bool = true, agrees: Bool) {
            rows.append(FidelityRow(name: name, sim: s, real: r, ratio: ratio(s, r), rule: rule, agrees: agrees, counted: counted))
        }

        // 1. Jitter PSD: every band both traces have, within 1.5x.
        var jitterOK = true, anyBand = false
        var simTotal = 0.0, realTotal = 0.0
        var bandRows: [FidelityRow] = []
        for (sb, rb) in zip(sim.jitterBands, real.jitterBands) {
            guard let s = sb.power, let r = rb.power else { continue }
            anyBand = true
            simTotal += s; realTotal += r
            let ok = within(s, r, factor: 1.5)
            if !ok { jitterOK = false }
            bandRows.append(FidelityRow(name: String(format: "  jitter %.1f-%.0f Hz (px^2)", sb.low, sb.high), sim: s, real: r, ratio: ratio(s, r),
                                        rule: "within 1.5x", agrees: ok, counted: false))
        }
        add("jitter PSD 0.5-10 Hz (px^2)", anyBand ? simTotal : nil, anyBand ? realTotal : nil, rule: "every band within 1.5x", agrees: anyBand && jitterOK)
        rows += bandRows

        // 2. Dropout run lengths: mean run within 2x (chosen); both with none counts as the same.
        let noDrops = sim.dropoutRuns.isEmpty && real.dropoutRuns.isEmpty
        add("dropout run length (mean)", sim.dropoutRuns.isEmpty ? nil : sim.dropoutMeanRun, real.dropoutRuns.isEmpty ? nil : real.dropoutMeanRun,
            rule: "mean within 2x (chosen)", agrees: noDrops || within(sim.dropoutRuns.isEmpty ? nil : sim.dropoutMeanRun,
                                                                      real.dropoutRuns.isEmpty ? nil : real.dropoutMeanRun, factor: 2))
        add("  dropout runs >= 3 results (%)", sim.dropoutFractionAtLeast3 * 100, real.dropoutFractionAtLeast3 * 100, rule: "shown, not counted",
            counted: false, agrees: abs(sim.dropoutFractionAtLeast3 - real.dropoutFractionAtLeast3) <= 0.15)

        func rate(_ name: String, _ s: Double, _ r: Double, rule: String) {
            add(name, s, r, rule: rule, agrees: (s <= rateFloorPerMinute && r <= rateFloorPerMinute) || within(s, r, factor: 2))
        }
        rate("chirality flips / min", sim.chiralityFlipsPerMinute, real.chiralityFlipsPerMinute, rule: "within 2x")
        rate("hands lost / min", sim.handsLostPerMinute, real.handsLostPerMinute, rule: "within 2x (chosen)")
        rate("impossible-pose proxy / min", sim.impossiblePosesPerMinute, real.impossiblePosesPerMinute, rule: "within 2x (chosen)")

        // 6. Tip distance at labelled onset: median within 25% (chosen).
        let sOn = sim.tipDistanceAtOnset.count > 0 ? sim.tipDistanceAtOnset.median : nil
        let rOn = real.tipDistanceAtOnset.count > 0 ? real.tipDistanceAtOnset.median : nil
        add("tip distance at onset (median)", sOn, rOn, rule: "within 25% (chosen)", agrees: near(sOn, rOn, share: 0.25))
        let sOff = sim.tipDistanceAtRelease.count > 0 ? sim.tipDistanceAtRelease.median : nil
        let rOff = real.tipDistanceAtRelease.count > 0 ? real.tipDistanceAtRelease.median : nil
        add("  tip distance at release (median)", sOff, rOff, rule: "shown, not counted", counted: false, agrees: near(sOff, rOff, share: 0.25))

        // 7, 8. Baseline proxies: arrival delay and result rate within 25%.
        add("arrival delay median (ms)", sim.arrivalDelayMs.median, real.arrivalDelayMs.median, rule: "within 25%", agrees: near(sim.arrivalDelayMs.median, real.arrivalDelayMs.median, share: 0.25))
        add("  arrival delay p95 (ms)", sim.arrivalDelayMs.p95, real.arrivalDelayMs.p95, rule: "shown, not counted", counted: false, agrees: near(sim.arrivalDelayMs.p95, real.arrivalDelayMs.p95, share: 0.25))
        add("result rate (Hz)", sim.resultRateHz, real.resultRateHz, rule: "within 25%", agrees: near(sim.resultRateHz, real.resultRateHz, share: 0.25))
        add("  capture interval p95 (ms)", sim.captureIntervalMs.p95, real.captureIntervalMs.p95, rule: "shown, not counted", counted: false, agrees: near(sim.captureIntervalMs.p95, real.captureIntervalMs.p95, share: 0.25))
        var report = FidelityReport(rows: rows)
        if real.durationSeconds < minDurationSeconds {
            report.insufficient.append(String(format: "%.0f s of real recording (need %.0f s)", real.durationSeconds, minDurationSeconds))
        }
        if real.tipDistanceAtOnset.count < minOnsetLabels {
            report.insufficient.append("\(real.tipDistanceAtOnset.count) usable pinch-start labels (need \(minOnsetLabels); a label with two hands in view and no side gives none)")
        }
        if real.jitterSpans < minJitterSpans {
            report.insufficient.append("\(real.jitterSpans) stationary jitter windows (need \(minJitterSpans); hold the hand still for 6 s, several times)")
        }
        if real.cameraSources.count > 1 { report.warnings.append("the real traces mix lenses (\(real.cameraSources.joined(separator: ", "))); fit one lens at a time") }
        if real.imageSizes.count > 1 { report.warnings.append("the real traces have different image sizes (\(real.imageSizes.joined(separator: ", ")))") }
        if !sim.cameraSources.isEmpty, !real.cameraSources.isEmpty, Set(sim.cameraSources) != Set(real.cameraSources) {
            report.warnings.append("the sim is the \(sim.cameraSources.joined(separator: ", ")) lens and the real traces are \(real.cameraSources.joined(separator: ", ")): jitter in pixels differs by lens")
        }
        if sim.imageSizes != real.imageSizes && !real.imageSizes.isEmpty {
            report.warnings.append("image sizes differ (sim \(sim.imageSizes.joined(separator: ", ")), real \(real.imageSizes.joined(separator: ", "))); jitter is scaled to the same width, other numbers are not")
        }
        report.warnings.append("pinch labels: the sim's are exact (stamped at the truth's threshold crossing), a device's carry the owner's unmeasured press lag, so the tip-distance rows compare unlike things until that lag is measured")
        return report
    }
}
