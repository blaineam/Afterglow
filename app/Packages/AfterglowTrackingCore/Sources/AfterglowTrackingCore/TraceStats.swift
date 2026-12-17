import Foundation
import simd

/// The statistics the sim-fidelity gate (hand-tracking.md, M1b) compares between a simulated trace
/// and a recorded one. Pure functions of trace data: the same numbers for the same files.
///
/// Methods (each stated so a reader can disagree with them):
/// - Hands are followed through a trace by a plain association on the detector's own output: a
///   result's hand joins the active track whose last wrist is nearest (within 0.3 image widths),
///   nearest pairs first; a track is active for 0.6 s (the solver's grace) after it was last seen.
///   Raw detector output has no identity, so this is a stand-in for it, applied the same way to a sim
///   trace and a recorded one.
/// - Dropout run: results a track missed between two sightings less than 0.6 s apart.
/// - Hand lost: a track not seen again for 0.6 s while the trace goes on (or ends 0.6 s before the trace's end).
/// - Chirality flip: a left/right change between two consecutive sightings of one track ("unknown" ignored).
/// - Impossible-pose proxy: the palm's span (HandGeometry.palmSpan) changing by more than 40% between two
///   consecutive results of a track (the solver's own first rule; its other rules need its state).
/// - Gaps: a recorder drop (a `drops` line) is a hole in the results, not a detector dropout: the interval across it is left out of the
///   interval distribution, no dropout run is counted over it, and no track is closed for it; the result rate counts the dropped results.
/// - Jitter: see `jitter` (image-width normalised, landmarks the detector gave no confidence for left out, the median over windows).
public struct TraceStatistics: Equatable, Sendable {
    public struct Distribution: Equatable, Sendable {
        public var count = 0
        public var mean = 0.0, median = 0.0, p95 = 0.0
    }
    public struct Quartiles: Equatable, Sendable {
        public var count = 0
        public var median = 0.0, q1 = 0.0, q3 = 0.0
        public var iqr: Double { q3 - q1 }
    }
    public struct Band: Equatable, Sendable {
        public var low: Double, high: Double
        /// Mean variance in this band, px^2 per landmark axis, over stationary spans; nil if the band is above the Nyquist rate.
        public var power: Double?
    }

    public var traces = 0
    public var frames = 0
    /// Results the device recorder dropped (see `HandTrace.droppedFrames`); each is a gap in the capture times.
    public var droppedFrames = 0
    /// Lines that could not be read (damaged), across the traces.
    public var damagedLines = 0
    /// The lenses and image sizes of the traces pooled (jitter is only comparable like with like).
    public var cameraSources: [String] = []
    public var imageSizes: [String] = []
    public var durationSeconds = 0.0
    /// Frames per second of capture time.
    public var resultRateHz = 0.0
    public var captureIntervalMs = Distribution()
    /// Arrival minus capture.
    public var arrivalDelayMs = Distribution()
    public var jitterBands: [Band] = []
    /// How many stationary spans and how many seconds of data the jitter numbers rest on.
    public var jitterSpans = 0
    public var jitterSeconds = 0.0
    public var dropoutRuns: [Int] = []
    public var chiralityFlips = 0
    public var chiralityFlipsPerMinute = 0.0
    public var handsLost = 0
    public var handsLostPerMinute = 0.0
    public var impossiblePoses = 0
    public var impossiblePosesPerMinute = 0.0
    /// Thumb-to-index tip distance over palm span, at owner-labelled pinch starts and ends.
    public var tipDistanceAtOnset = Quartiles()
    public var tipDistanceAtRelease = Quartiles()
    public var labelCount = 0
    /// Labels that gave no distance: none of the traces' frames within `labelWindow`, or the hand could not be told (side unknown and
    /// two hands in view).
    public var labelsUnresolved = 0
    /// Seconds spent in each thermal state.
    public var thermalSeconds: [String: Double] = [:]

    public var dropoutMeanRun: Double { dropoutRuns.isEmpty ? 0 : Double(dropoutRuns.reduce(0, +)) / Double(dropoutRuns.count) }
    public var dropoutFractionAtLeast3: Double { dropoutRuns.isEmpty ? 0 : Double(dropoutRuns.filter { $0 >= 3 }.count) / Double(dropoutRuns.count) }
    /// Run lengths 1, 2, 3-4, 5-8, 9+.
    public var dropoutHistogram: [Int] {
        var h = [0, 0, 0, 0, 0]
        for r in dropoutRuns { h[r <= 2 ? r - 1 : r <= 4 ? 2 : r <= 8 ? 3 : 4] += 1 }
        return h
    }
}

public enum TraceStats {
    public static let associationRadiusFraction: Float = 0.3
    public static let trackGraceSeconds = 0.6
    public static let impossibleSpanChange: Float = 0.4
    public static let jitterBandEdges: [(Double, Double)] = [(0.5, 1), (1, 2), (2, 4), (4, 7), (7, 10)]
    public static let jitterWindow = 64
    /// A window is stationary when its palm centre, linearly detrended, has a standard deviation under this, in pixels.
    public static let stationaryPalmSigmaPx = 5.0
    /// ... and its palm centre does not travel more than this, peak to peak on either axis, in pixels (a steady swipe is a straight line, which detrending alone would pass).
    public static let stationaryRangePx = 25.0
    /// The label-to-frame search window, seconds.
    public static let labelWindow = 0.2
    /// Jitter is measured in pixels of an image this wide: a landmark's coordinates are scaled to it first (and the stationary thresholds are
    /// in the same pixels), so a different image size gives the same number for the same motion in the image.
    public static let jitterReferenceWidth = 1920.0
    /// A landmark counts in a jitter window only if the detector gave it at least this confidence in every result of the window
    /// (the app writes a landmark Vision did not return as the image's corner with confidence 0), and a window needs this many such landmarks.
    public static let jitterMinConfidence: Float = 0.02
    public static let jitterMinLandmarks = 10

    // MARK: per trace

    private struct Sighting {
        var frame: Int
        var time: Double
        var landmarks: [SIMD2<Float>]
        var confidences: [Float]
        var chirality: RawHand.Chirality
    }
    private struct Track {
        var last: Sighting
        var sightings: [Sighting]
        var closed = false
        /// A recorder gap came since `last`: the next sighting says nothing about dropouts, and the grace starts again at the gap.
        var gapped = false
        var graceFrom = -Double.infinity
    }

    /// Statistics pooled over every trace given (each followed on its own).
    public static func compute(_ traces: [HandTrace]) -> TraceStatistics {
        var s = TraceStatistics()
        var intervals: [Double] = [], delays: [Double] = []
        var bandValues = [[Double]](repeating: [], count: jitterBandEdges.count)
        var onset: [Double] = [], release: [Double] = []
        for trace in traces {
            let frames = trace.frames.sorted { $0.captureMicros < $1.captureMicros }
            guard !frames.isEmpty else { continue }
            s.traces += 1
            s.frames += frames.count
            s.droppedFrames += trace.droppedFrames
            s.damagedLines += trace.damagedLines.count
            let source = trace.header.cameraSource, size = "\(trace.header.width)x\(trace.header.height)"
            if !s.cameraSources.contains(source) { s.cameraSources.append(source) }
            if !s.imageSizes.contains(size) { s.imageSizes.append(size) }
            let duration = frames.count > 1 ? frames.last!.captureTime - frames.first!.captureTime : 0
            s.durationSeconds += duration
            // The frames that come right after a recorder gap (a `drops` line): the first frame at or after its time.
            var gapFrames = Set<Int>()
            for case .drops(_, let micros) in trace.entries {
                if let i = frames.firstIndex(where: { $0.captureMicros >= micros }) { gapFrames.insert(i) }
            }
            for (i, (a, b)) in zip(frames, frames.dropFirst()).enumerated() where !gapFrames.contains(i + 1) { intervals.append((b.captureTime - a.captureTime) * 1000) }
            for f in frames { delays.append(Double(f.arrivalMicros - f.captureMicros) / 1000) }
            for (a, b) in zip(frames, frames.dropFirst()) { s.thermalSeconds[a.thermalState, default: 0] += min(b.captureTime - a.captureTime, 1) }

            let tracks = follow(frames, width: Float(trace.header.width), gapFrames: gapFrames, s: &s, endTime: frames.last!.captureTime)
            let scale = Float(jitterReferenceWidth) / Float(trace.header.width)
            for t in tracks { jitter(of: t, scale: scale, into: &s, bandValues: &bandValues) }

            s.labelCount += trace.labels.count
            for label in trace.labels {
                guard let d = tipDistance(at: label, in: frames) else { s.labelsUnresolved += 1; continue }
                if label.event == .pinchStart { onset.append(d) } else { release.append(d) }
            }
        }
        s.cameraSources.sort(); s.imageSizes.sort()
        // The dropped results were produced by the detector too.
        s.resultRateHz = s.durationSeconds > 0 ? Double(max(s.frames - s.traces, 0) + s.droppedFrames) / s.durationSeconds : 0
        s.captureIntervalMs = distribution(intervals)
        s.arrivalDelayMs = distribution(delays)
        // The median over windows: one window with a glitching landmark does not set the band.
        s.jitterBands = zip(jitterBandEdges, bandValues).map { edge, values in
            TraceStatistics.Band(low: edge.0, high: edge.1, power: values.isEmpty ? nil : percentile(values.sorted(), 0.5))
        }
        let minutes = s.durationSeconds / 60
        if minutes > 0 {
            s.chiralityFlipsPerMinute = Double(s.chiralityFlips) / minutes
            s.handsLostPerMinute = Double(s.handsLost) / minutes
            s.impossiblePosesPerMinute = Double(s.impossiblePoses) / minutes
        }
        s.tipDistanceAtOnset = quartiles(onset)
        s.tipDistanceAtRelease = quartiles(release)
        return s
    }

    public static func compute(_ trace: HandTrace) -> TraceStatistics { compute([trace]) }

    /// Associates detections into tracks and counts dropouts, losses, flips and span jumps into `s`.
    private static func follow(_ frames: [TraceFrame], width: Float, gapFrames: Set<Int>, s: inout TraceStatistics, endTime: Double) -> [[Sighting]] {
        var tracks: [Track] = []
        for (fi, frame) in frames.enumerated() {
            // A recorder gap: what the detector saw across it is unknown, so no track is lost or dropped out because of it.
            if gapFrames.contains(fi) {
                for i in tracks.indices where !tracks[i].closed { tracks[i].gapped = true; tracks[i].graceFrom = frame.captureTime }
            }
            // Close tracks whose grace has run out (a hand lost while the trace goes on).
            for i in tracks.indices where !tracks[i].closed && frame.captureTime - max(tracks[i].last.time, tracks[i].graceFrom) > trackGraceSeconds {
                tracks[i].closed = true
                s.handsLost += 1
            }
            var pairs: [(d: Float, track: Int, hand: Int)] = []
            for (hi, hand) in frame.hands.enumerated() where hand.landmarks.count == 21 {
                for (ti, t) in tracks.enumerated() where !t.closed {
                    let d = simd_distance(hand.landmarks[0], t.last.landmarks[0])
                    if d < width * associationRadiusFraction { pairs.append((d, ti, hi)) }
                }
            }
            pairs.sort { ($0.d, $0.track, $0.hand) < ($1.d, $1.track, $1.hand) }
            var usedTrack = Set<Int>(), usedHand = Set<Int>()
            for p in pairs where !usedTrack.contains(p.track) && !usedHand.contains(p.hand) {
                usedTrack.insert(p.track); usedHand.insert(p.hand)
                let hand = frame.hands[p.hand]
                let previous = tracks[p.track].last
                let sighting = Sighting(frame: fi, time: frame.captureTime, landmarks: hand.landmarks, confidences: hand.confidences, chirality: hand.chirality)
                let gapped = tracks[p.track].gapped
                tracks[p.track].gapped = false
                let missed = gapped ? 0 : fi - previous.frame - 1
                if missed > 0 { s.dropoutRuns.append(missed) }
                if previous.chirality != .unknown && hand.chirality != .unknown && previous.chirality != hand.chirality { s.chiralityFlips += 1 }
                if missed == 0 && !gapped {
                    let a = HandGeometry.palmSpan(previous.landmarks), b = HandGeometry.palmSpan(hand.landmarks)
                    if a > 0, abs(b - a) / a > impossibleSpanChange { s.impossiblePoses += 1 }
                }
                tracks[p.track].last = sighting
                tracks[p.track].sightings.append(sighting)
            }
            for (hi, hand) in frame.hands.enumerated() where !usedHand.contains(hi) && hand.landmarks.count == 21 {
                let sighting = Sighting(frame: fi, time: frame.captureTime, landmarks: hand.landmarks, confidences: hand.confidences, chirality: hand.chirality)
                tracks.append(Track(last: sighting, sightings: [sighting]))
            }
        }
        for t in tracks where !t.closed && endTime - max(t.last.time, t.graceFrom) > trackGraceSeconds { s.handsLost += 1 }
        return tracks.map(\.sightings)
    }

    // MARK: jitter

    /// Landmark jitter power in bands over 0.5-10 Hz, from stationary spans only.
    ///
    /// Method: along one track, take runs of consecutive results (no missed result, every interval
    /// within 0.6-1.7 of the run's median interval, so the sampling is near-uniform), cut into
    /// non-overlapping windows of 64 results. A window is stationary if its palm centre (mean of
    /// the wrist and four knuckles), after removing a straight line, has a standard deviation under
    /// 5 px on both axes and its raw range is under 25 px (a held hand, not a moving one). For each of the 21 landmarks and both
    /// axes: remove the straight line, apply a Hann window, take the discrete Fourier transform,
    /// and form the one-sided power spectral density normalised by the window's energy (so the
    /// bins add up to the variance). Each band's power is the PSD summed over its bins times the
    /// bin width, in px^2; a window's value is its mean over landmarks and axes, and the statistic is the median
    /// over windows. A band above the sampling rate's Nyquist limit is nil. Pixels of an image `jitterReferenceWidth`
    /// wide (coordinates are scaled to it first, thresholds included), so traces from different image sizes compare;
    /// different lenses still differ in what a pixel is, which `FidelityReport` warns about. A landmark whose confidence was
    /// under `jitterMinConfidence` at any result of the window is left out of it.
    private static func jitter(of sightings: [Sighting], scale: Float, into s: inout TraceStatistics, bandValues: inout [[Double]]) {
        let n = jitterWindow
        guard sightings.count >= n else { return }
        // Split into runs of consecutive frames with near-uniform spacing.
        var runs: [[Sighting]] = []
        var current: [Sighting] = []
        for sg in sightings {
            if let last = current.last, sg.frame != last.frame + 1 { runs.append(current); current = [] }
            current.append(sg)
        }
        runs.append(current)
        for run in runs where run.count >= n {
            var start = 0
            while start + n <= run.count {
                let w = Array(run[start..<(start + n)])
                start += n
                let dts = zip(w, w.dropFirst()).map { $1.time - $0.time }.sorted()
                let median = dts[dts.count / 2]
                guard median > 0, dts.allSatisfy({ $0 >= 0.6 * median && $0 <= 1.7 * median }) else { continue }
                // Stationary?
                var palmX: [Double] = [], palmY: [Double] = []
                for sg in w {
                    var c = SIMD2<Float>.zero
                    for id in HandGeometry.palm { c += sg.landmarks[id] }
                    c /= Float(HandGeometry.palm.count)
                    palmX.append(Double(c.x * scale)); palmY.append(Double(c.y * scale))
                }
                guard detrendedSigma(palmX) < stationaryPalmSigmaPx, detrendedSigma(palmY) < stationaryPalmSigmaPx,
                      palmX.max()! - palmX.min()! < stationaryRangePx, palmY.max()! - palmY.min()! < stationaryRangePx else { continue }
                let fs = 1 / median
                var accum = [Double](repeating: 0, count: jitterBandEdges.count)
                var used = 0
                for lm in 0..<21 {
                    guard w.allSatisfy({ $0.confidences.count == 21 && $0.confidences[lm] >= jitterMinConfidence && $0.landmarks[lm].x.isFinite && $0.landmarks[lm].y.isFinite }) else { continue }
                    used += 1
                    for axis in 0..<2 {
                        let x = w.map { Double($0.landmarks[lm][axis] * scale) }
                        let p = bandPowers(x, sampleRate: fs)
                        for b in accum.indices { accum[b] += p[b] ?? .nan }
                    }
                }
                guard used >= jitterMinLandmarks else { continue }
                for b in accum.indices where accum[b].isFinite { bandValues[b].append(accum[b] / Double(2 * used)) }
                s.jitterSpans += 1
                s.jitterSeconds += Double(n) * median
            }
        }
    }

    static func detrendedSigma(_ x: [Double]) -> Double {
        let r = detrend(x)
        let mean = r.reduce(0, +) / Double(r.count)
        return (r.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(r.count)).squareRoot()
    }

    /// Least-squares straight line removed.
    static func detrend(_ x: [Double]) -> [Double] {
        let n = Double(x.count)
        let mt = (n - 1) / 2
        let mx = x.reduce(0, +) / n
        var num = 0.0, den = 0.0
        for (i, v) in x.enumerated() { num += (Double(i) - mt) * (v - mx); den += (Double(i) - mt) * (Double(i) - mt) }
        let slope = den > 0 ? num / den : 0
        return x.enumerated().map { $1 - (mx + slope * (Double($0) - mt)) }
    }

    /// Band variances (one per `jitterBandEdges`) of a signal sampled at `sampleRate`: detrended, Hann-windowed,
    /// one-sided PSD normalised by the window energy, summed over each band's bins times the bin width.
    /// nil for a band whose upper edge is above Nyquist. Exposed for the hand-computed tests.
    public static func bandPowers(_ signal: [Double], sampleRate fs: Double) -> [Double?] {
        let n = signal.count
        let x = detrend(signal)
        let w = (0..<n).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(n)) }
        let energy = w.reduce(0) { $0 + $1 * $1 }
        let xs = zip(x, w).map { $0 * $1 }
        let nyquist = fs / 2
        var out: [Double?] = jitterBandEdges.map { $0.1 > nyquist + 1e-9 ? nil : 0 }
        let df = fs / Double(n)
        let cosT = (0..<n).map { cos(2 * Double.pi * Double($0) / Double(n)) }
        let sinT = (0..<n).map { sin(2 * Double.pi * Double($0) / Double(n)) }
        for k in 1...(n / 2) {
            let f = Double(k) * df
            var re = 0.0, im = 0.0
            for (i, v) in xs.enumerated() {
                let j = k * i % n
                re += v * cosT[j]; im -= v * sinT[j]
            }
            var psd = (re * re + im * im) / (fs * energy)
            if k != n / 2 || n % 2 != 0 { psd *= 2 }
            for (b, edge) in jitterBandEdges.enumerated() where out[b] != nil {
                let last = b == jitterBandEdges.count - 1
                if f >= edge.0 && (f < edge.1 || (last && f <= edge.1 + 1e-9)) { out[b]! += psd * df }
            }
        }
        return out
    }

    // MARK: pinch labels

    /// Thumb-tip to index-tip distance over the palm's span, in the frame nearest a label in time
    /// (within `labelWindow`), for the hand whose chirality matches the label's side, or the only hand in view. A label with no side
    /// (every device label: the owner's press does not say which hand) with two hands in view is not guessed at: it gives no distance.
    static func tipDistance(at label: TraceLabel, in frames: [TraceFrame]) -> Double? {
        var best: (dt: Double, d: Double)?
        for f in frames {
            let dt = abs(f.captureTime - label.time)
            guard dt <= labelWindow, best == nil || dt < best!.dt else { continue }
            let want: RawHand.Chirality? = label.side == .left ? .left : label.side == .right ? .right : nil
            var candidates = f.hands.filter { $0.landmarks.count == 21 && (want == nil || $0.chirality == want!) }
            if candidates.isEmpty && f.hands.count == 1 { candidates = f.hands.filter { $0.landmarks.count == 21 } }
            guard candidates.count == 1, let hand = candidates.first else { continue }
            let span = HandGeometry.palmSpan(hand.landmarks)
            guard span > 0 else { continue }
            best = (dt, Double(simd_distance(hand.landmarks[HandGeometry.thumbTip], hand.landmarks[HandGeometry.indexTip]) / span))
        }
        return best?.d
    }

    // MARK: summaries

    public static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let pos = p * Double(sorted.count - 1)
        let lo = Int(pos.rounded(.down)), hi = min(lo + 1, sorted.count - 1)
        return sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - Double(lo))
    }

    static func distribution(_ values: [Double]) -> TraceStatistics.Distribution {
        guard !values.isEmpty else { return .init() }
        let s = values.sorted()
        return .init(count: s.count, mean: s.reduce(0, +) / Double(s.count), median: percentile(s, 0.5), p95: percentile(s, 0.95))
    }

    static func quartiles(_ values: [Double]) -> TraceStatistics.Quartiles {
        guard !values.isEmpty else { return .init() }
        let s = values.sorted()
        return .init(count: s.count, median: percentile(s, 0.5), q1: percentile(s, 0.25), q3: percentile(s, 0.75))
    }

    // MARK: printing

    public static func report(_ s: TraceStatistics, title: String) -> String {
        func f(_ v: Double, _ d: Int = 2) -> String { String(format: "%.\(d)f", v) }
        var lines = ["\(title): \(s.traces) trace(s), \(s.frames) results over \(f(s.durationSeconds, 1)) s; camera \(s.cameraSources.joined(separator: ", ")) \(s.imageSizes.joined(separator: ", "))"]
        lines.append("  result rate \(f(s.resultRateHz, 1)) Hz; capture interval \(f(s.captureIntervalMs.median, 1)) ms median, \(f(s.captureIntervalMs.p95, 1)) p95; arrival delay \(f(s.arrivalDelayMs.median, 1)) ms median, \(f(s.arrivalDelayMs.p95, 1)) p95")
        let bands = s.jitterBands.map { b in "\(f(b.low, 1))-\(f(b.high, 0)) Hz: " + (b.power.map { f($0, 4) } ?? "-") }.joined(separator: "  ")
        lines.append("  jitter (px^2 per landmark axis; \(s.jitterSpans) stationary spans, \(f(s.jitterSeconds, 0)) s): \(bands)")
        lines.append("  dropouts \(s.dropoutRuns.count) runs, mean \(f(s.dropoutMeanRun)) results, \(f(s.dropoutFractionAtLeast3 * 100, 0))% at least 3, histogram (1,2,3-4,5-8,9+) \(s.dropoutHistogram)")
        lines.append("  chirality flips \(f(s.chiralityFlipsPerMinute, 1))/min, hands lost \(f(s.handsLostPerMinute, 1))/min, impossible-pose proxy \(f(s.impossiblePosesPerMinute, 1))/min")
        lines.append("  labels: \(s.labelCount) events, \(s.labelCount - s.labelsUnresolved) gave a tip distance\(s.labelsUnresolved > 0 ? " (\(s.labelsUnresolved) did not: no result near it, or two hands in view and no side)" : "")")
        if s.tipDistanceAtOnset.count > 0 {
            lines.append("  tip distance / palm span at pinch onset: median \(f(s.tipDistanceAtOnset.median)) IQR \(f(s.tipDistanceAtOnset.q1))-\(f(s.tipDistanceAtOnset.q3)) (n \(s.tipDistanceAtOnset.count)); at release: median \(f(s.tipDistanceAtRelease.median)) IQR \(f(s.tipDistanceAtRelease.q1))-\(f(s.tipDistanceAtRelease.q3)) (n \(s.tipDistanceAtRelease.count))")
        }
        if s.damagedLines > 0 { lines.append("  \(s.damagedLines) damaged line(s) in the files (a gap each)") }
        if s.droppedFrames > 0 { lines.append("  recorder dropped \(s.droppedFrames) result(s) (a queue-full gap each, left out of the dropout, loss and interval numbers)") }
        lines.append("  thermal seconds: " + s.thermalSeconds.sorted { $0.key < $1.key }.map { "\($0.key) \(f($0.value, 1))" }.joined(separator: ", "))
        return lines.joined(separator: "\n")
    }
}
