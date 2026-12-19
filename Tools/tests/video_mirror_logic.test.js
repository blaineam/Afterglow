// The video mirror's pure logic (app/Afterglow/Browser/web/afterglow-video-mirror.js), run on the
// Mac with node's own test runner: node --test Tools/tests/   (Tools/test_video_mirror.sh)
// Loaded without a window, the script exports its logic and touches nothing else.
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const logic = require(path.join(__dirname, '..', '..', 'app', 'Afterglow', 'Browser', 'web', 'afterglow-video-mirror.js'));

function pixels(count, rgba) {
  const data = new Uint8ClampedArray(count * 4);
  for (let i = 0; i < count; i++) data.set(rgba, i * 4);
  return data;
}

test('source kinds', () => {
  assert.equal(logic.sourceKind('blob:https://example.com/1', false), 'stream');
  assert.equal(logic.sourceKind('https://example.com/a.mp4', false), 'file');
  assert.equal(logic.sourceKind('https://example.com/a.m3u8?x=1', false), 'hls');
  assert.equal(logic.sourceKind('', false), 'none');
  assert.equal(logic.sourceKind('data:video/mp4;base64,AA', false), 'other');
  assert.equal(logic.sourceKind('blob:https://example.com/1', true), 'protected');
});

test('the copy is no larger than the video, the cap or the box', () => {
  assert.deepEqual(logic.mirrorSize(1920, 1080, 800, 2, 1280), { width: 1280, height: 720 });
  assert.deepEqual(logic.mirrorSize(640, 360, 800, 2, 1280), { width: 640, height: 360 });
  assert.deepEqual(logic.mirrorSize(1920, 1080, 300, 1, 1280), { width: 320, height: 180 });
  assert.deepEqual(logic.mirrorSize(1920, 1080, 0, 1, 640), { width: 640, height: 360 });
  assert.deepEqual(logic.mirrorSize(0, 0, 300, 1, 1280), { width: 0, height: 0 });
  // A box a pixel wider keeps the same canvas (resizing a canvas clears it).
  assert.deepEqual(logic.mirrorSize(1920, 1080, 301, 1, 1280), logic.mirrorSize(1920, 1080, 300, 1, 1280));
});

test('a sampled frame is empty, black or a picture', () => {
  assert.equal(logic.sampleVerdict(pixels(64, [0, 0, 0, 0])).verdict, 'empty');
  assert.equal(logic.sampleVerdict(pixels(64, [0, 0, 0, 255])).verdict, 'black');
  assert.equal(logic.sampleVerdict(pixels(64, [8, 8, 8, 255])).verdict, 'black');
  const lit = logic.sampleVerdict(pixels(64, [120, 130, 140, 255]));
  assert.equal(lit.verdict, 'picture');
  assert.ok(lit.mean > 100 && lit.max >= lit.mean);
  // One lit pixel in a dark frame is still a picture.
  const one = pixels(64, [0, 0, 0, 255]);
  one.set([200, 200, 200, 255], 40);
  assert.equal(logic.sampleVerdict(one).verdict, 'picture');
  assert.equal(logic.sampleVerdict(new Uint8ClampedArray(0)).verdict, 'empty');
});

test('a picture shows at once, and black after that is a dark scene', () => {
  const state = logic.newPicture();
  assert.equal(logic.judge(state, 'picture', 1000, true), 'show');
  assert.equal(state.seen, true);
  assert.equal(logic.judge(state, 'black', 9000, true), 'show');
  assert.equal(state.gaveUp, false);
});

test('black is never shown: the other way is tried, then it gives up once and keeps watching', () => {
  const state = logic.newPicture();
  assert.equal(logic.judge(state, 'black', 1000, true), 'wait');
  assert.equal(logic.judge(state, 'black', 1000 + logic.BLACK_MS - 1, true), 'wait');
  assert.equal(logic.judge(state, 'black', 1000 + logic.BLACK_MS, true), 'switch');
  assert.equal(state.method, 'bitmap');
  assert.equal(logic.judge(state, 'empty', 1000 + logic.BLACK_MS + 10, true), 'wait');
  assert.equal(logic.judge(state, 'empty', 1000 + 2 * logic.BLACK_MS, true), 'giveup');
  assert.deepEqual(state.tried, ['black via video', 'empty via bitmap']);
  assert.equal(state.gaveUp, true);
  assert.equal(state.seen, false);
  // Said once; a later look that still finds black only waits.
  assert.equal(logic.judge(state, 'black', 1000 + 4 * logic.BLACK_MS, true), 'wait');
  assert.equal(logic.judge(state, 'black', 1000 + 8 * logic.BLACK_MS, true), 'wait');
  // A dark opening that lights up later is shown then.
  assert.equal(logic.judge(state, 'picture', 60000, true), 'show');
});

test('without bitmaps it gives up after one way; a failed draw counts as no picture', () => {
  const state = logic.newPicture();
  assert.equal(logic.judge(state, 'failed', 0 + 1, false), 'wait');
  assert.equal(logic.judge(state, 'failed', 1 + logic.BLACK_MS, false), 'giveup');
  assert.deepEqual(state.tried, ['failed via video']);
});

test('a cross-origin video is shown unchecked', () => {
  const state = logic.newPicture();
  assert.equal(logic.judge(state, 'unreadable', 5, true), 'show');
  assert.equal(state.readable, false);
});

test('log lines are rate-limited and the dropped ones counted', () => {
  const gate = logic.makeLimiter(3, 1000);
  assert.deepEqual([gate(0), gate(1), gate(2)].map((g) => g.allow), [true, true, true]);
  assert.equal(gate(3).allow, false);
  assert.equal(gate(4).allow, false);
  const next = gate(1000);
  assert.equal(next.allow, true);
  assert.equal(next.dropped, 2);
  assert.equal(gate(1001).allow, false);
  // A long quiet spell refills to the burst and no further.
  assert.deepEqual([gate(60000), gate(60001), gate(60002), gate(60003)].map((g) => g.allow), [true, true, true, false]);
});

test('the box is left alone within a pixel', () => {
  const fix = logic.newFix();
  const at = { left: 10, top: 20, width: 640, height: 360 };
  assert.equal(logic.boxFix(at, { left: 10.4, top: 19.8, width: 641, height: 360 }, fix), fix);
});

test('the box is corrected for a scaled and shifted ancestor, and settles', () => {
  // What the page does to the box we set: scales it by 0.5 about the origin and shifts it by 100, 40.
  const target = { left: 300, top: 200, width: 640, height: 360 };
  let fix = logic.newFix();
  const measure = (f) => ({ left: 100 + 0.5 * (target.left + f.dx), top: 40 + 0.5 * (target.top + f.dy),
                            width: 0.5 * target.width / f.sx, height: 0.5 * target.height / f.sy });
  for (let i = 0; i < 4; i++) fix = logic.boxFix(target, measure(fix), fix);
  const got = measure(fix);
  assert.ok(Math.abs(got.left - target.left) <= 1 && Math.abs(got.top - target.top) <= 1);
  assert.ok(Math.abs(got.width - target.width) <= 1 && Math.abs(got.height - target.height) <= 1);
  assert.equal(fix.off, false);
  assert.equal(fix.tries, 0);
});

test('a box that never settles is left as laid out', () => {
  const target = { left: 0, top: 0, width: 100, height: 100 };
  let fix = logic.newFix(), n = 0;
  for (let i = 0; i < 8; i++) fix = logic.boxFix(target, { left: 50 + 13 * (n++ % 3), top: 0, width: 100, height: 100 }, fix);
  assert.equal(fix.off, true);
  assert.deepEqual([fix.dx, fix.dy, fix.sx, fix.sy], [0, 0, 1, 1]);
});

test('a frame\'s rectangle as the page above sees it', () => {
  const outer = { left: 100, top: 50, width: 644, height: 364 };
  assert.deepEqual(logic.frameRect({ l: 0, t: 0, w: 640, h: 360 }, outer, 2, 2, 640, 360), { l: 102, t: 52, w: 640, h: 360, share: 1 });
  // A frame shown at half size.
  assert.deepEqual(logic.frameRect({ l: 100, t: 100, w: 200, h: 100 }, { left: 0, top: 0, width: 320, height: 180 }, 0, 0, 640, 360),
                   { l: 50, t: 50, w: 100, h: 50, share: 1 });
  // A video half scrolled out of its frame: cut to the frame's box, and half of it counted in view.
  assert.deepEqual(logic.frameRect({ l: 0, t: -180, w: 640, h: 360 }, outer, 2, 2, 640, 360), { l: 102, t: 52, w: 640, h: 180, share: 0.5 });
  // A frame cannot point outside itself: a rectangle that misses its box has no size.
  const outside = logic.frameRect({ l: 5000, t: 5000, w: 300, h: 300 }, outer, 2, 2, 640, 360);
  assert.deepEqual([outside.w, outside.h, outside.share], [0, 0, 0]);
  const wide = logic.frameRect({ l: -10000, t: -10000, w: 30000, h: 30000 }, outer, 2, 2, 640, 360);
  assert.deepEqual([wide.l, wide.t, wide.w, wide.h], [102, 52, 640, 360]);
  assert.ok(wide.share < 0.001);
});

test('a rectangle as fractions of the window, cut to it', () => {
  assert.deepEqual(logic.unitRect({ l: 0, t: 0, w: 640, h: 400 }, 1280, 800), { rect: [0, 0, 0.5, 0.5], share: 1 });
  const half = logic.unitRect({ l: -320, t: 0, w: 640, h: 400 }, 1280, 800);
  assert.deepEqual(half.rect, [0, 0, 0.25, 0.5]);
  assert.equal(half.share, 0.5);
  assert.deepEqual(logic.unitRect({ l: 2000, t: 0, w: 640, h: 400 }, 1280, 800), { rect: null, share: 0 });
  assert.deepEqual(logic.unitRect({ l: 0, t: 0, w: 0, h: 0 }, 1280, 800), { rect: null, share: 0 });
  // What the frames below already found out of view is carried up; nonsense is not.
  assert.equal(logic.unitRect({ l: -320, t: 0, w: 640, h: 400, share: 0.5 }, 1280, 800).share, 0.25);
  assert.equal(logic.unitRect({ l: 0, t: 0, w: 640, h: 400, share: 1e300 }, 1280, 800).share, 1);
  assert.equal(logic.unitRect({ l: 0, t: 0, w: 640, h: 400, share: NaN }, 1280, 800).share, 1);
});

test('a report from a frame is reduced to numbers', () => {
  assert.deepEqual(logic.cleanReport({ picture: 'yes', path: 'elsewhere', mean: 'x', l: '12', t: NaN, w: -5, h: Infinity }),
                   { picture: false, path: 'canvas', mean: 0, covered: false, share: 1, l: 12, t: 0, w: 0, h: 0 });
  assert.deepEqual(logic.cleanReport({ picture: true, path: 'image', mean: 400, l: 1, t: 2, w: 3, h: 4 }),
                   { picture: true, path: 'image', mean: 255, covered: false, share: 1, l: 1, t: 2, w: 3, h: 4 });
  assert.equal(logic.cleanReport(null).picture, false);
  assert.equal(logic.cleanReport({ share: 1e300 }).share, 1);
  assert.equal(logic.cleanReport({ share: -4 }).share, 0);
  assert.equal(logic.cleanReport({ share: 'NaN' }).share, 0);
  assert.equal(logic.cleanReport({ covered: true }).covered, true);
  assert.equal(logic.cleanReport({ covered: 1 }).covered, false);
});

test('which copy gives way to a new video', () => {
  const idle = (area, lastDraw) => ({ gone: false, idle: true, area, lastDraw });
  // The main video paused first (drawn longest ago, large) and three small previews paused after it:
  // a preview goes, not the main video.
  assert.equal(logic.pickVictim([idle(230400, 100), idle(20000, 200), idle(18000, 300), idle(20000, 400)]), 2);
  // One out of view before one in view; the longest undrawn of equals.
  assert.equal(logic.pickVictim([idle(230400, 100), idle(0, 300), idle(0, 200)]), 2);
  // One that left the page before any still in it.
  assert.equal(logic.pickVictim([idle(0, 100), { gone: true, idle: false, area: 0, lastDraw: 900 }]), 1);
  // Never one that is playing.
  assert.equal(logic.pickVictim([{ gone: false, idle: false, area: 0, lastDraw: 1 }]), -1);
  assert.equal(logic.pickVictim([{ gone: false, idle: false, area: 0, lastDraw: 1 }, idle(500000, 9)]), 1);
  assert.equal(logic.pickVictim([]), -1);
});

test('which backgrounds hide what is under them', () => {
  assert.equal(logic.opaqueColor('rgb(0, 0, 0)'), true);
  assert.equal(logic.opaqueColor('rgba(0, 0, 0, 0)'), false);
  assert.equal(logic.opaqueColor('rgba(0, 0, 0, 0.5)'), false);
  assert.equal(logic.opaqueColor('rgba(10, 10, 10, 0.95)'), true);
  assert.equal(logic.opaqueColor('rgb(0 0 0 / 50%)'), false);
  assert.equal(logic.opaqueColor('transparent'), false);
});

test('the first-draw line says what happened in one line', () => {
  const base = { ok: true, error: '', canvasWidth: 1280, canvasHeight: 720, kind: 'stream', videoWidth: 1920, videoHeight: 1080,
                 ready: 4, max: 180, mean: 90, path: 'canvas', method: 'video', onTop: 'the video' };
  const yes = logic.firstDrawLine(Object.assign({ verdict: 'picture' }, base));
  assert.equal(yes, 'mirror first draw: ok, canvas 1280x720, source stream 1920x1080 ready 4, picture yes (brightest 180, mean 90), ' +
                    'path canvas, via video, on top: the video');
  assert.match(logic.firstDrawLine(Object.assign({ verdict: 'black' }, base)), /picture no \(black\)/);
  assert.match(logic.firstDrawLine(Object.assign({ verdict: 'empty' }, base)), /picture no \(empty\)/);
  assert.match(logic.firstDrawLine(Object.assign({ verdict: 'unreadable' }, base)), /picture unreadable/);
  assert.match(logic.firstDrawLine(Object.assign({}, base, { verdict: 'failed', ok: false, error: 'SecurityError: no' })), /^mirror first draw: failed \(SecurityError: no\)/);
  assert.ok(yes.length < 240 && !yes.includes('\n'));
});
