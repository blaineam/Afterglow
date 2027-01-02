import { homedir } from 'node:os';

// QA gates for Afterglow XR — resolved by: node ../_shared/soren/soren.mjs run Afterglow
// Build products live under ~/Library, off iCloud, as in Tools/native_build_and_run.sh.
const dd = (suite) => `${homedir()}/Library/Developer/Afterglow/soren-${suite}`;

export default {
  name: 'Afterglow XR',
  // GitHub's Macs run the same suites (.github/pipeline.json); `soren pull` brings the results to the QA page.
  github: { repo: 'blaineam/Afterglow', workflow: 'pipeline.yml' },
  suites: {
    unit: {
      type: 'xcodebuild-test',
      project: 'app/Afterglow.xcodeproj', scheme: 'Afterglow',
      // Its own Simulator. The "<App> UI <device type>" name is what lets Soren create it in the QA
      // guest and run the tests there; any other custom name is skipped, never run on this Mac.
      destination: 'platform=iOS Simulator,name=Afterglow UI iPhone 18 Pro Max,OS=27.2',
      derivedDataPath: dd('unit'),
      description: 'Game logic, the lock\'s spoken digits, speech and watch callbacks off the main actor',
      tags: ['regression'],
    },
    'tracking-core': {
      type: 'cmd', cmd: 'zsh',
      args: ['Tools/test_tracking_core.sh'],
      description: 'The hand solver, pinch detector, geometry and filters as a Swift package: plain swift test '
        + 'with no Simulator, warnings as errors, and a check that it imports nothing device-bound',
      tags: ['regression'],
    },
    'hands-scorer': {
      type: 'cmd', cmd: 'zsh',
      args: ['Tools/hand_score.sh', 'check'],
      description: 'The synthetic hand scorer: seeded scenes through the real solver, no Simulator or device; '
        + 'exits 1 if a gated metric is worse than Baselines/hands-baseline.json (direction-only, noise model unfitted)',
      tags: ['regression'],
    },
    'video-mirror': {
      type: 'cmd', cmd: 'zsh',
      args: ['Tools/test_video_mirror.sh'],
      description: 'The browser\'s video mirror script under node: its picture checks, log lines and box maths, and the '
        + 'whole script against a stand-in page (no Simulator, no browser; it cannot speak for WebKit on a phone)',
      tags: ['regression'],
    },
    'webxr-layer': {
      type: 'cmd', cmd: 'zsh',
      args: ['Tools/test_webxr.sh'],
      description: 'The browser\'s WebXR layer in WebKit through Playwright: sessions, both eyes, head and hands, AR, '
        + 'leaving, a refused session, and the page\'s GL state (no Simulator; it cannot speak for a phone\'s speed)',
      tags: ['regression'],
    },
    plus: {
      type: 'cmd', cmd: 'swift',
      args: ['test', '--package-path', 'app/Packages/AfterglowPlus'],
      description: 'Who has which feature, the week\'s three WebXR experiences, the catalog file, and when the plans may open',
      tags: ['regression'],
    },
    l10n: {
      type: 'cmd', cmd: 'python3',
      args: ['-I', 'Tools/check_l10n.py'],
      description: 'Catalogs complete in all 8 languages, specifiers in order, emoji, tags and {fps} kept, '
        + 'no interface string left out of a String(localized:)',
      tags: ['regression'],
    },
    languages: {
      type: 'cmd', cmd: 'zsh',
      args: ['Tools/test_languages.sh'],
      description: 'The app launches and runs in each of the nine languages on the Simulator, from a built '
        + 'bundle whose .lproj folders hold the phone, watch and permission strings',
      tags: ['regression'],
    },
    door: {
      type: 'cmd', cmd: 'zsh',
      args: ['Tools/test_door_generator.sh'],
      description: 'Every door the site generates, in one piece, clear of the phone and of the stretched shell, shut and on its hinge',
      tags: ['regression'],
    },
    'watch-link': {
      type: 'cmd', cmd: 'zsh',
      args: ['Tools/test_watch_link.sh'], lease: 'sim',
      description: 'A watch Select and crown scroll reach the phone\'s frame loop over paired Simulators',
      tags: ['regression'],
    },
  },
  release: { requireGreen: ['unit', 'plus', 'webxr-layer', 'l10n', 'languages', 'watch-link'] },
};
