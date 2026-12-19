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
    public var hands = false
    public var what: String

    public func config(seed: UInt64, index: Int, duration: Double? = nil) -> SimConfig {
        // Each scenario gets its own devices for the same seed list.
        SimConfig(scene: scene, motion: motion, duration: duration ?? self.duration, seed: seed &* 1000 &+ UInt64(index),
                  rollingShutter: rollingShutter, thermalRamp: thermalRamp, hands: hands, name: name)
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
    /// The rotation tracker's sweep (plan M2): five simulated minutes each, a random device per
    /// seed. The exit target is on `yawEndDeg` (under 0.5) and `tdErrorMs` (under 5).
    public static let rotationScenarios: [Scenario] = [
        Scenario(name: "rot_room_seated", scene: .room, motion: .seatedLook, duration: 300, what: "5 min seated, looking around"),
        Scenario(name: "rot_room_fast_turns", scene: .room, motion: .fastTurns, duration: 300, what: "5 min with head turns at 150 to 300 deg/s"),
        Scenario(name: "rot_room_standing", scene: .room, motion: .standingSway, duration: 300, what: "5 min standing, swaying a few centimetres"),
        Scenario(name: "rot_room_mixed", scene: .room, motion: .mixed, duration: 300, what: "still, look, lean, fast turns"),
        Scenario(name: "rot_room_walk", scene: .room, motion: .walk, duration: 300, what: "5 min walking a small circle: metres of translation"),
        Scenario(name: "rot_room_still", scene: .room, motion: .still, duration: 300, what: "5 min holding still: almost nothing to observe the time offset with"),
        Scenario(name: "rot_room_seated_hands", scene: .room, motion: .seatedLook, duration: 300, hands: true, what: "two moving hands in view the whole time"),
        Scenario(name: "rot_near_seated_hands", scene: .near, motion: .seatedLook, duration: 300, hands: true, what: "a desk at arm's length, with hands"),
        Scenario(name: "rot_lowtexture_seated", scene: .lowTexture, motion: .seatedLook, duration: 300, what: "blank walls, one small textured patch"),
        Scenario(name: "rot_far_standing", scene: .far, motion: .standingSway, duration: 300, what: "everything 8 to 30 m away"),
        Scenario(name: "rot_room_seated_rolling", scene: .room, motion: .seatedLook, duration: 300, rollingShutter: true, what: "rolling shutter, 5 to 30 ms readout"),
    ]
    /// The 6DoF tracker's sweep (plan M3): one simulated minute each, a random device per seed.
    /// The exit targets are on the seated scenarios: median `ateM` under 0.02, `scaleErrorPct`
    /// under 3, no losses.
    public static let vioScenarios: [Scenario] = [
        Scenario(name: "vio_room_seated", scene: .room, motion: .seatedLook, duration: 60, what: "seated, looking around a furnished room"),
        Scenario(name: "vio_room_seated_hands", scene: .room, motion: .seatedLook, duration: 60, hands: true, what: "seated, two moving hands in view"),
        Scenario(name: "vio_near_seated", scene: .near, motion: .seatedLook, duration: 60, what: "seated at a desk 0.3 to 0.9 m away"),
        Scenario(name: "vio_room_seated_rolling", scene: .room, motion: .seatedLook, duration: 60, rollingShutter: true, what: "seated, rolling shutter of 5 to 30 ms (not modelled by the tracker)"),
        Scenario(name: "vio_room_standing", scene: .room, motion: .standingSway, duration: 60, what: "standing, swaying a few centimetres"),
        Scenario(name: "vio_room_mixed", scene: .room, motion: .mixed, duration: 60, what: "still, look, lean forward and back, fast turns"),
        Scenario(name: "vio_room_fast_turns", scene: .room, motion: .fastTurns, duration: 60, what: "head turns at 150 to 300 deg/s"),
        Scenario(name: "vio_room_walk", scene: .room, motion: .walk, duration: 60, what: "walking a small circle: tens of metres of path"),
        Scenario(name: "vio_room_still", scene: .room, motion: .still, duration: 60, what: "holding still: no parallax, scale not observable"),
        Scenario(name: "vio_lowtexture_seated", scene: .lowTexture, motion: .seatedLook, duration: 60, what: "blank walls, one small textured patch"),
        Scenario(name: "vio_far_standing", scene: .far, motion: .standingSway, duration: 60, what: "everything 8 to 30 m away: almost no parallax"),
        Scenario(name: "vio_room_seated_thermal", scene: .room, motion: .seatedLook, duration: 60, thermalRamp: true, what: "seated, thermal level rises to serious"),
    ]
    /// The scenarios the plan's M3 targets are counted on.
    public static let vioSeated = ["vio_room_seated", "vio_room_seated_hands", "vio_near_seated", "vio_room_seated_thermal"]
    /// Scenario index offsets, so each sweep's devices differ from the others'.
    static let rotationIndexBase = 100, vioIndexBase = 200
    public static func scenarios(for tracker: TrackerKind) -> [Scenario] { tracker == .rotation ? rotationScenarios : tracker == .vio ? vioScenarios : scenarios }
    static func indexBase(for tracker: TrackerKind) -> Int { tracker == .rotation ? rotationIndexBase : tracker == .vio ? vioIndexBase : 0 }

    public static let defaultSeeds: [UInt64] = [1, 2, 3, 4, 5]
    /// Seeds kept out of the baseline. Not a clean held-out set any more: stages 2 and 3 looked
    /// at them when deciding on changes (README, "held-out" numbers).
    public static let heldOutSeeds: [UInt64] = [101, 102, 103, 104, 105]
    /// Seeds no one has tuned on: run them only to report a result, never to choose a change.
    /// First run on 2026-12-18 after the review fixes; from then on they are as used as the others.
    public static let freshSeeds: [UInt64] = [201, 202, 203, 204, 205, 206, 207, 208, 209, 210]

    public struct Row: Sendable {
        public var scenario: String
        public var runs: [Metrics]
        public init(scenario: String, runs: [Metrics]) { self.scenario = scenario; self.runs = runs }
        /// Metrics that are counts over the runs: the summary is their sum (as median and worst).
        public static let summed: Set<String> = ["neverInitialisedRuns"]
        /// name -> (median, worst) over the seeds that have the metric; for a summed metric, the sum.
        public var summary: [(name: String, median: Double, worst: Double)] {
            var names: [String] = []
            var values: [String: [Double]] = [:]
            for r in runs { for (n, v) in r.gated { if values[n] == nil { names.append(n) }; values[n, default: []].append(v) } }
            return names.map { n in
                let s = values[n]!.sorted()
                if Row.summed.contains(n) { let t = s.reduce(0, +); return (n, t, t) }
                return (n, s[s.count / 2], s[s.count - 1])
            }
        }
        public var runtimeUs: Double? {
            let r = runs.compactMap(\.runtimeUsPerFrame).sorted()
            return r.isEmpty ? nil : r[r.count / 2]
        }
    }

    /// The simulator configuration of one run of the tracker's suite.
    public static func config(tracker: TrackerKind, scenario index: Int, seed: UInt64, duration: Double? = nil) -> SimConfig {
        scenarios(for: tracker)[index].config(seed: seed, index: indexBase(for: tracker) + index, duration: duration)
    }

    /// One scored run of a scenario of the tracker's suite.
    public static func runOne(tracker: TrackerKind, scenario index: Int, seed: UInt64, duration: Double? = nil, measureRuntime: Bool = false) -> Metrics? {
        let sim = Simulator.run(config(tracker: tracker, scenario: index, seed: seed, duration: duration))
        guard let r = Replay.run(sim.trace, tracker: tracker, measureRuntime: measureRuntime) else { return nil }
        return Scorer.score(r, groundTruth: sim.trace.groundTruth, truth: sim.trace.header.truth,
                            reportedCamera: sim.trace.header.camera, reportedExtrinsic: sim.trace.header.imuFromCamera)
    }

    /// Every scenario of the tracker's suite over the seeds. `jobs` runs that many simulations
    /// side by side; each run is independent and seeded, so the numbers do not depend on it.
    public static func run(tracker: TrackerKind = .deadReckoning, seeds: [UInt64] = defaultSeeds, only: String? = nil, duration: Double? = nil,
                           measureRuntime: Bool = false, jobs: Int = 1) -> [Row] {
        let list = scenarios(for: tracker)
        let picked = list.indices.filter { only == nil || list[$0].name == only }
        let work = picked.flatMap { i in seeds.map { (i, $0) } }
        let results = Results(count: work.count)
        if jobs <= 1 {
            for (k, w) in work.enumerated() { results.set(k, runOne(tracker: tracker, scenario: w.0, seed: w.1, duration: duration, measureRuntime: measureRuntime)) }
        } else {
            let next = Counter()
            DispatchQueue.concurrentPerform(iterations: min(jobs, work.count)) { _ in
                while let k = next.take(below: work.count) {
                    results.set(k, runOne(tracker: tracker, scenario: work[k].0, seed: work[k].1, duration: duration, measureRuntime: measureRuntime))
                }
            }
        }
        let all = results.values
        return picked.enumerated().map { (n, i) in
            Row(scenario: list[i].name, runs: (0..<seeds.count).compactMap { all[n * seeds.count + $0] })
        }
    }

    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var store: [Metrics?]
        init(count: Int) { store = Array(repeating: nil, count: count) }
        func set(_ i: Int, _ m: Metrics?) { lock.lock(); store[i] = m; lock.unlock() }
        var values: [Metrics?] { lock.lock(); defer { lock.unlock() }; return store }
    }
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func take(below limit: Int) -> Int? { lock.lock(); defer { lock.unlock() }; if n >= limit { return nil }; n += 1; return n - 1 }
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
        case "lossCount", "neverInitialisedRuns": return 0
        case "unscoredPct", "ateVsConstPct": return 0.1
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
        let position = rows.contains { $0.runs.contains(where: \.positionEstimated) }
        let cols = (position ? ["ateM", "ateVsConstPct", "rpeTransM"] : []) + ["rpeRotDeg", "yawEndDeg", "yawMaxDeg", "yawDriftDegPerMin", "tiltRmsDeg"] + (position ? ["scaleErrorPct"] : [])
            + ["tdErrorMs", "imuRateErrorPct", "frameRateErrorPct", "lossCount", "initS", "unscoredPct", "neverInitialisedRuns"]
        let heads = (position ? ["ATE m", "ATE/still %", "RPE1s m"] : []) + ["RPE1s deg", "yaw end deg", "yaw max deg", "yaw deg/min", "tilt deg"] + (position ? ["scale %"] : [])
            + ["td ms", "imuHz err %", "frameHz err %", "losses", "init s", "unscored %", "no init"]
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
