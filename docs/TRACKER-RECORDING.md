# Tracker recording (opt-in, for debugging the own tracker)

Afterglow's own head tracker is experimental and off by default. If you switch it on and it misbehaves on your phone, the app can record what the tracker was fed so the developer can replay the problem on a computer. This is entirely your choice, at every step, and nothing leaves your phone unless you send it.

**This records the head tracker, not your hands.** If hand tracking is what misbehaves, use Settings > Record hand traces instead (`docs/RECORDING.md`), then Settings > Send hand trace to developer. The app says so in "What is recorded" and on the sheet before sending.

## What it is

Settings > Own tracker options (the row exists only while the own tracker is on):

- **Show tracker status**: a small light and a word for the tracker's health. A debugging aid, off by default. It is saved.
- **Record head tracking** (called "Record tracker session" before): on starts a recording, off stops it. A line directly above the switch says what it saves and that nothing is sent unless you send it. It is never saved: every launch starts with it off. While it runs a small red pill with the time floats in view (it takes no space from anything). A release build does not start a recording from a launch option.
- **Include camera images**: a separate, second choice, off by default and off again after every recording. Switching it on asks twice (the row says "Tap again to confirm"), every time, because the images can show your room and people. It can only be changed before a recording starts.
- **What is recorded** (a page, in as many short pages as the language needs, with a Next row; it also states the time and size limits and the 14 days) and **Recordings** (the list).
- When a recording ends by itself (time or size limit, the camera stopping, no free space or a failed write) the switch turns off and a note on the page says why.

Text on these pages is set at the Settings window's usual 60-pixel type floor and never scaled down: each note gets the lines its text needs in the language in use. `python3 Tools/check_settings_text_fit.py` estimates the line counts of every note in all eight languages and fails if a page would not fit. Rows (a name and a value on one line) can still scale down a little in a long translation, as every row in the app does. The angle those pixels subtend was not measured in a headset.

## What is recorded

- Motion sensor data (gyroscope and accelerometer) with its times.
- For every camera frame: its time and exposure, how many feature tracks the tracker held and followed, and its health, as counts and a word (not where the features were).
- Which back camera was used (wide or ultra-wide), its reported image size and calibration numbers, the phone's thermal level, how long the tracker took per frame.
- The phone's model identifier (for example iPhone15,2), the iOS version and the app version.
- Only if you switch on **Include camera images**: small grayscale pictures, at most 480 pixels wide, one per frame. They can show your room and the people in it. Colour is never kept.
- The recording day (not the time of day) in the manifest, and a note only if you type one when sending.

Never recorded: your name, Apple ID or any account, the device serial number, UDID or advertising identifier, location of any kind, Wi-Fi or network information, audio. The manifest is built from a fixed list of fields and a test checks that no other field can appear.

## Where it is, how long it stays

- In the app's own folder (Application Support, so it is not in Files), excluded from device and iCloud backups. The folder has iOS file protection "complete unless open": the files cannot be read while the phone is locked, except that a recording being written keeps writing.
- A recording starts only if the phone has room for a whole one (512 MB) plus 256 MB to spare. If a write fails (for example the disk fills), the recording ends as "failed" and the switch turns off.
- The copy built for the share sheet is a temporary file; it is removed when the sheet closes, and any left by a killed app are removed at the next launch. Only one send can be open at a time.
- A recording that is still running is shown in the list but cannot be sent or deleted until it ends. One the app never closed (killed, crashed) is listed as ended early, with its counts read from what reached the disk, and can still be sent.
- At most 512 MB for one recording and 1 GB for all of them (the oldest are deleted to make room). A recording stops by itself after 5 minutes (1 minute with images) or at the size limit, and when the camera stops (for example if the app goes to the background).
- Deleted automatically 14 days after it was made, or 14 days after you last shared it if that is later. "Shared" means the system share sheet reported completion, which also happens for Save to Files or Copy: the app cannot tell whether the data left the phone. You can delete one, or all, any time in Settings > Own tracker options > Recordings (each asks you to press twice).

## Sending

Settings > Recordings > **Send** opens a sheet on the phone's screen: one picture from the recording if it has images, what is inside, and an optional note. **Continue** opens the system share sheet with ONE zip file. You choose where it goes (Mail, AirDrop, Files, anything else) or you cancel. The zip holds `manifest.json` (open it to see exactly what is inside), `trace.jsonl`, `health.jsonl` and, only if you included them, `trace-cam0/` with the pictures.

The app makes no network connection for any of this: no upload, no analytics, no server address, nothing automatic. `app/Packages/AfterglowPoseSeam/Sources/AfterglowPoseSeam/DeveloperContact.swift` holds the one place a developer mail address can be set; it is set to the developer's mailbox, and a **Send to developer** row prefills a mail to it, which you still have to send yourself. You can also use the plain share sheet to send it anywhere else. Once sent, the row says **Sent**. The zip's name ends in a mark made from the recording's own data, so the same recording sent again has the same name.

A recording of any length can be sent. Under 10 seconds the list says it is very short: the tracker needs about a second of steady health before it gives a full position, so a few seconds show little else.

`PrivacyInfo.xcprivacy` is unchanged: the app collects nothing; a file only leaves the phone when you hand it to the share sheet.

## For the developer

`zsh Tools/vio_replay_recording.sh <archive.zip>` unpacks a received archive (a checking extractor: regular files and folders only under `afterglow-recording/`, no symlinks or other special entries, no `..`, absolute, backslash or control-character names, a cap on entries and on total size, every path kept inside the output folder; manifest text is printed with control characters replaced) and replays it with `vioeval replay`; see `core/vio/README.md`, "Replaying a user recording". A received archive is a person's data: keep it out of the repo and delete it when done.

## Developer launch options (debug builds only)

`vioTrace 1` (and `vioTracePixels 1` with it) switch the recording on at launch, and record only while the own tracker is the pose source: turn the own tracker on as well, or pass `poseSource 2`. A release build ignores them, so a launch option alone never starts a recording there.
