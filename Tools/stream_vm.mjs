// `soren run Afterglow stream-windows`: the released Windows streamer in a throwaway VM on the NAS,
// tried three ways. The VM has no network, no sound card and no graphics card; this gives it a
// virtual USB sound card, and joins it to the app's Simulator through its own container.
//   1. afterglow-check   pairing, picture, sound, mouse, reconnecting (on Windows)
//   2. keys_check        the controller as keys, the keyboard, colours, button-to-picture (on Windows)
//   3. the app           in the Simulator inside the QA guest (never on this Mac): pairing, the
//                        Windows picture, its sound, a mouse click, and coming back without a code
// The app's packets go: Simulator -> this Mac (only the guests can reach that address) -> the VM's
// container -> a TCP port forwarded into the VM -> UDP to the streamer. Nothing on the NAS is changed, and the VM is deleted.
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const soren = join(process.env.SOREN_APPS_ROOT || join(homedir(), 'Documents/mine/Personal/Apps'), '_shared/soren');
const { resolveVmConfig, ensureHostStartingVm, acquireLock, sshBaseArgs, target, GUEST_DEVELOPER_DIR } = await import(join(soren, 'lib/vm.mjs'));
const nasScript = join(soren, 'nas-vm/nas-vm.sh');
const built = join(homedir(), 'Library/Developer/Afterglow/stream-check');
const derived = join(homedir(), 'Library/Developer/Afterglow/stream-derived');
const out = join(tmpdir(), 'afterglow/stream-windows');
const PORT = 47811;
const BRIDGE = 47900; // the TCP end of the relay, inside the VM
const BUNDLE = 'com.wemiller.afterglow';
const win = 'C:\\Users\\qa\\afterglow';

if (!process.env.SOREN_VM_DOCKER_HOST) throw new Error('set SOREN_VM_DOCKER_HOST to the NAS, e.g. ssh://fort');
const env = { ...process.env, SOREN_VM_OWNER: `afterglow-${process.pid}-${randomBytes(4).toString('hex')}`, SOREN_VM_SESSION_TIMEOUT: '900', DOCKER_HOST: process.env.SOREN_VM_DOCKER_HOST };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const failures = [];
const check = (good, what, detail = '') => { console.log(`${good ? 'ok   ' : 'FAIL '}  ${what}${detail ? `: ${detail}` : ''}`); if (!good) failures.push(what); };

function run(cmd, args, { timeout = 15 * 60_000, quiet = false, allow = false, input } = {}) {
  const r = spawnSync(cmd, args, { cwd: root, env, encoding: 'utf8', timeout, input, maxBuffer: 64 << 20 });
  const text = `${r.stdout || ''}${r.stderr || ''}`;
  if (!quiet) process.stdout.write(text);
  if (r.status !== 0 && !allow) throw new Error(`${cmd} ${args.slice(0, 2).join(' ')} failed (${r.status ?? r.signal}): ${text.slice(-600)}`);
  return { code: r.status, text };
}
const vm = (args, options) => run(nasScript, args, options);
const monitor = (line) => run('docker', ['exec', '-i', 'soren-vm', 'socat', '-t2', '-', 'UNIX-CONNECT:/tmp/monitor.sock'], { input: `${line}\n`, quiet: true }).text;

const cleanups = [];
let cleaned = false;
function cleanup() {
  if (cleaned) return;
  cleaned = true;
  for (const undo of cleanups.reverse()) { try { undo(); } catch (e) { console.log(`cleanup: ${e.message}`); } }
}
for (const [signal, code] of [['SIGINT', 130], ['SIGTERM', 143], ['SIGHUP', 129]]) process.on(signal, () => { cleanup(); process.exit(code); });
process.on('exit', cleanup);

async function main() {
  rmSync(out, { recursive: true, force: true });
  mkdirSync(out, { recursive: true });
  run('zsh', ['Tools/fetch_stream_check.sh'], { timeout: 70 * 60_000 });

  // Our turn on the QA guest before anything heavy, as every Soren suite does.
  const found = await ensureHostStartingVm(resolveVmConfig(true), { log: console.log });
  if (found.error) throw new Error(found.error);
  const guest = found.cfg;
  const lock = await acquireLock('Afterglow stream-windows', { timeoutMs: guest.lockTimeoutMs, log: console.log });
  if (!lock.ok) throw new Error(`the QA guest stayed busy: ${JSON.stringify(lock.owner)}`);
  cleanups.push(() => lock.release());

  console.log('== building the app for the Simulator');
  run('sh', ['-c', 'cd app && xcodegen generate >/dev/null'], { quiet: true });
  run('xcodebuild', ['-project', 'app/Afterglow.xcodeproj', '-scheme', 'Afterglow', '-configuration', 'Debug', '-destination', 'generic/platform=iOS Simulator',
    '-derivedDataPath', derived, 'ARCHS=arm64', 'CODE_SIGNING_ALLOWED=NO', '-quiet', 'build'], { timeout: 40 * 60_000, quiet: true });

  console.log('== a throwaway Windows VM');
  const deadline = Date.now() + 60 * 60_000;
  for (;;) {
    const s = vm(['status', 'windows11'], { quiet: true, allow: true });
    if (s.code === 0) {
      cleanups.push(() => vm(['down'], { allow: true, quiet: true }));
      if (vm(['up', 'windows11'], { allow: true }).code === 0) break;
      cleanups.pop()();
    } else if (s.code !== 75) throw new Error(`the NAS VM can't be used: ${s.text}`);
    if (Date.now() > deadline) throw new Error('the NAS VM stayed busy');
    await sleep(30_000);
  }
  // A USB sound card plugged into this VM only; Windows has its driver.
  monitor('device_add usb-audio,id=snd0');
  check(/USB Audio/i.test(monitor('info usb')), 'A virtual sound card is plugged in');
  // TCP: this isolated network forwards it both ways, and loses the replies to forwarded UDP.
  monitor(`hostfwd_add tcp:127.0.0.1:${BRIDGE}-:${BRIDGE}`);

  vm(['ssh', `if not exist ${win} mkdir ${win}`]);
  for (const f of ['afterglow-streamer.exe', 'afterglow-check.exe', 'keys_check.exe', 'scene.ps1']) vm(['put', join(built, f), `C:/Users/qa/afterglow/${f}`]);
  for (const f of ['stream_vm_scene.ps1', 'stream_vm_bridge.ps1']) vm(['put', join(root, 'Tools', f), `C:/Users/qa/afterglow/${f}`]);
  // Without a route the streamer finds no address for its code; and Windows' "allow this app?" would cover the screen.
  vm(['ssh', 'powershell -NoProfile -Command "Get-NetAdapter | Where-Object Status -eq Up | ForEach-Object { New-NetRoute -DestinationPrefix 0.0.0.0/0 -InterfaceIndex $_.ifIndex -NextHop 10.0.2.2 -ErrorAction SilentlyContinue | Out-Null }"']);
  vm(['ssh', `powershell -NoProfile -Command "New-NetFirewallRule -DisplayName afterglow -Direction Inbound -Action Allow -Program ${win}\\afterglow-streamer.exe | Out-Null; New-NetFirewallRule -DisplayName afterglow-bridge -Direction Inbound -Action Allow -Protocol TCP -LocalPort ${BRIDGE} | Out-Null"`]);
  // Just after boot Windows is too busy to keep up, and the new sound card isn't the default yet.
  await sleep(60_000);
  // The first tones a new sound card is given can come out silent: play some before one is listened for.
  vm(['session', 'powershell -NoProfile -Command "1..6 | ForEach-Object { [console]::beep(440, 500); Start-Sleep 1 }"'], { allow: true });

  console.log('== on Windows: the streamer against its own checks');
  check(vm(['session', `${win}\\afterglow-check.exe --least 2 --most 1500 --tone`], { allow: true }).code === 0, 'afterglow-check, sound included');
  check(vm(['session', `${win}\\keys_check.exe`], { allow: true }).code === 0, 'keys_check');

  console.log('== the app, in the Simulator in the QA guest');
  await app(guest);
}

async function app(guest) {
  const ssh = (command, options) => run('ssh', [...sshBaseArgs(guest), target(guest), `export DEVELOPER_DIR=${GUEST_DEVELOPER_DIR}; ${command}`], options);
  const quote = (s) => `'${s.replace(/'/g, `'\\''`)}'`;

  // The address of this Mac that the guest reaches it by, which nothing outside this Mac can.
  const host = ssh(`route -n get default | awk '/gateway/{print $2}'`, { quiet: true }).text.trim().split('\n').pop();
  if (!/^192\.168\.\d+\.1$/.test(host)) throw new Error(`the guest's gateway isn't this Mac's private bridge: ${host}`);

  const desktop = spawn(nasScript, ['session', `powershell -NoProfile -ExecutionPolicy Bypass -File ${win}\\stream_vm_scene.ps1`], { env, stdio: ['ignore', 'pipe', 'pipe'] });
  let said = '';
  for (const pipe of [desktop.stdout, desktop.stderr]) pipe.on('data', (d) => { said += d; });
  cleanups.push(() => desktop.kill('SIGKILL'));
  let code;
  for (let i = 0; i < 60 && !code; i++) {
    await sleep(3000);
    code = /afterglow-pc:1\/[0-9a-f]+\/[0-9a-f]+\/\S+/.exec(vm(['ssh', `type ${win}\\streamer.txt`], { quiet: true, allow: true }).text)?.[0];
  }
  if (!code) {
    console.log(`the desktop session (${desktop.exitCode === null ? 'still running' : `ended ${desktop.exitCode}`}) said: ${said}`);
    vm(['ssh', `dir ${win} & type ${win}\\streamer.txt & tasklist | findstr /i "afterglow powershell keys_check"`], { allow: true });
    throw new Error('the streamer in the VM showed no code');
  }
  const relay = spawn('/usr/bin/perl', [join(root, 'Tools/udp_over_pipe.pl'), `${host}:${PORT}`,
    'docker', 'exec', '-i', 'soren-vm', 'socat', '-', `TCP:127.0.0.1:${BRIDGE}`], { env, stdio: 'inherit' });
  cleanups.push(() => relay.kill('SIGTERM'));
  // The same code with the relay as the computer's address.
  code = `${code.split('/').slice(0, -1).join('/')}/${host}:${PORT}`;

  const devices = ssh('xcrun simctl list devices available', { quiet: true }).text;
  const sim = (devices.match(/iPhone 1[6-9] Pro Max \(([0-9A-F-]{36})\)/g) || devices.match(/iPhone \d\d[^(\n]*\(([0-9A-F-]{36})\)/g) || []).pop()?.match(/[0-9A-F-]{36}/)[0];
  if (!sim) throw new Error('the guest has no iPhone simulator');
  const remote = `/Users/${guest.user}/qa/afterglow-stream`;
  ssh(`rm -rf ${remote}; mkdir -p ${remote}`, { quiet: true });
  run('rsync', ['-a', '-e', ['ssh', ...sshBaseArgs(guest)].map(quote).join(' '), join(derived, 'Build/Products/Debug-iphonesimulator/Afterglow.app'), `${target(guest)}:${remote}/`]);

  const steps = ['wait 5', 'press win:home:close', 'open computer', 'wait 2', `computer ${code}`, 'wait 20', 'shot computer-screen',
    'look 0 -24', 'wait 1.5', 'shot computer-controls', 'press pointer', 'look 0 0', 'wait 3', 'tap', 'wait 3', 'press hide', 'wait 10',
    'press win:computer:close', 'open computer', 'wait 2', 'shot computer-known', 'press join:0', 'wait 20', 'shot computer-again'].join(';');
  cleanups.push(() => ssh(`xcrun simctl shutdown ${sim}`, { quiet: true, allow: true, timeout: 120_000 }));
  ssh(`xcrun simctl boot ${sim} 2>/dev/null; xcrun simctl bootstatus ${sim} -b >/dev/null && xcrun simctl uninstall ${sim} ${BUNDLE} 2>/dev/null; xcrun simctl install ${sim} ${remote}/Afterglow.app`
    + ` && SIMCTL_CHILD_AFTERGLOW_view=1 SIMCTL_CHILD_AFTERGLOW_hands=0 SIMCTL_CHILD_AFTERGLOW_actions=${quote(steps)} xcrun simctl launch ${sim} ${BUNDLE}`);
  const data = ssh(`xcrun simctl get_app_container ${sim} ${BUNDLE} data`, { quiet: true }).text.trim().split('\n').pop();
  const read = () => ssh(`cat ${quote(`${data}/Documents/session.log`)}`, { quiet: true, allow: true }).text;
  let log = '';
  for (let i = 0; i < 40 && !log.includes('[Actions] shot computer-again'); i++) { await sleep(6000); log = read(); }
  await sleep(4000);
  log = read();
  for (const line of log.split('\n').filter((l) => l.includes('[Stream]'))) console.log(line.slice(0, 220));

  const connected = (log.match(/\[Stream\] Connected;/g) || []).length;
  check(connected >= 1, 'The app pairs with the Windows computer');
  check(connected >= 2, 'The app comes back without a code', `${connected} connections`);
  const stats = [...log.matchAll(/\[Stream\] (\d+) pictures\/s, ([\d.]+) ms screen to phone, ([\d.]+) ms round trip.*?; (\d+) decoded; (\d+) sound packets, loudest (\d+)%/g)].map((m) => m.slice(1).map(Number));
  const most = (i) => Math.max(0, ...stats.map((s) => s[i]));
  const delays = stats.map((s) => s[1]).sort((a, b) => a - b);
  check(most(3) > 0, 'Windows pictures are decoded by the app', `${most(3)} decoded, up to ${most(0)} a second, screen to phone middle ${delays[delays.length >> 1] ?? '?'} ms, round trip ${most(2)} ms at most`);
  check(most(4) > 0 && most(5) > 5, "Windows sound reaches the app", `${most(4)} packets, loudest ${most(5)}%`);
  const scene = vm(['ssh', `type ${win}\\scene.log`], { quiet: true, allow: true }).text;
  // Only the click: the window also hears moves when its own mark passes under a still pointer.
  check(/^down 1001/m.test(scene), "The app's gaze mouse clicks on Windows");

  run('rsync', ['-a', '-e', ['ssh', ...sshBaseArgs(guest)].map(quote).join(' '), `${target(guest)}:${data}/Documents/gallery/`, `${out}/`], { allow: true });
  run('rsync', ['-a', '-e', ['ssh', ...sshBaseArgs(guest)].map(quote).join(' '), `${target(guest)}:${data}/Documents/session.log`, `${out}/`], { allow: true });
  const colours = seen(join(out, 'computer-screen.png'));
  check(colours.every((n) => n > 0.02), "The app shows Windows' four colours", `red ${pct(colours[0])}, green ${pct(colours[1])}, blue ${pct(colours[2])}, white ${pct(colours[3])} of the picture`);
  vm(['ssh', `echo stop> ${win}\\stop`], { allow: true });
  console.log(`pictures and log: ${out}`);
}

const pct = (n) => `${Math.round(n * 100)}%`;

/** How much of a picture is each of the scene's colours. */
function seen(png) {
  const bmp = join(mkdtempSync(join(tmpdir(), 'afterglow-')), 'p.bmp');
  try { execFileSync('sips', ['-s', 'format', 'bmp', png, '--out', bmp], { stdio: 'ignore' }); } catch { return [0, 0, 0, 0]; }
  const b = readFileSync(bmp);
  const start = b.readUInt32LE(10), width = b.readInt32LE(18), height = Math.abs(b.readInt32LE(22)), bytes = b.readUInt16LE(28) / 8;
  const row = Math.ceil(width * bytes / 4) * 4;
  const n = [0, 0, 0, 0];
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const i = start + y * row + x * bytes;
      const [blue, green, red] = [b[i] > 180, b[i + 1] > 180, b[i + 2] > 180];
      const [noBlue, noGreen, noRed] = [b[i] < 80, b[i + 1] < 80, b[i + 2] < 80];
      if (red && noGreen && noBlue) n[0]++;
      else if (noRed && green && noBlue) n[1]++;
      else if (noRed && noGreen && blue) n[2]++;
      else if (red && green && blue) n[3]++;
    }
  }
  return n.map((c) => c / (width * height));
}

try {
  await main();
} catch (e) {
  check(false, 'The run', e.message);
}
cleanup();
console.log(failures.length ? `\n${failures.length} failed: ${failures.join('; ')}` : '\nEverything works.');
process.exit(failures.length ? 1 : 0);
