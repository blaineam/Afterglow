# Afterglow Plus

The optional paid tier: monthly, yearly, or once for good. Prices live in App Store Connect and are
shown from StoreKit, never written here or in the app. Player Won, Miller Ultimate and Ultimate
Lifetime include it.

## What is free, what is Plus

| Feature | `PlusFeature` | Without Plus |
| --- | --- | --- |
| WebXR experiences | `unlimitedExperiences` | Three different ones a week. Going back to one of them is free, and any can be swapped for another at any time. A week starts with the first one opened. |
| Places | `allPlaces` | Five of the bundled ones (`FreePlaces`), the synthwave surroundings and your room |
| Your own 360 pictures | `ownPlaces` | Not as surroundings; the Media window still shows them |
| Files window | `filesPlayer` | Locked; the Photos library stays free |
| Saved logins | `savedPasswords` | Not saved or filled in. Ones saved before are kept. |
| Passcode lock | `passcodeLock` | Can't be set. One set before keeps working and can be taken off. |
| Own 6DoF tracker (ultra-wide) | `ultraWideTracking` | Locked; the 3DoF ultra-wide mode stays free |
| Game streaming | `gameStreaming` | Not built yet: not offered until it leaves `PlusFeature.notBuiltYet` |
| Protected video | `protectedVideo` | The same |

People whose first install came before Plus (`Plus.firstBuildWithPlus`) keep everything in the first
seven rows. That is one line to change: `Plus.earlyUsers`.

## Putting a feature behind Plus

1. Add a case to `PlusFeature` (`app/Packages/AfterglowPlus`), and to `existedBeforePlus` if people
   already have it. If it isn't finished, add it to `notBuiltYet`, so it is not offered for sale.
2. Give it a title, a sentence and a symbol in `app/Afterglow/Plus/PlusWords.swift`, with the eight
   translations in `Localizable.xcstrings`.
3. Where the feature starts, ask, and otherwise open the headset's window:

   ```swift
   guard Plus.shared.allows(.gameStreaming) else { showPlus(for: .gameStreaming); return }   // in the renderer
   ```

   A class of its own takes `var onLocked: ((PlusFeature) -> Void)?`, which the renderer sets to
   `showPlus(for:)`, and `var allows` for its tests (see `PlacesApp`, `SettingsWindow`).

The window in the headset, the plans on the phone and the tests pick the case up by themselves.
Ask where the feature starts, never in the middle of it: something that is running is never cut off.

## Nothing is sold in the viewer

A locked feature opens the Plus window (`PlusWindow`) beside whatever is running. It says what Plus
holds, with no price. Its button only remembers that the plans are wanted; `PlansHandoff` then waits
until the phone is plainly out of the viewer (upright for a second, the app left and come back to, or
the phone view), and until no WebXR session, lock or game is running. The plans (`PlusPaywall`) open
on the phone's own screen. They are also under the cog, always.

## Who has Plus

`Plus` asks three sources and keeps the last answer for being offline: Afterglow's own plans
(StoreKit), a bundle (`SuiteLink`, the shared MillerSuite code in `app/Packages/MillerSuite`), and
whether the first install came before Plus (Apple's signed `AppTransaction`). TestFlight and App
Review have no such record, so there everyone is new and purchases are the sandbox's.

A bundle bought in another app is recognised through the shared Keychain groups and the person's own
iCloud. Which apps may sell one is a private list that `Tools/embed_suite_registry.sh` puts into the
build. A build without it, such as one from this public source, knows only Afterglow's own plans.

To try either side in a Debug build: `--ei plus 1` or `--ei plus 0`.

## The WebXR catalog

`app/Afterglow/Plus/webxr-catalog.json` ships in the app; the same file is published at
`https://wemiller.com/apps/afterglow/webxr-catalog.json`. The app checks the published one once a day,
when the browser's start page is open, with an ETag, and keeps the last good download. To change the
catalog, edit the file, raise `updated`, let the *WebXR* workflow open every entry, and publish it on the
site: no app update is needed.

```json
{ "format": 1, "updated": "2026-12-28", "categories": ["Places", "Games"],
  "experiences": [{ "id": "short-name", "title": "…", "author": "…", "url": "https://…",
    "kind": "vr | ar | both", "category": "Places", "input": "look | gaze | pinch",
    "summary": "One sentence.", "summaries": { "de": "…" }, "cautions": ["motion", "flashing", "sound", "heavy"], "headset": true }] }
```

An older app leaves a file with a higher `format` alone, drops entries it can't use (not https, no
known category, a repeated id), and never goes back to an older `updated`.

`headset` is for a page that hides its VR button from a phone's browser: the app then gives a headset's
name there, and only there.

## Tests

- `swift test --package-path app/Packages/AfterglowPlus`: the rules.
- `AfterglowTests/PlusTests.swift`: each lock, the window, the handoff and the catalog's loader in the app.
- `AfterglowTests/PlusTests.swift` also covers buying, a plan ending and a refund, from the answers the App Store gives.
- `AfterglowTests/PlusStoreTests.swift`: the same against StoreKit's own test store. Run it from Xcode: from the command
  line recent simulators never get that store (a known fault of Apple's), and there these four tests skip themselves.
- `AfterglowTests/TourTests.swift`: the running app driven by its own test script: every window, every game, a WebXR
  session, the passcode, and each lock met in the viewer.
- `Tools/test_webxr.sh`: the browser's WebXR layer in WebKit; with `--catalog`, every experience in the
  catalog opened, looked around in, touched and left.
- CI runs all of it, and the WebXR workflow opens the catalog again every week, since those pages are
  other people's and change.
