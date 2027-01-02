// Makes the sharing picture of each comparison page: public/images/og/<slug>.jpg, 1200 x 630.
// Run it after you add or rename a comparison page: node scripts/compare-cards.mjs [slug ...]
// It needs Google Chrome and ffmpeg on this Mac. It puts no facts on the picture, so a picture cannot go out of date.
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const root = path.resolve(import.meta.dirname, '..');
const pub = path.join(root, 'public');
const data = path.join(root, 'src/data/versus');
const chrome = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
const file = (p) => `file://${pub}${p}`;
const art = (p) => `file://${root}/src/assets/${p}`;

const cards = fs.readdirSync(data).filter((f) => f.endsWith('.js')).flatMap((f) => {
  const text = fs.readFileSync(path.join(data, f), 'utf8');
  const m = text.match(/\brival:\s*\{\s*name:\s*'([^']+)',\s*mark:\s*'([^']+)'/);
  if (!m && /\brival:/.test(text)) throw new Error(`${f}: write rival as { name: '...', mark: '...' }`);
  return m ? [{ slug: f.replace('.js', ''), title: `EnviousWispr <i>or</i> ${m[1]}?`, sub: 'A fair look, side by side.', marks: [m[2]] }] : [];
});
const guides = [
  { slug: 'best-dictation-apps-for-mac', title: 'Dictation apps for Mac', sub: 'Which one fits you?', marks: ['wisprflow', 'handy', 'superwhisper', 'fluidvoice', 'macwhisper'] },
  { slug: 'best-dictation-apps-for-windows', title: 'Dictation apps for Windows', sub: 'Which one fits you?', marks: ['windows-voice-typing', 'wisprflow', 'handy', 'openwhispr', 'dragon'] },
  { slug: 'wisprflow-alternatives', title: 'Wispr Flow alternatives', sub: 'Which one fits you?', marks: ['handy', 'fluidvoice', 'juno', 'apple-dictation'] },
  { slug: 'best-offline-voice-to-text-android', title: 'Offline voice to text on Android', sub: 'Which one fits you?', marks: ['openwispr', 'futo-voice-input', 'gboard-voice-typing'] },
].map((g) => ({ ...g, marks: g.marks.map((slug) => cards.find((c) => c.slug === slug).marks[0]) }));

const html = ({ title, sub, marks }) => `<!doctype html><meta charset="utf-8"><style>
@font-face{font-family:J;src:url(${art('home/jakarta-600.woff2')});font-weight:600}
@font-face{font-family:J;src:url(${art('home/jakarta-500.woff2')});font-weight:500}
*{box-sizing:border-box;margin:0}
body{width:1200px;height:630px;overflow:hidden;font-family:J;color:#1b0f2e;text-align:center;background:linear-gradient(rgb(255 255 255/.34),rgb(255 255 255/.1) 80%),url(${art('features/dawn-landscape.png')}) 50% 100%/cover}
.row{display:flex;justify-content:center;align-items:center;gap:${marks.length > 1 ? 22 : 44}px;padding-top:56px}
.tile{width:${marks.length > 1 ? 132 : 188}px;aspect-ratio:1;border-radius:24%;display:grid;place-items:center;background:#fff;box-shadow:0 24px 50px rgb(40 14 84/.26),0 0 0 1px rgb(40 14 84/.06)}
.tile img{width:70%;height:70%;object-fit:contain;border-radius:20%}
.us{background:#17111f}
h1{font-size:${title.length > 34 ? 66 : 76}px;font-weight:600;letter-spacing:-.045em;line-height:1.1;margin-top:46px;white-space:nowrap}
h1 i{font-style:normal;font-weight:500;color:#6d3fc4}
p{font-size:34px;font-weight:500;letter-spacing:-.02em;margin-top:14px;color:#3d2b58}
</style><div class="row"><span class="tile us"><img src="${file('/favicon.svg')}"></span>${marks.map((m) => `<span class="tile"><img src="${file(m)}"></span>`).join('')}</div><h1>${title}</h1><p>${sub}</p>`;

const only = process.argv.slice(2);
const unknown = only.filter((slug) => ![...cards, ...guides].some((c) => c.slug === slug));
if (unknown.length) throw new Error(`No comparison page data for: ${unknown.join(', ')}`);
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'compare-cards-'));
for (const c of [...cards, ...guides].filter((x) => !only.length || only.includes(x.slug))) {
  const page = path.join(tmp, `${c.slug}.html`), png = path.join(tmp, `${c.slug}.png`), out = path.join(pub, 'images/og', `${c.slug}.jpg`);
  fs.writeFileSync(page, html(c));
  execFileSync(chrome, ['--headless=new', '--hide-scrollbars', '--allow-file-access-from-files', `--user-data-dir=${tmp}/chrome`, '--window-size=1200,630', '--force-device-scale-factor=1', `--screenshot=${png}`, `file://${page}`], { stdio: 'ignore' });
  execFileSync('ffmpeg', ['-nostdin', '-loglevel', 'error', '-y', '-i', png, '-q:v', '3', out]);
  console.log(c.slug, fs.statSync(out).size);
}
fs.rmSync(tmp, { recursive: true, force: true });
