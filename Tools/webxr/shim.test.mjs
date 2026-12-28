// The browser's WebXR layer in a real engine, against a page that writes down what it was given.
// BROWSER=webkit (the default) or chromium.
import test, { after, before } from 'node:test';
import assert from 'node:assert/strict';
import { openPage, serve, launch } from './harness.mjs';

let browser, site;
before(async () => { browser = await launch(); site = await serve(); });
after(async () => { await browser?.close(); site?.close(); });

const near = (a, b, within = 0.01, what = '') => assert.ok(Math.abs(a - b) <= within, `${what} ${a} is not near ${b}`);
const log = (app) => app.page.evaluate(() => window.pageLog);
async function frames(app, count = 4) {
    const from = (await log(app)).frames;
    await app.page.waitForFunction((n) => window.pageLog.frames >= n, from + count, { timeout: 15000 });
    return log(app);
}
async function inSession(options = {}, button = '#vr', path = '/scene.html') {
    const app = await openPage(browser, options);
    await app.page.goto(site.url + path);
    await app.page.click(button);
    assert.ok(await app.waitForSession(), 'the session started');
    await frames(app);
    return app;
}
async function picture(app, at) {
    const png = await app.page.screenshot({ type: 'png' });
    return app.page.evaluate(async ([data, points]) => {
        const image = new Image(); image.src = 'data:image/png;base64,' + data; await image.decode();
        const c = document.createElement('canvas'); c.width = image.width; c.height = image.height;
        const g = c.getContext('2d'); g.drawImage(image, 0, 0);
        return points.map(([x, y]) => Array.from(g.getImageData(Math.floor(x * image.width), Math.floor(y * image.height), 1, 1).data));
    }, [png.toString('base64'), at]);
}

test('a page is told what it can have', async () => {
    const app = await openPage(browser);
    await app.page.goto(site.url + '/scene.html');
    const modes = await app.page.evaluate(() => Promise.all(['immersive-vr', 'immersive-ar', 'inline', 'immersive-smell'].map((m) => navigator.xr.isSessionSupported(m))));
    assert.deepEqual(modes, [true, true, true, false]);
    const refused = await app.page.evaluate(async () => {
        try { await navigator.xr.requestSession('immersive-ar', { requiredFeatures: ['mesh-detection'] }); } catch (e) { return e.name; }
    });
    assert.equal(refused, 'NotSupportedError');
    await app.close();
});

test('two eyes, an interpupillary distance apart, each with its half', async () => {
    const app = await inSession();
    const { views, head } = await log(app);
    assert.deepEqual(views.map((v) => v.eye), ['left', 'right']);
    near(views[1].x - views[0].x, 0.0639, 1e-4, 'eye distance');
    assert.equal(views[0].viewport[0], 0);
    assert.equal(views[1].viewport[0], views[0].viewport[2]);
    assert.equal(views[0].projection.length, 16);
    assert.equal(views[0].projection[11], -1);
    near(head.floor, 1.6, 1e-3, 'eye height over the floor');
    assert.deepEqual(app.errors, []);
    await app.close();
});

test('phone view is one picture', async () => {
    const app = await inSession({ settings: { mono: true } });
    const { views } = await log(app);
    assert.equal(views.length, 1);
    assert.equal(views[0].viewport[0], 0);
    await app.close();
});

test('the head turns and moves, and the picture follows', async () => {
    const app = await inSession();
    // Where each half's lens centre is.
    const points = [[0.27, 0.5], [0.73, 0.5]];
    const ahead = await picture(app, points);
    for (const p of ahead) assert.ok(p[1] > 120 && p[2] < 80, `green ahead, not ${p}`);
    await app.look(180, 0, [0.3, 0.1, -0.5]);
    const { head } = await frames(app);
    near(head.p[0], 0.3); near(head.p[1], 0.1); near(head.p[2], -0.5);
    near(Math.abs(head.q[1]), 1);
    for (const p of await picture(app, points)) assert.ok(p[2] > 120 && p[1] < 80, `blue behind, not ${p}`);
    await app.close();
});

test('the page finds its GL state as it left it', async () => {
    const app = await inSession();
    await app.run('window.__afterglowExit(0, -0.6, -1, 0, 0, 0, 1, 0.36, 0.12, true)');
    const { state, error } = await frames(app, 6);
    assert.deepEqual(state, { program: true, buffer: true, unit: true, texture: true, scissor: false });
    assert.equal(error, 0);
    await app.close();
});

test('a tap selects with the gaze', async () => {
    const app = await inSession();
    await app.select();
    const { events, sources } = await frames(app);
    assert.deepEqual(events, ['selectstart:none', 'select:none', 'selectend:none']);
    assert.equal(sources[0].mode, 'gaze');
    assert.ok(sources[0].ray, 'the gaze has a ray');
    await app.close();
});

test('hands come, pinch and go', async () => {
    const app = await inSession();
    const at = [0.2, -0.2, -0.45];
    for (let i = 0; i < 12; i++) { await app.hands([{ right: true, at }]); await app.page.waitForTimeout(16); }
    let now = await frames(app, 2);
    const hand = now.sources.find((s) => s.hand === 'right');
    assert.equal(hand.joints, 25);
    assert.equal(hand.mode, 'tracked-pointer');
    near(hand.tip[0], at[0] - 0.02, 0.01, 'fingertip x'); near(hand.tip[2], at[2] - 0.118, 0.01, 'fingertip z');
    assert.ok(hand.radius > 0);
    assert.ok(hand.forward[2] < -0.5, 'the ray points away from the wearer');
    await app.hands([{ right: true, at, pinched: true }]);
    await app.hands([{ right: true, at, pinched: false }]);
    for (let i = 0; i < 8; i++) { await app.hands([]); await app.page.waitForTimeout(80); }
    now = await frames(app, 2);
    assert.deepEqual(now.events, ['inputsourceschange', 'selectstart:right', 'select:right', 'selectend:right', 'inputsourceschange']);
    assert.equal(now.sources.length, 1);
    await app.close();
});

test('leaving puts the page back', async () => {
    const app = await inSession();
    assert.equal(await app.page.evaluate(() => document.body.lastElementChild.id), 'c');
    await app.end();
    await app.page.waitForFunction(() => window.pageLog.events.includes('end'));
    const page = await app.page.evaluate(() => ({ parent: c.parentNode.id, width: c.width, height: c.height, style: c.getAttribute('style') || '' }));
    assert.deepEqual(page, { parent: 'stage', width: 400, height: 300, style: '' });
    assert.equal((await app.messages('sessionend')).length, 1);
    // And it can start again.
    await app.page.evaluate(() => { window.__messages = []; }); app.answered = 0;
    await app.page.click('#vr');
    assert.ok(await app.waitForSession());
    await frames(app);
    await app.close();
});

test('AR shows the room: the page steps aside and comes back', async () => {
    const app = await inSession({}, '#ar');
    const seen = () => app.page.evaluate(() => [getComputedStyle(words).visibility, getComputedStyle(document.body).backgroundColor, session.environmentBlendMode]);
    assert.deepEqual(await seen(), ['hidden', 'rgba(0, 0, 0, 0)', 'alpha-blend']);
    await app.end();
    await app.page.waitForFunction(() => window.pageLog.events.includes('end'));
    assert.equal((await seen())[0], 'visible');
    await app.close();
});

test('a session the app refuses is one the page can go on without', async () => {
    const app = await openPage(browser, { answer: 'refuse' });
    await app.page.goto(site.url + '/scene.html');
    await app.page.click('#vr');
    await app.page.waitForFunction(() => window.__messages.some((m) => m.event === 'sessionrequest'));
    await app.answerRequests();
    await app.page.waitForFunction(() => window.pageLog.refused);
    const { refused, frames: drawn } = await log(app);
    assert.equal(refused.name, 'NotAllowedError');
    assert.equal(drawn, 0);
    assert.equal((await app.messages('sessionstart')).length, 0);
    // Swapping an experience out in the app, then asking again, works.
    app.answer = 'ready';
    await app.page.click('#vr');
    assert.ok(await app.waitForSession());
    await app.close();
});

test('a held session waits for the app, one nobody answers starts by itself', async () => {
    const held = await openPage(browser, { answer: 'hold' });
    await held.page.goto(site.url + '/scene.html');
    await held.page.click('#vr');
    assert.equal(await held.waitForSession(2500), false);
    await held.run('window.__afterglowSessionReady()');
    await held.page.waitForFunction(() => window.__messages.some((m) => m.event === 'sessionstart'));
    await held.close();
    const ignored = await openPage(browser, { answer: 'nothing' });
    ignored.answerRequests = async () => false;
    await ignored.page.goto(site.url + '/scene.html');
    await ignored.page.click('#vr');
    assert.ok(await ignored.waitForSession(4000));
    await ignored.close();
});

test('a frame inside a page hears there is no WebXR', async () => {
    const app = await openPage(browser);
    await app.page.goto(site.url + '/scene.html');
    const inside = await app.page.evaluate(async () => {
        const frame = document.createElement('iframe'); frame.src = '/scene.html'; document.body.append(frame);
        await new Promise((done) => { frame.onload = done; });
        return !!frame.contentWindow.navigator.xr;
    });
    assert.equal(inside, false);
    await app.close();
});
