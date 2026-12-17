import Foundation
import HandSim

// handeval run                 print the scorer's table
// handeval baseline <file>     write the baseline JSON
// handeval check <file>        exit 1 if any gated metric is worse than the baseline by over 5%
// handeval heldout              the table on seeds the baseline never saw (judge a tuned change here)
// handeval list                the scenarios
let args = CommandLine.arguments.dropFirst()
let command = args.first ?? "run"

func table(_ rows: [HandScorer.Row]) {
    for row in rows {
        let m = row.metrics
        func f(_ k: String, _ digits: Int = 1) -> String { m[k].map { String(format: "%.\(digits)f", $0) } ?? "-" }
        print("\(row.key.padding(toLength: 44, withPad: " ", startingAt: 0)) tracked \(f("trackedFraction", 2))  err \(f("jointErrP50Mm"))/\(f("jointErrP95Mm")) mm  F1 \(f("pinchF1", 2))  onset \(f("onsetLatencyMeanMs", 0)) ms (miss \(f("onsetMissed")))  release \(f("releaseLatencyMeanMs", 0)) ms (miss \(f("releaseMissed")))  false/min \(f("falsePinchesPerMin"))  stuck \(f("stuckPinchSeconds", 2)) s  swaps \(f("slotSwaps"))")
    }
}

switch command {
case "heldout":
    table(HandScorer.run(seeds: HandScorer.heldOutSeeds))
case "list":
    for s in Scenarios.all { print("\(s.name.padding(toLength: 22, withPad: " ", startingAt: 0)) \(s.note)") }
case "baseline":
    guard let path = args.dropFirst().first else { fputs("usage: handeval baseline <file>\n", stderr); exit(2) }
    try HandScorer.json(HandScorer.run()).write(toFile: path, atomically: true, encoding: .utf8)
    print("wrote \(path)")
case "check":
    guard let path = args.dropFirst().first, let text = try? String(contentsOfFile: path, encoding: .utf8),
          let baseline = HandScorer.parse(text) else { fputs("usage: handeval check <baseline.json>\n", stderr); exit(2) }
    let rows = HandScorer.run()
    let result = HandScorer.compare(baseline: baseline, current: rows)
    for r in result.regressions { print("REGRESSION \(r.row) \(r.metric): \(String(format: "%.4f", r.was)) -> \(String(format: "%.4f", r.now))") }
    for m in result.missing { print("MISSING \(m)") }
    if result.regressions.isEmpty && result.missing.isEmpty { print("ok: \(rows.count) rows within 5% of \(path)") }
    exit(result.regressions.isEmpty && result.missing.isEmpty ? 0 : 1)
default:
    table(HandScorer.run())
}
