# Own 6DoF tracker (visual-inertial odometry) on the ultra-wide camera

Status: plan, 2026-12-16; revised 2026-12-18 for the any-iPhone requirement (section 1a) and stages 1 and 2 (section 5a) built on branch `tracker`; stage 5 (image front-end and the app's own-tracker switch) on branch `camtrack`; the status pill as a setting and the opt-in in-app tracker recording the person can send (2026-12-19) on branch `debugshare`. Sections 2 to 4 and 6 onward describe intent, not built code, unless section 5a says otherwise. Afterglow XR stays open source (AGPL-3.0-or-later) and free; this plan has no monetization design. No third-party site is named anywhere in this plan or in what it produces.

## 1. Goal

1. A 6DoF head tracker that does not depend on ARKit, so the ultra-wide camera (about 102 to 106 degrees) can be the one camera for tracking, passthrough and hands, instead of the wide camera (about 68 x 42 degrees).
2. Hand range: the hand stays in view for at least 90% of reach-task frames (today a hand was out of view about half the time while reaching; 4 of 8 cube drags ended out of frame).
3. One source that is both wide and 6DoF, so the forced 6DoF/3DoF swaps (and the lost world frame on each swap) go away.
4. An estimator core that has no Apple types, so an Android port is possible if demand appears.
5. Improvement driven by replay and simulation in the Hank/Soren guest, so in-person QA is only for feel, hardware and taste.

## 1a. Owner requirement (2026-12-18): any iPhone, no per-phone constants

This overrides anything below that disagrees.

1. The tracker must work on any iPhone a user has. There are no per-model tables and no constant that was measured on one phone.
2. Everything that differs between devices is estimated online, on every device, from the data and its timestamps: the camera-to-IMU time offset; intrinsics and distortion (the platform's reported values are only a starting guess that the filter refines); the camera-to-IMU extrinsic; IMU and frame rates, jitter and drops; IMU biases and noise level.
3. The compute budget adapts: feature count and update rate follow the measured cost per frame, the estimated frame interval and the platform's thermal level. There is no fixed "12 ms on a performance core" number.
4. Fallbacks: the wide camera when the phone has no ultra-wide; ARKit or 3DoF when the tracker's own quality estimate is poor.
5. Phone measurements are validation only. They check that the online estimates land near what a careful measurement gives and that the simulator's randomised ranges contain real devices. They never feed constants into the code.
6. The core stays portable (Android possible later): no Apple-only API inside the core.

How the simulator enforces it: every run draws its device at random from the seed (frame rate 24 to 60 Hz with jitter and drops, IMU rate 50 to 800 Hz, time offset -40 to +40 ms, field of view 90 to 130 degrees, intrinsics error, extrinsic error, IMU axis convention, noise and bias levels), and the trace header carries no rates and no time offset. A tracker tuned to one device fails the sweep.

## 2. Current state (read from code; nothing run for this plan)

Verified by reading files in this session:

- `app/Afterglow/Tracking/` has 864 lines in 6 files: `ARController.swift` 285, `PosePredictor.swift` 251, `UltraWideController.swift` 189, `UltraWideProbe.swift` 56, `HeadSmoother.swift` 50, `CameraSource.swift` 33.
- `CameraSource` (protocol) exposes `latestFrame`, `hands`, `cameraName`, `degreesOfFreedom`, `predictor`, `predictedCameraTransform(at:)`, `start/stop`. It has no `room`, no depth, no tracking state. `HandImage.sceneDepth` is the ARKit type `ARDepthData?` (CameraSource.swift line 32).
- `Render/Renderer.swift` reaches ARKit-only room data through 8 casts `(source as? ARController)?.room` at lines 571, 869, 1173, 1207, 1254 to 1255, 1352 to 1353.
- `UltraWideController` is 3DoF: AVFoundation ultra-wide plus a CoreMotion attitude, position always the origin, heading fixed at the first sample (no magnetometer in `.xArbitraryZVertical`), so yaw drifts open loop.
- Passthrough is rotation-only pinhole sampling; parallax exists only through the LiDAR depth mesh. Occlusion, depth passthrough, hand palm-size teaching and the pinch tip-depth guard all read LiDAR depth registered to the wide camera, with no extrinsic to any other camera in the code.
- Zero unit tests cover `Tracking/` (about 45 tests in 8 files overall). `PosePredictor` builds `CMMotionManager` directly, so nothing can be replayed.

Reported by the code and research readers, not re-verified by me:

- ARKit lists only wide-camera formats on the iPhone 18 Pro Max (22 formats). Opening the ultra-wide through AVFoundation interrupted ARKit (the app's own `UltraWideProbe`, measured 2026-11-06). Apple staff said on a developer forum that world tracking uses the Ultra Wide internally but it is not configurable (forum post, not documentation). Consequence: ARKit and our tracker cannot run at once, so there is no live side-by-side and no ARKit fallback inside one session.
- Hand pipeline: Vision hand pose 5 to 8 ms per image, handHz 20 default, result latency about 165 ms (older pipeline, not re-measured natively). No recorded `[Pose] prediction rms` numbers exist in the docs. Yaw drift of the current 3DoF heading is unmeasured.
- A 10 images/s stall in 3DoF (2026-11-07) was only inferred to be hand work on the capture queue.

Not verified by anyone, and by section 1a not something the tracker may depend on: frame and IMU rates, whether the stream is distortion-corrected and the edge residual, the camera-to-IMU clock offset and exposure/rolling-shutter timing, CPU cost. These differ per device and are estimated online. Capability questions that the app (not the core) must answer at run time on each device: is there an ultra-wide camera; does multi-camera wide plus ultra-wide run and at what `hardwareCost`; does LiDAR depth run next to it; is a raw gyro/accelerometer stream or `CMBatchedSensorManager` available.

## 3. Decision and why

Three proposals were scored (1 = pragmatic, 2 = ambitious own stack, 3 = risk-first). Scores 1 to 5, higher is better.

| Criterion | P1 pragmatic | P2 ambitious | P3 risk-first |
|---|---|---|---|
| Measurable benefit soon | 5 (3DoF yaw fix ships at M2) | 3 (value mostly after M5) | 4 |
| Risk | 4 | 2 (46+ weeks, replaces ARKit, ML depth tiers) | 5 (kill criteria fixed up front) |
| Reuse of existing code | 4 | 4 | 4 |
| Testable without the owner | 4 | 5 | 5 (sim-to-real gate) |
| Licence and portability | 5 | 5 | 5 |

Winner: P3's structure (numeric kill criteria written before any data, a fallback ladder, a sim-to-real fidelity gate, local-versus-global metric split), with P1's staging (rotation-only filter ships first, full 6DoF later, ARKit stays selectable) and these grafts from P2: a flat C ABI, a replay format shared by phone, sim and datasets, CPU reference first then optional Metal, online calibration of time offset and extrinsics. Rejected for now: P2's learned monocular depth, loop closure, relocalization and persistent maps (ARKit's are unused by the app today, so nothing to replace), and the 46-week default flip.

Key judgments:

1. Small volume, local accuracy. Cardboard-style use is seated or standing within about 1 m. Jitter, latency, no tracking loss and correct scale matter more than kilometre drift. Hands need local pose accuracy over 0.2 to 1 s; world-anchored windows need global drift. So there is a sliding-window filter, no map, no loop closure in v1, and two metric families (local RPE, global closure).
2. Algorithm: mono-inertial MSCKF (sliding window of about 10 to 15 clones, FAST plus pyramidal KLT on a 640 x 480 luma, IMU propagation with bias states, online camera-IMU time offset and extrinsic, chi-square gating). Reasons: bounded cost per frame, pose at IMU rate with real acceleration (replaces the last-two-poses velocity in `PosePredictor`), only Eigen as a dependency, deterministic.
3. Build versus borrow. OpenVIO (MIT, arXiv 2610.41671, Oct 2026) is a MSCKF but is very new and single-source (author-reported mean ATE 0.135 m EuRoC mono against OpenVINS 0.160 m). Basalt (BSD-3) and OpenVINS (GPLv3) serve as measuring oracles run as separate CLI processes, never linked. Decision gate at the end of M1: fork OpenVIO if it builds in the guest without ROS and its code reads cleanly; otherwise clean-room write from published papers. Never copy GPL code into the core (AGPL could absorb GPLv3 under GPLv3 section 13, but it would bind the core and block a later relicense or dual use). Anything borrowed is recorded in `THIRD_PARTY_NOTICES.md`; transitive licences are checked before linking anything.
4. Language: a shared C++17 core (Eigen, no exceptions, no global state, time in int64 nanoseconds, sans-IO) behind a flat C ABI, plus Swift/Metal at the platform edges. Reasons: the hands plan already specifies a C++17 core for the pose lane; JNI and Swift both bind a C ABI; Swift-on-Android is not a mature base for a numeric core (judgment, unverified); VIO reference code is C++. Build it as a SwiftPM C++ target (host `swift test`) with a CMake file for Linux guest and Android NDK. Rust was rejected: a third toolchain for one maintainer, and the hands plan already rejected it.
5. Keep ARKit. ARKit stays a selectable source until the parity gate passes, and doubles as the pseudo ground truth recorder. `Settings.degreesOfFreedom` (Int 3 or 6, persisted) becomes a source enum (`arkit`, `ultrawide3dof`, `vio`, later `auto`) with a migration.
6. Fallback ladder, fixed in advance, chosen at run time per device and per session from capabilities and the tracker's own quality estimate (never from a model table): the tracking camera is the ultra-wide when the phone has one, else the wide camera; F0 stay on ARKit; F1 ultra-wide 3DoF with drift-free yaw from the filter's rotation mode plus damped, clamped VIO translation; F2 VIO pose for the hand tracker only; F3 VIO as the full default source. Even F1 delivers the hand-range win and fixes open-loop yaw.

## 4. Architecture

### 4.1 Repository layout (new, additive; `app/` edits happen in later implementation stages, none in this one)

```
core/vio/                      C++17, Eigen only, no Apple or Android headers
  include/ag_vio.h             flat C ABI
  src/imu/                     propagation (midpoint or RK4), biases, gravity alignment, init
  src/camera/                  pinhole+radtan, Kannala-Brandt, Double Sphere; project/unproject/jacobians
  src/frontend/                pyramid, FAST/Shi-Tomasi with grid bucketing, KLT, mask, fixed-seed RANSAC
  src/filter/                  MSCKF: clones, null-space update, gating, online td/extrinsic/readout
  src/health.cpp               state machine: initialising, good, degraded, lost; reinit policy
  src/world/                   landmark floor + planes (gravity-constrained RANSAC); pure floor-choice function
  src/replay/                  afterglow-trace/1 reader and deterministic driver
  tests/                       single-threaded, seeded
  CMakeLists.txt, Package.swift target
```

C ABI (nanoseconds, one monotonic clock): `ag_create(config)`, `ag_push_imu(t_ns, gyro[3], acc[3])`, `ag_push_image(t_ns, exposure_ns, w, h, stride, luma*)`, `ag_pose_at(t_ns, out)` (position, quaternion, velocity, 6x6 covariance, health, td estimate), `ag_landmarks`, `ag_reset`, `ag_destroy`.

Camera models: pinhole+radtan and Kannala-Brandt from the start (both are in the core since stage 1); Double Sphere only if neither fits. The model and its coefficients start from what the platform reports and are refined online on the device; the model is chosen by the reprojection residual the filter sees, not by phone model.

Revision 2026-12-18: the ABI also has `ag_push_features` (tracks from a platform or simulated front-end, no pixels), `ag_set_thermal`, `ag_report_frame_cost` and `ag_get_calibration` (online estimates: rates, drops, time offset, intrinsics, extrinsic, current budget). The layout as built is in `core/vio/README.md`.

### 4.2 Shared with the simulation plan (do not duplicate)

- Trace format is `afterglow-trace/1` from `docs/plans/simulation-loop.md` (EuRoC/ASL-style directory: `manifest.json`, `imu0/data.csv`, `pose0/data.csv`, optional `cam0/` frames, `gt/`). This plan needs two extensions, to be agreed in that plan's M2: raw gyro and accelerometer at the highest available rate, and a `cam0/data.csv` with exposure duration and ISO per frame, plus `cam0` frames as 8-bit luma at the tracker's resolution (PGM for tiny CI sets, compressed for larger). The earlier proposals' `.agrec` name is dropped.
- Package `app/Packages/AfterglowTrackingCore` (Swift) owns trace I/O, metrics (ATE with SE3 alignment, RPE at 1 s, closure, yaw drift, scale error), the synthetic hand and head generators, and the `tracksim` CLI. This plan adds a synthetic fisheye/pinhole scene renderer and an IMU model (noise density, bias random walk, td, rolling-shutter readout) to the sim side, feeding the C++ core through the replay driver.
- Hands plan: `PoseSource` and `TrackingFrame` seam, `HandSolver` extraction. This plan's phone code lands after that extraction (conflicts in `HandTracker.swift`).

### 4.3 App side (Swift/Metal, `app/Afterglow/Tracking/`), later stages

- Seam first (host-testable, no behaviour change): extend `CameraSource` with `room: RoomProviding`, `depth: DepthProviding?`, `trackingState`; replace `HandImage.sceneDepth: ARDepthData?` with a neutral `DepthFrame` (buffer, confidence, intrinsics, extrinsic to the image camera) which the hands plan names `DepthGrid`; remove the 8 `as? ARController` casts; extract the CVMetalTextureCache and 10-bit x420 handling duplicated in `ARController` and `UltraWideController` into one helper; lift RoomModel's floor selection (labelled floor plane at least 0.3 m2, else lowest large level plane at least 1.0 m2 and 0.9 m below head, else ray-down at least 0.7 m below head within 10 s) into a pure function; inject a motion source into `PosePredictor`.
- `CaptureRig`: ultra-wide 8-bit full-range 420f session (the ultra-wide when the device has one, else the wide camera; `AVCaptureMultiCamSession` only where the device reports it can), per-connection intrinsics as the starting guess, exposure duration and ISO per frame, distortion correction off when the device allows it. A dedicated serial high-priority VIO queue; the capture callback does no Vision or Metal work; hands read the newest frame from a mailbox (drop-oldest). Luma downscaled once to the tracker's working size (about 640 x 480 to start, lowered by the budget controller under load) into a pooled buffer; full-resolution textures go to passthrough and hands, keeping the existing `CapturedFrame` lifetime rule.
- `ImuCapture`: raw `CMMotionManager` gyro and accelerometer (not fused device motion) at the highest rate the device gives (the core measures the real rate from the stamps), or `CMBatchedSensorManager` where the device has it; stamps on the same clock as the camera; the existing `PosePredictor` keeps its tap and lock duties on the same stream.
- `VIOController: CameraSource`: owns the core handle, emits `PoseSample`, `CapturedFrame`, `HandImage` (camera pose interpolated at image mid-exposure, so VIO latency does not add to hand registration), tracking state. `PosePredictor`'s position path is replaced by `ag_pose_at(predictTo)`; `HeadSmoother` stays.
- Shader: `passthroughFragment` is pure pinhole. Add a uniform-driven camera-model branch fed by the online-refined model, used when its residual distortion is above about 1% of image width at the edge; depth-mesh and occlusion passes stay ARKit-source-only until a depth frame registered to the ultra-wide exists.

### 4.4 What ARKit gives us today and how each is replaced

| ARKit feature (used today) | Replacement | Honest degradation |
|---|---|---|
| 6DoF pose with gravity and scale at 60 fps | the core; gravity from accelerometer, scale from excitation; tracker 30 Hz, IMU-rate propagation | scale unconverged until head motion; show "move your head" hint |
| Tracking state | core health metric (feature count, covariance, rejection rate) | app finally uses it (today log only) |
| LiDAR depth: hand palm teaching (0.3 to 0.6 m), pinch tip-depth guard, depth-mesh passthrough, occlusion | decoupled. Hands fall back to flat-palm fit plus learned palm size (known weak: fit-only pinned palm size at its 4 cm floor). LiDAR via AVFoundation next to the ultra-wide only if M0 proves it; wide+ultra-wide stereo hand depth is a spike (about 1.2 cm baseline, estimate only, unverified) | passthrough stays rotation-only; occlusion and depth mesh remain ARKit-source-only |
| Planes, classification, floor | landmark-based floor and planes, `placeFeet` toolbar, eye-height prompt instead of the hard-coded -1.6 m (Renderer line 149) | no table/seat/wall classification; WebXR keeps up to 40 planes and an infinite floor |
| Capture timestamps and intrinsics | `CaptureRig` per-frame metadata, online td | assumed-zero offset today; estimated online on every device |
| Light estimation, world maps, relocalization, anchors, mesh | not used by the app | nothing to replace |

Loss handling: fewer than 15 inliers for more than 0.5 s gives degraded (IMU-only propagation up to 1 s, growing covariance), then reinit gravity-aligned; a recorded offset keeps world yaw and position and windows re-hang through the existing `recentreAfterSwitch` path. No map relocalization in v1.

## 5. Milestones and exit criteria

All numeric targets are proposals. They are re-based on the simulator sweep over randomised devices, and checked (not set) by phone validation. Week numbers are for one maintainer and are estimates, not commitments.

- **M0 (weeks 1 to 2) Self-calibration foundation and simulator, no phone needed.** (a) Core package with portable types, the C ABI, online rate and drop estimation from timestamps, the adaptive budget controller. (b) Seeded visual-inertial simulator with exact ground truth and a randomised device per run (section 1a). (c) Trace format, deterministic replay, scorer, baseline and gate, with a dead-reckoning tracker as the first baseline. Exit: the loop runs end to end on the host with `swift test`; replay is bit-identical; the scorer reports ATE, RPE over 1 s, yaw drift, scale error, time-offset error, rate-estimate error, losses and runtime per frame for every scenario over several random devices. This is stage 1; its status is in section 5a.
- **M0v (when a phone session is convenient; validation only, never blocks M1 to M3)** A debug-only recorder (launch option, no upload path) writes the same trace format from a real phone. Report, per device tried: the online estimates (time offset, rates, drops, intrinsics, extrinsic) against an independent measurement (gyro-versus-image-rotation cross-correlation over 5 clips; a checkerboard clip), and whether each real value lies inside the simulator's randomised range. If one does not, widen the simulator's range; do not add a constant. Also the baselines from the current app (`[Pose] prediction rms`, hand latency, CoreMotion yaw drift in a 5 min static and return-to-mark test) and, in the guest, the oracle runs (OpenVIO and Basalt on EuRoC MH_01/MH_02, ATE and runtime) with the fork-or-clean-room decision.
- **M1 (weeks 2 to 4) Seam refactor and replay harness (host-testable).** `CameraSource` extension, neutral depth type, casts removed, shared texture helper, injectable motion source, floor function lifted. Core skeleton with CMake and SwiftPM, replay CLI, determinism test. Exit: existing tests pass; new characterization tests for `PosePredictor` (rotation extrapolation cap 0.15 s, position cap 0.1 s, ignore above 3 m/s), floor preference order, settings migration; replaying one session twice gives bit-identical output; ARKit behaviour unchanged on replayed metrics.
- **M2 (weeks 3 to 6) Rotation-only filter shipped as ultra-wide 3DoF with drift-free yaw.** Gyro plus visual rotation constraint, online td. Behind the source enum, ARKit default. Exit: on synthetic data yaw error under 0.5 deg after 5 min; on the phone, with a static textured scene, yaw drift under 1 deg per 10 min versus the M0 CoreMotion baseline; 60 fps render with under 1% dropped frames over 10 min; hand throughput unchanged at handHz 20.
- **M3 (weeks 4 to 9) Full mono-inertial 6DoF in the core, validated offline.** Exit: synthetic seated sequences median ATE under 2 cm over 60 s, scale error under 3%, zero losses in 20 of 20 seeded sequences with td up to 30 ms (online td within 10 ms); EuRoC MH_01 and MH_02 at or below our own measured oracle number times 1.5 (published OpenVINS mono about 0.16 m is a sanity bound only); on 10 ARKit-wide pseudo-GT recordings, ATE under 3 cm over 60 s; no heap allocation in the steady-state update (counting allocator in tests).
- **M4 (weeks 8 to 12) On-phone 6DoF bring-up.** `VIOController`, `CaptureRig`, `ImuCapture`, tracking-state hint. Exit: tag-board return error under 2 cm and 1 deg after 60 s of seated head motion in 9 of 10 runs; 10 min without loss; the budget controller holds the core's p95 per frame under 35% of that device's frame interval by lowering feature count and then update rate (kill: it cannot, even at the minimum budget); thermal state not above fair in 15 min (reported honestly if it fails); `[Pose]` prediction rms no worse than the ARKit source's M0 number.
- **M5 (weeks 10 to 14) Hands on the wide field.** `HandImage.cameraTransform` from the VIO pose at mid-exposure; hand-region feature masks; undistorted crop for Vision at the periphery when the online-refined model shows strong distortion. Exit (replay harness, not feel): hand in view at least 90% of reach-task frames; registration error no worse than the ARKit source on the same scripted moves; pinch false and missed counts without LiDAR no worse than the stored baseline from the hands plan; one in-person reach session agrees in direction.
- **M6 (weeks 12 to 16) Room services and single-source behaviour.** Landmark floor and planes behind `RoomProviding`; forced 6DoF/3DoF swaps skipped for the VIO source (Renderer around lines 880 to 905 and 1132 to 1142); reinit offset logic. Exit: floor within 5 cm of ARKit's on 10 replayed sessions with a visible floor; WebXR local-floor and AR hit-test work on the new source; no `recentreAfterSwitch` from a source change; reinit within 1.0 s after a 3 s camera cover in 90% of sim cases.
- **M7 (weeks 14 to 20) Parity gate and default decision.** Exit: closure and 1 s RPE within 1.5x of ARKit measured the same way (separate runs, same scripted motion, since the two cannot run together); jitter at rest under 0.3 mm and 0.03 deg RMS; tracking-loss rate at most 1 per 10 min; two consecutive weekly sweeps green; owner sign-off on feel. If not met after two tuning cycles, VIO stays opt-in and labelled experimental (K4). ARKit stays supported; depth passthrough and occlusion keep selecting ARKit until a registered ultra-wide depth exists.
- **M8 (only on demand) Android readiness.** Core cross-compiles under the NDK in CI from M3 on (compile and unit tests only). The on-demand step is a Camera2 plus SensorManager recorder on one dual-camera device measuring timestamp source and td repeatability. No UI work until the owner sees demand.

## 5a. Status of what is built

Branch `tracker`. Details, commands and what is not modelled: `core/vio/README.md`.

**Stage 1 (M0), 2026-12-18: built.** All numbers are synthetic and measured on the macOS host.

- `core/vio/`: C++17 core behind the C ABI (camera models, online rate/jitter/drop estimation, adaptive budget controller, dead-reckoning baseline), CMake file, SwiftPM package.
- Simulator with a random device per run, exact ground truth, 4 scenes, 6 motions, optional rolling shutter and thermal ramp.
- `afterglow-trace/1` slice `vio` (JSON lines), deterministic replay (bit-identical on one machine, tested), golden trace.
- Scorer: ATE, RPE over 1 s, yaw drift, scale error, time-offset error, rate-estimate error, losses, init time, runtime per frame; 14 scenarios x 5 seeds; baseline and 5% gate; `Tools/vio_score.sh`, `Tools/test_vio_core.sh`.
- Measured: 40 tests in 4.4 s; the gate run takes about 5 s. Dead-reckoning baseline: median ATE 13.8 to 120.7 m per scenario over 20 to 30 s (it is open-loop integration; this is the number to beat, not a result). Rate estimation from timestamps: IMU within 0.13%, frames within 0.34%, worst of 70 runs. Ideal sensors through the whole loop: ATE under 15 micrometres over 8 s, so simulator and core agree on the physics.

Not done in stage 1: any vision in the tracker, time-offset/intrinsics/extrinsic estimation, the pixel front-end, Eigen, Linux/NDK/cross-architecture runs, Soren and CI wiring, any phone data (M0v). The simulator's IMU noise ranges are estimates, unchecked against a phone. The M1 seam refactor in `app/` is untouched.

**Stage 2 (M2, simulation side only), 2026-12-18: built; exit target partly met.** All numbers are synthetic and measured on the macOS host.

- Rotation-only filter in the core (`AG_TRACKER_ROTATION`, ABI 2): gyro propagation; rotation against keyframes from feature tracks, solved robustly with the head's translation as a nuisance; keyframes re-found by geometry after a look away; gyro bias, camera-to-IMU time offset and rotation estimated online; moving outliers (hands) rejected and struck off. No rate, sample count or per-device constant anywhere.
- Simulator: moving hands; sweep of 11 scenarios x 5 seeds x 5 simulated minutes (55 runs, a random device each); tuning seeds 1 to 5, held-out seeds 101 to 105 run only afterwards.
- Target "heading error under 0.5 deg after 5 min": **39 of 55 runs on tuning seeds, 38 of 55 held-out.** Every run of the seated, standing, fast-turn, hands-in-a-room, far-scene and rolling-shutter scenarios passes (60 of 60, worst 0.43 deg). Walking a small circle (median 26 deg), a desk at arm's length (median 1 to 7 deg), leaning (worst 4.9 deg) and low texture (median 7 to 22 deg) do not: a keyframe is a rotation reference only from near where it was made, and without it a rotation-only filter cannot tell a camera that reports turns a few percent large from a gyro bias during a long turn. That is the case for position and depth in the state (M3), not for more tuning here.
- Target "time offset within 5 ms": 49 of 49 reported estimates on tuning seeds (worst 4.4 ms), 48 of 50 held-out (worst 9.7 ms, low texture). Not reported when the head is still, where it is unobservable.
- Target "no dependence on any fixed rate": met in the sweep (24 to 60 Hz frames, 50 to 800 Hz IMU) and by a test at 15 to 60 Hz frames and 100 to 1000 Hz IMU on one device.
- Scorer: rotation baseline committed (`core/vio/Baselines/vio-rotation-baseline.json`), gated by `Tools/test_vio_core.sh`; 49 tests, 25 s; tests, both gates and the CMake build in 58 s.

Not done in stage 2, and deviations: intrinsics and distortion are not refined online (three approaches were built, measured and removed; lever-arm parallax looks like a lens error unless depth is known, so this moves to M3); the filter does not know when its heading is wrong (failing runs report "tracking"), so it cannot drive the fallback yet; nothing is wired into `app/`, there is no pixel front-end and no phone has run it, so M2's "shipped behind a setting" and its on-device gates are open; accuracy under a reduced feature budget or thermal ramp was not measured.

**Stage 3 (M3, simulation side), 2026-12-18: built; exit targets partly met.** All numbers are synthetic and measured on the macOS host; details in `core/vio/README.md`.

- 6DoF filter in the core (`AG_TRACKER_VIO`, ABI 3): EKF over the IMU state, metric scale, time offset, camera-to-IMU rotation and lever arm, focal, centre and distortion (each bounded around the platform's report), and up to 48 anchored inverse-depth landmarks; start-up from camera and gyro, then a linear fit for scale, tilt and accelerometer bias; landmarks on probation (moving hands cannot pull the head); zero-velocity updates when still; loss detection and restart in place, keeping the device calibration; landmark count from the budget controller, which takes a time-budget share. No rate, sample count or per-device constant; no allocation after creation.
- Front-end interface defined (`ag_feature` in `ag_vio.h`); no image front-end (the simulator supplies feature tracks with noise, outliers and track loss).
- Sweep: 12 scenarios x 5 seeds x 60 s, a random device each; baseline `core/vio/Baselines/vio-6dof-baseline.json` gated by `Tools/test_vio_core.sh`.
- Targets on the 20 seated runs: median ATE under 2 cm **met** (1.91 cm tuning seeds, 1.51 cm held-out; 12 and 13 of 20 runs under 2 cm); zero losses with time offsets up to 40 ms **met** (20 of 20 on both); time offset within 10 ms met (worst 6.6 ms); scale error under 3% **not met** (median 27.8% / 14.8% by the scorer's fit, 6.7% / 8.6% with the estimate fitted to the truth); no heap allocation checked on the source, not with a counting allocator.
- What breaks it: scale is weakly observable from seated head motion and the start-up fit is sometimes far off while claiming to be sharp; the lever arm, reported as zero, is only partly recovered and its error is a position error; low texture, rolling shutter (not modelled) and far scenes still diverge in some runs (now reported as losses); still and pure rotation correctly never initialise; walking gives 6 to 9 cm median ATE.

Review fixes, 2026-12-18 (details and the full table in `core/vio/README.md`): a review found faults in the start-up fit (accelerometer bias overwritten, lever arm in the wrong unit before scale, an overconfident scale sigma), in the filter (covariance not rotated at alignment, no backward step for the time offset, frame-count strike and wait rules, absolute-pixel noise bounds), in the budget (skipped frames averaged in; the delivered interval used as the target, which grows when the device falls behind) and in the scorer (a run that never initialised counted as perfect; re-initialisation unscored; no comparison with a tracker that reports no translation). All fixed. The stage-3 "ATE target met" line above was scored with the faulty scorer. Measured on seeds 201 to 210, never tuned on (40 seated runs): median ATE 1.28 cm against 1.68 cm for the stage-3 core, but under 2 cm in 27 of 40 against 31; ATE is 38% of a constant-position tracker's at the median; scale error median 13.3% (6.8% estimate on truth); over the whole sweep 49 of 120 runs under 2 cm against 58. Seeds 101 to 105 are no longer a clean held-out set. Still open: observability-constrained linearisation and anchor uncertainty, exposure-dependent capture time, focus changes, sensor ranges checked against a phone, the simulator's idealised stamps and front-end.

Not done in stage 3: the scale target; EuRoC and ARKit pseudo-ground-truth exits (need data; tests stay hermetic); an image front-end; anything in `app/`, any phone, Linux/NDK runs, CI or Soren wiring; cost on a phone (230 to 330 microseconds per frame on the host).

**Stage 4 (M1 seam, app side, host-testable part), 2026-12-18: built on branch `tracker-seam` (cut from `tracker`, with `origin/main` merged), kept off `main` until the pending release ships.** Nothing of it has run on a phone. Details: `app/Packages/AfterglowPoseSeam/README.md`.

- New package `app/Packages/AfterglowPoseSeam` (Foundation and simd only): source choice (`PoseSourceKind`, ARKit default, hidden launch option `poseSource 2` for the own tracker), `PosePredictor`'s arithmetic and `RoomModel`'s floor rule lifted out unchanged, the pixel-layout rule, raw gyro/accelerometer pairing with no rate assumed, the bridge to the core's C ABI with the axis conventions, the 3DoF fallback with a jump-free handover, and the phone trace writer.
- App: `CameraSource` gained `room`, `setScanning` and `trackingState`, and the renderer's 8 `as? ARController` casts are gone; `PosePredictor` runs on an injectable motion source; `ARController` and `UltraWideController` share one texture helper; `VIOController` (widest back camera, else wide; 8-bit full range; system-delivered intrinsics; raw CoreMotion gyro and accelerometer with their own stamps; frame cost and thermal state to the core's budget; core pose shown only while its health is good, else the attitude); `VioTraceRecorder` (`vioTrace 1`; no pixels unless `vioTracePixels 1` as well).
- Measured: 28 seam tests pass in 2.5 s on the host (`zsh Tools/test_pose_seam.sh`, 12.6 s with a clean build). The bridge driven from a 30 s simulated seated trace gives the simulator's own replay poses bit for bit, twice. With no feature tracks the core finds the IMU and frame rates within 1% and never claims a good pose. A phone-format trace reads back through the simulator's reader bit for bit. The core's 57 tests and three gates still pass (82 s). The app builds for the generic iOS Simulator with no warnings in the app target (`xcodebuild build` and `build-for-testing`, signing off; the only warning is a pre-existing one in `GamesTests.swift`, also on `main`).
- Found while pinning: the 3DoF attitude's start-heading correction doubled the first heading instead of zeroing it, against its comment. Fixed on this branch after the 2026-12-18 review (the shipped 3DoF mode on `main` still has it). Review fixes on this branch: IMU pairing no longer drops gyro readings delivered after a later accelerometer reading (now paired against a short accelerometer history, and anything still dropped is counted); the debug VIO trace folder is excluded from backups and capped (1 GB a recording, 3 GB the folder). Not done from that review: ARKit as a fallback when the own tracker is poor, focus lock or per-frame intrinsics, one shared motion manager, the hand recorder's camera label (hands team's file).

Not done in stage 4: the app tests (`PoseSourceSettingsTests` and the existing suite) were compiled but not run, since they need a Simulator; the neutral depth type (it changes `HandTracker`, owned by the hands effort right now); a `RoomProviding` protocol (`room` is the concrete `RoomModel`); `CMBatchedSensorManager`; per-frame exposure from frame metadata; "ARKit behaviour unchanged on replayed metrics" (no replayed ARKit session exists to compare); the M1 core-skeleton items were already met in stages 1 to 3. On a phone the own tracker today shows only the 3DoF attitude, because there is no pixel front-end.

**Stage 5 (image front-end, simulation side; app switch), 2026-12-18: built on branch `camtrack`.** All numbers are synthetic, from rendered images on the macOS host; nothing has run on a phone. Details and the full table: `core/vio/README.md`.

- Core (ABI 4): `ag_push_image` runs an image front-end and feeds the filter: noise measured from each image, gyro-predicted pyramidal Lucas-Kanade on normalised patches with forward-backward and correlation checks scaled by the measured noise, rotation-corrected two-point RANSAC, grid detection with per-cell caps. Window, levels, grid and distances scale with the image width; feature count and pressure steps follow the budget controller. No per-device value, rate or resolution is assumed.
- Simulator: a seeded, bit-reproducible luma renderer of the existing scenes (both lens models, textures of varied scale, noise, exposure steps, motion blur, rolling shutter, textured hands; width 320 to 1280 per seed); pixel-free runs unchanged bit for bit. PGM image traces in the phone recorder's layout.
- Scorer: front-end metrics against the rendered truth and a 7-scenario image suite, run from pixels or from the simulator's tracks; gate on seeds 1 to 3 (`Tools/test_vio_core.sh`, 4 gates, exit 0). 73 core tests.
- App: the Settings window has an "Own tracker" switch, off by default and saved, captioned as experimental; off leaves ARKit and the DoF setting unchanged; on, the renderer swaps sources as for the DoF switch. `poseSource 2` stays as a developer override. `VIOController` sent luma reduced to at most 640 wide to the core (superseded in stage B: the plane goes over as it is and the core reduces it only when its budget asks). Strings in all 8 languages (`Tools/check_l10n.py` passes). The app builds for testing for the generic iOS Simulator; app tests not run (no Simulator).
- Measured: track error 0.3 to 0.6 px median and 0.8 to 1.9 px at the 90th percentile against the rendered truth; 11 to 13% of tracks lost across 150 to 300 deg/s turns (median per scenario); 0.7 to 2.9 ms per image on the host. End to end (tuning seeds 1 to 5; held-out 101 to 105 and fresh 201 to 210 run once at the end, no tuning on them):

| family (scenarios) | seeds | features: ATE cm | losses | no init | pixels: ATE cm | losses | no init |
|---|---|---|---|---|---|---|---|
| seated (seated, seated with hands) | tuning 1-5 | 1.80 | 0 | 3 of 10 | 2.80 | 3 | 3 of 10 |
| | held-out 101-105 | 1.88 | 1 | 3 of 10 | 1.64 | 4 | 2 of 10 |
| | fresh 201-210 | 1.56 | 0 | 6 of 20 | 4.14 | 11 | 6 of 20 |
| standing | tuning | 1.21 | 0 | 0 of 5 | 1.18 | 0 | 0 of 5 |
| | held-out | 2.20 | 0 | 0 of 5 | 1.21 | 0 | 0 of 5 |
| | fresh | 1.58 | 0 | 0 of 10 | 1.82 | 13 | 0 of 10 |
| fast turns (150-300 deg/s) | tuning | not initialised | 0 | 3 of 5 | 2.27 | 1 | 0 of 5 |
| | held-out | 1.59 | 0 | 2 of 5 | 2.39 | 0 | 1 of 5 |
| | fresh | 2.03 | 0 | 4 of 10 | 428 (diverged) | 2 | 3 of 10 |
| walk | tuning | 3.94 | 0 | 0 of 5 | 16.24 | 1 | 0 of 5 |
| | held-out | 6.51 | 0 | 0 of 5 | 14.15 | 13 | 0 of 5 |
| | fresh | 5.56 | 0 | 0 of 10 | 8.86 | 11 | 0 of 10 |
| low texture | tuning | not initialised | 0 | 4 of 5 | 1.60 | 6 | 1 of 5 |
| | held-out | 4.52 | 1 | 1 of 5 | 2.53 | 0 | 1 of 5 |
| | fresh | 934 (diverged) | 1 | 4 of 10 | 1.65 | 0 | 1 of 10 |
| far | tuning | 1.05 | 1 | 0 of 5 | 7.05 | 0 | 1 of 5 |
| | held-out | 0.99 | 0 | 1 of 5 | not initialised | 0 | 3 of 5 |
| | fresh | 1.72 | 1 | 1 of 10 | 3.96 | 0 | 3 of 10 |

- Read: from pixels the filter initialises in low texture and fast turns more often than from the simulator's tracks, and is worse in walking and far scenes, with more losses on fresh seeds. The seated 2 cm target is met from pixels on one of three seed sets. The filter has not been retuned for real (correlated, drifting) track errors.

Not done in stage 5: any phone image or public dataset (the renderer and its noise models are my guesses, and the front-end was tuned against them); retuning the filter for the front-end's errors; descriptor-based re-finding of lost tracks; per-row rolling-shutter times in the front-end; cost on a phone; the swap between ARKit and the own tracker on a phone; app tests run in a Simulator.

**Stage B (end to end from pixels; app wiring), 2026-12-19: built on branch `camtrack`.** All numbers are synthetic, from rendered images and the simulator on the macOS host; nothing has run on a phone. Details: `core/vio/README.md` ("End to end from pixels").

- App: the Settings switch "Own tracker" stays off by default and saved (its read/write rule moved to `OwnTrackerSetting` in the seam package and is tested there); off, ARKit and the DoF setting are unchanged; `poseSource 2` stays a developer override. While the own tracker is the source, a small floating pill (dark glass, a green, blue or red light and one word: 6DoF, Starting, Limited, Lost, No camera; 2.55 degrees of type; never reserves layout space) shows its health; strings in all 8 languages. `VIOController` hands each frame's 8-bit luma plane to the core as it is (row padding passed as the stride, any resolution, no copy); the recorder still writes reduced PGM luma with `vioTracePixels 1`, and a test replays such a recording through the simulator's image replay. A `[VIO] tracker:` log line every 5 s: images, working size and reduction, features per image, track survival, cost per image and its worst, health.
- Core (ABI 5): the budget reduces the image by powers of two only from the measured frame cost (1280 wide or more first, never under 320), tracks survive the change; honest health (scale moving beyond the filter's own claim, a map gone to infinity, an implausible start-up fit); the start-up fit may free the lever arm; the map is centred on the head at alignment and continues from the last good position after a restart; vectorisable Lucas-Kanade sums.
- Image suite, stage A end against now (median ATE, median scale error with the estimate fitted to the truth, losses, start-up failures, and the largest ATE of a run that said "good" at least half the time):

| family | seeds | ATE cm before / after | scale % (est. on truth) before / after | losses before / after | no init before / after | worst ATE cm of a run reported good half the time, before / after |
|---|---|---|---|---|---|---|
| seated | tuning 1-5 | 2.80 / 2.80 | 18.05 / 19.71 | 3 / 4 | 3 of 10 / 2 of 10 | 2.8 / 37.8 |
|  | held-out 101-105 | 1.64 / 1.48 | 7.14 / 10.96 | 4 / 4 | 2 of 10 / 2 of 10 | 2.0 / 1.7 |
|  | fresh 201-210 | 4.14 / 4.15 | 23.81 / 23.14 | 11 / 12 | 6 of 20 / 6 of 20 | 836.6 / 66.6 |
| standing | tuning 1-5 | 1.18 / 1.17 | 6.60 / 5.98 | 0 / 0 | 0 of 5 / 0 of 5 | 2.2 / 2.1 |
|  | held-out 101-105 | 1.21 / 1.05 | 4.45 / 4.19 | 0 / 0 | 0 of 5 / 0 of 5 | 1.8 / 1.8 |
|  | fresh 201-210 | 1.82 / 1.90 | 16.15 / 10.72 | 13 / 13 | 0 of 10 / 0 of 10 | 11.9 / 12.4 |
| fast turns | tuning 1-5 | 2.27 / 2.14 | 5.84 / 3.85 | 1 / 2 | 0 of 5 / 1 of 5 | 315.0 / 2.1 |
|  | held-out 101-105 | 2.39 / 2.28 | 6.18 / 5.34 | 0 / 0 | 1 of 5 / 1 of 5 | 126.6 / 126.4 |
|  | fresh 201-210 | 428.14 / 5.39 | 12.93 / 3.87 | 2 / 1 | 3 of 10 / 3 of 10 | 460.9 / 5.4 |
| walk | tuning 1-5 | 16.24 / 13.40 | 6.33 / 6.41 | 1 / 1 | 0 of 5 / 0 of 5 | 18.1 / 18.7 |
|  | held-out 101-105 | 14.15 / 16.66 | 3.08 / 3.08 | 13 / 13 | 0 of 5 / 0 of 5 | 415.7 / 43.1 |
|  | fresh 201-210 | 8.86 / 8.86 | 4.00 / 4.00 | 11 / 10 | 0 of 10 / 0 of 10 | 254.2 / 22.3 |
| low texture | tuning 1-5 | 1.60 / 0.84 | 23.49 / 9.26 | 6 / 6 | 1 of 5 / 0 of 5 | 1.6 / 1.5 |
|  | held-out 101-105 | 2.53 / 2.78 | 16.81 / 20.05 | 0 / 0 | 1 of 5 / 1 of 5 | 5.6 / 5.8 |
|  | fresh 201-210 | 1.65 / 1.77 | 8.35 / 4.72 | 0 / 0 | 1 of 10 / 1 of 10 | 3.0 / 2.5 |
| far | tuning 1-5 | 7.05 / 1.78 | 35.60 / 3.26 | 0 / 1 | 1 of 5 / 1 of 5 | 667.6 / 65.3 |
|  | held-out 101-105 | no init / no init | 24.94 / 26.04 | 0 / 0 | 3 of 5 / 3 of 5 | 2.8 / 2.8 |
|  | fresh 201-210 | 3.96 / 3.58 | 10.52 / 9.26 | 0 / 1 | 3 of 10 / 3 of 10 | 4.4 / 4.7 |

- Read: the runs that were metres off while saying "good" (worst 8.4 m) are gone on tuning and fresh seeds (worst now 0.67 m) and reduced on held-out (4.2 m to 1.26 m; one fast-turn run still says good 55% of the time). Scale error improved at the median on all three sets (fresh 9.6% to 6.8%) but **misses the 3% target**; losses and start-up failures did not go down. On the simulator's feature tracks the 6DoF gate's worst runs went from metres to centimetres in thermal, fast turns and low texture. Host cost: front-end 1.9 ms per image at the median, filter about 0.3 ms (one thread).

Not done in stage B: the 3% scale target (longer tracks, re-triangulation and motion-aware start-up not tried); honest health when a scale that is wrong from the start stays wrong on a head that hardly moves; any phone run (the reduction ladder, the pill, the swap and the log line are compiled, not run); the app's tests run in a Simulator; the health checks' constants checked against real data.

**Stage C (review fixes; the switch made complete), 2026-12-19: built on branch `camtrack`.** All numbers synthetic; nothing has run on a phone. Details: `core/vio/README.md` ("Stage C") and `CHANGELOG.md`, and the seam's `CHANGELOG.md`.

- Owner decision carried out: the own tracker is an in-app toggle, off by default and saved; ARKit is the default and unchanged while it is off; `poseSource 2` stays a developer override. The toggle is in the Settings window and in the phone's cog menu (so it can be turned off without the viewer's windows). While it is on, the DoF row says "Own tracker" and does nothing. Caption: "Own tracker is experimental. Off uses the usual tracking." in all 8 languages (`Tools/check_l10n.py` passes). Switching while running swaps sources through the renderer, as the DoF switch does (a new controller each time); a pause resumes from the attitude.
- App and seam: the render thread no longer calls into the core or waits on the capture queue's lock (it reads a published snapshot carried to its display time). The 6DoF pose is shown after 1 s of unbroken good health and left after 0.25 s without it, or at once on lost. The cost reported to the budget is the core call alone. "No camera" is shown only when there is none. The pill is sized from the words. 42 seam tests, exit 0; the app builds for the generic iOS Simulator, exit 0, no warning in the app target; app tests not run (no Simulator).
- Core: honesty fixes (scale known only from its sigma, a 3 s drift window, blind measured against the map's running depth), a RANSAC rescue for a near-field parallax minority, gyro prediction refused across a pause, per-image cost and a wide image that starts halved. The suite gained rolling shutter, dim light, a 1920-wide padded plane, unseen seeds and an absolute ceiling on runs reported good. 79 core tests; `Tools/test_vio_core.sh --cmake` exit 0 with five gates.
- Measured: the worst run reported good is 28 to 43 cm on the four seed sets (was 46 cm to 1.26 m). Scale is 5.2 to 7.2% at the median, **not the 3% target**. Start-up is slower. Rolling shutter and dim fast turns fail, and the tracker reports them as not good.

Not done in stage C: a rolling-shutter model; the 3% scale target; walking runs still 10 to 43 cm off while reported good; a scale wrong from the start-up fit with a small sigma is still reported good (one far run); any phone run; app tests run in a Simulator; arm64 bit-exactness.

**Debug recording the person can send (2026-12-19): built on branch `debugshare`, compiled, never run on a phone.** Owner request: the tracker status pill is a debugging aid, and the debug recording must be a feature of the app that the person chooses to use and to send.

- Status pill: hidden by default. Settings > Own tracker options > "Show tracker status" (saved, off by default; the page exists only while the own tracker is on) shows it. ARKit stays the default pose source and the own tracker stays behind its switch (default off).
- Recording: "Record head tracking" (first called "Record tracker session") on that page starts one (not saved: off at every launch, so a recording only starts by the person turning it on; the developer launch options `vioTrace 1` and `vioTracePixels 1` work in debug builds only), off stops it. It records the motion sensor data, frame times and exposure, the tracker's health and feature-track counts per frame, the camera's reported calibration, thermal level and cost, the phone model identifier, iOS and app version, as afterglow-trace/1 slice "vio" plus `health.jsonl`. Camera images are a separate second switch (default off, warning shown), grayscale, at most 480 wide; they cannot be changed during a recording. A small floating pill (red dot, time, a camera glyph when images are on; no layout space) shows while it runs. It stops by itself at 512 MB or 300 s (60 s with images), or when the camera stops (backgrounding), and the switch is then turned off. Never recorded: names, accounts, serials or UDID, advertising id, location, Wi-Fi or network information, audio, colour; the only free text is a note the person may type when sending.
- Storage and expiry: Application Support (not Files), excluded from backups, 1 GB for the folder (oldest deleted first), each recording deleted 14 days after it was made or last shared. Settings > Recordings lists each with its length, size and whether it includes images; Send, Delete (asks twice) and Delete all (asks twice).
- Sending: Send shows a sheet on the phone's screen (one picture from the recording when it has images, what is inside, an optional note), then the system share sheet with ONE zip (`manifest.json`, `trace.jsonl`, `health.jsonl`, `trace-cam0/` when included). The person picks where it goes. No network code, no analytics, no server, nothing automatic. `DeveloperContact.address` (one constant, one file) holds the developer mailbox (set 2026-12-19); if it were nil only the share sheet would be offered, and with it set a "Send to developer" row prefills a mail (the composer only when the archive is under 20 MB, else the share sheet with the address in the text).
- Mac side: `zsh Tools/vio_replay_recording.sh <archive.zip>` unpacks (checking extractor: regular files only, size and count caps) and replays with `vioeval replay`, with `--images` when included (`core/vio/README.md`, "Replaying a user recording"). The rules are a pure type in the seam package (`TrackerRecordingRules`) with 82 seam tests including an archive built the app's way and replayed.
- Not done: any run on a phone or in the viewer (the Settings pages, the sheets on the phone's screen, the pill's placement and the 14-day purge at launch are unseen); the typed note goes through a field on the phone-screen review sheet, there is none in the viewer; frame lines carry no feature coordinates (the core does not expose its tracks), so a replay without images has nothing to track; the in-viewer text uses the Settings panel's 60 px type floor with no shrinking for notes (line counts estimated per language by `Tools/check_settings_text_fit.py`), but the degrees it subtends were not measured in a headset, and rows can still scale down in long translations; the mail path is unrun on a device. After review: the running recording is protected from send and delete, never-closed recordings are listed as ended early, a full disk or failed write ends a recording as failed, images need two presses, the share folder is swept at launch. Still unrun on a device: all of those lifecycle paths.

## 6. Automated test strategy

Principles: deterministic (fixed seeds, fixed-seed RANSAC, single-threaded replay), fast, hermetic (no network at test time, no attached hardware), nothing boots a simulator, emulator or UI on the owner's host Mac. Plain compiles and `swift test` on the host are fine; heavier runs go to the Hank/Soren/Tart guest through a new simulator-free `tracking` cmd suite in `soren.config.mjs` (the hands/sim plan's M0 determines where suites run; this plan adds one suite entry, not a second runner). One heavy lane at a time.

Tier 0, host (under 30 s): SO(3) and quaternion maths, camera-model project/unproject round trips (error under 1e-6 px) and finite-difference Jacobians, IMU propagation against closed-form constant-rate and constant-acceleration cases, KLT on synthetic shifted images, MSCKF one-landmark toy, floor/plane selection on synthetic clouds, trace round trip, metric code against hand-computed answers, `PosePredictor` with an injected motion source, `VIOController` driven from a trace through the C ABI with no camera, settings migration.

Tier 1, guest:
1. Determinism: replay twice, byte-identical trajectory on one architecture; tolerance across architectures.
2. Synthetic sweep: 20 seeded smoke sequences per push, 300 nightly across six motion classes (slow look-around, fast turn up to 300 deg/s, walk, reach with hand-sized occluders up to about 30% of the lower field, camera cover, low light), a randomised device per seed (section 1a: rates, td -40 to +40 ms, field of view, intrinsics and extrinsic error, IMU noise and bias drawn from a range that spans phone-grade sensors), rolling shutter 0 to 30 ms. Failures print seed and replay command.
3. Fault injection: dropped frames, non-monotonic or duplicated timestamps, NaN or saturated IMU, black frames, zero features, clock jump. Expected: a defined health state and recovery, never a crash or a NaN pose.
4. Recorded-session regression: phone recordings live on the NAS, outside the repo (they contain imagery of the owner's home); only metrics JSON and landmark-only or synthetic goldens are committed. Gate: no more than 10% worse than baseline, plus absolute ceilings from the milestones.
5. EuRoC and TUM-VI subsets as sanity checks, downloaded inside the guest only after the owner approves the download and licence terms are written down.
6. Sanitizers (ASan, UBSan; TSan on the threaded wrapper), compile-only NDK build, per-frame benchmark with a relative threshold (2x regression), mutation check (a deliberately broken parameter must turn gates red).
7. Hand-pipeline replay (with the hands plan): recorded or synthetic image plus VIO pose into the hand solver, scoring in-view fraction and registration error.
8. Sim-to-real gate before any sim-based tuning is trusted: each validated phone's measured parameters (IMU noise, rates, jitter, td, distortion) lie inside the simulator's randomised ranges, and at least 6 algorithm variants (td estimation on/off, rolling shutter on/off, hand mask on/off, feature cap 100/200) rank the same in sim and on real clips (Spearman at least 0.8).

Improvement loop: a parameter or algorithm change goes sweep, then recorded regression, then metrics diff in one guest job; a tuning change is accepted only if it improves both the sim set and the real-clip set (no sim-only wins). Every field failure becomes a recorded or seeded regression case.

## 7. Risks and kill criteria

Numeric kill criteria, fixed now, before any data:

- **K1 (M0v):** on a validated phone the online td estimate is not repeatable within 3 ms over 5 clips, or the capture path drops more than 2% of frames with Vision running, or delivers under 24 fps: fix the capture pipeline first; if unfixable on that device, that device gets F1 (the decision is made at run time from the measured drop rate, not from the model name).
- **K2 (end of M0/M1):** on our own clips both oracles (OpenVINS and Basalt, tuned) lose track more than once per 60 s clip, or exceed 5% path-length drift on more than half the clips: the data domain is the problem; do not write our own estimator; pursue F1 and hand range only.
- **K3 (M4):** at the minimum budget (lowest feature cap, updates on every fourth frame) the core still exceeds its share of the frame interval, or quality at that budget is poor: that session falls back to F1 or ARKit at run time.
- **K4 (M7):** parity gate not met after two tuning cycles: VIO stays opt-in, labelled experimental.
- **K5 (M5):** without LiDAR, pinch false or missed counts regress against the stored baseline and the stereo hand-depth spike is a no: LiDAR-dependent hand modes keep selecting the ARKit source.

Risks:
1. Timing (largest). Camera timestamp versus CoreMotion clock, exposure-midpoint and rolling shutter are assumed zero in code and unmeasured; 10 ms at 200 deg/s is 2 degrees. Mitigation: online td on every device with a wide prior (the simulator draws -40 to +40 ms), validated against an independent measurement in M0v.
2. Capture throughput and threading: the VIO needs every frame; hands never block capture; drop counters in the trace.
3. Domain mismatch: hands fill the lower field, the viewer body may vignette the lens, the phone heats in the viewer, low-texture rooms. No public dataset covers it. Mitigation: own clips, hand masks plus gating, thermal-soak clips, K2.
4. Hardware concurrency: ultra-wide plus wide plus LiDAR may exceed the multi-cam budget; LiDAR depth for hands, occlusion and parallax may be unavailable on this path. Largest threat to hand quality; K5 and the ARKit fallback bound it.
5. ARKit is years of tuning (fused calibration, depth). A from-scratch mono VIO may be worse on blank walls, fast turns and flicker. Mitigation: parity gate, ARKit stays.
6. Scale initialisation when the user sits still: gravity-only init, excitation hint, no hand placement from VIO translation while scale confidence is low.
7. Thermals and CPU: estimator plus Vision plus Metal plus WebKit in a closed viewer. Budgets are CI and M4 gates.
8. Sim-to-real gap: the fidelity gate in section 6; never promote parameters on sim alone.
9. Pseudo ground truth: ARKit has its own drift (about 1% reported, unverified here) and a tag board gives truth only while visible; report each source separately.
10. Licence hygiene: no GPL code copied; OpenVIO (MIT) and Basalt (BSD-3) only with notices; transitive dependency licences (GTSAM, Ceres, OpenGV, Pangolin) unverified, and the core avoids them. Datasets (EuRoC, TUM-VI) need licence checks. No models or data under non-commercial terms, even though nothing is monetised, to keep the project's rights clean.
11. Scope creep into SLAM (loop closure, maps): out of scope; revisit only if M4 drift data says it matters.
12. Privacy: recordings contain the owner's home; recorder is debug-only, off by default, no upload; recordings stay on the NAS.
13. One maintainer, multi-quarter effort: each milestone ships value alone (M2 fixes yaw drift; M5 widens hand range); the C ABI and trace format are the durable assets even if the estimator is swapped.

## 8. What needs a real phone (kept small)

- M0v validation (section 1a: validation only, nothing measured here becomes a constant): online estimates of capture rates, td, IMU rates and distortion against an independent measurement, on whichever phones are at hand; multi-cam and LiDAR concurrency; baselines.
- Reference recordings: tag-board loops, ARKit-wide pseudo-GT sessions, 5 min static drift, scripted reach tasks, 15 min thermal soak. Scripted with an on-screen checklist so the owner only performs the motions; each becomes a permanent replay case.
- On-device CPU, thermal and dropped-frame gates (M2, M4); render-pose latency versus the ARKit source.
- Feel: comfort, jitter perception, tracking-lost behaviour, reach range, passthrough alignment. Owner sign-off at M7.
- Floor-height tape-measure checks and any depth-hardware accuracy check.
- Android: one recorder run per device class, only if demand.

## 9. Dependencies on the other efforts

- **Simulation plan (`simulation-loop.md`):** supplies `afterglow-trace/1`, metrics (ATE, RPE, loss), the `tracking` Soren suite wiring and the sim-fidelity gate. This plan needs its M2 to carry raw IMU and per-frame exposure fields. Its M10/M11 (reference VIO baseline, conditional estimator) are this plan's M0/M3; keep one set of milestones, not two.
- **Hands plan (`hand-tracking.md`):** solver extraction (its M0) must land before this plan touches `HandTracker.swift`; the `PoseSource`/`TrackingFrame` seam is shared; the hand-coverage metric and registration-error scoring are the M5 gates; palm-size and pinch v2 decide how much LiDAR loss costs.
- **Streaming and controllers (`streaming-and-controllers.md`):** independent. Only coupling: a streamed 2D view must not require the tracker; if streaming decodes video on the capture or GPU path, it shares thermal budget with the VIO.
- **Upstream video-playback fork:** independent of tracking. When reviewed, port only the technical fix, credit the author (Co-authored-by trailer plus an acknowledgements entry), and describe content generically with no site names.
- **Soren/Hank:** needs the `tracking` cmd suite, one guest lane at a time, no host simulators.

## 10. Decisions only the owner can make

1. Approve the M0v validation recorder (debug-only, one in-person session, any time; it does not block the simulator-driven milestones) and the 5 to 10 recorded clips of the home, kept on the NAS.
2. Approve printing a tag board (for ground truth) and downloading public research datasets into the guest (licence terms to be written down first).
3. Accept the fallback ladder and kill criteria as written, in particular that F1 (ultra-wide 3DoF with fixed yaw) is a valid, shippable outcome.
4. Accept that ARKit stays the default and that LiDAR occlusion, depth passthrough and table/seat plane classification are not available on the VIO source at first.
5. Fork OpenVIO (MIT) versus a clean-room write: recommended after M0; a clean-room write costs extra weeks.
6. Language and build: C++17 core with a C ABI (recommended) versus a Swift-only core (simpler tooling, harder Android).
7. Whether an Android port is worth any early investment; recommended answer is compile-only CI until real demand.
8. Whether the hand/pose effort order is hands solver first (recommended) or the pose seam first.

## Not verified

No source was edited and nothing was built or run. Not checked by me: the exact Apple API behaviour (multi-cam, LiDAR concurrency, raw IMU rates, timestamp semantics), current hand latency and prediction rms, yaw drift, on-phone VIO cost, OpenVIO repo health and runtime, Basalt mono-inertial support, whether `soren run Afterglow` can run the new suite in the guest, and the third-party accuracy numbers quoted (author-reported). Line numbers for Renderer casts were checked; other line references (Renderer 149, 880 to 905, 1132 to 1142) come from the code reader and were not re-opened.
