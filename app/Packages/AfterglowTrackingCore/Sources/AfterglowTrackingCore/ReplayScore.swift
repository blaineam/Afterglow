import Foundation

/// How the solver's pinch compares with the owner's labels on a replayed trace.
///
/// A solver pinch onset is the first replayed output (at its frame's arrival time) in which a hand
/// of the label's side is pinched after one that was not (or after the hand was absent); a release
/// the reverse. Each label start is matched to the first solver onset of its side inside
/// [label - `earlyWindow`, label + `lateWindow`] seconds, and each label end to the first solver
/// release likewise. Latency is solver time minus label time, so it includes the owner's own
/// reaction delay to their label (unknown; a button press is not an oracle). Solver onsets matching
/// no label are false pinches.
public struct ReplayScore: Equatable, Sendable {
    public static let earlyWindow = 0.5
    public static let lateWindow = 1.0

    public var labelStarts = 0, labelEnds = 0
    public var solverOnsets = 0, solverReleases = 0
    public var onsetLatenciesMs: [Double] = []
    public var releaseLatenciesMs: [Double] = []
    public var missedOnsets = 0
    public var missedReleases = 0
    public var falsePinches = 0
    public var durationSeconds = 0.0
    public var falsePinchesPerMinute: Double { durationSeconds > 0 ? Double(falsePinches) / (durationSeconds / 60) : 0 }

    public static func score(_ trace: HandTrace, replayed: [ReplayFrame]) -> ReplayScore {
        var score = ReplayScore()
        let frames = trace.frames
        if let a = frames.map(\.captureTime).min(), let b = frames.map(\.captureTime).max() { score.durationSeconds = b - a }
        struct Event { var time: Double; var right: Bool }
        var onsets: [Event] = [], releases: [Event] = []
        var pinched: [Int: Bool] = [:]   // by slot
        for r in replayed.sorted(by: { ($0.arrivalMicros, $0.index) < ($1.arrivalMicros, $1.index) }) {
            var present = Set<Int>()
            for h in r.hands {
                present.insert(h.slot)
                let was = pinched[h.slot] ?? false
                if h.state.pinched && !was { onsets.append(Event(time: r.arrivalTime, right: h.state.isRight)) }
                if !h.state.pinched && was { releases.append(Event(time: r.arrivalTime, right: h.state.isRight)) }
                pinched[h.slot] = h.state.pinched
            }
            // A hand that went missing while pinched is not a release; it is simply gone.
            for slot in pinched.keys where !present.contains(slot) { pinched[slot] = false }
        }
        score.solverOnsets = onsets.count
        score.solverReleases = releases.count
        func match(_ events: [Event], _ labels: [TraceLabel], used: inout Set<Int>) -> [Double?] {
            labels.map { label in
                for (i, e) in events.enumerated() where !used.contains(i) {
                    let sideOK = label.side == .unknown || (label.side == .right) == e.right
                    if sideOK && e.time >= label.time - earlyWindow && e.time <= label.time + lateWindow {
                        used.insert(i)
                        return (e.time - label.time) * 1000
                    }
                }
                return nil
            }
        }
        let starts = trace.labels.filter { $0.event == .pinchStart }
        let ends = trace.labels.filter { $0.event == .pinchEnd }
        score.labelStarts = starts.count
        score.labelEnds = ends.count
        var usedOn = Set<Int>(), usedOff = Set<Int>()
        for m in match(onsets, starts, used: &usedOn) { if let m { score.onsetLatenciesMs.append(m) } else { score.missedOnsets += 1 } }
        for m in match(releases, ends, used: &usedOff) { if let m { score.releaseLatenciesMs.append(m) } else { score.missedReleases += 1 } }
        if !starts.isEmpty { score.falsePinches = onsets.count - usedOn.count }
        return score
    }

    public func text() -> String {
        func f(_ v: Double, _ d: Int = 0) -> String { String(format: "%.\(d)f", v) }
        func summary(_ v: [Double]) -> String {
            guard !v.isEmpty else { return "-" }
            let s = v.sorted()
            return "median \(f(TraceStats.percentile(s, 0.5))) ms, p95 \(f(TraceStats.percentile(s, 0.95))) ms"
        }
        guard labelStarts + labelEnds > 0 else {
            return "no owner labels in this trace: solver made \(solverOnsets) pinch onsets and \(solverReleases) releases over \(f(durationSeconds, 1)) s"
        }
        return """
        labels: \(labelStarts) starts, \(labelEnds) ends; solver: \(solverOnsets) onsets, \(solverReleases) releases over \(f(durationSeconds, 1)) s
        onset latency (solver - label): \(summary(onsetLatenciesMs)); missed \(missedOnsets) of \(labelStarts)
        release latency (solver - label): \(summary(releaseLatenciesMs)); missed \(missedReleases) of \(labelEnds)
        false pinches: \(falsePinches) (\(f(falsePinchesPerMinute, 1))/min)
        """
    }
}
