# 2D game streaming and controller forwarding

Status: plan, 2026-12-16. Nothing here is built. Open source and free; no monetisation design.
Third-party sites are described generically everywhere in this repo.

## 1. Goal

Play PC (or console-via-PC) games on a big virtual screen inside Afterglow XR, using controllers
paired to the phone and forwarded to the host, with rumble coming back, audio, low latency, and a
launcher that works with the headset on. Keep the design portable so an Android port is cheap if
demand appears.

## 2. Current state (read from the repo; nothing measured by this plan)

- No streaming or network-video code exists. Info.plist has only camera, photo library, Apple Music, microphone and speech usage strings, and no NSLocalNetworkUsageDescription,
  NSBonjourServices, UIBackgroundModes or ATS exceptions. ITSAppUsesNonExemptEncryption is
  false (app/Afterglow/Info.plist:23).
- app/Afterglow/Input/Controllers.swift (88 lines) keeps ONE aggregate State: sticks, one trigger
  bool, A/B/Menu edge flags, attitude. No analog triggers, D-pad, X/Y, L3/R3, Options/Home,
  touchpad, haptics, light or gyro rates. `connected` is a counter; disconnect removes names by
  vendorName (lines 34-35), so two identical pads collide. start() attaches
  GCController.controllers() (line 40) and the connect notification attaches again (suspected
  double attach, not reproduced). Nothing sends pads to WebXR (afterglow-webxr.js:467
  `this.gamepad = null`). `attitude` is stored and never read.
- Renderer consumes the pad in the render loop: A selects, Menu opens the menu, B closes. A stream
  window would double-act unless input has a capture mode.
- VideoPlayer.swift is AVPlayer, file/Photos only; frames reach Metal zero-copy through
  CVMetalTextureCache. It cannot take a live elementary stream. Three owners touch AVAudioSession
  (VideoPlayer, RhythmGame, Dictation) with no arbiter.
- Flat-window seam is clean: new WindowKind plus a quad slot (Renderer quad list, slots 0-28 used,
  64 KB triple-buffered vertex buffer; draw loop around Renderer.swift:1580-1584). HomeMenu 4x2 grid is full.
  AppWindow.pane.aspect is set only in init.
- Budget facts from repo docs: Home scene 111-115 fps vs 120 (2026-11-06); the frame loop adds
  about 33 ms (three drawables, KNOWN_ISSUES ~L359-363); the browser window had 55-77 fps with
  13-26% late frames and 42-53 ms present-wait hitches, cause unknown; render scale drops to 80%
  at thermal "serious".
- ROADMAP.md:382-385 records "SteamVR streaming as an ALVR client: decided against 2026-12-14"
  and that Switch 2 pads did not pair with the phone. That decision is about tracked-controller
  VR; it must be reworded so it is not read as ruling out flat-game streaming.
- QA: soren.config.mjs has an xcodebuild-test `unit` suite that targets a Simulator (so it runs
  in the guest, not on the host), plus l10n/languages/door/watch-link suites. AfterglowTests has
  no controller or network tests.

## 3. Decision

Build a Moonlight/Sunshine-compatible client that embeds moonlight-common-c unmodified (GPL-3.0,
combinable with AGPL-3.0-or-later; the repo's LICENSE-EXCEPTIONS.md App Store permission must be
checked against it). Do not write an in-house protocol core now.

Scoring of the three proposals (5 = best):

| | Benefit | Risk | Reuse | Testable w/o owner | Licence/portability |
|---|---|---|---|---|---|
| A: wrapper + Apple glue | 4 | 4 | 4 | 4 | 4 |
| B: in-house Rust core | 5 | 1 | 2 | 5 | 5 |
| C: risk-first, wrapper, kill criteria | 4 | 5 | 4 | 4 | 4 |

Winner: C, with A's file/seam layout and B's best test idea (a virtual-time, seeded impairment
harness, kept as test infrastructure for our own jitter/frame-slot policy, not as a protocol
rewrite). B is rejected as the plan: months of FEC/crypto/RTSP work for a gain (portability,
buffering control) that the wrapper already approximates, and it must still pass differential
tests against the wrapper. Revisit only if the wrapper blocks Android or latency policy.
Rejected outright: Steam Remote Play and Parsec (no open protocol/licence), ALVR/CloudXR
(tracked-controller VR, already decided against), web client inside the WebXR browser (fallback of last resort).

Also: the controller refactor (PadHub + capture mode) lands first and on its own. It fixes real
bugs, helps WebXR gamepads and the games, and is worth shipping even if streaming is cancelled.

Pairing a pad straight to the PC (Bluetooth to the PC itself) needs no Afterglow work; the docs
should say so. The forwarded path is for pads already paired to the phone.

## 4. Architecture

New local SwiftPM package app/Packages/AfterglowStream (warnings as errors), no UIKit/Metal in core.

- CMoonlight: moonlight-common-c as a git submodule pinned to a release tag, with its own ENet
  fork and nanors. Never link a second ENet. Crypto backend (OpenSSL or mbedTLS, for X.509/RSA/AES
  pairing) chosen in Spike 0. NOTICE entry in THIRD_PARTY_NOTICES.md.
- StreamCore (platform-neutral Swift): HostDirectory (Bonjour `_nvstream._tcp` plus add-by-IP),
  HostClient (serverinfo/applist/launch/resume/quit, XML), Pairing (PIN; client cert in the
  Keychain-backed CredentialStore), StreamSession state machine, PadMapper (pure PadSnapshot to
  Li*Event fields incl. arrival, motion, touch), RumbleRouter, FrameSlot (newest wins, no queue),
  StreamStats (per-frame timestamps, CSV, os_signpost).
- Platform protocols (the Android seam): VideoDecoder, AudioSink, PadSource, HapticsSink, Clock,
  Transport, HostDiscovery.
- StreamApple: VTDecoder (VTDecompressionSession, H.264 and HEVC first, no B-frames, own queue,
  NV12 or BGRA MetalCompatible buffers; measure both), OpusAudio (AudioToolbox or BSD libopus into
  a small ring buffer), GCPadSource, CHHapticsSink, StreamTexture (the ~40-line
  CVMetalTextureCache pattern from VideoPlayer).
- App integration: PadHub in Input/ keyed by ObjectIdentifier(GCController) with player index;
  existing Controllers.State becomes a derived view so Renderer and GameContext.stick are
  untouched; captureMode stops select/back/menu reaching the UI, with a reserved exit chord
  (hold Menu+Options 1 s on an injected Clock, plus a timeout fallback so the user cannot be
  trapped). Stream input is event driven on its own serial queue with coalescing, never polled
  from the render loop. WindowKind.stream, slot 29 reusing mediaQuadPipeline (check 64 KB buffer
  arithmetic first), a pane aspect setter, a gaze/title-bar lock while captured, AudioSessionArbiter
  shared by VideoPlayer/RhythmGame/Dictation/Stream, isIdleTimerDisabled while streaming, tear down on
  background (no UIBackgroundModes), Info.plist keys, a Settings flag (off by default until gates pass).
- Launcher: a Stream tab inside the Games window first (Home grid is full; a tile or 3x3 grid is a
  later owner decision). Host cards, in-headset 4-digit PIN that the user types into the host's web
  UI (confirm in Spike 0), app grid of the host's own apps, resume/quit, in-stream overlay (stats,
  size/distance, resolution/fps/bitrate, disconnect). No store or browsing UI; LAN only.
- Data flow: host RTP/UDP, common-c reassembly+FEC, VTDecoder, FrameSlot, StreamTexture, quad in
  both eyes, lens warp. Input: GCController, PadHub, PadMapper, Li*Event, host virtual pad. Rumble
  and motion-enable come back through common-c callbacks.
- Instrumentation: per-frame t_lastPacket, t_decodeStart/End, t_textureBound, t_drawEncoded,
  t_presented, plus a burned-in frame counter in the test pattern. The same CSV is the guest
  regression gate and the phone self-test.

## 5. Milestones and exit criteria

Every milestone ships behind the Settings flag. Timings are estimates, not commitments.

- M0 Spike: build and pair (about 1 week). moonlight-common-c plus crypto backend and Swift
  pairing built with warnings as errors for macOS and iOS slices; CLI harness pairs with a real
  Sunshine (software encode) and stores the cert. Kill at 5 working days; fallback: vendor
  moonlight-ios Objective-C pairing/HTTP code behind the same protocol (GPL, compatible).
- M1 Controller refactor (about 1 week, independent, goes to main with tests and CHANGELOG).
  PadHub, PadSnapshot, per-controller key, fixed disconnect and double attach, captureMode, exit
  chord. Exit: table tests cover every mapping; two identical pads, hot unplug and reconnect leave
  correct counts; capture never leaks A/B/Menu; chord timing tests pass on a fake clock; derived
  Controllers.State matches the old behaviour (golden). Optional same milestone: publish the pad to WebXR
  (`gamepad` in afterglow-webxr.js) since the data now exists.
- M2 Video hot path (about 1 week). Headless client streams 60 s of a frame-counter pattern into
  VTDecoder and FrameSlot. Exit: zero skipped frame IDs on loopback; decode p95 recorded as the
  baseline, regression gate baseline+20%. If the guest has no VideoToolbox, correctness is tested in
  plain unit tests and speed only on a phone.
- M3 Headless session with input (about 1 week). Scripted PadSnapshots round-trip to a host virtual pad
  log; values exact to protocol quantisation; rumble reaches a fake HapticsSink; motion events
  appear when the host asks. Fallback if Sunshine cannot run with a virtual pad in a guest: recorded
  transcript fake host plus one owner PC test.
- M4 Render integration in the guest Simulator (about 1 week). Stream window renders a fake
  decoder through the real Renderer; golden image within tolerance; mid-stream aspect change;
  clean open/close; capture lock blocks UI select; existing window goldens unchanged.
- M5 Phone self-test (first need for a device, about 10 minutes of owner time). Hidden self-test
  runs 60 s at 1080p60 and posts the CSV (via Hopps ad hoc). Targets: p95 last-packet-to-presented
  at most 55 ms incl. display pipeline, late frames under 5%. Kill: p95 above 80 ms or late frames
  above 15%. Response order: stream-specific present depth, then 720p60 or 30 fps, then stop and publish numbers.
- M6 Thermal soak, 20 min, hands paused while captured. Pass: thermalState at or below fair, or a
  predictable step-down at serious. Kill: serious before 10 minutes; response: default 720p60, 8 Mbps, session warning.
- M7 Launcher, pairing UX, audio (about 2-3 weeks). Guest UI automation: pair, list, launch, stream,
  quit, permission-denied and Bonjour-blocked paths. Audio: no gaps in a marker tone; arbiter state-machine
  tests; lip-sync within 40 ms on a phone (80 ms is the kill line, fallback larger buffer, stereo only).
- M8 Release gates (human sign-off each, else the flag stays off): App Review guidelines re-read
  (4.2.7 and related) and Moonlight/Steam Link precedents re-checked; export-compliance analysis redone
  (ITSAppUsesNonExemptEncryption); licence audit and LICENSE-EXCEPTIONS.md coverage; privacy manifest for
  bundled code; ROADMAP wording fixed. Deadline-free; no TestFlight with the flag on until done.
- M9 Optional, on demand: gyro tuning, trigger rumble/lightbar, DualSense touchpad, AV1 (A17 Pro and
  later; sequence-header and av1C traps), HDR, surround, per-pad multiplayer slots, Home tile, 3DoF pointer
  from the unused `attitude`, Joy-Con test, Android spike (MediaCodec/AAudio/InputDevice behind the seam).

## 6. Automated test strategy

Principles: deterministic, fast, hermetic; no wall-clock sleeps; hardware never required.
Nothing boots a simulator or UI on the host Mac; guest (Hank/Soren/Tart) only. Plain `swift test`
on the package and pure unit tests are fine on the host. New Soren suites are required for
the feature (stream-core, stream-pad, stream-render), not ad hoc runs.

- Host, seconds: PadMapper tables, chord/capture logic with an injected clock, PadHub accounting,
  FrameSlot newest-wins under a stress loop, Annex-B/parameter-set parsing, XML fixtures, session
  state machine, stats schema, arbiter rules, a licence allow-list check script.
- Guest, headless: real Sunshine (software encode) pairing, 60 s frame-counter stream, reconnect
  after a 2 s drop; impairment (loss 0/1/2/5%, jitter, reorder) via netem or a virtual-time
  simulated transport, asserting FrameSlot never shows out-of-order frames, bounded freeze, IDR
  requests; input echo exact; scheduled (not per-commit) run against the latest Sunshine to catch
  protocol drift.
- Guest Simulator (Soren): renderer goldens and launcher flows against the fake host; pads via
  injected PadSource (GCVirtualController only if the guest supports it, unverified).
- Never gate on guest speed alone; guest decode timing is a baseline, truth is the phone.

## 7. What needs a real phone

Real VideoToolbox decode times (HEVC; AV1 on A17 Pro+), glass-to-glass latency (one 240 fps camera
calibration per hardware generation; the CSV does the rest), 5 GHz Wi-Fi behaviour and the
local-network permission prompt, thermal soak, real Xbox and DualSense behaviour (rumble, gyro,
touchpad, lightbar), the Joy-Con motion question, Switch 2 (known not to pair), keyboard/mouse
passthrough, lens legibility of the launcher and screen size taste. Real Windows virtual pad
(ViGEmBus path) needs a real PC.

## 8. Risks and kill criteria

- Build/crypto (highest likelihood): M0 5-day kill, Objective-C fallback.
- Latency unmeasured; about 33 ms is already in the frame loop: M5 thresholds above.
- Pacing and thermal: the browser window's undiagnosed hitch may repeat; M5 compares the two; M6 kill.
- Controller double-act and slot bugs: M1 first, own tests.
- Pad support: Xbox and DualSense only are safe assumptions; document the rest.
- Policy: App Review, export compliance and GPL-with-App-Store terms are all UNVERIFIED here; M8 human gate.
- Dependency drift (Apollo may diverge from stock Sunshine; common-c requires its own ENet): target stock
  Sunshine, pin the tag, scheduled drift job.
- Local-network permission failure is silent on iOS: add-by-IP, visible denied state, only a phone proves it.
- Capture trap: exit chord plus timeout fallback, tested.
- Pixel density: 1080p across a wide window may exceed what the panel resolves; keep 720p60 first class.

## 9. Dependencies on the other efforts

- Hands: while captured, hand tracking and ARKit-heavy work can be paused (head pose only), which
  helps thermals and removes the 165 ms hand latency from stream feel. The hand effort must expose a
  pause hook. Hand pinch must not trigger UI while captured.
- Tracker / 6DoF: the world-locked screen needs only head pose; a non-ARKit tracker (and the
  Android path) would reuse the same quad. No blocker either way.
- Simulation: PadSource, Transport and the virtual-time harness are the same pattern the sim effort
  should use; share the Clock abstraction.
- Frame loop: any change to drawable depth (33 ms) is app-wide; coordinate before a stream-only variant.
- Docs: ROADMAP.md rewording of the 2026-12-14 decision; KNOWN_ISSUES entries for measured numbers.

## 10. Decisions only the owner can make

1. Approve Moonlight/Sunshine compatibility via moonlight-common-c as the engine (vs in-house core).
2. Entry point: Stream tab inside Games now, or a Home tile / 3x3 grid.
3. App Store posture: ship streaming in the App Store build (LAN only, own-PC, no store UI) or
   sideload/ad hoc only; accept the review risk. Also accept the export-compliance change.
4. Licence stance: confirm LICENSE-EXCEPTIONS.md should cover bundled GPL-3.0 code, and whether to
   seek a legal read.
5. ROADMAP wording change for the SteamVR/ALVR decision.
6. Who runs the roughly 10-minute phone self-test (M5) and the soak (M6), and the one latency calibration.
7. Whether to support only stock Sunshine or also Apollo-only features (virtual display).
8. Whether pads are also published to WebXR pages as a side benefit of M1.
9. Pairing UX: confirm the client-shows-PIN flow after Spike 0, or require typing on a keyboard.
10. Latency targets in M5 are proposals; confirm or change after the first measured baseline.

## Not verified

No code run, nothing built. App Store rule numbers, Moonlight/Steam Link current store status,
moonlight-common-c crypto requirements and NOTICE/patent terms, Sunshine headless/virtual-pad in a
guest, GameController haptics/motion behaviour on real pads, and what the guest can do for
VideoToolbox/Metal/netem were not checked. Latency and thermal numbers above are from ROADMAP and
KNOWN_ISSUES or are proposed targets.
