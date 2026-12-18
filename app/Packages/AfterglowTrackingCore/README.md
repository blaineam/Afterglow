# AfterglowTrackingCore

The hand tracker's pure core, with no Vision, ARKit, Metal or clock (it imports only Foundation and simd; a test enforces it): `HandSolver` (detector results in, tracked hands out), `HandGeometry`, `OneEuroFilter`, `PinchDetector`, the hands slice of the `afterglow-trace/1` format (`HandTrace`, `TraceEncoder`/`TraceReader`/`TraceWriter`), the device recorder's core (`TraceRecorder`, `TraceStore`), replay (`ReplayDriver`, `ReplayScore`) and the sim-fidelity statistics (`TraceStats`, `TraceFidelity`). `HandSim` is the seeded simulator and scorer; `handeval` is the command line. Plans: docs/plans/hand-tracking.md and simulation-loop.md. The owner's recording guide: docs/RECORDING.md.

Tests (warnings are errors; no Simulator):

```
zsh Tools/test_tracking_core.sh
# or: swift test -Xswiftc -warnings-as-errors --scratch-path ~/Library/Developer/Afterglow/core-build
```

## handeval

Through `zsh Tools/hand_score.sh <command>` (it makes relative trace paths absolute); an unknown command prints this list and exits 2.

| command | what |
|---|---|
| `run` | the scorer's table (also with no command) |
| `heldout [--json f \| --against f]` | the table on seeds the baseline never saw; save every metric, or list what moved against a saved run (exit 1 on a regression) |
| `list` | the simulator's scenarios |
| `baseline <file>` / `check <file>` | write the baseline / exit 1 if a gated metric is over 5% worse |
| `stats <trace...>` | fidelity statistics of recorded or exported traces |
| `replay <trace...> [--score]` | replay through the solver and check the recorded output; give a session's parts in order. Exit 1: a difference or a non-deterministic replay; 3: nothing comparable |
| `export <scenario> <out.jsonl> [--seed N] [--no-lidar]` | a sim run as a trace, with ground truth and labels |
| `fit <real traces...> --against sim [--seed N]` | the M1b sim-vs-real gate: at least 6 of 8 statistics agree, on at least 120 s, 10 labelled pinch starts and 15 stationary windows |
| `help` | the list |

Traces hold landmarks, poses and numbers only: no pixels, and no real recordings are committed.
