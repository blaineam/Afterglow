// vioeval: the tracker's simulator, replay and scorer on the command line.
// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
import VioSim

let help = """
vioeval <command> [--tracker dead-reckoning|rotation] [--jobs N]
  run [--seeds 1,2,3] [--heldout] [--scenario name] [--duration S] [--runs]
                                                     the scorer's table: median (worst) over seeds; --runs lists every run
  inspect <scenario> [--seed N] [--duration S]       one run: heading error and the online estimates over time
  list                                               the scenarios
  devices [--seeds 1,2,3]                            the random device each seed draws (first scenario)
  baseline <file> [--seeds ..]                       write the baseline
  check <file> [--seeds ..]                          exit 1 if a gated metric is over 5% worse than the baseline
  export <scenario> <out.jsonl> [--seed N] [--duration S]
                                                     a simulator run as an afterglow-trace/1 vio trace
  replay <trace.jsonl> [--out poses.jsonl] [--score] replay a trace through the tracker, twice; exit 1 if the two differ
  help
The tracker picks the suite: dead-reckoning runs the 14 short scenarios, rotation the 11 five-minute ones
(its exit target: heading error at the end under 0.5 deg, time offset within 5 ms). --jobs runs simulations
side by side (default 1); the numbers do not depend on it.
Exit codes: 0 ok, 1 regression or non-deterministic replay, 2 usage, 3 unreadable input.
"""

func fail(_ message: String, _ code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

var args = Array(CommandLine.arguments.dropFirst())
@MainActor func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name) else { return nil }
    guard i + 1 < args.count else { fail("\(name) needs a value\n\n\(help)", 2) }
    let v = args[i + 1]
    args.removeSubrange(i...i + 1)
    return v
}
@MainActor func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}

var seeds = Suite.defaultSeeds
if let s = option("--seeds") {
    let parsed = s.split(separator: ",").map { UInt64($0) }
    guard !parsed.isEmpty, !parsed.contains(nil) else { fail("--seeds wants numbers separated by commas", 2) }
    seeds = parsed.map { $0! }
}
if flag("--heldout") { seeds = Suite.heldOutSeeds }
var tracker = TrackerKind.deadReckoning
if let t = option("--tracker") {
    guard let k = TrackerKind(rawValue: t) else { fail("--tracker wants one of: \(TrackerKind.allCases.map(\.rawValue).joined(separator: ", "))", 2) }
    tracker = k
}
var jobs = 1
if let j = option("--jobs") {
    guard let n = Int(j), n >= 1, n <= 16 else { fail("--jobs wants a number from 1 to 16", 2) }
    jobs = n
}
let scenarios = Suite.scenarios(for: tracker)
let command = args.first ?? "run"
args = Array(args.dropFirst())

switch command {
case "run":
    let only = option("--scenario"), listRuns = flag("--runs")
    let duration = option("--duration").map { Double($0) ?? -1 }
    if let duration, !(duration > 0.5) { fail("--duration wants seconds, over 0.5", 2) }
    if let only, !scenarios.contains(where: { $0.name == only }) { fail("no scenario \(only); see vioeval list", 2) }
    let rows = Suite.run(tracker: tracker, seeds: seeds, only: only, duration: duration, measureRuntime: true, jobs: jobs)
    print("tracker: \(tracker.rawValue)   seeds: \(seeds.map(String.init).joined(separator: ","))   median (worst) over seeds; us/frame is wall clock, not gated")
    print(Suite.table(rows), terminator: "")
    if listRuns {
        for r in rows {
            for (k, m) in r.runs.enumerated() {
                print(String(format: "%@ seed %llu: yaw end %.3f max %.3f deg, tilt %.3f deg, td err %@ ms, losses %d, frames %d", r.scenario as NSString, seeds[min(k, seeds.count - 1)],
                             m.yawEndDeg ?? .nan, m.yawMaxDeg ?? .nan, m.tiltRmsDeg ?? .nan, (m.tdErrorMs.map { String(format: "%.2f", $0) } ?? "-") as NSString, m.lossCount, m.frames))
            }
        }
    }
    if tracker == .rotation {
        // The stage's exit target, counted over every run (not the medians).
        let all = rows.flatMap(\.runs)
        let yawOk = all.filter { ($0.yawEndDeg ?? .infinity) < 0.5 }.count
        let tdKnown = all.compactMap(\.tdErrorMs)
        let worstYaw = all.compactMap(\.yawEndDeg).max() ?? .nan, worstTd = tdKnown.max() ?? .nan
        print(String(format: "exit target over %d runs: heading error at the end under 0.5 deg in %d (worst %.3f deg); time offset reported in %d, within 5 ms in %d (worst %.2f ms)",
                     all.count, yawOk, worstYaw, tdKnown.count, tdKnown.filter { $0 < 5 }.count, worstTd))
    }
case "inspect":
    // One run, with the heading error and what the tracker has learned, every few seconds.
    let seed = UInt64(option("--seed") ?? "1")
    let duration = option("--duration").map { Double($0) ?? -1 }
    guard args.count == 1, let seed, let i = scenarios.firstIndex(where: { $0.name == args[0] }) else { fail("inspect <scenario> [--seed N] [--duration S]", 2) }
    let icfg = Suite.config(tracker: tracker, scenario: i, seed: seed, duration: duration)
    let sim = Simulator.run(icfg)
    let d = sim.device
    print(String(format: "device: frames %.1f Hz, imu %.1f Hz, td %.1f ms, hfov %.0f, %@, cap %d, px %.2f, rs %.1f ms", d.frameRateHz, d.imuRateHz, d.tdS * 1000, d.hfovDeg,
                 d.camera.model.rawValue as NSString, d.featureCap, d.pixelNoise, d.rollingShutterS * 1000))
    guard let t = Tracker(kind: tracker, camera: sim.trace.header.camera, imuFromCamera: sim.trace.header.imuFromCamera) else { fail("tracker refused the configuration", 3) }
    var gt: GroundTruthPose?, first: Double?, prev = 0.0, total = 0.0, nextPrint = 0.0, t0: Int64?
    var pending: PoseSample?
    for e in sim.trace.events {
        switch e {
        case .imu(let s): t.push(s)
        case .frame(let f): t.push(f); pending = t.pose(at: f.t)
        case .thermal(_, let level): t.setThermal(level)
        case .cost(_, let ns): t.reportFrameCost(ns: ns)
        case .groundTruth(let g):
            gt = g
            guard let p = pending, let g = gt, p.health != .initialising else { continue }
            if t0 == nil { t0 = p.t }
            let y = (g.q * p.q.conjugate).normalized.yaw
            if first == nil { first = y; prev = y }
            var dy = y - prev
            while dy > .pi { dy -= 2 * .pi }
            while dy < -.pi { dy += 2 * .pi }
            total += dy; prev = y
            let now = Double(p.t - t0!) * 1e-9
            if now >= nextPrint {
                nextPrint += max(1, (duration ?? scenarios[i].duration) / 30)
                let c = t.calibration
                print(String(format: "t %6.1f  yaw err %+.3f deg  health %d  td %+.2f ms (true %+.2f, sigma %.2f)  bias %@  kf %d  vis %d  lc %d  reloc %d", now, total * 180 / .pi, p.health.rawValue,
                             (c.tdRawS ?? 0) * 1000, d.tdS * 1000, (c.tdSigmaS ?? 0) * 1000,
                             (c.gyroBias.map { String(format: "[%+.4f %+.4f %+.4f]", $0.x, $0.y, $0.z) } ?? "-") as NSString, c.keyframes, c.visualUpdates, c.loopClosures, c.relocalisations))
            }
        }
    }
    print(String(format: "true gyro bias at the start: [%+.4f %+.4f %+.4f]", d.gyroBias.x, d.gyroBias.y, d.gyroBias.z))
case "list":
    for s in scenarios { print("\(s.name.padding(toLength: 24, withPad: " ", startingAt: 0)) \(Int(s.duration)) s  \(s.what)") }
case "devices":
    print("seed  frameHz  drop%  imuHz  td ms   hfov  model          image     rs ms  gyroN    accN     px    cap")
    for seed in seeds {
        let d = Simulator.run(SimConfig(scene: .lowTexture, motion: .still, duration: 0.2, seed: seed &* 1000)).device
        print(String(format: "%-5llu %-8.2f %-6.1f %-6.1f %-7.1f %-5.1f %-14@ %-9@ %-6.1f %-8.1e %-8.1e %-5.2f %d", seed, d.frameRateHz, d.frameDropProbability * 100,
                     d.imuRateHz, d.tdS * 1000, d.hfovDeg, d.camera.model.rawValue as NSString, "\(d.camera.width)x\(d.camera.height)" as NSString,
                     d.rollingShutterS * 1000, d.gyroNoise, d.accelNoise, d.pixelNoise, d.featureCap))
    }
case "baseline", "check":
    guard let file = args.first else { fail("\(command) needs a file\n\n\(help)", 2) }
    let rows = Suite.run(tracker: tracker, seeds: seeds, jobs: jobs)
    if command == "baseline" {
        do { try Suite.baseline(rows, tracker: tracker, seeds: seeds).write(toFile: file, atomically: true, encoding: .utf8) } catch { fail("cannot write \(file): \(error)", 3) }
        print("wrote \(file)")
    } else {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { fail("cannot read \(file)", 3) }
        let bad = Suite.regressions(rows, against: text, tracker: tracker, seeds: seeds)
        if bad.isEmpty { print("ok: \(tracker.rawValue), \(rows.count) scenarios x \(seeds.count) seeds within 5% of the baseline") } else {
            for b in bad { print("REGRESSION \(b)") }
            exit(1)
        }
    }
case "export":
    let seed = UInt64(option("--seed") ?? "1")
    let duration = option("--duration").map { Double($0) ?? -1 }
    if let duration, !(duration > 0.5) { fail("--duration wants seconds, over 0.5", 2) }
    guard args.count == 2, let seed, let i = scenarios.firstIndex(where: { $0.name == args[0] }) else { fail("export <scenario> <out.jsonl> [--seed N]; see vioeval list", 2) }
    let sim = Simulator.run(Suite.config(tracker: tracker, scenario: i, seed: seed, duration: duration))
    do { try sim.trace.encoded().write(toFile: args[1], atomically: true, encoding: .utf8) } catch { fail("cannot write \(args[1]): \(error)", 3) }
    print("wrote \(args[1]): \(sim.trace.events.count) events")
case "replay":
    let out = option("--out"), score = flag("--score")
    guard args.count == 1 else { fail("replay <trace.jsonl> [--out poses.jsonl] [--score]", 2) }
    guard let text = try? String(contentsOfFile: args[0], encoding: .utf8) else { fail("cannot read \(args[0])", 3) }
    let trace: VioTrace
    do { trace = try VioTrace.decode(text) } catch { fail("\(args[0]): \(error)", 3) }
    guard let a = Replay.run(trace, tracker: tracker), let b = Replay.run(trace, tracker: tracker) else { fail("the tracker refused the trace's camera or extrinsic", 3) }
    let encoded = a.encoded()
    guard encoded == b.encoded() else { fail("replay is not deterministic: two runs of \(args[0]) differ", 1) }
    if let out {
        do { try encoded.write(toFile: out, atomically: true, encoding: .utf8) } catch { fail("cannot write \(out): \(error)", 3) }
    }
    let c = a.calibration
    print("replayed \(a.poses.count) frames twice, identical output; imu \(String(format: "%.2f", c.imuRateHz)) Hz, frames \(String(format: "%.2f", c.frameRateHz)) Hz, dropped \(String(format: "%.1f", c.frameDropFraction * 100))%, td \(c.tdS.map { String(format: "%.1f ms", $0 * 1000) } ?? "not estimated")")
    if score {
        let gt = trace.groundTruth
        guard !gt.isEmpty else { fail("no ground truth in \(args[0]): nothing to score", 3) }
        let timed = Replay.run(trace, tracker: tracker, measureRuntime: true)!
        print(Suite.table([Suite.Row(scenario: trace.header.scenario, runs: [Scorer.score(timed, groundTruth: gt, truth: trace.header.truth)])]), terminator: "")
    }
case "help", "--help", "-h":
    print(help)
default:
    fail("unknown command \(command)\n\n\(help)", 2)
}
