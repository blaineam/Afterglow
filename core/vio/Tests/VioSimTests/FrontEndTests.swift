// The image front-end (src/frontend.cpp) piece by piece against known answers, the renderer
// and the PGM image trace, and a short end-to-end run from rendered pixels. All seeded.
import AGVio
import Foundation
import FrontEndProbe
import XCTest
@testable import VioSim

/// A smooth texture of seeded blobs, evaluated anywhere (so a shifted or rotated copy of an image
/// is exact, not resampled). Blobs are bucketed on a grid so a pixel only looks at its neighbours.
private struct BlobTexture {
    typealias Blob = (x: Double, y: Double, s: Double, a: Double)
    static let cell = 26.0   // the reach of the widest blob (5 sigma)
    var x0 = 0.0, y0 = 0.0, cols = 0, rows = 0
    var grid: [[Blob]] = []
    init(seed: UInt64, x0: Double = -40, y0: Double = -40, width: Double, height: Double, count: Int) {
        var r = SeededRNG(seed: seed, stream: 40)
        self.x0 = x0; self.y0 = y0
        cols = Int((width + 80) / Self.cell) + 1; rows = Int((height + 80) / Self.cell) + 1
        grid = Array(repeating: [], count: cols * rows)
        for _ in 0..<count {
            let b: Blob = (r.uniform(x0, x0 + width + 80), r.uniform(y0, y0 + height + 80), r.uniform(2.0, 5.0), r.uniform(-60, 60))
            grid[min(rows - 1, Int((b.y - y0) / Self.cell)) * cols + min(cols - 1, Int((b.x - x0) / Self.cell))].append(b)
        }
    }
    func value(_ x: Double, _ y: Double) -> Double {
        var v = 128.0
        let cx = Int(((x - x0) / Self.cell).rounded(.down)), cy = Int(((y - y0) / Self.cell).rounded(.down))
        for gy in max(0, cy - 1)...min(rows - 1, max(0, cy + 1)) where cy + 1 >= 0 {
            for gx in max(0, cx - 1)...min(cols - 1, max(0, cx + 1)) where cx + 1 >= 0 {
                for b in grid[gy * cols + gx] {
                    let dx = x - b.x, dy = y - b.y
                    let d2 = dx * dx + dy * dy
                    if d2 < 25 * b.s * b.s { v += b.a * exp(-d2 / (2 * b.s * b.s)) }
                }
            }
        }
        return v
    }
    /// An image whose pixel (x, y) shows the texture at map(x + 0.5, y + 0.5), with seeded noise.
    func image(width: Int, height: Int, noise: Double, seed: UInt64, gain: Double = 1, offset: Double = 0,
               map: (Double, Double) -> (Double, Double)) -> [UInt8] {
        var r = SeededRNG(seed: seed, stream: 41)
        var out = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let (u, v) = map(Double(x) + 0.5, Double(y) + 0.5)
                let g = gain * value(u, v) + offset + noise * r.gauss()
                out[y * width + x] = UInt8(max(0, min(255, g.rounded())))
            }
        }
        return out
    }
}

/// A texture on the sphere of directions (a scene at infinity), as a blob texture over azimuth
/// and elevation: a turn about the vertical axis is then an exact shift of azimuth.
private struct SkyTexture {
    static let perRadian = 260.0   // texture units per radian (about a pixel at the test's focal length)
    var tex: BlobTexture
    init(seed: UInt64) {
        let w = 2 * Double.pi * Self.perRadian, h = 1.4 * Self.perRadian
        tex = BlobTexture(seed: seed, x0: -w / 2 - 40, y0: -h / 2 - 40, width: w, height: h, count: Int(w * h / 110))
    }
    func value(_ d: (Double, Double, Double)) -> Double {
        tex.value(atan2(d.0, d.2) * Self.perRadian, asin(max(-1, min(1, d.1))) * Self.perRadian)
    }
}

private func frames(_ run: SimRun) -> [FeatureFrame] {
    run.trace.events.compactMap { if case .frame(let f) = $0 { return f } else { return nil } }
}

/// A pinhole camera with no distortion.
private func pinhole(width: Int32, height: Int32, f: Double) -> ag_camera {
    var c = ag_camera()
    c.model = Int32(AG_CAMERA_RADTAN)
    c.width = width; c.height = height
    c.fx = f; c.fy = f; c.cx = Double(width) / 2; c.cy = Double(height) / 2
    return c
}

/// Rotation about the camera's y axis by `angle` (radians) as (w, x, y, z), applied to a bearing.
private func yaw(_ angle: Double) -> [Double] { [cos(angle / 2), 0, sin(angle / 2), 0] }
private func rotateY(_ d: (Double, Double, Double), _ angle: Double) -> (Double, Double, Double) {
    (cos(angle) * d.0 + sin(angle) * d.2, d.1, -sin(angle) * d.0 + cos(angle) * d.2)
}

final class FrontEndTests: XCTestCase {
    // MARK: Pyramid

    func testPyramidLevelsAreExactTwoByTwoMeansDownToAboutTwentyFourPixels() {
        let w = 200, h = 100
        var r = SeededRNG(seed: 3, stream: 43)
        let img = (0..<(w * h)).map { _ in UInt8(r.int(256)) }
        var out = [Float](repeating: 0, count: w * h)
        var lw: Int32 = 0, lh: Int32 = 0
        let levels = fp_pyramid(img, Int32(w), Int32(h), Int32(w), 7, 1, &out, Int32(out.count), &lw, &lh)
        XCTAssertEqual(levels, 3, "100 -> 50 -> 25, and 12 would be under 24")
        XCTAssertEqual(lw, 100); XCTAssertEqual(lh, 50)
        for y in stride(from: 0, to: 50, by: 7) {
            for x in stride(from: 0, to: 100, by: 9) {
                let m = (Float(img[2 * y * w + 2 * x]) + Float(img[2 * y * w + 2 * x + 1]) + Float(img[(2 * y + 1) * w + 2 * x]) + Float(img[(2 * y + 1) * w + 2 * x + 1])) / 4
                XCTAssertEqual(out[y * 100 + x], m)
            }
        }
        // A stride wider than the image reads the same pixels.
        var padded = [UInt8](repeating: 77, count: (w + 13) * h)
        for y in 0..<h { for x in 0..<w { padded[y * (w + 13) + x] = img[y * w + x] } }
        var out2 = out
        XCTAssertEqual(fp_pyramid(padded, Int32(w), Int32(h), Int32(w + 13), 7, 1, &out2, Int32(out2.count), &lw, &lh), 3)
        XCTAssertEqual(out, out2)
        XCTAssertEqual(fp_pyramid(img, Int32(w), Int32(h), Int32(w), 2, 1, &out, Int32(out.count), &lw, &lh), 2, "capped by the caller")
    }

    // MARK: Lucas-Kanade

    /// Sub-pixel shifts, small and large, come back to a small fraction of a pixel.
    func testLucasKanadeRecoversKnownShifts() {
        let w = 240, h = 180
        let tex = BlobTexture(seed: 5, width: Double(w), height: Double(h), count: 2000)
        let a = tex.image(width: w, height: h, noise: 1.5, seed: 1) { ($0, $1) }
        for (dx, dy, levels) in [(0.37, -0.81, 1), (3.37, -1.62, 3), (9.8, 6.3, 3)] {
            let b = tex.image(width: w, height: h, noise: 1.5, seed: 2) { ($0 - dx, $1 - dy) }
            var errors: [Double] = []
            for y0 in stride(from: 50.0, through: 130.0, by: 20.0) {
                for x0 in stride(from: 60.0, through: 180.0, by: 20.0) {
                    var x = x0, y = y0
                    let rho = fp_track(a, b, Int32(w), Int32(h), Int32(levels), 5, x0, y0, &x, &y)
                    if rho < -1 { errors.append(.infinity); continue }
                    errors.append(hypot(x - (x0 + dx), y - (y0 + dy)))
                }
            }
            errors.sort()
            XCTAssertLessThan(errors[errors.count / 2], 0.1, "median error, shift \(dx), \(dy)")
            XCTAssertLessThan(errors[errors.count * 9 / 10], 0.25, "90th percentile, shift \(dx), \(dy)")
        }
    }

    /// A small in-plane rotation, and a change of gain and offset (exposure) together: the
    /// normalised patches do not see the photometric change, and 2 degrees is within reach of a
    /// translation-only window.
    func testLucasKanadeToleratesSmallRotationAndExposureChange() {
        let w = 240, h = 180
        let tex = BlobTexture(seed: 6, width: Double(w), height: Double(h), count: 500)
        let a = tex.image(width: w, height: h, noise: 1.0, seed: 3) { ($0, $1) }
        let t = 2.0 * .pi / 180, cx = 120.0, cy = 90.0
        // The new image shows the texture rotated by t about the centre, 30% brighter.
        let b = tex.image(width: w, height: h, noise: 1.0, seed: 4, gain: 1.3, offset: -20) { x, y in
            (cx + cos(t) * (x - cx) + sin(t) * (y - cy), cy - sin(t) * (x - cx) + cos(t) * (y - cy))
        }
        var errors: [Double] = []
        var rhos: [Double] = []
        for y0 in stride(from: 50.0, through: 130.0, by: 20.0) {
            for x0 in stride(from: 60.0, through: 180.0, by: 20.0) {
                let ex = cx + cos(t) * (x0 - cx) - sin(t) * (y0 - cy), ey = cy + sin(t) * (x0 - cx) + cos(t) * (y0 - cy)
                var x = x0, y = y0
                let rho = fp_track(a, b, Int32(w), Int32(h), 3, 5, x0, y0, &x, &y)
                rhos.append(rho)
                errors.append(rho < -1 ? .infinity : hypot(x - ex, y - ey))
            }
        }
        errors.sort(); rhos.sort()
        XCTAssertLessThan(errors[errors.count / 2], 0.15)
        XCTAssertLessThan(errors[errors.count * 9 / 10], 0.4)
        XCTAssertGreaterThan(rhos[rhos.count / 2], 0.9, "gain and offset are normalised away")
    }

    /// A flat patch (no texture) has nothing to track: refused, not a made-up answer.
    func testLucasKanadeRefusesAFlatPatch() {
        let w = 120, h = 90
        let flat = [UInt8](repeating: 100, count: w * h)
        var x = 60.0, y = 45.0
        XCTAssertLessThan(fp_track(flat, flat, Int32(w), Int32(h), 2, 4, 60, 45, &x, &y), -1)
    }

    // MARK: Geometry

    /// Two-point RANSAC with planted wrong matches. Under pure rotation every planted outlier
    /// goes. Under translation, the ones the epipolar geometry can see go (a wrong match that lies
    /// along its own epipolar line looks right to any two-view check); the true matches stay.
    func testRansacRemovesPlantedOutliers() {
        let f = 500.0   // pixels per radian, as the front-end passes
        func unit(_ v: (Double, Double, Double)) -> (Double, Double, Double) { let l = sqrt(v.0 * v.0 + v.1 * v.1 + v.2 * v.2); return (v.0 / l, v.1 / l, v.2 / l) }
        func cross(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> (Double, Double, Double) {
            (a.1 * b.2 - a.2 * b.1, a.2 * b.0 - a.0 * b.2, a.0 * b.1 - a.1 * b.0)
        }
        for (case_, t) in [(0, (0.3, -0.05, 0.1)), (1, (0.0, 0.0, 0.0))] {
            var r = SeededRNG(seed: UInt64(10 + case_), stream: 44)
            let n = 120
            var b = [Double](), g = [Double](), planted = [Bool](), visible = [Bool]()
            for k in 0..<n {
                let p = (r.uniform(-2, 2), r.uniform(-1.5, 1.5), r.uniform(1.5, 6))
                let bb = unit(p)
                b += [bb.0, bb.1, bb.2]
                // Seen from the second position (no rotation: g is already in the first view's
                // axes), with 0.05 degrees of noise.
                var q = (p.0 - t.0 + r.gauss() * 0.0009 * p.2, p.1 - t.1 + r.gauss() * 0.0009 * p.2, p.2 - t.2)
                let bad = k % 5 == 2
                if bad {   // a wrong match: 2 to 6 degrees away
                    let off = r.uniform(0.035, 0.1) * r.sign(), turn = r.uniform(0, 2 * .pi)
                    q = (q.0 + off * cos(turn) * q.2, q.1 + off * sin(turn) * q.2, q.2)
                }
                let gg = unit(q)
                g += [gg.0, gg.1, gg.2]
                planted.append(bad)
                // How far off its epipolar plane (through the true translation) the match is.
                let tn = sqrt(t.0 * t.0 + t.1 * t.1 + t.2 * t.2)
                let n_ = cross(gg, bb)
                let off = tn == 0 ? sqrt(n_.0 * n_.0 + n_.1 * n_.1 + n_.2 * n_.2)
                    : abs((t.0 * n_.0 + t.1 * n_.1 + t.2 * n_.2) / tn) / max(0.1, { let c = cross((t.0 / tn, t.1 / tn, t.2 / tn), gg); return sqrt(c.0 * c.0 + c.1 * c.1 + c.2 * c.2) }())
                visible.append(off * f > 12)
            }
            var inl = [UInt8](repeating: 0, count: n)
            var thr = 0.0
            let count = fp_ransac(b, g, Int32(n), 2 / f, 0.75 / f, 6 / f, 7, &inl, &thr)
            let visibleKept = (0..<n).filter { planted[$0] && visible[$0] && inl[$0] != 0 }.count
            let inliersLost = (0..<n).filter { !planted[$0] && inl[$0] == 0 }.count
            XCTAssertEqual(visibleKept, 0, "case \(case_)")
            XCTAssertLessThanOrEqual(inliersLost, 2, "case \(case_)")
            if case_ == 1 { XCTAssertEqual(visible.filter { $0 }.count, n / 5, "under rotation every wrong match shows") }
            else { XCTAssertGreaterThan(visible.filter { $0 }.count, n / 10, "most wrong matches show") }
            XCTAssertEqual(Int(count), inl.filter { $0 != 0 }.count)
            XCTAssertGreaterThanOrEqual(thr, 0.75 / f); XCTAssertLessThanOrEqual(thr, 6 / f)
        }
    }

    /// A seated head moving 1 cm sideways with a few close points in view (a desk at 0.4 m) and
    /// the rest of the room at 5 m: the close points carry the translation (12.5 px of parallax
    /// against 1 px). Rotation alone is still the model the threshold comes from, but the close
    /// points stay when they are a consistent minority (5 to 10 of 100), and planted wrong
    /// matches still go. Before stage C every close point was rejected below 12 of 100.
    func testRansacKeepsANearFieldParallaxMinority() {
        let f = 500.0
        func unit(_ v: (Double, Double, Double)) -> (Double, Double, Double) { let l = sqrt(v.0 * v.0 + v.1 * v.1 + v.2 * v.2); return (v.0 / l, v.1 / l, v.2 / l) }
        for near in [5, 8, 10] {
            var r = SeededRNG(seed: UInt64(50 + near), stream: 47)
            let n = 100, t = (0.01, 0.0, 0.0)
            var b = [Double](), g = [Double](), kind = [Int]()   // 0 far, 1 near, 2 wrong match
            for k in 0..<n {
                let isNear = k < near, wrong = !isNear && k % 25 == 7
                let depth = isNear ? 0.4 : 5.0
                let x = r.uniform(-0.5, 0.5), y = r.uniform(-0.35, 0.35)
                let p = (x * depth, y * depth, depth)
                let bb = unit(p)
                b += [bb.0, bb.1, bb.2]
                var q = (p.0 - t.0 + r.gauss() * 0.0004 * depth, p.1 - t.1 + r.gauss() * 0.0004 * depth, p.2 - t.2)
                if wrong {   // a wrong match: 2 to 6 degrees away, any direction
                    let off = r.uniform(0.035, 0.1), turn = r.uniform(0, 2 * .pi)
                    q = (q.0 + off * cos(turn) * q.2, q.1 + off * sin(turn) * q.2, q.2)
                }
                let gg = unit(q)
                g += [gg.0, gg.1, gg.2]
                kind.append(isNear ? 1 : wrong ? 2 : 0)
            }
            var inl = [UInt8](repeating: 0, count: n)
            var thr = 0.0
            let count = fp_ransac(b, g, Int32(n), 2 / f, 0.75 / f, 6 / f, 11, &inl, &thr)
            let nearKept = (0..<n).filter { kind[$0] == 1 && inl[$0] != 0 }.count
            let farKept = (0..<n).filter { kind[$0] == 0 && inl[$0] != 0 }.count
            let wrongKept = (0..<n).filter { kind[$0] == 2 && inl[$0] != 0 }.count
            XCTAssertGreaterThanOrEqual(nearKept, near - 2, "\(near) near points of 100 (when translation wins outright its threshold is the tight one of the far points)")
            XCTAssertGreaterThanOrEqual(farKept, kind.filter { $0 == 0 }.count - 2, "\(near) near points of 100")
            XCTAssertLessThanOrEqual(wrongKept, 1, "\(near) near points of 100 (a wrong match that lies along its own epipolar line looks right to any two-view check)")
            XCTAssertEqual(Int(count), inl.filter { $0 != 0 }.count)
        }
    }

    // MARK: The whole front-end

    /// A 20 degree turn between images (600 deg/s at 30 images a second): with the gyro's
    /// rotation the tracks are where the rotation puts them; most survive.
    func testGyroPredictionCarriesTracksThroughAFastTurn() {
        let sky = SkyTexture(seed: 8)
        let cam = pinhole(width: 320, height: 240, f: 260)
        let step = 20.0 * .pi / 180
        func render(_ k: Int) -> [UInt8] {
            var r = SeededRNG(seed: UInt64(100 + k), stream: 45)
            var img = [UInt8](repeating: 0, count: 320 * 240)
            for y in 0..<240 {
                for x in 0..<320 {
                    var d = ((Double(x) + 0.5 - 160) / 260, (Double(y) + 0.5 - 120) / 260, 1.0)
                    let n = sqrt(d.0 * d.0 + d.1 * d.1 + 1)
                    d = (d.0 / n, d.1 / n, d.2 / n)
                    // The camera has turned by k steps: world = R_y(k step) camera.
                    img[y * 320 + x] = UInt8(max(0, min(255, (sky.value(rotateY(d, Double(k) * step)) + 2 * r.gauss()).rounded())))
                }
            }
            return img
        }
        let images = (0..<4).map(render)
        func run(gyro: Bool) -> (survival: Double, errors: [Double], tracks: [[ag_feature]]) {
            let fe = fp_frontend_create()!
            defer { fp_frontend_destroy(fe) }
            var camera = cam
            var prev: [ag_feature] = []
            var kept = 0, seen = 0
            var errors: [Double] = []
            var all: [[ag_feature]] = []
            for (k, img) in images.enumerated() {
                // Bearings in this image are R_y(-step) applied to the previous image's.
                let q = yaw(-step)
                let rc = k > 0 && gyro ? q.withUnsafeBufferPointer { fp_frontend_process(fe, img, 320, 240, 320, &camera, $0.baseAddress, 120, 0) }
                    : fp_frontend_process(fe, img, 320, 240, 320, &camera, nil, 120, 0)
                XCTAssertEqual(rc, 1)
                var out = [ag_feature](repeating: ag_feature(), count: 320)
                let n = Int(fp_frontend_tracks(fe, &out, 320))
                let cur = Array(out[0..<n])
                if k > 0 {
                    let byId = Dictionary(uniqueKeysWithValues: cur.map { ($0.id, $0) })
                    for p in prev {
                        // Where a point at infinity must be now.
                        var d = ((p.u - 160) / 260, (p.v - 120) / 260, 1.0)
                        d = rotateY(d, -step)
                        guard d.2 > 0.2 else { continue }
                        let eu = 160 + 260 * d.0 / d.2, ev = 120 + 260 * d.1 / d.2
                        guard eu > 12, eu < 308, ev > 12, ev < 228 else { continue }
                        seen += 1
                        if let c = byId[p.id] { kept += 1; errors.append(hypot(c.u - eu, c.v - ev)) }
                    }
                }
                prev = cur
                all.append(cur)
            }
            return (seen > 0 ? Double(kept) / Double(seen) : 0, errors.sorted(), all)
        }
        let with = run(gyro: true)
        XCTAssertGreaterThan(with.survival, 0.8, "tracks that stay in view survive the turn")
        XCTAssertFalse(with.errors.isEmpty)
        XCTAssertLessThan(with.errors[with.errors.count / 2], 0.3, "median pixel error")
        XCTAssertLessThan(with.errors.last ?? .infinity, 2.0, "no wrong match survives")
        let without = run(gyro: false)
        XCTAssertLessThan(without.survival, with.survival, "the image search alone does worse at 20 degrees")
        // Bit for bit the same on a second run.
        let again = run(gyro: true)
        XCTAssertEqual(with.tracks.map { $0.map { [Double($0.id), $0.u, $0.v] } }, again.tracks.map { $0.map { [Double($0.id), $0.u, $0.v] } })
    }

    // MARK: Reduction (the budget's power of two)

    /// A reduced level 0 is the exact box mean of the 8-bit pixels (any stride), and its next
    /// level equals level 1 of the unreduced pyramid's next one: halving twice is reducing by 4.
    func testReducedPyramidIsTheExactBoxMean() {
        let w = 403, h = 211, pad = 9
        var r = SeededRNG(seed: 5, stream: 43)
        var img = [UInt8](repeating: 200, count: (w + pad) * h)
        for y in 0..<h { for x in 0..<w { img[y * (w + pad) + x] = UInt8(r.int(256)) } }
        var a = [Float](repeating: 0, count: w * h), b = a
        var aw: Int32 = 0, ah: Int32 = 0, bw: Int32 = 0, bh: Int32 = 0
        XCTAssertGreaterThan(fp_pyramid_reduced(img, Int32(w), Int32(h), Int32(w + pad), 7, 4, 0, &a, Int32(a.count), &aw, &ah), 0)
        XCTAssertEqual(aw, 100); XCTAssertEqual(ah, 52, "403/4 and 211/4, rounded down")
        for y in stride(from: 0, to: 52, by: 5) {
            for x in stride(from: 0, to: 100, by: 7) {
                var sum = 0
                for dy in 0..<4 { for dx in 0..<4 { sum += Int(img[(4 * y + dy) * (w + pad) + 4 * x + dx]) } }
                XCTAssertEqual(a[y * 100 + x], Float(sum) / 16)
            }
        }
        // Reduced by 2, then its level 1: the same numbers as reduced by 4 at level 0.
        XCTAssertGreaterThan(fp_pyramid_reduced(img, Int32(w), Int32(h), Int32(w + pad), 7, 2, 1, &b, Int32(b.count), &bw, &bh), 0)
        XCTAssertEqual(bw, aw); XCTAssertEqual(bh, ah)
        XCTAssertEqual(Array(a[0..<(100 * 52)]), Array(b[0..<(100 * 52)]))
    }

    /// The budget may change the reduction between two images: the tracks carry over (same ids,
    /// positions still right in the camera's pixels) whether the image shrinks or grows.
    func testAReductionChangeKeepsTheTracks() {
        let tex = BlobTexture(seed: 12, width: 1000, height: 700, count: 9000)
        let W = 960, H = 640
        var cam = pinhole(width: Int32(W), height: Int32(H), f: 700)
        // The scene slides 3 px (camera pixels) right and 2 down per image.
        func image(_ k: Int) -> [UInt8] {
            tex.image(width: W, height: H, noise: 1.5, seed: UInt64(300 + k)) { x, y in (x - 3 * Double(k), y - 2 * Double(k)) }
        }
        let reductions = [1, 1, 2, 2, 4, 4, 2, 1, 1, 4, 1]
        let fe = fp_frontend_create()!
        defer { fp_frontend_destroy(fe) }
        var prev: [Int64: ag_feature] = [:]
        var carried = 0, offered = 0
        var errors: [Double] = []
        for (k, red) in reductions.enumerated() {
            let img = image(k)
            XCTAssertEqual(fp_frontend_process_reduced(fe, img, Int32(W), Int32(H), Int32(W), &cam, nil, 120, 0, Int32(red)), 1)
            var st = ag_frontend_stats(); fp_frontend_stats(fe, &st)
            XCTAssertEqual(st.reduction, Int32(red)); XCTAssertEqual(st.image_width, Int32(W / red))
            var out = [ag_feature](repeating: ag_feature(), count: 320)
            let n = Int(fp_frontend_tracks(fe, &out, 320))
            let cur = Dictionary(uniqueKeysWithValues: out[0..<n].map { ($0.id, $0) })
            if k > 0 {
                for (id, p) in prev {
                    let eu = p.u + 3, ev = p.v + 2
                    guard eu > 40, eu < Double(W - 40), ev > 40, ev < Double(H - 40) else { continue }
                    offered += 1
                    if let c = cur[id] { carried += 1; errors.append(hypot(c.u - eu, c.v - ev) / Double(red)) }
                }
            }
            prev = cur
        }
        XCTAssertGreaterThan(offered, 300)
        XCTAssertGreaterThan(Double(carried) / Double(offered), 0.85, "tracks survive the size changes")
        errors.sort()
        XCTAssertLessThan(errors[errors.count / 2], 0.25, "median error, pixels of the working image")
        XCTAssertLessThan(errors[errors.count * 95 / 100], 1.0)
    }

    /// The budget reduces a large image before it gives up features, never below 320 wide, and
    /// gives the full image back when the cost falls. Driven with modelled costs through the ABI.
    func testBudgetReducesTheImageFromTheMeasuredCostAndGivesItBack() {
        var c = ag_default_config()
        c.tracker = Int32(AG_TRACKER_ROTATION)
        c.camera.width = 1280; c.camera.height = 960; c.camera.fx = 900; c.camera.fy = 900; c.camera.cx = 640; c.camera.cy = 480
        let h = ag_create(&c)!
        defer { ag_destroy(h) }
        let W = 1280, H = 960, stride = 1296
        var img = [UInt8](repeating: 0, count: stride * H)
        for y in 0..<H { for x in 0..<W { img[y * stride + x] = UInt8((x * 7 + y * 13) % 251) } }
        var t: Int64 = 1_000_000_000
        func frames(_ n: Int, costMs: (Int32) -> Double) -> (reduction: Int32, width: Int32, features: Int32, divisor: Int32) {
            var st = ag_frontend_stats(), cal = ag_calibration()
            for _ in 0..<n {
                t += 16_666_667
                XCTAssertEqual(ag_push_image(h, t, 0, Int32(W), Int32(H), Int32(stride), img), Int32(AG_OK))
                ag_get_frontend_stats(h, &st)
                ag_report_frame_cost(h, Int64(costMs(st.reduction) * 1e6))
            }
            ag_get_calibration(h, &cal)
            return (st.reduction, st.image_width, cal.feature_budget, cal.update_divisor)
        }
        // 60 Hz: 35% of 16.7 ms is 5.8 ms. The full image costs 12.2 ms, a quarter of it 3.2 ms.
        let full = frames(30, costMs: { _ in 0.5 })
        XCTAssertEqual(full.reduction, 1, "cheap: the image as given")
        let busy = frames(240, costMs: { r in 12.0 / Double(r * r) + 0.2 })
        XCTAssertEqual(busy.reduction, 2, "halved before features are given up")
        XCTAssertEqual(busy.width, 640)
        XCTAssertEqual(busy.divisor, 1)
        // Nothing fits: features to the floor, then 320 wide (never less), then the update rate.
        let hopeless = frames(600, costMs: { _ in 40 })
        XCTAssertEqual(hopeless.reduction, 4); XCTAssertEqual(hopeless.width, 320)
        XCTAssertEqual(hopeless.features, 40); XCTAssertGreaterThan(hopeless.divisor, 1)
        // The load goes: update rate, features, then the full image come back.
        let idle = frames(2400, costMs: { _ in 0.3 })
        XCTAssertEqual(idle.reduction, 1); XCTAssertEqual(idle.divisor, 1); XCTAssertEqual(idle.features, 300)
    }

    /// With images the front-end runs on every image, skipped by the update divisor or not. A
    /// front-end that alone costs 1.3 times one frame's share must not be taken to fit once the
    /// divisor is 2 (the cost compared with two frames' time): it keeps asking for less until
    /// nothing is left to give. And an image wider than the widest the suite renders starts
    /// halved, before any cost is known.
    func testImageCostIsCountedPerImageAndAWideImageStartsReduced() {
        var c = ag_default_config()
        c.tracker = Int32(AG_TRACKER_ROTATION)
        c.camera.width = 640; c.camera.height = 480; c.camera.fx = 450; c.camera.fy = 450; c.camera.cx = 320; c.camera.cy = 240
        let h = ag_create(&c)!
        defer { ag_destroy(h) }
        XCTAssertEqual(ag_set_thermal(h, Int32(AG_THERMAL_CRITICAL)), Int32(AG_OK))
        let W = 640, H = 480
        var img = [UInt8](repeating: 0, count: W * H)
        for y in 0..<H { for x in 0..<W { img[y * W + x] = UInt8((x * 7 + y * 13) % 251) } }
        var t: Int64 = 1_000_000_000
        // 60 Hz at the critical level: 10% of 16.7 ms is 1.67 ms. The front-end costs 2.2 ms on
        // every image, the filter 0.3 ms more on the images that run it.
        var st = ag_frontend_stats(), cal = ag_calibration()
        for _ in 0..<1200 {
            t += 16_666_667
            XCTAssertEqual(ag_push_image(h, t, 0, Int32(W), Int32(H), Int32(W), img), Int32(AG_OK))
            ag_get_frontend_stats(h, &st)
            ag_get_calibration(h, &cal)
            ag_report_frame_cost(h, Int64(2.2e6 + 0.3e6))
        }
        ag_get_calibration(h, &cal)
        XCTAssertEqual(st.image_width, 320, "the image went to the floor first")
        XCTAssertEqual(cal.feature_budget, c.min_features)
        XCTAssertEqual(cal.update_divisor, 4, "a per-image cost over the share never fits by skipping filter updates")

        // A 1920-wide plane starts at 960 wide, with no cost reported yet.
        var c2 = ag_default_config()
        c2.tracker = Int32(AG_TRACKER_ROTATION)
        c2.camera.width = 1920; c2.camera.height = 1440; c2.camera.fx = 1350; c2.camera.fy = 1350; c2.camera.cx = 960; c2.camera.cy = 720
        let h2 = ag_create(&c2)!
        defer { ag_destroy(h2) }
        let W2 = 1920, H2 = 1440, stride2 = 1984
        let big = [UInt8](repeating: 90, count: stride2 * H2)
        XCTAssertEqual(ag_push_image(h2, 1_000_000_000, 0, Int32(W2), Int32(H2), Int32(stride2), big), Int32(AG_OK))
        var st2 = ag_frontend_stats(); ag_get_frontend_stats(h2, &st2)
        XCTAssertEqual(st2.reduction, 2); XCTAssertEqual(st2.image_width, 960)
    }

    /// After a pause longer than the gyro history the core keeps (the app in the background), the
    /// first image is not given a rotation integrated across the gap: no prediction at all. A
    /// short gap (an image stamped a little after the newest sample) is still predicted.
    func testNoGyroPredictionAcrossAPauseLongerThanTheHistory() {
        var c = ag_default_config()
        c.tracker = Int32(AG_TRACKER_ROTATION)
        let h = ag_create(&c)!
        defer { ag_destroy(h) }
        var img = [UInt8](repeating: 0, count: 640 * 480)
        for y in 0..<480 { for x in 0..<640 { img[y * 640 + x] = UInt8((x * 7 + y * 13) % 251) } }
        let w: [Double] = [0, 2.0, 0], a: [Double] = [0, 0, 9.81]
        var t: Int64 = 1_000_000_000
        func imu(_ n: Int) { for _ in 0..<n { t += 1_000_000; XCTAssertEqual(ag_push_imu(h, t, w, a), Int32(AG_OK)) } }
        imu(100)
        XCTAssertEqual(ag_push_image(h, t, 0, 640, 480, 640, img), Int32(AG_OK))
        imu(33)
        XCTAssertEqual(ag_push_image(h, t, 0, 640, 480, 640, img), Int32(AG_OK))
        var st = ag_frontend_stats(); ag_get_frontend_stats(h, &st)
        XCTAssertEqual(st.gyro_rotation_rad, 2.0 * 0.033, accuracy: 0.005, "covered: the gyro's turn")
        // An image stamped 40 ms past the newest sample (camera-to-IMU offset and delivery; 40 IMU
        // periods here) still gets a prediction: the newest rate is held across a short gap.
        imu(33)
        XCTAssertEqual(ag_push_image(h, t + 40_000_000, 0, 640, 480, 640, img), Int32(AG_OK))
        ag_get_frontend_stats(h, &st)
        XCTAssertEqual(st.gyro_rotation_rad, 2.0 * 0.073, accuracy: 0.005, "held across a short gap")
        // 5 s of samples (more than the 4096 kept), then an image: its interval starts before
        // the oldest sample kept.
        imu(5000)
        XCTAssertEqual(ag_push_image(h, t, 0, 640, 480, 640, img), Int32(AG_OK))
        ag_get_frontend_stats(h, &st)
        XCTAssertEqual(st.gyro_rotation_rad, 0, "no prediction across the gap")
        // And no samples for a while before the next image: not held across that gap either.
        t += 900_000_000
        XCTAssertEqual(ag_push_image(h, t, 0, 640, 480, 640, img), Int32(AG_OK))
        ag_get_frontend_stats(h, &st)
        XCTAssertEqual(st.gyro_rotation_rad, 0, "the newest sample is far behind the image")
    }

    /// Detection: within the budget, at most the per-cell cap in any grid cell, nothing on a
    /// flat area, and the noise measured from the image.
    func testDetectorRespectsBudgetCellCapsAndFlatAreasAndMeasuresNoise() {
        let w = 400, h = 300
        let tex = BlobTexture(seed: 9, width: Double(w), height: Double(h), count: 1400)
        var r = SeededRNG(seed: 9, stream: 46)
        var img = tex.image(width: w, height: h, noise: 3, seed: 5) { ($0, $1) }
        for y in 0..<h { for x in (w / 2)..<w { img[y * w + x] = UInt8(max(0, min(255, (90 + 0.1 * Double(x) + 3 * r.gauss()).rounded()))) } }
        var cam = pinhole(width: Int32(w), height: Int32(h), f: 330)
        for target in [40, 120] {
            let fe = fp_frontend_create()!
            defer { fp_frontend_destroy(fe) }
            XCTAssertEqual(fp_frontend_process(fe, img, Int32(w), Int32(h), Int32(w), &cam, nil, Int32(target), 0), 1)
            var out = [ag_feature](repeating: ag_feature(), count: 320)
            let n = Int(fp_frontend_tracks(fe, &out, 320))
            var s = ag_frontend_stats()
            fp_frontend_stats(fe, &s)
            XCTAssertGreaterThan(n, target / 4, "target \(target)")
            XCTAssertLessThanOrEqual(n, target, "target \(target)")
            XCTAssertEqual(Int(s.features), n)
            for f in out[0..<n] { XCTAssertLessThan(f.u, Double(w / 2) + 4, "nothing on the flat half (target \(target))") }
            var cells = [Int](repeating: 0, count: Int(s.grid_cols * s.grid_rows))
            for f in out[0..<n] {
                let c = min(Int(s.grid_cols) - 1, Int(f.u / Double(w) * Double(s.grid_cols)))
                let rr = min(Int(s.grid_rows) - 1, Int(f.v / Double(h) * Double(s.grid_rows)))
                cells[rr * Int(s.grid_cols) + c] += 1
            }
            XCTAssertLessThanOrEqual(cells.max() ?? 0, 3, "per-cell cap")
            XCTAssertEqual(s.noise_sigma, 3.0, accuracy: 0.45, "noise measured from the image")
        }
    }

    /// The feature count, levels and window follow the image size and the budget pressure.
    func testSizesScaleWithTheImageAndThePressure() {
        var cache: [Int: [UInt8]] = [:]
        func stats(_ w: Int, _ h: Int, pressure: Int32) -> ag_frontend_stats {
            let img = cache[w] ?? BlobTexture(seed: 12, width: Double(w), height: Double(h), count: w * h / 150).image(width: w, height: h, noise: 2, seed: 6) { ($0, $1) }
            cache[w] = img
            var cam = pinhole(width: Int32(w), height: Int32(h), f: Double(w) * 0.8)
            let fe = fp_frontend_create()!
            defer { fp_frontend_destroy(fe) }
            XCTAssertEqual(fp_frontend_process(fe, img, Int32(w), Int32(h), Int32(w), &cam, nil, 100, pressure), 1)
            var s = ag_frontend_stats()
            fp_frontend_stats(fe, &s)
            return s
        }
        let small = stats(320, 240, pressure: 0), large = stats(1280, 720, pressure: 0), pressed = stats(1280, 720, pressure: 2)
        XCTAssertLessThan(small.levels, large.levels)
        XCTAssertLessThan(small.patch_radius, large.patch_radius)
        XCTAssertLessThan(pressed.levels, large.levels)
        XCTAssertLessThan(pressed.patch_radius, large.patch_radius)
        XCTAssertEqual(large.target, 100)
    }

    // MARK: Renderer and image traces

    /// Same seed, same pixels; another seed, another device image size within the range.
    func testRendererIsSeededAndSizesVary() throws {
        let i = try XCTUnwrap(Suite.imageScenarios.firstIndex { $0.name == "img_room_seated_hands" })
        let sim = Simulator.run(Suite.config(tracker: .vio, scenario: i, seed: 3, duration: 2, images: true))
        let a = try XCTUnwrap(ImageRenderer(sim)), b = try XCTUnwrap(ImageRenderer(sim))
        let f = frames(sim)[20]
        let x = a.render(frame: 20, stamp: f.t, exposureNs: f.exposure), y = b.render(frame: 20, stamp: f.t, exposureNs: f.exposure)
        XCTAssertEqual(x.luma, y.luma)
        XCTAssertEqual(x.width * x.height, x.luma.count)
        let mean = Double(x.luma.reduce(0) { $0 + Int($1) }) / Double(x.luma.count)
        XCTAssertGreaterThan(mean, 20); XCTAssertLessThan(mean, 235)
        var widths = Set<Int>()
        for seed in UInt64(1)...12 {
            let s = Simulator.run(Suite.config(tracker: .vio, scenario: i, seed: seed, duration: 0.5, images: true))
            let im = Imaging.random(seed: seed, device: s.device)
            XCTAssertGreaterThanOrEqual(im.width, 320); XCTAssertLessThanOrEqual(im.width, 1280)
            widths.insert(im.width)
        }
        XCTAssertGreaterThan(widths.count, 8, "image sizes are drawn per seed")
    }

    /// Pixel-free runs do not change when the renderer exists: the image suite's feature input
    /// is the same simulator, and its draws never touch the image streams.
    func testRenderingDrawsNothingFromTheSimulatorsStreams() throws {
        let i = try XCTUnwrap(Suite.imageScenarios.firstIndex { $0.name == "img_room_walk" })
        let one = Simulator.run(Suite.config(tracker: .vio, scenario: i, seed: 4, duration: 3, images: true))
        let r = try XCTUnwrap(ImageRenderer(one))
        let f5 = frames(one)[5]
        _ = r.render(frame: 5, stamp: f5.t, exposureNs: f5.exposure)
        let two = Simulator.run(Suite.config(tracker: .vio, scenario: i, seed: 4, duration: 3, images: true))
        XCTAssertEqual(frames(one), frames(two))
    }

    func testPgmRoundTripAndStrictReader() throws {
        let px: [UInt8] = (0..<(7 * 5)).map { UInt8($0 * 7 % 256) }
        let data = ImageTrace.pgm(width: 7, height: 5, pixels: px)
        let back = try ImageTrace.readPGM(data)
        XCTAssertEqual(back.width, 7); XCTAssertEqual(back.height, 5); XCTAssertEqual(back.pixels, px)
        XCTAssertNoThrow(try ImageTrace.readPGM(Data("P5\n# a comment\n7 5\n255\n".utf8) + Data(px)))
        XCTAssertThrowsError(try ImageTrace.readPGM(data.dropLast()))
        XCTAssertThrowsError(try ImageTrace.readPGM(Data("P5\n7 5\n65535\n".utf8) + Data(px)))
        XCTAssertThrowsError(try ImageTrace.readPGM(Data("P2\n7 5\n255\n".utf8) + Data(px)))
        XCTAssertEqual(ImageTrace.folder(forTrace: "/x/vio-1.jsonl"), "/x/vio-1-cam0")
        // A frame with a stride wider than the image writes only the image, and reads back by stamp.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vio-pgm-\(ProcessInfo.processInfo.processIdentifier)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var wide = [UInt8](repeating: 9, count: 10 * 5)
        for y in 0..<5 { for x in 0..<7 { wide[y * 10 + x] = px[y * 7 + x] } }
        try ImageTrace.write(ImageFrame(t: 123_456_789, exposure: 4_000_000, width: 7, height: 5, stride: 10, luma: wide), toFolder: dir.path)
        let frame = FeatureFrame(t: 123_456_789, exposure: 4_000_000, features: [])
        let read = try XCTUnwrap(try ImageTrace.read(folder: dir.path, frame: frame))
        XCTAssertEqual(read.luma, px); XCTAssertEqual(read.stride, 7)
        XCTAssertNil(try ImageTrace.read(folder: dir.path, frame: FeatureFrame(t: 1, exposure: 0, features: [])))
    }

    // MARK: End to end

    /// Rendered pixels through ag_push_image into the 6DoF filter: the front-end follows the
    /// rendered points to under a pixel and the tracker produces a finite pose. Short and small
    /// (seed 4 draws a 359 x 269 image), so it fits the test script's budget.
    func testRenderedImagesThroughTheCoreSmoke() throws {
        let i = try XCTUnwrap(Suite.imageScenarios.firstIndex { $0.name == "img_room_seated" })
        let m = try XCTUnwrap(Suite.runOne(tracker: .vio, scenario: i, seed: 4, duration: 8, images: true, input: .pixels))
        let fe = try XCTUnwrap(m.frontEnd)
        XCTAssertGreaterThan(fe.images, 100)
        XCTAssertGreaterThan(fe.featuresPerImage, 30)
        XCTAssertLessThan(fe.errorMedianPx, 1.0)
        XCTAssertLessThan(fe.outlierPct, 5)
        XCTAssertEqual(fe.noiseSigma, fe.trueNoiseSigma, accuracy: 0.25 * fe.trueNoiseSigma, "noise measured from the image")
        XCTAssertTrue(m.ateM.isFinite)
    }
}
