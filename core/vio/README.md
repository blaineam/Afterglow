# core/vio: the 6DoF tracker core, its simulator and its scorer

Plan: `docs/plans/own-6dof-tracker.md`. This is stage 1 (the plan's M0): the foundation the tracker is built and scored on. **There is no visual-inertial tracker here yet.** The only tracker is a dead-reckoning baseline (gyro and accelerometer integration), which drifts by tens of metres in 20 s; it exists so the whole loop runs and every later tracker has a number to beat.

Owner requirement: the tracker must work on any iPhone a user has. No per-model tables, no constants measured on one phone. So nothing here is told a frame rate, an IMU rate or a time offset: the core learns rates and drops from timestamps, the simulator draws a different device for every run, and the trace header carries only what a platform reports (a starting guess for intrinsics and extrinsic).

## What is here

| path | what |
|---|---|
| `include/ag_vio.h` | The flat C ABI: config, IMU samples, feature frames (or images), thermal level, frame cost in; pose with covariance and health, and the online calibration estimate out. Time is int64 nanoseconds on one clock. |
| `src/` | The portable C++17 core: no platform headers, no I/O, no clock, no threads, no exceptions, no global state (a test enforces the include list). `camera.cpp` (pinhole with radial-tangential distortion; Kannala-Brandt fisheye; project and unproject), `rate_estimator.hpp` (rate, jitter and drops from timestamps alone), `budget.hpp` (feature count and update rate from the measured frame cost, the estimated frame interval and the thermal level), `dead_reckoning.*` (the baseline), `ag_vio.cpp` (the ABI). |
| `CMakeLists.txt` | Builds the core alone, as Linux and the Android NDK would. |
| `Package.swift` | SwiftPM: target `AGVio` (the same C++ sources), `VioSim`, `vioeval`, tests. |
| `swift/VioSim/` | Host tooling, never linked into the app: Swift mirrors of the ABI types, the simulator, the trace format, replay, metrics, the suite and gate. |
| `swift/vioeval/` | The command line. |
| `Tests/VioSimTests/` | 40 tests; `Resources/` holds a small golden trace and its expected replay output. |
| `Baselines/vio-baseline.json` | The committed baseline of the dead-reckoning tracker. |

## Commands

```
zsh Tools/test_vio_core.sh            # swift test (warnings are errors) + the gate; add --cmake to also build the core with CMake
zsh Tools/vio_score.sh                # the table: median (worst) over 5 seeds for 14 scenarios
zsh Tools/vio_score.sh check          # exit 1 if a gated metric is over 5% worse than the baseline
zsh Tools/vio_score.sh baseline       # rewrite the baseline (commit it with the reason)
zsh Tools/vio_score.sh run --heldout  # seeds 101 to 105, which no baseline or tuning run uses
zsh Tools/vio_score.sh list | devices | help
zsh Tools/vio_score.sh export room_walk /tmp/walk.jsonl --seed 3 [--duration 10]
zsh Tools/vio_score.sh replay /tmp/walk.jsonl --out /tmp/poses.jsonl --score
```

`vioeval` exit codes: 0 ok, 1 regression or non-deterministic replay, 2 usage, 3 unreadable input.

## The simulator

One seed gives one run: a device, a scene, a head trajectory, and the IMU and feature streams, each from its own random stream of that seed. Same seed, same bytes.

- **Device, random per run** (`Device.swift`): frame rate 24 to 60 Hz with interval jitter, random drops and sometimes a burst of 3 to 10 dropped frames; IMU rate 50 to 800 Hz (log-uniform) with stamp jitter; camera-to-IMU time offset -40 to +40 ms; horizontal field of view 90 to 130 degrees; lens model fisheye or (up to 100 degrees, half the time) radial-tangential, with distortion; five image sizes; reported intrinsics that are wrong (focal up to 4%, centre up to 1.5% of the width, distortion missing or 30% off); true camera mounting up to about 3.5 degrees and 9 cm from the reported one; one of the 24 axis-aligned IMU axis conventions; gyro and accelerometer noise, bias and bias random walk drawn over ranges meant to span phone-grade sensors (the ranges are my estimates and are not yet checked against a real phone); pixel noise 0.2 to 1 px, up to 4% outliers, track loss, a feature cap of 80 to 220; a clock that starts at a large random epoch. Rolling shutter (5 to 30 ms readout) is optional per scenario.
- **Scenes**: `room` (walls, floor, ceiling, furniture clusters), `lowTexture` (one small textured patch, about 34 landmarks in all), `near` (a desk at 0.3 to 0.9 m), `far` (8 to 30 m).
- **Motions**: `seatedLook`, `fastTurns` (150 to 300 deg/s), `still` (tremor only), `standingSway`, `walk` (a small circle with step bob and sway), `mixed` (still, look, lean forward and back, fast turns). Each is a sum of analytic terms evaluated with second-order forward-mode derivatives, so velocity, acceleration and body rate are exact; a test checks them against central differences.
- **Ground truth**: the IMU's pose at each frame stamp, exactly; plus the true time offset, lens, mounting and rates in the header's `truth` object. Replay never passes ground truth to the tracker (a test compares replay with and without it).
- **Conventions**: world z up; pose is world-from-IMU; camera x right, y down, z forward; a frame stamped `t` was captured at `t - td` on the IMU clock. A test checks the raw observations against the landmarks under exactly this convention, to 1/64 px.

Not modelled: pixels (frames are feature tracks; `ag_push_image` returns `AG_ERR_UNSUPPORTED`), motion blur beyond a simple noise and track-loss increase with rotation rate times exposure, occlusion by furniture or hands, lighting, IMU scale and axis misalignment errors, temperature drift of biases, magnetometer.

## Trace format: `afterglow-trace/1`, slice `vio`

JSON lines, the same family as the hands slice; the layout is documented at the top of `swift/VioSim/Trace.swift`. Lines: `header`, `imu`, `frame` (feature tracks as a flat `[id, u, v, ...]`), `gt`, `thermal`, `cost`. The header holds the platform's reported camera and mounting and **no rates and no time offset**. Numbers are written in their shortest exact form, so a trace reads back bit for bit (tested, including awkward doubles). Reading is strict: an unknown format, slice or line type, a malformed line or time running backwards is an error naming the line.

Replay output (`afterglow-vio-out/1`) is one pose per frame, asked at the frame's stamp right after the frame was pushed, then the calibration estimate. Two replays of one trace give the same bytes on one machine (tested; `vioeval replay` checks it on every run). The committed golden output is compared within 1e-9, to allow for other architectures; the core is compiled with `-ffp-contract=off` to keep that gap small. Cross-architecture agreement has not been run.

## Metrics

Per run, against exact ground truth: ATE (RMS position error after rigid alignment), RPE over 1 s (translation and rotation), yaw drift (deg/min), scale error (from the similarity fit; not reported when the head moved under 2 cm RMS), time-offset error (only when the tracker reports an estimate), IMU-rate and frame-rate estimate error, loss count, time to initialise, and wall-clock microseconds per frame (informational, never gated, not part of the replay output). The table shows the median over seeds with the worst in brackets; the gate fails when a median or a worst is over 5% above the baseline, when a metric or scenario disappears, or when the seeds differ.

## Measured (2026-12-18, Apple silicon host, release build, seeds 1 to 5)

Dead-reckoning baseline over the 14 scenarios: median ATE 13.8 to 120.7 m (20 to 30 s runs), RPE over 1 s 1.8 to 18.8 m and 0.44 to 0.67 deg, yaw drift 10.7 to 27.4 deg/min, losses 0, time-offset error not reported (the baseline has no estimate). Online rate estimates: IMU rate within 0.13% and frame rate within 0.34% in the worst run of 70. Scale error is reported but meaningless for a trajectory that has diverged. Runtime 3 to 11 microseconds per frame.

With ideal sensors and a still start, the same dead reckoning through the same loop is within 15 micrometres ATE over 8 s on four motions: the simulator, the trace, the ABI and the integrator agree on the physics.

The 40 tests run in about 4.4 s (debug build); tests plus the gate plus the CMake build of the core took 16 s.

## Not done

- No visual-inertial filter, no vision at all in the tracker, no time-offset, intrinsics or extrinsic estimation (the ABI reports them as not valid). These are the next stages.
- No pixel front-end and no image traces.
- The budget controller is built and tested but has nothing to control yet (dead reckoning ignores features).
- No camera-model Jacobians; Eigen is not vendored yet (stage 1 needs only 3-vectors and quaternions; it arrives with the filter).
- Linux, Android NDK and cross-architecture runs: the CMake build was run on the macOS host only.
- Not wired into `soren.config.mjs` or CI.
- No phone recorder and no real data: every number above is synthetic.

## Deviations from the plan

- The replay driver and trace reader are in Swift host tooling, not in `src/replay/`: the core stays sans-I/O, and a trace is language-neutral, so another platform can write its own driver against the same golden files.
- The trace is JSON lines (as the hands slice turned out), not the directory layout the simulation plan first sketched.
- The simulator, metrics and CLI live in this package, not in `app/Packages/AfterglowTrackingCore`, which another effort is changing.
