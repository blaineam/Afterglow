import { homedir } from 'node:os';

// QA gates for Afterglow XR — resolved by: node ../_shared/soren/soren.mjs run Afterglow
// Build products live under ~/Library, off iCloud, as in Tools/native_build_and_run.sh.
// Where Tools/fetch_stream_check.sh puts the Windows programs.
const streamCheck = `${homedir()}/Library/Developer/Afterglow/stream-check`;
const dd = (suite) => `${homedir()}/Library/Developer/Afterglow/soren-${suite}`;

export default {
  name: 'Afterglow XR',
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
    // The computer's side of game streaming on a real Windows desktop: the throwaway VM on the NAS.
    // Needs SOREN_VM_DOCKER_HOST, and the branch pushed (CI builds the Windows programs).
    'stream-windows': {
      type: 'nas-desktop',
      desktop: 'windows11',
      prepare: 'zsh Tools/fetch_stream_check.sh',
      put: ['afterglow-streamer.exe', 'afterglow-check.exe', 'keys_check.exe', 'scene.ps1']
        .map((f) => ({ from: `${streamCheck}/${f}`, to: `C:/Users/qa/afterglow/${f}` })),
      // In the throwaway VM only. It has no network, so without a route the streamer finds no address
      // to put in its code; and Windows' "allow this app?" question would cover the screen.
      setup: [
        'powershell -NoProfile -Command "Get-NetAdapter | Where-Object Status -eq Up | ForEach-Object { '
          + 'New-NetRoute -DestinationPrefix 0.0.0.0/0 -InterfaceIndex $_.ifIndex -NextHop 10.0.2.2 -ErrorAction SilentlyContinue | Out-Null }"',
        'powershell -NoProfile -Command "New-NetFirewallRule -DisplayName afterglow -Direction Inbound -Action Allow '
          + '-Program C:\\Users\\qa\\afterglow\\afterglow-streamer.exe | Out-Null"',
      ],
      run: [
        // Pairing, picture, mouse and the used code. No sound card here and no ViGEmBus. No graphics
        // card either, so the speed limits only catch a stream that has all but stopped.
        'C:\\Users\\qa\\afterglow\\afterglow-check.exe --least 2 --most 1500',
        // The controller as keys and mouse, the keyboard, the colours and button-to-picture time.
        'C:\\Users\\qa\\afterglow\\keys_check.exe',
      ],
      timeoutMs: 10 * 60_000,
      screenshot: 'failure',
      description: 'The released streamer on Windows 11: pairing, the screen\'s picture, the controller as keys '
        + 'and mouse, the keyboard, and button-to-picture time (software encoder; no sound card, no radio)',
      tags: ['regression', 'streaming'],
    },
  },
  release: { requireGreen: ['unit', 'l10n', 'languages', 'watch-link'] },
};
