<p align="center">
  <a href="https://wemiller.com/apps/afterglow/"><img src="docs/readme/icon.png" width="128" height="128" alt="Afterglow's app icon"></a>
</p>

<h1 align="center">Afterglow</h1>

<p align="center"><b>Phone VR, done properly.</b></p>

<p align="center">
  <a href="https://apps.apple.com/app/id6832358037"><img src="docs/readme/app-store.png" height="44" alt="Get Afterglow XR on the App Store"></a>&nbsp;
  <a href="https://makerworld.com/en/models/3559894-afterglow-cardboardxr-viewer-for-iphone-18-pro-max"><img src="docs/readme/viewer.png" height="44" alt="Print the viewer from MakerWorld"></a>&nbsp;
  <a href="https://wemiller.com/apps/afterglow/"><img src="docs/readme/website.png" height="44" alt="See more on the website"></a>
</p>

<p align="center">
  <img src="docs/readme/hero.webp" width="100%" alt="Four views from inside Afterglow: the launcher over a neon grid, a mountain meadow to sit in, a game with round green monsters, and a 360 photo of a spaceship corridor">
</p>

You remember the cardboard box with two lenses. You slid your phone in, said "whoa" for four minutes, and put it in a drawer. Afterglow is what that box always wanted to be.

It turns a recent Pro iPhone and a viewer you 3D print into a headset. Lean in and the picture leans with you. Hold up a hand and the app sees it. There's no controller, and nothing extra to charge.

## What you can do in there

- **Keep your room.** The cameras show it to you, and glass windows float in it and stay where you put them.
- **Use your hands.** Pinch to pick, grab to move, point to aim. An Apple Watch can be a controller too.
- **Step into your photos.** Spatial photos and videos play in 3D, panoramas wrap around you, and a 360 photo becomes the place you're in. Twenty-four places come with the app.
- **Browse the 3D web.** The built-in browser opens WebXR pages and, if you allow it, lets them follow your hands.
- **Play.** Twelve games, from mini golf on your floor to a roller coaster that's new on every ride.

Your photos, your room and your hands are never uploaded by the app. There are no accounts and no analytics.

## Get it

1. **The app.** [Afterglow XR](https://apps.apple.com/app/id6832358037) is free to download from the App Store. It needs iOS 26 and an iPhone with LiDAR. It's built and tuned on the iPhone 18 Pro Max, and other recent Pro models should work.
2. **The viewer.** [Print it from MakerWorld](https://makerworld.com/en/models/3559894-afterglow-cardboardxr-viewer-for-iphone-18-pro-max), then add two lenses and a strap ([the shopping list](Hardware/BOM.md)). With another iPhone, [make a door that fits it](https://wemiller.com/apps/afterglow/door/).

## Build it yourself

You need a Mac with Xcode 27, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and your iPhone, unlocked and plugged in. A free Apple ID in Xcode is enough to sign it.

```sh
brew install xcodegen
git clone https://github.com/blaineam/Afterglow.git
cd Afterglow
zsh Tools/native_build_and_run.sh
```

No iPhone at hand? Add `--sim` and it opens in the Simulator. [How Afterglow works](docs/HOW-IT-WORKS.md) has a big gallery and the tour of the code, and [the app's own readme](app/README.md) has every last detail.

## Lend a hand (or two, it tracks both)

Bugs, ideas and pull requests are all welcome. [Open an issue](https://github.com/blaineam/Afterglow/issues), or read [how to contribute](CONTRIBUTING.md) first. We keep things friendly here, and the [code of conduct](CODE_OF_CONDUCT.md) says how. For a security problem, please use **Report a vulnerability** on the Security tab.

## Thank you

- [brenpoly](https://github.com/brenpoly), whose [CardboardXR](https://github.com/brenpoly/CardboardXR) this project began as a fork of, and whose Mobile VR viewer the printed one is a remix of.
- [doctoravi8r](https://github.com/doctoravi8r), who wrote the browser's video playback: the video mirror, the video bar, full screen, the hand-off to the app's player, and WebGL players in the window.
- Google's [Cardboard SDK](https://github.com/googlevr/cardboard), for the lens math.
- [audiometa.io](https://audiometa.io), which provides the song tempo data for the rhythm game.

## License

Afterglow's code is free software under the [GNU AGPL, version 3 or later](LICENSE). Read it, learn from it, change it and share it, as long as you pass the same freedoms on. The Cardboard SDK ports and the older Unity releases stay under [Apache 2.0](LICENSES/Apache-2.0.txt).

The printable viewer is under CC BY-NC-SA 4.0: remix it and share it, but please don't sell it. The name, icon and artwork stay with Afterglow, and [TRADEMARKS.md](TRADEMARKS.md) explains what that means for a fork. The full list is in the [third-party notices](THIRD_PARTY_NOTICES.md).

<p align="center"><sub>Made by <a href="https://wemiller.com">Blaine Miller</a>, along with <a href="https://wemiller.com/apps/">a whole family of apps</a>.</sub></p>
