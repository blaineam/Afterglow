# Recording hand traces

Afterglow can record what its hand tracker sees and decides, so the owner's real hands can be replayed through the solver on the Mac, scored against the simulator, and used to fit the simulator's noise (docs/plans/hand-tracking.md, M1b). This page is how to take the sessions the plan wants, get the files off the phone and read them.

## What is recorded, and what is not

For every detector result (about 20 a second): the 21 landmarks of each hand in image pixels, their confidences, which hand Vision says it is and how sure, the camera's pose and intrinsics and image size, the five scene-depth readings the solver takes per hand (the answers it was actually given), the phone's thermal state, ARKit's tracking state, the arrival delay, the time the hands were last drawn for, and what the solver made of it (the fused hands, pinch flags). Plus your pinch labels.

**Never recorded: any image, depth map, audio, location, name or account.** The recorder's code takes only landmarks and numbers (it has no pixel-buffer or image parameter), the file format has no field for them, and a test checks a recording holds nothing but numbers and short tags. Nothing is uploaded: the app has no network code for this, and files leave the phone only when you copy or share them yourself. `Info.plist` and `PrivacyInfo.xcprivacy` are unchanged for the same reason (no new permission, no new data collected; the volume-button label needs none).

Two things in the files are personal even so, and you should know before you share one:

- **The camera pose, every result.** It is relative to where ARKit started the session, not to any place on the map, but over a session it is the path your head took through the room (a few centimetres' resolution). That is a trace of how you moved, not just of your hands.
- **The 21-point geometry of your hands**, frame by frame: a biometric-like signal.

So a trace is not anonymous. The folder is marked **excluded from device and iCloud backups** (traces are copied off by you, on purpose). Keep traces out of the repo and out of anything public; share them only with someone you would show a video of your hands and a floor plan of the room. The one committed trace (`Tests/AfterglowTrackingCoreTests/Resources/golden-hands-v1.jsonl`) is made by the simulator, not by a person.

## Turning it on

It is off by default. Either:

- **Settings > Record hand traces** (inside the viewer), or
- the launch option `AFTERGLOW_TRACKREC=1` (`zsh Tools/native_build_and_run.sh --ei TRACKREC 1`), which starts a recording at launch.

The Settings switch is not remembered: a new launch is off again unless the launch option is given, so a recording never starts by itself.

While recording, a small pill hangs in front of your head, about 9 degrees below straight ahead: a red dot and `REC 2:13` (the time). It floats and takes no space from anything. It turns green and says `Pinch` while your label says you are pinching. Beside the time, a pink `!` means the recorder dropped results (the writer fell behind; see below), and a blue `?` means 30 seconds have passed and **no label press has reached the app** (it goes away at your first press). `REC stopped` means writing failed (disk full or folder gone): turn the switch off and on to start again.

Starting a recording **resets the hand solver** to a new one (it forgets the palm size it had learned, and any hand it was tracking), so that the file can be replayed from a new solver and match exactly. The hand may jump once when you switch it on. A recording ends when you switch it off, when the app goes to the background (the camera stops), or when the lens changes (Settings > 3DoF ultra-wide): each starts a new file with its own header, and a lens change resets the solver again. Closing the file never makes the viewer wait: it is done on the recorder's own queue (and, in the background, in the time the system grants).

## Step 0: test the label (do this first, it takes a minute)

Everything the plan wants from the pinch statistics rests on your label, so check it works **before** a long session:

1. Switch **Record hand traces** on. The pill appears with `REC 0:00`.
2. Press a volume button, as you would on the phone in the viewer. The pill must turn **green and say `Pinch`**. Press again: it goes back to `REC`.
3. If it does not turn green, use the keyboard (space bar) or a controller (X) instead, and check those turn it green. If nothing does, stop: the session would have no labels. Tell the owner of the code; the volume-button path has not been run on a phone yet (see below).
4. Switch the recording off. Settings > Saved traces shows the file.

Later, on the Mac, `handeval stats` prints `labels: N events` for each file; a labelled session with no labels there is a wasted session, so look at it straight after the first one.

## Your pinch label

The solver's own pinch flag is what is being judged, so the label has to come from you. While recording, each press of a label input toggles "pinching now": press when your fingertips touch, press again when they let go. Use the same moment each time (contact, not the start of the move).

- **A volume button** (either one) on the phone. The system hands the press to the app instead of changing the volume, so nothing plays and the volume does not move. (It uses `AVCaptureEventInteraction`, which the system delivers only to an app that is using the camera: Afterglow is, whenever hands are tracked. **This has not been run on a phone yet**, and the buttons may be hard to reach with the phone in the viewer: that is what step 0 is for.) While recording, the volume buttons do not change the volume.
- **The space bar** of a Bluetooth or hardware keyboard. Ignored while a text field has the keyboard (a space typed into one is not a label).
- **The X button** of a Bluetooth controller (A and B keep their usual jobs).

What a label means in the file: it is stamped with the camera's own clock at the moment of your press and written when the press arrives, so it can sit in the file after frames captured before it (a detector result reaches the app 50 to 100 ms after its image). A human press also lags the true contact by some tens of milliseconds, and that lag is **not corrected and not measured**. The simulator's labels are exact (stamped when the truth crosses its threshold), so the tip-distance and onset-latency comparisons between sim and real treat unlike things until the lag is measured; `handeval fit` says so. Presses closer than 0.15 s are one press (a bounce). A pinch left open when recording ends is closed at the end.

The label has no hand in it (a press does not say which one). With **two hands in view** at a label, the tip-distance statistic skips it rather than guess; so label pinches with one hand in view where you can, and `stats` prints how many labels gave no distance.

## The sessions

**One exercise, one recording.** Switch the recording off and on between exercises, so each file holds one exercise: the statistics pool whatever is in the files you give them, and a low-light or walking minute mixed into a still-hand minute poisons the jitter, hands-lost and false-pinch numbers with no way to tell which. Files are named by date, phone and lens, so write down which exercise is which file (the order of the file names is the order you took them). Keep your elbow supported and rest between holds: a hand held up in front of you for minutes is tiring and shakes.

Aim for about 30 minutes in all, in the viewer as you normally use it (the lens you normally use; keep **one lens per fit**). Label only real pinches (a C-shape or a near miss gets no press). A second person's hands and a second phone, if you can get them, are worth more than a repeat of your own.

| # | Exercise | Labels | Give to |
|---|----------|--------|---------|
| 1 | Reach, and hold still | none | `fit`, `stats` |
| 2 | Pinch x10, slow | every pinch | `fit`, `stats`, `replay --score` |
| 3 | Pinch x10, fast | every pinch | `fit`, `stats`, `replay --score` |
| 4 | Two hands crossing | on-purpose pinches | `fit`, `stats` |
| 5 | Edge exit and return | a few | `fit`, `stats` |
| 6 | Low light | none, or slow pinches | `stats` and `replay --score` only |
| 7 | C-shape | **none** | `replay --score` only (see below) |
| 8 | Close and far | every pinch | `fit`, `stats`, `replay --score` |
| 9 | Walking | the pinches | `stats` and `replay --score` only |

`fit` compares the recording with the simulator's all-scenario pool in ordinary light and still conditions, so exercises 6, 7 and 9 (dim light, a deliberately false pose, a moving body) are not put to it: give them to `stats` and `replay --score`, which describe them on their own.

1. **Reach, and hold still.** Hands out of view, bring one in to arm's length, **hold completely still for 6 seconds**, take it out. Do this 3 times per hand, at two distances (about 25 cm and at arm's length), then both hands together twice. The jitter statistic only counts windows of 3.2 seconds in which the palm moves less than 5 pixels, so these holds are what it is made of: `fit` wants at least 15 such windows (it prints how many it found as `stationary spans`, and refuses to pass on fewer).
2. **Pinch x10, slow.** One hand in front at a comfortable distance, pinch and release 10 times, one every 2 to 3 seconds. Label every pinch (press on contact, press on release). Keep the hand still between pinches.
3. **Pinch x10, fast.** The same at about 2 per second. Label every pinch.
4. **Two hands crossing.** Both hands in view, cross them over each other slowly, then fast, 10 times. Then clasp them (fingers interlaced) for 5 s and open. Label any pinch you make on purpose.
5. **Edge exit and return.** Move one hand out through each edge of the view (left, right, up, down) and back in, 3 times each. Pinch just before leaving and just after returning on a few of them, and label those.
6. **Low light.** Dim the room until the passthrough is dim but you can see your hands. Repeat the slow pinches (2) and a reach (1).
7. **C-shape.** Thumb and index in a C, tips 2 to 4 cm apart, turned slowly through all angles, 1 minute. **No labels at all, and this recording on its own**: any pinch the solver reports here is a false one. `replay --score` counts false pinches only against a file that has labels, so for this exercise read the other line it prints: on a file with no labels it says `no owner labels in this trace: solver made N pinch onsets ...`, and N should be 0. Any N above 0 is a false pinch.
8. **Close and far.** Pinch x5 with the hand about 15 cm from the lens, then x5 at full arm's length. Label them.
9. **Walking.** Walk a room slowly, hands in front, 3 minutes, pinch x10 as you go. Label them. (Keep your eyes on the room, not the pill.)

After each recording, glance at Settings > Saved traces to see it landed.

## Where the files are, and how much

`Documents/HandTraces/handtrace-<yyyyMMdd-HHmmss>-<phone>-<lens>-pNN.jsonl`, one file per session part: for example `handtrace-20261216-101500-iPhone18-2-wide-p01.jsonl`. The phone is its model identifier, the lens is `wide` or `ultrawide` (the one the camera really has open, also with the own tracker on), and `pNN` counts parts: a file is closed and a new part opened after 24 MB or 15 minutes, and each part is a whole trace with its own header. A second session that starts in the same second as the first takes the next free part number: it never replaces a file.

**Size** (measured on the recorder's own output, with depth and the fused hands): about **55 KB a minute for each result per second with one hand, and 100 KB with two** (1.05 MB a minute with one hand and 1.95 MB with two at 20 Hz; 30 Hz is about 1.6 and 3 MB). Thirty minutes of two hands at 20 Hz is about 60 MB; the programme above is well inside the cap.

The folder is capped at **200 MB**: when a new part starts, the oldest traces are deleted until the rest fit, so the folder never grows past the cap (the part being written is never deleted). That is a silent loss of old sessions if you have not copied them off, so **copy sessions off the phone the same day**. The app writes a line to `session.log` naming every file it deletes for the cap. Settings > Delete traces removes them all (press it twice within 3 seconds: it asks "Tap again to delete", and times out); it spares only the part being written.

The recorder never blocks the camera or the render loop: rounding and encoding and writing happen off the hands queue on a queue of their own holding at most 64 results (3 seconds). If the disk stalls and it fills, further results are dropped, counted, and the count is written into the file where it happened as a `drops` line. A drop is a gap the solver saw and the file did not, so `handeval stats` leaves it out of the dropout, hands-lost and interval numbers (and says how many), and `replay` stops comparing the recorded output at the gap and says why. A recording that stops writing (disk full, folder gone) says so on the pill and in `session.log` and never crashes the app; once it has failed it captures nothing more. On the phone it logs `[TrackRec]` lines to `session.log`, including how long it cost the hands queue per result.

## Getting the files off the phone

Any of these; nothing is sent anywhere by the app itself.

- **Files app:** On My iPhone > Afterglow > HandTraces (the app shares its Documents folder, as for `session.log`). Copy or AirDrop from there.
- **Settings > Send hand trace to developer** (for anyone who wants to help): the newest finished recording, all its parts, as **one zip** in a mail to the developer that you still have to send yourself (the share sheet if the phone has no mail set up or the zip is over 20 MB). First a sheet says plainly that it holds the shape and movement of your hands and the path your head took; you can add a note, or cancel. The zip has a `manifest.json` listing what is inside, and the files are renamed so that the time of day is not in it. Switch the recording off first: while it runs the row says "Stop the recording first". Sending the same recording twice gives the same file name.
- **Settings > Share traces:** the system share sheet for all the traces (AirDrop, Files, Mail). **It shows on the phone's screen, not in the viewer**: the row tells you so for a moment ("Sheet is on the phone screen", or "No traces yet"), so take the phone out of the viewer first.
- **Mac:** Finder > the phone > Files > Afterglow, drag the HandTraces folder out. Or Xcode > Window > Devices and Simulators > Afterglow > Download Container.

Put the files outside the repo, for example `~/Documents/hand-traces/`.

## Reading them on the Mac

No Simulator and no phone are needed. From anywhere (the script makes relative file names absolute before it changes directory, so `*.jsonl` in the folder works):

```
zsh Tools/hand_score.sh stats ~/Documents/hand-traces/*.jsonl
zsh Tools/hand_score.sh replay ~/Documents/hand-traces/handtrace-...-p01.jsonl [...-p02.jsonl] --score
zsh Tools/hand_score.sh fit ex1.jsonl ex2.jsonl ex3.jsonl ex4.jsonl ex5.jsonl ex8.jsonl --against sim
zsh Tools/hand_score.sh help
```

An unknown command prints the list and exits 2 (it no longer runs the synthetic scorer by accident); `--seed` must be a whole number.

- `stats` prints the fidelity statistics of the recording: result rate, capture interval and arrival delay, jitter power in five bands over 0.5 to 10 Hz (in pixels of a 1920-wide image, so image size does not matter; landmarks the detector gave no confidence for are left out, and each band is the median over windows), dropout runs, chirality flips, hands lost, the impossible-pose proxy, tip distance at your labelled pinch onsets and releases (and how many labels gave none), and thermal seconds. It prints the lens and image size, and counts of recorder drops and damaged lines, which are gaps and are not read as detector behaviour.
- `replay` runs the recording back through the solver on its own timestamps and checks it reproduces the fused output recorded on the phone: it should report **0 differ**. The recorder resets the solver when it starts and gives the solver the same rounded numbers the file holds, so this is exact for the first part of a session. A **later part** (`-p02`...) starts with the solver the earlier part ended with: give the parts of a session in order in one run and it carries the solver across (`continuing the part before`); a later part given alone is "not compared" with the reason, not "differs". Comparison also stops at a gap in the file (a recorder drop or a damaged line, with its line number) and says so. Exit codes: 0 all compared frames match; 1 a frame differs, or the replay was not deterministic; 2 a usage or file error; 3 there was recorded output but nothing comparable. With `--score` it also gives the solver's pinch onset and release latency against your labels (the latency includes your own reaction time, which is unmeasured), and false pinches.
- `fit` compares the recording's statistics with the simulator's, line by line, and passes when at least 6 of the 8 counted statistics agree (the M1b gate), **on enough data**: at least 120 s of recording, 10 labelled pinch starts that gave a tip distance and 15 stationary jitter windows. Under that it says `insufficient data` and fails, whatever else agrees (a short uneventful trace would otherwise agree on every "neither has any" row). It warns when the real traces mix lenses or image sizes, or the lens is not the sim's, and it always states that sim labels are exact and device labels carry your press lag. It refuses files with more than a handful of damaged lines.

## Notes

- Lens-readable type: the pill's type is about 2.5 degrees tall (`RecordingBadge.textDegrees`, computed from the pane's constants and checked by a test) at about 9 degrees below straight ahead. It has not been looked at through a real viewer lens, so confirm in step 0 that you can read it.
- A recording slightly changes what the solver is given while it runs (landmarks rounded to 0.1 px, depth to 1 mm, the pose to 0.1 mm, so that the file replays exactly). That is far below the detector's own jitter, and it applies only while recording.
- The recorder's cost to the hands queue is logged at the end of every recording (`[TrackRec] Stopped: ...`). Expect tens of microseconds a result; the recorder's work is done outside the lock the render thread reads the hands under.
- The header's `minHandConfidence` is the filter the live app applied before the solver (informational: a replay starts after it).
