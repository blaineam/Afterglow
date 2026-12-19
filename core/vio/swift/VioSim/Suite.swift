// The scored suite: named scenarios, each run over several seeds (so several random devices),
// a baseline file and the regression check.
// SPDX-License-Identifier: AGPL-3.0-or-later
import AGVio
import Foundation

public struct Scenario: Sendable {
    public var name: String
    public var scene: SceneKind
    public var motion: MotionKind
    public var duration: Double
    public var rollingShutter = false
    public var thermalRamp = false
    public var hands = false
    public var dim = false
    public var phonePlane = false
    public var modelledCost = false
    public var what: String

    public func config(seed: UInt64, index: Int, duration: Double? = nil) -> SimConfig {
        // Each scenario gets its own devices for the same seed list.
        var c = SimConfig(scene: scene, motion: motion, duration: duration ?? self.duration, seed: seed &* 1000 &+ UInt64(index),
                          rollingShutter: rollingShutter, thermalRamp: thermalRamp, hands: hands, name: name)
        c.dim = dim; c.phonePlane = phonePlane; c.modelledCost = modelledCost
        return c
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
    /// The end-to-end sweep with pixels: rendered images, the core's front-end, the 6DoF filter.
    /// Six scenario families (and hands as occluders), 30 simulated seconds each, a random
    /// device and a random image size per seed. Run with `images: false` the same runs take
    /// the simulator's feature tracks instead, for a like-for-like comparison.
    public static let imageScenarios: [Scenario] = [
        Scenario(name: "img_room_seated", scene: .room, motion: .seatedLook, duration: 30, what: "seated, looking around a furnished room"),
        Scenario(name: "img_room_standing", scene: .room, motion: .standingSway, duration: 30, what: "standing, swaying a few centimetres"),
        Scenario(name: "img_room_fast_turns", scene: .room, motion: .fastTurns, duration: 30, what: "head turns at 150 to 300 deg/s"),
        Scenario(name: "img_room_walk", scene: .room, motion: .walk, duration: 30, what: "walking a small circle"),
        Scenario(name: "img_lowtexture_seated", scene: .lowTexture, motion: .seatedLook, duration: 30, what: "faint walls, one textured patch, a few marks"),
        Scenario(name: "img_far_standing", scene: .far, motion: .standingSway, duration: 30, what: "ground and facades 8 to 30 m away"),
        Scenario(name: "img_room_seated_hands", scene: .room, motion: .seatedLook, duration: 30, hands: true, what: "seated, two hands in front of the camera hiding the room"),
        // Since stage C: what every phone camera has and the first seven do not.
        Scenario(name: "img_room_seated_rolling", scene: .room, motion: .seatedLook, duration: 30, rollingShutter: true, what: "seated, rolling shutter of 5 to 30 ms (not modelled by the tracker)"),
        Scenario(name: "img_room_fast_turns_rolling", scene: .room, motion: .fastTurns, duration: 30, rollingShutter: true, what: "head turns at 150 to 300 deg/s, rolling shutter of 5 to 30 ms"),
        Scenario(name: "img_room_fast_turns_dim", scene: .room, motion: .fastTurns, duration: 30, dim: true, what: "head turns in a dim room: exposure half to all of the frame interval, more noise"),
        Scenario(name: "img_room_seated_phone", scene: .room, motion: .seatedLook, duration: 20, rollingShutter: true, thermalRamp: true, phonePlane: true, modelledCost: true,
                 what: "the phone's path: 1920-wide plane, padded stride, rolling shutter, thermal ramp, modelled cost (budget ladder)"),
    ]
    /// The scenario families the end-to-end table is reported by.
    public static let imageFamilies: [(family: String, scenarios: [String])] = [
        ("seated", ["img_room_seated", "img_room_seated_hands"]), ("standing", ["img_room_standing"]), ("turns", ["img_room_fast_turns"]),
        ("walk", ["img_room_walk"]), ("low texture", ["img_lowtexture_seated"]), ("far", ["img_far_standing"]),
        ("rolling", ["img_room_seated_rolling", "img_room_fast_turns_rolling"]), ("dim turns", ["img_room_fast_turns_dim"]), ("phone plane", ["img_room_seated_phone"]),
    ]
    /// The families of the first seven image scenarios (the stage B before/after comparison).
    public static let imageFamiliesStageB = 6
    static let imageIndexBase = 300
    /// The scenarios the plan's M3 targets are counted on.
    public static let vioSeated = ["vio_room_seated", "vio_room_seated_hands", "vio_near_seated", "vio_room_seated_thermal"]
    /// Scenario index offsets, so each sweep's devices differ from the others'.
    static let rotationIndexBase = 100, vioIndexBase = 200
    public static func scenarios(for tracker: TrackerKind, images: Bool = false) -> [Scenario] {
        images ? imageScenarios : tracker == .rotation ? rotationScenarios : tracker == .vio ? vioScenarios : scenarios
    }
    static func indexBase(for tracker: TrackerKind, images: Bool = false) -> Int {
        images ? imageIndexBase : tracker == .rotation ? rotationIndexBase : tracker == .vio ? vioIndexBase : 0
    }

    public static let defaultSeeds: [UInt64] = [1, 2, 3, 4, 5]
    /// Seeds kept out of the baseline. Not a clean held-out set: stages 2, 3, 5 and B looked at
    /// them when deciding on changes (README, "held-out" numbers). Seen.
    public static let heldOutSeeds: [UInt64] = [101, 102, 103, 104, 105]
    /// First run on 2026-12-18 (stage A); their failures were seen before stage B's changes were
    /// designed, so from stage B on they are as used as the others. Seen.
    public static let freshSeeds: [UInt64] = [201, 202, 203, 204, 205, 206, 207, 208, 209, 210]
    /// Seeds no change was designed on: drawn for stage C (2026-12-19) and run only at its end,
    /// once, to report. From then on they are as used as the others.
    public static let unseenSeeds: [UInt64] = [301, 302, 303, 304, 305, 306, 307, 308, 309, 310]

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
                return (n, s[s.count / 2], Suite.higherIsBetter.contains(n) ? s[0] : s[s.count - 1])
            }
        }
        public var runtimeUs: Double? {
            let r = runs.compactMap(\.runtimeUsPerFrame).sorted()
            return r.isEmpty ? nil : r[r.count / 2]
        }
    }

    /// The simulator configuration of one run of the tracker's suite (or of the image suite).
    public static func config(tracker: TrackerKind, scenario index: Int, seed: UInt64, duration: Double? = nil, images: Bool = false) -> SimConfig {
        scenarios(for: tracker, images: images)[index].config(seed: seed, index: indexBase(for: tracker, images: images) + index, duration: duration)
    }

    /// How a run of the image suite is fed: rendered images through the core's front-end, or
    /// the same run's simulated feature tracks.
    public enum Input: String, Sendable { case features, pixels }

    /// One scored run of a scenario of the tracker's suite. With `images`, a scenario of the
    /// image suite, fed by `input`.
    public static func runOne(tracker: TrackerKind, scenario index: Int, seed: UInt64, duration: Double? = nil, measureRuntime: Bool = false,
                              images: Bool = false, input: Input = .pixels) -> Metrics? {
        let sim = Simulator.run(config(tracker: tracker, scenario: index, seed: seed, duration: duration, images: images))
        if images && input == .pixels {
            guard let renderer = ImageRenderer(sim) else { return nil }
            let rec = FrontEndRecorder(renderer: renderer, run: sim, stride: 2)
            // The front-end's own cost: the same images through a second core whose tracker is
            // dead reckoning (a few microseconds), timed. Wall clock: reported, never gated.
            let shadow = measureRuntime ? Tracker(kind: .deadReckoning, camera: sim.trace.header.camera, imuFromCamera: sim.trace.header.imuFromCamera) : nil
            var shadowImu = 0
            let imu = sim.trace.events.compactMap { if case .imu(let s) = $0 { return s } else { return nil } }
            let clock = ContinuousClock()
            var spent = Duration.zero, timedImages = 0
            guard let r = Replay.runImages(sim.trace, tracker: tracker, measureRuntime: measureRuntime,
                                           image: { i, f in renderer.render(frame: i, stamp: f.t, exposureNs: f.exposure) },
                                           observe: { i, img, t in
                                               rec.record(frame: i, tracker: t, image: img)
                                               if let shadow {
                                                   while shadowImu < imu.count && imu[shadowImu].t <= img.t { shadow.push(imu[shadowImu]); shadowImu += 1 }
                                                   spent += clock.measure { shadow.push(img) }
                                                   timedImages += 1
                                               }
                                           },
                                           cost: sim.config.modelledCost ? { _, t in modelledCostNs(t.frontEndStats, landmarks: t.calibration.featureBudget / 4) } : nil) else { return nil }
            var m = Scorer.score(r, groundTruth: sim.trace.groundTruth, truth: sim.trace.header.truth,
                                 reportedCamera: sim.trace.header.camera, reportedExtrinsic: sim.trace.header.imuFromCamera)
            m.frontEnd = rec.metrics()
            if timedImages > 0 {
                let c = spent.components
                m.frontEnd?.costUsPerImage = (Double(c.seconds) + Double(c.attoseconds) * 1e-18) / Double(timedImages) * 1e6
            }
            return m
        }
        guard let r = Replay.run(sim.trace, tracker: tracker, measureRuntime: measureRuntime) else { return nil }
        return Scorer.score(r, groundTruth: sim.trace.groundTruth, truth: sim.trace.header.truth,
                            reportedCamera: sim.trace.header.camera, reportedExtrinsic: sim.trace.header.imuFromCamera)
    }

    /// The cost of one image the image suite reports to the core when a scenario asks for it
    /// (`modelledCost`): 5 ns a working pixel, 12 us a track, and the filter's update growing
    /// with the square of its landmarks (0.25 us each squared). Deterministic, so the gate stays
    /// repeatable; chosen so a 1920-wide plane does not fit a 60 Hz share at nominal and the
    /// ladder must act as the thermal level rises. A model, not a measurement of any phone.
    public static func modelledCostNs(_ s: ag_frontend_stats, landmarks: Int) -> Int64 {
        let px = Double(s.image_width) * Double(s.image_height)
        let lm = Double(max(0, landmarks))
        return Int64((5 * px + 12_000 * Double(s.features) + 250 * lm * lm).rounded())
    }

    /// Every scenario of the tracker's suite over the seeds. `jobs` runs that many simulations
    /// side by side; each run is independent and seeded, so the numbers do not depend on it.
    public static func run(tracker: TrackerKind = .deadReckoning, seeds: [UInt64] = defaultSeeds, only: String? = nil, duration: Double? = nil,
                           measureRuntime: Bool = false, jobs: Int = 1, images: Bool = false, input: Input = .pixels) -> [Row] {
        let list = scenarios(for: tracker, images: images)
        let picked = list.indices.filter { only == nil || list[$0].name == only }
        let work = picked.flatMap { i in seeds.map { (i, $0) } }
        let results = Results(count: work.count)
        if jobs <= 1 {
            for (k, w) in work.enumerated() { results.set(k, runOne(tracker: tracker, scenario: w.0, seed: w.1, duration: duration, measureRuntime: measureRuntime, images: images, input: input)) }
        } else {
            let next = Counter()
            DispatchQueue.concurrentPerform(iterations: min(jobs, work.count)) { _ in
                while let k = next.take(below: work.count) {
                    results.set(k, runOne(tracker: tracker, scenario: work[k].0, seed: work[k].1, duration: duration, measureRuntime: measureRuntime, images: images, input: input))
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

    /// Gated metrics where more is better (the worst over seeds is the smallest): a front-end
    /// that tracks fewer points, or for less long, must not pass for a better one.
    public static let higherIsBetter: Set<String> = ["feFeaturesPerImage", "feTrackLenMedian"]

    /// Absolute ceilings of the image suite, on every run (not relative to a baseline, so a
    /// baseline cannot lock a failure in): a run the tracker reported good for at least half its
    /// poses may not be further off than this. 0.30 m: the walking runs sit at 0.10 to 0.19 m
    /// while reported good (measured 2026-12-19); the ceiling is there to stop the metres-off
    /// runs that said "good" (0.67 to 8.4 m before stage B's honesty checks) coming back.
    public static let imageCeilings: [String: Double] = ["goodRunAteM": 0.30]

    /// Slack on top of the 5%: a floor below which a change is noise, per metric.
    static func floor(_ metric: String) -> Double {
        switch metric {
        case "ateM", "rpeTransM": return 1e-4
        case "lossCount", "neverInitialisedRuns": return 0
        case "unscoredPct", "ateVsConstPct": return 0.1
        case "initS": return 1e-3
        case "feFeaturesPerImage", "feTrackLenMedian": return 0.5
        default: return 1e-3
        }
    }

    /// Every way the rows are worse than the baseline: a gated metric's median or worst over 5%
    /// (plus the floor) above it, a metric or scenario that disappeared, or different seeds.
    public static func regressions(_ rows: [Row], against baselineText: String, tracker: TrackerKind, seeds: [UInt64], tolerance: Double = 0.05,
                                   ceilings: [String: Double] = [:]) -> [String] {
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
                if higherIsBetter.contains(m.name) {
                    if m.median < bm * (1 - tolerance) - floor(m.name) { bad.append("\(r.scenario) \(m.name) median: \(fmt(m.median)) vs baseline \(fmt(bm)) (higher is better)") }
                    if m.worst < bw * (1 - tolerance) - floor(m.name) { bad.append("\(r.scenario) \(m.name) worst: \(fmt(m.worst)) vs baseline \(fmt(bw)) (higher is better)") }
                    continue
                }
                if m.median > bm * (1 + tolerance) + floor(m.name) { bad.append("\(r.scenario) \(m.name) median: \(fmt(m.median)) vs baseline \(fmt(bm))") }
                if m.worst > bw * (1 + tolerance) + floor(m.name) { bad.append("\(r.scenario) \(m.name) worst: \(fmt(m.worst)) vs baseline \(fmt(bw))") }
            }
            for (k, run) in r.runs.enumerated() {
                for (name, v) in run.gated {
                    guard let c = ceilings[name], v > c else { continue }
                    bad.append("\(r.scenario) seed \(k < seeds.count ? String(seeds[k]) : "?") \(name): \(fmt(v)) over the absolute ceiling \(fmt(c))")
                }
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

    /// The front-end's table (image suite): per scenario, the median over seeds (worst in brackets).
    public static func frontEndTable(_ rows: [Row]) -> String {
        func cell(_ v: [Double], worstHigh: Bool = true, digits: Int = 2) -> String {
            guard !v.isEmpty else { return "-" }
            let s = v.sorted()
            return String(format: "%.\(digits)f (%.\(digits)f)", s[s.count / 2], worstHigh ? s[s.count - 1] : s[0])
        }
        var lines = [["scenario", "image px", "features", "track len", "err px", "err p90 px", "outliers %", "lost %", "fast-turn lost %", "RANSAC %", "us/image"]]
        for r in rows {
            let f = r.runs.compactMap(\.frontEnd)
            guard !f.isEmpty else { continue }
            let sizes = f.map { "\($0.imageWidth)" }.joined(separator: ",")
            lines.append([r.scenario, sizes, cell(f.map(\.featuresPerImage), worstHigh: false, digits: 0), cell(f.map(\.trackLengthMedian), worstHigh: false, digits: 0),
                          cell(f.map(\.errorMedianPx)), cell(f.map(\.errorP90Px)), cell(f.map(\.outlierPct), digits: 1), cell(f.map(\.lostPct), digits: 1),
                          cell(f.compactMap(\.fastTurnLossPct), digits: 1), cell(f.map(\.geometryRejectPct), digits: 1), cell(f.compactMap(\.costUsPerImage), digits: 0)])
        }
        let widths = (0..<lines[0].count).map { c in lines.map { $0[c].count }.max()! }
        return lines.map { l in l.enumerated().map { $0.element.padding(toLength: widths[$0.offset], withPad: " ", startingAt: 0) }.joined(separator: "  ") }.joined(separator: "\n") + "\n"
    }

    /// The end-to-end summary by scenario family (image suite): medians over every run of the
    /// family. A run that never initialised counts as an infinite ATE. Both scale metrics, each
    /// with the number of runs that have one (a run that never initialised, or whose true path
    /// spread 2 cm or less, has none); "under 3%" counts the runs without one as misses. "good
    /// worst" is the largest ATE of a run reported good at least half the time.
    public static func familyTable(_ rows: [Row]) -> String {
        var lines = [["family", "runs", "ATE cm", "whole-run ATE cm", "ATE/still %", "scale % [n]", "scale est-on-truth % [n]", "under 3% (est-on-truth)",
                      "RPE1s cm", "losses", "no init", "unscored % med (worst)", "good % med", "good worst ATE cm", "init s"]]
        func med(_ v: [Double]) -> String {
            guard !v.isEmpty else { return "-" }
            let s = v.sorted(); let m = s[s.count / 2]
            return m.isFinite ? String(format: "%.2f", m) : "inf"
        }
        for fam in imageFamilies {
            let runs = rows.filter { fam.scenarios.contains($0.scenario) }.flatMap(\.runs)
            guard !runs.isEmpty else { continue }
            let s1 = runs.compactMap(\.scaleErrorPct), s2 = runs.compactMap(\.motionScaleErrorPct)
            let unscored = runs.map(\.unscoredPct).sorted()
            let good = runs.filter { $0.initialised && $0.healthyFraction >= 0.5 }.map { $0.ateM * 100 }
            lines.append([fam.family, "\(runs.count)", med(runs.map { $0.initialised ? $0.ateM * 100 : .infinity }),
                          med(runs.map { ($0.wholeRunAteM ?? .infinity) * 100 }), med(runs.map { $0.ateVsConstPct ?? .infinity }),
                          "\(med(s1)) [\(s1.count)]", "\(med(s2)) [\(s2.count)]", "\(s2.filter { $0 < 3 }.count) of \(runs.count)",
                          med(runs.filter(\.initialised).map { $0.rpeTransM * 100 }),
                          "\(runs.map(\.lossCount).reduce(0, +))", "\(runs.filter { !$0.initialised }.count)",
                          String(format: "%.0f (%.0f)", unscored[unscored.count / 2], unscored.last ?? 0), med(runs.map { $0.healthyFraction * 100 }),
                          good.isEmpty ? "-" : String(format: "%.1f", good.max()!), med(runs.map(\.initS))])
        }
        let widths = (0..<lines[0].count).map { c in lines.map { $0[c].count }.max()! }
        return lines.map { l in l.enumerated().map { $0.element.padding(toLength: widths[$0.offset], withPad: " ", startingAt: 0) }.joined(separator: "  ") }.joined(separator: "\n") + "\n"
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
