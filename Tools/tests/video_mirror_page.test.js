// The video mirror run whole against a small stand-in for a page: enough of a DOM for the script
// to attach to a video, draw, look at the copy and talk to the app. It proves the script's own
// flow (and that it runs at all); it says nothing about what WebKit puts in a canvas or in a
// snapshot on a phone. node --test Tools/tests/   (Tools/test_video_mirror.sh)
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const SOURCE = fs.readFileSync(path.join(__dirname, '..', '..', 'app', 'Afterglow', 'Browser', 'web', 'afterglow-video-mirror.js'), 'utf8');

function makeStyle() {
  const style = {
    setProperty(name, value) { style[name.replace(/-([a-z])/g, (_, c) => c.toUpperCase())] = value; },
  };
  Object.defineProperty(style, 'cssText', {
    enumerable: false,
    set(text) {
      String(text).split(';').forEach((part) => {
        const i = part.indexOf(':');
        if (i > 0) style.setProperty(part.slice(0, i).trim(), part.slice(i + 1).trim());
      });
    },
  });
  return style;
}

function makePage(options = {}) {
  const clock = { now: 1000000, timers: [], id: 0 };
  const posted = [];
  const listeners = { document: {}, window: {} };

  class Node {
    constructor(tag) {
      this.tagName = String(tag || '').toUpperCase();
      this.style = makeStyle();
      this.dataset = {};
      this.children = [];
      this.parentNode = null;
      this.attributes = {};
      this.handlers = {};
      this.rect = null;
      this.clientLeft = 0; this.clientTop = 0; this.scrollLeft = 0; this.scrollTop = 0;
      this.id = ''; this.className = '';
    }
    get isConnected() { return !!this.parentNode; }
    get offsetParent() { return null; }
    get nextSibling() { const s = this.parentNode ? this.parentNode.children : []; return s[s.indexOf(this) + 1] || null; }
    get previousSibling() { const s = this.parentNode ? this.parentNode.children : []; return s[s.indexOf(this) - 1] || null; }
    get parentElement() { return this.parentNode; }
    appendChild(child) { return this.insertBefore(child, null); }
    insertBefore(child, before) {
      if (child.parentNode) child.parentNode.removeChild(child);
      const at = before ? this.children.indexOf(before) : -1;
      if (at >= 0) this.children.splice(at, 0, child); else this.children.push(child);
      child.parentNode = this;
      return child;
    }
    removeChild(child) { this.children.splice(this.children.indexOf(child), 1); child.parentNode = null; return child; }
    setAttribute(name, value) { this.attributes[name] = String(value); }
    getAttribute(name) { return name in this.attributes ? this.attributes[name] : null; }
    hasAttribute(name) { return name in this.attributes; }
    removeAttribute(name) { delete this.attributes[name]; }
    addEventListener(name, fn) { (this.handlers[name] = this.handlers[name] || []).push(fn); }
    dispatchEvent() { return true; }
    contains(other) { for (let n = other; n; n = n.parentNode) if (n === this) return true; return false; }
    closest() { return null; }
    querySelectorAll() { return []; }
    querySelector() { return null; }
    getRootNode() { return document; }
    compareDocumentPosition(other) {
      const s = this.parentNode ? this.parentNode.children : [];
      return s.indexOf(other) > s.indexOf(this) ? 4 : 2;
    }
    // Where the page puts it: its own rect, or the box its style asks for, moved and scaled by
    // the page's transform if the test set one.
    getBoundingClientRect() {
      if (this.rect) return Object.assign({}, this.rect);
      const t = options.transform || { x: 0, y: 0, s: 1 };
      const px = (v) => parseFloat(v) || 0;
      return { left: t.x + t.s * px(this.style.left), top: t.y + t.s * px(this.style.top),
               width: t.s * px(this.style.width), height: t.s * px(this.style.height) };
    }
  }
  class Element extends Node {}
  class Document extends Node {}
  class HTMLCanvasElement extends Element {
    constructor() { super('canvas'); this.fill = [0, 0, 0, 0]; this.tainted = false; this.contextAttributes = null; this._w = 300; this._h = 150; }
    get width() { return this._w; } set width(v) { this._w = v; this.fill = [0, 0, 0, 0]; }
    get height() { return this._h; } set height(v) { this._h = v; this.fill = [0, 0, 0, 0]; }
    getContext(type, attributes) {
      const canvas = this;
      if (!canvas.contextAttributes) canvas.contextAttributes = attributes || {};
      return {
        clearRect() { canvas.fill = [0, 0, 0, 0]; },
        drawImage(source) {
          if (source.drawThrows) throw new Error(source.drawThrows);
          if (source.crossOriginTaint || source.tainted) canvas.tainted = true;
          canvas.fill = (source.frame || source.fill || [0, 0, 0, 0]).slice();
        },
        getImageData(x, y, w, h) {
          if (canvas.tainted) throw new Error('SecurityError: The operation is insecure.');
          const data = new Uint8ClampedArray(w * h * 4);
          for (let i = 0; i < w * h; i++) data.set(canvas.fill, i * 4);
          return { data };
        },
      };
    }
    toBlob(done) {
      if (this.tainted) throw new Error('SecurityError: The operation is insecure.');
      page.blobs++;
      done({ size: 1 });
    }
    toDataURL() { return 'data:image/jpeg;base64,AAAA'; }
  }
  class HTMLImageElement extends Element {
    constructor() { super('img'); this._src = ''; }
    get src() { return this._src; }
    set src(value) {
      this._src = value;
      const img = this;
      const refused = options.refuseImages && (options.refuseImages === 'all' || value.indexOf(options.refuseImages) === 0);
      sandbox.setTimeout(() => { if (refused) { if (img.onerror) img.onerror(); } else if (img.onload) img.onload(); }, 0);
    }
  }
  class HTMLMediaElement extends Element {
    play() { this.paused = false; return Promise.resolve(); }
  }
  class HTMLVideoElement extends HTMLMediaElement {
    constructor() {
      super('video');
      this.paused = true; this.ended = false; this.readyState = 4;
      this.videoWidth = 1920; this.videoHeight = 1080;
      this.currentSrc = 'blob:https://example.test/1'; this.src = '';
      this.frame = [120, 130, 140, 255];
      this.rect = { left: 100, top: 80, width: 640, height: 360 };
      this.callbacks = [];
    }
    requestVideoFrameCallback(fn) { this.callbacks.push(fn); return this.callbacks.length; }
    cancelVideoFrameCallback() {}
  }

  const document = new Document('#document');
  document.documentElement = new Element('html');
  document.body = new Element('body');
  document.documentElement.parentNode = document;
  document.body.parentNode = document.documentElement;
  document.title = 'A page';
  document.addEventListener = (name, fn) => { (listeners.document[name] = listeners.document[name] || []).push(fn); };
  document.createElement = (tag) => tag === 'canvas' ? new HTMLCanvasElement() : tag === 'img' ? new HTMLImageElement() : new Element(tag);
  document.elementFromPoint = () => options.cover || null;

  const sandbox = {
    document, Element, Document, HTMLCanvasElement, HTMLMediaElement, HTMLVideoElement,
    location: { host: 'example.test', href: 'https://example.test/watch' },
    navigator: {},
    XMLHttpRequest: class { open() {} },
    URL: Object.assign(function (u) { return { href: String(u) }; }, { createObjectURL: () => 'blob:https://example.test/' + (++clock.id), revokeObjectURL() {} }),
    Date: { now: () => clock.now },
    Promise, Map, Set, WeakMap, WeakSet, Math, Object, Array, String, Number, Error, isFinite, parseFloat, Uint8ClampedArray,
    console: { log() {} },
    innerWidth: 1280, innerHeight: 800, devicePixelRatio: 3, scrollX: 0, scrollY: 0,
    scrollTo() {},
    getComputedStyle: (el) => Object.assign({ position: 'static', visibility: 'visible', display: 'block', zIndex: 'auto', objectFit: 'contain',
                                               objectPosition: '50% 50%', borderRadius: '0px', backgroundColor: 'rgba(0, 0, 0, 0)',
                                               backgroundImage: 'none' }, el.computed || {}),
    addEventListener: (name, fn) => { (listeners.window[name] = listeners.window[name] || []).push(fn); },
    requestAnimationFrame: (fn) => sandbox.setTimeout(() => fn(clock.now), 16),
    setTimeout: (fn, ms) => { clock.timers.push({ id: ++clock.id, at: clock.now + (ms || 0), fn, every: 0 }); return clock.id; },
    setInterval: (fn, ms) => { clock.timers.push({ id: ++clock.id, at: clock.now + ms, fn, every: ms }); return clock.id; },
    clearTimeout: (id) => { clock.timers = clock.timers.filter((t) => t.id !== id); },
    webkit: { messageHandlers: { afterglow: { postMessage: (body) => posted.push(body) } } },
    createImageBitmap: options.noBitmap ? undefined : (video) => Promise.resolve({ fill: (video.bitmapFrame || video.frame).slice(), close() {} }),
  };
  if (options.path) sandbox.__afterglowVideoMirrorPath = options.path;
  sandbox.window = sandbox;
  sandbox.top = options.framed ? {} : sandbox;
  sandbox.parent = options.framed ? { postMessage: (m) => page.toParent.push(m) } : sandbox;
  vm.createContext(sandbox);

  const page = {
    sandbox, document, posted, blobs: 0, toParent: [],
    HTMLVideoElement,
    lines() { return posted.filter((p) => p.event === 'console').map((p) => p.text); },
    events(name) { return posted.filter((p) => p.event === name); },
    addVideo() {
      const player = new Element('div');
      document.body.appendChild(player);
      const video = new HTMLVideoElement();
      player.appendChild(video);
      return video;
    },
    fire(type, target) { (listeners.document[type] || []).forEach((fn) => fn({ type, target })); },
    message(data, source) { (listeners.window.message || []).forEach((fn) => fn({ data, source })); },
    // Runs the timers that fall due as the clock moves on, in order, and lets promises settle.
    async advance(ms) {
      const end = clock.now + ms;
      for (;;) {
        await new Promise((resolve) => setImmediate(resolve));
        const due = clock.timers.filter((t) => t.at <= end).sort((a, b) => a.at - b.at)[0];
        if (!due) break;
        clock.now = Math.max(clock.now, due.at);
        if (due.every) due.at += due.every; else clock.timers = clock.timers.filter((t) => t !== due);
        due.fn();
      }
      clock.now = end;
      await new Promise((resolve) => setImmediate(resolve));
    },
    holderOf(video) { return video.parentNode.children.find((c) => c.tagName === 'DIV' && 'afterglowVideoMirror' in c.dataset); },
  };
  vm.runInContext(SOURCE, sandbox, { filename: 'afterglow-video-mirror.js' });
  return page;
}

async function playing(page, video) {
  video.paused = false;
  page.fire('playing', video);
  await page.advance(50);
}

test('a clear video: a software canvas, shown once it has a picture, and the app told where', async () => {
  const page = makePage();
  const video = page.addVideo();
  await playing(page, video);
  const holder = page.holderOf(video);
  assert.ok(holder, 'the copy is in the page beside the video');
  const canvas = holder.children[0];
  assert.equal(canvas.contextAttributes.willReadFrequently, true);
  assert.equal(holder.style.display, 'block');
  assert.equal(holder.style.pointerEvents, 'none');
  assert.equal(holder.style.background, 'transparent');
  assert.deepEqual([canvas.width, canvas.height], [1280, 720]);
  assert.deepEqual([holder.style.left, holder.style.top, holder.style.width, holder.style.height], ['100px', '80px', '640px', '360px']);
  const first = page.lines().find((l) => l.includes('mirror first draw'));
  assert.match(first, /^\[Afterglow\] mirror first draw: ok, canvas 1280x720, source stream 1920x1080 ready 4, picture yes/);
  assert.ok(page.lines().some((l) => /mirror 1 picture: yes after/.test(l)));
  const told = page.events('videomirror');
  assert.equal(told.length, 1);
  assert.equal(told[0].picture, true);
  assert.equal(told[0].path, 'canvas');
  assert.deepEqual(Array.from(told[0].rect), [0.0781, 0.1, 0.5, 0.45]);
  assert.equal(page.events('videoprotected').length, 0);
});

test('a copy that comes out black is never laid over the video', async () => {
  const page = makePage();
  const video = page.addVideo();
  video.frame = [0, 0, 0, 255];
  await playing(page, video);
  const holder = page.holderOf(video);
  assert.equal(holder.style.display, 'none');
  await page.advance(5000);
  assert.equal(holder.style.display, 'none');
  assert.match(page.lines().find((l) => l.includes('mirror first draw')), /picture no \(black\)/);
  assert.ok(page.lines().some((l) => /black via video for 1.5 s: trying via bitmap/.test(l)));
  assert.ok(page.lines().some((l) => /mirror 1 picture: none \(black via video, black via bitmap\): left hidden/.test(l)));
  const told = page.events('videomirror');
  assert.equal(told.length, 1);
  assert.equal(told[0].picture, false);
  // A dark opening that lights up is shown when it does.
  video.frame = [90, 90, 90, 255];
  await page.advance(1500);
  assert.equal(holder.style.display, 'block');
});

test('the second way of copying is used when only it gives a picture', async () => {
  const page = makePage();
  const video = page.addVideo();
  video.frame = [0, 0, 0, 0];
  video.bitmapFrame = [200, 180, 160, 255];
  await playing(page, video);
  await page.advance(2500);
  assert.equal(page.holderOf(video).style.display, 'block');
  assert.match(page.lines().find((l) => l.includes('mirror first draw')), /picture no \(empty\)/);
  assert.ok(page.lines().some((l) => /picture: yes after .* via bitmap/.test(l)));
});

test('a draw that throws is logged and nothing is shown', async () => {
  const page = makePage({ noBitmap: true });
  const video = page.addVideo();
  video.drawThrows = 'InvalidStateError';
  await playing(page, video);
  await page.advance(3000);
  assert.equal(page.holderOf(video).style.display, 'none');
  assert.match(page.lines().find((l) => l.includes('mirror first draw')), /first draw: failed \(Error: InvalidStateError\)/);
  assert.ok(page.lines().some((l) => /picture: none \(failed via video\)/.test(l)));
});

test('a cross-origin video is shown unchecked and never sent down the image path', async () => {
  const page = makePage();
  const video = page.addVideo();
  video.currentSrc = 'https://cdn.example.test/a.mp4';
  video.crossOriginTaint = true;
  await playing(page, video);
  const holder = page.holderOf(video);
  assert.equal(holder.style.display, 'block');
  assert.match(page.lines().find((l) => l.includes('mirror first draw')), /source file .* picture unreadable/);
  page.sandbox.__afterglowMirrorPath('image');
  await page.advance(1000);
  assert.equal(page.blobs, 0);
  assert.equal(holder.children[0].style.display, 'block');
});

test('the image path: frames as images, the canvas hidden, and the app told again', async () => {
  const page = makePage();
  const video = page.addVideo();
  await playing(page, video);
  const holder = page.holderOf(video);
  page.sandbox.__afterglowMirrorPath('image');
  await page.advance(1500);
  assert.ok(page.blobs > 0);
  const [canvas, a, b] = holder.children;
  assert.equal(canvas.style.display, 'none');
  assert.deepEqual([a.style.display, b.style.display].sort(), ['block', 'none']);
  assert.ok(canvas.width <= 640);
  assert.ok(page.lines().some((l) => /mirror path: image/.test(l)));
  assert.ok(page.lines().some((l) => /image path: first image shown, 640x360 blob/.test(l)));
  const told = page.events('videomirror');
  assert.equal(told[told.length - 1].path, 'image');
  assert.equal(holder.style.display, 'block');
});

test('a page that refuses blob images gets data images; one that refuses both keeps the canvas', async () => {
  const blobless = makePage({ refuseImages: 'blob:' });
  let video = blobless.addVideo();
  await playing(blobless, video);
  blobless.sandbox.__afterglowMirrorPath('image');
  await blobless.advance(1500);
  assert.ok(blobless.lines().some((l) => /first image shown, 640x360 data/.test(l)));
  assert.equal(blobless.holderOf(video).children[0].style.display, 'none');

  const strict = makePage({ refuseImages: 'all' });
  video = strict.addVideo();
  await playing(strict, video);
  strict.sandbox.__afterglowMirrorPath('image');
  await strict.advance(1500);
  assert.ok(strict.lines().some((l) => /image path failed .*back to the canvas/.test(l)));
  const holder = strict.holderOf(video);
  assert.equal(holder.children[0].style.display, 'block');
  assert.equal(holder.style.display, 'block');
});

test('the app can say "image" before the page loads', async () => {
  const page = makePage({ path: 'image' });
  const video = page.addVideo();
  await playing(page, video);
  await page.advance(500);
  assert.ok(page.blobs > 0);
  assert.match(page.lines().find((l) => l.includes('mirror first draw')), /canvas 640x360.*path image/);
});

test('a protected video is not copied and the app is told once', async () => {
  const page = makePage();
  const video = page.addVideo();
  page.fire('encrypted', video);
  assert.equal(page.events('videoprotected').length, 0, 'nothing said before it plays');
  await playing(page, video);
  await page.advance(3000);
  assert.equal(page.holderOf(video), undefined);
  assert.equal(page.events('videoprotected').length, 1);
  assert.equal(page.events('videomirror').length, 0);
  assert.ok(page.lines().some((l) => /video is protected \(the page was asked for its key\)/.test(l)));
});

test('keys attached and a black copy is protected; keys attached and a picture is copied', async () => {
  const dark = makePage();
  let video = dark.addVideo();
  video.mediaKeys = {};
  video.frame = [0, 0, 0, 255];
  await playing(dark, video);
  await dark.advance(5000);
  assert.equal(dark.events('videoprotected').length, 1);
  assert.equal(dark.holderOf(video), undefined);

  const clear = makePage();
  video = clear.addVideo();
  video.mediaKeys = {};
  await playing(clear, video);
  assert.equal(clear.holderOf(video).style.display, 'block');
  assert.equal(clear.events('videoprotected').length, 0);
});

test('a source change hides the copy and keeps it', async () => {
  const page = makePage();
  const video = page.addVideo();
  await playing(page, video);
  const holder = page.holderOf(video);
  video.readyState = 0;
  page.fire('emptied', video);
  assert.equal(holder.style.display, 'none');
  assert.equal(page.holderOf(video), holder, 'still in the page');
  video.readyState = 4;
  page.fire('loadeddata', video);
  await page.advance(100);
  assert.equal(holder.style.display, 'block');
  assert.equal(page.lines().filter((l) => l.includes('mirror first draw')).length, 2);
});

test('it draws without frame callbacks ever arriving, and says how it is going', async () => {
  const page = makePage();
  const video = page.addVideo();
  await playing(page, video);
  await page.advance(16000);
  const health = page.lines().find((l) => /mirror 1: .* copies\/s/.test(l));
  assert.ok(health, 'a health line every fifteen seconds');
  const rate = parseFloat(/: ([0-9.]+) copies\/s/.exec(health)[1]);
  assert.ok(rate >= 8, 'the timer alone keeps it drawing: ' + health);
  assert.match(health, /frame callbacks 0\.0\/s/);
});

test('a video that never has a frame is said to be waiting', async () => {
  const page = makePage();
  const video = page.addVideo();
  video.readyState = 1;
  video.videoWidth = 0;
  await playing(page, video);
  await page.advance(4500);
  assert.ok(page.lines().some((l) => /mirror first draw: .*picture no frame to copy yet/.test(l)));
  assert.equal(page.holderOf(video).style.display, 'none');
});

test('the box follows an ancestor that scales and shifts it', async () => {
  const page = makePage({ transform: { x: 40, y: 10, s: 0.5 } });
  const video = page.addVideo();
  await playing(page, video);
  await page.advance(4000);
  const got = page.holderOf(video).getBoundingClientRect();
  assert.ok(Math.abs(got.left - 100) <= 1 && Math.abs(got.top - 80) <= 1, JSON.stringify(got));
  assert.ok(Math.abs(got.width - 640) <= 1 && Math.abs(got.height - 360) <= 1, JSON.stringify(got));
  assert.ok(page.lines().some((l) => /mirror box corrected/.test(l)));
});

test('Picture in Picture is refused', async () => {
  const page = makePage();
  const video = page.addVideo();
  await assert.rejects(video.requestPictureInPicture());
  assert.equal(video.webkitSupportsPresentationMode('picture-in-picture'), false);
  assert.equal(video.webkitSupportsPresentationMode('inline'), true);
  video.webkitSetPresentationMode('picture-in-picture');
  assert.equal(video.webkitPresentationMode, 'inline');
  assert.equal(page.document.pictureInPictureEnabled, false);
  assert.equal(page.lines().filter((l) => /Picture in Picture: refused/.test(l)).length, 1);
  await playing(page, video);
  assert.equal(video.disablePictureInPicture, undefined, 'only set where the engine has the property');
});

test('a video played through play() is kept inline, in any frame', async () => {
  const page = makePage({ framed: true });
  const video = page.addVideo();
  await video.play();
  await page.advance(50);
  assert.equal(video.hasAttribute('playsinline'), true);
  assert.ok(page.holderOf(video));
  // In a frame the lines say which, and the picture's place goes up to the page above.
  assert.ok(page.lines().every((l) => l.startsWith('[Afterglow] [frame example.test] ')));
  assert.equal(page.events('videomirror').length, 0);
  assert.equal(page.toParent.length, 1);
  assert.equal(page.toParent[0].__afterglowMirror.picture, true);
});

test('a frame\'s report is placed in the page above and passed to the app', async () => {
  const page = makePage();
  const frame = page.document.createElement('iframe');
  frame.rect = { left: 200, top: 100, width: 640, height: 360 };
  frame.clientWidth = 640; frame.clientHeight = 360;
  frame.contentWindow = { postMessage() {} };
  page.document.querySelectorAll = (selector) => selector.includes('iframe') ? [frame] : [];
  page.message({ __afterglowMirror: { picture: true, path: 'canvas', mean: 80, l: 0, t: 0, w: 640, h: 360 } }, frame.contentWindow);
  const told = page.events('videomirror');
  assert.equal(told.length, 1);
  assert.deepEqual(Array.from(told[0].rect), [0.1563, 0.125, 0.5, 0.45]);
  // From a window that is no frame of this page: ignored.
  page.message({ __afterglowMirror: { picture: true, l: 0, t: 0, w: 10, h: 10 } }, {});
  assert.equal(page.events('videomirror').length, 1);
});

test('no more than four videos are copied at once', async () => {
  const page = makePage();
  const videos = [];
  for (let i = 0; i < 6; i++) { const v = page.addVideo(); videos.push(v); await playing(page, v); }
  assert.equal(videos.filter((v) => page.holderOf(v)).length, 4);
});
