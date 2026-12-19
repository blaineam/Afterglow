# Changelog: AfterglowPoseSeam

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
