// Front-end metrics against the rendered ground truth: where each track should be, image by
// image, from the surface under its first position.
// SPDX-License-Identifier: AGPL-3.0-or-later
import AGVio
import Foundation

public struct FrontEndMetrics: Equatable, Sendable {
    public var images = 0
    public var imageWidth = 0, imageHeight = 0
    public var featuresPerImage = 0.0           // tracks handed to the tracker, mean per image
    public var trackLengthMedian = 0.0          // images a track lived (tracks that ended before the run did)
    public var trackLengthMean = 0.0
    public var errorMedianPx = 0.0              // track position against the truth, image pixels, every follow-up observation
    public var errorP90Px = 0.0
    /// Observations more than 3 px (scaled with the image width past 640) from where their
    /// surface point is, or on a point hidden behind something nearer: wrong tracks the filter
    /// is handed.
    public var outlierPct = 0.0
    /// Over images where the head turned faster than 150 deg/s: the share of the previous
    /// image's tracks that were lost. nil when the run had no such image.
    public var fastTurnLossPct: Double? = nil
    public var lostPct = 0.0                    // all images: share of the previous image's tracks lost
    public var geometryRejectPct = 0.0          // share of tracked points the RANSAC removed
    /// Why tracks ended, as shares of the previous image's tracks: left the view, Lucas-Kanade
    /// failed, forward-backward, patch similarity, geometry.
    public var lostByReasonPct: [Double] = [0, 0, 0, 0, 0]
    public var noiseSigma = 0.0                 // the front-end's noise estimate, median over images
    public var trueNoiseSigma = 0.0             // the renderer's noise at mid grey
    public var levels = 0, patchRadius = 0
    /// Wall clock of the front-end alone per image on this host, microseconds. Never gated.
    public var costUsPerImage: Double? = nil

    /// Lower is better; gated when present.
    public var gated: [(String, Double)] {
        var g: [(String, Double)] = [("feErrMedPx", errorMedianPx), ("feErrP90Px", errorP90Px), ("feOutlierPct", outlierPct), ("feLostPct", lostPct)]
        if let v = fastTurnLossPct { g.append(("feFastTurnLossPct", v)) }
        return g
    }
}

/// Collects what the front-end did, image by image, and scores it at the end.
public final class FrontEndRecorder {
    let renderer: ImageRenderer
    let run: SimRun
    var truth: [Int64: ImageRenderer.SurfacePoint] = [:]   // track id -> surface point
    var noTruth: Set<Int64> = []
    var firstSeen: [Int64: Int] = [:], lastSeen: [Int64: Int] = [:]
    var errors: [Double] = []
    var outliers = 0, observations = 0
    var prevCount = 0
    var lost = 0, lostBase = 0, fastLost = 0, fastBase = 0
    var geometryRejected = 0, geometryBase = 0
    var reasons = [0, 0, 0, 0, 0]
    var features = 0, images = 0
    var noise: [Double] = []
    var levels = 0, radius = 0
    /// Score every `stride`-th track (by id) only: the ground truth costs a ray cast per track
    /// and image.
    let stride: Int64

    public init(renderer: ImageRenderer, run: SimRun, stride: Int = 1) {
        self.renderer = renderer
        self.run = run
        self.stride = Int64(max(1, stride))
    }

    public func record(frame i: Int, tracker: Tracker) {
        let s = tracker.frontEndStats
        let tracks = tracker.tracks()
        images += 1
        features += tracks.count
        noise.append(s.noise_sigma)
        levels = Int(s.levels); radius = Int(s.patch_radius)
        if prevCount > 0 {
            let gone = Int(s.lost_view + s.lost_klt + s.lost_backward + s.lost_photometric + s.lost_geometry)
            lost += gone; lostBase += prevCount
            reasons[0] += Int(s.lost_view); reasons[1] += Int(s.lost_klt); reasons[2] += Int(s.lost_backward)
            reasons[3] += Int(s.lost_photometric); reasons[4] += Int(s.lost_geometry)
            geometryRejected += Int(s.lost_geometry); geometryBase += Int(s.tracked + s.lost_geometry)
            let rate = length(run.trajectory.at(run.frameCaptureS[i]).wHead)
            if rate > 150 * .pi / 180 { fastLost += gone; fastBase += prevCount }
        }
        prevCount = tracks.count
        let im = renderer.imaging
        let sx = Imaging.reduction(run.trace.header.camera.width, im.width), sy = Imaging.reduction(run.trace.header.camera.height, im.height)
        let scale = max(1, Double(im.width) / 640)
        for f in tracks {
            if firstSeen[f.id] == nil { firstSeen[f.id] = i }
            lastSeen[f.id] = i
            guard f.id % stride == 0 else { continue }
            let x = f.u / sx, y = f.v / sy
            if let p = truth[f.id] {
                observations += 1
                guard let q = renderer.project(p, frame: i) else { outliers += 1; continue }
                let e = ((q.x - x) * (q.x - x) + (q.y - y) * (q.y - y)).squareRoot()
                errors.append(e)
                if q.occluded || e > 3 * scale { outliers += 1 }
            } else if !noTruth.contains(f.id) {
                if let p = renderer.surface(frame: i, x: x, y: y) { truth[f.id] = p } else { noTruth.insert(f.id) }
            }
        }
    }

    public func metrics() -> FrontEndMetrics {
        var m = FrontEndMetrics()
        m.images = images
        m.imageWidth = renderer.imaging.width
        m.imageHeight = renderer.imaging.height
        m.featuresPerImage = images > 0 ? Double(features) / Double(images) : 0
        let lastImage = images - 1
        let lengths = firstSeen.keys.compactMap { id -> Double? in
            guard let a = firstSeen[id], let b = lastSeen[id], b < lastImage else { return nil }
            return Double(b - a + 1)
        }.sorted()
        if !lengths.isEmpty {
            m.trackLengthMedian = lengths[lengths.count / 2]
            m.trackLengthMean = lengths.reduce(0, +) / Double(lengths.count)
        }
        let e = errors.sorted()
        if !e.isEmpty { m.errorMedianPx = e[e.count / 2]; m.errorP90Px = e[min(e.count - 1, e.count * 9 / 10)] }
        m.outlierPct = observations > 0 ? Double(outliers) / Double(observations) * 100 : 0
        m.lostPct = lostBase > 0 ? Double(lost) / Double(lostBase) * 100 : 0
        m.lostByReasonPct = reasons.map { lostBase > 0 ? Double($0) / Double(lostBase) * 100 : 0 }
        m.fastTurnLossPct = fastBase > 0 ? Double(fastLost) / Double(fastBase) * 100 : nil
        m.geometryRejectPct = geometryBase > 0 ? Double(geometryRejected) / Double(geometryBase) * 100 : 0
        let n = noise.sorted()
        if !n.isEmpty { m.noiseSigma = n[n.count / 2] }
        let im = renderer.imaging
        m.trueNoiseSigma = (im.shot * 0.5 * im.brightness + im.read * im.read).squareRoot()
        m.levels = levels; m.patchRadius = radius
        return m
    }
}
