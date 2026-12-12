// Browsertest van de web-build: opent de app als iPhone (WebKit) en als
// desktop-Chrome, uploadt een foto, laat schilderen en exporteert een SVG.
// Gebruik: node ci/smoke_test.mjs <url> <uitvoermap>
import { chromium, webkit, devices } from 'playwright';
import fs from 'node:fs';
import path from 'node:path';

const [url, outDir] = process.argv.slice(2);
fs.mkdirSync(outDir, { recursive: true });
const photo = path.resolve('ci/test_photo.jpg');
const report = [];
let failed = false;

async function swipe(page, x, y1, y2) {
  await page.evaluate(async ([x, y1, y2]) => {
    const target = document.querySelector('flutter-view') || document.body;
    const fire = (type, y) => target.dispatchEvent(new PointerEvent(type, {
      pointerId: 7, pointerType: 'touch', isPrimary: true, bubbles: true,
      cancelable: true, composed: true, clientX: x, clientY: y,
      buttons: type === 'pointerup' ? 0 : 1, pressure: type === 'pointerup' ? 0 : 0.5,
    }));
    const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
    fire('pointerdown', y1);
    const steps = 14;
    for (let i = 1; i <= steps; i++) { await sleep(16); fire('pointermove', y1 + (y2 - y1) * i / steps); }
    await sleep(16);
    fire('pointerup', y2);
  }, [x, y1, y2]);
}

// Drag a finger along a list of points (touch pointer events).
async function drag(page, pts) {
  await page.evaluate(async (pts) => {
    const target = document.querySelector('flutter-view') || document.body;
    const fire = (type, [x, y]) => target.dispatchEvent(new PointerEvent(type, {
      pointerId: 9, pointerType: 'touch', isPrimary: true, bubbles: true,
      cancelable: true, composed: true, clientX: x, clientY: y,
      buttons: type === 'pointerup' ? 0 : 1, pressure: type === 'pointerup' ? 0 : 0.5,
    }));
    const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
    fire('pointerdown', pts[0]);
    for (let i = 1; i < pts.length; i++) {
      const [ax, ay] = pts[i - 1], [bx, by] = pts[i];
      for (let k = 1; k <= 4; k++) {
        await sleep(12);
        fire('pointermove', [ax + (bx - ax) * k / 4, ay + (by - ay) * k / 4]);
      }
    }
    await sleep(16);
    fire('pointerup', pts[pts.length - 1]);
  }, pts);
}

// The pet tab: pick the dog photo, loop around it, tap nose and eyes,
// wait for the drawing and export it as SVG.
async function petFlow(page, vp, shot, notes) {
  const navH = 64, bar = 56;
  await page.mouse.click(vp.width * 0.75, vp.height - navH / 2);
  await page.waitForTimeout(1500);
  const isNarrow = vp.width < 900;
  const bodyH = vp.height - navH - bar;
  const areaW = isNarrow ? vp.width : vp.width - 340;
  const [chooser] = await Promise.all([
    page.waitForEvent('filechooser', { timeout: 15000 }),
    page.mouse.click(areaW / 2, bar + (isNarrow ? bodyH * 0.45 : bodyH) / 2),
  ]);
  await chooser.setFiles(path.resolve('ci/test_dog.jpg'));
  await page.waitForTimeout(2500);
  await shot('6-huisdier-foto');
  // where the photo sits (see PetPage layout)
  const aspect = 675 / 900;
  const areaH = isNarrow ? Math.min(bodyH * 0.68, (vp.width - 32) / aspect + 32) : bodyH;
  const aw = areaW - 32, ah = areaH - 32;
  const pw = aw / ah > aspect ? ah * aspect : aw;
  const ph = pw / aspect;
  const x0 = 16 + (aw - pw) / 2, y0 = bar + 16 + (ah - ph) / 2;
  const at = (u, v) => [x0 + u * pw, y0 + v * ph];
  const loop = [
    0.311, 0.389, 0.37, 0.361, 0.489, 0.367, 0.533, 0.422, 0.563, 0.489,
    0.563, 0.556, 0.533, 0.622, 0.533, 0.767, 0.474, 0.778, 0.4, 0.794,
    0.348, 0.778, 0.341, 0.622, 0.319, 0.556, 0.319, 0.467, 0.311, 0.389,
  ];
  const pts = [];
  for (let i = 0; i < loop.length; i += 2) pts.push(at(loop[i], loop[i + 1]));
  await drag(page, pts);
  await page.waitForTimeout(800);
  await shot('7-huisdier-lus');
  for (const [u, v] of [[0.422, 0.433], [0.376, 0.413], [0.447, 0.402]]) {
    const [x, y] = at(u, v);
    await page.mouse.click(x, y);
    await page.waitForTimeout(500);
  }
  await page.waitForTimeout(12000);
  await shot('8-huisdier-tekening');
  const [download] = await Promise.all([
    page.waitForEvent('download', { timeout: 60000 }),
    page.mouse.click(vp.width - 8 - 24 - 48, 28),
  ]);
  const name = download.suggestedFilename();
  const svgPath = path.join(outDir, `${shot.prefix}-huisdier.svg`);
  await download.saveAs(svgPath);
  const svg = fs.readFileSync(svgPath, 'utf8');
  if (!svg.includes('<svg')) throw new Error('huisdier-download is geen svg');
  notes.push(`huisdier ${name} ${svg.split('<path').length - 1} lijnstukken`);
}

async function run(name, browserType, contextOpts) {
  const browser = await browserType.launch();
  const context = await browser.newContext({ ...contextOpts, acceptDownloads: true });
  const page = await context.newPage();
  const logs = [];
  page.on('console', (m) => logs.push(`[${m.type()}] ${m.text()}`));
  page.on('pageerror', (e) => logs.push(`[pageerror] ${e.message}`));
  const shot = (s) => page.screenshot({ path: path.join(outDir, `${name}-${s}.png`) });
  const vp = page.viewportSize();
  const result = { name, ok: false, notes: [] };
  try {
    await page.goto(url, { waitUntil: 'load' });
    // wait until Flutter has rendered its view
    await page.waitForSelector('flutter-view, flt-glass-pane', { timeout: 60000 });
    await page.waitForTimeout(4000);
    await shot('1-start');

    // tap the empty state in the centre of the canvas area
    const isNarrow = vp.width < 900;
    const canvasH = isNarrow ? (vp.height - 56) * 0.45 : vp.height - 56;
    const canvasW = isNarrow ? vp.width : vp.width - 340;
    const [chooser] = await Promise.all([
      page.waitForEvent('filechooser', { timeout: 15000 }),
      page.mouse.click(canvasW / 2, 56 + canvasH / 2),
    ]);
    await chooser.setFiles(photo);
    result.notes.push('foto gekozen');

    await page.waitForTimeout(3000);
    await shot('2-bezig');
    await page.waitForTimeout(9000);
    await shot('3-halverwege');
    await page.waitForTimeout(12000);
    await shot('4-klaar');

    if (isNarrow) {
      // touch swipe up over the settings panel (real touch pointer events)
      await swipe(page, vp.width / 2, vp.height - 60, vp.height - 360);
      await page.waitForTimeout(1200);
      await shot('5-geveegd');
      await swipe(page, vp.width / 2, 140, 40);
      await page.waitForTimeout(600);
    }

    // SVG export: first icon in the app bar (right side: [svg][png][8px])
    const [download] = await Promise.all([
      page.waitForEvent('download', { timeout: 60000 }),
      page.mouse.click(vp.width - 8 - 24 - 48, 28),
    ]);
    const svgPath = path.join(outDir, `${name}-export.svg`);
    await download.saveAs(svgPath);
    const size = fs.statSync(svgPath).size;
    const head = fs.readFileSync(svgPath, 'utf8').slice(0, 200);
    result.notes.push(`svg ${download.suggestedFilename()} ${(size / 1e6).toFixed(1)} MB`);
    if (!head.includes('<svg')) throw new Error('download is geen svg');
    // keep repo small: only keep the first 300 KB of the svg as a sample
    if (size > 300000) fs.truncateSync(svgPath, 300000);
    shot.prefix = name;
    await petFlow(page, vp, shot, result.notes);
    result.ok = true;
  } catch (e) {
    result.notes.push(`FOUT: ${e.message}`);
    await shot('fout').catch(() => {});
    failed = true;
  }
  fs.writeFileSync(path.join(outDir, `${name}-console.txt`), logs.join('\n'));
  const errs = logs.filter((l) => /error|exception/i.test(l));
  if (errs.length) result.notes.push(`console-fouten: ${errs.slice(0, 5).join(' | ')}`);
  report.push(result);
  await browser.close();
}

await run('iphone', webkit, devices['iPhone 13']);
await run('desktop', chromium, { viewport: { width: 1280, height: 800 } });

const text = report
  .map((r) => `${r.ok ? 'OK ' : 'FOUT'} ${r.name}: ${r.notes.join('; ')}`)
  .join('\n');
fs.writeFileSync(path.join(outDir, 'rapport.txt'), text + '\n');
console.log(text);
console.log(`::${failed ? 'error' : 'notice'} title=Browsertest::${text.replace(/\n/g, '%0A')}`);
process.exit(failed ? 1 : 0);
