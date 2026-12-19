// Trajectory metrics against exact ground truth.
// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

public struct Metrics: Equatable, Sendable {
    public var frames = 0                       // poses scored (initialised, with ground truth)
    public var durationS = 0.0
    public var initS = 0.0                      // first frame to first initialised pose
    public var ateM = 0.0                       // RMS position error after rigid (SE3) alignment
    public var rpeTransM = 0.0                  // RMS relative translation error over 1 s
    public var rpeRotDeg = 0.0                  // RMS relative rotation error over 1 s
    public var yawDriftDegPerMin = 0.0          // |change of heading error| per minute
    public var scaleErrorPct: Double? = nil     // |estimated path scale / true - 1|; nil when the head barely moved
    public var tdErrorMs: Double? = nil         // |td estimate - true|; nil when the tracker has no estimate
    public var imuRateErrorPct: Double? = nil
    public var frameRateErrorPct: Double? = nil
    public var lossCount = 0                    // times the tracker went to "lost"
    public var runtimeUsPerFrame: Double? = nil // wall clock, informational, never gated
    /// Heading error at the end of the run (mean over the last 2 s), relative to the heading
    /// error of the first scored pose (heading is arbitrary at the start).
    public var yawEndDeg: Double? = nil
    public var yawMaxDeg: Double? = nil         // the largest heading error at any frame, same reference
    public var tiltRmsDeg: Double? = nil        // RMS angle between the estimated and the true "up"
    /// False for a tracker that reports no position: the position metrics are then not gated.
    public var positionEstimated = true
    // How close the online calibration came (6DoF tracker). The `Start` values are the same
    // measure for what the platform reported: what the tracker began with. Not gated.
    public var cameraRmsPx: Double? = nil, cameraRmsStartPx: Double? = nil       // estimated lens against the true one, over the image
    public var focalErrorPct: Double? = nil, focalErrorStartPct: Double? = nil
    public var extrinsicRotDeg: Double? = nil, extrinsicRotStartDeg: Double? = nil
    public var extrinsicPosCm: Double? = nil, extrinsicPosStartCm: Double? = nil
    public var healthyFraction = 0.0            // poses reported "good" over poses after initialising
    /// Scale error with the regression the other way round: the estimate (rotated by the same
    /// alignment) fitted to the truth. `scaleErrorPct` fits the truth to the estimate, so any
    /// position error that is not scale (drift, noise) inflates it; on a seated head whose
    /// position spreads only a few centimetres that dominates. Ground truth has no noise, so
    /// this one is not inflated by drift. Reported beside `scaleErrorPct`, not instead of it.
    /// Not gated.
    public var motionScaleErrorPct: Double? = nil
    /// False when the tracker never left "initialising" (fewer than 3 scored poses). Such a run
    /// has no ATE, RPE or heading numbers: it is counted in `neverInitialisedRuns` and its
    /// `initS` is the whole run, so giving up can never lower a median.
    public var initialised = false
    /// Share of the frames (with ground truth) that were not scored because the tracker said
    /// "initialising": the first start-up and every re-initialisation after a loss.
    public var unscoredPct = 100.0
    /// The pixel front-end's own metrics (runs on rendered images only).
    public var frontEnd: FrontEndMetrics? = nil
    /// ATE of a tracker that never moves (one constant position) over the same scored frames:
    /// the RMS spread of the true path. `ateM` is only meaningful well below it.
    public var ateConstM: Double? = nil
    /// ateM as a percentage of `ateConstM`: 100 means no better than reporting no translation.
    public var ateVsConstPct: Double? { ateConstM.flatMap { $0 > 1e-9 ? ateM / $0 * 100 : nil } }
    /// ATE over every frame from the first initialised pose to the end, a re-initialising
    /// stretch holding the last position reported before it (what a user would have been shown),
    /// rigidly aligned like `ateM`. Dropping out to re-initialise cannot lower it. Since stage C.
    public var wholeRunAteM: Double? = nil
    /// `ateM` of a run that reported "good" for at least half of its scored poses, else 0: its
    /// worst over seeds is the honesty measure (a run the tracker stood behind, and how wrong it
    /// was). Since stage C.
    public var goodRunAteM: Double { initialised && healthyFraction >= 0.5 ? ateM : 0 }

    /// Gated metrics by name (lower is better). Missing ones are not gated.
    public var gated: [(String, Double)] {
        var g: [(String, Double)] = [("neverInitialisedRuns", initialised ? 0 : 1), ("unscoredPct", unscoredPct), ("lossCount", Double(lossCount)), ("initS", initS)]
        if let v = tdErrorMs { g.append(("tdErrorMs", v)) }
        if let v = imuRateErrorPct { g.append(("imuRateErrorPct", v)) }
        if let v = frameRateErrorPct { g.append(("frameRateErrorPct", v)) }
        if let f = frontEnd { g += f.gated }
        // Nothing was scored: no trajectory metric, rather than a perfect one.
        guard initialised else { return g }
        if positionEstimated { g += [("ateM", ateM), ("rpeTransM", rpeTransM), ("goodRunAteM", goodRunAteM)] }
        if let v = wholeRunAteM, positionEstimated { g.append(("wholeRunAteM", v)) }
        if let v = ateVsConstPct, positionEstimated { g.append(("ateVsConstPct", v)) }
        g += [("rpeRotDeg", rpeRotDeg), ("yawDriftDegPerMin", yawDriftDegPerMin)]
        if let v = yawEndDeg { g.append(("yawEndDeg", v)) }
        if let v = yawMaxDeg { g.append(("yawMaxDeg", v)) }
        if let v = tiltRmsDeg { g.append(("tiltRmsDeg", v)) }
        if let v = scaleErrorPct, positionEstimated { g.append(("scaleErrorPct", v)) }
        if let v = cameraRmsPx { g.append(("cameraRmsPx", v)) }
        if let v = extrinsicRotDeg { g.append(("extrinsicRotDeg", v)) }
        if let v = extrinsicPosCm { g.append(("extrinsicPosCm", v)) }
        return g
    }
}

public struct Alignment: Sendable {
    public var q: Quat       // truth-from-estimate
    public var t: V3
    public var scale: Double // the similarity scale that best maps estimate onto truth
    public func apply(_ p: V3, scaled: Bool = false) -> V3 { q.rotate(p) * (scaled ? scale : 1) + t }
}

public enum Scorer {
    /// Least-squares rigid alignment of estimate onto truth (closed form, unit quaternions). The
    /// translation returned is for the rigid fit; `scale` is the extra factor a similarity would use.
    public static func align(estimate e: [V3], truth g: [V3]) -> Alignment {
        precondition(e.count == g.count && !e.isEmpty)
        let n = Double(e.count)
        let ce = e.reduce(V3.zero, +) / n, cg = g.reduce(V3.zero, +) / n
        var m = [Double](repeating: 0, count: 9)   // sum of e g^T
        var ee = 0.0
        for i in e.indices {
            let a = e[i] - ce, b = g[i] - cg
            ee += dot(a, a)
            m[0] += a.x * b.x; m[1] += a.x * b.y; m[2] += a.x * b.z
            m[3] += a.y * b.x; m[4] += a.y * b.y; m[5] += a.y * b.z
            m[6] += a.z * b.x; m[7] += a.z * b.y; m[8] += a.z * b.z
        }
        let (sxx, sxy, sxz, syx, syy, syz, szx, szy, szz) = (m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8])
        // Symmetric 4x4 whose top eigenvector is the rotation, ordered w, x, y, z.
        let N = [sxx + syy + szz, syz - szy, szx - sxz, sxy - syx,
                 syz - szy, sxx - syy - szz, sxy + syx, szx + sxz,
                 szx - sxz, sxy + syx, -sxx + syy - szz, syz + szy,
                 sxy - syx, szx + sxz, syz + szy, -sxx - syy + szz]
        let v = dominantEigenvector4(N)
        var q = Quat(x: v[1], y: v[2], z: v[3], w: v[0]).normalized
        if !(q.x.isFinite && q.y.isFinite && q.z.isFinite && q.w.isFinite) { q = .identity }
        var num = 0.0
        for i in e.indices { num += dot(g[i] - cg, q.rotate(e[i] - ce)) }
        let scale = ee > 1e-18 ? num / ee : 1
        return Alignment(q: q, t: cg - q.rotate(ce), scale: scale)
    }

    /// RMS distance in pixels between where `camera` and the true lens put the same ray, over a
    /// grid of the image (the inner 90%).
    public static func cameraRms(_ camera: CameraIntrinsics, truth: CameraIntrinsics) -> Double? {
        var sum = 0.0, n = 0
        for iy in 0..<9 {
            for ix in 0..<11 {
                let u = Double(truth.width) * (0.05 + 0.9 * Double(ix) / 10), v = Double(truth.height) * (0.05 + 0.9 * Double(iy) / 8)
                guard let b = truth.unproject(u: u, v: v), let e = camera.project(b) else { continue }
                sum += (e.u - u) * (e.u - u) + (e.v - v) * (e.v - v); n += 1
            }
        }
        return n >= 50 ? (sum / Double(n)).squareRoot() : nil
    }

    public static func score(_ result: ReplayResult, groundTruth: [GroundTruthPose], truth: VioTrace.Truth?,
                             reportedCamera: CameraIntrinsics? = nil, reportedExtrinsic: RigidTransform? = nil) -> Metrics {
        var m = Metrics()
        if let c = truth, let cam = result.calibration.cameraRaw, let x = result.calibration.imuFromCameraRaw {
            m.cameraRmsPx = cameraRms(cam, truth: c.camera)
            m.focalErrorPct = abs(cam.fx / c.camera.fx - 1) * 100
            m.extrinsicRotDeg = (c.imuFromCamera.q.conjugate * x.q).normalized.angle * 180 / .pi
            m.extrinsicPosCm = length(x.p - c.imuFromCamera.p) * 100
            if let r = reportedCamera {
                m.cameraRmsStartPx = cameraRms(r, truth: c.camera)
                m.focalErrorStartPct = abs(r.fx / c.camera.fx - 1) * 100
            }
            if let r = reportedExtrinsic {
                m.extrinsicRotStartDeg = (c.imuFromCamera.q.conjugate * r.q).normalized.angle * 180 / .pi
                m.extrinsicPosStartCm = length(r.p - c.imuFromCamera.p) * 100
            }
        }
        m.positionEstimated = result.tracker.estimatesPosition
        // Pair poses with ground truth by stamp (both are in time order).
        var est: [PoseSample] = [], gt: [GroundTruthPose] = []
        var wholeE: [V3] = [], wholeG: [V3] = []
        var held: V3?
        var j = 0
        var firstFrame: Int64?, lastFrame: Int64 = 0, lost = false, paired = 0
        for p in result.poses {
            if firstFrame == nil { firstFrame = p.t }
            lastFrame = p.t
            if p.health == .lost { if !lost { m.lossCount += 1 }; lost = true } else { lost = false }
            while j < groundTruth.count && groundTruth[j].t < p.t { j += 1 }
            guard j < groundTruth.count, groundTruth[j].t == p.t else { continue }
            paired += 1
            if p.health != .initialising { held = p.p }
            if let h = held { wholeE.append(h); wholeG.append(groundTruth[j].p) }
            guard p.health != .initialising else { continue }
            est.append(p); gt.append(groundTruth[j])
        }
        if let first = firstFrame { m.initS = Double(lastFrame - first) * 1e-9 }   // the whole run, until a scored pose says otherwise
        if paired > 0 { m.unscoredPct = Double(paired - est.count) / Double(paired) * 100 }
        if let c = truth {
            if result.calibration.imuRateHz > 0 { m.imuRateErrorPct = abs(result.calibration.imuRateHz / c.imuRateHz - 1) * 100 }
            if result.calibration.frameRateHz > 0 { m.frameRateErrorPct = abs(result.calibration.frameRateHz / c.frameRateHz - 1) * 100 }
            if let td = result.calibration.tdS { m.tdErrorMs = abs(td - c.tdS) * 1000 }
        }
        if let s = result.secondsPerFrame { m.runtimeUsPerFrame = s * 1e6 }
        m.frames = est.count
        m.healthyFraction = est.isEmpty ? 0 : Double(est.filter { $0.health == .good }.count) / Double(est.count)
        guard est.count >= 3, let first = firstFrame else { return m }
        m.initialised = true
        m.durationS = Double(est.last!.t - est[0].t) * 1e-9
        m.initS = Double(est[0].t - first) * 1e-9

        // ATE and scale.
        let ep = est.map(\.p), gp = gt.map(\.p)
        let a = align(estimate: ep, truth: gp)
        var sum = 0.0
        for i in ep.indices { let d = a.apply(ep[i]) - gp[i]; sum += dot(d, d) }
        m.ateM = (sum / Double(ep.count)).squareRoot()
        if wholeE.count >= 3 {
            let w = align(estimate: wholeE, truth: wholeG)
            var s2 = 0.0
            for i in wholeE.indices { let d = w.apply(wholeE[i]) - wholeG[i]; s2 += dot(d, d) }
            m.wholeRunAteM = (s2 / Double(wholeE.count)).squareRoot()
        }
        let cg = gp.reduce(V3.zero, +) / Double(gp.count)
        let spread = (gp.reduce(0) { $0 + dot($1 - cg, $1 - cg) } / Double(gp.count)).squareRoot()
        m.ateConstM = spread
        if spread > 0.02, a.scale > 1e-9 { m.scaleErrorPct = abs(1 / a.scale - 1) * 100 }
        if spread > 0.02 {
            let ce = ep.reduce(V3.zero, +) / Double(ep.count)
            var num = 0.0, den = 0.0
            for i in ep.indices { let g = gp[i] - cg; num += dot(a.q.rotate(ep[i] - ce), g); den += dot(g, g) }
            if den > 0 { m.motionScaleErrorPct = abs(num / den - 1) * 100 }
        }

        // RPE over 1 s: the pair partner is the pose nearest one second later (within 50 ms).
        var st = 0.0, sr = 0.0, pairs = 0, k = 0
        for i in est.indices {
            let target = est[i].t + 1_000_000_000
            while k < est.count - 1 && est[k].t < target { k += 1 }
            var b = k
            if b > 0 && abs(est[b - 1].t - target) < abs(est[b].t - target) { b -= 1 }
            if b <= i || abs(est[b].t - target) > 50_000_000 { continue }
            let de = est[i].q.conjugate.rotate(est[b].p - est[i].p), dg = gt[i].q.conjugate.rotate(gt[b].p - gt[i].p)
            let re = (est[i].q.conjugate * est[b].q), rg = (gt[i].q.conjugate * gt[b].q)
            let dt = de - dg
            st += dot(dt, dt)
            let ang = (rg.conjugate * re).normalized.angle * 180 / .pi
            sr += ang * ang
            pairs += 1
        }
        if pairs > 0 { m.rpeTransM = (st / Double(pairs)).squareRoot(); m.rpeRotDeg = (sr / Double(pairs)).squareRoot() }

        // Yaw drift: heading of the truth-from-estimate rotation, unwrapped, first to last.
        if m.durationS > 0 {
            var prev = 0.0, total = 0.0, worst = 0.0, endSum = 0.0, endCount = 0, tilt = 0.0
            let endFrom = est.last!.t - 2_000_000_000
            let up = V3(0, 0, 1)
            for i in est.indices {
                let y = (gt[i].q * est[i].q.conjugate).normalized.yaw
                if i > 0 {
                    var d = y - prev
                    while d > .pi { d -= 2 * .pi }
                    while d < -.pi { d += 2 * .pi }
                    total += d
                }
                prev = y
                worst = max(worst, abs(total))
                if est[i].t >= endFrom { endSum += total; endCount += 1 }
                let c = dot(gt[i].q.conjugate.rotate(up), est[i].q.conjugate.rotate(up))
                let a = acos(max(-1, min(1, c)))
                tilt += a * a
            }
            m.yawDriftDegPerMin = abs(total) * 180 / .pi / (m.durationS / 60)
            m.yawEndDeg = abs(endSum / Double(max(1, endCount))) * 180 / .pi
            m.yawMaxDeg = worst * 180 / .pi
            m.tiltRmsDeg = (tilt / Double(est.count)).squareRoot() * 180 / .pi
        }
        return m
    }
}
