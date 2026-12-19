// The scored suite: named scenarios, each run over several seeds (so several random devices),
// a baseline file and the regression check.
// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

public struct Scenario: Sendable {
    public var name: String
    public var scene: SceneKind
    public var motion: MotionKind
    public var duration: Double
    public var rollingShutter = false
    public var thermalRamp = false
    public var what: String

    public func config(seed: UInt64, index: Int, duration: Double? = nil) -> SimConfig {
        // Each scenario gets its own devices for the same seed list.
        SimConfig(scene: scene, motion: motion, duration: duration ?? self.duration, seed: seed &* 1000 &+ UInt64(index),
                  rollingShutter: rollingShutter, thermalRamp: thermalRamp, name: name)
    }
}

public enum Suite {
    public static let scenarios: [Scenario] = [
        Scenario(name: "room_seated", scene: .room, motion: .seatedLook, duration: 20, what: "seated, looking around a furnished room"),
        Scenario(name: "room_fast_turns", scene: .room, motion: .fastTurns, duration: 20, what: "head turns at 150 to 300 deg/s"),
        Scenario(name: "room_still", scene: .room, motion: .still, duration: 20, what: "holding still (tremor only)"),
        Scenario(name: "room_standing", scene: .room, motion: .standingSway, duration: 20, what: "standing sway of a few centimetres"),
        Scenario(name: "room_walk", scene: .room, motion: .walk, duration: 30, what: "walking a small circle with step bob"),
        Scenario(name: "room_mixed", scene: .room, motion: .mixed, duration: 30, what: "still, look, lean forward and back, fast turns"),
        Scenario(name: "lowtexture_seated", scene: .lowTexture, motion: .seatedLook, duration: 20, what: "blank walls, one small textured patch"),
        Scenario(name: "lowtexture_fast_turns", scene: .lowTexture, motion: .fastTurns, duration: 20, what: "blank walls and fast turns"),
        Scenario(name: "near_seated", scene: .near, motion: .seatedLook, duration: 20, what: "a desk at 0.3 to 0.9 m"),
        Scenario(name: "near_mixed", scene: .near, motion: .mixed, duration: 30, what: "desk, with a lean and fast turns"),
        Scenario(name: "far_standing", scene: .far, motion: .standingSway, duration: 20, what: "everything 8 to 30 m away, little parallax"),
        Scenario(name: "far_walk", scene: .far, motion: .walk, duration: 30, what: "walking with a far scene"),
        Scenario(name: "room_seated_rolling", scene: .room, motion: .seatedLook, duration: 20, rollingShutter: true, what: "rolling shutter, 5 to 30 ms readout"),
        Scenario(name: "room_seated_thermal", scene: .room, motion: .seatedLook, duration: 20, thermalRamp: true, what: "thermal level rises to serious"),
    ]
    public static let defaultSeeds: [UInt64] = [1, 2, 3, 4, 5]
    /// Seeds no baseline or tuning run uses, for checking that a change generalises.
    public static let heldOutSeeds: [UInt64] = [101, 102, 103, 104, 105]

    public struct Row: Sendable {
        public var scenario: String
        public var runs: [Metrics]
        public init(scenario: String, runs: [Metrics]) { self.scenario = scenario; self.runs = runs }
        /// name -> (median, worst) over the seeds that have the metric.
        public var summary: [(name: String, median: Double, worst: Double)] {
            var names: [String] = []
            var values: [String: [Double]] = [:]
            for r in runs { for (n, v) in r.gated { if values[n] == nil { names.append(n) }; values[n, default: []].append(v) } }
            return names.map { n in
                let s = values[n]!.sorted()
                return (n, s[s.count / 2], s[s.count - 1])
            }
        }
        public var runtimeUs: Double? {
            let r = runs.compactMap(\.runtimeUsPerFrame).sorted()
            return r.isEmpty ? nil : r[r.count / 2]
        }
    }

    public static func run(tracker: TrackerKind = .deadReckoning, seeds: [UInt64] = defaultSeeds, only: String? = nil, measureRuntime: Bool = false) -> [Row] {
        var rows: [Row] = []
        for (i, s) in scenarios.enumerated() where only == nil || s.name == only {
            var runs: [Metrics] = []
            for seed in seeds {
                let sim = Simulator.run(s.config(seed: seed, index: i))
                guard let r = Replay.run(sim.trace, tracker: tracker, measureRuntime: measureRuntime) else { continue }
                runs.append(Scorer.score(r, groundTruth: sim.trace.groundTruth, truth: sim.trace.header.truth))
            }
            rows.append(Row(scenario: s.name, runs: runs))
        }
        return rows
    }

    // MARK: Baseline

    public static let baselineFormat = "afterglow-vio-baseline/1"

    public static func baseline(_ rows: [Row], tracker: TrackerKind, seeds: [UInt64]) -> String {
        var out = "{\n  \"format\": \(jsonString(baselineFormat)),\n  \"tracker\": \(jsonString(tracker.rawValue)),\n  \"seeds\": [\(seeds.map(String.init).joined(separator: ", "))],\n  \"scenarios\": {\n"
        for (i, r) in rows.enumerated() {
            out += "    \(jsonString(r.scenario)): {\n"
            let s = r.summary
            for (k, m) in s.enumerated() {
                out += "      \(jsonString(m.name)): {\"median\": \(num(m.median)), \"worst\": \(num(m.worst))}\(k + 1 < s.count ? "," : "")\n"
            }
            out += "    }\(i + 1 < rows.count ? "," : "")\n"
        }
        return out + "  }\n}\n"
    }

    /// Slack on top of the 5%: a floor below which a change is noise, per metric.
    static func floor(_ metric: String) -> Double {
        switch metric {
        case "ateM", "rpeTransM": return 1e-4
        case "lossCount": return 0
        case "initS": return 1e-3
        default: return 1e-3
        }
    }

    /// Every way the rows are worse than the baseline: a gated metric's median or worst over 5%
    /// (plus the floor) above it, a metric or scenario that disappeared, or different seeds.
    public static func regressions(_ rows: [Row], against baselineText: String, tracker: TrackerKind, seeds: [UInt64], tolerance: Double = 0.05) -> [String] {
        guard let b = JSON.parse(Substring(baselineText)), b["format"]?.string == baselineFormat, case .object(let scen)? = b["scenarios"] else {
            return ["the baseline is not an \(baselineFormat) file"]
        }
        var bad: [String] = []
        if b["tracker"]?.string != tracker.rawValue { bad.append("baseline is for tracker \(b["tracker"]?.string ?? "?"), not \(tracker.rawValue)") }
        if b["seeds"]?.array?.compactMap(\.int).map(UInt64.init) != seeds { bad.append("baseline seeds differ from the seeds run") }
        let have = Set(rows.map(\.scenario))
        for name in scen.keys.sorted() where !have.contains(name) { bad.append("\(name): in the baseline but not run") }
        for r in rows {
            guard case .object(let base)? = scen[r.scenario] else { bad.append("\(r.scenario): not in the baseline"); continue }
            let now = r.summary
            for name in base.keys.sorted() where !now.contains(where: { $0.name == name }) { bad.append("\(r.scenario) \(name): in the baseline but no longer measured") }
            for m in now {
                guard let bm = base[m.name]?["median"]?.double, let bw = base[m.name]?["worst"]?.double else { continue }
                if m.median > bm * (1 + tolerance) + floor(m.name) { bad.append("\(r.scenario) \(m.name) median: \(fmt(m.median)) vs baseline \(fmt(bm))") }
                if m.worst > bw * (1 + tolerance) + floor(m.name) { bad.append("\(r.scenario) \(m.name) worst: \(fmt(m.worst)) vs baseline \(fmt(bw))") }
            }
        }
        return bad
    }

    // MARK: Report

    static func fmt(_ x: Double?) -> String {
        guard let x else { return "-" }
        if x == 0 { return "0" }
        let a = abs(x)
        return a >= 1000 ? String(format: "%.0f", x) : a >= 10 ? String(format: "%.1f", x) : a >= 0.1 ? String(format: "%.3f", x) : String(format: "%.2e", x)
    }

    /// The table: per scenario, the median over seeds (worst in brackets).
    public static func table(_ rows: [Row]) -> String {
        let cols = ["ateM", "rpeTransM", "rpeRotDeg", "yawDriftDegPerMin", "scaleErrorPct", "tdErrorMs", "imuRateErrorPct", "frameRateErrorPct", "lossCount", "initS"]
        let heads = ["ATE m", "RPE1s m", "RPE1s deg", "yaw deg/min", "scale %", "td ms", "imuHz err %", "frameHz err %", "losses", "init s"]
        var lines = [(["scenario"] + heads + ["us/frame"])]
        for r in rows {
            let s = r.summary
            var line = [r.scenario]
            for c in cols {
                if let m = s.first(where: { $0.name == c }) { line.append("\(fmt(m.median)) (\(fmt(m.worst)))") } else { line.append("-") }
            }
            line.append(fmt(r.runtimeUs))
            lines.append(line)
        }
        let widths = (0..<lines[0].count).map { c in lines.map { $0[c].count }.max()! }
        return lines.map { l in l.enumerated().map { $0.element.padding(toLength: widths[$0.offset], withPad: " ", startingAt: 0) }.joined(separator: "  ") }.joined(separator: "\n") + "\n"
    }
}
