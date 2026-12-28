// The app's side of its browser, played by Playwright: the same three scripts at document start,
// the message handler, and the `window.__afterglow*` calls WebBridge.swift makes, sent to the main
// frame only, as evaluateJavaScript does. What it cannot stand in for: the phone's GPU and speed,
// and WebKit as iOS ships it.
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { extname, join, normalize } from 'node:path';
import { fileURLToPath } from 'node:url';
import * as playwright from 'playwright';

const here = fileURLToPath(new URL('.', import.meta.url));
export const web = join(here, '../../app/Afterglow/Browser/web');
const read = (name) => readFileSync(join(web, name), 'utf8');

// What WebBridge.Config writes for an iPhone 18 Pro Max in the printed viewer.
export const config = {
    screen: [0.1584, 0.0729], screenToLens: 0.0393, interLens: 0.0639, yEyeOffset: 0.03645, k: [0.3358, 0.5535],
    fov: [[1.0472, 0.8727, 1.0053, 1.0053], [0.8727, 1.0472, 1.0053, 1.0053]],
    hasPosition: true, screenPixels: [2868, 1320], renderScale: 100, mono: false, monoFov: 1.0472, eyeHeight: 1.6, prepareSession: true, ar: true,
};
export const userAgent = 'Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1 Afterglow';

/// The name the app's browser gives where a page offers VR only to a headset's.
export const headsetAgent = /headsetAgent = "([^"]+)"/.exec(readFileSync(join(here, '../../app/Afterglow/Browser/WebTab.swift'), 'utf8'))[1];

export function launch(name = process.env.BROWSER || 'webkit') {
    const args = name === 'chromium' ? ['--use-gl=angle', '--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--ignore-gpu-blocklist', '--autoplay-policy=no-user-gesture-required'] : [];
    return playwright[name].launch({ headless: process.env.HEADED ? false : true, args });
}

export async function openPage(browser, { settings = {}, answer = 'ready', scale = 50, agent = process.env.AGENT || userAgent } = {}) {
    // Half the phone's pixels: software rendering, and nothing here measures sharpness.
    const context = await browser.newContext({ userAgent: agent, viewport: { width: 1280, height: 800 }, ignoreHTTPSErrors: false });
    const page = await context.newPage();
    const errors = [];
    page.on('pageerror', (e) => errors.push(String(e.message ?? e).slice(0, 300)));
    await page.addInitScript(() => {
        // Chromium has WebXR of its own, which the layer rightly leaves alone; WebKit on an iPhone has none.
        delete Navigator.prototype.xr;
        for (const context of [WebGLRenderingContext, WebGL2RenderingContext]) delete context.prototype.makeXRCompatible;
        for (const name of Object.getOwnPropertyNames(window)) if (/^XR[A-Z]/.test(name)) delete window[name];
        window.__messages = [];
        const post = (m) => { window.__messages.push(m); };
        window.webkit = window.webkit || {};
        window.webkit.messageHandlers = { afterglow: { postMessage: post } };
    });
    await page.addInitScript(read('afterglow-helper.js'));
    await page.addInitScript(`window.__afterglowConfig = ${JSON.stringify({ ...config, renderScale: scale, ...settings })};`);
    await page.addInitScript({ content: read('afterglow-webxr.js') + '\n//# sourceURL=afterglow-webxr.js' });
    await page.addInitScript(read('afterglow-video-mirror.js'));
    const app = new App(page, errors, answer);
    return app;
}

export class App {
    constructor(page, errors, answer) { this.page = page; this.errors = errors; this.answer = answer; this.answered = 0; this.head = { p: [0, 0, 0], q: [0, 0, 0, 1] }; }
    run(script) { return this.page.evaluate(script).catch(() => null); }
    messages(event) { return this.page.evaluate((e) => (window.__messages || []).filter((m) => !e || m.event === e), event).catch(() => []); }

    /// Answers a page's request for a session, as Browser.sessionRequested does.
    async answerRequests() {
        const asked = (await this.messages('sessionrequest')).length;
        if (asked <= this.answered) return false;
        this.answered = asked;
        await this.run('window.__afterglowSessionHold&&window.__afterglowSessionHold()');
        if (this.answer === 'refuse') await this.run('window.__afterglowSessionRefuse&&window.__afterglowSessionRefuse()');
        else if (this.answer === 'ready') await this.run('window.__afterglowSessionReady&&window.__afterglowSessionReady()');
        return true;
    }
    async waitForSession(ms = 5000) {
        const end = Date.now() + ms;
        while (Date.now() < end) {
            await this.answerRequests();
            if ((await this.messages('sessionstart')).length) return true;
            await this.page.waitForTimeout(100);
        }
        return false;
    }
    pose(p, q) { this.head = { p, q }; return this.run(`window.__afterglowPose&&window.__afterglowPose(${[...p, ...q].join(',')})`); }
    look(yaw, pitch = 0, p = [0, 0, 0]) {
        const y = yaw * Math.PI / 360, x = pitch * Math.PI / 360;
        return this.pose(p, [Math.sin(x) * Math.cos(y), Math.sin(y) * Math.cos(x), -Math.sin(y) * Math.sin(x), Math.cos(y) * Math.cos(x)]);
    }
    /// Hands as Browser.frame sends them: a count, then per hand its side, its pinch and 21 joints.
    hands(list) {
        const values = [list.length];
        for (const h of list) { values.push(h.right ? 1 : 0, h.pinched ? 1 : 0); for (const j of handJoints(h)) values.push(...j); }
        return this.run(`window.__afterglowHands&&window.__afterglowHands([${values.map((v) => v.toFixed(4)).join(',')}])`);
    }
    select() { return this.run('window.__afterglowSelect&&window.__afterglowSelect()'); }
    end() { return this.run('window.__afterglowEndSession&&window.__afterglowEndSession()'); }
    close() { return this.page.context().close(); }
}

// A flat right or left hand ahead of the wrist, fingers along -z; pinching brings the thumb's tip to the index finger's.
export function handJoints({ at = [0.15, -0.2, -0.4], pinched = false, right = true }) {
    const side = right ? 1 : -1, out = [at];
    for (let finger = 0; finger < 5; finger++) for (let joint = 1; joint <= 4; joint++) {
        const x = at[0] + side * (finger - 2) * 0.02, z = at[2] - 0.03 - joint * 0.022;
        out.push([x, at[1], z]);
    }
    const thumb = out[4], index = out[8];
    out[4] = pinched ? [index[0] - side * 0.004, index[1], index[2]] : [thumb[0] - side * 0.03, thumb[1], thumb[2] + 0.03];
    return out;
}

/// The fixture pages, from this folder.
export function serve() {
    const types = { '.html': 'text/html', '.js': 'text/javascript' };
    const server = createServer((request, response) => {
        const path = normalize(new URL(request.url, 'http://x').pathname).replace(/^\/+/, '');
        try {
            const body = readFileSync(join(here, 'pages', path));
            response.writeHead(200, { 'content-type': types[extname(path)] ?? 'application/octet-stream' });
            response.end(body);
        } catch { response.writeHead(404); response.end(); }
    });
    return new Promise((resolve) => server.listen(0, '127.0.0.1', () => resolve({ url: `http://127.0.0.1:${server.address().port}`, close: () => server.close() })));
}
