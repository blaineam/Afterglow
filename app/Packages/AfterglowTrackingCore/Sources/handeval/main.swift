import Foundation
import HandSim
import AfterglowTrackingCore

// handeval run                 print the scorer's table (also what no command does)
// handeval help                this list
// handeval baseline <file>     write the baseline JSON
// handeval check <file>        exit 1 if any gated metric is worse than the baseline by over 5%
// handeval heldout [--seeds 201,202] [--hz 30] [--json f | --against f]   the table on seeds the baseline never saw (101-104 unless --seeds; judge a tuned change here); save every metric, or diff against a saved run
// handeval list                the scenarios
// handeval stats <trace...>    the fidelity statistics of recorded or exported traces (afterglow-trace/1, hands slice)
// handeval replay <trace...> [--score]   replay through the solver; check any recorded fused output; with --score, pinch latency against owner labels.
//                                  Give a session's parts in order (-p01, -p02...) so a later part continues the solver the earlier one ended with.
//                                  Exit 1: a recorded output differs (or the replay is not deterministic); 3: recorded output present but nothing comparable.
// handeval export <scenario> <out.jsonl> [--seed N] [--no-lidar]   a sim run as a trace (with ground truth and labels)
// handeval fit <real traces...> --against sim [--seed N]   sim-vs-real fidelity table (M1b gate)
let args = CommandLine.arguments.dropFirst()
let command = args.first ?? "run"
let usage = """
usage: handeval <command>
  run                          the scorer's table (also with no command)
  heldout [--seeds a,b] [--json f | --against f]   the table on seeds the baseline never saw (101-104, or the seeds given)
  list                         the scenarios
  baseline <file>              write the baseline JSON
  check <file>                 exit 1 if a gated metric is over 5% worse than the baseline
  stats <trace...>             fidelity statistics of recorded or exported traces
  replay <trace...> [--score]  replay through the solver and check the recorded output (parts in order)
  export <scenario> <out.jsonl> [--seed N] [--no-lidar]   a sim run as a trace
  fit <real traces...> --against sim [--seed N]           sim-vs-real fidelity table (M1b gate)
  help                         this list
Trace paths are relative to the directory handeval runs in; Tools/hand_score.sh makes them absolute for you.
"""

func table(_ rows: [HandScorer.Row]) {
    for row in rows {
        let m = row.metrics
        func f(_ k: String, _ digits: Int = 1) -> String { m[k].map { String(format: "%.\(digits)f", $0) } ?? "-" }
        print("\(row.key.padding(toLength: 44, withPad: " ", startingAt: 0)) tracked \(f("trackedFraction", 2))  err \(f("jointErrP50Mm"))/\(f("jointErrP95Mm")) mm  F1 \(f("pinchF1", 2))  onset \(f("onsetLatencyMeanMs", 0)) ms (miss \(f("onsetMissed")))  release \(f("releaseLatencyMeanMs", 0)) ms (miss \(f("releaseMissed")))  false/min \(f("falsePinchesPerMin"))  stuck \(f("stuckPinchSeconds", 2)) s  swaps \(f("slotSwaps"))")
    }
}

func fail(_ message: String) -> Never { fputs(message + "\n", stderr); exit(2) }

func load(_ path: String) -> HandTrace {
    guard FileManager.default.fileExists(atPath: path) else {
        fail("\(path): no such file (a relative path is read from \(FileManager.default.currentDirectoryPath))")
    }
    do {
        let r = try TraceReader.read(url: URL(fileURLWithPath: path))
        if r.malformedLines + r.unknownLines > 0 || r.truncatedTail {
            let lines = r.trace.damagedLines.prefix(8).map(String.init).joined(separator: ", ")
            fputs("\(path): \(r.malformedLines) damaged line(s)\(lines.isEmpty ? "" : " (line \(lines)\(r.trace.damagedLines.count > 8 ? ", ..." : ""))"), \(r.unknownLines) of unknown type, truncated tail: \(r.truncatedTail)\n", stderr)
        }
        return r.trace
    } catch { fail("\(path): \(error)") }
}

func option(_ name: String, in list: [String]) -> String? {
    guard let i = list.firstIndex(of: name), i + 1 < list.count else { return nil }
    return list[i + 1]
}

/// `--seed N`: 1 when absent; a value that is not a whole number is an error (it used to fall back to 1 unnoticed).
func seedOption(_ list: [String]) -> UInt64 {
    guard list.contains("--seed") else { return 1 }
    guard let text = option("--seed", in: list), let seed = UInt64(text) else { fail("--seed needs a whole number\n" + usage) }
    return seed
}

switch command {
case "help", "--help", "-h":
    print(usage)
case "stats":
    let paths = Array(args.dropFirst())
    guard !paths.isEmpty else { fail("usage: handeval stats <trace...>") }
    for p in paths { print(TraceStats.report(TraceStats.compute(load(p)), title: p)) }
    if paths.count > 1 { print(TraceStats.report(TraceStats.compute(paths.map(load)), title: "all")) }
case "replay":
    let rest = Array(args.dropFirst())
    let paths = rest.filter { !$0.hasPrefix("--") }
    guard !paths.isEmpty else { fail("usage: handeval replay <trace...> [--score]") }
    // Parts of one session in the order given continue one solver (the live one ran across them); two chains, one with extra polling.
    var solver: HandSolver?, polled: HandSolver?
    var previous: (stem: String, part: Int, comparable: Bool)?
    var anyDiffer = false, nondeterministic = false, nothingComparable = false
    for path in paths {
        let trace = load(path)
        let name = URL(fileURLWithPath: path).lastPathComponent
        let id = TraceStore.parse(name: name)
        var continuing = false
        if !trace.header.solverFresh, let id, let p = previous, p.stem == id.stem, p.part + 1 == id.part { continuing = true }
        let main = continuing ? solver! : ReplayDriver.makeSolver(trace.header)
        let polledSolver = continuing ? polled! : ReplayDriver.makeSolver(trace.header)
        let replayed = ReplayDriver.replay(trace, solver: main)
        let again = ReplayDriver.replay(trace, solver: polledSolver, extraPollHz: 240)
        solver = main; polled = polledSolver
        let startsComparable: Bool? = continuing ? previous?.comparable : nil
        let check = ReplayDriver.check(trace, replayed: replayed, startsComparable: startsComparable)
        let recorded = trace.frames.filter { $0.fused != nil }.count
        print("\(path): \(replayed.count) frames replayed through the solver (pinchStartResults \(trace.header.pinchStartResults))\(continuing ? ", continuing the part before" : "")")
        for w in ReplayDriver.warnings(trace.header) where !(w.hasPrefix("this part continues") && continuing) { print("  note: \(w)") }
        print("deterministic under extra polling: \(replayed.map(\.fused) == again.map(\.fused) ? "yes" : "NO")")
        if replayed.map(\.fused) != again.map(\.fused) { nondeterministic = true }
        if recorded > 0 {
            print("recorded fused output: \(recorded) frames, \(check.compared) compared, \(check.differing.count) differ from this replay\(check.differing.isEmpty ? "" : " (first at frame \(check.differing[0]))")")
            if check.skipped > 0 { print("  \(check.skipped) frame(s) not compared: \(check.skipReason ?? "a gap in the file")") }
            if check.compared == 0 { nothingComparable = true }
        }
        if !check.differing.isEmpty { anyDiffer = true }
        if rest.contains("--score") { print(ReplayScore.score(trace, replayed: replayed).text()) }
        if let id { previous = (id.stem, id.part, check.comparableAtEnd) } else { previous = nil }
    }
    exit(anyDiffer || nondeterministic ? 1 : nothingComparable ? 3 : 0)
case "export":
    let rest = Array(args.dropFirst())
    guard rest.count >= 2, let scenario = Scenarios.all.first(where: { $0.name == rest[0] }) else { fail("usage: handeval export <scenario> <out.jsonl> [--seed N] [--no-lidar]   (handeval list for scenarios)") }
    var config = TraceExport.defaultConfig(seed: seedOption(rest))
    if rest.contains("--no-lidar") { config.lidar = false }
    let trace = TraceExport.trace(scenario, config: config)
    let data = TraceEncoder.encode(trace)
    do { try data.write(to: URL(fileURLWithPath: rest[1])) } catch { fail("\(rest[1]): \(error)") }
    let seconds = max(trace.frames.last.map { $0.captureTime - trace.frames[0].captureTime } ?? 1, 0.001)
    print("wrote \(rest[1]): \(trace.frames.count) frames, \(trace.labels.count) labels, \(data.count) bytes (\(Int(Double(data.count) / seconds * 60)) bytes/min)")
case "fit":
    let rest = Array(args.dropFirst())
    let paths = rest.prefix { $0 != "--against" && !$0.hasPrefix("--") }
    guard !paths.isEmpty, option("--against", in: rest) == "sim" else { fail("usage: handeval fit <real traces...> --against sim [--seed N]") }
    let seed = seedOption(rest)
    let loaded = paths.map(load)
    for (path, trace) in zip(paths, loaded) {
        let damaged = trace.damagedLines.count
        if damaged > max(2, trace.frames.count / 200) { fail("\(path): \(damaged) damaged lines out of \(trace.frames.count) results: too damaged to fit against (stats still reads it)") }
    }
    let real = TraceStats.compute(loaded)
    let sim = TraceStats.compute(TraceExport.pack(seed: seed))
    print(TraceStats.report(sim, title: "sim (all scenarios, seed \(seed))"))
    print(TraceStats.report(real, title: "real"))
    let report = TraceFidelity.compare(sim: sim, real: real)
    print(report.text())
    exit(report.passes ? 0 : 1)
case "heldout":
    // heldout                      the table; heldout --json <file>  also save every metric; heldout --against <file>  compare with a saved run
    let rest = Array(args.dropFirst())
    var seeds = HandScorer.heldOutSeeds
    if rest.contains("--seeds") {
        let parsed = (option("--seeds", in: rest) ?? "").split(separator: ",").compactMap { UInt64($0) }
        guard !parsed.isEmpty, parsed.count == (option("--seeds", in: rest) ?? "").split(separator: ",").count else { fail("--seeds needs whole numbers separated by commas, e.g. --seeds 201,202,203,204") }
        seeds = parsed
    }
    var hz = 20
    if rest.contains("--hz") {
        guard let text = option("--hz", in: rest), let value = Int(text), [10, 15, 20, 30, 60].contains(value) else { fail("--hz is the detector rate: 10, 15, 20, 30 or 60") }
        hz = value
    }
    let rows = HandScorer.run(seeds: seeds, detectorHz: hz)
    if let path = option("--json", in: rest) {
        try HandScorer.json(rows).write(toFile: path, atomically: true, encoding: .utf8)
        print("wrote \(path)")
    } else if let path = option("--against", in: rest) {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8), let before = HandScorer.parse(text) else { fail("--against needs a file made by heldout --json") }
        let result = HandScorer.compare(baseline: before, current: rows)
        // Every metric that moved by more than 1% (and is gated), so an improvement is visible as well as a regression.
        for row in rows.sorted(by: { $0.key < $1.key }) {
            guard let was = before[row.key] else { continue }
            for (metric, now) in row.metrics.sorted(by: { $0.key < $1.key }) where HandEval.direction[metric] != nil {
                guard let old = was[metric], abs(now - old) > max(abs(old) * 0.01, 1e-4) else { continue }
                print("  \(row.key)  \(metric): \(String(format: "%.3f", old)) -> \(String(format: "%.3f", now))")
            }
        }
        for r in result.regressions { print("REGRESSION \(r.row) \(r.metric): \(r.was) -> \(r.now)") }
        for m in result.missing { print("MISSING \(m)") }
        print(result.regressions.isEmpty && result.missing.isEmpty ? "no regression on held-out seeds" : "\(result.regressions.count) regression(s) on held-out seeds")
        exit(result.regressions.isEmpty && result.missing.isEmpty ? 0 : 1)
    } else {
        table(rows)
    }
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
case "run":
    table(HandScorer.run())
default:
    fail("unknown command \"\(command)\"\n" + usage)
}
