# core/vio: the 6DoF tracker core, its simulator and its scorer

Plan: `docs/plans/own-6dof-tracker.md`. Stage 1 (the plan's M0) built the foundation: the core's ABI, a simulator, a trace format and a scorer. Stage 2 (M2, simulation side) adds the **rotation-only filter**: orientation from the gyro, held by the camera, with the gyro bias and the camera-to-IMU time offset estimated online. Stage 3 (M3, simulation side) adds the **mono-inertial 6DoF filter** (`AG_TRACKER_VIO`): position, orientation and velocity in metres, with the device's calibration estimated online. It consumes feature tracks; there is no pixel front-end yet. The dead-reckoning baseline (gyro and accelerometer integration, tens of metres of drift in 20 s) exists only so the loop runs end to end and gives a first number to beat. Everything is measured on a simulator; nothing has run on a phone, and the 6DoF filter **does not meet the plan's M3 scale target** (see below).

Owner requirement: the tracker must work on any iPhone a user has. No per-model tables, no constants measured on one phone. So nothing here is told a frame rate, an IMU rate or a time offset: the core learns rates and drops from timestamps, the simulator draws a different device for every run, and the trace header carries only what a platform reports (a starting guess for intrinsics and extrinsic).

## What is here

| path | what |
|---|---|
| `include/ag_vio.h` | The flat C ABI: config, IMU samples, feature frames (or images), thermal level, frame cost in; pose with covariance and health, and the online calibration estimate out. Time is int64 nanoseconds on one clock. |
| `src/` | The portable C++17 core: no platform headers, no I/O, no clock, no threads, no exceptions, no global state (a test enforces the include list). `camera.cpp` (pinhole with radial-tangential distortion; Kannala-Brandt fisheye; project and unproject), `rate_estimator.hpp` (rate, jitter and drops from timestamps alone), `relative_rotation.cpp` (robust rotation between two views with the head's translation as a nuisance), `rotation_filter.cpp` (the rotation filter; its design notes are at the top of `rotation_filter.hpp`), `vio_filter.cpp` (the 6DoF filter; design notes at the top of `vio_filter.hpp`), `small_linalg.hpp`, `budget.hpp` (feature count and update rate from the measured frame cost, the estimated frame interval and the thermal level), `dead_reckoning.*` (the baseline), `ag_vio.cpp` (the ABI). |
| `CMakeLists.txt` | Builds the core alone, as Linux and the Android NDK would. |
| `Package.swift` | SwiftPM: target `AGVio` (the same C++ sources), `VioSim`, `vioeval`, tests. |
| `swift/VioSim/` | Host tooling, never linked into the app: Swift mirrors of the ABI types, the simulator, the trace format, replay, metrics, the suite and gate. |
| `swift/vioeval/` | The command line. |
| `Tests/VioSimTests/` | 57 tests; `Resources/` holds a small golden trace and its expected replay output. |
| `Baselines/vio-baseline.json` | The committed baseline of the dead-reckoning tracker (14 short scenarios). |
| `Baselines/vio-rotation-baseline.json` | The committed baseline of the rotation filter (11 five-minute scenarios). |
| `Baselines/vio-6dof-baseline.json` | The committed baseline of the 6DoF filter (12 one-minute scenarios). |

## Commands

```
zsh Tools/test_vio_core.sh            # swift test (warnings are errors) + the three gates; add --cmake to also build the core with CMake
zsh Tools/vio_score.sh                # the table: median (worst) over 5 seeds for 14 scenarios
zsh Tools/vio_score.sh check          # exit 1 if a gated metric is over 5% worse than the baseline
zsh Tools/vio_score.sh baseline       # rewrite the baseline (commit it with the reason)
zsh Tools/vio_score.sh run --heldout  # seeds 101 to 105, which no baseline or tuning run uses
zsh Tools/vio_score.sh list | devices | help
zsh Tools/vio_score.sh export room_walk /tmp/walk.jsonl --seed 3 [--duration 10]
zsh Tools/vio_score.sh replay /tmp/walk.jsonl --out /tmp/poses.jsonl --score
# The rotation filter has its own suite and baseline; add --tracker rotation:
zsh Tools/vio_score.sh run --tracker rotation --runs --jobs 4            # 11 scenarios x 5 seeds x 5 min, every run listed, and the exit-target line
zsh Tools/vio_score.sh run --tracker rotation --runs --jobs 4 --heldout  # seeds 101 to 105
zsh Tools/vio_score.sh check --tracker rotation --jobs 4                 # the gate (baseline: --tracker rotation too)
zsh Tools/vio_score.sh inspect rot_room_seated --tracker rotation --seed 3   # heading error, time offset and bias over time
# The 6DoF filter: --tracker vio (12 scenarios x 5 seeds x 1 min; the plan's M3 target lines at the end)
zsh Tools/vio_score.sh run --tracker vio --runs --jobs 4 [--heldout]
zsh Tools/vio_score.sh check --tracker vio --jobs 4
zsh Tools/vio_score.sh inspect vio_room_seated --tracker vio --seed 3                     # ATE, scale, calibration over time
zsh Tools/vio_score.sh inspect vio_room_seated --tracker vio --seed 3 --ideal             # the same motion on an error-free device
zsh Tools/vio_score.sh inspect vio_room_seated --tracker vio --seed 3 --keep td,mount     # an ideal device with only the named error sources of this seed's device
```

`vioeval` exit codes: 0 ok, 1 regression or non-deterministic replay, 2 usage, 3 unreadable input.

## The simulator

One seed gives one run: a device, a scene, a head trajectory, and the IMU and feature streams, each from its own random stream of that seed. Same seed, same bytes.

- **Device, random per run** (`Device.swift`): frame rate 24 to 60 Hz with interval jitter, random drops and sometimes a burst of 3 to 10 dropped frames; IMU rate 50 to 800 Hz (log-uniform) with stamp jitter; camera-to-IMU time offset -40 to +40 ms; horizontal field of view 90 to 130 degrees; lens model fisheye or (up to 100 degrees, half the time) radial-tangential, with distortion; five image sizes; reported intrinsics that are wrong (focal up to 4%, centre up to 1.5% of the width, distortion missing or 30% off); true camera mounting up to about 3.5 degrees and 9 cm from the reported one; one of the 24 axis-aligned IMU axis conventions; gyro and accelerometer noise, bias and bias random walk drawn over ranges meant to span phone-grade sensors (the ranges are my estimates and are not yet checked against a real phone); pixel noise 0.2 to 1 px, up to 4% outliers, track loss, a feature cap of 80 to 220; a clock that starts at a large random epoch. Rolling shutter (5 to 30 ms readout) is optional per scenario.
- **Scenes**: `room` (walls, floor, ceiling, furniture clusters), `lowTexture` (one small textured patch, about 34 landmarks in all), `near` (a desk at 0.3 to 0.9 m), `far` (8 to 30 m).
- **Motions**: `seatedLook`, `fastTurns` (150 to 300 deg/s), `still` (tremor only), `standingSway`, `walk` (a small circle with step bob and sway), `mixed` (still, look, lean forward and back, fast turns). Each is a sum of analytic terms evaluated with second-order forward-mode derivatives, so velocity, acceleration and body rate are exact; a test checks them against central differences.
- **Hands** (`hands: true`): two clusters of feature points carried with the head and moving in front of the camera the whole time. They are features that are not the world; they do not hide anything. A run without hands is bit-identical to what it was before hands existed (the first suite's baseline numbers did not change).
- **Ground truth**: the IMU's pose at each frame stamp, exactly; plus the true time offset, lens, mounting and rates in the header's `truth` object. Replay never passes ground truth to the tracker (a test compares replay with and without it).
- **Conventions**: world z up; pose is world-from-IMU; camera x right, y down, z forward; a frame stamped `t` was captured at `t - td` on the IMU clock. A test checks the raw observations against the landmarks under exactly this convention, to 1/64 px.

Not modelled: pixels (frames are feature tracks; `ag_push_image` returns `AG_ERR_UNSUPPORTED`), motion blur beyond a simple noise and track-loss increase with rotation rate times exposure, occlusion by furniture or hands (hands exist only as moving feature points, in the scenarios that say so), lighting, IMU scale and axis misalignment errors, temperature drift of biases, magnetometer.

## Trace format: `afterglow-trace/1`, slice `vio`

JSON lines, the same family as the hands slice; the layout is documented at the top of `swift/VioSim/Trace.swift`. Lines: `header`, `imu`, `frame` (feature tracks as a flat `[id, u, v, ...]`), `gt`, `thermal`, `cost`. The header holds the platform's reported camera and mounting and **no rates and no time offset**. Numbers are written in their shortest exact form, so a trace reads back bit for bit (tested, including awkward doubles). Reading is strict: an unknown format, slice or line type, a malformed line or time running backwards is an error naming the line.

Replay output (`afterglow-vio-out/1`) is one pose per frame, asked at the frame's stamp right after the frame was pushed, then the calibration estimate. Two replays of one trace give the same bytes on one machine (tested; `vioeval replay` checks it on every run). The committed golden output is compared within 1e-9, to allow for other architectures; the core is compiled with `-ffp-contract=off` to keep that gap small. Cross-architecture agreement has not been run.

## Metrics

Per run, against exact ground truth: ATE (RMS position error after rigid alignment), RPE over 1 s (translation and rotation), yaw drift (deg/min), scale error (from the similarity fit; not reported when the head moved under 2 cm RMS), time-offset error (only when the tracker reports an estimate), IMU-rate and frame-rate estimate error, loss count, time to initialise, and wall-clock microseconds per frame (informational, never gated, not part of the replay output). The table shows the median over seeds with the worst in brackets; the gate fails when a median or a worst is over 5% above the baseline, when a metric or scenario disappears, or when the seeds differ.

## Measured (2026-12-18, Apple silicon host, release build, seeds 1 to 5)

Dead-reckoning baseline over the 14 scenarios: median ATE 13.8 to 120.7 m (20 to 30 s runs), RPE over 1 s 1.8 to 18.8 m and 0.44 to 0.67 deg, yaw drift 10.7 to 27.4 deg/min, losses 0, time-offset error not reported (the baseline has no estimate). Online rate estimates: IMU rate within 0.13% and frame rate within 0.34% in the worst run of 70. Scale error is reported but meaningless for a trajectory that has diverged. Runtime 3 to 11 microseconds per frame.

With ideal sensors and a still start, the same dead reckoning through the same loop is within 15 micrometres ATE over 8 s on four motions: the simulator, the trace, the ABI and the integrator agree on the physics.

The 40 tests run in about 4.4 s (debug build); tests plus the gate plus the CMake build of the core took 16 s.

## The rotation filter (stage 2), measured

Sweep: 11 scenarios x 5 seeds = 55 runs of 5 simulated minutes, a different random device per run. Target per run: heading error at the end under 0.5 deg (mean over the last 2 s, against the heading error of the first scored pose), time offset within 5 ms. Seeds 1 to 5 were used while designing and tuning; seeds 101 to 105 were run only afterwards. 2026-12-18, Apple silicon host, release build.

| scenario | tuning seeds: runs under 0.5 deg, median / worst deg | held-out seeds: runs under 0.5 deg, median / worst deg |
|---|---|---|
| `rot_room_seated` | 5/5, 0.07 / 0.09 | 5/5, 0.03 / 0.12 |
| `rot_room_fast_turns` (150 to 300 deg/s) | 5/5, 0.09 / 0.21 | 5/5, 0.24 / 0.37 |
| `rot_room_standing` (sway) | 5/5, 0.09 / 0.18 | 5/5, 0.02 / 0.12 |
| `rot_room_seated_hands` | 5/5, 0.19 / 0.43 | 5/5, 0.16 / 0.20 |
| `rot_far_standing` | 5/5, 0.07 / 0.18 | 5/5, 0.13 / 0.16 |
| `rot_room_seated_rolling` (5 to 30 ms readout) | 5/5, 0.16 / 0.24 | 5/5, 0.09 / 0.17 |
| `rot_room_still` | 5/5, 0.12 / 0.31 | 3/5, 0.10 / 0.66 |
| `rot_room_mixed` (with leans) | **1/5**, 0.67 / 4.9 | 4/5, 0.07 / 0.57 |
| `rot_near_seated_hands` (desk at 0.3 to 0.9 m) | **1/5**, 7.4 / 15.7 | **1/5**, 0.97 / 12.2 |
| `rot_room_walk` (circle of 0.6 to 0.8 m radius) | **2/5**, 26 / 74 | **0/5**, 26 / 273 |
| `rot_lowtexture_seated` (about 34 landmarks) | **0/5**, 6.8 / 202 | **0/5**, 22 / 77 |
| all | **39 of 55** | **38 of 55** |

**The stage target (every run under 0.5 deg) is not met.** It is met on every run of the six seated, standing, fast-turn, hands-in-a-room, far-scene and rolling-shutter scenarios (60 of 60 over both seed sets, worst 0.43 deg). It is missed where the head translates a lot relative to scene depth, and where there is almost nothing to see:

- **Walking and leaning, and a desk at arm's length.** A keyframe is only a rotation reference from near where it was made. Once the head has moved by more than 12% of scene depth the filter stops using it and chains new keyframes, and a chain does not anchor heading: it is the gyro, with the bias the camera can still calibrate. What then limits it is one ambiguity a rotation-only tracker cannot resolve: during a long turn in one direction, "the camera reports turns a few percent large" (focal length error, lever-arm parallax) and "the gyro has a bias" explain the same residual. This is what position and depth in the state (the 6DoF filter, M3) are for.
- **Low texture.** With 13 to 26 shared features in one patch (one inspected run), rotation and sideways translation are nearly indistinguishable and keyframes are rarely re-found; the heading drifts at several deg/min.
- **Still.** Heading holds (worst 0.66 deg on held-out seeds; not investigated), and the time offset is correctly *not* reported.

In the failing scenarios the filter still reports its pose as tracking with zero losses: **it does not yet know when it is wrong**, so the fallback the owner requirement asks for cannot be driven from it yet.

Time offset: reported in 49 of 55 tuning runs, all within 5 ms (worst 4.4 ms); in 50 of 55 held-out runs, 48 within 5 ms (worst 9.7 ms, low texture). Outside the low-texture scenario every reported offset on both seed sets is within 5 ms. It is not reported when the head is still (rate under 0.15 rad/s), where it cannot be observed; before that guard one still run reported an offset 33 ms wrong.

No fixed rate: nothing in the filter is a sample count; the sweep's devices span 24 to 60 Hz frames and 50 to 800 Hz IMU, and a test runs one device at 15/100, 30/400, 60/800 and 24/1000 Hz (frames/IMU) with nothing changed.

Tilt (roll and pitch) error is 0.3 to 1.1 deg RMS in the passing scenarios: the accelerometer bias is not estimated, which is the likely cause (not isolated). Cost: 18 to 48 microseconds per frame on this host (median per scenario).

Tried and removed, with what was measured (the design notes in `rotation_filter.hpp` say why): refining radial distortion inside the filter (diverged), a focal-scale estimate from consecutive frames beside the filter (ran to its clamp), treating keyframes as independent absolute references (2 deg/s of heading drift while walking), a visual-scale state that forgets (handed the scale error to the gyro bias), a time-offset term that ignored the keyframe's own capture time (offset wrong by 10 ms and more).

## The 6DoF filter (stage 3), measured

What it is (design notes at the top of `src/vio_filter.hpp`): one extended Kalman filter over attitude, position, velocity, gyro and accelerometer bias, metric scale, camera-to-IMU time offset, camera-to-IMU rotation and lever arm, focal lengths, principal point and four distortion coefficients (each bounded to three prior sigmas around what the platform reported), and up to 48 landmarks as anchored inverse depth. Position and landmarks live in map units and metric scale is one state, so no camera measurement can claim to know scale. Start-up builds the map from camera and gyro alone, then a linear least-squares fit over the last 4 s finds scale, gravity tilt and accelerometer bias; only then does the accelerometer drive translation. New landmarks are on probation and update only themselves (so a point on a hand cannot pull the head); landmarks that fail the gate are dropped and their track refused. Stillness (image and gyro quiet for 0.5 s) gives zero-velocity updates. Pixel noise is estimated from the residuals. Health: initialising until scale is known well enough for the distance moved; degraded when few landmarks hold; lost after 1.5 s without landmarks, when most are refused, or when the velocity exceeds 3 m/s (a divergence); then it starts over in place, keeping the device calibration. The landmark count is a quarter of the budget controller's feature budget (12 to 48); `ag_config.time_budget_share` (new in ABI 3) sets the share of a frame interval it may use. No allocation after `ag_create` (fixed arrays; a test checks the source for allocating calls; there is no counting allocator).

Sweep: 12 scenarios x 5 seeds = 60 runs of 60 simulated seconds, a random device per run (time offset -40 to +40 ms, IMU 50 to 800 Hz, frames 24 to 60 Hz, reported lens and mounting wrong, lever arm reported as zero while the true one is up to 5 cm per axis). Seeds 1 to 5 were used while building; seeds 101 to 105 only to measure. 2026-12-18, Apple silicon host, release build.

Plan M3 targets, counted over every run of the four seated scenarios (`vio_room_seated`, `_hands`, `vio_near_seated`, `vio_room_seated_thermal`; 20 runs; a run that never initialised counts as a miss):

| target | tuning seeds 1 to 5 | held-out seeds 101 to 105 |
|---|---|---|
| median ATE under 2 cm over 60 s | **met: 1.91 cm** (12 of 20 runs under 2 cm, 1 never initialised, worst 8.8 cm) | **met: 1.51 cm** (13 of 20 under 2 cm, worst 4.7 cm) |
| scale error under 3% (scorer's similarity fit, truth fitted to estimate) | **not met**: median 27.8%, 0 of 19 under 3% | **not met**: median 14.8%, 3 of 20 |
| the same, estimate fitted to truth (not inflated by drift) | **not met**: median 6.7%, 4 of 19 under 3%, worst 41% | **not met**: median 8.6%, 4 of 20, worst 75% |
| zero losses, time offsets up to 40 ms | **met: 20 of 20** | **met: 20 of 20** |
| online time offset within 10 ms | met: 20 of 20 (worst 6.6 ms) | met: 20 of 20 (worst 0.44 ms) |
| no heap allocation in the steady-state update | by construction; checked on the source, not with a counting allocator | |

Per scenario, median (worst) ATE, tuning | held-out: seated 1.9 (2.9) | 1.8 (4.7) cm; seated with hands 1.8 (2.1) | 2.3 (4.4) cm; desk 1.5 (2.9) | 1.4 (3.8) cm; seated with thermal ramp 2.0 (8.8) | 1.4 (1.5) cm; standing 1.7 (4.4) | 2.3 (4.7) cm; mixed 2.5 (3.0) | 1.7 (3.0) cm; fast turns 1.3 (1.6) | 1.6 (4.1) cm; walk 6.2 (35) | 9.2 (9.7) cm; far scene 1.8 (25) cm | 3.4 cm (827 m); low texture 9.8 cm (181 m) | 3.0 (8.7) cm; rolling shutter 4.4 cm (5.1 m) | 1.1 m (22 m). Over all 60 runs: ATE under 2 cm in 27 (tuning) and 20 (held-out); no loss in 58 and 56; never initialised in 4 and 8 (mostly the still scenario, which is correct). Online calibration on the 20 seated runs, against what the platform reported: lens error in pixels smaller in 18 (tuning) and 20 (held-out), mounting rotation closer in 20 and 20, lever arm closer in 16 and 17 (per run: `run --runs`). Cost: 230 to 330 microseconds per frame on this host (median per scenario), about ten times the rotation filter.

What breaks it, as measured:

- **Scale.** The filter's own scale sigma (1.5 to 3% after a minute) is optimistic: the estimate is 7 to 9% off at the median. On an error-free device (`inspect --ideal`) the start-up fit took scale 50% wrong on one of three seeds while claiming 3%, and tilt 0.4 to 1.9 deg wrong; the filter then moved focal length 4 to 6% and the lever arm 2 cm away from their (correct) starting values before pulling them back. Seated look moves the IMU only a few centimetres at 0.1 to 0.4 Hz (accelerations around 0.1 m/s^2, comparable to an accelerometer bias), so scale, tilt and bias are weakly separable over 4 s. Ablation (`--keep`): every single error source on its own (time offset, lens, biases, IMU noise, pixel noise, timing) leaves the lever arm 1 to 3 cm off, and the lever arm times the head's rotation is a position error the camera cannot see. 
- **Pure rotation / still.** No parallax and no acceleration: scale is unobservable and the filter correctly stays "initialising" (the still scenario claims no position in 8 of its 10 runs; one run per seed set initialised).
- **Low texture and rolling shutter.** Some runs diverge (worst 181 m and 22 m). The 3 m/s check now reports those as losses and restarts; before it, they were reported as tracking.
- **Far scene** (8 to 30 m): almost no parallax; one held-out run diverged (827 m).
- **Walking** a 0.6 to 0.8 m circle: 6 to 9 cm median ATE; landmarks turn over and are not re-found (recall is off, below).
- **Slow IMU**: the sweep's devices go down to 50 Hz and a test runs one device at 15 Hz frames / 100 Hz IMU; seed 1 of the seated sweep (53 Hz IMU) tracks. A dedicated slow-IMU sweep was not run.

Tried and not kept: re-finding remembered landmarks by geometry (seated median ATE 1.9 to 3.1 cm, RPE doubled: off); a 6 or 10 s start-up window (more runs never initialised, scale no better); a 3% start-up threshold (worse); holding the lever arm and lens until scale is sharp, or the lever arm always (diverged); holding tilt until start-up (one held-out divergence, no clear gain).

## Measured, stage 1 timing and now

57 tests run in about 36 s (debug test build; the C++ core is compiled -O2 in every configuration; the rotation and 6DoF tests are most of it). `Tools/test_vio_core.sh --cmake` (tests, the three gates, CMake build of the core) took 82 s, exit 0.

## Not done

- The 6DoF filter misses the plan's scale target (above), its scale sigma is optimistic, and it still diverges in some low-texture, rolling-shutter and far-scene runs (now reported as a loss).
- Neither filter is wired into the app, has seen a phone, or has a pixel front-end: they consume feature tracks, which only the simulator produces so far. The front-end interface is documented in `ag_vio.h` (`ag_feature`); `ag_push_image` still returns `AG_ERR_UNSUPPORTED`.
- The 6DoF filter does not model rolling shutter; no EuRoC or ARKit pseudo-ground-truth runs (the plan's other M3 exits): tests are hermetic and no dataset is downloaded.
- The ATE and scale metrics use the IMU's position, as the ABI reports it; the lever-arm error shows up there in full.
- The rotation filter does not refine intrinsics (the 6DoF filter does). The rotation filter's camera-to-IMU rotation is not scored.
- Self-assessment: the 6DoF filter reports divergence (3 m/s) and loss of landmarks, but a slowly wrong scale is still reported as good; the rotation filter's wrong headings are reported as good.
- Budget: a test shows a 0.05 share with a modelled frame cost carries fewer landmarks and keeps tracking; the sweep's thermal scenario has no frame-cost events, so the budget there does not move. Real cost on a phone is unmeasured.
- The rotation and 6DoF gates compare against numbers of runs that diverge (walk, low texture, rolling shutter, far); on another compiler or architecture those may move by more than the 5% tolerance. Only the macOS host was run.
- Eigen is not vendored (the filter uses fixed-size arrays and its own small Cholesky).
- Linux, Android NDK and cross-architecture runs: the CMake build was run on the macOS host only.
- Not wired into `soren.config.mjs` or CI.
- No phone recorder and no real data: every number above is synthetic. The simulator's noise ranges are estimates, unchecked against a phone.

## Deviations from the plan

- ABI version 2: `AG_TRACKER_ROTATION`, and `ag_calibration` gained the time-offset sigma, gyro bias, visual scale and keyframe counters (appended; version 1 fields unchanged).
- ABI version 3: `AG_TRACKER_VIO`, `ag_config.time_budget_share`, and `ag_calibration` gained accelerometer bias, landmark counts, scale sigma, pixel sigma and zero-velocity updates (appended).
- The plan asks for a counting allocator in tests; the check here is on the source (no allocating calls in the filter).
- The scorer gained a second scale error (estimate fitted to truth). The first one (truth fitted to estimate) is kept and gated as before; on seated runs it is inflated by any drift, because the head's position spreads only about 3 cm.
- M2 in the plan ships in the app behind a setting; this stage is the simulation side only.
- The replay driver and trace reader are in Swift host tooling, not in `src/replay/`: the core stays sans-I/O, and a trace is language-neutral, so another platform can write its own driver against the same golden files.
- The trace is JSON lines (as the hands slice turned out), not the directory layout the simulation plan first sketched.
- The simulator, metrics and CLI live in this package, not in `app/Packages/AfterglowTrackingCore`, which another effort is changing.
