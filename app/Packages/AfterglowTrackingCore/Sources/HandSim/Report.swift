import Foundation

/// The scorer's whole run: every scenario in every mode, averaged over three seeds, as stable JSON
/// (sorted keys, four decimals) so two runs of the same code are byte-identical.
public enum HandScorer {
    /// Seeds the baseline is made on; `heldOutSeeds` are for judging a change tuned against these.
    public static let seeds: [UInt64] = [11, 22, 33, 44]
    public static let heldOutSeeds: [UInt64] = [101, 102, 103, 104]
    /// Seed ledger (2026-12-18; `handeval heldout --seeds a,b,c,d` runs any set).
    /// Burned for tuning: 11-44 (the baseline), 101-104 (accepted or rejected the M2 fixes and chose the side weight 0.03).
    /// 201-204: read as the M2 confirmation (M2b A), then used to choose among the M2b candidates (B, C, D, E), so burned.
    /// 301-304: confirmed the deadband of M2b C after it was chosen on 11-44 and 101-104; burned for judging new work.
    /// 401-404: read for M2b D (nothing was chosen on them: the 1.5 cm contact distance is the scorer's own truth distance), so used, not tuned on.
    /// D itself is held (not in the solver) until a recorded WebXR session can judge it.
    /// 501-504: read once at the end of M2b.
    /// 2027-01-01 (the drawn hand's shake, the palm and shape filters, the palm's own speed): tuned on 11-44 alone. 601-604 read a first
    /// version with a mistake in it; 701-704 read the landed one, once.
    /// 801-804: untouched; the next change's fresh seeds.
    public static let freshSeeds: [UInt64] = [201, 202, 203, 204]
    public static let confirmationSeeds: [UInt64] = [301, 302, 303, 304]
    public static let cleanSeeds: [UInt64] = [801, 802, 803, 804]
    /// Hand sizes against the template (palm about 6 cm at 1.0; the solver assumes 5.5 cm).
    public static let subjectScales: [Float] = [0.88, 1.0, 1.12]
    static let version = 2

    public struct Row: Sendable {
        public var key: String
        public var note: String
        public var metrics: Metrics
    }

    /// The default run, once per process, for the tests that read it.
    public static let defaultRows: [Row] = run()

    /// "scenario|depth|profile": depth is `none` or `lidar`, profile `native` or `webxr`.
    public static func run(scenarios: [Scenario] = Scenarios.all, noise: DetectorNoise = DetectorNoise(), seeds: [UInt64] = HandScorer.seeds, detectorHz: Int = 20) -> [Row] {
        var rows: [Row] = []
        for scenario in scenarios {
            for webxr in (scenario.webxr ? [false, true] : [false]) {
                for lidar in [false, true] {
                    var sums: [String: Double] = [:], counts: [String: Int] = [:]
                    for seed in seeds {
                        for scale in subjectScales {
                            var config = RunConfig(seed: seed)
                            config.lidar = lidar; config.webxr = webxr; config.noise = noise; config.subjectScale = scale; config.detectorHz = detectorHz
                            for (k, v) in HandEval.evaluate(Runner.run(scenario, config: config)) {
                                sums[k, default: 0] += v; counts[k, default: 0] += 1
                            }
                        }
                    }
                    var metrics: Metrics = [:]
                    for (k, v) in sums { metrics[k] = v / Double(counts[k]!) }
                    rows.append(Row(key: "\(scenario.name)|\(lidar ? "lidar" : "none")|\(webxr ? "webxr" : "native")", note: scenario.note, metrics: metrics))
                }
            }
        }
        return rows.sorted { $0.key < $1.key }
    }

    public static func json(_ rows: [Row]) -> String {
        var out = "{\n  \"version\": \(version),\n  \"noiseModel\": \"optimistic detector v0, not fitted to real traces; direction-only\",\n  \"seeds\": [\(seeds.map(String.init).joined(separator: ", "))],\n  \"rows\": {\n"
        for (i, row) in rows.enumerated() {
            out += "    \"\(row.key)\": {\n"
            let keys = row.metrics.keys.sorted()
            for (j, k) in keys.enumerated() {
                out += "      \"\(k)\": \(String(format: "%.4f", row.metrics[k]!))\(j == keys.count - 1 ? "" : ",")\n"
            }
            out += "    }\(i == rows.count - 1 ? "" : ",")\n"
        }
        return out + "  }\n}\n"
    }

    /// Parses what `json` wrote (it needs no general JSON reader).
    public static func parse(_ text: String) -> [String: Metrics]? {
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["rows"] as? [String: [String: Double]] else { return nil }
        return rows
    }

    public struct Regression: Sendable { public var row: String, metric: String, was: Double, now: Double }

    /// Metrics that got worse by more than `tolerance` relative (and by more than a small absolute
    /// amount, so 0.00 to 0.01 is not a regression), and rows or metrics that vanished.
    public static func compare(baseline: [String: Metrics], current: [Row], tolerance: Double = 0.05) -> (regressions: [Regression], missing: [String]) {
        var regressions: [Regression] = [], missing: [String] = []
        let now = Dictionary(uniqueKeysWithValues: current.map { ($0.key, $0.metrics) })
        for (key, base) in baseline.sorted(by: { $0.key < $1.key }) {
            guard let cur = now[key] else { missing.append(key); continue }
            for (metric, was) in base.sorted(by: { $0.key < $1.key }) {
                guard let better = HandEval.direction[metric] else { continue }
                guard let value = cur[metric] else { missing.append("\(key) \(metric)"); continue }
                let slack = max(abs(was) * relativeTolerance(metric, base: tolerance), absoluteSlack(metric))
                if (better == .lower && value > was + slack) || (better == .higher && value < was - slack) {
                    regressions.append(Regression(row: key, metric: metric, was: was, now: value))
                }
            }
        }
        return (regressions, missing)
    }

    /// Event-driven and quantised metrics move with where a few events land, so they get a wider band.
    static func relativeTolerance(_ metric: String, base: Double) -> Double {
        switch metric {
        case "shakeMm": return max(base, 0.1)
        case "jitterMm", "lagMs", "onsetLatencyMeanMs", "onsetLatencyP95Ms", "releaseLatencyMeanMs", "lostRunMeanMs", "reacquireMeanMs": return max(base, 0.25)
        default: return base
        }
    }

    static func absoluteSlack(_ metric: String) -> Double {
        switch metric {
        case "trackedFraction", "handednessCorrect", "pinchPrecision", "pinchRecall", "pinchF1": return 0.005
        case "slotSwaps", "onsetMissed", "releaseMissed", "reacquireNever": return 0.34   // a third of an event on the seed average
        case "falsePinchesPerMin": return 0.2
        case "stuckPinchSeconds", "ghostSeconds": return 0.03
        case "jitterMm": return 0.1
        case "shakeMm": return 0.5
        case "trailMs": return 5
        case "lagMs", "onsetLatencyMeanMs", "onsetLatencyP95Ms", "releaseLatencyMeanMs", "lostRunMeanMs", "reacquireMeanMs": return 20
        default: return 0.5   // millimetres and milliseconds
        }
    }
}
