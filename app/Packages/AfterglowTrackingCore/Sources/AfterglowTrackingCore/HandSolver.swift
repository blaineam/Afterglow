import Foundation
import simd

/// A hand as the detector found it, in image pixels (x right, y down) in MediaPipe's joint order.
public struct RawHand: Sendable {
    public enum Chirality: Sendable { case left, right, unknown }
    public var landmarks: [SIMD2<Float>]
    public var confidences: [Float]
    public var confidence: Float
    public var chirality: Chirality
    public init(landmarks: [SIMD2<Float>], confidences: [Float], confidence: Float, chirality: Chirality) {
        self.landmarks = landmarks
        self.confidences = confidences
        self.confidence = confidence
        self.chirality = chirality
    }
}

/// A scene depth map the solver can read, however the platform provides it.
public protocol DepthGrid {
    /// The nearest confident depth in a 3x3 window at a fraction of the way across and down the image.
    func nearestDepth(at uv: SIMD2<Float>) -> Float?
    /// The median depth of a 5x5 window of samples with at least medium confidence.
    func medianDepth(at uv: SIMD2<Float>) -> Float?
    /// For the log: its size and whether it has a confidence map.
    var summary: String { get }
}

/// What the solver needs to know about the camera frame a detection came from.
public struct FrameContext {
    public var timestamp: Double
    public var width: Int
    public var height: Int
    public var focalLength: SIMD2<Float>
    public var principalPoint: SIMD2<Float>
    /// ARKit's camera axes (x right, y up, -z forward) at the image's time.
    public var cameraToWorld: simd_float4x4
    public var depth: DepthGrid?
    public init(timestamp: Double, width: Int, height: Int, focalLength: SIMD2<Float>, principalPoint: SIMD2<Float>,
                cameraToWorld: simd_float4x4, depth: DepthGrid? = nil) {
        self.timestamp = timestamp
        self.width = width
        self.height = height
        self.focalLength = focalLength
        self.principalPoint = principalPoint
        self.cameraToWorld = cameraToWorld
        self.depth = depth
    }
}

extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { SIMD3(x, y, z) }
}

/// Turns the hands a detector found in each camera image into tracked hands: matches them to
/// slots, puts back a wrist Vision put on the wrong side, drops poses no hand can take, places a
/// flat hand at the learned palm size (taught by scene depth where there is any), filters the
/// joints with One Euro filters, draws them on between results without a step at each one, holds a missed hand for a grace period, and runs the pinch
/// detector. Extracted unchanged from `HandTracker.process` (2026-12-16) so it runs without
/// Vision, ARKit or a clock: time is the frame's timestamp. Not thread-safe; the caller locks.
public final class HandSolver {
    // The Unity app's constants.
    public static let minHandConfidence: Float = 0.3
    private static let graceSeconds = 0.6   // the Unity app's 0.3 showed a hand vanish while its tips crossed
    /// A hand Vision stops reporting while the other hand is right beside it is hidden behind
    /// (or clasped with) that hand, not gone: Vision gives one observation for two hands together
    /// (owner, 2026-11-06; the Unity app notes the same). It is kept this long, where it was.
    private static let overlapHoldSeconds = 2.0
    private static let overlapDistance: Float = 0.15
    /// Slot matching: a hand Vision calls the opposite side to a slot's settled handedness costs this share of the image's width.
    private static let sideMismatchPixels: Float = 0.03
    private static let handednessBlend: Float = 0.1   // slower than the Unity app's 0.2: Vision's chirality flips more often than its landmarker's did
    private static let typicalPalmSize: Float = 0.055
    /// The index-to-little-finger knuckle line of the hand the palm size describes: 1.075 palm spans, as the sim's and MediaPipe's flat hands have it.
    private static let typicalKnuckleWidth: Float = 0.055 * 1.075
    private static let minPalmSize: Float = 0.04
    private static let maxPalmSize: Float = 0.075
    private static let palmSizeRate: Float = 0.005   // slower than the Unity app's 0.02: a flat shape's span moves with the hand's tilt, and the size ran to its limits either way
    private static let minCalibrationDepth: Float = 0.25
    private static let maxCalibrationDepth: Float = 0.7
    private static let skinToJoints: Float = 0.01
    private static let maxReach: Float = 0.8
    private static let minHandDistance: Float = 0.05
    private static let predictionGain: Float = 0.8
    private static let maxPredictionSeconds = 0.15
    private static let maxSpeedGapSeconds = 0.2
    /// The share of each result's speed that is taken, across the line of sight and along it: a landmark is good to a pixel or two
    /// (half a millimetre at arm's length) and a depth to several millimetres, so the speed towards the camera is mostly noise.
    private static let speedBlendAcross: Float = 0.9
    private static let speedBlendAlong: Float = 0.2
    /// Under about this speed (metres a second) a hand is drawn more and more as if it stood still: a tremor is not a move to carry on.
    private static let stillSpeed: Float = 0.04
    /// How quickly the drawn hand takes up a new result's correction (the time constant, seconds): half of it in 20 ms, nearly all within 60.
    private static let easeSeconds: Float = 0.012
    /// Metres per axis a joint's smoothed value must move past the shown one before the shown one follows.
    private static let outputDeadband: Float = 0.0004
    private static let edgeMargin: Float = 0.04   // of the image's width, where a pinch may not start
    private static let sureTipConfidence: Float = 0.4   // a fingertip Vision was less sure of was hidden, and guessed
    private static let seenTipConfidence: Float = 0.15  // below this a tip was not seen at all, so no pinch starts on it
    private static let hiddenTipConfidence: Float = 0.05  // a tip hidden behind the other, which is sure: still a pinch
    /// A palm reading smaller than this share of the hand's own flat-on size, at the measured
    /// depth, is edge-on: the fingers are in line with the camera, which sees only the thumb and
    /// guesses the index tip beside it, which read as a pinch (owner, 2026-11-06). No pinch starts.
    private static let edgeOnOpenness: Float = 0.4
    /// Results in a row a pinch needs to start; three in a WebXR session, where a page acts on
    /// every select (owner, 2026-11-07: pinches triggered too readily there).
    public var pinchStartResults = 3
    /// Knuckle-to-tip over the bones' length, in the image, above which the index finger is straight.
    private static let maxStraightCurl: Float = 0.9

    private final class Slot {
        var state: TrackedHandState?
        var imageTime: Double = 0
        var lastSeen: Double = 0
        var velocity = SIMD3<Float>.zero
        /// The palm's place, and each joint's place from the palm. Apart, because they move apart: the whole hand sweeps at a metre a
        /// second while its fingers keep their shape, so the sweep can be followed closely and the shape still held steady. One filter
        /// a joint in the world had to choose, and a moving hand's fingers let all their noise through.
        var palmFilter = OneEuroFilter(minCutoff: 1.2, beta: 40)
        var shapeFilters = (0..<HandGeometry.jointCount).map { _ in OneEuroFilter(minCutoff: 0.8, beta: 8) }
        /// The palm as the last result placed it, before smoothing, for its speed.
        var placedPalm = SIMD3<Float>.zero
        /// What is left of the step from what was drawn before the last result, per joint, as of `easeFrom` (empty: none).
        var ease: [SIMD3<Float>] = []
        var easeFrom: Double = 0
        var depthFilter = OneEuroFilter(minCutoff: 1, beta: 4)
        var pinch = PinchDetector()
        var handedness: Float = 0.5
        var acquiring = true
        /// The largest palm size seen for this hand at a measured depth, metres, decaying slowly so
        /// a one-off doesn't fix it for good.
        var palmSizeSeen: Float = 0
        /// When the hand was lost (its grace ran out), so a hand found soon after can be the same
        /// one back in view, with its pinch and handedness kept.
        var lostAt: Double = -.infinity
        /// The wrist relative to the knuckles' centre, kept from results where the wrist was seen,
        /// for results where it is at the image's edge and guessed.
        var wristOffset: SIMD3<Float>?
        /// The wrist in the knuckles' frame in the image, from the last result where it was believable.
        var wristInKnuckles: SIMD2<Float>?
        /// Set when the hand has just come back into view: the pinch is re-judged from the tips.
        var resumed = false
        /// The finger bones' lengths relative to the palm span, averaged over results, and how
        /// many results in a row have been rejected as impossible.
        var boneLengths: [Float] = []
        var boneResults = 0
        var lastSpan: Float = 0
        /// The widest the knuckle line has been against the wrist-to-knuckle length, for how far the palm is turned without a depth.
        var aspectSeen: Float = 0
        var rejectedRun = 0

        func resetFilters() {
            palmFilter.reset()
            for j in shapeFilters.indices { shapeFilters[j].reset() }
            depthFilter.reset()
        }
    }

    /// Results that cannot be the same hand a few images later are dropped as a miss, and the
    /// hand keeps its last pose (owner, 2026-11-06: a hand drawn jumping to a pose no hand can
    /// take): the palm's span in the image changing by more than this share, a finger bone's
    /// length against its average by more than this share, for more than this many bones, or a
    /// joint moving more than this far in a tenth of a second. After this many rejections in a
    /// row the result is taken, since the hand really has changed.
    private static let maxSpanChange: Float = 0.4
    private static let maxBoneChange: Float = 0.6
    private static let maxBonesOff = 4
    private static let maxJointJump: Float = 0.25
    private static let maxRejectedRun = 3
    private static let fingerBones = Array(HandGeometry.bones.prefix(20))

    /// A hand found within this long of one being lost is that hand back in view: a pinch held out
    /// of the camera's view and brought back stays the same pinch (owner, 2026-11-06).
    private static let returnSeconds = 5.0

    /// Where log lines go ("[Hands]", "[Pinch]").
    private let logger: (String) -> Void
    private var palmSize = HandSolver.typicalPalmSize
    private var slots = [Slot(), Slot()]
    // For the five-second log.
    private var images = 0
    private var visionMs: Double = 0
    private var handsSeen = 0
    private var confidenceMin: Float = 1, confidenceMax: Float = 0
    private var distanceMin: Float = 100, distanceMax: Float = 0
    private var depthSamples = 0
    private var wristsPutBack = 0
    private var depthTaught = 0
    private var pinches = 0
    private var swaps = 0
    private var sideOrderings = 0
    private var edgeOn = 0
    private var rejected = 0
    private var lastBlockedLog: Double = 0
    private var loggedDepth = false
    private var lastLog: Double = 0

    public init(log: @escaping (String) -> Void = { _ in }) {
        logger = log
    }

    /// Back to a solver that has seen nothing: no hands, the typical palm size, no learned state. `pinchStartResults` stays. A recording
    /// starts from this, so its file replays from a new solver exactly (everything the solver carries between results is cleared here).
    public func reset() {
        palmSize = Self.typicalPalmSize
        slots = [Slot(), Slot()]
        images = 0; visionMs = 0; handsSeen = 0
        confidenceMin = 1; confidenceMax = 0; distanceMin = 100; distanceMax = 0
        depthSamples = 0; wristsPutBack = 0; depthTaught = 0; pinches = 0; swaps = 0; sideOrderings = 0; edgeOn = 0; rejected = 0
        lastBlockedLog = 0; loggedDepth = false; lastLog = 0
    }

    /// The hands as of `time`: the latest results moved on by their speed.
    public func hands(at time: Double) -> [TrackedHandState] {
        handsWithSlots(at: time).map(\.state)
    }

    /// The same hands with the slot (0 or 1) each lives in, for tools that follow identity.
    public func handsWithSlots(at time: Double) -> [(slot: Int, state: TrackedHandState)] {
        var result: [(slot: Int, state: TrackedHandState)] = []
        for (slotIndex, slot) in slots.enumerated() {
            guard var state = slot.state else { continue }
            if time - slot.lastSeen > Self.graceSeconds {
                let other = slots.first { $0 !== slot && $0.state != nil && time - $0.lastSeen <= Self.graceSeconds }
                let overlapping = other.map { simd_distance($0.state!.joints[HandGeometry.wrist], state.joints[HandGeometry.wrist]) < Self.overlapDistance } ?? false
                if !(overlapping && time - slot.lastSeen <= Self.overlapHoldSeconds) {
                    // Gone as of `time`. Not recorded here: reading must not change what the next
                    // result sees, or the output would depend on how often the app polls
                    // (found 2026-12-16 while building replay; `expireLostSlots` does it, at results).
                    continue
                }
                // Hidden behind the other hand: shown where it was, not moved on, and not pinching: a pinch
                // that ended while the hand was out of sight stayed latched for the whole hold (1.7 s late
                // in the scorer), and a pinch that goes on behind the other hand is the lesser loss.
                state.pinched = false
                Self.draw(slot, &state, at: slot.lastSeen + Self.graceSeconds)
                result.append((slotIndex, state))
                continue
            }
            Self.draw(slot, &state, at: time)
            result.append((slotIndex, state))
        }
        return result
    }

    /// Moves a slot's last result on to `time`: by the palm's speed, plus what is left of the correction that result made.
    private static func draw(_ slot: Slot, _ state: inout TrackedHandState, at time: Double) {
        let ahead = Float(min(max(time - slot.imageTime, 0), maxPredictionSeconds)) * predictionGain
        let squared = simd_length_squared(slot.velocity)
        let shift = slot.velocity * (ahead * squared / (squared + stillSpeed * stillSpeed))
        if slot.ease.count == state.joints.count {
            // A critically damped return to zero: it starts at the whole offset and at rest, so the drawn hand neither jumps nor jerks.
            let since = Float(max(time - slot.easeFrom, 0)) / easeSeconds
            let left = (1 + since) * expf(-since)
            for j in state.joints.indices { state.joints[j] += shift + slot.ease[j] * left }
        } else {
            for j in state.joints.indices { state.joints[j] += shift }
        }
        state.pinchPoint = (state.joints[HandGeometry.thumbTip] + state.joints[HandGeometry.indexTip]) / 2
    }

    /// Drops the slots whose grace (or overlap hold) has run out as of `now`, noting when.
    private func expireLostSlots(at now: Double, except used: Set<Int>) {
        for (s, slot) in slots.enumerated() where !used.contains(s) && slot.state != nil {
            if now - slot.lastSeen > Self.graceSeconds {
                let other = slots.first { $0 !== slot && $0.state != nil && now - $0.lastSeen <= Self.graceSeconds }
                let overlapping = other.map { simd_distance($0.state!.joints[HandGeometry.wrist], slot.state!.joints[HandGeometry.wrist]) < Self.overlapDistance } ?? false
                if !(overlapping && now - slot.lastSeen <= Self.overlapHoldSeconds) {
                    slot.state = nil
                    // When the grace ran out, not when this result came: it must not depend on
                    // how long the detector was silent.
                    slot.lostAt = slot.lastSeen + Self.graceSeconds
                }
            }
        }
    }

    /// Two hands cannot both be the same hand: when both are tracked, seen at this image and both read as one side, the one
    /// further left in the camera's view is the left hand, if they are far enough apart for that to mean anything (clasped or
    /// crossed hands are not ordered by where they are). Its handedness is turned to the other side of the middle.
    private func settleSameSide(cameraToWorld: simd_float4x4, now: Double) {
        guard slots.allSatisfy({ $0.state != nil && $0.lastSeen == now }), (slots[0].handedness >= 0.5) == (slots[1].handedness >= 0.5) else { return }
        let toCamera = cameraToWorld.inverse
        let x = slots.map { (toCamera * SIMD4($0.state!.joints[HandGeometry.wrist], 1)).x }
        guard abs(x[0] - x[1]) >= Self.sideOrderMinSeparation else { return }
        // Both read right: the one further left is the left hand, so it is the one turned over. Both read left: the one
        // further right is the right hand (turning the leftmost, as this first did, made the leftmost read right, the reverse).
        let bothRight = slots[0].handedness >= 0.5
        let leftmost = x[0] < x[1] ? 0 : 1
        let slot = slots[bothRight ? leftmost : 1 - leftmost]
        // Turned over, not set: the side it was nearest to stays its weaker evidence, and the next results blend from there.
        // Exactly 0.5 reads right and turns to 0.5: it is put just across the middle so the order really changes.
        let turned = min(max(1 - slot.handedness, 0), 1)
        slot.handedness = bothRight ? min(turned, 0.499) : max(turned, 0.5)
        slot.state?.handedness = slot.handedness
        sideOrderings += 1
    }
    private static let sideOrderMinSeparation: Float = 0.08

    /// Takes one image's detections. `visionMs` is what the detector took, for the log only.
    ///
    /// `shownAt` is the time the hands were last drawn for. Between results a hand is moved on by a guessed speed; the result corrects
    /// the guess, and twenty corrections a second, each taken in one frame, are seen as shaking. The correction is measured at `shownAt`
    /// and taken up over the next few frames instead. It is passed in, not noted when `hands(at:)` is read, because reading must not
    /// change what the next result sees. nil: each result is shown at once.
    public func ingest(_ seen: [RawHand], frame: FrameContext, detectorMs ms: Double, shownAt: Double? = nil) {
        let width = frame.width
        let height = frame.height
        let focal = frame.focalLength
        let principal = frame.principalPoint
        let cameraToWorld = frame.cameraToWorld
        let now = frame.timestamp
        let depthGrid = frame.depth

        // Slots whose grace has run out are gone before this result is matched, as they were when
        // the app polled after every frame; done here, at the result's time, so it cannot depend
        // on when anyone polled.
        expireLostSlots(at: now, except: [])

        images += 1
        visionMs += ms
        handsSeen += seen.count

        // Match each hand seen to a slot: the nearest tracked wrist in the image, generously (a
        // fast move at 20 images/s crosses a quarter of the image between results, and a hand that
        // missed its slot got a second one while the first lingered: drawn twice, 2026-11-06);
        // with one hand seen and one tracked, they are the same hand. A hand with no match takes a
        // free slot, and a tracked slot it left behind is dropped rather than kept for the grace.
        var assigned = [Int?](repeating: nil, count: seen.count)
        var used = Set<Int>()
        let trackedSlots = slots.indices.filter { slots[$0].state != nil }
        if seen.count == 1 && trackedSlots.count == 1 {
            assigned[0] = trackedSlots[0]
            used.insert(trackedSlots[0])
        } else {
            // Minimum total cost over every way of pairing hands seen with slots (two of each at most,
            // so every pairing is tried): the distance, in the image, from a slot's wrist moved on to this
            // image's time to the hand's wrist, plus a penalty for a hand Vision calls the other side to
            // the one the slot has settled on. Taken one hand at a time, two hands close together took
            // each other's slot when the first one's nearest was the other's (found by the scorer's
            // clasp and crossing scenes). More pairs beat fewer; a pair past the gate is not a pair.
            var cost = [[Float?]](repeating: [Float?](repeating: nil, count: slots.count), count: seen.count)
            let toCamera = cameraToWorld.inverse
            for (i, hand) in seen.enumerated() {
                let seenRight: Float? = hand.chirality == .right ? 1 : hand.chirality == .left ? 0 : nil
                for (s, slot) in slots.enumerated() {
                    guard let state = slot.state else { continue }
                    let dt = Float(min(max(now - slot.imageTime, 0), Self.maxPredictionSeconds)) * Self.predictionGain
                    let wristWorld = state.joints[HandGeometry.wrist] + slot.velocity * dt
                    let inCamera = (toCamera * SIMD4(wristWorld, 1)).xyz
                    guard inCamera.z < 0 else { continue }
                    let projected = SIMD2(inCamera.x, -inCamera.y) / -inCamera.z * focal + principal
                    let d = simd_distance(projected, hand.landmarks[HandGeometry.wrist])
                    guard d < Float(width) * 0.4 else { continue }
                    let sideMismatch = seenRight.map { abs(slot.handedness - $0) } ?? 0
                    cost[i][s] = d + sideMismatch * Self.sideMismatchPixels * Float(width)
                }
            }
            var best: (pairs: Int, cost: Float, choice: [Int?])?
            func search(_ i: Int, _ taken: Set<Int>, _ pairs: Int, _ total: Float, _ choice: [Int?]) {
                if i == seen.count {
                    if best == nil || pairs > best!.pairs || (pairs == best!.pairs && total < best!.cost) { best = (pairs, total, choice) }
                    return
                }
                search(i + 1, taken, pairs, total, choice + [nil])
                for s in slots.indices where !taken.contains(s) {
                    if let c = cost[i][s] { search(i + 1, taken.union([s]), pairs + 1, total + c, choice + [s]) }
                }
            }
            search(0, [], 0, 0, [])
            for (i, s) in (best?.choice ?? []).enumerated() {
                if let s { assigned[i] = s; used.insert(s) }
            }
        }
        // Slots given to a hand that was not being followed: it is drawn where it is at once, with nothing to ease from.
        var started = Set<Int>()
        for i in seen.indices where assigned[i] == nil {
            defer { if let s = assigned[i] { started.insert(s) } }
            let free = slots.indices.filter { !used.contains($0) && slots[$0].state == nil }
            // A hand lost moments ago, by preference the one Vision's chirality matches: back in
            // view with its pinch and handedness. Otherwise a fresh hand.
            let seenRight: Float? = seen[i].chirality == .right ? 1 : seen[i].chirality == .left ? 0 : nil
            let returning = free.filter { now - slots[$0].lostAt < Self.returnSeconds }
                .sorted { a, b in
                    guard let seenRight else { return slots[a].lostAt > slots[b].lostAt }
                    return abs(slots[a].handedness - seenRight) < abs(slots[b].handedness - seenRight)
                }
            if let back = returning.first {
                assigned[i] = back
                used.insert(back)
                slots[back].acquiring = false
                slots[back].velocity = .zero
                slots[back].resetFilters()
                slots[back].resumed = true
            } else if let fresh = free.first {
                assigned[i] = fresh
                used.insert(fresh)
                slots[fresh].acquiring = true
                slots[fresh].pinch.reset()
                slots[fresh].palmSizeSeen = 0
                slots[fresh].boneResults = 0
                slots[fresh].lastSpan = 0
                slots[fresh].aspectSeen = 0
                slots[fresh].rejectedRun = 0
            } else if let stale = slots.indices.first(where: { !used.contains($0) }) {
                // Every slot is tracked and this hand matched none: the unmatched slot is the stale
                // trace of a hand that moved, and this is where it went, so it keeps its pinch (a
                // reset here broke a pinch carried quickly through the air, 2026-11-06) and only
                // the filters start over at the new place.
                slots[stale].state = nil
                slots[stale].resetFilters()
                assigned[i] = stale
                used.insert(stale)
            }
        }

        for (i, hand) in seen.enumerated() {
            guard let s = assigned[i] else { continue }
            let slot = slots[s]
            var hand = hand
            // A hand still held from beside the other one (past the grace) is back: its pinch, shown
            // released while it was held, is judged again from the tips.
            if slot.state != nil && now - slot.lastSeen > Self.graceSeconds { slot.resumed = true }

            // Vision now and then puts the wrist past the fingertips, on the fingers' side of the
            // knuckles, where no wrist can be, and the drawn hand flipped there and back (owner,
            // 2026-11-08). Such a wrist is put back where the knuckles last had it, before it
            // spoils the palm's fit, span and bones.
            if let frame = HandGeometry.knuckleFrame(hand.landmarks) {
                let offset = HandGeometry.wristInKnuckles(hand.landmarks, frame: frame)
                if offset.y >= HandGeometry.minWristAway {
                    if hand.confidences[HandGeometry.wrist] >= Self.sureTipConfidence { slot.wristInKnuckles = offset }
                } else {
                    let held = slot.wristInKnuckles ?? HandGeometry.typicalWrist
                    hand.landmarks[HandGeometry.wrist] = HandGeometry.wristPixel(held, frame: frame)
                    wristsPutBack += 1
                    if wristsPutBack <= 3 { logger(String(format: "[Hands] Wrist on the fingers' side (%.1f knuckle widths) put back", offset.y)) }
                }
            }

            // Is this a pose the tracked hand can have taken since its last result?
            let span = HandGeometry.palmSpan(hand.landmarks)
            let bones = Self.fingerBones.map { simd_distance(hand.landmarks[$0.1], hand.landmarks[$0.0]) / max(span, 1) }
            if slot.state != nil, now - slot.imageTime < 0.1, slot.rejectedRun < Self.maxRejectedRun {
                var why: String?
                if slot.lastSpan > 0 && abs(span - slot.lastSpan) / slot.lastSpan > Self.maxSpanChange {
                    why = String(format: "palm span %.0f -> %.0f px", slot.lastSpan, span)
                } else if slot.boneResults >= 5 {
                    let off = zip(bones, slot.boneLengths).filter { abs($0 - $1) / max($1, 1e-3) > Self.maxBoneChange }.count
                    if off > Self.maxBonesOff { why = "\(off) finger bones changed length" }
                }
                if let why {
                    slot.rejectedRun += 1
                    rejected += 1
                    if rejected <= 3 { logger("[Hands] Impossible pose dropped: \(why)") }
                    continue
                }
            }

            // Place: a flat hand at the palm size, fitted to the palm's pixels.
            let shape = HandGeometry.flatShape(imageLandmarks: hand.landmarks, palmSize: palmSize)
            let fit = HandGeometry.fitPosition(imageLandmarks: hand.landmarks, metricLandmarks: shape, ids: HandGeometry.palm,
                                               focalLength: focal, principalPoint: principal)
            guard fit.rmsError.isFinite, fit.position.z > Self.minHandDistance else { continue }
            var depth = fit.position.z
            if slot.acquiring && depth > Self.maxReach { continue }   // a stray "hand" far away

            // The scene depth at the palm places the hand where LiDAR saw it, and teaches the palm
            // size for when there is no depth (too close, or a phone without LiDAR). Placing by the
            // fit alone pinned the learned size at its floor: a flat shape foreshortens with the
            // hand's tilt, which the size then absorbs (2026-11-06).
            var measuredDepth: Float?
            if let depthGrid {
                var centre = SIMD2<Float>.zero
                for id in HandGeometry.palm { centre += hand.landmarks[id] }
                centre /= Float(HandGeometry.palm.count)
                let uv = SIMD2(centre.x / Float(width), centre.y / Float(height))
                if let measured = depthGrid.medianDepth(at: uv) {
                    depthSamples += 1
                    let jointsDepth = measured + Self.skinToJoints
                    if jointsDepth >= 0.3 && jointsDepth <= 0.6 && fit.rmsError < 10 {
                        let taught = HandGeometry.palmSize(forDepth: palmSize, estimatedDepth: depth, measuredDepth: jointsDepth)
                        palmSize = min(max(palmSize + (taught - palmSize) * Self.palmSizeRate, Self.minPalmSize), Self.maxPalmSize)
                        depthTaught += 1
                    }
                    if jointsDepth >= 0.2 && jointsDepth <= 1.0 {
                        depth = jointsDepth
                        measuredDepth = jointsDepth
                    }
                }
                if !loggedDepth {
                    loggedDepth = true
                    logger("[Hands] Scene depth \(depthGrid.summary), teaches the palm size")
                }
            }
            // How open to the camera the palm is: its size at the measured depth against the
            // largest this hand has shown, 1 when flat-on and small when edge-on.
            var openness: Float = 1
            if let measuredDepth, measuredDepth <= 0.8 {
                let apparent = HandGeometry.palmSpan(hand.landmarks) * measuredDepth / focal.x
                // The reference grows by at most 3% a result and decays by 0.5%, so one depth
                // sample off the background cannot set it high and leave every normal reading
                // "edge-on", which made a pinch impossible to release (owner, 2026-11-06).
                let ceiling = slot.palmSizeSeen > 0 ? slot.palmSizeSeen * 1.03 : apparent
                slot.palmSizeSeen = min(max(slot.palmSizeSeen * 0.995, apparent), ceiling)
                if slot.palmSizeSeen > 0 { openness = apparent / slot.palmSizeSeen }
            }
            depth = slot.depthFilter.filter(SIMD3(0, 0, depth), time: now).z
            let cameraJoints = HandGeometry.placeJoints(imageLandmarks: hand.landmarks, metricLandmarks: shape, centerDepth: depth,
                                                        focalLength: focal, principalPoint: principal)
            // Into ARKit's camera axes (x right, y up, -z forward), then the world at the image's pose.
            var rawJoints = cameraJoints.map { c in (cameraToWorld * SIMD4(c.x, -c.y, -c.z, 1)).xyz }
            // A wrist at the image's edge (or that Vision was unsure of) is a guess, and the guess
            // folds the hand forward at the wrist; it is held where the knuckles say it was last
            // seen (owner, 2026-11-07).
            let margin = Self.edgeMargin * Float(width)
            let wristPixel = hand.landmarks[HandGeometry.wrist]
            let wristInside = wristPixel.x > margin && wristPixel.x < Float(width) - margin && wristPixel.y > margin && wristPixel.y < Float(height) - margin
            let knuckles = [5, 9, 13, 17].reduce(SIMD3<Float>.zero) { $0 + rawJoints[$1] } / 4
            if wristInside && hand.confidences[HandGeometry.wrist] >= Self.sureTipConfidence {
                slot.wristOffset = rawJoints[HandGeometry.wrist] - knuckles
            } else if let offset = slot.wristOffset {
                rawJoints[HandGeometry.wrist] = knuckles + offset
                for t in [1, 2] where hand.confidences[t] < Self.sureTipConfidence {
                    // The thumb's base follows the wrist it hangs off.
                    rawJoints[t] = knuckles + offset + (rawJoints[t] - rawJoints[HandGeometry.wrist])
                }
            }
            if let previous = slot.state, now - slot.imageTime < 0.1, slot.rejectedRun < Self.maxRejectedRun {
                let jump = zip(rawJoints, previous.joints).map { simd_distance($0, $1) }.max() ?? 0
                if jump > Self.maxJointJump {
                    slot.rejectedRun += 1
                    rejected += 1
                    if rejected <= 3 { logger(String(format: "[Hands] Impossible pose dropped: a joint moved %.0f cm", jump * 100)) }
                    continue
                }
            }
            let placedPalm = HandGeometry.palm.reduce(SIMD3<Float>.zero) { $0 + rawJoints[$1] } / Float(HandGeometry.palm.count)
            let palm = slot.palmFilter.filter(placedPalm, time: now)
            var joints: [SIMD3<Float>] = []
            for (j, world) in rawJoints.enumerated() {
                var filtered = palm + slot.shapeFilters[j].filter(world - placedPalm, time: now)
                // A hand's own tremor and the detector's sub-millimetre wobble should not move the drawn hand: each axis of a joint
                // moves only once the smoothed value is past the shown one by the deadband, and then follows it, the deadband behind
                // (M2b C). The shown pose is within the deadband of the smoothed one, a fraction of the 7-12 mm median error.
                if let shown = slot.state?.joints[j], now - slot.imageTime < Self.maxSpeedGapSeconds {
                    var step = filtered - shown
                    for a in 0..<3 {
                        let size = abs(step[a])
                        step[a] = size <= Self.outputDeadband ? 0 : step[a] - (step[a] > 0 ? Self.outputDeadband : -Self.outputDeadband)
                    }
                    filtered = shown + step
                }
                joints.append(filtered)
            }
            slot.rejectedRun = 0
            slot.lastSpan = span
            if slot.boneLengths.count != bones.count { slot.boneLengths = bones; slot.boneResults = 0 }
            slot.boneLengths = zip(slot.boneLengths, bones).map { $0 + ($1 - $0) * 0.1 }
            slot.boneResults += 1

            // The hand as drawn at `shownAt` by the results before this one (a hand missed past its grace stood still from then on):
            // read before anything of this result goes into the slot.
            var drawn: TrackedHandState?
            let drawnAt = shownAt ?? now
            if shownAt != nil, !started.contains(s), let previous = slot.state {
                drawn = previous
                Self.draw(slot, &drawn!, at: min(drawnAt, slot.lastSeen + Self.graceSeconds))
            }

            // The palm's speed, for moving the joints on between results: from where the palm was placed, not from the smoothed joints,
            // which lag it, and with the part along the line of sight trusted less.
            if slot.state != nil, now - slot.imageTime < Self.maxSpeedGapSeconds, now > slot.imageTime {
                let step = (placedPalm - slot.placedPalm) / Float(now - slot.imageTime) - slot.velocity
                let toHand = placedPalm - cameraToWorld.columns.3.xyz
                let sight = toHand / max(simd_length(toHand), 1e-3)
                let along = sight * simd_dot(step, sight)
                slot.velocity += along * Self.speedBlendAlong + (step - along) * Self.speedBlendAcross
            } else {
                slot.velocity = .zero
            }
            slot.placedPalm = placedPalm

            // Handedness: Vision's chirality, blended over results.
            let seenRight: Float? = hand.chirality == .right ? 1 : hand.chirality == .left ? 0 : nil
            if let seenRight {
                let before = slot.handedness >= 0.5
                slot.handedness = slot.acquiring ? seenRight : slot.handedness + (seenRight - slot.handedness) * Self.handednessBlend
                if !slot.acquiring && before != (slot.handedness >= 0.5) { swaps += 1 }
            }

            // Pinch. The tips' LiDAR depths, where there are any, say whether they really meet.
            let thumb = joints[HandGeometry.thumbTip]
            let index = joints[HandGeometry.indexTip]
            // Each tip's depth is the nearest reading in a small window round it: the finger is the
            // nearest thing there, and a median mixed finger and background. A tip with no reading
            // while the palm has one is at an edge or hidden, which is no place to start a pinch
            // (counted as level, the guard was never in the way: 2026-11-06).
            // The tips' readings, or failing them the next joints in (wider, less often hidden);
            // a result without either is left out, and the guard only speaks with at least two
            // readings in its window: fingertips often have no reading, and treating that as a
            // block stopped real pinches (log, 2026-11-06).
            var tipDepthGap: Float?
            if let depthGrid {
                func gap(_ a: Int, _ b: Int) -> Float? {
                    let pa = hand.landmarks[a], pb = hand.landmarks[b]
                    guard let da = depthGrid.nearestDepth(at: SIMD2(pa.x / Float(width), pa.y / Float(height))),
                          let db = depthGrid.nearestDepth(at: SIMD2(pb.x / Float(width), pb.y / Float(height))) else { return nil }
                    return abs(da - db)
                }
                tipDepthGap = gap(HandGeometry.thumbTip, HandGeometry.indexTip) ?? gap(3, 7)
            }
            // The index finger's curl (its knuckle-to-tip distance over the length along its bones, in the image) is logged and not
            // a gate: from the headset's camera the finger points at the lens in a pinch and its joints project in a line (curl
            // 0.91-0.99 on every real pinch, log 2026-11-07), and the tip depth gap above, meant to tell a perspective trick from a
            // pinch, never did and blocked real ones (LiDAR at 40 cm cannot tell two touching fingertips apart). It is read for the
            // log line only; the tips' distance with its hysteresis decides.
            let along = simd_distance(hand.landmarks[5], hand.landmarks[6]) + simd_distance(hand.landmarks[6], hand.landmarks[7]) + simd_distance(hand.landmarks[7], hand.landmarks[8])
            let curl = along > 1 ? simd_distance(hand.landmarks[5], hand.landmarks[8]) / along : 1
            let tipsInside = [hand.landmarks[HandGeometry.thumbTip], hand.landmarks[HandGeometry.indexTip]].allSatisfy {
                $0.x > margin && $0.x < Float(width) - margin && $0.y > margin && $0.y < Float(height) - margin
            }
            // Turned about its long axis the palm's width shrinks and its length does not: the width against the length, over the
            // largest this hand has shown, is how open to the camera it is when no depth is read, and the same story as above.
            let knuckleWidth = simd_distance(hand.landmarks[5], hand.landmarks[17])
            let palmLength = simd_distance(hand.landmarks[HandGeometry.wrist], hand.landmarks[9])
            if palmLength > 1 && knuckleWidth > 0 {
                let aspect = knuckleWidth / palmLength
                // 3% up and 0.5% down per 50 ms of image time (the 20 Hz result), so the same at any detector rate.
                let steps = Float(min(max(now - slot.imageTime, 0.001), 0.25) / 0.05)
                let ceiling = slot.aspectSeen > 0 ? slot.aspectSeen * powf(1.03, steps) : aspect
                slot.aspectSeen = min(max(slot.aspectSeen * powf(0.995, steps), aspect), ceiling)
                openness = min(openness, aspect / slot.aspectSeen)
            }
            // The tips' distance before smoothing: the smoothed joints lag by a tenth of a second
            // and a quick pinch's dip never reached the close distance in them; the time it is held
            // is what steadies it. Scale-free (M2 fix 4): the tips' distance in the image over the knuckles' width, in the metres a typical hand's knuckles
            // make. The width turns with the palm as the tips' separation across it does, so a hand turned to the side keeps the ratio
            // it had flat-on; the metric distance at a guessed palm size (5.5 cm; the subject's is 5-7) or a measured depth did not.
            let tipPixels = simd_distance(hand.landmarks[HandGeometry.thumbTip], hand.landmarks[HandGeometry.indexTip])
            let metricTipDistance = simd_distance(rawJoints[HandGeometry.thumbTip], rawJoints[HandGeometry.indexTip])
            let scaleFreeTipDistance = knuckleWidth > 1 ? tipPixels / knuckleWidth * Self.typicalKnuckleWidth : metricTipDistance
            // With a measured depth the metric distance is a second check: a pinch needs both to say close, and either saying far ends it.
            let tipDistance = measuredDepth == nil ? scaleFreeTipDistance : max(scaleFreeTipDistance, metricTipDistance)
            if slot.resumed {
                // Back in view: a pinch held through the gap stands only if the tips are still
                // together, else the hand is open (WebXR saw a hand pinched for good, 2026-11-07).
                slot.resumed = false
                let was = slot.pinch.isPinched
                slot.pinch.resume(tipDistance: tipDistance)
                if was != slot.pinch.isPinched { logger("[Pinch] Hand back in view, released: tips apart") } else if was { logger("[Pinch] Hand back in view, still pinched") }
            }
            let wasPinched = slot.pinch.isPinched
            let tipsSure = hand.confidences[HandGeometry.thumbTip] >= Self.sureTipConfidence
                && hand.confidences[HandGeometry.indexTip] >= Self.sureTipConfidence
            // In a real pinch the thumb hides the index tip (or the other way round) and Vision
            // rates the hidden one 0.1 or so while the other is sure: that counts towards a start.
            // Both guessed neither counts nor clears it (log 2026-11-08: real pinches at 0.7 cm
            // blocked as "a tip not seen (0.11, 0.71)").
            let tipConfidences = (hand.confidences[HandGeometry.thumbTip], hand.confidences[HandGeometry.indexTip])
            let tipsSeen = min(tipConfidences.0, tipConfidences.1) >= Self.seenTipConfidence
                || (max(tipConfidences.0, tipConfidences.1) >= Self.sureTipConfidence && min(tipConfidences.0, tipConfidences.1) >= Self.hiddenTipConfidence)
            let isEdgeOn = openness < Self.edgeOnOpenness
            if isEdgeOn { edgeOn += 1 }
            // Edge-on only stops a pinch starting; a held one still follows the tips, so it can end.
            slot.pinch.startResults = pinchStartResults
            let pinched = slot.pinch.update(tipDistance: tipDistance, time: now, allowStart: tipsInside && !isEdgeOn,
                                            tipsSure: tipsSure, startCounts: tipsSeen)
            // A pinch the tips are making that cannot start: say why, once a second, so a real pinch
            // that fails to register can be read off the log.
            if !pinched && tipDistance < 0.025 && !(tipsInside && !isEdgeOn && tipsSeen) && now - lastBlockedLog > 1 {
                lastBlockedLog = now
                var reasons: [String] = []
                if !tipsInside { reasons.append("tips at the image's edge") }
                if isEdgeOn { reasons.append(String(format: "palm edge-on (%.0f%% open)", openness * 100)) }
                if curl > Self.maxStraightCurl { reasons.append(String(format: "(index finger straight %.2f)", curl)) }
                if !tipsSeen { reasons.append(String(format: "a tip not seen (%.2f, %.2f)", hand.confidences[HandGeometry.thumbTip], hand.confidences[HandGeometry.indexTip])) }
                logger(String(format: "[Pinch] %@ hand's tips %.1f cm apart but no start: %@", slot.handedness >= 0.5 ? "right" : "left",
                           tipDistance * 100, reasons.joined(separator: ", ")))
            }
            if pinched != wasPinched {
                if pinched { pinches += 1 }
                let p = (thumb + index) / 2
                logger(String(format: "[Pinch] %@ %@ hand at (%.2f, %.2f, %.2f), tips %.1f cm apart (confidence %.2f, %.2f, depth gap %@), palm %.0f%% open",
                           pinched ? "Pinch" : "Release", slot.handedness >= 0.5 ? "right" : "left", p.x, p.y, p.z,
                           tipDistance * 100, hand.confidences[HandGeometry.thumbTip],
                           hand.confidences[HandGeometry.indexTip], tipDepthGap.map { String(format: "%.1f cm", $0 * 100) } ?? "none", openness * 100))
            }

            slot.state = TrackedHandState(joints: joints, pinched: pinched, pinchPoint: (thumb + index) / 2,
                                          handedness: slot.handedness, confidence: hand.confidence, distance: depth)
            slot.imageTime = now
            slot.ease = []
            if let drawn, var corrected = slot.state {
                Self.draw(slot, &corrected, at: drawnAt)
                let offsets = zip(drawn.joints, corrected.joints).map { $0 - $1 }
                // A step too long for one hand's move is another place, not a correction: shown at once.
                if (offsets.map { simd_length($0) }.max() ?? 0) <= Self.maxJointJump {
                    slot.ease = offsets
                    slot.easeFrom = drawnAt
                }
            }
            slot.lastSeen = now
            slot.acquiring = false
            confidenceMin = min(confidenceMin, hand.confidence)
            confidenceMax = max(confidenceMax, hand.confidence)
            distanceMin = min(distanceMin, depth)
            distanceMax = max(distanceMax, depth)
        }
        // Slots not seen this image keep their state until the grace runs out (hands(at:)).
        expireLostSlots(at: now, except: used)
        settleSameSide(cameraToWorld: cameraToWorld, now: now)

        if now - lastLog >= 5 {
            let elapsed = lastLog == 0 ? 5 : now - lastLog
            let tracked = slots.filter { $0.state != nil }.count
            var text = String(format: "[Hands] %.1f images/s, Vision %.1f ms, %d hands seen, %d tracked", Double(images) / elapsed,
                              images > 0 ? visionMs / Double(images) : 0, handsSeen, tracked)
            if handsSeen > 0 {
                text += String(format: ", confidence %.2f-%.2f, %.2f-%.2f m away", confidenceMin, confidenceMax, distanceMin, distanceMax)
            }
            text += String(format: ", palm %.1f cm (%d depth samples, %d taught), %d pinches, %d handedness swaps, %d same-side orderings, %d edge-on results, %d impossible poses dropped, %d wrists put back", palmSize * 100,
                           depthSamples, depthTaught, pinches, swaps, sideOrderings, edgeOn, rejected, wristsPutBack)
            logger(text)
            lastLog = now
            images = 0; visionMs = 0; handsSeen = 0
            confidenceMin = 1; confidenceMax = 0; distanceMin = 100; distanceMax = 0
            depthSamples = 0; depthTaught = 0; pinches = 0; swaps = 0; sideOrderings = 0; edgeOn = 0; rejected = 0; wristsPutBack = 0
        }
    }
}
