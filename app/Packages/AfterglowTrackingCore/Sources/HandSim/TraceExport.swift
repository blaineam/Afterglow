import Foundation
import simd
import AfterglowTrackingCore

/// Collects a sim run into a trace: the header from the scenario and config, frames as they are
/// delivered, and pinch labels made from the ground truth (one per truth pinch start and end,
/// stamped at the render tick it happened: an exact label, where a real one has a human's delay).
struct TraceRecorder {
    var trace: HandTrace
    private var wasPinched: [Int: Bool] = [:]
    private var rightOf: [Int: Bool] = [:]
    private var labels: [TraceLabel] = []

    init(scenario: Scenario, config: RunConfig) {
        let camera = SimCamera()
        var header = TraceHeader(device: "HandSim", cameraSource: "wide", width: camera.width, height: camera.height,
                                 focalLength: camera.focal, principalPoint: camera.principal, detectorHz: Double(config.detectorHz),
                                 appCommit: "sim", appBuild: "0", pinchStartResults: config.webxr ? 4 : 3, seed: config.seed,
                                 synthetic: true, scenario: scenario.name)
        header.focalLength = TraceFixed.quantize(header.focalLength, 2)
        trace = HandTrace(header: header)
    }

    mutating func add(_ frame: TraceFrame) {
        // Labels from the truth as of this frame's capture (the truth carries each hand's id).
        for g in frame.truth ?? [] {
            let was = wasPinched[g.id] ?? false
            if g.pinched != was {
                labels.append(TraceLabel(micros: frame.captureMicros, event: g.pinched ? .pinchStart : .pinchEnd, side: g.isRight ? .right : .left))
                wasPinched[g.id] = g.pinched
            }
        }
        trace.entries.append(.frame(frame))
        if !labels.isEmpty {
            trace.entries += labels.map { .label($0) }
            labels.removeAll()
        }
    }
}

public enum TraceExport {
    /// A scenario as a trace file's content.
    public static func trace(_ scenario: Scenario, config: RunConfig) -> HandTrace {
        Runner.runTraced(scenario, config: config).trace
    }

    /// Every scenario exported at one seed: the sim side of the fidelity gate.
    public static func pack(seed: UInt64, scenarios: [Scenario] = Scenarios.all) -> [HandTrace] {
        scenarios.map { trace($0, config: defaultConfig(seed: seed)) }
    }

    /// The scenarios' default export config: LiDAR depth on, the profile the app runs on a Pro phone.
    public static func defaultConfig(seed: UInt64) -> RunConfig {
        var c = RunConfig(seed: seed)
        c.lidar = true
        return c
    }
}
