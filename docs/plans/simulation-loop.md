# Simulation loop for hand and 6DoF tracking

Status: plan, 2026-12-16. Nothing here is built. Afterglow XR stays open source (AGPL-3.0-or-later) and free; this plan has no monetization design.

## 1. Goal

Improve hand tracking and 6DoF tracking by changing code and scoring it against ground truth in minutes, with no phone, so that in-person QA shrinks to feel, hardware and taste. Concretely:

1. The REAL tracking code (hand fusion, pose prediction, later a 6DoF estimator) runs on recorded or synthetic input, deterministically, faster than real time.
2. A metrics JSON per run and regression gates in Soren and CI.
3. Runs without the iOS Simulator, a camera or ARKit, on the host (plain `swift test`), in the Hank/Soren soren27 guest, and in CI.
4. Keeps an Android port possible: platform-free core, platform-neutral record format.

## 2. Current state (verified by reading code, nothing run)

- `app/Afterglow/Hands/HandTracker.swift` is 707 lines. `process()` (about line 221) does Vision decode, slot assignment, impossible-pose rejection, palm fit, depth-taught palm size, One Euro filtering and pinch gating in one function. It has no tests. Only HandGeometry, PinchDetector and OneEuroFilter are tested (9 tests in HandGeometryTests, 1 in HeadSmootherTests; about 45 tests total in 8 files).
- Verified defects: `hands(at:)` (line 172) mutates `slot.state = nil` and `lostAt` inside a getter, so output depends on poll timing. `indexBent` is hard-coded `true` (line 534) with a dead `_ = Self.maxStraightCurl` (line 535). `HandImage.sceneDepth` is a concrete `ARDepthData?` (`Tracking/CameraSource.swift` line 32), which cannot be built synthetically; the depth readers only use its CVPixelBuffer.
- Not re-verified by me but reported by the code reader: fusion reads `frame.timestamp` not wall time; `ARController.session(_:didUpdate:)` is hard-wired to ARFrame; `PosePredictor` samples are private and fed only by CoreMotion; the `fakehand` action bypasses HandTracker; no sensor-input recorder exists; no tool parses the `[Hands]`, `[Pose]`, `[AR]`, `[Pinch]` session-log lines.
- Numbers on record: Vision hand pose 5 to 8 ms per image; 20 Hz default (1 to 60); field of view about 68 x 42 degrees; ultra-wide about 106 degrees; result latency about 165 ms (Unity-era, NOT re-measured natively); pinch close 2 cm, open 4.5 cm, 3 results each way; grace 0.6 s (2.0 s when overlapping the other hand); palm size learned 4 to 7.5 cm at 0.5% per result; impossible-pose gates (span 40%, bones 60% over more than 4, joint jump 25 cm); prediction clamp 0.1 s, gyro extrapolation cap 0.15 s. These are phone-tuned and are the regression baselines.
- Platform facts: ARKit exposes only the wide camera; opening the ultra-wide through AVFoundation interrupted ARKit (measured 2026-11-06); ultra-wide in 3DoF gave 10 images/s with hands at 30 Hz and 60/s at 20 Hz. The iOS Simulator has no ARKit, CoreMotion or camera.
- Soren: `soren.config.mjs` suites `unit` (xcodebuild-test on a Simulator), `languages` and `watch-link` boot Simulators; `~/.soren/vm.json` has `simulators: true, macos: true` for soren27. Where `soren run Afterglow` actually executes these is UNVERIFIED (the qa-vm README could not be located from here). The new work must not depend on the answer: it is simulator-free.

## 3. Decision and why

Winner: proposal 1 (pragmatic, layered), with three grafts.

Scoring (1 to 5, higher is better):

| | Benefit per effort | Risk | Reuse of real code | Testable without owner | Licence and portability |
|---|---|---|---|---|---|
| P1 pragmatic Swift core | 5 | 4 | 5 (pure move of existing code) | 5 | 4 |
| P2 Rust rewrite, in-house VIO, in-house detector | 3 (big wins 6+ months out) | 2 (rewrites phone-tuned code, three research projects) | 2 (Swift demoted to oracle) | 4 | 5 |
| P3 risk-first with kill criteria | 4 | 5 | 5 | 5 | 4 |

Why P1 as the base: about 80% of the hand-quality levers the owner feels (jitter, dropout recovery, ID swaps, pinch onset, grace, edge re-entry) live in fusion, which needs only landmarks. Extraction is a move, not a rewrite, and a Swift core already runs on iOS, macOS, Linux and (later) Android through Swift-on-Android.

Grafted from P3: the kill criteria and the "transfer check" (synthetic must reproduce real-session statistics before sim-tuning is trusted); the gate mutation check (a deliberately broken parameter must turn gates red); the M0 spike on where suites execute; the 6DoF go/no-go spikes.

Grafted from P2: the AGR-style record format kept EuRoC/ASL-compatible, a held-out seed set against overfitting, `--accept` baseline ratcheting with a changelog reason, and a conditional (not committed) in-house detector idea.

Rejected for now: the Rust port (P2). It doubles the maintenance surface and risks losing tuned behaviour before a single tuning win lands. Revisit only if an Android port is actually demanded; Swift-on-Android or a documented re-port against the same golden traces is the cheaper first path. An in-house VIO and in-house hand model are research projects and stay behind go/no-go gates.

## 4. Architecture

### 4.1 Package: `app/Packages/AfterglowTrackingCore` (SwiftPM)

Foundation only plus a small own vector/matrix shim (Apple `simd` does not exist on Linux, so Linux build is unverified and a stretch goal, not an exit criterion). No ARKit, Vision, CoreMotion, Metal or AVFoundation imports. Builds on the host and in the guest. This is THE shared package: hand-tracking.md's `HandSolver` is this plan's `HandFusion`; one extraction, one name (`HandSolver`).

- Moved unchanged: HandGeometry, OneEuroFilter, PinchDetector, HeadSmoother and their existing tests.
- `HandFusion`: the fuse half of `process()` taking `RawHandObservation { landmarksPx[21], conf[21], chirality, chiralityConf }` and `FrameMeta { t, intrinsics, cameraTransform, width, height, depth: DepthGrid? }`. Synchronous `ingest`, injected clock, no wall time. `hands(at:)` becomes a pure query; the expiry (`slot.state = nil`, `lostAt`) moves into `ingest` plus an explicit `advance(to:)`. Same constants in the extraction commit.
- `DepthGrid`: plain struct (width, height, [Float], optional confidence) replacing `ARDepthData`; `sampleDepth` and `nearestDepth` read it.
- `PosePredictorCore`: ring buffer, `ingest(MotionSample)`, `ingestPose`, predict, self-scoring rms, resettable heading.
- `Replay`: reader/writer for the trace format, `ReplayDriver` with an injected clock.
- `Sim`: scripted hand scenarios producing ground-truth 21 joints; `PinholeCamera` and a fisheye camera (Kannala-Brandt or double-sphere) with wide (68 x 42) and ultra-wide (about 106) parameters; `ObservationNoiseModel` (per-joint pixel noise scaled by distance and edge proximity, tip confidence drop, dropout bursts, chirality flips, edge-of-frame guesses, flat-shape collapse near 15 cm, frame rate jitter, result latency); seeded SplitMix64 PRNG; B-spline camera trajectories and a simple IMU generator (bias, noise).
- `Metrics`: pure functions with hand-computed fixtures.
- Executable `tracksim run|score|sweep` for scenario files and sweeps.

The synthetic hand is our own 21-joint kinematic skeleton using HandGeometry bone lengths. No MANO, NIMBLE or dataset-derived models.

### 4.2 App adapters (thin)

- `VisionHandDetector: HandLandmarkSource` holds the Vision request and Core Image fallback; `HandTracker` keeps its async busy/rate gate and calls `HandFusion.ingest`.
- `Tracking/TrackingFrame.swift` (timestamp, camera transform, intrinsics, tracking state, pixel buffer, DepthGrid). `ARController.session(_:didUpdate:)` builds it and calls `ingest(_:)`. `PosePredictor`'s CoreMotion callback calls `ingest(MotionSample)`.
- Later: `ReplaySource` and `SyntheticSource` as `CameraSource` implementations selected in `Renderer.makeSource` (about line 191) by a launch option, so the whole app can run on a scripted stream (this is what `fakehand` cannot do, since it bypasses tracking).
- On-device recorder (`trackrec` action verb, opt-in, no images by default).

### 4.3 Trace format `afterglow-trace/1`

EuRoC/ASL-style directory so public sets and evo can read it: `manifest.json` (version, device, camera model and intrinsics, rates, seed, commit), `imu0/data.csv`, `pose0/data.csv` (ARKit or ultra-wide attitude or estimator, tracking state, source tag), `hands0/detector.jsonl` (per frame raw landmarks px, confidences, chirality), optional `cam0/` and `depth0/`, and `gt/` (synthetic only: joints in world metres, per-hand id, true pinch state, true camera pose). Golden fixtures are landmarks-only, under 2 MB, no images, reviewed for personal content. Large third-party data is download-on-demand and gitignored.

As built (2026-12-18): both slices are JSON lines, not the directory layout. The hands slice is in `app/Packages/AfterglowTrackingCore`; the `vio` slice (IMU, feature frames, ground truth, thermal and cost events, no rates or time offset in the header) is in `core/vio`, documented in `core/vio/README.md`.

### 4.4 Tools

- `Tools/track_metrics.py` (stdlib only): parses `[Hands]`, `[Pose]`, `[AR]`, `[Pinch]` lines of `session.log` into metrics JSON. Gives a baseline from existing phone logs on day one, with no app change.
- `Tools/track_gate.py`: compares metrics JSON to `baselines/*.json` with per-metric tolerance; nonzero exit on regression; prints a diff table. Both added to the CI `py_compile` step.

### 4.5 Metrics (ours; the literature has no pinch or jitter standard)

World-frame MPJPE and PA-MPJPE (cm); tracking-loss rate and median/p95 hand-lost duration; slot and handedness swaps per minute; jitter (RMS second difference at rest); end-to-end lag by cross-correlation; pinch precision, recall, F1 matched within +/-80 ms of the ground-truth thumb-index threshold crossing, onset and release latency p50/p95, false pinches per minute; edge re-acquisition time; prediction rms (deg) at 50, 100, 150 ms vs unpredicted; 6DoF ATE (Umeyama), RPE at 1 s, loss events; ms per frame (relative-to-baseline with a generous ratio, since guest timing is noisy); hand-coverage fraction (hand inside FOV, 68 x 42 vs about 106).

## 5. Milestones and exit criteria

All thresholds below are proposals and are re-set once M3 gives a measured baseline.

- **M0 (2 days) Venue and determinism spike.** Establish where `soren run Afterglow` runs `unit`, `languages`, `watch-link`. Run a hello SwiftPM `swift test` on the host and via a Soren `cmd` suite in soren27 or a Hank node. Exit: written answer plus timings. Fallback: if no guest runs `swift test`, the core suite runs in GitHub Actions and plain `swift test` on the host (allowed).
- **M1 (days 1 to 3, parallel) Baseline from existing logs.** `track_metrics.py` plus a committed 50-line log fixture and a unit test. Exit: runs on at least 3 real owner `session.log` files, stable JSON, `py_compile` green in CI.
- **M2 (week 1) Package with the already-pure code.** Move HandGeometry, OneEuroFilter, PinchDetector, HeadSmoother. Exit: `swift test` passes on the host with no Simulator; the 10 existing tests pass unchanged; the app builds with warnings as errors in `ci.yml`.
- **M3 (weeks 1 to 2) Characterization, then extraction.** First add the opt-in `trackrec` tap recording raw Vision output plus fused output, capture 3 to 5 short owner sessions (reach, pinch x10, two-hand crossing, edge exit, low light), commit 2 small landmark-only goldens. Then extract `HandFusion`, `DepthGrid`, pure `hands(at:)`. Exit: replay matches the golden fused stream within 1e-4 m on every joint and frame (or each difference is explained and accepted); `hands(at:)` polled at 30/60/120 Hz and 1 kHz returns identical results; same run twice is bit-identical; at least 25 new tests (slot assignment, grace 0.6 s and 2.0 s, impossible-pose gates, palm bounds 4 to 7.5 cm, pinch hysteresis and gating, finite output under NaN and zero confidence); fusion line coverage at least 80%.
- **M4 (weeks 2 to 3) Synthetic scenarios, noise model v0, metrics, gate.** At least 12 seeded scenarios (static reach, slow and fast sweep, pinch series, jitter at rest, pinch while moving, two-hand cross, edge exit and re-entry, occlusion, 15 cm, 80 cm, 10 Hz ultra-wide, high lag). Exit: whole suite under 60 s on one core; bit-identical across two runs on one platform (tolerance-based across platforms); `tracking-metrics.json` emitted; baselines committed; a mutation check (for example One Euro beta 8 to 1, pinch frames 3 to 6, pinch threshold doubled) turns at least 4 gates red.
- **M5 (weeks 3 to 4) Calibration and the transfer check.** Fit noise, dropout and flip parameters from recorded `detector.jsonl`. Exit: synthetic scenarios with the fitted model reproduce the real sessions' `[Hands]` statistics (hands lost rate, impossible-pose drops per minute, pinches per minute, edge-on fraction, jitter) within 15%. KILL: if this fails twice after refit, stop tuning by sim, keep the harness as a regression gate only, and report that.
- **M6 (week 4) Soren and CI wiring.** Add a simulator-free `tracking` cmd suite (`remote: true` where Linux-compatible) and a `swift test` CI job (macOS and Linux). Add to `release.requireGreen` only after 10 consecutive green runs with zero flakes. Metrics JSON uploaded as a CI artifact. Baseline changes only via an explicit accept commit with a one-line changelog reason.
- **M7 (weeks 4 to 7) Hand-quality loop.** Seeded parameter sweeps (One Euro cutoffs, grace times, slot radius, palm learning rate, pinch hysteresis, extrapolation gain and horizon against the latency path) on training seeds, scored on held-out seeds and on the real traces. Remove dead `indexBent`. Candidate upgrades judged by the sim: constant-velocity or IMM bridge over dropouts, IMU-compensated hand prediction, bone-length priors for two-hand disambiguation. Exit versus M4 and real-trace baselines: tracking-loss rate down at least 30%, jitter down at least 30% at equal latency, pinch F1 at least 0.95 with at most 1 false pinch per minute, pinch onset p95 down at least 50 ms, zero slot swaps over 1000 two-hand scenarios, no gated metric worse; then ONE owner session (about 20 min) shows the same direction in `[Hands]` log metrics.
- **M8 (weeks 4 to 7, parallel) Pose seam.** `TrackingFrame`, `PosePredictorCore.ingest`, synthetic IMU. Exit: prediction rms on synthetic head motion matches an analytic bound; replay of a recorded ARKit plus IMU session reproduces the live `[AR]` prediction rms within 5%; a 10-minute phone smoke checklist passes (this touches the live 6DoF path).
- **M9 (weeks 6 to 8) Scripted-stream app run in the guest.** `ReplaySource` and `SyntheticSource` with launch option `AFTERGLOW_TRACKSRC`. Exit: app boots in soren27, a scripted pinch changes real UI or game state, and `session.log` shows real HandFusion output (not `fakehand`). Numbers only, no pixel compare (guest has software graphics). Conditional on M0 confirming a working simulator or macOS run path in the guest.
- **M10 (weeks 6 to 10, parallel, research) 6DoF reference baseline.** Linux lane: convert recordings and public sequences to the EuRoC layout; run a reference VIO (OpenVINS GPL-3 or Basalt BSD-3 as separate CLI processes, never linked) and evo or ov_eval for ATE and RPE. Exit: ATE/RPE table on at least 3 public sequences and 2 own ultra-wide plus IMU recordings; hand-coverage metric quantifying the ultra-wide range gain (68 x 42 vs about 106 degrees); a written go/no-go on a custom estimator.
- **M11 (conditional on M10 go) Ultra-wide 6DoF estimator. Superseded: implemented as a C++17 core by own-6dof-tracker.md (its M0-M7); this M10/M11 are that plan's M0/M3, keep one milestone set.** Behind `CameraSource` with `degreesOfFreedom = 6`, written clean-room from published papers. Stage A: gyro-corrected attitude plus feature tracks (heading drift under 1 deg/min static). Stage B: tightly coupled EKF/MSCKF-style with a fisheye model. Exit: ATE at most 5% of path length on synthetic fisheye and at most 10% on an EuRoC subset, at most 8 ms per frame; then a phone run holding up with the ultra-wide open and ARKit not running; within 3 cm RMS of ARKit over 10 s indoor windows. ARKit stays the default until the estimator wins on the metrics. KILL: if stage B misses these, keep ARKit for 6DoF and the ultra-wide as 3DoF plus hand camera.
- **M12 (optional, 3 days) Rendered-image detector tier.** CPU-render the skeleton, run real Vision in the macOS guest. Exit: Vision detects at least 80% of frames with landmark error under 15 px, else drop. Never a PR gate.
- **M13 (demand-gated) Port readiness.** Publish the trace format and a language-neutral runner contract (input trace in, output jsonl out) so an Android implementation can pass the same goldens. Android detector candidate is MediaPipe (licence unverified).

## 6. Automated test strategy

Principles: deterministic, fast, hermetic, numbers not pixels. No simulator, emulator or UI on the owner's host Mac; plain compiles and unit tests on the host are fine. One heavy lane at a time; check ListAgents and message before any gate. No network, hardware or audio in tests; datasets missing means skip, not fail.

1. Unit tests (host, guest, CI; seconds): math, HandFusion rules, PosePredictorCore, trace round-trip and malformed input, camera model project/unproject round trip, metric functions on hand-built fixtures.
2. Golden replay of real landmark traces (1e-4 m tolerance, explicit golden-update commit with reason).
3. Determinism: same seed twice bit-identical on one platform; poll-rate independence; no wall clock, no threads.
4. Property tests (seeded): no teleport beyond N cm per frame, at most 2 slots, palm size within 4 to 7.5 cm, no pinch while lost, grace honoured, finite output on NaN input.
5. Synthetic scenario suite with ground truth and per-metric tolerances taken from measured spread; PR subset about 200 seeds, nightly 2000 plus held-out.
6. Gate mutation tests (injected defects must turn gates red).
7. Transfer check (M5) rerun whenever the noise model or fusion constants change.
8. 6DoF offline in a Linux lane (`cmd`, `remote: true`): synthetic trajectories in-repo; public sequences downloaded at run time, never committed.
9. Soren: `tracking` (PR-fast) and `tracking-nightly` suites; CI adds `swift test` with warnings as errors.
10. Cross-platform float differences: tolerance-based compare across platforms; exact only within one platform; fixed iteration order.

Rule conflict to resolve at M0: `unit`, `languages` and `watch-link` boot Simulators and may run on the host. This plan does not touch them and adds none. Whether to move them into the guest is an owner or tooling decision.

## 7. Risks and kill criteria

- Refactor regresses phone-tuned behaviour (no tests today). Characterize first, extraction commit changes no constants, golden match before any tuning.
- Sim-to-real gap: optimising against our own noise model. Fit from real recordings, transfer check (M5, kill after two failed refits), held-out seeds and real traces, treat sim gains as hypotheses until one phone round confirms.
- Overfitting constants to the generator: cap changes per milestone, refresh the noise model from new recordings.
- Live 6DoF path changes (ARController, PosePredictor) verifiable only on a phone: thin adapters, gate on logged `[AR]` rms before and after, smoke checklist.
- Vision on macOS or in the guest may behave differently or fail on rendered hands: core never depends on it at test time (detector output is replayed); M12 is optional.
- 6DoF on the ultra-wide is research-grade (rolling shutter, exposure, gyro-camera sync, no depth, 10 images/s under hand load, ARKit cannot run alongside it). Go/no-go at M10 and kill at M11; ARKit remains default.
- ARKit pose as pseudo ground truth has its own drift and scale error; a second pass on the wide camera is needed for comparisons, and public datasets and a printed fiducial board help.
- Licences: MANO, InterHand2.6M, DexYCB, FreiHAND and UZH Multi-FoV are non-commercial and must not be committed or shipped; MANO-derived synthetic data is likely a derivative (our inference). EuRoC licence unverified. TUM VI (CC BY 4.0) and Monado (CC BY 4.0) as cited on their pages. GPL tools (evo, OpenVINS, BlenderProc) only as separate CLI processes in CI; no linking or copying into the AGPL app; I did not check AGPL/GPL compatibility of combined code. Credit datasets and tools in docs, generically; no third-party site names anywhere in the repo, tests or commit messages.
- Privacy: golden traces are landmarks and poses only; images never committed; review before commit.
- Flaky gates erode trust: pure CPU, seeded, tolerance from measured spread, 10-run flake check before `requireGreen`.
- The 165 ms latency figure is Unity-era; the first native measurement is a phone task and no latency gate exists until it does.

## 8. What needs a real phone (kept small)

- 3 to 5 short recording sessions at M3 (about 15 min each), refreshed rarely.
- One roughly 10 to 20 min confirmation session per tuning milestone (M7), reading the `[Hands]` log metrics.
- A 10-minute smoke checklist after the pose seam lands (M8).
- Native latency measurement (photon to display; needs a high-speed camera or screen-flash test).
- Ultra-wide plus IMU recordings for M10, and ultra-wide frame rate under hand load.
- Feel, comfort, thermal behaviour, real exposure and rolling shutter, Neural Engine timing, and the 6DoF phone acceptance in M11.

## 9. Dependencies on the other efforts

- **Hands effort (reliability work):** consumes this loop. Every hand change should be scored by M4 metrics and land after M3. The hands effort owns the algorithm changes (Kalman/IMM bridge, ultra-wide hand camera); this plan owns the harness and gates. Do not start tuning before the M3 goldens exist.
- **Sim effort (this plan) vs tracker effort (6DoF):** the 6DoF estimator must implement `CameraSource` (`degreesOfFreedom = 6`) and consume `TrackingFrame` plus IMU from M8; it is scored by the same trace format and ATE/RPE tooling (M10, M11). The ultra-wide path is also what extends hand range.
- **Streaming and 2D play (Moonlight or MFi forwarding) and the upstream video-fix credit:** independent. Nothing here blocks them. If streaming adds a video decode path, it should expose frames through the same `TrackingFrame` or `CameraSource` seam only if tracking reads it; otherwise no coupling.
- **Soren/Hank:** needs the M0 answer, a `tracking` cmd suite, and (for M9) a working run path in soren27.

## 10. Decisions only the owner can make

1. Approve recording sessions of your own hands for the golden corpus (landmarks and poses only; confirm that is acceptable to commit to a public repo), and when you can give the 3 to 5 short sessions.
2. Whether the existing Simulator suites (`unit`, `languages`, `watch-link`) should be moved into the Hank guest, given the no-simulator-on-host rule.
3. Go or no-go on a custom ultra-wide estimator after M10, versus keeping ARKit for pose and the ultra-wide only as a hand and 3DoF camera. Note that opening the ultra-wide stops ARKit, so range gains for hands cost ARKit's depth and tuning.
4. Whether Android is a real goal now (justifies M13 and a Swift-on-Android spike) or stays only a "do not preclude" constraint. A Rust rewrite is not recommended unless it is.
5. Whether download-on-demand, non-redistributed research datasets (evaluation only, cited) are acceptable for nightly 6DoF scoring, given the owner's open-source intent and the non-commercial licences.
6. Which public acknowledgements to publish for datasets and tools (credit, no site names).
