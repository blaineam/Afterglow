# Changelog: AfterglowPoseSeam

## 2027-01-01, recordings that help the hands (branch claude/steadier-hands)

A tester sent "hand tracking recordings" that were four archives of the head tracker: two recordings of a few seconds, one of them three times, with nothing about the hands in them.

- `HandRecordingArchive` and `HandRecordingManifest`: one zip of a hand recording's parts with a manifest that says what it is (the shape of the person's hands, the path of their head), names without the time of day, a fixed list of keys under test. The app's Settings > Send hand trace to developer uses it.
- An archive's name ends in a mark made from the recording's bytes (`contentMark`), not a random one: the same recording sent again has the same name. `buildArchive` lost its `suffix`.
- `RecordingMeta.camera` and the manifest's `camera`: "wide" or "ultra-wide". The received recordings report a focal length that fits the wide camera (1438 px on a 1920 px image, about 67 degrees) where the own tracker should open the ultra-wide, and nothing in them could settle it.
- `TrackerRecordingRules.shortSeconds` (10 s): shorter recordings are kept and can be sent; the list says that longer helps more.
- Not changed, and checked: the features per frame are counts only, by the promise in `capturedItems` ("not where they were"). The 2.25 s before full position in both received recordings is the display rule working: 1.25 s until the tracker's health is good, then the 1 s it must stay good (`VioDisplayGate.enterS`).
- App: the row is "Record head tracking" (was "Record tracker session"); the details page and the review sheet say that it is not the hands.

## 2026-12-19, review repairs (branch debugshare)

- Rebased onto the current main (the license files are no longer touched by the branch).
- `Tools/vio_replay_recording.sh`: unpacks with a checking Python extractor (regular files only, so symlink entries are refused; entry-count and total-size caps; resolved paths must stay in the output folder); manifest text is printed raw with control characters replaced.
- `TrackerRecordingWriter`: the time cap is also checked from motion samples; a failed write ends the recording as `failed`. `TrackerRecordingStore`: `activeID` hides the running recording from delete, delete all, trim and archive; `create` throws `notEnoughSpace` without room for a whole recording plus 256 MB; never-closed recordings are counted from their trace and flagged `incomplete`; folder file protection is complete-unless-open. `TrackerRecordingRules.hasRoom`, `freeSpaceMargin`. `PanelTextFit`.
- App: one send at a time, the share folder is cleaned per send and swept at launch, a failed build says so; the switch turns off with a note saying why; images need two presses; settings notes get the lines they need at 60 px (no shrinking) and the details page pages itself; the consent line sits directly above the switch; a debug launch option no longer loses the switch while the own tracker is only starting.
- Tools/check_settings_text_fit.py. Tests: 82 (`zsh Tools/test_pose_seam.sh`, exit 0).

## 2026-12-19, the tracker status pill is a setting, and an opt-in tracker recording the person can send (branch debugshare)

- `TrackerStatusSetting`: "Show tracker status", saved, off by default; the health pill is drawn only while the own tracker runs and it is on; the Settings row exists only while the own tracker is on.
- `TrackerRecordingRules`, `TrackerRecordingWriter`, `TrackerRecordingStore`, `RecordingManifest`/`RecordingMeta`, `StoredZip`, `DeveloperContact`: the in-app recording (see README). Replaces the app's developer-only `VioTraceRecorder`. Caps lowered for in-app use: 512 MB a recording (was 1 GB), 1 GB the folder (was 3 GB), 300 s (60 s with images), images at most 480 wide grayscale (was 640); expiry 14 days. Recordings live in Application Support (not Documents, so not in Files), excluded from backups. `health.jsonl` is new (health word and feature-track counts per frame; counts only). The frame lines still carry no feature coordinates (the core's front-end does not expose them), so a replay re-derives tracks from the images when they are included.
- `LumaExport.readPGM`.
- Tests (75 in all, `zsh Tools/test_pose_seam.sh`, exit 0): rules (caps below the developer recorder's, no start from a launch option in a release, nothing records with the switch off, images are a second opt-in, expiry, trim order, note cleaning, model and version sanitisers, no invented address, the pill's default and row rule), zip (CRC, round trip, the system `unzip -t` agrees, unsafe names refused, corruption caught, no timestamps), store and writer (list, delete, delete all, expiry, trim, killed recording, excluded from backup, manifest keys allow-listed and nothing of this machine in it, archive contents with and without images, caps stop the writer, nothing written before begin or after finish), and `TrackerRecordingReplayTests` (an archive built the way the app builds it, unpacked with the system `unzip`, replayed with images through the front-end twice identically, and without images).
- App (compiled with `xcodebuild build` and `build-for-testing` for the generic iOS Simulator; nothing run): Settings pages, the recording pill, the review and share sheets, the purge at launch; `vioTrace 1` and `vioTracePixels 1` are honoured only in a debug build.

## 2026-12-19, stage C: review fixes (branch camtrack)

- `VioDisplayGate`: the display decision with hysteresis. The core's 6DoF pose is shown once its health has been good for 1 s without a break and left after 0.25 s without good, at once on lost. Before, `VioDisplay.choose` was applied to every frame, so health flickering at the edge of an honesty check swapped the shown pose (and re-anchored the handover) every few frames. `changes` counts the swaps for the rate-limited log.
- `VioSnapshot`: what the capture queue publishes after each frame (pose at the frame, health, velocity), with `transform(at:cameraTurn:)` to carry it to a display time (rotation by the camera's own turn from the motion sensors' attitude, position by the velocity for at most 0.1 s and not above 3 m/s, the same caps as `PoseExtrapolator`). `VioBridge.snapshot(at:)` makes one. The app's render thread no longer calls into the core: before, it took the lock the capture queue held through the whole of `pushImage` (milliseconds) every frame.
- `PoseHandover.preview`: what `show` would return, without moving the handover. The capture queue (hands' camera pose) uses it; only the render thread moves the handover.
- `VioBridge.noCore`, for a push with no core.
- App (`VIOController`, compiled, not run): the core belongs to the capture queue and is never called under a lock; the frame cost reported to the budget is the core call alone (not the recorder or the stats); a refused image is logged once with its code (the core keeps the frame's timing itself now); the pill says "No camera" only when the camera could not be opened, delivers an unusable format or about 2 s of frames gave the core nothing usable, else "Starting"; the pill follows the gate. The display swap is logged once per change and the 5 s status line counts the changes. The pill's width is measured from the widest word in the current language at full size (no shrinking under the 2.5 degree floor). While the own tracker is on, the DoF row in Settings shows "Own tracker" and does nothing, and the phone's cog menu dims its 3DoF item and has an "Own tracker" toggle, so it can be turned off without the viewer's windows. The caption reads "Own tracker is experimental. Off uses the usual tracking." in all 8 languages.
- Superseded: the 2026-12-18 entry's "whole-factor reduction to at most 640 wide" was replaced on 2026-12-19 (stage B): the app hands the luma plane over as it is and the core reduces it only when its budget asks.
- Tests: `DisplayGateAndSnapshotTests` (flickering health never swaps; enter after 1 s, short dips kept, lost at once, 0.25 s of degraded leaves; `preview` does not move the handover and agrees with `show`; the snapshot is carried by the turn and the velocity, capped at 0.1 s, not at a runaway speed). 42 tests, `zsh Tools/test_pose_seam.sh`, exit 0. The app builds for the generic iOS Simulator (`xcodebuild build` and `build-for-testing`, signing off), exit 0, no warning in the app target; its tests were not run (no Simulator).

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
