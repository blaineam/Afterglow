# Changelog: core/vio

## 2026-12-19, user recordings (branch debugshare)

Docs and a Mac script only; the core, the ABI (still 5), the trace format and `vioeval` are unchanged. `README.md` has a new section "Replaying a user recording"; `Tools/vio_replay_recording.sh` unpacks an archive the app's Send made (entry names checked first) and runs `vioeval replay` on it, with `--images` when the manifest says so.

## 2026-12-19, stage C: review fixes (branch camtrack)

No ABI change (still 5). All numbers synthetic (rendered images and the simulator on the macOS host); nothing has run on a phone.

- 6DoF health, honesty:
  - Scale counts as known only from its own sigma (under 5%). The extra rule "sigma times distance travelled under 1 cm" let a seated run whose scale was 50 to 60% off say "good", and it is gone.
  - The scale-drift check now compares the scale with every sample of a 3 s window (one every 250 ms), not with one sample from a few seconds earlier.
  - "Blind" (most of the map far beyond where it was) is now measured against a running log-median depth of the trusted map (10 s time constant, updated only while good), not the depth at alignment. The trigger is 3 times that depth (was 20 times the alignment depth). Blind is degraded, and blind for 5 s is lost (was 2 s).
  - A restart from a non-finite state forgets the last good position and the anchor.
  - When the start-up fit frees the lever arm (F test), its variance afterwards is widened by the fitted value squared, so the filter does not hold the fitted value as exact.
- Front-end:
  - Two-point RANSAC: when rotation alone wins the 0.9 rule, the points it rejected get a second RANSAC among themselves. If at least 3 of them, and at least half, agree on a translation and 80% agree on its sign (cheirality), they are kept. A near-field minority with real parallax used to be thrown away as outliers.
  - With 2 to 7 tracks and a gyro rotation, a track whose pure-rotation residual is over max(the largest threshold, 3 times the median) is dropped. Before, nothing was checked below 8 tracks.
  - A track is refined against its reference whenever the reference has a radius (was only when it equalled the current window, which a pressure step made dead).
  - The noise estimate restarts on any change of image size.
- `ag_push_image` and the gyro prediction:
  - The prediction is refused when the interval starts before the oldest gyro sample kept (a pause longer than the history), or ends more than max(4 IMU periods, 0.1 s) after the newest one. Before, it was integrated across the gap with the held rate.
  - A refused image still gives the filter the frame's timing (as a frame with no tracks), returns `AG_ERR_VALUE`, and ends the capture chain, so the next interval is not measured across the refused frame.
  - The frame cost is reported per image (a frame the divisor skipped carries the flag).
- Budget:
  - An image wider than 1280 starts halved until it is not (1920 starts at 960) before any cost is measured.
  - The per-image cost average gains 0.2 per divisor step, and its target is the time available per frame. It was that time times the divisor, which let the cost run over by the divisor.
  - Settling counts one period per report.
  - The divisor is given back only when cost times d/(d-1) fits in 60% of the time available.
- Found and fixed during this stage: my first version of the gap rule (4 IMU periods alone) refused the gyro prediction on most frames at a high IMU rate, because the camera-to-IMU offset is tens of milliseconds. Walking tracks on held-out seeds shrank from 27 to 4 images at the median. The 0.1 s floor fixed it (the same runs are bit-identical to stage B again), and a test covers it.
- Simulator and scorer:
  - 4 new image scenarios (11 in all): seated and fast turns with rolling shutter, fast turns in dim light (exposure half to all of the frame period, shot noise times 4, read noise times 2), and a 20 s seated run on a 1920-wide plane with padded rows whose budget is driven by a modelled cost.
  - Unseen seeds 301 to 310 (`--unseen`).
  - Front-end errors are in pixels of a 640-wide image so that sizes compare. The error and outlier metrics are gated only with at least 50 observations.
  - Features per image and median track length are now gated, higher is better.
  - The true noise is per image (shot and read noise at the image's mean grey).
  - New metrics: whole-run ATE (from the first start-up on, holding the last position through restarts) and good-run ATE (a run reported good at least half the time). The image gate has an absolute ceiling, 0.30 m good-run ATE on every run, so a baseline cannot lock in a metres-off "good" run.
  - The family table shows both scale metrics with their run counts, the share under 3%, unscored time and the good runs.
- Tests: 3 new:
  - A near-field parallax minority of 5, 8 and 10 in 100 survives RANSAC while planted wrong matches do not.
  - Cost is counted per image, and a 1920-wide padded image starts reduced to 960.
  - No gyro prediction across a pause longer than the history or after a long gap, but held across 40 ms.
  - 79 tests. `Tools/test_vio_core.sh --cmake` exit 0, with 5 gates (the feature-track image gate is new).
- Baselines rewritten: `vio-6dof-baseline.json` and `vio-image-baseline.json`, plus `vio-image-features-baseline.json` (new: `vio_score.sh` already pointed at it, but it did not exist). Gated metrics that got worse, with the reasons:
  - 6DoF sweep (feature tracks): start-up time and unscored share went up in 14 scenario rows (seated median 6.3 to 18.3 s), because scale now has to be known from its own sigma, which is the honesty fix above. `vio_room_still` never initialises in 5 of 5 seeds (was 4): with no motion, scale cannot be observed, so its other metrics are no longer measured. Low texture never initialises in 2 of 5 (was 1). Rolling shutter's worst ATE went from 0.99 to 1.21 m (its runs still diverge, see Not done). Yaw drift, yaw end and tilt got worse on a few worst-case rows (standing, thermal, fast turns at the median, 0.45 to 1.25 deg/min), over a scored window that now starts later. Extrinsic position worst got worse in low texture (8.9 to 15.7 cm). ATE got better in 13 rows and worse in 2.
  - Image suite (seeds 1 to 3): start-up time and unscored share went up for the same reason (seated 15.5 to 20.7 s; fast turns median unscored 44 to 100%, because two of its three seeds now never initialise. One of them was the 51 cm run that was "good" 43% of the time at a scale 63 times off).
  - Seated with hands, seed 1: ATE 0.38 to 6.2 m over the 3 poses it scored, with 0% good. It never claims good, and the run stays in the gate to catch it ever doing so.
  - Front-end outliers went up at small values (seated 0.02 to 0.06%, low texture 1.1 to 3.3%). Part of this is the units change (a 3 px outlier threshold at 640 wide is stricter on small images). Part is the rescued near-field points.
  - Error medians went up on 5 worst-case rows and down on 9, also from the units change.
  - Far scale error went up at the median (15.1 to 17.2%).
- Measured (README, "Stage C"; the 7 shared scenarios, stage B against stage C; held-out, fresh and unseen run once at the end):
  - Worst ATE of a run reported good half the time: tuning 65 to 34 cm, held-out 126 to 43 cm, fresh 67 to 37 cm, unseen 46 to 28 cm.
  - Such runs over 10 cm off: 20 to 15, and outside walking 7 to 2.
  - Median scale error (estimate fitted to truth): tuning 6.0 to 6.9%, held-out 5.3 to 5.2%, fresh 6.8 to 5.8%, unseen 9.0 to 7.2%, **still over the 3% target**.
  - Start-up is slower, and 1 or 2 more runs per set never initialise.
  - The 4 new scenarios are poor (rolling shutter mostly never starts; dim fast turns 25 to 81 cm with good under 1%), but only 1 of their 120 runs says good while 10 cm off.
- Review findings not changed, with reasons:
  - A half-pixel offset in the camera-from-working-image mapping and the rescale: pixel centres are at i+0.5 with edges at integers, so `x_cam = r * x_work` is exact for a box reduction by r. The renderer uses the same convention, and the box-mean test checks it.
  - The pixel-noise bounds' scale clamp `max(1, w/640)`: kept on purpose, so an image under 640 wide never gets tighter bounds than a 640-wide one. Now documented.
  - The renderer is photometrically ideal and its noise is white per pixel (a phone's is spatially correlated after demosaicing and noise reduction): listed as limits. The noise measurement is checked against the white-noise model only.
  - The front-end's stack use (fixed arrays per call): noted, not measured on a phone thread.

## 2026-12-19, stage B (end to end from pixels; branch camtrack)

- ABI 5: `ag_frontend_stats.reserved` is now `reduction`, the power of two the front-end reduced the image by. `ag_push_image` takes the plane as the camera gives it (any size, any row stride); the budget controller reduces it by 2, 4 or 8 only when the measured frame cost asks, from images 1280 wide or more first, then features, then down to 640 and never under 320 wide, then the update rate; it gives the image back in the reverse order. The box reduction reads the 8-bit rows directly (no full-size copy), tracks carry across a change of reduction (a factor of 2 per step, several steps at once if asked). The golden replay header carries the new ABI number; no pose changed.
- 6DoF filter, honesty of health (all measured on rendered images, `inspect --images`): a fit-to-truth "good" run whose path was 3 to 7 m off is now reported as not good. Three checks: the scale may not move more than four of the sigmas the filter claimed a few seconds before (it was "good" with a 4% sigma while the scale halved); most of the map 20 times further than when scale was found means translation is no longer seen (a room's points at 500 m while the path ran away at 1.4 m/s) and is degraded, after 2 s lost; the start-up fit is refused when it makes the head faster than 3 m/s or the map's middle further than 200 m.
- 6DoF start-up fit: the lever arm is a free unknown (three more columns), taken only when an F test on the residuals says it explains clearly more than the reported lever arm; the lever arm itself is still left to the filter. At alignment the map is moved so that the IMU is at the output's origin, or after a restart at the last position reported good (the output no longer jumps by the new map's arbitrary origin, and a later change of scale no longer moves a far-away origin by metres). Remembered landmarks now turn with the map at alignment (they did not).
- Front-end: the Lucas-Kanade sums run in eight independent accumulators combined in a fixed order, so the compiler can keep them in vector registers without fast-math; same results every run.
- `vioeval`: `cost` (front-end alone and with the filter, per image, one thread, on the host), `inspect --images` (a run of the image suite over time, with the path length of estimate and truth per interval).
- Tests: 3 new (the reduced pyramid is the exact box mean of the 8-bit rows with a padded stride; tracks survive reduction changes of 2 and 4 both ways; the budget halves a large image before giving up features, stops at 320 wide, then raises the divisor, and gives all back). 76 tests. `Tools/test_vio_core.sh --cmake` exit 0 in 5 min 3 s.
- Baselines `vio-6dof-baseline.json` and `vio-image-baseline.json` rewritten. Reason: runs that diverged while reporting good now report lost or never initialise, which the gates count as worse (more losses, longer start-up, and the scored lost poses of a diverged start); on the 6DoF sweep the worst fast-turn run went from 2.7 m ATE to under 3 cm and the median of the gated numbers moved both ways. The dead-reckoning and rotation baselines did not change.
- Measured (README, synthetic, image suite): over 140 runs on three seed sets, the worst ATE of a run reporting good at least half the time went from 8.4 m to 1.3 m (fresh 8.4 m to 0.67 m, tuning 6.7 m to 0.65 m, held-out 4.2 m to 1.3 m); scale error with the estimate fitted to the truth, median 9.6% to 6.8% (fresh), 7.8% to 6.0% (tuning), 6.2% to 5.3% (held-out), **over the 3% target**; losses 65 to 68 and runs that never start up 25 to 24 over the three sets. Host cost 1.9 ms per image for the front-end and about 0.3 ms for the filter at the median.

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
