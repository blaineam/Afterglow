# Security

Afterglow turns your phone into a headset, so it sees through your camera and tracks your head and hands. Everything runs on the phone, and we want to keep it that way.

## How to report a problem

Please report it privately, so it can be fixed before anyone can misuse it:

1. Open this repository's **Security** tab.
2. Choose **Report a vulnerability**.
3. Tell us what you found, how to reproduce it, and which version or commit you tested.

Please do not open a public issue or share details elsewhere until a fix is out. Please leave real
personal data, passwords and keys out of the report; made-up examples are plenty.

## What to expect

- A reply within a few days.
- A fix as quickly as we can make a safe one.
- Credit in the release notes, unless you would rather stay unnamed.

## What is in scope

- **Camera and tracking data:** anything that sends passthrough video, head pose or hand tracking off the phone, or shows it to a web page that should not have it.
- **The WebXR browser:** pages getting more access than they should (pose, hands, camera, other tabs, local files), and anything that breaks the line between one site and another.
- **Media parsing:** spatial photos and videos, panoramas, 360 photos, EXR files and metadata. Think crashes, memory problems and unchecked file contents.
- **The network paths:** Apple Music playback and the rhythm game's song-tempo lookup, which should send nothing beyond a song's title and artist, and only when needed.
- **The session log and files:** anything private ending up in `session.log` or in shared storage.
- **Build and install scripts** in `Tools/`, if they could run something you did not expect.

## What is not in scope

- Someone who already has your unlocked phone.
- Problems in a website you chose to open in the browser, unless Afterglow lets it do more than a normal page.
- Print, fit and comfort problems with the viewer; those are welcome as ordinary issues.

## Supported versions

Only the latest release gets security fixes. Please update before reporting, if you can.

Thank you for helping keep people's rooms and faces safe.
