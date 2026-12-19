# Changelog: core/vio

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
