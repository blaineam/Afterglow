# Changelog: AfterglowPoseSeam

## 2026-12-19, stage B: the switch's rule, the health pill's states, the log line (branch camtrack)

- `OwnTrackerSetting`: the Settings switch's rule, moved out of the app so it is tested: a numeric launch option `ownTracker` wins, else the saved value under `setting.ownTracker`, else off; saved as 1 or 0. The app's `Settings` reads and writes through it.
- `TrackerBadgeState`: what the app's small floating tracker pill shows (tracking, starting, limited, lost, no camera) from the core's health, with the light and the degrees of freedom shown; it agrees with `VioDisplay` (6DoF only while health is good).
- `TrackerLogLine`: the app's `[VIO] tracker:` line every 5 s (images, working size and reduction, features per image, track survival, cost per image and worst, health), the same digits in every locale.
- `VioBridge.ok`; the status line reports the front-end's reduction (core ABI 5). The app now hands the camera's luma plane to `pushImage` as it is (row stride passed, no copy); the core reduces it when its budget asks.
- Tests: `OwnTrackerSettingTests` (off by default and the source stays ARKit or the ultra-wide; saved and read back, giving the own tracker for both DoF values; a launch option wins and junk is ignored; with saving off the saved value is ignored; `poseSource 2` still forces the own tracker; the pill follows `VioDisplay`; the log line), each with its own UserDefaults suite. `RecordedImageReplayTests`: a recording written the phone's way (trace lines and LumaExport-reduced PGM luma in `name-cam0/`) replays through the simulator's image replay, every frame finds its image, the front-end works at the recorded size, twice identically.
- 39 tests, `zsh Tools/test_pose_seam.sh`, exit 0 (about 25 s; the replay test renders its images in a debug build). The app builds for the generic iOS Simulator (`xcodebuild build` and `build-for-testing`, signing off), exit 0, no new warning; its tests were not run (no Simulator).

## 2026-12-18, own-tracker switch and image front-end (branch camtrack)

- `PoseSourceKind.resolve` takes `ownTracker` (default false): the app's new Settings switch (saved, off by default, captioned experimental) selects the own tracker like `poseSource 2` does; off, every existing choice is unchanged (tested over both DoF values and launch options).
- `VioBridge.pushImage` documents the core's front-end (it returned `AG_ERR_UNSUPPORTED` before), counts refused images, and `frontEndStats` plus the status line report the front-end. The bridge test now expects a 4x4 image to be refused as too small. The app's `VIOController` sends the luma (whole-factor reduction to at most 640 wide) instead of empty feature frames.
- 31 tests, `zsh Tools/test_pose_seam.sh`, exit 0. The app builds for testing for the generic iOS Simulator (`xcodebuild build-for-testing`, signing off), exit 0; its tests were not run (no Simulator).

## 2026-12-18, review fixes

- `ImuPairer` keeps the last accelerometer readings (64) and pairs a gyro reading delivered after a later accelerometer reading against them. Before, every such reading was dropped without a count (with the accelerometer delivered one reading ahead, all of them). New counters `droppedLate` and `pairedLate`; `ImuCapture` and the `[VIO]` status line report them.
- `PoseExtrapolator.attitudeCameraTransform`: the start-heading correction had the wrong sign and doubled the first heading instead of zeroing it. Fixed; the test now asserts heading zero at five start yaws and a relative turn after. This changes the shipped 3DoF ultra-wide mode once this branch merges (the world's first heading becomes the view's, as its comment always said); `main` still has the old sign.
- App, debug VIO trace recorder: the `VioTraces` folder is excluded from backups (as `HandTraces` is); one recording stops at 1 GB, and older recordings are deleted at the start of a new one to keep the folder under 3 GB (pixels at 640x480 and 60 fps are about 18 MB/s).
- 30 tests, `zsh Tools/test_pose_seam.sh`, exit 0. The app files were not compiled with `xcodebuild` (type-checked alone on macOS where possible).

## 2026-12-18, first version (plan M1 seam, host-testable part; branch tracker-seam)

- `PoseSourceKind`: ARKit (default), ultra-wide 3DoF, own tracker; `resolve` keeps the DoF setting's behaviour and only the hidden launch option `poseSource 2` selects the tracker. `TrackerCamera`: ultra-wide, else wide. `ThermalLevel`.
- `PoseExtrapolator`: PosePredictor's arithmetic lifted unchanged (history of 64, interpolation, rotation extrapolation capped at 0.15 s at the mean of the last three rates, position capped at 0.1 s, velocity above 3 m/s ignored, scoring). `MotionReading` for an injected motion source.
- `FloorChoice`: RoomModel's floor rule lifted unchanged (labelled floor of at least 0.3 m2, else lowest level plane of at least 1.0 m2 at least 0.9 m below the head and not a table or seat; rays at least 0.7 m below the head kept 10 s).
- `PixelLayout`: the 8/10-bit, video/full-range rule ARController and UltraWideController each had.
- `ImuPairer` and `PlatformConvention`: raw gyro and accelerometer paired by interpolation at the gyro stamps, no rate assumed; CoreMotion's g readings to specific force; seconds to nanoseconds.
- `VioBridge` and `Frames`: the core's C ABI for the app, platform-reported camera as the starting guess, the axis changes between CoreMotion, ARKit and the core, poses in the app's conventions with the core's current mounting estimate.
- `VioDisplay` and `PoseHandover`: show the core's 6DoF pose only while its health is good, else the attitude (3DoF), without a jump at a change.
- `VioTraceLines` and `LumaExport`: afterglow-trace/1 vio lines from a phone; optional 8-bit luma as PGM.
- 28 tests, 2.5 s (12.6 s with a clean build): `zsh Tools/test_pose_seam.sh`.
- Found while pinning behaviour: the 3DoF attitude's start-heading correction doubles the first heading instead of zeroing it (its comment says it zeroes it). Pinned as shipped in `testThreeDoFAttitudeIsLevelAndItsFirstHeadingIsDoubledAsShipped`, not changed.
