# Tracker recording (opt-in, for debugging the own tracker)

Afterglow's own head tracker is experimental and off by default. If you switch it on and it misbehaves on your phone, the app can record what the tracker was fed so the developer can replay the problem on a computer. This is entirely your choice, at every step, and nothing leaves your phone unless you send it.

## What it is

Settings > Own tracker options (the row exists only while the own tracker is on):

- **Show tracker status**: a small light and a word for the tracker's health. A debugging aid, off by default. It is saved.
- **Record tracker session**: on starts a recording, off stops it. It is never saved: every launch starts with it off. While it runs a small red pill with the time floats in view (it takes no space from anything). A release build does not start a recording from a launch option.
- **Include camera images**: a separate, second choice, off by default and off again after every recording. It can only be changed before a recording starts.
- **What is recorded** (a page) and **Recordings** (the list).

## What is recorded

- Motion sensor data (gyroscope and accelerometer) with its times.
- For every camera frame: its time and exposure, how many feature tracks the tracker held and followed, and its health, as counts and a word (not where the features were).
- The camera's reported image size and calibration numbers, the phone's thermal level, how long the tracker took per frame.
- The phone's model identifier (for example iPhone15,2), the iOS version and the app version.
- Only if you switch on **Include camera images**: small grayscale pictures, at most 480 pixels wide, one per frame. They can show your room and the people in it. Colour is never kept.
- The recording day (not the time of day) in the manifest, and a note only if you type one when sending.

Never recorded: your name, Apple ID or any account, the device serial number, UDID or advertising identifier, location of any kind, Wi-Fi or network information, audio. The manifest is built from a fixed list of fields and a test checks that no other field can appear.

## Where it is, how long it stays

- In the app's own folder (Application Support, so it is not in Files), excluded from device and iCloud backups.
- At most 512 MB for one recording and 1 GB for all of them (the oldest are deleted to make room). A recording stops by itself after 5 minutes (1 minute with images) or at the size limit, and when the camera stops (for example if the app goes to the background).
- Deleted automatically 14 days after it was made, or 14 days after you last shared it if that is later. You can delete one, or all, any time in Settings > Own tracker options > Recordings (each asks you to press twice).

## Sending

Settings > Recordings > **Send** opens a sheet on the phone's screen: one picture from the recording if it has images, what is inside, and an optional note. **Continue** opens the system share sheet with ONE zip file. You choose where it goes (Mail, AirDrop, Files, anything else) or you cancel. The zip holds `manifest.json` (open it to see exactly what is inside), `trace.jsonl`, `health.jsonl` and, only if you included them, `trace-cam0/` with the pictures.

The app makes no network connection for any of this: no upload, no analytics, no server address, nothing automatic. `app/Packages/AfterglowPoseSeam/Sources/AfterglowPoseSeam/DeveloperContact.swift` holds the one place a developer mail address can be set; it is empty (a TODO for the owner), and while it is empty only the plain share sheet is offered. When it is set, a **Send to developer** row prefills a mail, which you still have to send yourself.

`PrivacyInfo.xcprivacy` is unchanged: the app collects nothing; a file only leaves the phone when you hand it to the share sheet.

## For the developer

`zsh Tools/vio_replay_recording.sh <archive.zip>` unpacks a received archive (entry names are checked first) and replays it with `vioeval replay`; see `core/vio/README.md`, "Replaying a user recording". A received archive is a person's data: keep it out of the repo and delete it when done.

## Developer launch options (debug builds only)

`vioTrace 1` (and `vioTracePixels 1` with it) switch the recording on at launch. A release build ignores them, so a launch option alone never starts a recording there.
