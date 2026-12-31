# Come and help

Thanks for looking behind the lenses. Afterglow is a native Swift, Metal and ARKit app that turns an iPhone and a printed Cardboard-style viewer into a phone VR headset. Small fixes, bug reports, ideas and good questions are all welcome, and you don't need to be an expert.

**Found a bug or have an idea?** [Open an issue](https://github.com/blaineam/Afterglow/issues). The rest of this page is for changing the code.

## Scope

Please read this before opening an issue or a pull request. Afterglow is open source, free to download and privacy-first. The App Store app has an optional paid tier ([docs/PLUS.md](docs/PLUS.md)).

- **Original work.** Afterglow XR will not copy other games' IP or accept clones of popular game titles. Original games and experiences are welcome.
- **Pull requests.** Afterglow accepts pull requests regardless of how they were built, as long as a human has properly tested and verified that the change is reliable before merge. Please say in the pull request how you tested it.
- **Languages.** The supported languages are English, German, Spanish, French, Italian, Japanese, Korean, Brazilian Portuguese and Simplified Chinese. There are no plans to expand beyond these, or to add right-to-left (RTL) language support. Please keep translations complete for the languages already in the catalogs, and do not add new ones.
- **New content through WebXR.** Afterglow has a full WebXR browser that can load any web-based WebXR experience. New content and experiences can be built and distributed through WebXR without a pull request or App Store review. That is the path for extra experiences that live on the web.
- **No SteamVR or game streaming.** There are no 6DoF controllers that can pair to an iPhone, which most VR experiences require, and Moonlight and similar solutions have proprietary licensing. There are no plans for SteamVR or similar game streaming apps beyond what the browser may already support. Please do not open pull requests for those.

The same standing scope is summarised for users in [How Afterglow works](docs/HOW-IT-WORKS.md#scope) and recorded with the plan in [ROADMAP.md](ROADMAP.md).

## Before you start

- Please read our [Code of Conduct](CODE_OF_CONDUCT.md). Be kind; assume good intent.
- For anything bigger than a small fix, please **open an issue first** so we can talk about the approach
  before you spend a week on it.
- Found a security problem? Do not open a public issue. Follow [SECURITY.md](SECURITY.md) instead.

## Build and test

You need a Mac with Xcode 27 and [xcodegen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`). The Xcode project is generated from `app/project.yml`, so do not commit a hand-edited project.

```sh
zsh Tools/native_build_and_run.sh --test     # unit tests in the Simulator
zsh Tools/native_build_and_run.sh --sim      # the Simulator harness
zsh Tools/native_build_and_run.sh --ei passthrough 1   # build, install and launch on a plugged-in phone
```

Continuous integration generates the project, builds for the Simulator with warnings treated as errors, runs the unit tests, and checks that the scripts in `Tools/` parse. Please make sure your change would pass the same. The app's own [README](app/README.md) is the full reference, and [KNOWN_ISSUES.md](KNOWN_ISSUES.md) lists what we already know about.

## Style

Follow what the code around your change already does: Swift and Metal, small focused files, and clear names. Keep everything on the phone unless a feature truly needs the network, and say so in the pull request if it does. New visible text needs its translations in the languages already supported; `Tools/check_l10n.py` checks them. Printable-viewer changes live in `Hardware/`.

## Proposing a change

1. Fork the repository and make a branch.
2. Keep the change focused: one idea per pull request, with the tests that go with it.
3. Have a human test the change and verify that it is reliable, then run the checks above.
4. Open a pull request that says what changed, why, and how it was tested.

## License of your contribution

Contributions are accepted under the project's [GNU AGPL-3.0-or-later](LICENSE). Sign off your commits (`git commit -s`) to
certify the [Developer Certificate of Origin](https://developercertificate.org/): that you wrote the change,
or have the right to submit it under these terms. Do not paste in code under an incompatible license.

Outside contributions also need the [contributor agreement](CLA.md), so the app can stay on the App Store. Tick its box in
your pull request. Changes to the printable viewer in `Hardware/upstream-stretch` and `Hardware/focus-brake` stay under
CC BY-NC-SA 4.0, like the files they build on.

If any part comes from someone else, say so, and say under which license. The name, icon and artwork are not licensed: see
[TRADEMARKS.md](TRADEMARKS.md).

## Reporting a bug

Open an issue and tell us what you did, what you expected, what happened instead, and your version and
device or system. A screenshot or log helps. Please leave personal data out of it.

Thanks again. We are glad you are here.
