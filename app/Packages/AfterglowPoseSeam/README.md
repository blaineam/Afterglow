# AfterglowPoseSeam

The app side of the pose-source seam of the own 6DoF tracker (plan `docs/plans/own-6dof-tracker.md`, milestone M1). Foundation and simd only, with time passed in, so it all runs under `swift test` on the host with no Simulator. The capture code that feeds it is in `app/Afterglow/Tracking` (`VIOController`, `ImuCapture`, `VioTraceRecorder`). The portable core is `core/vio` (C++ behind a C ABI, no Apple APIs); this package is the Apple-side adapter and is not part of the core.

```
zsh Tools/test_pose_seam.sh     # 75 tests, about 50 s (the replay tests render their images)
```

## What is here

| Type | What it does |
|---|---|
| `PoseSourceKind` | Which source gives the head pose. ARKit is the default; the DoF setting picks ARKit (6) or the ultra-wide (3) exactly as before. The own tracker is picked by the Settings window's "Own tracker" switch (saved, off by default, captioned experimental) or the hidden developer launch option `poseSource 2`; then the app's forced 6DoF/3DoF swaps do not restart it. |
| `TrackerCamera` | The widest back camera the device lists: ultra-wide, else wide. |
| `PoseExtrapolator` | The arithmetic of the app's `PosePredictor`, lifted out unchanged so it can be pinned by tests. |
| `FloorChoice` | RoomModel's floor rule, lifted out unchanged. |
| `PixelLayout` | 8-bit or 10-bit, video or full range, from the pixel format. |
| `ImuPairer`, `PlatformConvention` | Raw gyro and accelerometer (separate streams, any rates) paired into the core's samples; CoreMotion's units and clock to the core's. |
| `VioBridge`, `Frames`, `ReportedCamera` | The core's C ABI for the app (`pushImage` hands luma to the core's image front-end; `frontEndStats` and the status line report it); the platform's report as the starting guess; poses in the app's conventions (y-up world, ARKit camera axes). |
| `VioDisplay`, `VioDisplayGate`, `PoseHandover` | The core's pose is shown only once its health has been good for 1 s (left after 0.25 s not good, at once on lost), else the motion sensors' attitude (3DoF); a change is handed over without a jump; `preview` reads without moving it. |
| `VioSnapshot` | What the capture queue publishes for the render thread (pose at the frame, health, velocity), carried to a display time by the camera's turn and the velocity (capped at 0.1 s). The render thread never calls the core. |
| `VioTraceLines`, `LumaExport` | afterglow-trace/1 vio lines from a phone (the simulator's reader reads them back bit for bit); optional luma images. |
| `OwnTrackerSetting` | The Settings switch's rule: launch option, else saved value, else off; the saved key. |
| `TrackerBadgeState`, `TrackerLogLine` | What the app's small tracker-health pill shows, and the app's `[VIO] tracker:` log line. |
| `TrackerStatusSetting` | The Settings switch "Show tracker status": the health pill is hidden by default, drawn only while the own tracker runs and the switch is on; the row exists only while the own tracker is on. |
| `TrackerRecordingRules` | The rules of the opt-in tracker recording, in one tested place: what is captured and what never is (the lists the manifest carries), the caps (512 MB a recording, 1 GB the folder, 300 s, or 60 s with images), expiry (14 days from making or last sharing), room to start (512 MB plus 256 MB spare), when one may start (never from a launch option alone in a release build; only while the own tracker runs), images as a separate second opt-in (grayscale, at most 480 wide), the note's cleaning, and the model and version sanitisers. |
| `TrackerRecordingWriter`, `TrackerRecordingStore` | Writes one recording (`trace.jsonl`, `health.jsonl`, `trace-cam0/` only with images, `meta.json`) with a bounded backlog and the byte and time caps; the writer ends a recording as failed when a write fails and checks the time cap from motion samples too; the store lists, deletes, expires and trims recordings (never the one being written: `activeID`), refuses to create one without free space, excludes the folder from backups, sets its file protection (complete unless open), counts a never-closed recording from its trace, and builds the archive and a thumbnail. Foundation only. |
| `RecordingManifest`, `RecordingMeta` | The small human-readable `manifest.json` of an archive, built only from an allow-listed set of keys (no account, name, serial, location or network field exists), with the recording day (no time of day), phone model class, OS and app version, an optional note. |
| `PanelTextFit` | Greedy line-count estimate for a settings note at a given type size and width, so the panel gives each note the lines it needs at full size; `Tools/check_settings_text_fit.py` runs the same arithmetic over every language. |
| `StoredZip` | A zip of stored entries, written (streaming, so a large recording never sits in memory) and read in pure Swift, with safe entry names, CRC checks and no timestamps; the Mac's `unzip` reads it (tested). |
| `DeveloperContact` | The ONE place a developer mail address may be set; it holds the developer's mailbox. If it were nil the app would offer only the plain share sheet. |

## Conventions (axis definitions, not measurements)

- Device axes are CoreMotion's (x along the short side, y along the long side towards the top, z out of the screen). The app's existing convention for an image in the sensor's landscape orientation is ARKit camera x = -device y, y = device x, z = device z. The core's camera is x right, y down, z forward. So the core starts from imu-from-camera = 180 degrees about (1, -1, 0) and no lever arm, and estimates the real mounting online.
- The app's world is y up; the core's is z up: app (x, y, z) = core (x, z, -y).
- CoreMotion's accelerometer reads g with gravity pulling down (screen-up at rest: z = -1); the core takes specific force in m/s^2 (+9.80665 up at rest).
- Frame stamps are converted to the host clock that CoreMotion's stamps use; any remaining offset is the core's to estimate.

## Tests

`PosePredictorCharacterizationTests` pins today's prediction (rotation cap 0.15 s, position cap 0.1 s, velocity above 3 m/s ignored, mean of the last three rates, axis mapping, scoring, history bound, 3DoF start heading). `FloorChoiceTests` pins the floor preference order. `SourceChoiceTests` pins the default, the launch option and the switch (off changes nothing). `ImuPairerTests`, `PixelLayoutTests`, `PoseHandoverTests`, `DisplayGateAndSnapshotTests` and `FramesTests` cover the rest. `VioBridgeTests` drives the bridge from a 30 s simulated seated trace through the C ABI with no camera: its poses equal the simulator's own replay bit for bit, twice, and it is in good health for most of the run; with no feature tracks the core still finds the IMU and frame rates within 1% and never claims a good pose; an image too small to track is refused. `VioTraceLinesTests` reads a phone-format trace back through the simulator's strict reader. `OwnTrackerSettingTests` covers the switch (default off, saved and read back, launch option, `poseSource 2`), the pill's states and the log line, each in its own UserDefaults suite. `RecordedImageReplayTests` writes a recording the phone's way (`vioTracePixels 1`: trace lines and reduced PGM luma) and replays it through the simulator's image replay.

App-side tests in `app/AfterglowTests/PoseSourceSettingsTests.swift` (launch options, the switch and its Settings row, injected motion source) compile with the app's build-for-testing but need a Simulator to run, so they have not been run.

## Not done

- The in-app tracker recording (Settings > Own tracker options) is built and compiled, and its rules, writer, store, archive and replay are tested on the host, but none of it has run on a phone or in the viewer: the Settings pages, the review and share sheets (phone screen), the recording pill, the mail composer path, the purge and temporary-folder sweep at launch, the Next paging of the details page, the two-press images switch and the lifecycle paths (background, kill, full disk) are unrun; the kill and full-disk logic is tested on the host only. "Send to developer" prefills a mail to the developer mailbox in `DeveloperContact.address`; that path is unrun on a device.

- The image front-end (core/vio, ABI 5) now gets each frame's luma plane as the camera gives it (the core reduces it when its budget asks), but it is measured on rendered images only: nothing has run on a phone, so whether the core reaches good health there (and shows its 6DoF pose instead of the 3DoF attitude) is unknown. Switching the source while running stops one source and starts the other (the renderer's swap, as for the DoF switch); the switch itself is tested, the swap on a phone is not.
- The neutral depth type (`HandImage.sceneDepth` as a `DepthFrame`) is not done: it changes the hand tracker, which another team owns right now.
- `room` on `CameraSource` is the concrete `RoomModel` (optional), not a `RoomProviding` protocol; a protocol waits for a second room implementation (plan M6).
- `CMBatchedSensorManager` is not used; the raw `CMMotionManager` streams are.
- Exposure per frame is the device's current exposure duration when the frame arrives, not a per-frame value from the frame's metadata.
- Open from the 2026-12-18 review, not done: no switch to ARKit when the own tracker's quality is poor (the only fallback is the 3DoF attitude, although the plan asks for ARKit where world tracking works; a product decision as much as code); focus is not locked and the per-frame intrinsic matrix is used only when the bridge is created, so a refocus (the wide camera always autofocuses, and it is the fallback without an ultra-wide) is a focal step the core models as nearly constant; two `CMMotionManager` instances run in VIO mode (the predictor's and `ImuCapture`'s) and every IMU callback, the camera delegate and trace writes share one serial queue: untested on a phone; the hand recorder still labels its camera from the DoF setting, not from the pose source (with `poseSource 2` traces say "wide" while the ultra-wide is open). That file belongs to the hands team and is left to them.
- Not compiled in the app since the review fixes: `ImuCapture`, `VIOController` (two more counters in the status log) (these two are now compiled in the app by `xcodebuild build` for the generic iOS Simulator; none of it has run on a phone). `VioTraceRecorder` no longer exists: `TrackerRecordingWriter` replaced it.
