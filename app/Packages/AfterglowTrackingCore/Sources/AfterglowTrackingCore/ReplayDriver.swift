import Foundation
import simd

/// The solver's output for one trace frame, as of the frame's arrival time.
public struct ReplayFrame {
    /// Index of the frame among the trace's frames (file order).
    public var index: Int
    public var captureMicros: Int64
    public var arrivalMicros: Int64
    public var hands: [(slot: Int, state: TrackedHandState)]
    public var arrivalTime: Double { Double(arrivalMicros) / 1_000_000 }
    /// The output in the form a trace stores it.
    public var fused: [TraceFused] { hands.map { TraceFused(slot: $0.slot, state: $0.state) } }
}

/// Feeds a trace through `HandSolver` on the trace's own timestamps, no wall time: each frame is
/// ingested at its arrival, in arrival order, with its capture time as the result's timestamp (as
/// the app does), and the output is read at the arrival time. Deterministic: the same trace gives
/// bit-identical output, however often anyone also polls `hands(at:)` in between.
public enum ReplayDriver {
    public static func makeSolver(_ header: TraceHeader, log: @escaping (String) -> Void = { _ in }) -> HandSolver {
        let solver = HandSolver(log: log)
        solver.pinchStartResults = header.pinchStartResults
        return solver
    }

    /// Things in a header a replay does not honour or that differ from this build, for the tools to print.
    public static func warnings(_ header: TraceHeader) -> [String] {
        var out: [String] = []
        if abs(header.minHandConfidence - HandSolver.minHandConfidence) > 0.0005 {
            out.append("recorded with a result filter of \(header.minHandConfidence), this build's is \(HandSolver.minHandConfidence) (a replay starts after the filter, so it is unaffected)")
        }
        if !header.solverFresh { out.append("this part continues the solver of an earlier part: replay it after the parts before it, in one run, to compare") }
        return out
    }

    /// What the solver is given for one frame.
    public static func input(_ frame: TraceFrame, header: TraceHeader) -> (hands: [RawHand], context: FrameContext) {
        let p = frame.cameraToWorld.count == 16 ? frame.cameraToWorld : [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
        let pose = simd_float4x4(SIMD4(p[0], p[1], p[2], p[3]), SIMD4(p[4], p[5], p[6], p[7]), SIMD4(p[8], p[9], p[10], p[11]), SIMD4(p[12], p[13], p[14], p[15]))
        let depth: DepthGrid? = frame.depthSummary == nil ? nil : TraceDepthGrid(frame: frame, header: header)
        let context = FrameContext(timestamp: frame.captureTime, width: header.width, height: header.height, focalLength: header.focalLength,
                                   principalPoint: header.principalPoint, cameraToWorld: pose, depth: depth)
        return (frame.hands.map(\.rawHand), context)
    }

    /// One step: ingest the frame, read the output at its arrival.
    public static func step(_ frame: TraceFrame, header: TraceHeader, solver: HandSolver) -> [(slot: Int, state: TrackedHandState)] {
        let i = input(frame, header: header)
        solver.ingest(i.hands, frame: i.context, detectorMs: 0, shownAt: frame.shownTime)
        return solver.handsWithSlots(at: frame.arrivalTime)
    }

    /// Replays every frame. `extraPollHz` > 0 also reads `hands(at:)` at that rate between arrivals
    /// (results discarded): it must change nothing, and a test holds the solver to that.
    ///
    /// `solver`: the solver the trace's frames continue (the one a replay of the part before it ended with); a new one by default, which
    /// is what a trace with `header.solverFresh` starts from.
    public static func replay(_ trace: HandTrace, solver continuing: HandSolver? = nil, extraPollHz: Double = 0, log: @escaping (String) -> Void = { _ in }) -> [ReplayFrame] {
        let solver = continuing ?? makeSolver(trace.header, log: log)
        solver.pinchStartResults = trace.header.pinchStartResults
        let frames = trace.frames
        let order = frames.indices.sorted { (frames[$0].arrivalMicros, $0) < (frames[$1].arrivalMicros, $1) }
        var out = [ReplayFrame?](repeating: nil, count: frames.count)
        var previousArrival: Double?
        for i in order {
            let frame = frames[i]
            if extraPollHz > 0, let previous = previousArrival {
                var t = previous + 1 / extraPollHz
                while t < frame.arrivalTime {
                    _ = solver.handsWithSlots(at: t)
                    t += 1 / extraPollHz
                }
            }
            let hands = step(frame, header: trace.header, solver: solver)
            out[i] = ReplayFrame(index: i, captureMicros: frame.captureMicros, arrivalMicros: frame.arrivalMicros, hands: hands)
            previousArrival = frame.arrivalTime
        }
        return out.compactMap { $0 }
    }

    /// What comparing a replay with the recorded output found.
    public struct Check: Equatable, Sendable {
        /// Frames with a recorded output that were compared, and how many differ (their indices).
        public var compared = 0
        public var differing: [Int] = []
        /// Frames with a recorded output that were not compared, and why (the first cause): the replay solver did not start where the
        /// live one did, or the file has a gap (results the recorder dropped, a damaged line) after which the live solver saw input the
        /// file does not hold.
        public var skipped = 0
        public var skipReason: String?
        /// Whether a part that continues this one can still be compared (no gap seen to its end).
        public var comparableAtEnd = true
    }

    /// Compares a replay with the fused output the trace recorded (frames without one are skipped). A replay matches the live solver
    /// exactly only while their inputs and starting state are the same, so comparison stops at the first gap in the file; and a part that
    /// does not start from a reset solver (`header.solverFresh` false) is compared only when `continuing` says the replay carried on
    /// from the part before with no gap (`startsComparable`: the previous `Check.comparableAtEnd`).
    public static func check(_ trace: HandTrace, replayed: [ReplayFrame], startsComparable: Bool? = nil) -> Check {
        var c = Check()
        var comparable = startsComparable ?? trace.header.solverFresh
        if !comparable { c.skipReason = "the solver was already running when this part started and its earlier part was not replayed with it" }
        var index = 0
        for entry in trace.entries {
            switch entry {
            case .drops(let n, _):
                if comparable { c.skipReason = "the recorder dropped \(n) result(s) here (a full queue)" }
                comparable = false
            case .damaged(let line):
                if comparable { c.skipReason = "line \(line) is damaged" }
                comparable = false
            case .label: break
            case .frame(let frame):
                defer { index += 1 }
                guard let recorded = frame.fused, index < replayed.count else { continue }
                if !comparable { c.skipped += 1; continue }
                c.compared += 1
                if recorded != replayed[index].fused { c.differing.append(replayed[index].index) }
            }
        }
        c.comparableAtEnd = comparable
        return c
    }

    /// The indices of frames whose replayed output differs from the fused output the trace recorded
    /// (frames without a recorded `fused`, and frames after a gap in the file, are skipped; see `check`).
    public static func mismatches(_ trace: HandTrace, replayed: [ReplayFrame], startsComparable: Bool? = nil) -> [Int] {
        check(trace, replayed: replayed, startsComparable: startsComparable).differing
    }

    /// One line per frame of what a golden test pins: the hands' slots, pinch flags and wrist (world metres, 4 decimals).
    public static func digest(_ frames: [ReplayFrame]) -> String {
        frames.map { f in
            let hands = f.hands.map { h in
                let w = h.state.joints[HandGeometry.wrist]
                return "\(h.slot):\(h.state.pinched ? "P" : "-"):\(TraceFixed.text(w.x, 4)),\(TraceFixed.text(w.y, 4)),\(TraceFixed.text(w.z, 4))"
            }
            return "\(f.index) " + hands.joined(separator: " ")
        }.joined(separator: "\n") + "\n"
    }
}
