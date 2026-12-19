// Video mirror and full screen, injected at document start into every frame.
// First written in doctoravi8r's fork of Afterglow (see THIRD_PARTY_NOTICES.md); reworked here.
//
// The browser window in the scene is a picture of the page taken with WKWebView.takeSnapshot
// (WebTab.swift). WebKit leaves hardware-decoded video out of those pictures, so a playing
// video showed as a black box with its sound playing (2026-12-01). Each playing video is copied
// into a canvas laid over it. The canvas takes no input: taps and the page's controls still
// reach the page.
//
// None of this could be checked on a phone when it was written (2026-12-18), so it does not
// trust itself:
//   - The canvas is a software one (willReadFrequently). A GPU canvas is its own layer, as WebGL
//     is, and the pictures may leave those out; a software canvas is painted with the page.
//   - The copy stays hidden until a look at its pixels finds a picture. A copy that came out
//     black or empty is never laid over the video, and a second way of copying is tried.
//   - The app looks at its own picture of the page where the video is. If that is black while
//     the page has a picture, the page switches to the image path: frames as JPEG images in an
//     <img>, which is ordinary page content.
//   - A protected (DRM) video is not copied; the app is told and shows a notice.
//   - Every step is logged, from every frame: docs/VIDEO-CHECK.md lists the lines.
//
// Full screen is off in the web view (Browser keeps video inline), so a player's full-screen
// button did nothing. Here it is answered instead: a video with an http(s) source goes to the
// app's own player (Browser "videofullscreen"), which also shows SBS, 360 and 180; a stream the
// page builds itself (a blob: source) fills the browser window, and a player in
// a frame asks the frames above it to fill the window with that frame. Picture in Picture would
// take the video out of the page: it is off in the web view and refused here.
//
// Lines go straight to the app's log through the message handler, so a player in an iframe
// (where the helper script and its console forwarding do not run) is logged too.
// The pure logic at the top is tested on the Mac: node --test Tools/tests/

(function () {
  'use strict';

  // ---- Pure logic: no page, no DOM (Tools/tests/video_mirror_logic.test.js) -------------------

  var logic = (function () {
    var PICTURE_LUMA = 20;   // the brightest sampled pixel of a frame that counts as a picture
    var BLACK_MS = 1500;     // how long one way of copying may give black before the next is tried

    function sourceKind(src, isProtected) {
      src = src || '';
      if (isProtected) return 'protected';
      if (/^blob:/i.test(src)) return 'stream';
      if (/^https?:/i.test(src)) return /\.m3u8(\?|$)/i.test(src) ? 'hls' : 'file';
      return src ? 'other' : 'none';
    }

    // The copy's pixel size: no larger than the video, the cap, or what the box can show. The box
    // is rounded up to 64 px steps so a box that changes by a pixel doesn't clear the canvas.
    function mirrorSize(videoWidth, videoHeight, boxWidth, pixelRatio, maxWidth) {
      if (!(videoWidth > 0) || !(videoHeight > 0)) return { width: 0, height: 0 };
      var want = boxWidth > 0 ? Math.ceil(boxWidth * Math.max(1, pixelRatio || 1) / 64) * 64 : videoWidth;
      var width = Math.max(2, Math.min(videoWidth, maxWidth, want));
      return { width: width, height: Math.max(2, Math.round(width * videoHeight / videoWidth)) };
    }

    // RGBA bytes of a sampled frame: 'empty' when nothing was drawn (all transparent), 'black'
    // when what was drawn has no light in it, else 'picture'.
    function sampleVerdict(data) {
      var count = data ? data.length >> 2 : 0, max = 0, sum = 0, alpha = 0;
      for (var i = 0; i < count; i++) {
        var o = i * 4, luma = (data[o] * 2 + data[o + 1] * 5 + data[o + 2]) >> 3;
        if (luma > max) max = luma;
        sum += luma;
        if (data[o + 3] > alpha) alpha = data[o + 3];
      }
      if (!count || alpha === 0) return { verdict: 'empty', max: 0, mean: 0 };
      return { verdict: max >= PICTURE_LUMA ? 'picture' : 'black', max: max, mean: Math.round(sum / count) };
    }

    function newPicture() { return { seen: false, readable: true, method: 'video', since: 0, gaveUp: false, tried: [] }; }

    // What to do after a look at a drawn frame. verdict: picture, black, empty, failed (the draw
    // threw) or unreadable (a cross-origin video: the pixels can't be read, or encoded).
    // Returns show, wait, switch (try the other way of copying) or giveup (said once).
    function judge(state, verdict, now, canBitmap) {
      if (verdict === 'picture' || verdict === 'unreadable') {
        state.seen = true;
        state.readable = verdict === 'picture';
        state.since = 0;
        return 'show';
      }
      if (state.seen) return 'show';   // it has shown a picture: black now is a dark scene
      if (!state.since) state.since = now;
      if (now - state.since < BLACK_MS) return 'wait';
      state.tried.push(verdict + ' via ' + state.method);
      state.since = now;
      if (state.gaveUp) { state.tried = []; return 'wait'; }
      if (state.method === 'video' && canBitmap) { state.method = 'bitmap'; return 'switch'; }
      state.method = 'video';
      state.gaveUp = true;
      return 'giveup';
    }

    // At most `burst` lines at once, one more every refillMs; says how many were dropped.
    function makeLimiter(burst, refillMs) {
      var tokens = burst, last = null, dropped = 0;
      return function (now) {
        if (last === null) last = now;
        var gained = Math.floor((now - last) / refillMs);
        if (gained > 0) { tokens = Math.min(burst, tokens + gained); last += gained * refillMs; }
        if (tokens <= 0) { dropped++; return { allow: false, dropped: dropped }; }
        tokens--;
        var was = dropped;
        dropped = 0;
        return { allow: true, dropped: was };
      };
    }

    function newFix() { return { dx: 0, dy: 0, sx: 1, sy: 1, tries: 0, off: false }; }

    // The copy is laid out from its containing block, and an ancestor's transform moves or scales
    // it away from the video. Given where it should be and where it was measured, the correction
    // to add (dx, dy, in the copy's own pixels) and the scale to divide its size by. Returns the
    // same object when it is within a pixel; gives up (off) after four tries that don't settle.
    function boxFix(target, measured, fix) {
      if (fix.off || !(measured.width > 0) || !(measured.height > 0) || !(target.width > 0) || !(target.height > 0)) return fix;
      var ex = target.left - measured.left, ey = target.top - measured.top;
      var rw = measured.width / target.width, rh = measured.height / target.height;
      if (Math.abs(ex) <= 1 && Math.abs(ey) <= 1 && Math.abs(rw - 1) <= 0.01 && Math.abs(rh - 1) <= 0.01) {
        fix.tries = 0;
        return fix;
      }
      var sx = fix.sx * rw, sy = fix.sy * rh;
      if (fix.tries >= 4 || !(sx > 0.05 && sx < 20 && sy > 0.05 && sy < 20)) return { dx: 0, dy: 0, sx: 1, sy: 1, tries: fix.tries, off: true };
      return { dx: fix.dx + ex / sx, dy: fix.dy + ey / sy, sx: sx, sy: sy, tries: fix.tries + 1, off: false };
    }

    // A rectangle in a frame's viewport, as its parent sees it through the <iframe> element: cut
    // to the frame's own box (a frame cannot point outside itself), with the share of it that was
    // inside the box. Nothing of it in the box gives a rectangle of no size.
    function frameRect(inner, outer, clientLeft, clientTop, clientWidth, clientHeight) {
      var sx = clientWidth > 0 ? (outer.width - 2 * clientLeft) / clientWidth : 1;
      var sy = clientHeight > 0 ? (outer.height - 2 * clientTop) / clientHeight : 1;
      if (!(sx > 0)) sx = 1;
      if (!(sy > 0)) sy = 1;
      var l = inner.l, t = inner.t, w = inner.w, h = inner.h, share = 1;
      if (clientWidth > 0 && clientHeight > 0) {
        var x0 = Math.max(0, l), y0 = Math.max(0, t), x1 = Math.min(clientWidth, l + w), y1 = Math.min(clientHeight, t + h);
        if (!(x1 > x0) || !(y1 > y0) || !(w > 0) || !(h > 0)) return { l: outer.left + clientLeft, t: outer.top + clientTop, w: 0, h: 0, share: 0 };
        share = (x1 - x0) * (y1 - y0) / (w * h);
        l = x0; t = y0; w = x1 - x0; h = y1 - y0;
      }
      return { l: outer.left + clientLeft + l * sx, t: outer.top + clientTop + t * sy, w: w * sx, h: h * sy, share: share };
    }

    // A viewport rectangle as fractions of the viewport, cut to it, and how much of it is in view.
    function unitRect(r, viewWidth, viewHeight) {
      if (!(viewWidth > 0) || !(viewHeight > 0) || !(r.w > 0) || !(r.h > 0)) return { rect: null, share: 0 };
      var x0 = Math.max(0, r.l), y0 = Math.max(0, r.t), x1 = Math.min(viewWidth, r.l + r.w), y1 = Math.min(viewHeight, r.t + r.h);
      if (x1 <= x0 || y1 <= y0) return { rect: null, share: 0 };
      function f(v) { return Math.round(v * 10000) / 10000; }
      // r.share: how much of the video was already in view in the frames below (1 when not said).
      var below = typeof r.share === 'number' && r.share >= 0 && r.share <= 1 ? r.share : 1;
      return { rect: [f(x0 / viewWidth), f(y0 / viewHeight), f((x1 - x0) / viewWidth), f((y1 - y0) / viewHeight)],
               share: f(below * (x1 - x0) * (y1 - y0) / (r.w * r.h)) };
    }

    function finite(v) { v = Number(v); return isFinite(v) ? v : 0; }

    // A report from a frame below, which any page script could have written: numbers only.
    function cleanReport(m) {
      m = m || {};
      return { picture: m.picture === true, path: m.path === 'image' ? 'image' : 'canvas',
               mean: Math.max(0, Math.min(255, Math.round(finite(m.mean)))), covered: m.covered === true,
               share: m.share === undefined ? 1 : Math.max(0, Math.min(1, finite(m.share))),
               l: finite(m.l), t: finite(m.t), w: Math.max(0, finite(m.w)), h: Math.max(0, finite(m.h)) };
    }

    // Which copy gives way to a new video when all are in use. Each entry: gone (out of the
    // document), idle (paused or ended), area (what is in view, in px), lastDraw. A copy of a
    // video that is gone goes first; then, of the idle ones, the smallest in view (a preview,
    // not the main video paused on its last frame), the longest undrawn of equals. Never one
    // that is playing: -1 then.
    function pickVictim(list) {
      var best = -1;
      for (var i = 0; i < list.length; i++) {
        var c = list[i];
        if (!c || (!c.gone && !c.idle)) continue;
        if (best < 0) { best = i; continue; }
        var b = list[best];
        if (c.gone !== b.gone) { if (c.gone) best = i; continue; }
        if (c.gone) continue;
        if (c.area !== b.area) { if (c.area < b.area) best = i; continue; }
        if (c.lastDraw < b.lastDraw) best = i;
      }
      return best;
    }

    // True for a computed background colour that hides what is under it.
    function opaqueColor(text) {
      var m = /^rgba?\(([^)]*)\)$/.exec(String(text || '').trim());
      if (!m) return false;
      var parts = m[1].split(/[\s,\/]+/).filter(function (p) { return p !== ''; });
      if (parts.length < 4) return parts.length === 3;
      var a = parts[3].slice(-1) === '%' ? parseFloat(parts[3]) / 100 : parseFloat(parts[3]);
      return a >= 0.9;
    }

    // The one line that says what the first copy of a video came to.
    function firstDrawLine(d) {
      var picture = d.verdict === 'picture' ? 'yes (brightest ' + d.max + ', mean ' + d.mean + ')'
        : d.verdict === 'unreadable' ? 'unreadable (cross-origin video: shown unchecked)'
        : d.verdict === 'waiting' ? 'no frame to copy yet'
        : 'no (' + d.verdict + ')';
      return 'mirror first draw: ' + (d.ok ? 'ok' : 'failed' + (d.error ? ' (' + String(d.error).slice(0, 60) + ')' : '')) +
        ', canvas ' + d.canvasWidth + 'x' + d.canvasHeight + ', source ' + d.kind + ' ' + d.videoWidth + 'x' + d.videoHeight +
        ' ready ' + d.ready + ', picture ' + picture + ', path ' + d.path + ', via ' + d.method + ', on top: ' + d.onTop;
    }

    return { PICTURE_LUMA: PICTURE_LUMA, BLACK_MS: BLACK_MS, sourceKind: sourceKind, mirrorSize: mirrorSize,
             sampleVerdict: sampleVerdict, newPicture: newPicture, judge: judge, makeLimiter: makeLimiter,
             newFix: newFix, boxFix: boxFix, frameRect: frameRect, unitRect: unitRect, cleanReport: cleanReport, pickVictim: pickVictim,
             opaqueColor: opaqueColor, firstDrawLine: firstDrawLine };
  })();

  if (typeof window === 'undefined' || typeof document === 'undefined') {
    if (typeof module === 'object' && module && module.exports) module.exports = logic;
    return;
  }
  if (window.__afterglowVideoMirror) return;
  window.__afterglowVideoMirror = true;

  var MAX_WIDTH = 1280;           // the window's picture is 1280 across: a larger copy is wasted
  var IMAGE_WIDTH = 640;          // the image path encodes a JPEG a frame: smaller
  var MAX_MIRRORS = 4;            // a feed of previews does not get a copy each
  var MIN_DRAW_MS = 45;           // the window is pictured 12 times a second: 20 copies a second is plenty
  var lastVideo = null;           // the video played last, in the document or not
  var inSession = false;          // an immersive session has the screen: nothing to copy
  var mirrors = new Map();        // video -> mirror
  var encrypted = new WeakSet();  // videos the page was asked a key for
  var mirrorCount = 0;
  var framed = false;
  try { framed = window !== window.top; } catch (e) { framed = true; }
  // The path the copies take: the canvas, or images when the app found the canvas missing from
  // its pictures (it remembers that, and says so here before the page loads).
  var mirrorPath = window.__afterglowVideoMirrorPath === 'image' ? 'image' : 'canvas';

  function post(body) {
    try { window.webkit.messageHandlers.afterglow.postMessage(body); } catch (e) { /* no app */ }
  }
  var limiter = logic.makeLimiter(14, 1500);
  function say(text) {
    var gate = limiter(Date.now());
    if (!gate.allow) return;
    var line = '[Afterglow] ' + (framed ? '[frame ' + location.host + '] ' : '') + text +
               (gate.dropped ? ' (+' + gate.dropped + ' lines dropped)' : '');
    post({ event: 'console', level: 'log', text: line.slice(0, 300) });
  }

  // A stream the page builds itself (hls.js and the like, a blob: source) still comes from an HLS
  // playlist: note the last one the page fetched, which the app's player can play directly.
  var manifest = null;
  function noteUrl(u) {
    try {
      var text = String(u && u.url ? u.url : u);
      if (/\.m3u8(\?|#|$)/i.test(text)) {
        var abs = new URL(text, location.href).href;
        if (abs !== manifest) { manifest = abs; say('HLS playlist seen: ' + abs.split('?')[0].slice(0, 120)); }
      }
    } catch (e) { /* not a URL */ }
  }
  (function () {
    var open = XMLHttpRequest.prototype.open;
    XMLHttpRequest.prototype.open = function (method, url) { noteUrl(url); return open.apply(this, arguments); };
    if (window.fetch) {
      var nativeFetch = window.fetch;
      window.fetch = function (input) { noteUrl(input); return nativeFetch.apply(this, arguments); };
    }
  })();

  // What the app's player can be given for this video, if anything.
  function playableUrl(video) {
    var kind = sourceKind(video);
    if (kind === 'file' || kind === 'hls') return video.currentSrc || video.src;
    if (kind === 'stream' && manifest) return manifest;
    return null;
  }

  // VR sites' videos are mostly 180-degree side by side: say so to the player's format guess.
  function formatHint() {
    var text = (document.title + ' ' + location.host).toLowerCase();
    return /(^|[^a-z])vr|vr($|[^a-z])|180|360|sbs|3d/.test(text) ? 'vr' : '';
  }

  function hasKeys(video) { return !!(video.mediaKeys || video.webkitKeys); }
  function sourceKind(video) {
    return logic.sourceKind(video.currentSrc || video.src || '', encrypted.has(video) || hasKeys(video));
  }

  // ---- Finding videos, in the document and in shadow roots ------------------------------------
  //
  // Media events don't bubble and don't leave shadow trees. They are heard in the capture phase
  // on the document and on every shadow root made after this script arrived (attachShadow is
  // hooked, so closed roots too), play() is hooked, and once a second the document and the known
  // roots are asked for their videos. Walking every element for shadow roots twice a second, as
  // this did, cost a large page real time.

  // The roots are held weakly where the engine can: a feed of web components whose cards are
  // removed must not keep every removed card (and its pictures) alive through this list. A root
  // taken out of the page and put back is still known while the page itself keeps it.
  var shadowRoots = [];             // WeakRef of each root, or the root itself on an old engine
  var knownRoots = new WeakSet();
  var weakly = typeof WeakRef === 'function';
  function rootAt(i) { return weakly ? shadowRoots[i].deref() : shadowRoots[i]; }

  function eachVideo(root, fn) {
    if (!root) return;
    var videos = root.querySelectorAll ? root.querySelectorAll('video') : [];
    for (var i = 0; i < videos.length; i++) fn(videos[i]);
    for (var j = 0; j < shadowRoots.length; j++) {
      var shadow = rootAt(j);
      if (!shadow || shadow === root || !shadow.host || !shadow.host.isConnected) continue;
      if (root !== document && !within(root, shadow.host)) continue;
      var inner = shadow.querySelectorAll('video');
      for (var k = 0; k < inner.length; k++) fn(inner[k]);
    }
  }

  // True when node is inside root, through shadow boundaries.
  function within(root, node) {
    for (var n = node, hops = 0; n && hops < 200; hops++) {
      if (n === root) return true;
      n = n.parentNode || n.host;
    }
    return false;
  }

  function watchRoot(root) {
    if (!root || knownRoots.has(root)) return;
    knownRoots.add(root);
    shadowRoots.push(weakly ? new WeakRef(root) : root);
    listen(root);
  }

  (function () {
    var nativeAttach = Element.prototype.attachShadow;
    if (!nativeAttach) return;
    Element.prototype.attachShadow = function () {
      var root = nativeAttach.apply(this, arguments);
      try { watchRoot(root); } catch (e) { /* not ours to break */ }
      return root;
    };
  })();

  // Shadow roots the parser made itself (declarative ones) never pass through attachShadow: one
  // walk when the page has loaded finds the open ones.
  function findParsedRoots() {
    try {
      var all = document.querySelectorAll('*');
      for (var i = 0; i < all.length; i++) if (all[i].shadowRoot) watchRoot(all[i].shadowRoot);
    } catch (e) { /* no document */ }
  }
  window.addEventListener('load', findParsedRoots);

  // ---- The mirror -----------------------------------------------------------------------------

  function containingOrigin(el) {
    var op = el.offsetParent;
    if (!op || op === document.body || op === document.documentElement) {
      var bodyStyle = op ? getComputedStyle(op).position : 'static';
      if (!op || bodyStyle === 'static') return { left: -window.scrollX, top: -window.scrollY };
    }
    var r = op.getBoundingClientRect();
    return { left: r.left + op.clientLeft - op.scrollLeft, top: r.top + op.clientTop - op.scrollTop };
  }

  // Lays the copy (and the bar) over its video or WebGL canvas. The copy is the target's next
  // sibling, so it paints exactly where the target would: whatever the page lays over its video
  // (controls, captions, a dialog) is still over the copy and still takes the taps. Lifting the
  // copy to the top of the page instead would hide all of those. False when out of sight.
  function place(target, mirror) {
    var el = mirror.holder;
    var parent = target.parentNode;
    if (!parent) return false;
    if (el.parentNode !== parent || !(target.compareDocumentPosition(el) & 4)) parent.insertBefore(el, target.nextSibling);
    var rect = target.getBoundingClientRect();
    var targetStyle = getComputedStyle(target);
    var visible = rect.width > 1 && rect.height > 1 && targetStyle.visibility !== 'hidden' && targetStyle.display !== 'none';
    mirror.rect = rect;
    if (mirror.bar && mirror.bar.parentNode !== parent) parent.insertBefore(mirror.bar, el.nextSibling);
    // A copy with no picture yet is not shown: never an empty or black box over the video.
    var shown = visible && mirror.shown !== false;
    el.style.display = shown ? 'block' : 'none';
    if (!visible) { if (mirror.bar) mirror.bar.style.display = 'none'; return false; }
    var fixed = targetStyle.position === 'fixed';
    if (!mirror.fix) mirror.fix = logic.newFix();
    if (shown) {
      setBox(el, rect.left, rect.top, rect.width, rect.height, fixed, mirror.fix);
      var now = Date.now();
      if (!mirror.fix.off && now - (mirror.boxChecked || 0) > 1000) {
        mirror.boxChecked = now;
        var next = logic.boxFix(rect, el.getBoundingClientRect(), mirror.fix);
        if (next !== mirror.fix) {
          if (!mirror.fixLogged) {
            mirror.fixLogged = true;
            say('mirror box corrected for a transformed ancestor: scale ' + next.sx.toFixed(2) + 'x' + next.sy.toFixed(2) +
                ', offset ' + Math.round(next.dx) + ',' + Math.round(next.dy) + (next.off ? ' (would not settle: left as laid out)' : ''));
          }
          mirror.fix = next;
          setBox(el, rect.left, rect.top, rect.width, rect.height, fixed, next);
        }
      }
      el.style.zIndex = targetStyle.zIndex;
      el.style.borderRadius = targetStyle.borderRadius;
      var fit = targetStyle.objectFit || 'contain', at = targetStyle.objectPosition || '';
      var pictures = mirror.pictures || [el];
      for (var i = 0; i < pictures.length; i++) { pictures[i].style.objectFit = fit; pictures[i].style.objectPosition = at; }
    }
    if (mirror.bar) {
      var video = mirror.target || target;
      var wanted = barWanted(video);
      mirror.bar.style.display = wanted ? 'flex' : 'none';
      if (wanted) {
        setBox(mirror.bar, rect.left, rect.top, rect.width, Math.min(52, rect.height), fixed, mirror.fix);
        mirror.bar.style.zIndex = targetStyle.zIndex;
        updateBar(video, mirror);
      }
    }
    return true;
  }

  // Lays an element of ours over a viewport rectangle, from its own containing block.
  function setBox(el, left, top, width, height, fixed, fix) {
    var style = el.style;
    if (fixed) {
      style.position = 'fixed';
      style.left = (left + fix.dx) + 'px';
      style.top = (top + fix.dy) + 'px';
    } else {
      style.position = 'absolute';
      var origin = containingOrigin(el);
      style.left = (left - origin.left + fix.dx) + 'px';
      style.top = (top - origin.top + fix.dy) + 'px';
    }
    style.width = (width / fix.sx) + 'px';
    style.height = (height / fix.sy) + 'px';
  }

  var HOLDER = 'position:absolute;pointer-events:none;margin:0;padding:0;border:0;background:transparent;display:none;' +
               'overflow:hidden;box-sizing:border-box;transform:none;max-width:none;max-height:none;min-width:0;min-height:0;';
  var PICTURE = 'position:absolute;left:0;top:0;width:100%;height:100%;margin:0;padding:0;border:0;background:transparent;' +
                'pointer-events:none;max-width:none;max-height:none;transform:none;';

  // A software 2D context: painted with the page, and cheap to read back.
  function softContext(canvas) {
    var context = null;
    try { context = canvas.getContext('2d', { willReadFrequently: true }); } catch (e) { /* old engine */ }
    if (!context) try { context = canvas.getContext('2d'); } catch (e) { /* none */ }
    return context;
  }

  function makeMirror(video) {
    var holder = document.createElement('div');
    holder.setAttribute('aria-hidden', 'true');
    holder.dataset.afterglowVideoMirror = '';
    holder.style.cssText = HOLDER;
    var mirror = { n: ++mirrorCount, holder: holder, canvas: null, context: null, pictures: [],
                   probe: null, probeContext: null, state: logic.newPicture(), shown: false,
                   path: mirrorPath, shownPath: 'canvas', images: null, front: 0, encoding: false, stale: false, source: 0, imageScheme: 'blob',
                   imageBlocked: false, frameHandle: 0, timerHandle: 0, lastDraw: 0, lastSample: 0, lastCallback: 0,
                   attachedAt: Date.now(), checkUntil: Date.now() + 30000, reported: false, waitingSaid: false, brightSent: false, brightCount: 0,
                   sentAt: 0, busy: false, keysNoticed: false,
                   draws: 0, callbacks: 0, timed: 0, healthAt: Date.now(), fix: logic.newFix(), boxChecked: 0, bar: null, rect: null };
    newCanvases(mirror);
    mirror.bar = makeBar(video, mirror);
    return mirror;
  }

  // A canvas gives its memory back when it has no size: waiting for the collector to find a
  // dropped one can run a phone's page out of canvas memory on a long feed.
  function freeCanvas(canvas) {
    if (!canvas) return;
    try { canvas.width = canvas.height = 0; } catch (e) { /* fine */ }
  }

  // The copy's canvas and the small one it is looked at through, made new: for a new mirror and
  // for a new source. A canvas a cross-origin frame was drawn into can never be read again, so a
  // readable programme after an unreadable ad must not inherit the ad's canvases.
  function newCanvases(mirror) {
    var old = mirror.canvas, oldProbe = mirror.probe;
    var canvas = document.createElement('canvas');
    canvas.dataset.afterglowVideoMirror = '';
    canvas.style.cssText = PICTURE + 'display:block;';
    // First in the holder, under the image path's images.
    mirror.holder.insertBefore(canvas, old && old.parentNode === mirror.holder ? old : (mirror.images ? mirror.images[0] : null));
    if (old && old.parentNode) old.parentNode.removeChild(old);
    var probe = document.createElement('canvas');
    probe.dataset.afterglowVideoMirror = '';
    probe.width = probe.height = 8;
    mirror.canvas = canvas;
    mirror.context = softContext(canvas);
    mirror.probe = probe;
    mirror.probeContext = softContext(probe);
    mirror.pictures = mirror.images ? [canvas, mirror.images[0], mirror.images[1]] : [canvas];
    freeCanvas(old);
    freeCanvas(oldProbe);
  }

  // True when something the page painted solid is in front of the video's middle: the app's
  // picture of the page shows that there, not the copy, and proves nothing about the copy.
  function coveredAt(root, x, y, self) {
    try {
      var from = root && root.elementFromPoint ? root : document;
      var el = from.elementFromPoint(x, y);
      if (!el || el === self) return false;
      return logic.opaqueColor(getComputedStyle(el).backgroundColor);
    } catch (e) { return false; }
  }

  // What is in front of the video's middle, for the log: the page's own cover over a playing
  // video would hide it in any browser, and would hide the copy here.
  function onTop(video, rect) {
    try {
      var root = video.getRootNode ? video.getRootNode() : document;
      var from = root && root.elementFromPoint ? root : document;
      var el = from.elementFromPoint(rect.left + rect.width / 2, rect.top + rect.height / 2);
      if (!el) return 'nothing (out of view)';
      if (el === video) return 'the video';
      var cs = getComputedStyle(el);
      var name = el.tagName.toLowerCase() + (el.id ? '#' + el.id : (typeof el.className === 'string' && el.className ? '.' + el.className.split(/\s+/)[0] : ''));
      var painted = (cs.backgroundImage && cs.backgroundImage !== 'none') || logic.opaqueColor(cs.backgroundColor);
      return name.slice(0, 40) + (painted ? ' (painted)' : ' (clear)');
    } catch (e) { return 'unknown'; }
  }

  // A look at the copy: drawn small, sixty-four pixels read. A cross-origin video's can't be.
  function sample(mirror) {
    try {
      mirror.probeContext.clearRect(0, 0, 8, 8);
      mirror.probeContext.drawImage(mirror.canvas, 0, 0, 8, 8);
      return logic.sampleVerdict(mirror.probeContext.getImageData(0, 0, 8, 8).data);
    } catch (e) {
      return { verdict: 'unreadable', max: 0, mean: 0 };
    }
  }

  function draw(video, mirror) {
    mirror.lastDraw = Date.now();
    if (inSession || mirror.busy) return;
    if (encrypted.has(video)) { protect(video, 'the page was asked for its key'); return; }
    if (!place(video, mirror)) return;  // out of sight (a VR player's hidden video): no copying
    if (!video.videoWidth || !video.videoHeight || video.readyState < 2) return;
    var size = logic.mirrorSize(video.videoWidth, video.videoHeight, mirror.rect ? mirror.rect.width : 0,
                                Math.min(window.devicePixelRatio || 1, 2), mirror.path === 'image' ? IMAGE_WIDTH : MAX_WIDTH);
    if (mirror.canvas.width !== size.width || mirror.canvas.height !== size.height) {
      mirror.canvas.width = size.width;
      mirror.canvas.height = size.height;
    }
    if (!mirror.context) { afterDraw(video, mirror, false, 'no 2D context'); return; }
    if (mirror.state.method === 'bitmap' && window.createImageBitmap) {
      // The second way: a bitmap of the frame, drawn from that.
      mirror.busy = true;
      var source = mirror.source;
      try {
        window.createImageBitmap(video).then(function (bitmap) {
          mirror.busy = false;
          var failed = '';
          // A bitmap of the source before this one is not drawn: it would show the old programme.
          if (mirror.source === source && mirrors.get(video) === mirror) {
            try { mirror.context.drawImage(bitmap, 0, 0, size.width, size.height); } catch (e) { failed = String(e); }
          }
          try { bitmap.close(); } catch (e) { /* fine */ }
          if (mirror.source === source) afterDraw(video, mirror, !failed, failed);
        }, function (e) { mirror.busy = false; if (mirror.source === source) afterDraw(video, mirror, false, String(e)); });
      } catch (e) { mirror.busy = false; afterDraw(video, mirror, false, String(e)); }
      return;
    }
    var error = '';
    try { mirror.context.drawImage(video, 0, 0, size.width, size.height); } catch (e) { error = String(e); }
    afterDraw(video, mirror, !error, error);
  }

  function afterDraw(video, mirror, ok, error) {
    if (mirrors.get(video) !== mirror) return;
    var now = Date.now();
    var state = mirror.state;
    if (ok) mirror.draws++;
    // Looked at until a picture is seen, then once a second until the app has been told of a
    // well-lit frame to check its own picture against (a dark opening proves nothing).
    var every = !state.seen ? (state.gaveUp ? 1000 : 200) : (!mirror.brightSent && state.readable && now < mirror.checkUntil ? 1000 : 0);
    var seen = null;
    if (!ok) seen = { verdict: 'failed', max: 0, mean: 0 };
    else if (every && now - mirror.lastSample >= every) { mirror.lastSample = now; seen = sample(mirror); }
    if (seen) {
      var wasSeen = state.seen, method = state.method;
      var action = logic.judge(state, seen.verdict, now, !!window.createImageBitmap);
      if (!mirror.reported) {
        mirror.reported = true;
        say(logic.firstDrawLine({ ok: ok, error: error, canvasWidth: mirror.canvas.width, canvasHeight: mirror.canvas.height,
                                  kind: sourceKind(video), videoWidth: video.videoWidth, videoHeight: video.videoHeight,
                                  ready: video.readyState, verdict: seen.verdict, max: seen.max, mean: seen.mean,
                                  path: mirror.path, method: method, onTop: onTop(video, mirror.rect) }));
      }
      if (action === 'show') {
        if (!wasSeen) {
          mirror.shown = true;
          mirror.boxChecked = 0;
          place(video, mirror);
          say('mirror ' + mirror.n + ' picture: ' + (state.readable ? 'yes' : 'unchecked (cross-origin)') + ' after ' +
              ((now - mirror.attachedAt) / 1000).toFixed(1) + ' s via ' + state.method + ', path ' + mirror.path);
          if (!state.readable) mirror.brightSent = true;  // nothing to compare, and no image path either
        }
        // The app needs two looks that agree before it changes the path: two well-lit frames
        // are reported, two seconds apart, each with where the video is at that moment.
        if (state.readable && !mirror.brightSent && (seen.mean >= 40 || !wasSeen) && now - mirror.sentAt > 2000) {
          if (seen.mean >= 40 && ++mirror.brightCount >= 2) mirror.brightSent = true;
          report(video, mirror, true, seen.mean);
        }
      } else if (action === 'switch') {
        say('mirror ' + mirror.n + ': ' + seen.verdict + ' via ' + method + ' for ' + (logic.BLACK_MS / 1000) + ' s: trying via ' + state.method);
      } else if (action === 'giveup') {
        say('mirror ' + mirror.n + ' picture: none (' + state.tried.join(', ') + '): left hidden, still watching; on top: ' + onTop(video, mirror.rect));
        report(video, mirror, false, 0);
      }
      // Keys attached and still no picture ten seconds in: taken for a protected video, and the
      // app says so once. Players attach keys to clear video too, and a clear programme may open
      // on black, so the copy is kept and still watched: it is shown when a picture comes.
      if (!state.seen && state.gaveUp && !mirror.keysNoticed && hasKeys(video) && now - mirror.attachedAt > KEYS_BLACK_MS) {
        mirror.keysNoticed = true;
        say('video may be protected (it has keys and its copy has been black for ' + Math.round((now - mirror.attachedAt) / 1000) +
            ' s) on ' + location.host + ': the app shows a notice, the copy is still watched');
        notifyProtected(video);
      }
    }
    if (ok && state.seen && mirror.path === 'image') pushImage(video, mirror);
  }

  // ---- The image path -------------------------------------------------------------------------
  //
  // The copy as images: each frame encoded as a JPEG and loaded into one of two <img> elements,
  // the loaded one shown and the other hidden, so there is always a whole picture. Used when the
  // app finds the canvas missing from its pictures of the page. A page whose content policy
  // refuses blob: images is tried with data: ones; one that refuses both stays on the canvas.

  function ensureImages(mirror) {
    if (mirror.images) return;
    mirror.images = [0, 1].map(function () {
      var img = document.createElement('img');
      img.alt = '';
      img.decoding = 'sync';
      img.dataset.afterglowVideoMirror = '';
      img.style.cssText = PICTURE + 'display:none;';
      mirror.holder.appendChild(img);
      return img;
    });
    mirror.pictures = [mirror.canvas, mirror.images[0], mirror.images[1]];
  }

  function release(img) {
    var url = img.__afterglowUrl;
    img.__afterglowUrl = null;
    if (url) try { URL.revokeObjectURL(url); } catch (e) { /* fine */ }
  }

  function imageFailed(video, mirror, why) {
    mirror.encoding = false;
    if (mirror.imageScheme === 'blob' && mirror.state.readable && !/tainted|insecure|security/i.test(why)) {
      mirror.imageScheme = 'data';
      say('mirror ' + mirror.n + ' image path: blob images refused (' + why.slice(0, 60) + '): trying data images');
      return;
    }
    mirror.imageBlocked = true;
    mirror.path = 'canvas';
    mirror.shownPath = 'canvas';
    mirror.canvas.style.display = 'block';
    if (mirror.images) mirror.images.forEach(function (img) { img.style.display = 'none'; release(img); });
    say('mirror ' + mirror.n + ' image path failed (' + why.slice(0, 80) + '): back to the canvas');
  }

  function pushImage(video, mirror) {
    if (mirror.imageBlocked) return;
    // One encode at a time. A frame that arrives meanwhile is not lost: the canvas has it, and it
    // is encoded when this one has loaded. A paused or sought video has no later frame to do it.
    if (mirror.encoding) { mirror.stale = true; return; }
    ensureImages(mirror);
    mirror.encoding = true;
    mirror.stale = false;
    var source = mirror.source;
    var back = mirror.images[1 - mirror.front];
    function drop(url) { if (url) try { URL.revokeObjectURL(url); } catch (e) { /* fine */ } }
    function load(src, url) {
      // An encode of the source before this one: its picture is never shown.
      if (mirror.source !== source) { drop(url); return; }
      back.onload = function () {
        if (mirror.source !== source) { drop(url); return; }
        mirror.encoding = false;
        if (mirrors.get(video) !== mirror || mirror.path !== 'image') { drop(url); return; }
        var front = mirror.images[mirror.front];
        release(back);
        back.__afterglowUrl = url;
        back.style.display = 'block';
        front.style.display = 'none';
        mirror.canvas.style.display = 'none';
        mirror.front = 1 - mirror.front;
        if (mirror.shownPath !== 'image') {
          // The next well-lit frame is reported again, for the app to look for this time's picture.
          mirror.shownPath = 'image';
          mirror.sentAt = 0;
          mirror.checkUntil = Date.now() + 30000;
          mirror.brightSent = false;
          mirror.brightCount = 0;
          say('mirror ' + mirror.n + ' image path: first image shown, ' + mirror.canvas.width + 'x' + mirror.canvas.height + ' ' + mirror.imageScheme);
        }
        if (mirror.stale) pushImage(video, mirror);
      };
      back.onerror = function () {
        drop(url);
        if (mirror.source !== source) return;
        imageFailed(video, mirror, 'the image did not load');
      };
      back.src = src;
    }
    try {
      if (mirror.imageScheme === 'data') { load(mirror.canvas.toDataURL('image/jpeg', 0.8), null); return; }
      mirror.canvas.toBlob(function (blob) {
        if (mirror.source !== source) return;
        if (!blob) { imageFailed(video, mirror, 'no image came back'); return; }
        var url = URL.createObjectURL(blob);
        load(url, url);
      }, 'image/jpeg', 0.8);
    } catch (e) {
      imageFailed(video, mirror, String(e));
    }
  }

  // The app looked at its picture of the page (or a frame above passed its word on).
  function setPath(path, why) {
    path = path === 'image' ? 'image' : 'canvas';
    if (mirrorPath !== path) say('mirror path: ' + path + ' (' + why + ')');
    mirrorPath = path;
    mirrors.forEach(function (mirror, video) {
      if (mirror.path === path || (path === 'image' && (mirror.imageBlocked || !mirror.state.readable))) return;
      mirror.path = path;
      if (path === 'canvas') {
        mirror.shownPath = 'canvas';
        mirror.canvas.style.display = 'block';
        if (mirror.images) mirror.images.forEach(function (img) { img.style.display = 'none'; });
      }
      draw(video, mirror);
    });
    var frames = document.querySelectorAll('iframe, frame');
    for (var i = 0; i < frames.length; i++) {
      try { frames[i].contentWindow.postMessage({ __afterglowMirrorPath: path }, '*'); } catch (e) { /* gone */ }
    }
  }
  window.__afterglowMirrorPath = function (path) { setPath(path, 'the app saw black where the video is'); };

  // Tells the app a video has a picture (or none), and where it is in the window, so the app can
  // look for it in its own picture of the page. A frame passes it up through the frames above.
  function report(video, mirror, picture, mean) {
    mirror.sentAt = Date.now();
    var r = video.getBoundingClientRect();
    var covered = coveredAt(video.getRootNode ? video.getRootNode() : document, r.left + r.width / 2, r.top + r.height / 2, video);
    sendUp({ picture: picture, path: mirror.shownPath, mean: mean, covered: covered, share: 1, l: r.left, t: r.top, w: r.width, h: r.height });
  }

  function sendUp(m) {
    if (framed) {
      try { window.parent.postMessage({ __afterglowMirror: m }, '*'); } catch (e) { /* detached */ }
      return;
    }
    var unit = logic.unitRect(m, window.innerWidth, window.innerHeight);
    post({ event: 'videomirror', picture: m.picture, path: m.path, mean: m.mean, covered: !!m.covered, rect: unit.rect || [], share: unit.share });
  }

  window.addEventListener('message', function (e) {
    var data = e.data;
    if (!data || typeof data !== 'object') return;
    if (typeof data.__afterglowMirrorPath === 'string') {
      if (framed && e.source === window.parent) setPath(data.__afterglowMirrorPath, 'the app saw black where the video is');
      return;
    }
    if (!data.__afterglowMirror) return;
    var frames = document.querySelectorAll('iframe, frame');
    for (var i = 0; i < frames.length; i++) {
      if (frames[i].contentWindow !== e.source) continue;
      var f = frames[i], m = logic.cleanReport(data.__afterglowMirror);
      var mapped = logic.frameRect(m, f.getBoundingClientRect(), f.clientLeft, f.clientTop, f.clientWidth, f.clientHeight);
      var covered = m.covered || coveredAt(f.getRootNode ? f.getRootNode() : document, mapped.l + mapped.w / 2, mapped.t + mapped.h / 2, f);
      sendUp({ picture: m.picture, path: m.path, mean: m.mean, covered: covered, share: m.share * mapped.share,
               l: mapped.l, t: mapped.t, w: mapped.w, h: mapped.h });
      // A frame that loaded after the path was chosen hears of it here.
      if (mirrorPath === 'image' && m.path !== 'image') try { e.source.postMessage({ __afterglowMirrorPath: 'image' }, '*'); } catch (err) { /* gone */ }
      return;
    }
  });

  // ---- Protected video ------------------------------------------------------------------------
  //
  // A DRM video's frames never reach a canvas: the copy would be black. It is not copied; the app
  // is told, and shows a notice. "Protected" is a video the page was asked a key for (the
  // encrypted event). One with keys attached whose copy stays black is only taken for one
  // (afterDraw): players attach keys to clear video too, so the app is told but the copy is kept
  // and shown if a picture comes. The app is told once for each source of each video; it has its
  // own limit on how often the notice shows.

  var KEYS_BLACK_MS = 10000;
  var protectedSaid = new WeakSet();
  var noticed = new WeakSet();
  function notifyProtected(video) {
    if (video.paused || noticed.has(video)) return;
    noticed.add(video);
    post({ event: 'videoprotected' });
  }
  function protect(video, why) {
    if (!protectedSaid.has(video)) {
      protectedSaid.add(video);
      say('video is protected (' + why + ') on ' + location.host + ': not copied, the app shows a notice');
    }
    encrypted.add(video);
    detach(video);
    notifyProtected(video);
  }

  // ---- When to draw ---------------------------------------------------------------------------
  //
  // A frame callback for each frame the video presents, and always a timer beside it: WebKit
  // may stop the callbacks for a video it thinks is out of sight (the web view is behind the
  // scene), and a stall must not turn them off for good.

  function arm(video, mirror) {
    if (!mirrors.has(video) || video.paused || video.ended) return;
    if (video.requestVideoFrameCallback && !mirror.frameHandle) {
      mirror.frameHandle = video.requestVideoFrameCallback(function () {
        mirror.frameHandle = 0;
        mirror.callbacks++;
        mirror.lastCallback = Date.now();
        tick(video, mirror);
      });
    }
    if (!mirror.timerHandle) {
      mirror.timerHandle = setTimeout(function () {
        mirror.timerHandle = 0;
        mirror.timed++;
        tick(video, mirror);
      }, Date.now() - mirror.lastCallback > 500 ? 50 : 100);
    }
  }

  function tick(video, mirror) {
    if (Date.now() - mirror.lastDraw >= MIN_DRAW_MS) draw(video, mirror);
    arm(video, mirror);
  }

  // How much of a rectangle is in the window, in px.
  function areaInView(rect) {
    if (!rect) return 0;
    var w = Math.min(window.innerWidth, rect.left + rect.width) - Math.max(0, rect.left);
    var h = Math.min(window.innerHeight, rect.top + rect.height) - Math.max(0, rect.top);
    return w > 0 && h > 0 ? w * h : 0;
  }

  function evict() {
    var videos = [], list = [];
    mirrors.forEach(function (m, v) {
      if (v === lastVideo) return;
      var gone = !v.isConnected;
      videos.push(v);
      list.push({ gone: gone, idle: v.paused || v.ended, area: gone ? 0 : areaInView(v.getBoundingClientRect()), lastDraw: m.lastDraw });
    });
    var at = logic.pickVictim(list);
    if (at < 0) return false;
    detach(videos[at]);
    return true;
  }

  function attach(video) {
    if (encrypted.has(video)) { protect(video, 'the page was asked for its key'); return; }
    var mirror = mirrors.get(video);
    if (!mirror) {
      if (mirrors.size >= MAX_MIRRORS && !evict()) return;
      mirror = makeMirror(video);
      mirrors.set(video, mirror);
      try {
        if ('disablePictureInPicture' in video) video.disablePictureInPicture = true;
        if ('autoPictureInPicture' in video) video.autoPictureInPicture = false;
      } catch (e) { /* fine */ }
      say('video ' + mirror.n + ': ' + sourceKind(video) + ' ' + video.videoWidth + 'x' + video.videoHeight + ' on ' + location.host +
          (hasKeys(video) ? ', keys attached' : '') + (video.requestVideoFrameCallback ? '' : ', no frame callbacks'));
    }
    if (Date.now() - mirror.lastDraw >= MIN_DRAW_MS) draw(video, mirror);
    arm(video, mirror);
  }

  function disarm(video, mirror) {
    if (mirror.frameHandle && video.cancelVideoFrameCallback) try { video.cancelVideoFrameCallback(mirror.frameHandle); } catch (e) { /* fine */ }
    if (mirror.timerHandle) clearTimeout(mirror.timerHandle);
    mirror.frameHandle = mirror.timerHandle = 0;
  }

  function stop(video) {
    var mirror = mirrors.get(video);
    if (!mirror) return;
    disarm(video, mirror);
    draw(video, mirror);  // a paused video is still missing from the picture: keep its last frame
  }

  // The video let go of its source (a quality, ad or programme change): the copy is hidden and
  // kept, and proves itself again on the next source. Removing it made the picture blink.
  function emptied(video) {
    encrypted.delete(video);
    protectedSaid.delete(video);
    noticed.delete(video);
    var mirror = mirrors.get(video);
    if (!mirror) return;
    var method = mirror.state.method;
    mirror.state = logic.newPicture();
    mirror.state.method = method === 'bitmap' ? 'bitmap' : 'video';
    mirror.shown = false;
    mirror.reported = false;
    mirror.waitingSaid = false;
    mirror.brightSent = false;
    mirror.brightCount = 0;
    mirror.keysNoticed = false;
    mirror.sentAt = 0;
    mirror.attachedAt = Date.now();
    mirror.checkUntil = mirror.attachedAt + 30000;
    mirror.lastSample = 0;
    mirror.holder.style.display = 'none';
    // Nothing of the old source is carried over: its canvases (one cross-origin frame makes a
    // canvas unreadable for good), its images (the last programme's frame would show under the
    // next one's first), or an encode or bitmap of it still in flight.
    mirror.source++;
    mirror.busy = false;
    mirror.encoding = false;
    mirror.stale = false;
    mirror.imageBlocked = false;
    mirror.path = mirrorPath;
    mirror.shownPath = 'canvas';
    if (mirror.images) mirror.images.forEach(function (img) { img.style.display = 'none'; img.onload = img.onerror = null; release(img); });
    newCanvases(mirror);
  }

  function detach(video) {
    var mirror = mirrors.get(video);
    if (!mirror) return;
    disarm(video, mirror);
    if (mirror.holder.parentNode) mirror.holder.parentNode.removeChild(mirror.holder);
    if (mirror.bar && mirror.bar.parentNode) mirror.bar.parentNode.removeChild(mirror.bar);
    if (mirror.images) mirror.images.forEach(function (img) { img.onload = img.onerror = null; release(img); });
    mirror.source++;
    freeCanvas(mirror.canvas);
    freeCanvas(mirror.probe);
    mirrors.delete(video);
  }

  function onMedia(e) {
    var video = e.target;
    if (!(video instanceof HTMLVideoElement)) return;
    var mirror = mirrors.get(video);
    switch (e.type) {
      case 'play': case 'playing':
        lastVideo = video;
        attach(video);
        break;
      case 'loadeddata': case 'canplay': case 'resize':
        if (mirror) { if (Date.now() - mirror.lastDraw >= MIN_DRAW_MS) draw(video, mirror); arm(video, mirror); }
        else if (!video.paused && !video.ended) attach(video);
        break;
      case 'timeupdate':
        if (mirror && Date.now() - mirror.lastDraw > 200) { draw(video, mirror); arm(video, mirror); }
        break;
      case 'seeked':
        if (mirror) draw(video, mirror);
        break;
      case 'pause': case 'ended':
        stop(video);
        break;
      case 'emptied':
        emptied(video);
        break;
      case 'encrypted': case 'webkitneedkey':
        protect(video, 'the page was asked for its key');
        break;
    }
  }

  var MEDIA_EVENTS = ['play', 'playing', 'loadeddata', 'canplay', 'resize', 'timeupdate', 'seeked', 'pause', 'ended',
                      'emptied', 'encrypted', 'webkitneedkey'];
  function listen(root) { MEDIA_EVENTS.forEach(function (name) { root.addEventListener(name, onMedia, true); }); }
  listen(document);

  var nativePlay = HTMLMediaElement.prototype.play;
  HTMLMediaElement.prototype.play = function () {
    var video = this;
    if (video instanceof HTMLVideoElement && !video.hasAttribute('playsinline')) {
      // The helper script does this in the main frame only: a player in an iframe needs it too,
      // or the phone hands its video to the system's own full-screen player.
      try { video.setAttribute('playsinline', ''); video.setAttribute('webkit-playsinline', ''); } catch (e) { /* fine */ }
    }
    var result = nativePlay.apply(this, arguments);
    if (video instanceof HTMLVideoElement) {
      lastVideo = video;
      if (result && result.then) result.then(function () { attach(video); }, function () {});
      else setTimeout(function () { attach(video); }, 0);
    }
    return result;
  };

  // A scroll or a resize moves the videos: the copies follow on the next frame.
  var placing = false;
  function placeSoon() {
    if (placing) return;
    placing = true;
    requestAnimationFrame(function () {
      placing = false;
      mirrors.forEach(function (mirror, video) { place(video, mirror); });
    });
  }
  window.addEventListener('scroll', placeSoon, true);
  window.addEventListener('resize', placeSoon);

  // Once a second: anything that started another way, anything that left, anything stalled, and
  // every fifteen seconds a line on how the copying is going.
  setInterval(function () {
    var now = Date.now();
    eachVideo(document, function (video) {
      if (!video.paused && !video.ended && video.readyState >= 2) attach(video);
    });
    // Roots the page has let go of leave the list; without weak references, the disconnected
    // ones do once there are many (and are forgotten, so they can be found again).
    for (var i = shadowRoots.length - 1; i >= 0; i--) {
      var known = rootAt(i);
      if (!known) { shadowRoots.splice(i, 1); continue; }
      if (!weakly && shadowRoots.length > 200 && !(known.host && known.host.isConnected)) { knownRoots.delete(known); shadowRoots.splice(i, 1); }
    }
    mirrors.forEach(function (mirror, video) {
      if (!video.isConnected) { detach(video); return; }
      if (video.paused || video.ended) { place(video, mirror); return; }
      if (now - mirror.lastDraw > 400) draw(video, mirror); else place(video, mirror);
      arm(video, mirror);
      if (!mirror.reported && !mirror.waitingSaid && now - mirror.attachedAt > 3000) {
        mirror.waitingSaid = true;
        say(logic.firstDrawLine({ ok: true, error: '', canvasWidth: mirror.canvas.width, canvasHeight: mirror.canvas.height,
                                  kind: sourceKind(video), videoWidth: video.videoWidth, videoHeight: video.videoHeight,
                                  ready: video.readyState, verdict: 'waiting', max: 0, mean: 0, path: mirror.path,
                                  method: mirror.state.method, onTop: mirror.rect ? onTop(video, mirror.rect) : 'unknown' }));
      }
      if (now - mirror.healthAt >= 15000) {
        var seconds = (now - mirror.healthAt) / 1000;
        say('mirror ' + mirror.n + ': ' + (mirror.draws / seconds).toFixed(1) + ' copies/s, frame callbacks ' +
            (mirror.callbacks / seconds).toFixed(1) + '/s, timer ' + (mirror.timed / seconds).toFixed(1) + '/s, path ' +
            mirror.shownPath + ', ' + (mirror.shown ? 'shown' : 'hidden') + ', ' + mirror.canvas.width + 'x' + mirror.canvas.height);
        mirror.healthAt = now;
        mirror.draws = mirror.callbacks = mirror.timed = 0;
      }
    });
  }, 1000);

  // ---- Full screen ----------------------------------------------------------------------------

  var fullElement = null;
  var saved = null;
  var FILL = 'position:fixed!important;left:0!important;top:0!important;right:auto!important;bottom:auto!important;' +
             'width:100vw!important;height:100vh!important;max-width:none!important;max-height:none!important;' +
             'margin:0!important;border:0!important;transform:none!important;z-index:2147483647!important;background:#000!important;';

  function fireChange(target) {
    ['fullscreenchange', 'webkitfullscreenchange'].forEach(function (name) {
      try { (target && target.isConnected ? target : document).dispatchEvent(new Event(name, { bubbles: true, composed: true })); }
      catch (e) { /* old engine */ }
    });
  }

  function fill(element) {
    if (fullElement === element) return;
    if (fullElement) unfill();
    fullElement = element;
    saved = { style: element.getAttribute('style'), html: document.documentElement.style.overflow, inner: null, innerStyle: null,
              ancestors: [] };
    // An ancestor with a transform, filter, perspective or containment makes position:fixed
    // relative to itself, and the "full screen" box would sit inside it: lift those while filled.
    for (var a = element.parentElement; a && a !== document.documentElement; a = a.parentElement) {
      var cs = getComputedStyle(a);
      if (cs.transform !== 'none' || cs.filter !== 'none' || cs.perspective !== 'none' ||
          /paint|layout|strict|content/.test(cs.contain || '') || /transform|filter|perspective/.test(cs.willChange || '')) {
        saved.ancestors.push({ el: a, style: a.getAttribute('style') });
        a.setAttribute('style', (a.getAttribute('style') || '') + ';transform:none!important;filter:none!important;' +
          'perspective:none!important;contain:none!important;will-change:auto!important;');
      }
    }
    element.setAttribute('style', (saved.style || '') + ';' + FILL);
    if (element instanceof HTMLVideoElement) {
      element.style.setProperty('object-fit', 'contain', 'important');
    } else {
      // A player's box filled: its video too, or a video sized in pixels stays small in it.
      var inner = videoIn(element);
      if (inner) {
        saved.inner = inner;
        saved.innerStyle = inner.getAttribute('style');
        inner.setAttribute('style', (saved.innerStyle || '') + ';width:100%!important;height:100%!important;' +
          'max-width:none!important;max-height:none!important;object-fit:contain!important;');
      }
    }
    document.documentElement.style.overflow = 'hidden';
    window.scrollTo(0, 0);
    fireChange(element);
    mirrors.forEach(function (m, v) { place(v, m); });
    if (window !== window.top) try { window.parent.postMessage({ __afterglowFill: true }, '*'); } catch (e) { /* detached */ }
    else post({ event: 'videofill', on: true });
  }

  function unfill() {
    if (!fullElement) return;
    var element = fullElement;
    if (saved.style === null) element.removeAttribute('style'); else element.setAttribute('style', saved.style);
    if (saved.inner) {
      if (saved.innerStyle === null) saved.inner.removeAttribute('style'); else saved.inner.setAttribute('style', saved.innerStyle);
    }
    saved.ancestors.forEach(function (x) {
      if (x.style === null) x.el.removeAttribute('style'); else x.el.setAttribute('style', x.style);
    });
    document.documentElement.style.overflow = saved.html;
    fullElement = null;
    saved = null;
    fireChange(element);
    mirrors.forEach(function (m, v) { place(v, m); });
    if (window !== window.top) try { window.parent.postMessage({ __afterglowFill: false }, '*'); } catch (e) { /* detached */ }
    else post({ event: 'videofill', on: false });
  }

  // A frame below asks for the window: fill it with that frame's element here, and on up.
  window.addEventListener('message', function (e) {
    if (!e.data || typeof e.data.__afterglowFill !== 'boolean') return;
    var frames = document.querySelectorAll('iframe, frame');
    for (var i = 0; i < frames.length; i++) {
      if (frames[i].contentWindow === e.source) {
        if (e.data.__afterglowFill) fill(frames[i]); else if (fullElement === frames[i]) unfill();
        return;
      }
    }
  });

  function videoIn(element) {
    if (element instanceof HTMLVideoElement) return element;
    var found = null;
    eachVideo(element, function (v) { if (!found || (!v.paused && found.paused)) found = v; });
    if (!found && element.shadowRoot) eachVideo(element.shadowRoot, function (v) { if (!found) found = v; });
    return found;
  }

  function requestFull(element) {
    var video = videoIn(element);
    var kind = video ? sourceKind(video) : 'none';
    if (video && (kind === 'file' || kind === 'hls')) {
      say('full screen: ' + kind + ' video to the app player');
      try { video.pause(); } catch (e) { /* fine */ }
      post({ event: 'videofullscreen', src: video.currentSrc || video.src, title: document.title || '', hint: formatHint() });
      return Promise.resolve();
    }
    say('full screen: ' + kind + ' video fills the window');
    fill(element);
    return Promise.resolve();
  }

  function exitFull() { unfill(); return Promise.resolve(); }

  function define(target, name, value) {
    try { Object.defineProperty(target, name, { configurable: true, writable: true, value: value }); } catch (e) { /* sealed */ }
  }
  function getter(target, name, get) {
    try { Object.defineProperty(target, name, { configurable: true, get: get }); } catch (e) { /* sealed */ }
  }

  define(Element.prototype, 'requestFullscreen', function () { return requestFull(this); });
  define(Element.prototype, 'webkitRequestFullscreen', function () { return requestFull(this); });
  define(Element.prototype, 'webkitRequestFullScreen', function () { return requestFull(this); });
  define(HTMLVideoElement.prototype, 'webkitEnterFullscreen', function () { return requestFull(this); });
  define(HTMLVideoElement.prototype, 'webkitEnterFullScreen', function () { return requestFull(this); });
  define(HTMLVideoElement.prototype, 'webkitExitFullscreen', exitFull);
  define(Document.prototype, 'exitFullscreen', exitFull);
  define(Document.prototype, 'webkitExitFullscreen', exitFull);
  define(Document.prototype, 'webkitCancelFullScreen', exitFull);
  getter(Document.prototype, 'fullscreenElement', function () { return fullElement; });
  getter(Document.prototype, 'webkitFullscreenElement', function () { return fullElement; });
  getter(Document.prototype, 'webkitCurrentFullScreenElement', function () { return fullElement; });
  getter(Document.prototype, 'fullscreenEnabled', function () { return true; });
  getter(Document.prototype, 'webkitFullscreenEnabled', function () { return true; });
  getter(Document.prototype, 'fullscreen', function () { return !!fullElement; });
  getter(Document.prototype, 'webkitIsFullScreen', function () { return !!fullElement; });
  getter(HTMLVideoElement.prototype, 'webkitSupportsFullscreen', function () { return true; });
  getter(HTMLVideoElement.prototype, 'webkitDisplayingFullscreen', function () { return fullElement === this; });

  // Picture in Picture lifts the video out of the page into a system window the scene never
  // shows: the element goes black and the sound plays on. It is off in the web view
  // (WebTab.configuration), and a page that asks for it is refused here.
  var pipSaid = false;
  function refusePip() {
    if (!pipSaid) { pipSaid = true; say('the page asked for Picture in Picture: refused'); }
  }
  define(HTMLVideoElement.prototype, 'requestPictureInPicture', function () {
    refusePip();
    var error;
    try { error = new DOMException('Picture in Picture is not available here', 'NotSupportedError'); }
    catch (e) { error = new Error('Picture in Picture is not available here'); }
    return Promise.reject(error);
  });
  define(Document.prototype, 'exitPictureInPicture', function () { return Promise.resolve(); });
  getter(Document.prototype, 'pictureInPictureEnabled', function () { return false; });
  getter(Document.prototype, 'pictureInPictureElement', function () { return null; });
  define(HTMLVideoElement.prototype, 'webkitSupportsPresentationMode', function (mode) { return mode === 'inline' || mode === 'fullscreen'; });
  define(HTMLVideoElement.prototype, 'webkitSetPresentationMode', function (mode) {
    if (mode === 'picture-in-picture') refusePip();
    else if (mode === 'fullscreen') requestFull(this);
    else if (mode === 'inline' && fullElement) exitFull();
  });
  getter(HTMLVideoElement.prototype, 'webkitPresentationMode', function () {
    return fullElement && (fullElement === this || within(fullElement, this)) ? 'fullscreen' : 'inline';
  });


  // ---- Our own controls -----------------------------------------------------------------------
  //
  // The app's taps are synthetic events (afterglow-helper.js): pages may ignore them where they
  // check isTrusted (a site's Skip, its scrubber, which also wants a drag). A bar of our own over
  // the video's top edge answers them: back and forward 10 s, play/pause, a strip to tap to seek,
  // full screen, Skip when the site offers one, and the app's player for an http(s) video. It
  // shows for four seconds after a tap, and while the video is paused.

  var barUntil = 0;
  document.addEventListener('pointerdown', function () { barUntil = Date.now() + 4000; }, true);
  document.addEventListener('click', function () { barUntil = Date.now() + 4000; }, true);

  function barWanted(video) { return video.paused || Date.now() < barUntil || !!fullElement; }

  function skipButton() {
    var b = document.querySelector('.ytp-skip-ad-button, .ytp-ad-skip-button, .ytp-ad-skip-button-modern, ' +
                                   '.ytp-ad-skip-button-container button, [class*="skip-ad"] button, button[class*="skip-ad"]');
    return b && b.offsetParent !== null ? b : null;
  }

  function playerOf(video) {
    return (video.closest && video.closest('.html5-video-player, .video-js, .plyr, .jwplayer, .mejs__container, .vjs-player')) || video;
  }

  function clock(t) {
    if (!isFinite(t)) return '--:--';
    t = Math.max(0, Math.floor(t));
    var h = Math.floor(t / 3600), m = Math.floor(t / 60) % 60, sec = t % 60;
    return (h ? h + ':' + (m < 10 ? '0' : '') : '') + m + ':' + (sec < 10 ? '0' : '') + sec;
  }

  function makeBar(video, mirror) {
    var bar = document.createElement('div');
    bar.dataset.afterglowVideoBar = '';
    bar.style.cssText = 'position:absolute;display:none;pointer-events:none;box-sizing:border-box;padding:6px 8px;gap:6px;' +
      'align-items:center;font:600 15px -apple-system,system-ui,sans-serif;color:#fff;margin:0;border:0;' +
      'background:linear-gradient(rgba(0,0,0,.55),rgba(0,0,0,0));';
    function swallow(e) { e.stopPropagation(); }
    function button(label, action) {
      var b = document.createElement('button');
      b.type = 'button';
      b.textContent = label;
      b.style.cssText = 'pointer-events:auto;flex:none;min-width:44px;height:38px;padding:0 12px;border:0;border-radius:19px;' +
        'background:rgba(24,24,34,.85);color:#fff;font:inherit;line-height:38px;cursor:pointer;margin:0;';
      ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'touchstart', 'touchend'].forEach(function (n) { b.addEventListener(n, swallow); });
      b.addEventListener('click', function (e) {
        e.preventDefault();
        e.stopPropagation();
        barUntil = Date.now() + 4000;
        try { action(); } catch (err) { say('control failed: ' + err); }
        updateBar(video, mirror);
      });
      bar.appendChild(b);
      return b;
    }
    mirror.back = button('\u21BA 10', function () { video.currentTime = Math.max(0, video.currentTime - 10); });
    mirror.play = button('\u23EF', function () { if (video.paused) video.play(); else video.pause(); });
    mirror.fwd = button('10 \u21BB', function () {
      video.currentTime = isFinite(video.duration) ? Math.min(video.duration - 0.5, video.currentTime + 10) : video.currentTime + 10;
    });

    var strip = document.createElement('div');
    strip.style.cssText = 'pointer-events:auto;flex:1 1 auto;height:38px;position:relative;cursor:pointer;margin:0 4px;min-width:60px;';
    var track = document.createElement('div');
    track.style.cssText = 'position:absolute;left:0;right:0;top:16px;height:6px;border-radius:3px;background:rgba(255,255,255,.35);';
    var done = document.createElement('div');
    done.style.cssText = 'position:absolute;left:0;top:0;bottom:0;width:0;border-radius:3px;background:#ff2d55;';
    track.appendChild(done);
    strip.appendChild(track);
    ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'touchstart', 'touchend'].forEach(function (n) { strip.addEventListener(n, swallow); });
    strip.addEventListener('click', function (e) {
      e.preventDefault();
      e.stopPropagation();
      barUntil = Date.now() + 4000;
      var r = strip.getBoundingClientRect();
      if (r.width > 0 && isFinite(video.duration)) {
        video.currentTime = Math.max(0, Math.min(1, (e.clientX - r.left) / r.width)) * video.duration;
        say('seek to ' + clock(video.currentTime));
      }
      updateBar(video, mirror);
    });
    bar.appendChild(strip);
    mirror.done = done;

    mirror.time = document.createElement('span');
    mirror.time.style.cssText = 'flex:none;pointer-events:none;font-variant-numeric:tabular-nums;text-shadow:0 1px 2px #000;';
    bar.appendChild(mirror.time);

    mirror.skip = button('Skip ad \u23ED', function () {
      var b = skipButton();
      if (b) b.click();
      // The site offered Skip: if its button ignores our tap, finish the ad it would have skipped.
      setTimeout(function () {
        if (skipButton() && isFinite(video.duration) && video.duration > 0) video.currentTime = video.duration;
      }, 150);
    });
    mirror.app = button('\u25B6 Afterglow', function () {
      var url = playableUrl(video);
      if (!url) return;
      try { video.pause(); } catch (e) { /* fine */ }
      say('to the app player: ' + url.split('?')[0].slice(0, 120));
      post({ event: 'videofullscreen', src: url, title: document.title || '', hint: formatHint() });
    });
    mirror.full = button('\u26F6', function () {
      if (fullElement) exitFull(); else fill(playerOf(video));
    });
    return bar;
  }

  function updateBar(video, mirror) {
    if (!mirror.bar || mirror.bar.style.display === 'none') return;
    var d = video.duration;
    mirror.done.style.width = (isFinite(d) && d > 0 ? Math.min(100, video.currentTime / d * 100) : 0) + '%';
    mirror.time.textContent = clock(video.currentTime) + ' / ' + clock(d);
    mirror.play.textContent = video.paused ? '\u25B6' : '\u23F8';
    mirror.skip.style.display = skipButton() ? '' : 'none';
    mirror.app.style.display = playableUrl(video) ? '' : 'none';
    mirror.full.textContent = fullElement ? '\u2715' : '\u26F6';
  }


  // ---- WebGL canvases -------------------------------------------------------------------------
  //
  // The snapshots leave out WebGL too (bugs.webkit.org 198107): a site whose player draws its
  // video through WebGL (VR players, 360 viewers) showed a black box. Its WebGL contexts keep
  // their drawing buffer, so each visible one is copied into a software 2D canvas laid over it,
  // about 15 times a second (the window is pictured 12 times a second), and gets the video bar
  // for the video the page played last. Not during an immersive session, which shows the page
  // itself. The copy has no background: a copy that drew nothing shows the page, not black.
  // It is not checked for black, and has no image path; the first copy is logged.

  var glCanvases = new Set();
  var glMirrors = new Map();
  var nativeGetContext = HTMLCanvasElement.prototype.getContext;
  HTMLCanvasElement.prototype.getContext = function (type, attrs) {
    if (/^(webgl2?|experimental-webgl)$/.test(type)) {
      var context = nativeGetContext.call(this, type, Object.assign({}, attrs || {}, { preserveDrawingBuffer: true }));
      if (context && !this.dataset.afterglowVideoMirror) glCanvases.add(this);
      return context;
    }
    return nativeGetContext.apply(this, arguments);
  };

  if (navigator.xr && navigator.xr.requestSession) {
    var nativeRequest = navigator.xr.requestSession;
    navigator.xr.requestSession = function (mode) {
      var result = nativeRequest.apply(navigator.xr, arguments);
      if (mode !== 'inline' && result && result.then) result.then(function (session) {
        inSession = true;
        glMirrors.forEach(function (m) { m.canvas.style.display = 'none'; if (m.bar) m.bar.style.display = 'none'; });
        mirrors.forEach(function (m) { m.holder.style.display = 'none'; if (m.bar) m.bar.style.display = 'none'; });
        try { session.addEventListener('end', function () { inSession = false; }); } catch (e) { inSession = false; }
      }, function () {});
      return result;
    };
  }

  var lastCopy = 0;
  function copyCanvases(now) {
    requestAnimationFrame(copyCanvases);
    if (inSession || now - lastCopy < 66) return;
    lastCopy = now;
    glCanvases.forEach(function (gl) {
      var mirror = glMirrors.get(gl);
      if (!gl.isConnected) {
        if (mirror) { [mirror.canvas, mirror.bar].forEach(function (el) { if (el && el.parentNode) el.parentNode.removeChild(el); }); glMirrors.delete(gl); }
        glCanvases.delete(gl);
        return;
      }
      if (!gl.width || !gl.height) return;
      if (!mirror) {
        var canvas = document.createElement('canvas');
        canvas.setAttribute('aria-hidden', 'true');
        canvas.dataset.afterglowVideoMirror = '';
        canvas.style.cssText = 'position:absolute;pointer-events:none;margin:0;padding:0;border:0;background:transparent;display:none;';
        mirror = { holder: canvas, canvas: canvas, context: softContext(canvas), bar: null, target: null, fix: logic.newFix() };
        glMirrors.set(gl, mirror);
        say('copying a WebGL canvas ' + gl.width + 'x' + gl.height + ' on ' + location.host);
      }
      if (lastVideo && mirror.target !== lastVideo) {
        if (mirror.bar && mirror.bar.parentNode) mirror.bar.parentNode.removeChild(mirror.bar);
        mirror.target = lastVideo;
        mirror.bar = makeBar(lastVideo, mirror);
      }
      var width = Math.min(gl.width, MAX_WIDTH);
      var height = Math.round(width * gl.height / gl.width);
      if (mirror.canvas.width !== width || mirror.canvas.height !== height) { mirror.canvas.width = width; mirror.canvas.height = height; }
      if (!place(gl, mirror)) return;
      try { mirror.context.drawImage(gl, 0, 0, width, height); }
      catch (e) { if (!mirror.failed) { mirror.failed = true; say('WebGL canvas copy failed: ' + e); } }
    });
  }
  requestAnimationFrame(copyCanvases);

  // ---- Video in WebGL (a page's own VR player) ------------------------------------------------
  //
  // A VR page draws its video through WebGL (texImage2D with the video). WebKit on iOS has left
  // such textures black for HLS video (bugs.webkit.org 179417), and a cross-origin video without
  // CORS can't be uploaded at all. An HLS video goes through a 2D canvas first; every first upload
  // of a video is logged with its kind, and a refused one with the reason.

  var staging = new WeakMap();
  var glLogged = new WeakSet();

  function viaCanvas(video) {
    var c = staging.get(video);
    if (!c) { c = document.createElement('canvas'); staging.set(video, c); }
    if (c.width !== video.videoWidth || c.height !== video.videoHeight) { c.width = video.videoWidth; c.height = video.videoHeight; }
    c.getContext('2d').drawImage(video, 0, 0);
    return c;
  }

  function hookUpload(proto, name) {
    if (!proto || !proto[name]) return;
    var original = proto[name];
    proto[name] = function () {
      var args = Array.prototype.slice.call(arguments);
      var last = args[args.length - 1];
      if (last instanceof HTMLVideoElement) {
        var kind = sourceKind(last);
        if (!glLogged.has(last)) {
          glLogged.add(last);
          say('WebGL video ' + kind + ' ' + last.videoWidth + 'x' + last.videoHeight + ' on ' + location.host +
              (last.crossOrigin ? ' (CORS ' + last.crossOrigin + ')' : ''));
        }
        if (kind === 'hls' && last.videoWidth) {
          try { args[args.length - 1] = viaCanvas(last); } catch (e) { say('WebGL video via canvas failed: ' + e); }
        }
      }
      try {
        return original.apply(this, args);
      } catch (e) {
        if (last instanceof HTMLVideoElement && !last.__afterglowGlError) {
          last.__afterglowGlError = true;
          say('WebGL refused the video: ' + e + ' (src ' + String(last.currentSrc).slice(0, 80) + ')');
        }
        throw e;
      }
    };
  }
  [window.WebGLRenderingContext, window.WebGL2RenderingContext].forEach(function (ctx) {
    if (!ctx) return;
    hookUpload(ctx.prototype, 'texImage2D');
    hookUpload(ctx.prototype, 'texSubImage2D');
  });

  // Already playing when the script arrives.
  eachVideo(document, function (video) { if (!video.paused && !video.ended) attach(video); });
})();
