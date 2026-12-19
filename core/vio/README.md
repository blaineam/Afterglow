# core/vio: the 6DoF tracker core, its simulator and its scorer

Plan: `docs/plans/own-6dof-tracker.md`. Stage 1 (the plan's M0) built the foundation: the core's ABI, a simulator, a trace format and a scorer. Stage 2 (M2, simulation side) adds the **rotation-only filter**: orientation from the gyro, held by the camera, with the gyro bias and the camera-to-IMU time offset estimated online. **There is still no 6DoF tracker here**: the rotation filter reports no position, and the dead-reckoning baseline (gyro and accelerometer integration, tens of metres of drift in 20 s) exists only so the loop runs end to end and gives a first number to beat. Everything is measured on a simulator; nothing has run on a phone.

Owner requirement: the tracker must work on any iPhone a user has. No per-model tables, no constants measured on one phone. So nothing here is told a frame rate, an IMU rate or a time offset: the core learns rates and drops from timestamps, the simulator draws a different device for every run, and the trace header carries only what a platform reports (a starting guess for intrinsics and extrinsic).

## What is here

| path | what |
|---|---|
| `include/ag_vio.h` | The flat C ABI: config, IMU samples, feature frames (or images), thermal level, frame cost in; pose with covariance and health, and the online calibration estimate out. Time is int64 nanoseconds on one clock. |
| `src/` | The portable C++17 core: no platform headers, no I/O, no clock, no threads, no exceptions, no global state (a test enforces the include list). `camera.cpp` (pinhole with radial-tangential distortion; Kannala-Brandt fisheye; project and unproject), `rate_estimator.hpp` (rate, jitter and drops from timestamps alone), `relative_rotation.cpp` (robust rotation between two views with the head's translation as a nuisance), `rotation_filter.cpp` (the rotation filter; its design notes are at the top of `rotation_filter.hpp`), `small_linalg.hpp`, `budget.hpp` (feature count and update rate from the measured frame cost, the estimated frame interval and the thermal level), `dead_reckoning.*` (the baseline), `ag_vio.cpp` (the ABI). |
| `CMakeLists.txt` | Builds the core alone, as Linux and the Android NDK would. |
| `Package.swift` | SwiftPM: target `AGVio` (the same C++ sources), `VioSim`, `vioeval`, tests. |
| `swift/VioSim/` | Host tooling, never linked into the app: Swift mirrors of the ABI types, the simulator, the trace format, replay, metrics, the suite and gate. |
| `swift/vioeval/` | The command line. |
| `Tests/VioSimTests/` | 49 tests; `Resources/` holds a small golden trace and its expected replay output. |
| `Baselines/vio-baseline.json` | The committed baseline of the dead-reckoning tracker (14 short scenarios). |
| `Baselines/vio-rotation-baseline.json` | The committed baseline of the rotation filter (11 five-minute scenarios). |

## Commands

```
zsh Tools/test_vio_core.sh            # swift test (warnings are errors) + both gates; add --cmake to also build the core with CMake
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

## Measured, stage 1 timing and now

49 tests run in about 25 s (debug build; the nine rotation tests are 20 s of it). `Tools/test_vio_core.sh --cmake` (tests, both gates, CMake build of the core) took 58 s.

## Not done

- No 6DoF: no position, no depth, no visual-inertial filter. The rotation filter is the plan's M2 on the simulator only.
- The rotation filter is not wired into the app, has not seen a phone, and has no pixel front-end: it consumes feature tracks, which only the simulator produces so far. `ag_push_image` still returns `AG_ERR_UNSUPPORTED`.
- Intrinsics and distortion are not refined (see above). The filter estimates one "visual scale" (camera rotation against gyro rotation), which mixes focal-length error with lever-arm parallax and is not an intrinsic.
- The camera-to-IMU rotation is estimated inside the filter but its accuracy is not scored; the translation part is not estimated.
- No self-assessment that drives a fallback: wrong headings in the failing scenarios are reported as good.
- The budget controller's feature budget reaches the rotation filter, but the effect of a reduced budget or a thermal ramp on accuracy was not measured.
- The rotation gate compares against numbers of runs that diverge (walk, low texture); on another compiler or architecture those may move by more than the 5% tolerance. Only the macOS host was run.
- Eigen is not vendored (the filter uses fixed-size arrays and its own small Cholesky).
- Linux, Android NDK and cross-architecture runs: the CMake build was run on the macOS host only.
- Not wired into `soren.config.mjs` or CI.
- No phone recorder and no real data: every number above is synthetic. The simulator's noise ranges are estimates, unchecked against a phone.

## Deviations from the plan

- ABI version 2: `AG_TRACKER_ROTATION`, and `ag_calibration` gained the time-offset sigma, gyro bias, visual scale and keyframe counters (appended; version 1 fields unchanged).
- M2 in the plan ships in the app behind a setting; this stage is the simulation side only.
- The replay driver and trace reader are in Swift host tooling, not in `src/replay/`: the core stays sans-I/O, and a trace is language-neutral, so another platform can write its own driver against the same golden files.
- The trace is JSON lines (as the hands slice turned out), not the directory layout the simulation plan first sketched.
- The simulator, metrics and CLI live in this package, not in `app/Packages/AfterglowTrackingCore`, which another effort is changing.
