// Opens every experience in the catalog the way the app's browser does: loads its page, presses
// its own button, answers the session, turns the head, shows it a hand, taps, and leaves. Says for
// each one whether it started, kept drawing, drew something, and followed the head.
//   node check-catalog.mjs <catalog.json> [out folder] [id ...]
// A pass here is a page that works with the app's WebXR layer in a desktop engine. How it feels,
// how fast it runs and whether it fits in a phone's memory are for a phone.
import { mkdirSync, readFileSync, writeFileSync, appendFileSync } from 'node:fs';
import { join } from 'node:path';
import { openPage, launch, headsetAgent } from './harness.mjs';

const [catalogPath, out = 'catalog-check', ...only] = process.argv.slice(2);
const catalog = JSON.parse(readFileSync(catalogPath, 'utf8'));
const [part, parts] = (process.env.PART || '1/1').split('/').map(Number);
const entries = catalog.experiences.filter((e) => !only.length || only.includes(e.id)).filter((_, i) => i % parts === part - 1);
const lanes = Number(process.env.LANES || 3);
mkdirSync(out, { recursive: true });

const browser = await launch();
const lens = await browser.newPage();   // reads pictures

// A small picture for the log, for looking at a run from anywhere the log can be read.
async function small(png) {
    return lens.evaluate(async (data) => {
        const image = new Image(); image.src = 'data:image/png;base64,' + data; await image.decode();
        const c = document.createElement('canvas'); c.width = 400; c.height = Math.round(400 * image.height / image.width);
        c.getContext('2d').drawImage(image, 0, 0, c.width, c.height);
        return c.toDataURL('image/jpeg', 0.55).split(',')[1];
    }, png.toString('base64'));
}
async function look(png) {
    return lens.evaluate(async (data) => {
        const image = new Image(); image.src = 'data:image/png;base64,' + data; await image.decode();
        const w = 64, h = 32, c = document.createElement('canvas'); c.width = w; c.height = h;
        const g = c.getContext('2d'); g.drawImage(image, 0, 0, w, h);
        const d = g.getImageData(0, 0, w, h).data, light = [];
        for (let i = 0; i < d.length; i += 4) light.push(0.3 * d[i] + 0.59 * d[i + 1] + 0.11 * d[i + 2]);
        return light;
    }, png.toString('base64'));
}
const spread = (l) => { const m = l.reduce((a, b) => a + b) / l.length; return Math.sqrt(l.reduce((a, b) => a + (b - m) ** 2, 0) / l.length); };
const differ = (a, b) => a.reduce((sum, v, i) => sum + Math.abs(v - b[i]), 0) / a.length;

// The page's own way in: its VR or AR button first, then whatever says start.
const findButton = ([kind, pressed, list]) => {
    const wants = kind === 'ar' ? /\bar\b|passthrough|mixed|augmented/i : /\bvr\b|headset|virtual reality|goggles/i;
    const go = /\b(enter|start|begin|play|launch|run|step in|dive|open|explore|jump in\w*|take a seat|sit down|visit|virtual reality|immers\w*|xr|tap|click|continue|ok|got it|agree)\b/i;
    const found = [];
    const all = (root) => [...root.querySelectorAll('*')].flatMap((el) => [el, ...(el.shadowRoot ? all(el.shadowRoot) : [])]);
    // Anything that says it can be pressed, by what it is or by the pointer it shows; inside shadow roots too.
    const pressable = all(document).filter((el) => el.matches('button, a, [role=button], input[type=button], .a-enter-vr-button, .a-enter-ar-button, .babylonVRicon, .xr-button, [onclick]')
        || (getComputedStyle(el).cursor === 'pointer' && el.tagName !== 'CANVAS' && (el.childElementCount < 4 || el.tagName.includes('-'))));
    for (const el of pressable) {
        const r = el.getBoundingClientRect(), style = getComputedStyle(el);
        if (r.width < 8 || r.height < 8 || r.width > innerWidth * 0.95 && r.height > innerHeight * 0.8 || style.visibility === 'hidden' || style.display === 'none' || el.disabled) continue;
        const words = [el.innerText || '', el.value || '', el.title || '', el.getAttribute('aria-label') || '', el.className?.toString?.() || '', el.id].join(' ').slice(0, 200);
        const text = (el.innerText || el.value || el.title || el.getAttribute('aria-label') || '').trim();
        // Long text is a paragraph, not a button -- but A-Frame's own button carries one in its title.
        if ((el.innerText || '').trim().length > 90) continue;
        if (el.tagName === 'A' && el.href && !el.href.startsWith(location.origin) && !el.href.startsWith('javascript')) continue;
        let score = 0;
        if (wants.test(words)) score += 4;
        if (/\b(xr|immers)/i.test(words)) score += 3;
        if (go.test(words)) score += 2;
        if (/not supported|unsupported|github|sign in|log in|about|credits|share|donate|coffee|settings|exit|quit|close/i.test(text)) score -= 6;
        if (list) { found.push({ text, words, score, tag: el.tagName }); continue; }
        const key = (el.id || '') + '|' + text + '|' + Math.round(r.x) + ',' + Math.round(r.y);
        score -= 3 * pressed.filter((k) => k === key).length;
        if (score > 1) found.push({ key, text, score, x: r.x + r.width / 2, y: r.y + r.height / 2 });
    }
    if (list) return found.slice(0, 25).map((f) => `${f.tag} ${f.score} ${(f.text || f.words).replace(/\s+/g, ' ').trim().slice(0, 40)}`);
    return found.sort((a, b) => b.score - a.score)[0] || null;
};

async function check(entry) {
    const result = { id: entry.id, url: entry.url, started: false, pressed: [], notes: [] };
    const app = await openPage(browser, entry.headset ? { agent: headsetAgent } : {});
    const { page } = app;
    let bytes = 0, frames = 0;
    const errors = [];
    page.on('response', (r) => { bytes += Number(r.headers()['content-length'] || 0); });
    page.on('console', (m) => {
        const text = m.text(), f = /\[Afterglow\] frame (\d+)/.exec(text);
        if (f) frames = Math.max(frames, Number(f[1]));
        if (/^\[Afterglow\]/.test(text) && !f) (result.said ??= []).push(text.slice(12, 170));
        const rate = /drawing ([\d.]+) frames/.exec(text); if (rate) result.rate = Number(rate[1]);
        if (m.type() === 'error') errors.push(text.slice(0, 200));
    });
    page.on('dialog', (d) => d.dismiss().catch(() => {}));
    try {
        const reply = await page.goto(entry.url, { waitUntil: 'domcontentloaded', timeout: 45000 });
        result.status = reply?.status();
        await page.waitForTimeout(4000);
        const pressed = [], began = Date.now(), kind = entry.kind === 'ar' ? 'ar' : 'vr';
        while (Date.now() - began < 45000) {
            await app.answerRequests();
            if ((await app.messages('sessionstart')).length) { result.started = true; break; }
            const button = await page.evaluate(findButton, [kind, pressed]).catch(() => null);
            if (button && pressed.length < 14) {
                pressed.push(button.key); result.pressed.push(button.text.replace(/\s+/g, ' ').slice(0, 30));
                await page.mouse.click(button.x, button.y).catch(() => {});
                if (await app.waitForSession(3000)) { result.started = true; break; }
            } else await page.waitForTimeout(1500);
        }
        result.seconds = Math.round((Date.now() - began) / 1000) + 4;
        if (!result.started) { result.offered = await page.evaluate(findButton, [kind, pressed, true]).catch((e) => String(e)); const png = await page.screenshot({ timeout: 20000 }); writeFileSync(join(out, entry.id + '-page.png'), png); if (process.env.PICTURES) console.log(`PIC ${entry.id} page ${await small(png)}`); }
        else {
            result.mode = (await app.messages('sessionstart'))[0]?.mode;
            const shots = {};
            const shot = async (name) => { const png = await page.screenshot({ timeout: 30000 }); writeFileSync(join(out, `${entry.id}-${name}.png`), png); shots[name] = await look(png); if (process.env.PICTURES) console.log(`PIC ${entry.id} ${name} ${await small(png)}`); };
            await page.waitForTimeout(6000); await shot('ahead');
            await app.look(100, 10); await page.waitForTimeout(2500); await shot('turned');
            await app.look(0, 0);
            for (let i = 0; i < 40; i++) { await app.hands([{ right: true, at: [0.12, -0.12, -0.4], pinched: i > 20 && i < 30 }, { right: false, at: [-0.15, -0.12, -0.4] }]); await page.waitForTimeout(40); }
            await app.select(); await page.waitForTimeout(1500);
            await app.hands([{ right: true, at: [0.12, -0.12, -0.4] }, { right: false, at: [-0.15, -0.12, -0.4] }]);
            await shot('hands');
            result.spread = Math.round(Math.max(...Object.values(shots).map(spread)) * 10) / 10;
            result.turns = Math.round(differ(shots.ahead, shots.turned) * 10) / 10;
            result.ended = (await app.messages('sessionend')).length > 0;
            result.frames = frames;
            if (!result.ended) { await app.end(); for (let i = 0; i < 20 && !(await app.messages('sessionend')).length; i++) await page.waitForTimeout(250); 
                // A page that went to another of its pages on the tap has left the session behind with it.
                result.left = (await app.messages('sessionend')).length > 0 || !(await app.messages('sessionstart')).length; }
        }
    } catch (e) { result.notes.push(String(e.message || e).split('\n')[0].slice(0, 200)); }
    if (result.started) delete result.said; else result.said = result.said?.slice(0, 12);
    result.megabytes = Math.round(bytes / 1e5) / 10;
    result.errors = [...app.errors, ...errors].slice(0, 6);
    // Kept drawing (more than the first moments), a picture rather than one flat colour, and a
    // different one with the head turned. In AR most of the picture is the room, so little is asked.
    const ar = result.mode === 'immersive-ar';
    result.ok = result.started && !result.ended && (result.frames ?? 0) >= 100 && result.left && (ar || (result.spread > 3 && result.turns > 0.5));
    await app.close().catch(() => {});
    return result;
}

const queue = [...entries], results = [];
await Promise.all(Array.from({ length: Math.min(lanes, queue.length) }, async () => {
    for (let entry = queue.shift(); entry; entry = queue.shift()) {
        const limit = new Promise((resolve) => setTimeout(() => resolve({ id: entry.id, ok: false, notes: ['over three minutes'] }), 180000).unref());
        let result = await Promise.race([check(entry), limit]);
        // Other people's servers have slow moments: one more look before saying it doesn't work.
        if (!result.ok && !entry.retried) { entry.retried = true; queue.push(entry); console.log(`again ${entry.id}`); continue; }
        results.push(result);
        console.log(`${result.ok ? 'ok  ' : 'FAIL'} ${JSON.stringify(result)}`);
    }
}));
await browser.close().catch(() => {});
results.sort((a, b) => a.id.localeCompare(b.id));
writeFileSync(join(out, 'results.json'), JSON.stringify(results, null, 1));
const failed = results.filter((r) => !r.ok);
const table = ['| Experience | Result | Start (s) | Frames | Download (MB) | Notes |', '| --- | --- | --- | --- | --- | --- |',
    ...results.map((r) => `| ${r.id} | ${r.ok ? 'works' : 'FAILED'} | ${r.seconds ?? ''} | ${r.frames ?? ''} | ${r.megabytes ?? ''} | ${[...(r.notes ?? []), ...(r.ok ? [] : r.errors ?? [])].join('; ').replace(/[|\n<>]/g, ' ').slice(0, 200)} |`)].join('\n');
if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, table + '\n');
console.log(`${results.length - failed.length} of ${results.length} work`);
process.exit(failed.length ? 1 : 0);
