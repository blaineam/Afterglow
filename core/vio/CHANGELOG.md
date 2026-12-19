# Changelog: core/vio

## 2026-12-18, stage 5 (image front-end; branch camtrack)

- `src/frontend.*` (standard headers only): box pyramid with exact level-to-level positions; image noise measured on each image; gyro-predicted pyramidal Lucas-Kanade (inverse compositional, normalised patches) with a forward-backward check scaled by the track's own position noise and a correlation check scaled by its contrast; refinement against the track's first patch while it still matches; the gyro rotation corrected from the tracks, then two-point RANSAC for the translation direction with rotation alone preferred unless a translation explains clearly more; Shi-Tomasi (Sobel) grid detection with a per-cell cap on the finest level under 640 wide, skipping edges and faint patches. Window, levels, grid and distances scale with the image; feature count and, under pressure, one level and one window step follow the budget. No allocation per image.
- ABI 4: `ag_push_image` runs the front-end and feeds the filter (it returned `AG_ERR_UNSUPPORTED`; images under 32 pixels are refused as `AG_ERR_ARGUMENT`); `ag_frontend_stats`, `ag_get_frontend_stats` and `ag_get_tracks` appended. The golden replay output's header carries the new ABI number; no pose changed.
- Simulator: a deterministic image renderer (`swift/VioRender`, C++, host only) through both lens models, with textures of varied scale, noise, vignetting, exposure and gain steps, motion blur, rolling shutter and textured hands; image width 320 to 1280 per seed; two new seeded streams, so feature-track runs are bit-identical to before (the three earlier baselines did not change). PGM image traces in the phone recorder's layout (`export --images`, `replay --images`), `render` and `tracks` commands.
- Scorer: front-end metrics (features per image, track length, pixel error against the rendered truth, outliers, fast-turn loss, RANSAC share, noise estimate, cost per image); a 7-scenario image suite run from pixels or, with `--features`, from the simulator's tracks; a family table; baseline `Baselines/vio-image-baseline.json` (seeds 1 to 3) and its gate in `Tools/test_vio_core.sh`. The three earlier gates pass unchanged.
- Tests: 16 new (12 front-end: pyramid, KLT on known shifts and a rotation with an exposure change, flat patch refused, RANSAC with planted outliers, a 20 degree turn carried by the gyro prediction, detector caps and noise, sizes scaling, determinism, renderer, pixel-free runs unchanged, PGM round trip, a short end-to-end run from rendered images). 73 tests, exit 0; `Tools/test_vio_core.sh --cmake` exit 0 in 4 min 22 s.
- Measured (README, all synthetic): track error 0.3 to 0.6 px median against the rendered truth; 11 to 13% of tracks lost across 150 to 300 deg/s turns; 0.7 to 2.9 ms per image on the host. End to end from pixels it is worse than from the simulator's tracks in walking and far scenes and loses more often on fresh seeds; better in low texture. Not tuned on held-out or fresh seeds.

## 2026-12-18, stage 4 (app seam; branch tracker-seam)

- `Package.swift` also exports `VioSim` as a library product, only so the app seam's host tests (`app/Packages/AfterglowPoseSeam`) can read a phone trace back with the simulator's reader. The app links `AGVio` alone. No core source changed; the three gates are unchanged (57 tests and all gates pass, 82 s).

## 2026-12-18, review fixes (stage 3)

- 6DoF start-up: the fit corrects the accelerometer bias instead of overwriting it (it was wrong after every restart); until scale is known the state's position is the camera's and the fit takes the lever arm out in metres (it was applied as if metres were map units); the fit's scale and tilt sigmas are widened by the residuals' lag-one correlation (3 to 30 times, was a fixed 3); the world-frame covariance turns with the world at alignment.
- 6DoF filter: the state walks back when the time offset moves the capture time before it; a restart sets the velocity prior in the new map's unit; dead restart-depth code removed; landmarks are dropped after 60 ms (trusted) or 30 ms (probation) of refusals and at least 3 or 2 frames, not a frame count; pixel-noise bounds scale with the image width (640 reference); frames wait for the IMU up to 0.5 s and 32 frames (was 4 frames), dropped ones counted.
- Budget: a cost report for a frame the budget skipped is ignored; the time a frame may take comes from the shortest recent frame interval (relaxing over 30 s), not the delivered one, which doubles when the device falls behind. `ag_vio.h` documents both and the IMU latency the core tolerates. ABI unchanged (3).
- Scorer: a run that never initialises has no ATE, RPE or heading numbers (they were 0, counted as perfect) and its init time is the whole run; new gated `neverInitialisedRuns` (summed), `unscoredPct` and `ateVsConstPct` (ATE against a constant-position tracker); `--fresh` seeds 201 to 210; the target lines print the share against a constant position, unscored frames and start-up times.
- Tests: skipped frames do not make the budget flap, falling behind does not grow the budget, IMU delivered 120 ms late changes nothing, never-initialised runs are misses; each fails on the old code. The tight-budget test no longer asserts tracking (it held at one share only).
- Baseline `vio-6dof-baseline.json` rewritten (new metrics, new core). Measured (README): seated median ATE 1.28 cm on fresh seeds (old core 1.68), under 2 cm in 27 of 40 (old 31); over the whole fresh sweep 49 of 120 under 2 cm (old 58). Mixed: medians better, tails not.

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
