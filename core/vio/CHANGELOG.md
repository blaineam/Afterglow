# Changelog: core/vio

## 2026-12-18, stage 4 (app seam; branch tracker-seam)

- `Package.swift` also exports `VioSim` as a library product, only so the app seam's host tests (`app/Packages/AfterglowPoseSeam`) can read a phone trace back with the simulator's reader. The app links `AGVio` alone. No core source changed; the three gates are unchanged (57 tests and all gates pass, 82 s).

## 2026-12-18, stage 3 (mono-inertial 6DoF filter, simulation side)

- `AG_TRACKER_VIO`: one EKF over attitude, position, velocity, both IMU biases, metric scale, time offset, camera-to-IMU rotation and lever arm, focal, centre and distortion (bounded around the report), and up to 48 anchored inverse-depth landmarks. Start-up from camera and gyro, then a linear fit for scale, tilt and accelerometer bias. Landmarks on probation, zero-velocity updates when still, pixel noise from residuals, loss and restart (including a 3 m/s divergence check). Fixed arrays, no allocation after `ag_create`.
- ABI version 3: `AG_TRACKER_VIO`; `ag_config.time_budget_share`; `ag_calibration` gained `accel_bias`, `accel_bias_valid`, `landmarks`, `remembered_landmarks`, `scale_sigma`, `pixel_sigma`, `zero_velocity_updates` (appended). The front-end interface (`ag_feature`) is documented in the header.
- Budget controller: the time-budget share scales its target; the 6DoF filter carries a quarter of the feature budget as landmarks.
- The C++ core is compiled -O2 in every SwiftPM configuration (tests run the code that ships).
- Scorer: lens, mounting-rotation and lever-arm error against truth (gated), healthy fraction, and a scale error with the estimate fitted to the truth (not gated). 6DoF sweep: 12 one-minute scenarios x 5 seeds; `vioeval --tracker vio` prints the plan's M3 target lines; `inspect --ideal` and `--keep` ablations. Baseline `Baselines/vio-6dof-baseline.json`, checked by `Tools/test_vio_core.sh`. The other two baselines are unchanged.
- Eight tests (`VioTests`): seated tracking and calibration, 30 ms time offsets both ways, three frame/IMU rate pairs, still head claims no position, budget shrinks the work, bit-identical replay, no allocating calls, baseline names the suite.
- Measured on the 20 seated runs: median ATE 1.91 cm (tuning) and 1.51 cm (held-out), under the 2 cm target; scale error median 27.8% / 14.8% (6.7% / 8.6% with the estimate fitted to truth), **over the 3% target**; no loss in 20 of 20 on both seed sets; time offset within 10 ms in all. See the README for what breaks it.

## 2026-12-18, stage 2 (rotation-only filter, simulation side)

- `AG_TRACKER_ROTATION`: gyro propagation, visual rotation against keyframes (robust solve with the head's translation as a nuisance, Cauchy weights, scale from the residuals), keyframe bank with re-finding by geometry, online gyro bias, camera-to-IMU time offset and rotation, a visual-scale state, accelerometer levelling. Reports no position.
- ABI version 2: `ag_calibration` gained `td_sigma_s`, `gyro_bias`, `gyro_bias_valid`, `keyframes`, `visual_updates`, `loop_closures`, `relocalisations`, `visual_scale` (appended).
- Simulator: `hands` (moving feature points carried with the head). Runs without hands are unchanged bit for bit.
- Metrics: `yawEndDeg`, `yawMaxDeg`, `tiltRmsDeg`; position metrics are not gated for a tracker that reports no position. The dead-reckoning baseline was rewritten only to add the three new metrics (no existing number changed).
- Rotation sweep: 11 scenarios x 5 min, `vioeval --tracker rotation`, `--jobs`, `run --runs`, `inspect`; baseline `Baselines/vio-rotation-baseline.json`; `Tools/test_vio_core.sh` checks both gates.
- Measured: heading under 0.5 deg after 5 min in 39 of 55 runs (tuning seeds) and 38 of 55 (held-out). All 60 seated, standing, fast-turn, hands, far and rolling-shutter runs pass; walking, leaning, a desk at arm's length and low texture do not. Time offset within 5 ms in 49 of 49 reported (tuning) and 48 of 50 (held-out). See the README.

## 2026-12-18, stage 1 (foundation)

- Portable C++17 core behind a flat C ABI (`include/ag_vio.h`, ABI version 1): camera models (radial-tangential, Kannala-Brandt), rate, jitter and drop estimation from timestamps, adaptive compute budget, dead-reckoning baseline tracker.
- Seeded visual-inertial simulator with exact ground truth and a random device per run.
- `afterglow-trace/1` slice `vio`, deterministic replay, golden trace.
- Metrics, 14-scenario suite, baseline and regression gate; `Tools/vio_score.sh`, `Tools/test_vio_core.sh`.
- Baseline written for the dead-reckoning tracker, seeds 1 to 5 (first baseline; nothing to compare with).
