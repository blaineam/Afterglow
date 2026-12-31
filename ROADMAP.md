# Roadmap: from a demo lobby to a product

> The repository was restructured on 2026-11-07: the native app is in `app/`, the earlier
> Unity app whole in `unity/`. Entries below about the Unity app refer to that folder.


Fork of [brenpoly/CardboardXR](https://github.com/brenpoly/CardboardXR) (upstream `v1.0.0`,
Apache-2.0; this repository is now AGPL-3.0-or-later), built for the **iPhone 18 Pro Max** in brenpoly's printed viewer. Upstream is a
very good prototype: 6DoF, passthrough, camera-tracked hands and a handful of demos in a Cardboard
viewer. The goal here is a **free, open-source product** that people can install, use every day
and trust: a home screen with three browsers — **Media** (the Photos library and files), **Web**
(WebXR pages Safari cannot show) and **Files** — plus the games, on a foundation that is measured,
not assumed.

This file is the plan and the honest state. Where it says *done* there is code; where it says
*verified* that code has run on the phone and the session log says so. The two are not the same,
and the gap between them is most of the work.

## Standing scope

These standing decisions bound the plan below. Users see the same limits in
[How Afterglow works](docs/HOW-IT-WORKS.md#scope); contributors see them in [CONTRIBUTING.md](CONTRIBUTING.md).

- **Original games.** Afterglow XR will not copy other games' IP or make clones of popular game
  titles. New bundled games stay original.
- **Pull requests.** The project is open source and accepts pull requests regardless of how they
  were built, as long as a human has properly tested and verified that the change is reliable
  before merge.
- **Languages.** The app ships in nine languages: English, German, Spanish, French, Italian,
  Japanese, Korean, Brazilian Portuguese and Simplified Chinese. There are no plans to expand
  beyond these or to add right-to-left (RTL) language support.
- **Content through WebXR.** Afterglow has a full WebXR browser capable of loading any web-based
  WebXR experience. New content and experiences can be built and distributed through WebXR
  without a pull request or App Store review.
- **No SteamVR or game streaming.** There are no 6DoF controllers that can pair to an iPhone,
  which most VR experiences require, and Moonlight and similar solutions are proprietary. There
  are no plans for SteamVR or similar game streaming apps beyond what the browser may already
  support. Gamepad support for Afterglow's own games stays on the list below.

---

## Where it stands (2026-11-05)

| Asked for | State |
|---|---|
| Spatial **photos** from the Photos library | Done (`AfterglowPhotoLibrary.mm`, HEIC stereo pair via ImageIO). Verified in the Simulator with a drawn stereo HEIC (2026-11-05); **not verified on the phone.** |
| Spatial **video** from the Photos library | Done (`AfterglowSpatialVideo.mm`, MV-HEVC both layers via `AVPlayerVideoOutput`, zero-copy Metal, iOS 18+). Built 2026-11-04, **never launched on the phone.** |
| **Media browser** | Since 2026-11-05: the whole Photos library as a thumbnail grid with filters (All, Spatial, Panoramas, 360, Videos); panoramas on a cylinder sized from the picture's shape; 2:1 stills on the sphere; flat photos and library videos on the screen; the kind comes from the library's subtypes and the aspect, and the Format button overrides it. Since 2026-11-06: albums, and a file's own metadata (spherical-video boxes, GPano) read before its name or shape. Verified in the Simulator with drawn fixtures. The panorama's angular height (60°, so a 4:1 panorama spans 240°) is a guess until a real iPhone panorama is checked on the phone. |
| **WebXR browser** | Page on a quad at ~12 fps, gaze + pinch + tap click, gaze-edge and gamepad scroll, address bar with back/forward/reload and a bookmark star, tabs (restored next time), start page with bookmarks and history, on-screen keys, Bluetooth keyboard, on-device dictation, saved logins in the Keychain, `immersive-vr` full screen with page-side stereo and barrel distortion from the app's own lens numbers. Window and taps verified on the phone 2026-11-06. An immersive session used to end a third of a second after it started on the phone: the page's events in the log showed WebKit firing a window resize with nothing changed as the app took the screen, and the page's resize handler disposing its renderer; the shim now swallows a no-change resize during a session, and the web view is never moved or resized (confirmed on the phone 2026-11-06). The page then drew wrong from its second frame: the shim's distortion pass left its GL state behind for three.js, which caches state and skipped setting it back; the pass now draws through its own vertex arrays and restores everything it touches, and a three.js 360-video page renders in stereo in the Simulator (2026-11-06, to be confirmed on the phone). Every video is kept inline, out of the phone's own full-screen player. The `web 1` launch option opens the browser at start. During a session the layer canvas moves to the end of the body so a player's toolbar in another stacking context can't draw over it, and the eye buffer is the screen's pixels times `renderScale` rather than the 1024x768 window times the pixel ratio (3072x2304 → 2868x1320 on an iPhone 18 Pro Max), both Simulator-verified 2026-11-06. A pinch or a short tap during a session is a `select` (with `selectstart`/`selectend`) on the gaze input source; until 2026-11-06 nothing called the bridge's Select, so pages never got one. The gaze sends pointer/mouse moves (with over/out) to what is under it, as a mouse would, so hover menus and players that hide their controls without mouse movement behave; the hover logs what is under the gaze and whether the page covers the app's dot. (The taps that missed a page's buttons on 2026-11-06 had clicked a canvas the page itself laid over them, which the log's "clicked canvas (not actionable)" showed and the page's author fixed on the page.) The page's console and any session end's stack reach the session log. Missing: text selection, downloads, `immersive-ar`, hand input sources, floor-relative spaces from the real floor, a web view per tab. iOS only. |
| **Two hands** | Done (`723c064`, `aede100`): two `TrackedHand` slots, XR Hands fed left and right. Broken on the phone at its first device run (2026-11-06): the landmarker scored every crop about 0.13 presence. Since 2026-11-06 the iPhone finds hands with Apple's Vision hand pose on the Neural Engine (`VisionHandPose`, `AfterglowHandPose.mm`): both hands, 21 landmarks each, presence and handedness from Vision, the 3D shape from the landmarker fitted to those landmarks; the CPU palm detector is off (`handModel 1` for comparison). Confirmed on the phone 2026-11-06 once the image went to Vision upright: Vision 5 ms + landmarker 20 ms per image at 15 images/s, presence 0.7–0.8, pinches land. *Show tracked hands* (Settings) draws the joints over the camera image, and they sit on the real hand since the joints follow passthrough's image axes (confirmed on the phone 2026-11-06). WebXR pages get them as hand input sources (2026-11-06). In 3DoF the tracker reads the rear camera as a plain feed (WebCamTexture, as the pinch sensor did) with the head's own pose and a field-of-view focal length, so hands, pinches and pointing work without the room tracked; `hands3dof 0` goes back to the plain pinch sensor (2026-11-06, to be confirmed on the phone). Next: the 165 ms result latency. |
| **UX** | A **home screen** since 2026-11-05: Media, Web, Files, Play and Settings above the settings panel, open as the app starts, with a Play page for the games and the old checkerboard lobby kept as *The Room*. The room scan no longer blocks the cold start: it runs, with its panel, when an app that places things opens. Still a prototype's inside Media: five text rows a page in the one player, which Files reuses filtered to the copied-in videos. |
| **Performance** | Device log of 2026-11-06 (iPhone 18 Pro Max, Home scene in 6DoF passthrough, no browser): 111–115 fps against a 120 target, 2–4 % late frames, worst frame 43–47 ms, typical CPU 8.3 ms (main 3.7, present wait 4.6, GPU 1.7), thermal nominal. The 2026-11-03 log had 55–77 fps with 13–26 % late and ~50 ms present-wait hitches with the browser window up; the browser case is to be measured again. |
| **Passthrough** | Fixed 2026-11-06 from the phone's log: ARKit hands a display transform built for portrait, and turning its crop gave a picture 1.75× taller than wide that stretched as the head tilted. The whole image is now mapped from first principles (73° × 58° at true size) and, by default, magnified uniformly to fill the view, with a soft rim; a setting shows it at true size instead. Ran on the phone 2026-11-06: the log says `Image 69 x 54 deg shown magnified 2.00x to fill the view`, i.e. the wide camera's 4:3 image (ARKit's 22 world-tracking formats are all that camera, 1920×1440 down to 1280×720; no ultra-wide) can't reach the lenses' view at true size, and the fill hit its 2× cap, which makes the room look twice as close. Whether that or *True size, a window* (the `ptFill` setting) is the better default is for eyes in the viewer; a middle setting (fill sideways only) is a candidate. |
| **Optics** | Until 2026-11-05 the rig defaulted to **Cardboard v1** — the wrong lenses for every viewer this project knows — unless a QR code had been scanned. The printed viewer's profile is now the default, and the scan screen offers the built-ins. |
| **Desk testing** | New: the Editor runs 6DoF in AR Foundation's XR Simulation (a synthetic room), and both the Editor without it and the iOS Simulator run 3DoF with drag-to-look (`DeskHeadLook`). `Tools/ios_sim_build_and_run.sh` builds and launches on a simulator — **verified 2026-11-05**: the app runs on an iPhone 18 Pro Max simulator, defaults to the printed viewer's optics and falls back to 3DoF. |
| **Distribution** | Its own repository since 2026-11-05: [blaineam/Afterglow](https://github.com/blaineam/Afterglow), public (renamed from CardboardXR the same day; the old address redirects). CI runs the script and workflow checks on every push; the EditMode tests and the tag-triggered Android APK + unsigned iOS IPA builds are written but **wait on a Unity licence in the secrets**, so neither has run yet. Until then, Android via `Tools/release_android.sh` and iOS from source. |

Unity 6000.6.0f1 is installed; the C# compiles and all 342 EditMode tests pass (2026-11-06).

---

## Phase 1 — Foundation

Everything else sits on this, and three of the newest features have never run on the device.

- **Verify on the phone**: two hands, spatial photo and video playback, the media browser and a
  real panorama, library videos, the passthrough's shape and fill, the browser's taps and tabs, an
  immersive WebXR session. Each gets a session-log line that proves it, and a
  KNOWN_ISSUES entry for what it does badly. The current build was installed on the iPhone 18 Pro
  Max on 2026-11-05 but not launched: the phone was locked (`zsh unity/Tools/ios_launch.sh` once it
  isn't).
- **Default optics** — done: `ViewerParams.AfterglowViewer` (Cardboard v2 lenses centred on the
  phone's width, which is where brenpoly's carriage puts them: bores at x = 0.0 in the STEP,
  64.0 mm apart) is the rig's default; the scan screen offers *Printed viewer*, *Cardboard v2*,
  *Cardboard v1* and remembers the pick.
- **Desk mode** — done in code, see below. Fixture media for the simulator's Photos library:
  done 2026-11-05 (`Tools/sim_add_media.sh` draws and adds a 360 still, a panorama, flat photos,
  a spatial HEIC and two videos). To do: the Editor's XR Simulation environment checked against
  the room scan.
- **Frame pacing**: find the ~50 ms present-wait hitches (they are *not* CPU time: main 0.6 ms,
  GPU 1.5 ms, present wait 51 ms), then choose a frame target that holds — 120 only if it really
  does with the browser or a hand in view, else 90 or 60, and say which in the log. 60 is the
  default since 2026-11-06 (`fps 120` opts in), and the camera drops to 30 Hz while no hand is up
  and passthrough isn't showing (a page has the screen, or passthrough is off), back to 60 within
  half a second of either; both to be measured on the phone.
- **Settings in the app** — done in code: `SettingsScreen`, from the panel's Settings button, with
  frame rate, render scale, MSAA, focus-wheel offset, brightness, UI size, hand rate, 3DoF/6DoF
  start, room scan at start and the boundary warning, saved through `Settings` (`PlayerPrefs`
  under the launch option's own name; a launch flag still overrides for one run). **Verified in
  the Simulator 2026-11-05**: opens from the panel, pages, shows the saved values. To verify on the
  phone: that the rows read through the lenses, and that a frame-rate change really changes the
  display's refresh rate.
- **Home** — done 2026-11-05: `HomeScreen` replaces the lobby and app library with Media, Web,
  Files, Play and Settings; the lobby is the Play section's *Room*; a new `Home` scene (a grid floor
  under passthrough) is where the app starts and *Leave* returns to; the room scan moved into
  `RoomScanPrompt`, shown when an app with `ScanSurfaces` opens in 6DoF. Web is disabled off iOS and
  says so. **Verified in the Simulator 2026-11-05**: the screen opens over the Home scene at start,
  Web opens the browser, Play turns the page and The Room loads from it. Not exercised there:
  *Leave*, *Files* and the *Settings* tile (the Simulator's screen gear doesn't take injected taps,
  and a palm needs a camera), and the scan prompt, which needs 6DoF and so the phone.
- **A repository of its own, with CI** — done 2026-11-05: `github.com/blaineam/Afterglow`
  (`origin`; brenpoly's stays as `upstream`). `ci.yml` checks scripts, workflows and the Unity
  version on every push and runs the EditMode tests when a licence is in the secrets; `release.yml`
  builds the Android APK and an unsigned iOS IPA on a `v*` tag into a draft release. To do: add the
  licence secrets and watch the first Unity jobs — the iOS archive step (Xcode on `macos-26`,
  unsigned) has never run.

## Phase 2 — Media browser

- **Photos as a grid** — done 2026-11-05: thumbnails from `PHCachingImageManager`, filters
  *All · Spatial · Panoramas · 360 · Videos*, newest first, eight a page for a gaze
  (`VideoDemo`, `PhotoLibrary`). **Albums** — done 2026-11-06: an Albums page lists the smart
  albums with something in them (Favorites, Recents, Panoramas, Videos, Live Photos, time-lapses,
  slo-mo, screenshots) and the user's own, each with its count, and picking one lists it in place
  of the whole library, filters and all. Verified in the Simulator.
- **Panoramas** — done 2026-11-05: `PHAssetMediaSubtypePhotoPanorama` or a shape wider than
  2.4:1; a **cylindrical band** (`VideoSphere.ShowPanorama`) whose width follows the picture's
  aspect at 60° of height, so a 4:1 panorama spans 240°. The 60° wants checking against a real
  iPhone panorama on the phone.
- **360 stills** — done for the library and the Media folder by a 2:1 shape (3 % tolerance), and
  since 2026-11-06 by **GPano** XMP in a JPEG, which also gives a cropped sphere's exact span and
  height (`MediaMetadata`), so a photo sphere wraps all the way round whatever its proportions.
- **One player**: format from **metadata** — done 2026-11-06 for files: MV-HEVC layers (the
  library's spatial videos), the spherical-video v2 boxes (`st3d`, `sv3d`/`proj`/`equi`, with the
  bounds that make a VR180 file) and v1's `uuid` XML are read from a file in the Media folder
  before its name tags are. Library videos still go by shape (2:1 is 360): their boxes would need
  the file read through `PHAssetResource`, which is a download for an iCloud item, so that waits.
  A cubemap or mesh projection is drawn as 360, the nearest the player has.
- Flat photos and videos on the screen — done 2026-11-05, as the spatial ones are.

## Phase 3 — Files

- iOS document picker (`UIDocumentPickerViewController`) — done 2026-11-05: the browser's *Import*
  button (`FilePicker`, `AfterglowFilePicker.mm`) copies picks into the app's `Media` folder, which
  Finder and the Files app can already copy into. Android's SAF picker: not until there is an
  Android device to test on.
- Images and videos both, into the same player — done 2026-11-05: JPEG, PNG and HEIC in the folder
  are listed with thumbnails, sized from their headers on iOS and sorted by shape (a 2:1 still, a
  panorama, a photo), and a spatial HEIC shows per eye. Off iOS, Unity reads JPEG and PNG itself
  and a HEIC waits for the phone. Verified in the Simulator with the drawn fixtures copied into the
  folder; the picker itself opens there but its native sheet takes no injected taps, so a real pick
  waits for the phone.

## Phase 4 — Web

- A browser's chrome — done 2026-11-06: the address bar at the top with back, forward and reload,
  a tab strip above it (one web view, so a tab left behind reloads when returned to), the window's
  own controls below, and a screen tap clicks the page where the gaze is, as a pinch does (taps
  did nothing before, which is why the start page's links went nowhere on the phone).
- **Bookmarks, history, tab memory, saved logins** — done 2026-11-06 (`BrowserStore`,
  `Keychain`): a star in the address bar keeps a page; the start page lists the bookmarks and the
  dozen most recent pages with *Clear history*; the open tabs are restored on the next open; a
  submitted login form brings a *Save the password?* bar (the Keychain, this device only, unlocked
  only) and a page with a login form brings *Fill the saved login?*. Verified in the Simulator up
  to the prompt; the fill wants a real sign-in on the phone. To do: a web view per tab so a tab
  keeps its scroll and its typing (today a tab left behind reloads when returned to).
- `immersive-ar` over the passthrough — done 2026-11-08: the page draws see-through over the app's
  own passthrough in 6DoF, with hit tests against the room's planes and the floor. To be confirmed
  on the phone (the Simulator has no camera).
- **Hand input sources** — done 2026-11-06: an input source per tracked hand with the 25 WebXR joint spaces
  (`getJointPose`, `fillPoses`, `fillJointRadii`, `inputsourceschange`), posed every frame from the
  tracker's 21 joints (metacarpals midway between wrist and knuckle), a pinch as that hand's select.
  Confirmed on the phone 2026-11-06. The pointing ray was too jittery to aim a wand, so it now runs from
  an estimated shoulder (down and to the side of the head) through the palm, and both it and the joints
  go through One Euro filters in the shim (steady at rest, quick in a sweep); to be confirmed.
- `local-floor` from the floor ARKit found rather than a fixed 1.6 m — done 2026-11-08.
- Measure an immersive session's frame rate honestly and say in the start page what to expect —
  done 2026-11-08: the page's drawn rate goes to the log every five seconds, and the start page
  says what the last session averaged.

## Phase 5 — Distribution

- **TestFlight** for iOS, with the unsigned IPA on GitHub releases for people who sideload.
- The Android APK on releases as today; Play later.
- App Store as a bonus. The browser is `WKWebView`, which is WebKit, so guideline 2.5.6 is met;
  the risk is reviewers' view of an app that is a window onto arbitrary content.

## A native port? (2026-11-06)

The phone cooks and the frame rate falls, and the question came up whether Unity is the right
foundation at all. The honest picture:

- **Where the heat comes from** is work that any engine would do: ARKit world tracking, the
  camera at 60 Hz, hand models on every image, stereo rendering at the screen's resolution, and a
  WKWebView page. Unity adds its own tax on top: a C#/IL2CPP runtime, URP's render passes, Sentis
  running the hand landmarker on the CPU (there is no Neural Engine backend), native plugins
  bridged through strings and `DllImport`, and no way to render both eyes in one pass the way
  Metal's vertex amplification does. On the iPhone 18 Pro Max that tax was visible: the
  landmarker's crop sampling and CPU inference at 70–90 ms an image once the frame was busy,
  ARKit starved to 1–11 camera frames a second, "serious" two minutes in.
- **What a native app would be**: Swift, ARKit for tracking and the camera, Vision for hands
  (already what the app uses), Core ML on the Neural Engine for any further model, Metal with
  vertex amplification for stereo and the lens distortion in one pass, AVFoundation and Photos
  for media (already native plugins here), WKWebView with the same WebXR shim (pure JavaScript,
  it ports as is), and SwiftUI or a small Metal UI for the panels. Android would be dropped,
  which the owner is fine with: there is no Android device to test on.
- **What it costs**: a rewrite of the stereo rig, the home scene, the media player, the games
  and the UI, with the browser, the hands, the media plugins and the shim carried over. Weeks of
  work, phased so the Unity app stays usable until the native one reaches it: (1) stereo rig,
  head tracking and passthrough; (2) hands and pinch; (3) the browser and WebXR; (4) media;
  (5) Home, settings, the lock and the environments; (6) games.
- **Phase 1 started 2026-11-06** in [`app/`](app/) (Swift, SwiftUI, Metal, ARKit;
  `Tools/native_build_and_run.sh`): both eyes in one pass by vertex amplification, the lens warp
  ported from `LensDistortion.cs` and unit-tested against this app's logged field of view, ARKit
  world tracking with the head predicted ahead by the gyroscope, passthrough at the camera's true
  field of view, a procedural synthwave surrounding, and this app's `[Frames]`/`[Thermal]` log
  lines for comparison. Its README carries the five-minute run next to this app's numbers.
- **Phase 2 done 2026-11-06**, the same day: Vision hand pose on the Neural Engine at 30 images/s,
  the hands placed by LiDAR depth and `HandGeometry` (ported, tested), pinch with hysteresis held
  through hidden tips and fast moves, hands drawn over the view, a grab-a-cube demo. Also a
  3DoF mode on the ultra-wide (`dof 3`), since ARKit cannot use or run beside that camera on the
  iPhone (measured).
- **Phase 3 built 2026-11-06, proven in the Simulator**: the browser on WebKit with the shared
  shim, helper and start page, tabs as web views of their own, private tabs, history and
  bookmarks, logins in the Unity app's Keychain format, a gaze keyboard and chrome as panels
  in the scene, dictation, the double tap on the viewer, and immersive WebXR sessions (both
  eyes lens-warped by the shim, the pose and hands pushed). The toolbar (quick toggles, recent
  apps, More) and the menu with the settings behind it are in. To be tried on the phone.
- **Phase 4 built 2026-11-06, proven in the Simulator**: the Photos library's albums and items,
  spatial photos with an eye each, flat pictures and videos in a frame, panoramas on a cylinder,
  360 and 180 (mono, SBS, TB), fisheye, the player's controls and format cycling, spatial MV-HEVC
  video through tagged buffers (untested without a spatial video), then the Files app (a
  bookmarked folder streamed in place, searched from the keyboard) and the file metadata reader.
- **Surfaces, occlusion and places built 2026-11-06**: ARKit planes drawn with the Unity marks,
  LiDAR depth written into the eyes' depth buffer so placed things hide behind the room, and a
  Places panel choosing the synthwave scene, the real room, or a 360 photo from the Media folder
  as the surroundings. Proven in the Simulator with a synthetic floor and wall; detection and
  occlusion need the phone.
- **Recording and casting built 2026-11-06**: one eye to an H.264 movie in Documents/Recordings
  and Photos (proven in the Simulator), and an external-display scene that shows the left eye
  flat on a mirrored Apple TV (untested).
- **Games built 2026-11-06**: a game host over the overlay system and seven games (paint, the
  alien blob shooter with a punch to fire, the vacuum cleanup on the floor, a toy box with
  gravity and surface collisions, putting golf, a grid flight, the portal), each run by script in
  the Simulator with a synthetic hand; then the rhythm game on a built-in synthesiser's beat, and
  controllers through the GameController framework (A select, B back, sticks scroll and look,
  motion kept for a 3DoF pointer).
- **Windows, Home, settings, lock, music, branding built 2026-11-06 evening** (the owner's
  second list): a window manager with title bars (move, size, minimize, close), several windows
  at once, a Home menu, a settings window, the passcode lock with headset-removal detection,
  Apple Music controls, the bundle id taken over from the Unity app with its icon; and any 360
  photo from Photos, the Media folder or Documents/Environments as a place, three real
  photospheres bundled (a beach cottage at night, an evening meadow, a clear desert night), with
  AI photosphere
  generation behind an API key file; the Apple Watch app (its double tap is the primary
  action, the crown scrolls) built the same evening, and the games rebuilt as lit experiences
  on a mesh scene (generated meshes, materials, one sun with a hemisphere, blob shadows, glow
  sprites, particles): the toy box's seven part-built toys and its hidden wake-up button that
  sets them driving, waddling, launching, marching, flying, bouncing and spinning, a putting
  green, a blob arena with waves, a coaster with rails and arches, a stone portal, dust bunnies,
  gems on rails for the rhythm game.
- **First phone round, 2026-11-07**: the panels were unreadable through the lenses and the UX
  a pile of button grids. Remade the same night: one glass design language with type sized
  for the lenses (2.5-3 degrees), a Home launcher at start over the surroundings, traffic-light
  window controls, a dock, a browser chrome with the address, paged Photos albums; a phone
  view (one eye, taps select, double tap for the system keyboard, drags scroll and swipe); the
  pinch rebuilt on an index-curl rule instead of LiDAR tip depths; the wrist held at the image's
  edge.
- **Second phone round, 2026-11-07, batches one and two**: the pinch no longer gates on the
  index curl; the page lays out at the window's size; bars and titles no longer collide; windows
  open in free slots; the dock hides behind a button at the feet; Photos leads with the headset
  collections and the viewer has a filmstrip; 360 pictures play over passthrough; Places is
  picture tiles with twenty-four bundled photospheres; the coaster has a real track with a lift,
  drops, a loop and banked turns; mini golf has eighteen holes; Music is on MusicKit with the
  library and the rhythm game keeps time to it.
- **Third phone round, 2026-11-07**: the pinch starts in two results and a returning hand is
  re-judged; WebXR ends on the viewer's double tap and runs in 3DoF; taps reach every panel and a
  two-finger tap brings the strip; no demo cubes; Photos is tabs over a scrolling grid with album
  covers; the rhythm game measures a song's tempo from its audio.
- **Fourth phone round, 2026-11-07**: the viewer's taps follow the camera switch (WebXR could
  not be ended in 3DoF); the 3DoF switch waits for the session to settle and a quick end is
  logged with the page's reason; spatial video falls back to the flat output; pages and media
  show loading; the phone view's tap selects at the centre cursor; the coaster moves the world
  round a seated rider; mini golf has one felt surface a hole, putters from the hands, club-only
  strokes and a step to the ball; the paint palette; rhythm styles on the synth and an online
  tempo catalogue.
- **Fifth phone round, 2026-11-07**: each game's controls in a window of their own with the
  launcher minimized to the dock; dock chips for minimized windows; media controls that hide
  and a projection picker; the 360 collection over the whole library; the coaster's pylons kept
  out of its loop and passthrough off on it; the whole mini golf course laid out at real scale
  with a scoreboard; the WebXR session kept alive (no resize at its start) with a steadier
  pinch; a second tempo catalogue.
- **Sixth phone round, 2026-11-07**: the media viewer pauses when its window is away, has a
  scrub bar with a thumb and even spacing, and hides its bar with its controls; the coaster
  carries the rider through the world with the right seat math and the interface away; the golf
  course stands on a deck the room's depth cannot hide, with the flag on its pole; paint filters
  depth noise; every game but the coaster runs in 6DoF; the lock fires only after ten still
  seconds. The 3DoF camera's 10 fps traced to hand tracking at 30 images a second.
- **Seventh phone round, 2026-11-07**: the games' look rotation made right-handed (the golf
  felt was mirrored, the coaster world upside down); the viewer's double tap (not its first
  tap) ends sessions and rides; the coaster is a random closed two-minute loop with a station,
  worlds and an exit at the feet; paint strokes are smooth spline tubes and ribbons; the Music
  window is sized to its content with controls on the dock; a native start page. Still to come:
  the repository restructured round the native app, WebXR AR, the next phone round.
- **Eighth phone round, 2026-11-08**: 3D passthrough on the LiDAR depth (the floor and dust
  looked far above the real floor); a sturdier floor; windows and WebXR worlds re-hung round
  the view after a 6DoF/3DoF switch; tighter pinches; games switch cleanly, never act on a
  pinch meant for a button, and end with a summary; the toy box button, the portal's placement
  and worlds, a smooth closed coaster that stops at its station; live browser text size;
  smaller Music window, a two-row dock, voice unlock. Still to come: the owner's run of it.
- **Ninth phone round, 2026-11-08**: quick pinches register (a hidden tip or a wobble pauses
  the count instead of clearing it; the tips judged before smoothing); an impossible wrist past
  the fingertips is put back; Files lists and opens folders from file providers without
  downloading them all. Still to come: the owner's run of it.
- **Tenth phone round, 2026-11-08**: WebXR pages laid out at 1:1 for the session with the text
  zoom restored after; an Exit VR button at the feet in every session; head smoothing with a
  setting. Still to come: the owner's run of it.
- **Eleventh phone round, 2026-11-08**: the voice unlock's crash fixed; golf bumpers drawn where
  they are; the roadmap's WebXR list closed out (`immersive-ar` with hit tests, the real floor, an
  honest frame rate); four more games; the phone overlay reduced to a cog with three checked items;
  the chosen place kept across launches; a rendered gallery. Still to come: the owner's run of it.
- **Door generator, 2026-11-08** (`wemiller.com/apps/afterglow/door/`, source in the site repo, check in
  `Tools/test_door_generator.sh`): a one-piece PETG door for the stretched shell, for the eight LiDAR Pro iPhones from
  the 15 Pro on or a custom size, read from Apple's drawings. Corner anchors instead of TPU, MagSafe placed per phone
  as a ring groove or a cooler opening, and clips on the phones too small to seat on the shell's screen shelves.
- **Focus click-and-lock, 2026-11-08** (`Hardware/focus-brake/`): a new focus wheel with 60 rim
  teeth (0.50 mm a click) and a clip whose pawl holds it, with a slider that locks it solid, because
  the carriage back-drove under gravity. Checked against the printed meshes, not yet printed.
- **The App Store, 2026-11-08**: Afterglow XR's listing, framed screenshots and first TestFlight
  build; iPhone only. The tempo lookup moves to audiometa.io. Still to come: the owner's submission,
  and the privacy answers only App Store Connect's site can take.
- **The Apple Watch, 2026-11-08**: the link now proven end to end over paired Simulators
  (`Tools/test_watch_link.sh`). Select is a plain select and never an exit, the crown also scrolls
  media grids, and the first real message no longer stops the phone app. Still to do: a real watch.
- **The store art, 2026-11-08**: header and search result art in all nine languages, the watch shot
  in its Monkr frame, and no mention of price anywhere in the listing.
- **Languages and QA, 2026-11-08**: the app, watch app, permission prompts, listing, screenshots and
  web page in nine languages, and Soren's four suites required for a release.
- **The tree, 2026-11-08**: the Unity app removed (it remains in git history), and the native app
  moved to `app/`.
- **Recommendation**: do it, in a new repository or an `app/` tree beside this one, with
  this Unity app frozen at parity-or-better per phase rather than developed further in parallel.
  Before that, the three levers already pulled here (Vision-only hands, thermal caps, the
  ultra-wide camera) show what Unity can still give; if the phone still runs hot with those,
  the port is the answer rather than more tuning.

## The native port's plan (owner's list, 2026-11-06)

The owner's direction after phases 1 and 2 ran on the phone: 6DoF on the wide camera is fine in
the viewer (the lens limits the view anyway), and the 3DoF ultra-wide mode stays as an option.
Build the foundation starting with the **browser and full WebXR VR**, then expand into AR once VR
works properly (passthrough already gives some of the AR feel). In the order to be built:

1. **Browser + WebXR VR** (phase 3): a modern, clean browsing experience in the viewer with
   multiple tabs, private browsing, history, bookmarks, usernames and passwords saved and
   autofilled, text scaled to be readable on the 18 Pro Max inside the viewer, dictation (STT)
   for input, and the WebXR shim from the Unity app for immersive sessions; WebXR AR features
   where they can be given (passthrough as the AR layer). A **double tap on the viewer** selects
   what the cursor was on when the tap began.
2. **Surfaces and occlusion**: surface detection and interaction, occlusion by the real room,
   and a foundation environment that renders the detected surfaces, in 6DoF and in a stationary
   3DoF mode.
3. **Media** (phase 4): the Photos library's albums with spatial photos and videos, panoramas,
   and 360 content; XR video projections (180 mono, SBS, TB; 360 mono, SBS, TB), fisheye and
   equirectangular; a **file browser** that streams from a bookmarked Files folder with search.
4. **Recording and casting**: a flat 2D recording of the left or right eye, and casting what the
   user sees, flat, to an Apple TV.
5. **Home, settings and the toolbar** (phase 5): the toolbar carries quick toggles and is a
   launcher of recently opened apps with a "more" button for the menu; settings live behind the
   menu; a clean, modern, near-glassmorphic look (iOS 26's glass effects, if they serve).
6. **Games** (phase 6): 3D painting; the vacuum surface-cleanup game; a portal into other
   dimensions (several); a MusicKit rhythm game; a flying or roller-coaster ride; golf; a 3D
   "toy box" of models that collide with surfaces and are occluded by the room; an alien-blob
   shooter where a punch forward fires the blaster the way the head faces, defending the space
   from monsters.
7. **Controllers**: a Bluetooth controller or two that pair to the iPhone directly, 6DoF if any
   exist, or 3DoF (gyro) with their position estimated from the headset's 6DoF pose; something
   like Joy-Cons. To check: iOS 16+ pairs Joy-Cons through the GameController framework; whether
   their motion data (`GCMotion`) comes through, as it does for DualSense and DualShock, decides
   between 3DoF arms and buttons only. No controller pairs to an iPhone with camera-tracked 6DoF.

### Environments from AI photospheres (owner, 2026-11-06 evening)

The drawn places read as 1980s CGI; the owner wants modern generated photospheres instead. The
native app's pipeline for that: any fully 360 picture is a place (the Photos library's 360
pictures, the Media folder, any bookmarked folder, and `Documents/Environments`, which file
sharing exposes to Finder and the Files app), so panoramas from any generator drop in; and
Places has a Generate button that asks an AI photosphere generation service for one from a
prompt when its API key is in `Documents/skybox-api-key.txt`. The drawn places stay as the
offline fallback. Bundling a set of generated environments with the app is the next step once a
generator the owner likes is chosen.

## Later

- **Environments** (asked for 2026-11-06): the synthwave home is fun; wanted alongside it, each
  detailed, by day and by night, and animated where it can be: a forest, a desert, a tropical
  beach, an ancient ruin, a cyberpunk cityscape, and the surface of the Moon and of Mars. Built
  as scenes with the same `VirtualEnvironment` root as the synthwave one, chosen from the
  Environment setting, which today offers the built-in one and the user's own 360 photos
  (`PanoramaEnvironment`, done 2026-11-06).
- **Vacuum the room** (game idea, 2026-11-06): the scan's surface markers stay on the floor until
  a vacuum cleaner has been run over them, so the whole floor of a room reads as cleaned when the
  last marker goes. Needs the floor mesh kept per room and the hand or the phone as the vacuum.
- **App PIN** — done 2026-11-06 (`AppLock`): six digits, asked for at launch and after a minute
  away, a salted hash in the Keychain; on and off from Settings. To be confirmed on the phone.
- **More games** — done 2026-11-08 (`MoreGames.swift`): the rhythm game was already in; a skyline
  drive along the neon grid with the head steering, a tower-stacking game on a real table, an
  orbital pong between two hands, and a glow garden that grows where you point.

- Gamepad support for the games — started 2026-11-08: A selects in every game, and the left stick
  steers the drive and moves the pong paddle. Still to come: a controller's aim as a pointer in
  the games that want a hand (paint, golf, the blaster's punch).
- ~~SteamVR streaming as an ALVR client~~ — **decided against 2026-12-14.** Switch 2 controllers
  did not pair with the phone at all. The standing decision is broader: no SteamVR or similar
  game streaming apps, for the reasons in [Standing scope](#standing-scope). Gamepad support for
  Afterglow's own games stays on the list above.
- HDMI capture is **not possible on iPhone** (no UVC); a network encoder to the flat screen is the
  route.

---

## Desk mode: testing without the phone

| Where | Tracking | Camera, passthrough, hands | Photos, video, WKWebView |
|---|---|---|---|
| **Editor, XR Simulation on** (default after `ProjectSetup.Apply`) | 6DoF in a synthetic room, keyboard and mouse | A synthetic camera; planes are found; no hands | Photos: none (not iOS). Video files and the Editor's fallbacks only |
| **Editor, no provider** | 3DoF: right-drag or the arrows to look, W A S D / Q E to move, R to face forward (`DeskHeadLook`) | None | As above |
| **iOS Simulator** (`unity/Tools/ios_sim_build_and_run.sh`) | 3DoF: drag or the Mac's arrow keys to look (the Simulator's mouse is a touch), click to tap | None: ARKit does not run in the Simulator | Photos **yes** — `xcrun simctl addmedia booted photo.HEIC`; MV-HEVC decode and WKWebView run; dictation reports unavailable |
| **Phone** | Everything | Everything | Everything |

`Capabilities.SixDof` is the one question everything asks: whether XR Plug-in Management started
an AR provider. Without one, 6DoF, passthrough and hands are refused with a log line instead of
waiting for tracking that never starts, and a drag on the screen is a look rather than a tap
(`GazePointer` cancels a press that travels more than 0.15 in).

---

## Device facts

Verified against Apple's spec sheet, not assumed:

| | iPhone 15 Pro (upstream's test device) | iPhone 18 Pro Max |
|---|---|---|
| Body | 146.6 × 70.6 × 8.25 mm | **163.4 × 78.0 × 8.75 mm** |
| Mass | 187 g | **249 g** |
| Display | 6.1", 2556 × 1179 @ 460 ppi | **6.9" (6.86" rect), 2868 × 1320 @ 460 ppi** |
| Active area | 141.1 × 65.1 mm | **158.4 × 72.9 mm** |

With Cardboard v2 lenses the horizontal view is lens-limited on both phones (the lens renders 60°;
the 6.9" screen subtends 72.5°, and the surplus is thrown away). Vertically the taller screen
reaches the lens's full 60° where the 6.1" ran out at about 52°, and centring the lenses on the
screen — which brenpoly's carriage does — gives 57.6° each way. That is why the printed-viewer
profile is `VerticalAlignment.Center`.

## Licensing

The code is AGPL-3.0-or-later (with an app-store exception). brenpoly's printed viewer on MakerWorld is **CC BY-NC-SA**, so everything
in `Hardware/upstream-stretch/` that is derived from it is non-commercial and share-alike, and the
generated STLs are not committed. `Hardware/viewer.scad` is this project's own.

## Platforms

iPhone first-class: the browser, spatial media and dictation are iOS-only, and the only test
device is an iPhone. Android keeps compiling and keeps what it has (6DoF, passthrough, hands, the
games, 360 video); parity for the iOS-only features is not planned until there is an Android
device to test on.
