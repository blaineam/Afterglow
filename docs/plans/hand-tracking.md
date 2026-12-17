# Hand tracking reliability, and the ultra-wide pose lane

Status: plan, 2026-12-16. Project stays open source (AGPL-3.0-or-later) and free. No monetisation design here.

## 1. Goal

Make hand tracking far more reliable and prove it with numbers instead of in-person trials: fewer drops, less jitter, fewer false and missed pinches, lower latency, correct handling of clasped/overlapping hands, better edge-of-view behaviour, and no thermal collapse. A parallel lane investigates 6DoF on the ultra-wide camera without ARKit, so hand range is wider and an Android port becomes possible later if demand shows up. Success is defined by a deterministic scoreboard (synthetic plus replayed real traces), and in-person QA shrinks to feel, hardware and taste.

## 2. Current state (read from code; nothing built or run for this plan)

Pipeline: `app/Afterglow/Hands/HandTracker.swift` runs Vision hand pose (2 hands, 21 joints) on the full ARKit or ultra-wide frame, lifts joints as a flat hand at a learned palm size, optionally overrides depth with LiDAR, filters with One Euro per joint, extrapolates, and runs a distance-hysteresis pinch detector (`Hands/PinchDetector.swift`).

Verified in source this session:
- `HandTracker.swift` L534-535: `let indexBent = true` and `_ = Self.maxStraightCurl` (dead gate). L61 `pinchStartResults = 3`. L31 grace 0.6 s, L35 overlap hold 2.0 s, L119 return window 5.0 s.
- `Renderer.swift` L890-892: WebXR session sets `pinchStartResults = 4` and `handHzLive = min(handHzLive, 20)`. Note this is a cap, and 20 is also the default, so it never raises the rate.
- `afterglow-webxr.js` L669-670: `if (seen[handed]) continue;` silently drops a second hand reported on the same side.
- `soren.config.mjs`: `unit` is an `xcodebuild-test` suite on a named Simulator; other suites are `cmd` type. A host-runnable `cmd` suite fits the existing pattern.
- No `app/Packages` directory and no `docs/plans` existed.

Taken from the code review and KNOWN_ISSUES.md, not re-measured by me:
- Rate: default 20 Hz, camera 60 fps, so at most 1 frame in 3 is used. The frame chosen is the first past the interval, not the freshest.
- Latency: ~165 ms is a Unity/MediaPipe-era figure. No end-to-end number exists for the native Vision path. Vision cost 5-8 ms per image is a doc claim.
- Field of view: ~68 x 42 deg (wide). Ultra-wide is 106 deg in `UltraWideController` comments and ~120 deg in an `ARController` comment; unresolved.
- Pinch: close under 2.0 cm for 3 results (4 in WebXR), open over 4.5 cm for 3 results. Class doc still says 2.5 cm. Distance is metres from a flat single-depth hand; palm size 5.5 cm default, clamped 4-7.5 cm (about +/-35%), learned only from LiDAR at 0.3-0.6 m. In 3DoF WebXR there is no depth, so the thresholds are effectively uncalibrated and the edge-on guard is inactive.
- Matching is greedy by observation order and ignores handedness; handedness blends at 0.1 per result (~7 results to flip). Overlap hold can keep a pinch latched for up to 2 s.
- Two smoothing stages (Swift beta 8, JS beta 0.8), prediction capped at 0.15 s x 0.8.
- No hand thermal policy; no ROI/crop; Vision always given `.up`.
- Tests: 9 hand-related XCTests (`AfterglowTests/HandGeometryTests.swift`) of 45 total, covering only leaf maths. Slot matcher, gates, grace, overlap, handedness, depth sampling: zero tests. No recorder, replay or ground truth.
- Platform facts: ARKit on iPhone exposes only the wide camera; opening the ultra-wide through AVFoundation interrupts ARKit; the iOS Simulator has no camera or ARKit.

## 3. Decision and why

Three proposals were scored (1 = pragmatic, 2 = ambitious own-stack, 3 = risk-first).

| Criterion | P1 pragmatic | P2 own detector + VIO + Rust core | P3 risk-first |
|---|---|---|---|
| Measurable benefit soon | High (M2 by week 3) | Medium (ML payoff months out) | High |
| Risk | Low, but trusts the sim | Very high (3 research programs, one maintainer) | Lowest: gates sim on real data |
| Reuse of existing code | High | Medium (new language, new rig) | High |
| Testable without owner's hands | Good, but no sim-to-real check | Good in principle | Best: fidelity gate plus trace replay |
| Licence / portability | Clean | Clean, adds Rust toolchain | Clean, Linux build proves portability |

Winner: P3's structure (measurement spine, sim-fidelity gate, kill criteria, trace recorder, bug-to-scenario rule), with P1's order of fixes and tier split, and these grafts from P2: scale-free pinch with time-based debounce, the `.agrec`-style idea of one format for sim and device (kept as HandTrace, landmarks only), crop-and-track as an experiment inside the detector spike, and an asset-provenance rule file. Rejected for now: a custom-trained detector (P2 M4), a Rust or C++ core for hands, and any Kotlin port before demand exists. Reason: the largest reliability gains come from fixing the solver (pinch input, association, scheduling, filtering, overlap), which needs no ML, and nothing is provable until the solver is extractable and scorable.

Why not trust the sim alone: the owner's goal of far less in-person QA depends on the sim predicting reality. A clean sim certifies regressions. So a fidelity gate (M1) is a hard prerequisite for tuning.

## 4. Architecture

Language: Swift for the hands solver, in the shared local package `app/Packages/AfterglowTrackingCore` (one package for hands, pose seam, trace I/O and metrics; see README.md in this folder; the sim plan owns the package, `HandSolver` here is the same thing the sim plan calls `HandFusion`), free of Vision, ARKit, AVFoundation, UIKit and CVPixelBuffer, injected time, no wall-clock reads. Plain `swift test` on the host (no Simulator). Unverified: whether it also builds on Linux. `simd` is Apple-only (the sim plan's claim that its package builds on Linux with simd is wrong), so Linux needs a small own vector type or swift-numerics; treat Linux as a stretch goal, not an exit criterion until proven.

Modules:
1. Types: `RawHand` (21 px landmarks, per-joint confidence, chirality, hand confidence), `FrameContext` (timestamp, intrinsics, a camera model tag so the ultra-wide's distortion can be handled, image size, cameraToWorld at image time, optional `DepthGrid` that may be absent, as it will be on the ultra-wide source), `TrackedHandState` (existing output contract, unchanged; consumed by Renderer, Browser, GameHost, WindowManager, HandOverlay).
2. `HandSolver`: lifted verbatim from `process()` after the `seen:[Seen]` step (slot match, wrist put-back, gates, fit, depth, openness, filters, handedness, grace/overlap, prediction). `HandGeometry`, `OneEuroFilter`, `PinchDetector` move in unchanged first.
3. `HandDetector` protocol (frame in, `[RawHand]` out): `VisionDetector` (app target), `ReplayDetector`, `SyntheticDetector`; later optional detectors.
4. `HandTracker` becomes a thin adapter: scheduling, Vision call, depth closure.
5. `HandSim` (host-only tool, never shipped): self-authored articulated 21-joint rig from the existing `HandGeometry` skeleton with per-subject bone lengths (no MANO), scripted motions, wide and ultra-wide projectors (ultra-wide FOV parametrised), head trajectory generator, Vision-like error model (jitter spectrum, fingertip guessing, dropout bursts, chirality flips, one observation for two hands, delay jitter, depth time offset). Seeded RNG, fixed dt.
6. `HandEval`: metrics and baseline diff. Metrics: joint error mm (p50/p95/p99), static jitter RMS, continuity and reacquire time, slot swaps per 100 crossings, handedness-correct fraction, pinch precision/recall/F1, onset and release latency, false pinches per minute, stuck-pinch seconds, glass-to-state latency.
7. `HandTrace` is the hands slice of `afterglow-trace/1` (defined in simulation-loop.md; do not invent a second format): JSONL, header line plus one line per frame: capture time, arrival time, pose, intrinsics, image size, hands (landmarks, confidence, chirality), depth samples, optional ground truth, optional owner pinch label, thermal state, source. No pixels, ever. Same format is sim output and device recorder output.
8. Device recorder (off by default, launch option and Settings toggle), with a volume-button or key press as the owner's pinch self-label.
9. Pinch v2: input becomes tip distance over palm span in pixels (foreshortening-corrected), hysteresis kept, debounce in milliseconds not result counts, metric distance only as a secondary check. Dead code (`indexBent`, tip depth-gap, `tipGaps`, `levelResults`) deleted only after an ablation shows it inert.
10. `HandBudget`: pure function of thermal state and measured Vision cost, choosing rate and detector mode.
11. Bridge fixes in `afterglow-webxr.js`: remove the second One Euro stage (flagged), stop dropping a same-side second hand by sending slot id plus handedness.

Live data flow: camera frame, newest-frame mailbox (replace, not rate-gate), detector, `[RawHand]`, `HandSolver`, `TrackedHandState`, existing consumers. Sim/CI flow: `HandSim` or recorded trace, `ReplayDetector`/`SyntheticDetector`, `HandSolver`, `HandEval`, metrics JSON, diff against committed `baseline.json` with `thresholds.json`.

Pose lane (separate): `PoseSource` protocol (ARKit, CoreMotion attitude, later VIO) behind the existing `CameraSource` contract (`predictedCameraTransform`, `HandImage.cameraTransform`). Stage 0 improves today's 3DoF ultra-wide path (camera-to-IMU time offset estimate, interpolation at image time, clear slot state on source switch). Stage 1 is a C++17 visual-inertial core (so Android could reuse it), validated first on a deterministic software-rendered sim with a simulated IMU. Stage 2 is real ultra-wide plus IMU recordings replayed offline.

## 5. Milestones and exit criteria

**M0 status (2026-12-16): extracted, in review of the exit list.** `app/Packages/AfterglowTrackingCore` holds `HandSolver` (the body of `HandTracker.process` after detection, moved verbatim: the only differences are logging through an injected closure, depth read through a `DepthGrid` protocol, and the frame's fields passed in a `FrameContext`), `HandGeometry`, `OneEuroFilter`, `PinchDetector` and `TrackedHandState`. `HandTracker` is now the Vision adapter (scheduling, Vision, observation to `RawHand`, ARKit depth to `DepthGrid`). 51 package tests (about 40 hand tests; was 9) run in 0.06 s with `zsh Tools/test_tracking_core.sh` (Soren suite `tracking-core`), warnings as errors; `HandSolver` line coverage 96%; a test fails if the package imports anything but Foundation and simd or reads a clock. Not done from the exit list: the old-vs-new golden at 1e-6 m (the old code needs Vision to run, so the move was checked by diffing the two bodies instead; the new code's behaviour is pinned by the characterisation tests, and a recorded-trace A/B waits for the recorder), and the pause/resume hook for streaming. Findings while characterising: a fresh slot's `lostAt` was -1, so with timestamps under 4 s the first hand counted as a returning one (no effect on ARKit's large timestamps, but a replayed trace from t=0 would; now -infinity, the one deliberate change); the impossible-pose rule only looks 0.1 s back, so at the default 20 Hz it can drop one result, not the three its constant suggests.

**M1 status (2026-12-16): scorer built; call it direction-only.** `HandSim` (rig, detector model, 15 scenarios, metrics) and `handeval` live in the same package. `zsh Tools/hand_score.sh` prints the table, `check` (Soren suite `hands-scorer`, about 10 s) exits 1 when a gated metric is over its tolerance worse than `Baselines/hands-baseline.json`, `baseline` rewrites it, `heldout` runs seeds the baseline never saw (judge a tuned change there). Each row is a scenario with or without depth, averaged over 4 seeds x 3 subject sizes (0.88/1.0/1.12; palm about 6 cm at 1.0, the solver assumes 5.5). Run through an independent review, which found real problems, now fixed: a single subject size (the no-depth error was mostly 6.0 vs 5.5 cm), truth pinch taken from the solver's own thresholds (now contact: under 1.5 cm, open past 3 cm), a merge rule that removed a far hand on a box overlap (now palm centres within one palm span), no capture-to-result delay (now 80 ms, +-1 frame) or depth age and noise, white independent landmark noise (now a shared smooth shift) and independent chirality flips (now bursts), a thumb that changed length (now three fixed bones), lag measured from position bias (now velocity), jitter counted in motion (now only where the hand moves under 3 cm/s), and a release scored 0 ms when the hand was lost (now a miss).

What it reproduces today, pinned in `FailureModePinTests` so it cannot silently stop: the overlap hold latching a released pinch (about 1.7 s late, 1.2 s stuck), the edge-on (yaw) palm giving about 10 false pinches/min, the C-shaped hand giving about 15/min, WebXR's extra 50 ms to start a pinch (arithmetic, not a discovery), slot swaps when hands clasp (5-8), and a no-depth placement error several times the depth one. What it does **not** reproduce and must not be taken as evidence on: a pinch lost across leaving the picture (the detector model cannot lose a half-out hand), the crossing swap with depth, the web bridge dropping a second same-side hand (JavaScript), real chirality errors, and any timing that depends on real thermals. The pitch (fingers at the camera) edge-on case is handled by the guard, and is pinned so a fix for yaw keeps it.

Read the numbers with this in mind: the noise model is "optimistic detector v0", every constant a guess; absolute errors include the 80 ms pipeline delay; the pinch F1 ceiling today is about 0.85-0.9 because the debounce costs about 130 ms at 20 Hz, so the plan's 0.97 target is only reachable by cutting latency, not by better filtering; the baseline is for catching regressions and ranking changes, and only the fidelity gate (M1b: recorded phone traces vs the sim) can turn it into evidence about real hands.

Targets marked "initial" are proposals to revise once the baseline exists.

- M0 Characterise and extract (week 1-2). Package created, solver extracted with no behaviour change, characterisation tests for slot match (0.4-width gate, 5 s return), wrist put-back, 40%/60%/0.25 m gates and 3-reject accept, 0.6 s grace, 2 s overlap hold, handedness blend 0.1, pinch 3/4 start with 2.0/4.5 cm. Exit: package tests pass on the host in under 60 s; at least 30 hand tests (today 9); at least 80% line coverage on `HandSolver`; a grep test proves no Vision/ARKit/AVFoundation imports; golden equivalence of old vs extracted solver on a fixed 600-frame stream within 1e-6 m and identical pinch edges; existing 45 tests stay green in the guest. Fallback if extraction is not mechanical: keep `process()` and wrap it in an on-device golden test (loses automation; escalate).
- M1 Synthetic scorer and baseline (week 1-3, overlaps M0). Rig, at least 8 scenarios (pinch hold/drag, wave, edge exit, close-to-lens 15 cm, two-hand cross, clasp, edge-on palm, C-shape, hide-and-return, distance sweep 0.15-0.8 m), `baseline.json` of the current behaviour. Exit: one command, under 60 s, byte-identical across 3 runs; baseline reproduces at least 5 documented KNOWN_ISSUES failure modes (stuck pinch under overlap, slot swap on crossing, edge loss, WebXR onset latency, same-side hand drop, C-shape/edge-on false pinch). If the sim cannot reproduce a documented failure, it is not trustworthy and later work blocks.
- M1b Sim fidelity gate (week 3-4). Recorder ships; 5-10 owner sessions (about 30 min total). Noise model fitted from traces. Exit: at least 6 of 8 statistics agree between sim and real (landmark jitter PSD within 1.5x over 0.5-10 Hz, dropout run-length distribution, chirality flips per minute within 2x, tip distance at self-labelled pinch onset, delay distribution, and baseline proxy metrics within 25%). Fallback: sim becomes "direction only" and real-trace replay becomes the primary gate; list which categories still need in-person QA.
- M2 Fixes behind metrics (week 3-6), one change per PR, each must beat baseline on held-out seeds and not regress any other metric by more than 5% relative: (1) newest-frame mailbox and WebXR rate raised 20 to 30 within a measured cost budget; (2) min-cost slot assignment on predicted wrist plus handedness; (3) overlap hold keeps position but releases pinch within 0.5 s; (4) scale-free pinch with time-based debounce, validated in the no-depth 3DoF mode; (5) single smoothing stage, velocity from raw not smoothed palm; (6) `HandBudget` thermal governor, shipped in the same milestone as any rate increase; (7) evidence-weighted handedness plus same-side tie-break by spatial order; (8) dead code removal and doc fixes (2.5 vs 2.0 cm, LiftedShape). Initial targets: pinch F1 at least 0.97, false pinches at most 0.5/min, stuck-pinch 0 s over 200 overlap scenarios, 0 slot swaps over 200 crossing scenarios, WebXR onset latency at most 120 ms (about 200 ms now by count math), static jitter down at least 40%, p95 glass-to-state latency down at least 30%. Then one owner feel check.
- M3 Detector spike (week 3-5, five working days, parallel). Measure on the phone: Vision ms and dropped frames at 20/30/60 Hz at nominal and after 10 min of load; crop-and-track (ROI on previous hand, rotated retry); MediaPipe Hand Landmarker converted by us from Google's Apache-2.0 tflite to Core ML; check the iOS 27 SDK headers for a newer Vision hand revision. Kill: drop MediaPipe if p95 total over 12 ms on ANE or recall on clasped/edge/low-light is not better than Vision by an agreed margin on real traces; keep crop-track only if edge continuity improves at least 15% for at most 3 ms. Output: one-page measured decision.
- M4 Ultra-wide pose lane (week 4-9, separate lane). NOTE: Stage 1/2 here are superseded by own-6dof-tracker.md (C++ core, its own M0-M7); only Stage 0 (time offset, no stale pose) and the hand-side work (pinch v2 working without LiDAR, camera-model-aware FrameContext, hand-coverage metric) stay in this plan. Stage 0 exit: world-locked hand reprojection error under head rotation down at least 50% with an injected 40 ms offset recovered to within 5 ms, no stale-pose pop after source switch. Stage 1 exit: on 20 held-out 30 s simulated trajectories, translation RMSE at most 3 cm over any 5 s window, rotation at most 1 deg, at most 4 ms per frame on host CPU as a proxy. Stage 2 kill: real drift over 5 cm per 5 s in textured rooms, frequent loss in plain rooms, or cost that breaks the thermal budget; then keep 3DoF-with-hands plus ARKit and record why. If it passes: selectable `CameraSource` and quantified hand-range gain on edge-exit scenarios versus 68 x 42 deg. Also measure true ultra-wide FOV from `videoFieldOfView` plus intrinsics to settle 106 vs ~120.
- M5 Closed loop (week 8-10). Soren `cmd` suites for scenario packs and real-trace replay; nightly seeds; parameter sweeps on train seeds validated on held-out seeds, held-out noise profiles (+/-30%) and real traces; bug-to-scenario rule. Exit: two weeks of nightly runs with zero flake (identical metrics for identical commit), and one real bug reproduced from a trace and fixed with no phone in the loop.
- M6 Portability (week 10-12, deferrable). Freeze HandTrace and golden vectors as v1; write a detector/camera adapter spec; Android smoke build or a Kotlin skeleton that replays the golden vectors within 1e-4. Only if owner confirms demand.

## 6. Automated test strategy

Principles: seeded RNG, injected time, no network, no attached hardware, no audio, byte-identical reruns; exit codes decide, not log text. Warnings are errors in the package.

Host (plain compiles and unit tests only, one heavy lane at a time; boots nothing): package tests for geometry, filters, pinch, solver characterisation, slot assignment, governor decision tables, `HandSim` determinism, `HandEval` math against hand-computed fixtures, trace round trips, property tests (bone lengths constant, no NaN, no latched pinch after tips unobserved over T, debounce invariant to rate at 20/30/60 Hz). JS bridge tests for `afterglow-webxr.js` (no second smoothing stage, same-side second hand kept, selectstart/select/selectend pairing).

Hank/Soren/Tart guest only: nightly and per-change scenario packs against `baseline.json`; real-trace replay; the existing `unit` xcodebuild suite on its Simulator; consumer tests that use `fakehand`/replay (which bypass the tracker and test consumers only); VIO sim; flake check running each suite twice. Registered as `cmd` suites in `soren.config.mjs`, alongside the existing `unit` suite. Whether Vision accepts synthetic pixel buffers in the guest is unverified; the plan does not depend on it.

What the sim cannot prove (reports must say so): Vision's pixel recall on real skin, light, blur and lens rim; real jitter statistics; thermal behaviour on silicon; feel. Those come from recorded traces and the short phone list below. A change is called a real-world improvement only when recorded numbers also improve. Metrics are reported separately as synthetic and recorded.

Gate: no hands change merges with a metric regressing over 5% relative without a written reason; baseline updates only in a PR that explains why.

## 7. Risks and kill criteria

- Sim-to-real gap: M1b is a hard gate; fallback is real-trace replay as primary.
- Sweep overfits the sim's own noise model: held-out seeds and perturbed noise profiles; cap auto-tuned params to those stable across profiles.
- Refactor regression of behaviour tuned on one phone (2026-11-06 to 11-08 logs): characterisation first, mechanical moves, one old-vs-new A/B on a recorded trace, old code behind a flag for one release.
- Higher rate or extra passes increase heat; no hand thermal policy exists today: governor ships with any rate increase; hard Vision cost budget (12 ms) with a disable flag.
- Detector swap may not beat Vision on the weak cases (MediaPipe's own limits are occlusion, blur, fingertip error; its 12-17 ms figure is a Pixel 6 CPU/GPU number): M3 kill criteria; Vision stays default.
- Licences: no MANO, HaMeR, WiLoR, UmeTrack, InterHand2.6M, HOT3D hand data, AnyHand or their weights; RTMPose weights and FreiHAND/RHD/OneHand10K licences unverified, so treated as unusable. Convert Google's tflite ourselves rather than use the Core ML community port (custom licence tag). Asset provenance file and a CI check for any model or dataset. Third-party sites are described generically everywhere in repo text, data and commits.
- VIO may be infeasible within CPU/thermal budget, has no concurrent ARKit ground truth (ARKit and the ultra-wide cannot run together), and has IMU/camera clock-offset risk: staged, sim first, return-to-start drift on device, kill criteria above; isolated so failure costs nothing in the reliability lane.
- Pinch patents (velocity gating, persistence windows, intentionality classifiers) read only as summaries: stick to generic hysteresis and persistence plus scale-free ratio; get owner/counsel view before anything claim-specific.
- Android parity has no demand evidence: no Android-specific engineering before M6.
- Documentation drift: update KNOWN_ISSUES.md and CHANGELOG in the same change as behaviour, as the owner requires.

## 8. What needs a real phone (small, scheduled, shortened by the recorder)

1. Recording sessions for the noise fit and real-trace corpus, about 10-30 min total, pinch self-label via volume button. Ideally a second person's hands and a second device.
2. First-week timing experiment: Vision ms and dropped frames at 20/30/60 Hz, nominal vs after 10 min load; also LiDAR depth resolution and ultra-wide FOV readout.
3. One old-vs-new solver A/B on a recorded trace (M0).
4. M3 latency table and recall comparison on real traces.
5. Real ultra-wide plus IMU recordings for the VIO drift check (M4 stage 2).
6. Feel checks after M2 and before any VIO default switch; 20-minute thermal soak.
7. ARKit/AVFoundation interruption and depth-map quirks the guest cannot reproduce.
Builds go to the phone via Hopps ad hoc, per the owner's standing delivery rule. Nothing here runs UI, simulators or audio on the host Mac.

## 9. Dependencies on other efforts

- Sim effort: shares `HandSim`, the scenario/trace format and the Soren cmd-suite wiring; should reuse, not duplicate, the guest runner.
- Tracker effort (6DoF/pose): the pose lane here is that effort's ultra-wide track; both depend on the `CameraSource`/`PoseSource` seam and on the same measured ultra-wide FOV.
- Hands effort: this plan is it; the solver extraction must land before others touch `HandTracker.swift`, to avoid conflicts.
- Streaming / 2D gameplay (Moonlight-style, MFi forwarding): separate effort. Couplings: pinch/hand outputs keep a stable event contract, and `HandTracker` needs a pause/resume hook (capture mode in streaming-and-controllers.md M1/M4) that must be in the M0 adapter. Upstream video-playback fork: already ported with authorship kept and credited in README.md (2026-12-16, outside these plans); remaining check is only that THIRD_PARTY_NOTICES.md carries a matching generic entry.

## 10. Owner decisions

1. Approve a 10-30 minute recording session on the phone, and whether recorded traces (landmarks only, no pixels) may be committed to the public repo, kept private, or anonymised.
2. Hand-core language: Swift package now (recommended) vs a Rust/C++ core. VIO core in C++ for Android reuse is proposed but only starts after the sim exists.
3. Whether to keep a Linux build as a goal (adds a vector-type shim).
4. Accept removing the second JS smoothing stage after the scorer plus one feel check.
5. Rate and thermal trade: allow 30 Hz in WebXR (more heat, less latency).
6. Go/no-go on the MediaPipe Core ML spike and its licence lineage, given Vision stays default.
7. Whether Android is a stated goal, which decides if M6 happens at all.
8. Pinch patent exposure: whether to seek a view before adding anything beyond hysteresis, persistence and scale-free ratio.

## 11. Not verified

Every number from KNOWN_ISSUES and code comments (165 ms, 5-8 ms Vision, 68 x 42 deg, 106 vs 120 deg); Vision recall, ROI and rotation behaviour; Vision on the Simulator or guest with synthetic buffers; LiDAR depth resolution and latency; whether the 2026-11 handedness/input-churn fixes hold; Linux buildability of the package; any ANE latency for any hand model.
