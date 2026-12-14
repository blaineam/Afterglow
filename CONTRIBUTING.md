# Contributing to Afterglow

Afterglow is a native Swift, Metal and ARKit app that turns an iPhone and a printed Cardboard-style viewer into a phone VR headset: 3D photos, panoramas, a WebXR browser, and games. Thank you for thinking about helping. Small fixes, bug reports and good questions are all welcome.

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

Follow what the code around your change already does: Swift and Metal, small focused files, and clear names. Keep everything on the phone unless a feature truly needs the network, and say so in the pull request if it does. New visible text needs its translations; `Tools/check_l10n.py` checks them. Printable-viewer changes live in `Hardware/`.

## Proposing a change

1. Fork the repository and make a branch.
2. Keep the change focused: one idea per pull request, with the tests that go with it.
3. Run the checks above, then open a pull request that says what changed and why.

## License of your contribution

Contributions are accepted under the project's [GNU AGPL-3.0-or-later](LICENSE) **including the
additional permissions in [LICENSE-EXCEPTIONS.md](LICENSE-EXCEPTIONS.md)**, so the app-store distribution
exception survives whoever holds copyright in a given part. Sign off your commits (`git commit -s`) to
certify the [Developer Certificate of Origin](https://developercertificate.org/): that you wrote the change,
or have the right to submit it under these terms. Do not paste in code under an incompatible license.

## Reporting a bug

Open an issue and tell us what you did, what you expected, what happened instead, and your version and
device or system. A screenshot or log helps. Please leave personal data out of it.

Thanks again. We are glad you are here.
