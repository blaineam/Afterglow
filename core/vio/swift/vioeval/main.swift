// vioeval: the tracker's simulator, replay and scorer on the command line.
// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
import VioSim

let help = """
vioeval <command> [--tracker dead-reckoning|rotation|vio] [--jobs N]
  run [--seeds 1,2,3] [--heldout | --fresh | --unseen] [--scenario name] [--duration S] [--runs]
                                                     the scorer's table: median (worst) over seeds; --runs lists every run
  inspect <scenario> [--seed N] [--duration S]       one run: heading error and the online estimates over time
                                                     (--tracker vio --images: a run of the image suite, from rendered pixels)
  cost [--seeds 1]                                   the core's cost per image on this computer, one thread:
                                                     front-end alone and front-end with the 6DoF filter, over the image suite
  list                                               the scenarios
  devices [--seeds 1,2,3]                            the random device each seed draws (first scenario)
  baseline <file> [--seeds ..]                       write the baseline
  check <file> [--seeds ..]                          exit 1 if a gated metric is over 5% worse than the baseline
  export <scenario> <out.jsonl> [--seed N] [--duration S]
                                                     a simulator run as an afterglow-trace/1 vio trace
  replay <trace.jsonl> [--out poses.jsonl] [--score] replay a trace through the tracker, twice; exit 1 if the two differ
  render <scenario> <out.pgm> [--seed N] [--frame K] one rendered image of a run of the image suite (8-bit PGM)
  help
--images picks the end-to-end suite (7 thirty-second scenarios, --tracker vio): rendered images through the core's
front-end into the 6DoF filter, with front-end metrics; add --features to feed the same runs the simulator's feature
tracks instead. export --images also writes the images beside the trace (name-cam0/<t>.pgm, as the phone recorder does);
replay --images reads them from there and pushes pixels.
The tracker picks the suite: dead-reckoning runs the 14 short scenarios, rotation the 11 five-minute ones
(its exit target: heading error at the end under 0.5 deg, time offset within 5 ms), vio the 12 one-minute ones
(its exit targets, on the seated scenarios: median ATE under 2 cm, scale error under 3%, no losses). --jobs runs simulations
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
if flag("--fresh") { seeds = Suite.freshSeeds }
if flag("--unseen") { seeds = Suite.unseenSeeds }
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
let images = flag("--images"), featuresInput = flag("--features")
if featuresInput && !images { fail("--features goes with --images", 2) }
let input: Suite.Input = featuresInput ? .features : .pixels
let scenarios = Suite.scenarios(for: tracker, images: images)
let command = args.first ?? "run"
args = Array(args.dropFirst())

switch command {
case "run":
    let only = option("--scenario"), listRuns = flag("--runs")
    let duration = option("--duration").map { Double($0) ?? -1 }
    if let duration, !(duration > 0.5) { fail("--duration wants seconds, over 0.5", 2) }
    if let only, !scenarios.contains(where: { $0.name == only }) { fail("no scenario \(only); see vioeval list", 2) }
    let rows = Suite.run(tracker: tracker, seeds: seeds, only: only, duration: duration, measureRuntime: true, jobs: jobs, images: images, input: input)
    print("tracker: \(tracker.rawValue)\(images ? "   input: \(input.rawValue)" : "")   seeds: \(seeds.map(String.init).joined(separator: ","))   median (worst) over seeds; us/frame is wall clock, not gated")
    print(Suite.table(rows), terminator: "")
    if images && input == .pixels {
        print("front-end, median (worst) over seeds; us/image is the front-end alone, wall clock, not gated")
        print(Suite.frontEndTable(rows), terminator: "")
    }
    if images {
        print(Suite.familyTable(rows), terminator: "")
    }
    if listRuns && tracker == .vio {
        func f(_ x: Double?, _ digits: Int = 2) -> String { x.map { String(format: "%.\(digits)f", $0) } ?? "-" }
        for r in rows {
            for (k, m) in r.runs.enumerated() {
                print("\(r.scenario) seed \(seeds[min(k, seeds.count - 1)]): ATE \(f(m.ateM * 100)) cm, scale \(f(m.scaleErrorPct)) % (estimate on truth \(f(m.motionScaleErrorPct)) %), RPE1s \(f(m.rpeTransM * 100)) cm \(f(m.rpeRotDeg)) deg, yaw end \(f(m.yawEndDeg)) deg, tilt \(f(m.tiltRmsDeg)) deg, td err \(f(m.tdErrorMs)) ms, losses \(m.lossCount), init \(f(m.initS)) s, unscored \(f(m.unscoredPct, 0)) %, ATE/still \(f(m.ateVsConstPct, 0)) %, good \(f(m.healthyFraction * 100, 0)) %, frames \(m.frames), whole-run ATE \(f(m.wholeRunAteM.map { $0 * 100 })) cm; lens \(f(m.cameraRmsStartPx)) -> \(f(m.cameraRmsPx)) px, focal \(f(m.focalErrorStartPct)) -> \(f(m.focalErrorPct)) %, mount \(f(m.extrinsicRotStartDeg)) -> \(f(m.extrinsicRotDeg)) deg, \(f(m.extrinsicPosStartCm)) -> \(f(m.extrinsicPosCm)) cm")
            }
        }
    } else if listRuns && !images {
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
    if listRuns && images && input == .pixels {
        func f(_ x: Double?, _ digits: Int = 2) -> String { x.map { String(format: "%.\(digits)f", $0) } ?? "-" }
        for r in rows {
            for (k, m) in r.runs.enumerated() {
                guard let fe = m.frontEnd else { continue }
                print("\(r.scenario) seed \(seeds[min(k, seeds.count - 1)]): image \(fe.imageWidth)x\(fe.imageHeight), levels \(fe.levels), r \(fe.patchRadius), features \(f(fe.featuresPerImage, 0)), track length median \(f(fe.trackLengthMedian, 0)) mean \(f(fe.trackLengthMean, 0)), error median \(f(fe.errorMedianPx)) p90 \(f(fe.errorP90Px)) px, outliers \(f(fe.outlierPct, 1)) %, lost \(f(fe.lostPct, 1)) %, fast-turn lost \(f(fe.fastTurnLossPct, 1)) %, RANSAC removed \(f(fe.geometryRejectPct, 1)) %, lost by view/klt/fb/photo/geom \(fe.lostByReasonPct.map { String(format: "%.2f", $0) }.joined(separator: "/")) %, noise \(f(fe.noiseSigma)) (true \(f(fe.trueNoiseSigma)), worst image off by \(f(fe.noiseErrorWorstPct, 0)) %), errors in px of a 640-wide image, \(fe.observations) observations, \(f(fe.costUsPerImage, 0)) us/image")
            }
        }
    }
    if tracker == .vio && !images {
        // The plan's M3 targets, counted over every run of the seated scenarios (not the medians alone).
        // A run that never initialised scores no ATE: it counts as a miss, at infinity.
        let seated = rows.filter { Suite.vioSeated.contains($0.scenario) }.flatMap(\.runs)
        if !seated.isEmpty {
            let ate = seated.map { $0.initialised ? $0.ateM : .infinity }.sorted(), scale = seated.compactMap(\.scaleErrorPct).sorted(), td = seated.compactMap(\.tdErrorMs)
            let mscale = seated.compactMap(\.motionScaleErrorPct).sorted()
            print(String(format: "exit targets over %d seated runs (never initialised counts as a miss): ATE median %.2f cm (target under 2), under 2 cm in %d, worst %.2f cm; scale error median %.2f %%, under 3 %% in %d of %d, worst %.2f %%; no loss in %d; time offset reported in %d, within 10 ms in %d (worst %.2f ms)",
                         seated.count, ate[ate.count / 2] * 100, ate.filter { $0 < 0.02 }.count, (ate.last ?? .nan) * 100,
                         scale.isEmpty ? .nan : scale[scale.count / 2], scale.filter { $0 < 3 }.count, scale.count, scale.last ?? .nan,
                         seated.filter { $0.lossCount == 0 }.count, td.count, td.filter { $0 < 10 }.count, td.max() ?? .nan))
            print(String(format: "scale error with the estimate fitted to the truth (not inflated by drift): median %.2f %%, under 3 %% in %d of %d, worst %.2f %%",
                         mscale.isEmpty ? .nan : mscale[mscale.count / 2], mscale.filter { $0 < 3 }.count, mscale.count, mscale.last ?? .nan))
            // What the ATE is worth: against a tracker that reports no translation at all, and over how much of the run.
            let rel = seated.map { $0.ateVsConstPct ?? .infinity }.sorted(), uns = seated.map(\.unscoredPct).sorted(), ini = seated.map(\.initS).sorted()
            print(String(format: "seated ATE as a share of a constant position's ATE: median %.0f %%, worst %.0f %%, under 50 %% in %d of %d; unscored (initialising) frames median %.0f %%, worst %.0f %%; 6DoF start-up median %.1f s, worst %.1f s",
                         rel[rel.count / 2], rel.last ?? .nan, rel.filter { $0 < 50 }.count, rel.count, uns[uns.count / 2], uns.last ?? .nan, ini[ini.count / 2], ini.last ?? .nan))
        }
        let all = rows.flatMap(\.runs)
        print("all \(all.count) runs: ATE under 2 cm in \(all.filter { $0.initialised && $0.ateM < 0.02 }.count), no loss in \(all.filter { $0.lossCount == 0 }.count), never initialised in \(all.filter { !$0.initialised }.count)")
    }
case "inspect" where tracker == .vio:
    // One run of the 6DoF tracker: what it reports and has learned, every few seconds.
    let ideal = flag("--ideal"), keepList = option("--keep")
    let seed = UInt64(option("--seed") ?? "1")
    let duration = option("--duration").map { Double($0) ?? -1 }
    guard args.count == 1, let seed, let i = scenarios.firstIndex(where: { $0.name == args[0] }) else { fail("inspect <scenario> [--seed N] [--duration S]", 2) }
    var vcfg = Suite.config(tracker: tracker, scenario: i, seed: seed, duration: duration, images: images)
    // --ideal: a device with no error at all; --device-only: ideal calibration reports, real noise.
    if ideal { vcfg.device = Device.ideal() }
    if let keep = keepList {
        // Start from the ideal device and switch on the named error sources of the seed's device.
        let real = Device.random(seed: vcfg.seed, rollingShutter: vcfg.rollingShutter)
        var dv = Device.ideal(frameRateHz: real.frameRateHz, imuRateHz: real.imuRateHz)
        dv.camera = real.camera; dv.reportedCamera = real.camera; dv.hfovDeg = real.hfovDeg
        dv.headFromImu = real.headFromImu; dv.imuFromCamera = real.imuFromCamera; dv.reportedImuFromCamera = real.imuFromCamera; dv.featureCap = real.featureCap
        for k in keep.split(separator: ",") {
            switch k {
            case "td": dv.tdS = real.tdS
            case "lens": dv.reportedCamera = real.reportedCamera
            case "mount": dv.reportedImuFromCamera = real.reportedImuFromCamera
            case "bias": dv.gyroBias = real.gyroBias; dv.accelBias = real.accelBias; dv.gyroBiasWalk = real.gyroBiasWalk; dv.accelBiasWalk = real.accelBiasWalk
            case "imunoise": dv.gyroNoise = real.gyroNoise; dv.accelNoise = real.accelNoise
            case "pixel": dv.pixelNoise = real.pixelNoise; dv.outlierProbability = real.outlierProbability
            case "loss": dv.trackLossProbability = real.trackLossProbability
            case "timing": dv.frameJitterS = real.frameJitterS; dv.frameDropProbability = real.frameDropProbability; dv.dropBurst = real.dropBurst; dv.imuJitterFraction = real.imuJitterFraction; dv.epochNs = real.epochNs
            default: fail("--keep wants any of td,lens,mount,bias,imunoise,pixel,loss,timing", 2)
            }
        }
        vcfg.device = dv
    }
    let sim = Simulator.run(vcfg)
    let d = sim.device
    print(String(format: "device: frames %.1f Hz, imu %.1f Hz, td %.1f ms, hfov %.0f, %@, cap %d, px %.2f, rs %.1f ms, gyro bias %.4f, accel bias %.3f", d.frameRateHz, d.imuRateHz, d.tdS * 1000, d.hfovDeg,
                 d.camera.model.rawValue as NSString, d.featureCap, d.pixelNoise, d.rollingShutterS * 1000, length(d.gyroBias), length(d.accelBias)))
    guard let t = Tracker(kind: tracker, camera: sim.trace.header.camera, imuFromCamera: sim.trace.header.imuFromCamera) else { fail("tracker refused the configuration", 3) }
    // --images: the run's rendered images through the front-end (unless --features).
    let renderer = images && input == .pixels ? ImageRenderer(sim) : nil
    if images && input == .pixels && renderer == nil { fail("the renderer refused this run", 3) }
    var frameIndex = 0
    var pending: PoseSample?, last: (PoseSample, GroundTruthPose)?, estPath = 0.0, truePath = 0.0, nextPrint = 0.0, t0: Int64?
    var est: [V3] = [], gts: [V3] = [], recentEst: [V3] = [], recentGt: [V3] = []
    for e in sim.trace.events {
        switch e {
        case .imu(let s): t.push(s)
        case .frame(let f):
            if let renderer { t.push(renderer.render(frame: frameIndex, stamp: f.t, exposureNs: f.exposure)) } else { t.push(f) }
            frameIndex += 1
            pending = t.pose(at: f.t)
        case .thermal(_, let level): t.setThermal(level)
        case .cost(_, let ns): t.reportFrameCost(ns: ns)
        case .groundTruth(let g):
            guard let p = pending else { continue }
            if t0 == nil { t0 = p.t }
            if let l = last { estPath += length(p.p - l.0.p); truePath += length(g.p - l.1.p) }
            last = (p, g)
            recentEst.append(p.p); recentGt.append(g.p)
            if p.health != .initialising { est.append(p.p); gts.append(g.p) }
            let now = Double(p.t - t0!) * 1e-9
            if now >= nextPrint {
                nextPrint += max(1, (duration ?? scenarios[i].duration) / 30)
                let c = t.calibration
                var ate = Double.nan
                var fitScale = Double.nan, spread = Double.nan
                if est.count >= 3 {
                    let a = Scorer.align(estimate: est, truth: gts); ate = (zip(est, gts).reduce(0) { $0 + dot(a.apply($1.0) - $1.1, a.apply($1.0) - $1.1) } / Double(est.count)).squareRoot()
                    fitScale = 1 / a.scale
                    let cg = gts.reduce(V3.zero, +) / Double(gts.count)
                    spread = (gts.reduce(0) { $0 + dot($1 - cg, $1 - cg) } / Double(gts.count)).squareRoot()
                }
                let cam = c.cameraRaw!, x = c.imuFromCameraRaw!
                // Scale and tilt over the last stretch: the similarity fit of the recent positions.
                let recent = min(recentEst.count, recentGt.count)
                let scaleNow = recent >= 10 ? 1 / Scorer.align(estimate: recentEst, truth: recentGt).scale : .nan
                // Path length over the stretch, estimate and truth: a runaway shows here first.
                var stepEst = 0.0, stepGt = 0.0
                for k in stride(from: 1, to: recent, by: 1) { stepEst += length(recentEst[k] - recentEst[k - 1]); stepGt += length(recentGt[k] - recentGt[k - 1]) }
                recentEst.removeAll(keepingCapacity: true); recentGt.removeAll(keepingCapacity: true)
                let up = V3(0, 0, 1)
                let tilt = acos(max(-1, min(1, dot(g.q.conjugate.rotate(up), p.q.conjugate.rotate(up))))) * 180 / .pi
                print(String(format: "t %5.1f h %d lm %2d mem %3d  path %.1f/%.1f cm  scale %.3f tilt %.2f  ATE %.1f cm (fit scale %.3f, spread %.1f cm)  scale sd %.3f  px sd %.2f  td %+.1f (true %+.1f) ms  focal %+.2f %%  lens %.2f px  mount %.2f deg %.1f cm  bg err %.4f  ba err %.3f  recalls %d  still %d  restarts %d",
                             now, p.health.rawValue, c.landmarks, c.rememberedLandmarks, stepEst * 100, stepGt * 100, scaleNow, tilt, ate * 100, fitScale, spread * 100, c.scaleSigma ?? 1, c.pixelSigma ?? 0,
                             (c.tdRawS ?? 0) * 1000, d.tdS * 1000, (cam.fx / d.camera.fx - 1) * 100, Scorer.cameraRms(cam, truth: d.camera) ?? .nan,
                             (d.imuFromCamera.q.conjugate * x.q).normalized.angle * 180 / .pi, length(x.p - d.imuFromCamera.p) * 100,
                             length((c.gyroBias ?? .zero) - d.gyroBias), length((c.accelBias ?? .zero) - d.accelBias), c.loopClosures, c.zeroVelocityUpdates, c.relocalisations))
                estPath = 0; truePath = 0
            }
        }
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
case "cost":
    // The core's cost per image on this computer, one thread, nothing else running in the
    // process: the front-end alone (a second core whose tracker is dead reckoning, a few
    // microseconds) and the front-end with the 6DoF filter, over the image suite's runs. Wall
    // clock of this host: a measure of the work and of changes to it, never a phone's number.
    let costSeeds = option("--seeds").map { $0.split(separator: ",").compactMap { UInt64($0) } } ?? [1]
    let list = Suite.scenarios(for: .vio, images: true)
    func ms(_ d: Duration) -> Double { let c = d.components; return (Double(c.seconds) + Double(c.attoseconds) * 1e-18) * 1e3 }
    func pct(_ v: [Double], _ q: Double) -> Double { let s = v.sorted(); return s.isEmpty ? .nan : s[min(s.count - 1, Int(q * Double(s.count)))] }
    var allFront: [Double] = [], allFull: [Double] = []
    print("scenario                 image      reduced   front-end ms median/p90/max   front-end+filter ms median/p90/max")
    for (i, sc) in list.enumerated() {
        for seed in costSeeds {
            let sim = Simulator.run(Suite.config(tracker: .vio, scenario: i, seed: seed, images: true))
            guard let renderer = ImageRenderer(sim) else { fail("the renderer refused \(sc.name)", 3) }
            let cam = sim.trace.header.camera, x = sim.trace.header.imuFromCamera
            guard let front = Tracker(kind: .deadReckoning, camera: cam, imuFromCamera: x),
                  let full = Tracker(kind: .vio, camera: cam, imuFromCamera: x) else { fail("tracker refused the configuration", 3) }
            let clock = ContinuousClock()
            // A frame's cost: its image and the IMU samples since the one before (the filter
            // runs when the IMU has caught up with a queued image).
            var tf: [Double] = [], tv: [Double] = [], k = 0, reduced = "", size = ""
            var imuFront = Duration.zero, imuFull = Duration.zero
            for e in sim.trace.events {
                switch e {
                case .imu(let s):
                    imuFront += clock.measure { front.push(s) }
                    imuFull += clock.measure { full.push(s) }
                case .frame(let f):
                    let img = renderer.render(frame: k, stamp: f.t, exposureNs: f.exposure)
                    k += 1
                    size = "\(img.width)x\(img.height)"
                    tf.append(ms(clock.measure { front.push(img) } + imuFront))
                    tv.append(ms(clock.measure { full.push(img) } + imuFull))
                    imuFront = .zero; imuFull = .zero
                    let st = full.frontEndStats
                    reduced = "\(st.image_width)x\(st.image_height)"
                case .thermal(_, let level): front.setThermal(level); full.setThermal(level)
                case .cost(_, let ns): front.reportFrameCost(ns: ns); full.reportFrameCost(ns: ns)
                default: break
                }
            }
            allFront += tf; allFull += tv
            print(String(format: "%@ %@ %@ %6.2f / %6.2f / %6.2f              %6.2f / %6.2f / %6.2f",
                         (sc.name + " s\(seed)").padding(toLength: 24, withPad: " ", startingAt: 0), size.padding(toLength: 10, withPad: " ", startingAt: 0),
                         reduced.padding(toLength: 9, withPad: " ", startingAt: 0),
                         pct(tf, 0.5), pct(tf, 0.9), tf.max() ?? .nan, pct(tv, 0.5), pct(tv, 0.9), tv.max() ?? .nan))
        }
    }
    print(String(format: "all images: front-end %.2f ms median, %.2f p90; front-end+filter %.2f ms median, %.2f p90 (filter about %.2f ms median)",
                 pct(allFront, 0.5), pct(allFront, 0.9), pct(allFull, 0.5), pct(allFull, 0.9), pct(allFull, 0.5) - pct(allFront, 0.5)))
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
    let rows = Suite.run(tracker: tracker, seeds: seeds, jobs: jobs, images: images, input: input)
    if command == "baseline" {
        do { try Suite.baseline(rows, tracker: tracker, seeds: seeds).write(toFile: file, atomically: true, encoding: .utf8) } catch { fail("cannot write \(file): \(error)", 3) }
        print("wrote \(file)")
    } else {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { fail("cannot read \(file)", 3) }
        let bad = Suite.regressions(rows, against: text, tracker: tracker, seeds: seeds, ceilings: images && input == .pixels ? Suite.imageCeilings : [:])
        if bad.isEmpty { print("ok: \(tracker.rawValue), \(rows.count) scenarios x \(seeds.count) seeds within 5% of the baseline\(images && input == .pixels ? " and under the absolute ceilings" : "")") } else {
            for b in bad { print("REGRESSION \(b)") }
            exit(1)
        }
    }
case "export":
    let seed = UInt64(option("--seed") ?? "1")
    let duration = option("--duration").map { Double($0) ?? -1 }
    if let duration, !(duration > 0.5) { fail("--duration wants seconds, over 0.5", 2) }
    guard args.count == 2, let seed, let i = scenarios.firstIndex(where: { $0.name == args[0] }) else { fail("export <scenario> <out.jsonl> [--seed N]; see vioeval list", 2) }
    let sim = Simulator.run(Suite.config(tracker: tracker, scenario: i, seed: seed, duration: duration, images: images))
    do { try sim.trace.encoded().write(toFile: args[1], atomically: true, encoding: .utf8) } catch { fail("cannot write \(args[1]): \(error)", 3) }
    if images {
        guard let renderer = ImageRenderer(sim) else { fail("the renderer refused the camera", 3) }
        let folder = ImageTrace.folder(forTrace: args[1])
        do {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            var k = 0
            for e in sim.trace.events { if case .frame(let f) = e { try ImageTrace.write(renderer.render(frame: k, stamp: f.t, exposureNs: f.exposure), toFolder: folder); k += 1 } }
            print("wrote \(k) images (\(renderer.imaging.width)x\(renderer.imaging.height)) to \(folder)")
        } catch { fail("cannot write images: \(error)", 3) }
    }
    print("wrote \(args[1]): \(sim.trace.events.count) events")
case "tracks":
    // Debugging the front-end: the image of frame K with the tracks drawn (new ones white,
    // followed ones black, those followed 10 images or more as a cross).
    let seed = UInt64(option("--seed") ?? "1"), frame = Int(option("--frame") ?? "60")
    guard args.count == 2, let seed, let frame, frame >= 1, let i = Suite.imageScenarios.firstIndex(where: { $0.name == args[0] }) else { fail("tracks <image scenario> <out.pgm> [--seed N] [--frame K]", 2) }
    let sim = Simulator.run(Suite.config(tracker: .vio, scenario: i, seed: seed, images: true))
    guard let renderer = ImageRenderer(sim) else { fail("the renderer refused the camera", 3) }
    var age: [Int64: Int] = [:]
    var last: ImageFrame?
    var lastTracks: [Feature] = []
    _ = Replay.runImages(sim.trace, tracker: .vio, image: { k, f in k <= frame ? renderer.render(frame: k, stamp: f.t, exposureNs: f.exposure) : nil }, observe: { k, img, t in
        let tr = t.tracks()
        var next: [Int64: Int] = [:]
        for f in tr { next[f.id] = (age[f.id] ?? -1) + 1 }
        age = next
        if k == frame {
            last = img; lastTracks = tr
            let s = t.frontEndStats
            print("frame \(k): features \(s.features) tracked \(s.tracked) new \(s.detected) lost view \(s.lost_view) klt \(s.lost_klt) fb \(s.lost_backward) photo \(s.lost_photometric) geom \(s.lost_geometry) noise \(String(format: "%.2f", s.noise_sigma)) gyro \(String(format: "%.4f", s.gyro_rotation_rad)) corr \(String(format: "%.4f", s.rotation_correction_rad)) thr \(String(format: "%.2f", s.geometry_threshold_px)) px")
        }
    })
    guard var img = last else { fail("no frame \(frame)", 2) }
    let sx = Imaging.reduction(sim.trace.header.camera.width, img.width), sy = Imaging.reduction(sim.trace.header.camera.height, img.height)
    for f in lastTracks {
        let x = Int(f.u / sx), y = Int(f.v / sy), a = age[f.id] ?? 0
        for d in -3...3 {
            for (xx, yy) in (a >= 10 ? [(x + d, y + d), (x + d, y - d)] : [(x + d, y - 3), (x + d, y + 3), (x - 3, y + d), (x + 3, y + d)]) where xx >= 0 && yy >= 0 && xx < img.width && yy < img.height {
                img.luma[yy * img.stride + xx] = a == 0 ? 255 : 0
            }
        }
    }
    do { try ImageTrace.pgm(width: img.width, height: img.height, pixels: img.luma).write(to: URL(fileURLWithPath: args[1])) } catch { fail("cannot write \(args[1])", 3) }
case "render":
    let seed = UInt64(option("--seed") ?? "1"), frame = Int(option("--frame") ?? "0")
    guard args.count == 2, let seed, let frame, frame >= 0, let i = Suite.imageScenarios.firstIndex(where: { $0.name == args[0] }) else { fail("render <image scenario> <out.pgm> [--seed N] [--frame K]", 2) }
    let sim = Simulator.run(Suite.config(tracker: .vio, scenario: i, seed: seed, images: true))
    guard let renderer = ImageRenderer(sim) else { fail("the renderer refused the camera", 3) }
    let frames = sim.trace.events.compactMap { if case .frame(let f) = $0 { return f } else { return nil } }
    guard frame < frames.count else { fail("the run has \(frames.count) frames", 2) }
    let img = renderer.render(frame: frame, stamp: frames[frame].t, exposureNs: frames[frame].exposure)
    do { try ImageTrace.pgm(width: img.width, height: img.height, pixels: img.luma).write(to: URL(fileURLWithPath: args[1])) } catch { fail("cannot write \(args[1]): \(error)", 3) }
    print("wrote \(args[1]): \(img.width)x\(img.height), \(sim.device.camera.model.rawValue), hfov \(Int(sim.device.hfovDeg)) deg")
case "replay":
    let out = option("--out"), score = flag("--score")
    guard args.count == 1 else { fail("replay <trace.jsonl> [--out poses.jsonl] [--score]", 2) }
    guard let text = try? String(contentsOfFile: args[0], encoding: .utf8) else { fail("cannot read \(args[0])", 3) }
    let trace: VioTrace
    do { trace = try VioTrace.decode(text) } catch { fail("\(args[0]): \(error)", 3) }
    let folder = ImageTrace.folder(forTrace: args[0])
    if images && !FileManager.default.fileExists(atPath: folder) { fail("--images: no image folder \(folder)", 3) }
    var unreadable: String?
    func replayOnce(_ measure: Bool = false) -> ReplayResult? {
        guard images else { return Replay.run(trace, tracker: tracker, measureRuntime: measure) }
        return Replay.runImages(trace, tracker: tracker, measureRuntime: measure, image: { _, f in
            do { return try ImageTrace.read(folder: folder, frame: f) } catch { unreadable = "\(f.t).pgm: \(error)"; return nil }
        })
    }
    guard let a = replayOnce(), let b = replayOnce() else { fail("the tracker refused the trace's camera or extrinsic", 3) }
    if let unreadable { fail("unreadable image \(unreadable)", 3) }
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
        let timed = replayOnce(true)!
        print(Suite.table([Suite.Row(scenario: trace.header.scenario, runs: [Scorer.score(timed, groundTruth: gt, truth: trace.header.truth, reportedCamera: trace.header.camera, reportedExtrinsic: trace.header.imuFromCamera)])]), terminator: "")
    }
case "help", "--help", "-h":
    print(help)
default:
    fail("unknown command \(command)\n\n\(help)", 2)
}
