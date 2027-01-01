import Foundation
import simd

// The hands slice of `afterglow-trace/1` (docs/plans/simulation-loop.md 4.3, hand-tracking.md item 7).
// JSONL: one header line, then one line per detector result (`frame`) or owner pinch label
// (`label`). Landmarks only: NO PIXELS, ever. The same file is what the sim exports and what the
// device recorder writes, so a recorded session replays through exactly the code a sim run does.
//
// Every number is fixed-point (a stated number of decimals, trailing zeros dropped), so a file is
// small and byte-stable, and a trace read back is bit-equal to the model that wrote it. The model
// types below hold only values that survive that round trip (`TraceFrame.capture` quantizes).

/// Fixed-point helpers: the single definition of what a stored number is.
public enum TraceFixed {
    static let powers: [Double] = [1, 10, 100, 1_000, 10_000, 100_000, 1_000_000]

    /// `v` as an integer count of 10^-decimals, rounded half away from zero; nil for NaN or infinity.
    public static func scaled(_ v: Float, _ decimals: Int) -> Int64? {
        guard v.isFinite else { return nil }
        let x = (Double(v) * powers[decimals]).rounded()
        guard abs(x) < 9e15 else { return nil }
        return Int64(x)
    }

    /// What `v` becomes when stored; NaN and infinity stay as they are (they are stored as null).
    public static func quantize(_ v: Float, _ decimals: Int) -> Float {
        guard let n = scaled(v, decimals) else { return v }
        return Float(Double(n) / powers[decimals])
    }

    public static func quantize(_ v: SIMD2<Float>, _ decimals: Int) -> SIMD2<Float> {
        SIMD2(quantize(v.x, decimals), quantize(v.y, decimals))
    }

    public static func quantize(_ v: SIMD3<Float>, _ decimals: Int) -> SIMD3<Float> {
        SIMD3(quantize(v.x, decimals), quantize(v.y, decimals), quantize(v.z, decimals))
    }

    /// What a stored decimal number means once read back: the parsed value snapped to the nearest stored step, so a parser that is one
    /// ulp off (whatever the OS or Foundation version) still gives the exact Float `quantize` gives.
    public static func snap(_ parsed: Double, _ decimals: Int) -> Float {
        guard parsed.isFinite else { return Float(parsed) }
        let x = (parsed * powers[decimals]).rounded()
        guard abs(x) < 9e15 else { return Float(parsed) }
        return Float((x + 0) / powers[decimals])   // + 0: a rounded -0 is 0, as `quantize` has it
    }

    /// Decimal text of n / 10^decimals with trailing zeros dropped ("5000.016667", "-0.5", "12").
    public static func text(_ n: Int64, _ decimals: Int) -> String {
        if decimals == 0 { return String(n) }
        let p = Int64(powers[decimals])
        let a = n.magnitude
        let ip = a / UInt64(p), fp = a % UInt64(p)
        let sign = n < 0 ? "-" : ""
        if fp == 0 { return "\(sign)\(ip)" }
        var frac = String(fp)
        frac = String(repeating: "0", count: decimals - frac.count) + frac
        while frac.hasSuffix("0") { frac.removeLast() }
        return "\(sign)\(ip).\(frac)"
    }

    public static func text(_ v: Float, _ decimals: Int) -> String {
        guard let n = scaled(v, decimals) else { return "null" }
        return text(n, decimals)
    }

    /// Microseconds of a time in seconds.
    public static func micros(_ seconds: Double) -> Int64 { Int64((seconds * 1_000_000).rounded()) }
}

public struct TraceHeader: Equatable, Sendable {
    public static let formatTag = "afterglow-trace/1"
    public static let majorVersion = 1

    /// "afterglow-trace/1" (major, optionally ".minor"). A reader refuses another major.
    public var format = TraceHeader.formatTag
    public var device: String
    /// Camera model (only "pinhole" so far) and which lens: "wide" or "ultrawide".
    public var cameraModel = "pinhole"
    public var cameraSource: String
    public var width: Int
    public var height: Int
    /// Intrinsics in pixels (2 decimals); constant over the session.
    public var focalLength: SIMD2<Float>
    public var principalPoint: SIMD2<Float>
    /// The detector's nominal result rate.
    public var detectorHz: Double
    public var appCommit: String
    public var appBuild: String
    /// The solver tunable a replay applies.
    public var pinchStartResults: Int
    /// The detector-result filter the live app used (informational: it is applied before a result reaches the solver, so a replay, which
    /// starts from the recorded results, does not use it; `ReplayDriver.warnings` says when this build's value differs).
    public var minHandConfidence: Float
    /// Whether the solver started this trace from nothing (a new `HandSolver`, as a replay does). The first part of a recording is;
    /// a later part continues the solver the earlier part ended with, so it replays exactly only after the parts before it
    /// (see `ReplayDriver.replay(_:solver:)`).
    public var solverFresh: Bool
    /// The sim's seed; nil on a device recording.
    public var seed: UInt64?
    public var synthetic: Bool
    /// The sim scenario's name, when synthetic.
    public var scenario: String?

    public init(device: String, cameraSource: String, width: Int, height: Int, focalLength: SIMD2<Float>, principalPoint: SIMD2<Float>,
                detectorHz: Double, appCommit: String = "", appBuild: String = "", pinchStartResults: Int = 3,
                minHandConfidence: Float = HandSolver.minHandConfidence, solverFresh: Bool = true, seed: UInt64? = nil, synthetic: Bool = false,
                scenario: String? = nil) {
        self.device = device
        self.cameraSource = cameraSource
        self.width = width
        self.height = height
        self.focalLength = focalLength
        self.principalPoint = principalPoint
        self.detectorHz = detectorHz
        self.appCommit = appCommit
        self.appBuild = appBuild
        self.pinchStartResults = pinchStartResults
        self.minHandConfidence = minHandConfidence
        self.solverFresh = solverFresh
        self.seed = seed
        self.synthetic = synthetic
        self.scenario = scenario
    }
}

/// The scene depth the solver read for one hand: it asks only these five questions, at points derived from the hand's own landmarks
/// (see `TraceDepthQueries`), and the recorder stores the answers the solver was actually given (a `RecordingDepthGrid` logs them), so
/// these five numbers replay its depth use exactly. Metres, 3 decimals; nil where the map had no reading or the solver did not
/// ask (a hand it dropped). The two joints are only kept when a tip had no reading (the solver reads them only then).
public struct TraceHandDepth: Equatable, Sendable {
    /// Median of the 5x5 window at the palm's centre (the palm-size teaching and placing). The solver puts a wrist Vision got wrong
    /// back before it takes the centre, so this was read at a point the stored landmarks do not give exactly: `TraceDepthGrid` answers
    /// it by the nearest recorded hand.
    public var palmMedian: Float?
    /// Nearest of the 3x3 window at the thumb tip, index tip, thumb IP joint (3) and index DIP joint (7).
    public var thumbTip: Float?
    public var indexTip: Float?
    public var thumbJoint: Float?
    public var indexJoint: Float?
    public init(palmMedian: Float? = nil, thumbTip: Float? = nil, indexTip: Float? = nil, thumbJoint: Float? = nil, indexJoint: Float? = nil) {
        self.palmMedian = palmMedian
        self.thumbTip = thumbTip
        self.indexTip = indexTip
        self.thumbJoint = thumbJoint
        self.indexJoint = indexJoint
    }
    var values: [Float?] { [palmMedian, thumbTip, indexTip, thumbJoint, indexJoint] }
}

public struct TraceHand: Equatable, Sendable {
    public var chirality: RawHand.Chirality
    /// Whole-hand confidence, and each landmark's (21), both in 1/100.
    public var confidence: Float
    public var landmarks: [SIMD2<Float>]   // 21, image pixels, 1 decimal
    public var confidences: [Float]        // 21
    public init(chirality: RawHand.Chirality, confidence: Float, landmarks: [SIMD2<Float>], confidences: [Float]) {
        self.chirality = chirality
        self.confidence = confidence
        self.landmarks = landmarks
        self.confidences = confidences
    }
    public var rawHand: RawHand { RawHand(landmarks: landmarks, confidences: confidences, confidence: confidence, chirality: chirality) }
}

/// The solver's output for one hand, as recorded (what a replay is checked against).
public struct TraceFused: Equatable, Sendable {
    public var slot: Int
    public var joints: [SIMD3<Float>]   // 21, world metres, 4 decimals
    public var pinched: Bool
    public var pinchPoint: SIMD3<Float>
    public var handedness: Float        // 3 decimals
    public var confidence: Float        // 1/100
    public var distance: Float          // 4 decimals
    public init(slot: Int, joints: [SIMD3<Float>], pinched: Bool, pinchPoint: SIMD3<Float>, handedness: Float, confidence: Float, distance: Float) {
        self.slot = slot; self.joints = joints; self.pinched = pinched; self.pinchPoint = pinchPoint
        self.handedness = handedness; self.confidence = confidence; self.distance = distance
    }
    /// The solver's state, quantized to what is stored.
    public init(slot: Int, state: TrackedHandState) {
        self.init(slot: slot, joints: state.joints.map { TraceFixed.quantize($0, 4) }, pinched: state.pinched,
                  pinchPoint: TraceFixed.quantize(state.pinchPoint, 4), handedness: TraceFixed.quantize(state.handedness, 3),
                  confidence: TraceFixed.quantize(state.confidence, 2), distance: TraceFixed.quantize(state.distance, 4))
    }
}

/// Simulator ground truth (never present in a device recording).
public struct TraceTruth: Equatable, Sendable {
    public var id: Int
    public var isRight: Bool
    public var inView: Bool
    public var pinched: Bool
    public var depth: Float
    public var joints: [SIMD3<Float>]   // 21, world metres, 4 decimals
    public init(id: Int, isRight: Bool, inView: Bool, pinched: Bool, depth: Float, joints: [SIMD3<Float>]) {
        self.id = id; self.isRight = isRight; self.inView = inView; self.pinched = pinched
        self.depth = TraceFixed.quantize(depth, 4); self.joints = joints.map { TraceFixed.quantize($0, 4) }
    }
}

public struct TraceFrame: Equatable, Sendable {
    /// When the image was captured, and when its result reached the solver, microseconds on the
    /// device's (or sim's) clock. A replay runs on these and nothing else.
    public var captureMicros: Int64
    public var arrivalMicros: Int64
    /// The time the hands had last been drawn for when the result arrived (`HandSolver.ingest`'s `shownAt`): the display time of the
    /// newest frame, a little after the arrival. nil: the arrival itself (the sim, and files from before this was kept).
    public var shownMicros: Int64?
    /// ARKit's camera axes at capture (x right, y up, -z forward), column-major, 4 decimals.
    public var cameraToWorld: [Float]
    /// ARKit's tracking state ("normal", "limited", "notAvailable") and the thermal state
    /// ("nominal", "fair", "serious", "critical"): free text, so a new OS value reads fine.
    public var trackingState: String
    public var thermalState: String
    /// nil: no depth map this frame. Otherwise its log summary, and the samples per hand (aligned
    /// with `hands`; nil where the hand had none).
    public var depthSummary: String?
    public var hands: [TraceHand]
    public var handDepth: [TraceHandDepth?]
    /// The solver's output at `arrivalMicros`, after this result: optional.
    public var fused: [TraceFused]?
    /// Sim only.
    public var truth: [TraceTruth]?

    public init(captureMicros: Int64, arrivalMicros: Int64, cameraToWorld: [Float], trackingState: String = "normal", thermalState: String = "nominal",
                depthSummary: String? = nil, hands: [TraceHand], handDepth: [TraceHandDepth?] = [], fused: [TraceFused]? = nil, truth: [TraceTruth]? = nil,
                shownMicros: Int64? = nil) {
        self.captureMicros = captureMicros
        self.arrivalMicros = arrivalMicros
        self.shownMicros = shownMicros == arrivalMicros ? nil : shownMicros
        self.cameraToWorld = cameraToWorld
        self.trackingState = trackingState
        self.thermalState = thermalState
        self.depthSummary = depthSummary
        self.hands = hands
        self.handDepth = depthSummary == nil ? [] : (handDepth.count == hands.count ? handDepth : [TraceHandDepth?](repeating: nil, count: hands.count))
        self.fused = fused
        self.truth = truth
    }

    public var captureTime: Double { Double(captureMicros) / 1_000_000 }
    public var arrivalTime: Double { Double(arrivalMicros) / 1_000_000 }
    public var shownTime: Double { Double(shownMicros ?? arrivalMicros) / 1_000_000 }

    /// Builds the frame the recorder stores from what the detector gave the solver: landmarks to
    /// 0.1 px, confidences to 1/100, the pose to 0.1 mm, and the scene depth read at exactly the
    /// points the solver reads it (from the stored, quantized landmarks). The recorder (device) and
    /// the sim exporter both call this, so they cannot disagree.
    ///
    /// When `frame.depth` is a `RecordingDepthGrid` the solver was given, the depth stored is what it asked and was answered (nothing is
    /// read again); any other grid is read here at the points the format predicts, which is right except where the solver moves a
    /// landmark before it asks (a wrist put back).
    public static func capture(_ seen: [RawHand], frame: FrameContext, arrivalTime: Double, trackingState: String = "normal",
                               thermalState: String = "nominal") -> TraceFrame {
        let hands = seen.map { raw in
            TraceHand(chirality: raw.chirality, confidence: TraceFixed.quantize(raw.confidence, 2),
                      landmarks: raw.landmarks.map { TraceFixed.quantize($0, 1) },
                      confidences: raw.confidences.map { TraceFixed.quantize($0, 2) })
        }
        let c = frame.cameraToWorld
        let pose = [c.columns.0, c.columns.1, c.columns.2, c.columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] }.map { TraceFixed.quantize($0, 4) }
        var depth: [TraceHandDepth?] = []
        var summary: String?
        if let grid = frame.depth {
            summary = grid.summary
            if let log = grid as? RecordingDepthGrid {
                depth = log.samples(for: hands.map(\.landmarks), width: frame.width, height: frame.height)
            } else {
                depth = hands.map { TraceDepthQueries.sample(landmarks: $0.landmarks, width: frame.width, height: frame.height, grid: grid) }
            }
        }
        return TraceFrame(captureMicros: TraceFixed.micros(frame.timestamp), arrivalMicros: TraceFixed.micros(arrivalTime), cameraToWorld: pose,
                          trackingState: trackingState, thermalState: thermalState, depthSummary: summary, hands: hands, handDepth: depth)
    }
}

/// The owner's pinch label: a volume-button press at a pinch start or end, for one hand.
public struct TraceLabel: Equatable, Sendable {
    public enum Event: String, Sendable { case pinchStart, pinchEnd }
    public enum Side: String, Sendable { case left, right, unknown }
    public var micros: Int64
    public var event: Event
    public var side: Side
    public init(micros: Int64, event: Event, side: Side) { self.micros = micros; self.event = event; self.side = side }
    public var time: Double { Double(micros) / 1_000_000 }
}

public enum TraceEntry: Equatable, Sendable {
    case frame(TraceFrame)
    case label(TraceLabel)
    /// The recorder dropped `count` results just before capture time `micros` (its queue was full): a gap in the results, which the
    /// solver saw and the file did not. A replay cannot be compared past it, and the statistics do not read it as a detector dropout.
    case drops(count: Int, micros: Int64)
    /// A line of a known type that could not be read (damaged), at this 1-based line number: the same kind of gap.
    case damaged(line: Int)
}

public struct HandTrace: Equatable, Sendable {
    public var header: TraceHeader
    public var entries: [TraceEntry]
    /// Results the device recorder could not keep (its bounded queue was full), from the file's `drops` lines.
    public var droppedFrames = 0
    public init(header: TraceHeader, entries: [TraceEntry] = []) { self.header = header; self.entries = entries }
    public var frames: [TraceFrame] { entries.compactMap { if case .frame(let f) = $0 { return f } else { return nil } } }
    /// Line numbers (1-based) of lines that could not be read.
    public var damagedLines: [Int] { entries.compactMap { if case .damaged(let n) = $0 { return n } else { return nil } } }
    public var labels: [TraceLabel] { entries.compactMap { if case .label(let l) = $0 { return l } else { return nil } } }
}

/// Where the solver reads the depth map: always at a point derived from a hand's landmarks. One
/// definition, so the recorder, the replay and the solver agree (a test spies on the solver to
/// prove the list is complete).
public enum TraceDepthQueries {
    /// The points as a fraction of the image: palm centre, thumb tip, index tip, joint 3, joint 7.
    public static func points(landmarks: [SIMD2<Float>], width: Int, height: Int) -> [SIMD2<Float>] {
        var centre = SIMD2<Float>.zero
        for id in HandGeometry.palm { centre += landmarks[id] }
        centre /= Float(HandGeometry.palm.count)
        func uv(_ p: SIMD2<Float>) -> SIMD2<Float> { SIMD2(p.x / Float(width), p.y / Float(height)) }
        return [uv(centre), uv(landmarks[HandGeometry.thumbTip]), uv(landmarks[HandGeometry.indexTip]), uv(landmarks[3]), uv(landmarks[7])]
    }

    public static func sample(landmarks: [SIMD2<Float>], width: Int, height: Int, grid: DepthGrid) -> TraceHandDepth {
        let p = points(landmarks: landmarks, width: width, height: height)
        func q(_ v: Float?) -> Float? { v.map { TraceFixed.quantize($0, 3) } }
        let thumb = q(grid.nearestDepth(at: p[1])), index = q(grid.nearestDepth(at: p[2]))
        // The solver reads the two joints only when a tip has no reading (see `HandSolver`), so with both
        // tips read they are not kept.
        let both = thumb != nil && index != nil
        return TraceHandDepth(palmMedian: q(grid.medianDepth(at: p[0])), thumbTip: thumb, indexTip: index,
                              thumbJoint: both ? nil : q(grid.nearestDepth(at: p[3])), indexJoint: both ? nil : q(grid.nearestDepth(at: p[4])))
    }
}

/// Wraps the scene depth the solver is given while a recording runs: answers to the millimetre (as the file stores it) and remembers
/// every question and its answer, in order, so the recorder stores what the solver was told instead of guessing where it would ask. One
/// frame's solver call at a time (the caller's lock); not thread-safe.
public final class RecordingDepthGrid: DepthGrid {
    public struct Answer { public var uv: SIMD2<Float>; public var value: Float? }
    private let base: DepthGrid
    public private(set) var medians: [Answer] = []
    public private(set) var nearests: [Answer] = []
    public init(base: DepthGrid) { self.base = base }
    public var summary: String { base.summary }

    public func nearestDepth(at uv: SIMD2<Float>) -> Float? {
        let v = base.nearestDepth(at: uv).map { TraceFixed.quantize($0, 3) }
        nearests.append(Answer(uv: uv, value: v))
        return v
    }
    public func medianDepth(at uv: SIMD2<Float>) -> Float? {
        let v = base.medianDepth(at: uv).map { TraceFixed.quantize($0, 3) }
        medians.append(Answer(uv: uv, value: v))
        return v
    }

    /// The five samples of each hand (landmarks as stored), from what the solver asked. A tip or joint is found by its exact point (the
    /// solver does not move those); the palm's median by the asked centre nearest the hand's own palm centre, each asked centre used once
    /// (the solver's wrist correction moves the centre a little). Nil where the solver did not ask.
    func samples(for landmarks: [[SIMD2<Float>]], width: Int, height: Int) -> [TraceHandDepth?] {
        var claimed = Set<Int>()
        return landmarks.map { lm in
            let p = TraceDepthQueries.points(landmarks: lm, width: width, height: height)
            func nearest(_ uv: SIMD2<Float>) -> Float?? { nearests.first { $0.uv == uv }?.value }
            var palm: Float?
            var best: (Int, Float)?
            for (i, a) in medians.enumerated() where !claimed.contains(i) {
                let d = simd_distance(a.uv, p[0])
                if d <= TraceDepthGrid.palmMatchRadius && (best == nil || d < best!.1) { best = (i, d) }
            }
            if let best { claimed.insert(best.0); palm = medians[best.0].value }
            let thumb = nearest(p[1]) ?? nil, index = nearest(p[2]) ?? nil
            return TraceHandDepth(palmMedian: palm, thumbTip: thumb, indexTip: index, thumbJoint: nearest(p[3]) ?? nil, indexJoint: nearest(p[4]) ?? nil)
        }
    }
}

/// A depth map rebuilt from a trace frame's samples: answers the solver's questions at the recorded
/// points, and nil anywhere else. A tip or joint is answered at its exact point. The palm's median is
/// answered at the exact point where the hand's own landmarks give it, else (the solver put a wrist
/// back first, which moves the centre) by the recorded hand whose palm centre is nearest.
struct TraceDepthGrid: DepthGrid {
    /// uv distance (a share of the image) within which a palm question belongs to a recorded hand.
    static let palmMatchRadius: Float = 0.3
    var summary: String
    var median: [(uv: SIMD2<Float>, value: Float?)] = []
    var nearest: [(uv: SIMD2<Float>, value: Float?)] = []

    init(frame: TraceFrame, header: TraceHeader) {
        summary = frame.depthSummary ?? ""
        for (hand, depth) in zip(frame.hands, frame.handDepth) {
            let p = TraceDepthQueries.points(landmarks: hand.landmarks, width: header.width, height: header.height)
            let d = depth ?? TraceHandDepth()
            median.append((p[0], d.palmMedian))
            nearest.append((p[1], d.thumbTip)); nearest.append((p[2], d.indexTip))
            nearest.append((p[3], d.thumbJoint)); nearest.append((p[4], d.indexJoint))
        }
    }
    func nearestDepth(at uv: SIMD2<Float>) -> Float? { nearest.first { $0.uv == uv }?.value ?? nil }
    func medianDepth(at uv: SIMD2<Float>) -> Float? {
        if let exact = median.first(where: { $0.uv == uv }) { return exact.value }
        var best: (Float?, Float)?
        for m in median {
            let d = simd_distance(m.uv, uv)
            if d <= Self.palmMatchRadius && (best == nil || d < best!.1) { best = (m.value, d) }
        }
        return best?.0 ?? nil
    }
}
