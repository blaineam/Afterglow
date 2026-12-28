# Afterglow XR: integrated plan (hands, simulation, own 6DoF, streaming)

Status: plan, 2026-12-16. Written by the completeness review of the four effort plans. Nothing here is built or measured. Afterglow stays open source (AGPL-3.0-or-later) and free; no monetisation design. Third-party sites are described generically everywhere in the repo.

Since 2026-12-28 the app has an optional paid tier, [Afterglow Plus](../PLUS.md): where these plans say "free" or "no monetisation", that is what they were written with.

Plans: [hand-tracking.md](hand-tracking.md), [simulation-loop.md](simulation-loop.md), [own-6dof-tracker.md](own-6dof-tracker.md), [streaming-and-controllers.md](streaming-and-controllers.md).

## 1. How the efforts fit

```
simulation-loop (traces, metrics, gates, Soren suite)
   |-- feeds --> hand-tracking (HandSolver scored by it)
   |-- feeds --> own-6dof-tracker (ATE/RPE, replay, fidelity gate)
hand-tracking --(PoseSource seam, FrameContext with camera model, no-LiDAR pinch)--> own-6dof-tracker
own-6dof-tracker --(ultra-wide frames + VIO pose at mid-exposure)--> hand-tracking (wider field, no LiDAR depth)
streaming (PadHub first) -- independent; needs a hand pause hook and shares the thermal budget
```

Key point the individual plans only half said: the ultra-wide changes the hand tracker's input. Hands there have 106 deg (unresolved vs ~120) of view, lens distortion, no LiDAR depth (opening the ultra-wide stops ARKit), and a different camera pose source. So hands must be solver-first, scale-free pinch (works with no depth) first, and `FrameContext` must carry a camera model and an optional `DepthGrid`, before the ultra-wide lane can be judged.

## 2. Resolutions made in the plan files

- One package: `app/Packages/AfterglowTrackingCore` (the sim plan's name). The hands plan's `AfterglowHands` and `HandSolver` are the same thing as the sim plan's `HandFusion`; the name is `HandSolver`. Streaming keeps its own package `AfterglowStream`.
- One trace format: `afterglow-trace/1` (EuRoC/ASL style) from the sim plan. The hands plan's `HandTrace` is its landmarks-only slice. The tracker needs raw IMU and exposure fields added to it at the sim plan's M2/M3.
- One milestone set for 6DoF: the sim plan's M10/M11 are the tracker plan's M0/M3; the hands plan's pose-lane Stages 1-2 are the tracker plan's. The hands plan keeps Stage 0 and the hand-side work.
- One estimator language: C++17 core behind a C ABI (tracker plan), not a Swift estimator (sim M11) and not Rust.
- Linux: Apple `simd` is not on Linux, so the "builds on Linux" claim in the sim plan was wrong. Core is Foundation plus a small vector shim; Linux build is a stretch goal everywhere.
- Fixed cross-reference: tracker plan said the hands plan's "M3" is solver extraction; it is M0.
- Hand pause/resume hook added as an M0 requirement (streaming capture mode needs it).
- Upstream video-playback fork: already ported, authorship kept and credited in README.md "License" section (2026-12-16, done outside these plans, no site names). None of the four plans reviewed it. Remaining: add a matching generic entry to THIRD_PARTY_NOTICES.md (it has none yet) and confirm the commits keep the author's credit.

## 3. Order of work (one heavy Mac lane at a time)

"Heavy" means xcodebuild, a full app build, a guest VM run, or a long cargo/CMake build. Plain `swift test` of a small package and Python tools are light and may overlap with anything.

Lane A (heavy, serial, the spine): 
1. Sim M0 (where suites run) then hands M0 + sim M2/M3 (package, characterisation, extraction) as one effort.
2. Sim M4 + hands M1 (synthetic scorer, baseline).
3. Recorder + owner recording session, then fidelity gate (hands M1b = sim M5).
4. Hands M2 fixes one per PR, then sim M6/M7 wiring and sweeps.
5. Tracker M1 seam refactor (after the extraction; both touch `HandTracker.swift`/`CameraSource`).
6. Tracker M2, M3 (C++ core, mostly host/guest), M4 (phone), M5 (hands on wide field), M6, M7.

Lane B (light, parallel, no heavy build): `Tools/track_metrics.py` on existing logs (sim M1); HandSim/scenario/metric code written and tested with plain `swift test`; PadHub design and tests (streaming M1 code is pure Swift); THIRD_PARTY_NOTICES and ROADMAP rewording; reading moonlight-common-c build files; licence/asset-provenance check script.

Lane C (needs the phone, scheduled once, batched): one recording-and-spike session covering hands timing experiment, ultra-wide FOV and LiDAR readout, tracker M0 (td, IMU rate, multicam), landmark traces. Do this early because every plan's numbers depend on it.

Lane D (heavy, after the spine reaches hands M2): streaming M0 spike (a build lane, can run when Lane A is between builds; kill at 5 days), then M2-M7. Streaming M1 (PadHub) can ship any time as its own PR; it is the only streaming item worth doing before hands M2 because it also fixes real bugs.

Sequence by weeks (estimates for one maintainer, not commitments):
- Wk 1-2: sim M0, track_metrics, hands M0 extraction, PadHub code, Lane C session scheduled.
- Wk 2-4: HandSim + baseline, recorder, phone session, tracker M0 measurements.
- Wk 4-6: fidelity gate, hands M2 fixes begin, PadHub ships, streaming M0 spike.
- Wk 6-10: hands M2 finish, detector spike, tracker M1-M2 (ultra-wide 3DoF with drift-free yaw), nightly suites.
- Wk 10-20: tracker M3-M7, streaming M2-M7 interleaved (never two heavy lanes at once), release gates.
- Anything Android: only compile-only CI until demand is real.

## 4. Cross-cutting milestone list with exit criteria

Targets are initial proposals; each plan re-bases them after its baseline exists.

| # | Milestone | Exit criteria | Source |
|---|---|---|---|
| X0 | Venue spike | Written answer on where `soren run Afterglow` runs suites; `swift test` runs on host and guest/CI; timings | sim M0 |
| X1 | Package + extraction | `AfterglowTrackingCore` exists; existing hand tests green; 30+ hand tests, 80% solver coverage; golden old-vs-new within 1e-6 m (hands) / 1e-4 m on recorded trace (sim); `hands(at:)` poll-rate independent; no Vision/ARKit imports | hands M0, sim M2-M3 |
| X2 | Scorer + baseline | 8-12 seeded scenarios, under 60 s, byte-identical 3 runs; reproduces 5 documented failure modes; mutation check turns 4 gates red | hands M1, sim M4 |
| X3 | Fidelity gate | 5-10 owner sessions; 6 of 8 statistics agree within stated bounds, else sim is direction-only and real traces are the gate | hands M1b, sim M5 |
| X4 | Hand fixes | Per-PR metric gates: pinch F1 at least 0.97, 0 slot swaps/200 crossings, 0 stuck-pinch s, WebXR onset at most 120 ms, jitter -40%, p95 latency -30%, thermal governor shipped with any rate rise; one owner feel check | hands M2, sim M7 |
| X5 | Detector spike | Measured one-page decision; kill if p95 over 12 ms or no recall gain | hands M3 |
| X6 | Closed loop | Soren `tracking` suites in CI, 10 clean runs then `requireGreen`; two weeks zero flake; one real bug fixed with no phone | hands M5, sim M6 |
| X7 | Phone spike | td repeatable within 3 ms; ultra-wide drop under 2% at 30 Hz with hands running; IMU rate; distortion; multicam/LiDAR concurrency; FOV 106 vs 120 resolved | tracker M0 |
| X8 | Pose seam | CameraSource extended, 8 ARController casts gone, injectable motion source, characterisation tests; ARKit behaviour unchanged on replay | tracker M1, sim M8 |
| X9 | Ultra-wide 3DoF, fixed yaw | Yaw under 1 deg/10 min; 60 fps with under 1% drops over 10 min; hands throughput unchanged | tracker M2 |
| X10 | VIO offline then phone | Synthetic ATE under 2 cm; phone return error under 2 cm, p95 at most 12 ms, 10 min no loss | tracker M3-M4 |
| X11 | Hands on the wide field | Hand in view at least 90% of reach frames; pinch without LiDAR no worse than baseline | tracker M5 |
| X12 | VIO default decision | Within 1.5x of ARKit; else stays experimental | tracker M7 |
| X13 | Controller hub | PadHub, capture mode, exit chord; table tests; old behaviour golden; lands alone | stream M1 |
| X14 | Stream spike then path | Pair against Sunshine in 5 days; zero skipped frame IDs; p95 at most 55 ms (kill 80 ms), thermal soak 20 min | stream M0, M2-M6 |
| X15 | Stream release gates | App Review, export compliance, GPL/App Store terms, privacy manifest, ROADMAP wording; flag off until all pass | stream M8 |

## 5. Gaps found and how this README closes them

Privacy and entitlements:
- Camera usage string exists. Streaming adds NSLocalNetworkUsageDescription and NSBonjourServices (silent failure if denied; add-by-IP fallback). Raw IMU needs the motion usage string (`NSMotionUsageDescription`) if not already declared; Info.plist currently lists none (verified by grep; confirm CoreMotion already works without it for device motion). A privacy manifest entry is needed for any bundled C code and required-reason APIs.
- Recorders (hands, tracker) are off by default, local, no upload, landmark-only for anything public; home imagery stays on the NAS, never the repo.
- Keychain-stored Moonlight client cert is a credential; never logged.

Thermals and battery (no plan owned the sum): ARKit + Vision + 120 fps render + WebKit already hits thermal "serious" in ~2 minutes in KNOWN_ISSUES. VIO, higher hand rate and a video decode each add load. Rule: a single `ThermalBudget` policy (hands `HandBudget` generalised) decides rates for hands, VIO and stream together; every feature that adds load ships with its governor; each phone milestone records thermal state and battery drain per 15 minutes. Not measured anywhere yet.

Licences: GPL-3.0 moonlight-common-c with the App Store: LICENSE-EXCEPTIONS.md exists but was not checked against it (unverified). OpenVIO MIT unverified-newness; GPL tools only as separate CLI processes. No MANO/InterHand/FreiHAND-class assets. Dataset licences written down before download. THIRD_PARTY_NOTICES.md needs entries for any adopted code and the video-fork credit.

App Store rules: streaming (4.2.7-style remote desktop rules), export compliance change (moonlight crypto), recorder disclosure. All unverified; human gate X15.

Tests: automation-first holds. Residual in-person list: feel, thermal soak, real pads, local-network prompt, Vision recall on real skin, ultra-wide timing. The sim suites must reach Soren before being a gate; the existing `unit`, `languages`, `watch-link` suites boot Simulators and may currently run on the host, which conflicts with the owner rule: that is owner decision 3.

Unverified claims carried in the plans (do not treat as facts): 165 ms hand latency (Unity era), Vision 5-8 ms, 106 vs ~120 deg FOV, OpenVIO accuracy numbers, Apple staff comment that ARKit uses the ultra-wide internally, Sunshine virtual pad in a guest, VideoToolbox in the guest, `soren run` venue, Linux buildability, all patent comments.

## 6. Owner decisions, deduplicated and ranked

1. Approve one phone session (about 30-60 min) covering recordings of your hands and home for traces and the tracker M0 spike, and where traces live (landmark-only committed publicly, anything with imagery on the NAS only). Blocks almost everything measured.
2. Order of work: hands solver extraction first (recommended) versus pose seam first. Also confirm the spine order above.
3. Whether the existing Simulator suites move into the Hank guest (owner rule conflict) and where Soren suites run.
4. Android: stated goal or only "do not preclude". Decides hand-core language (Swift package vs also C++), M6/M8 work, and whether any Rust is considered (not recommended).
5. Hand-core and estimator language: Swift package for hands, C++17 core with C ABI for VIO (recommended).
6. Accept the VIO fallback ladder and kill criteria K1-K5, that ARKit stays default and LiDAR occlusion/depth passthrough/plane classification are absent on the VIO source at first, and that "ultra-wide 3DoF with fixed yaw" is a valid outcome.
7. OpenVIO fork vs clean-room, after the bake-off; approve printing a tag board and downloading public datasets after licence check.
8. Streaming: approve moonlight-common-c as engine; App Store vs ad hoc only; accept export-compliance change and GPL stance (and whether to get a legal read); entry point (Stream tab in Games first); stock Sunshine only; reword the 2026-12-14 SteamVR/ALVR roadmap entry.
9. Accept removing the second JS smoothing stage after the scorer plus a feel check; allow 30 Hz hands in WebXR (heat vs latency).
10. Go/no-go on the MediaPipe Core ML spike and its licence lineage.
11. Publish pads to WebXR as a side benefit of PadHub.
12. Who runs the stream self-test, soak and latency calibration; confirm latency targets after a measured baseline.
13. Whether to seek a view on pinch-gating patent exposure.
14. Which acknowledgements to publish (datasets, tools, the video-playback fork author), generically worded.

## 7. Honest risk

- Highest value, lowest risk: HandSolver extraction, scorer, scale-free pinch, newest-frame scheduling, PadHub. These alone should visibly improve hands and need no ML or new hardware.
- The sim only helps if it matches reality. If the fidelity gate fails twice, the sim is a regression guard only and in-person QA stays larger than hoped. This is the main threat to the owner's "less in-person QA" goal.
- Ultra-wide 6DoF is research-grade for one maintainer (timing, rolling shutter, no depth, CPU/thermal, ARKit cannot run alongside). Realistic good outcome is F1: ultra-wide with fixed yaw and the hand-range win; a full ARKit-quality replacement may not happen. LiDAR-based hand depth, occlusion and plane classification are lost on that source.
- Thermal budget is the unowned constraint across all four; the stack may not fit in a closed viewer.
- Streaming is the likeliest to be blocked by non-engineering gates (App Review, GPL terms, export compliance) and by latency on the existing 33 ms frame loop.
- One maintainer, about 20 weeks of heavy-lane work across efforts if nothing is killed; calendar estimates are guesses.
- Android: no demand evidence; compile-only CI is the honest ceiling for now.
- Most numbers in the plans are targets, not measurements.
