import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { getLivePlatforms, getPlatformSchemaRefs, PLATFORMS } from '../../src/data/platforms.js';
import { detectPlatform } from '../../src/scripts/home/devices.js';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const SRC = path.join(ROOT, 'src');

function readJson(rel) {
  return JSON.parse(fs.readFileSync(path.join(SRC, rel), 'utf8'));
}

function readText(rel) {
  return fs.readFileSync(path.join(SRC, rel), 'utf8');
}

test('platform registry gates iOS off while platforms.ios.isLive is false', () => {
  assert.equal(PLATFORMS.ios.isLive, false);
  assert.deepEqual(
    getLivePlatforms().map((p) => p.id),
    ['mac', 'windows', 'android'],
  );
  const refs = getPlatformSchemaRefs(['mac', 'windows', 'android']);
  assert.equal(refs.length, 3);
  assert.equal(refs.some((r) => /iOS|iPhone/i.test(r.name + r.operatingSystem)), false);
});

test('homepage data files have zero dashes and accurate platform tags', () => {
  for (const file of [
    'data/home/hood.json',
    'data/home/comparisons.json',
    'data/home/compatibleApps.json',
    'data/home/cases.json',
  ]) {
    const text = readText(file);
    assert.doesNotMatch(text, /[—–]/, `${file} must not contain em/en dashes`);
  }

  const hood = readJson('data/home/hood.json');
  for (const step of hood.steps) {
    assert.doesNotMatch(step.note, /\bon your Mac\b/i);
  }
  for (const lane of hood.lanes) {
    assert.doesNotMatch(lane.note, /\bon your Mac\b/i);
    for (const item of lane.items) {
      assert.equal(item.length, 2, `hood.json item "${item[0]}" must be a clean [name, detail] 2-tuple`);
    }
  }
  const localItems = hood.lanes.find((l) => l.tone === 'local')?.items ?? [];
  const s1 = localItems.find(([name]) => name === 'S1-mini');
  assert.ok(s1, 'S1-mini entry must exist in hood.json local lane');
  assert.match(s1[1], /Mac, Windows and Android/);
});

test('each role highlights one distinct feature and links to its own page', () => {
  const roles = readJson('data/home/cases.json');
  assert.equal(roles.length, 9);
  assert.equal(new Set(roles.map(role => role.feature.toLowerCase())).size, roles.length);
  assert.equal(new Set(roles.map(role => role.href.split('#')[0])).size, roles.length);
  for (const role of roles) {
    assert.ok(role.need.trim() && role.feature.trim(), role.name);
    assert.match(role.href, /^\/[^/]/);
  }
});

test('homepage components uphold privacy wording, live 3-section parity, #download anchor, and SEO budgets', () => {
  const indexAstro = readText('pages/index.astro');
  const titleMatch = indexAstro.match(/const title = '([^']+)';/);
  const descMatch = indexAstro.match(/const description =\s*'([^']+)';/);
  assert.ok(titleMatch, 'title constant must exist in index.astro');
  assert.ok(descMatch, 'description constant must exist in index.astro');
  assert.equal(titleMatch[1], 'EnviousWispr: Free Dictation App for Mac, Windows and Android');
  assert.ok(descMatch[1].length >= 145 && descMatch[1].length <= 155, `desc length ${descMatch[1].length}`);
  assert.match(indexAstro, /<DevicesShowcase\s*\/>/);
  assert.match(indexAstro, /<Workflow\s*\/>/);
  assert.match(indexAstro, /href="\/models\/"/);
  assert.doesNotMatch(indexAstro, /<SpeechVizBloom|<Providers|home\/review\.js/);
  const guide = readText('pages/models.astro');
  assert.match(guide, /models.map/);
  assert.match(guide, /<Providers\s*\/>/);
  const cleanup = readText('components/home/Cleanup.astro');
  assert.ok(cleanup.includes('href="/models/#providers"'));
  assert.ok(cleanup.includes('href="/benchmarks/"'));
  assert.doesNotMatch(cleanup + readText('scripts/home/email-demo.js'), /<dialog|showModal/);
  assert.doesNotMatch(indexAstro, /DesktopSuite|HowItWorks|PlatformDoors|PlatformCardsNative|SpeechEngines|HeroArtPreload/);

  assert.equal(fs.existsSync(path.join(SRC, 'components/home/DesktopSuite.astro')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'styles/home/desktop-suite.css')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'components/home/HowItWorks.astro')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'styles/home/how-it-works.css')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'components/home/PlatformDoors.astro')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'components/home/SpeechEngines.astro')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'components/home/HeroArtPreload.astro')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'styles/home/platforms.css')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'styles/home/engines.css')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'scripts/home/engines.js')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'data/home/engines.json')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'pages/craft-concepts.astro')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'scripts/home/cleanup.js')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'data/home/polish.json')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'components/craft/PlatformStage.astro')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'components/craft/PlatformCardsNative.astro')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'scripts/home/hero.js')), false);
  assert.equal(fs.existsSync(path.join(SRC, 'data/home/hero.json')), false);

  const themeJs = readText('scripts/home/theme.js');
  assert.match(themeJs, /const theme = override \|\| \(system\.matches \? 'dark' : 'light'\)/);
  assert.match(themeJs, /#0d0b12/);
  assert.match(themeJs, /#f8f5ff/);

  const heroAstro = readText('components/home/Hero.astro');
  assert.match(heroAstro, /id="hero-atmosphere-canvas"/);
  const landscape = readText('components/home/Landscape.astro');
  assert.match(landscape, /dawn-landscape\.png/);
  assert.match(landscape, /twilight-landscape\.png/);
  assert.ok(heroAstro.includes('href="/downloads/?from=hero"'));
  assert.doesNotMatch(heroAstro, /<details|<dialog/);
  assert.match(heroAstro, /value: 'Free'/);
  assert.match(heroAstro, /value: 'Open source'/);
  assert.match(heroAstro, /value: 'Private'/);
  assert.match(heroAstro, /value: 'Fast'/);
  assert.doesNotMatch(heroAstro, /hero-theater|heroArt|96\.8%/);
  assert.doesNotMatch(heroAstro, /[—–]/);

  const cleanupAstro = readText('components/home/Cleanup.astro');
  assert.match(cleanupAstro, /On your device/);
  assert.doesNotMatch(cleanupAstro, /On your Mac/);

  const workflowAstro = readText('components/home/Workflow.astro');
  assert.match(workflowAstro, /id="hood"/);
  assert.match(workflowAstro, /Your audio stays on your device\./);
  assert.match(workflowAstro, /href="\/why-offline\/"/);
  assert.doesNotMatch(workflowAstro, /nothing leaves your device/i);
  assert.doesNotMatch(workflowAstro, /\byour Mac\b/i);

  const devicesAstro = readText('components/home/DevicesShowcase.astro');
  assert.match(devicesAstro, /id="devices"/);
  assert.match(devicesAstro, /On every device <span>you write on<\/span>/);
  assert.match(devicesAstro, /Select a screen to see dictation in action\./);
  assert.match(devicesAstro, /dawn-landscape\.png/);
  assert.match(devicesAstro, /twilight-landscape\.png/);
  assert.match(devicesAstro, /ios-keyboard-light\.png/);
  assert.match(devicesAstro, /ios-keyboard-dark\.png/);
  assert.match(devicesAstro, /<span>iPhone<\/span>\s*<small>Soon<\/small>/);
  assert.match(devicesAstro, /Compare features/);
  assert.doesNotMatch(devicesAstro, /\/iphone\//);
  assert.doesNotMatch(devicesAstro, /[—–]/);

  const devicesJs = readText('scripts/home/devices.js');
  assert.doesNotMatch(devicesAstro + devicesJs, /<dialog|showModal/);
  assert.ok(devicesAstro.includes('href="/platforms/"'));
  assert.ok(devicesAstro.includes('href="/speech-to-text-mac/"'));
  assert.doesNotMatch(devicesJs, /OneNote/i);
  assert.doesNotMatch(devicesJs, /\/iphone\//);
  assert.doesNotMatch(devicesJs, /[—–]/);

  const appsList = readJson('data/home/compatibleApps.json');
  assert.ok(appsList.length > 100);
  assert.equal(appsList.length % 20, 0, 'Every view has 20 keys');
  assert.equal(new Set(appsList.map(app => app.slug)).size, appsList.length);
  assert.equal(new Set(appsList.map(app => app.name.toLowerCase())).size, appsList.length);
  const tiles = appsList.map(app => app.tile).filter(Number.isInteger);
  assert.equal(new Set(tiles).size, tiles.length);
  assert.ok(tiles.every(tile => tile >= 0 && tile < 100));
  for (const app of appsList) {
    assert.ok(app.sample && app.sample.length > 5, `${app.slug} must include a sample sentence`);
  }
  const appsAstro = readText('components/home/CompatibleApps.astro');
  assert.match(appsAstro, /id="apps"/);
  assert.match(appsAstro, /Works where you write/);
  assert.match(appsAstro, /class="keybed"/);
  assert.match(appsAstro, /class="space"/);
  assert.match(appsAstro, /aria-label="Next app example"/);
  assert.doesNotMatch(appsAstro, /aria-pressed|app-tip/);
  assert.match(appsAstro, /\/app-logos\/\$\{app\.slug\}\.svg/);
  assert.doesNotMatch(appsAstro, /data:image\//);
  assert.doesNotMatch(appsAstro, /dock-demo|preview-tools/);
  assert.doesNotMatch(appsAstro, /[—–]/);

  const downloadsAstro = readText('pages/downloads.astro');
  assert.match(downloadsAstro, /<DownloadsPreview\s+id="downloads-hub"\s+headingLevel="h1"\s+anchorPrefix=""\s*\/>/);
  assert.match(downloadsAstro, /motionControl/);
  const featureShellAstro = readText('layouts/FeatureShell.astro');
  assert.match(featureShellAstro, /motionControl=\{motionControl\}/);
  const downloadsPreviewAstro = readText('components/craft/DownloadsPreview.astro');
  assert.doesNotMatch(downloadsPreviewAstro, /[—–]/);

  const providersAstro = readText('components/home/Providers.astro');
  assert.match(providersAstro, /id="providers"/);
  assert.match(providersAstro, /<Logo\b/);
  assert.doesNotMatch(providersAstro, /model-platform-pill/);
  assert.doesNotMatch(providersAstro, /\byour Mac\b/i);

  const downloadAstro = readText('components/home/Download.astro');
  assert.match(downloadAstro, /id="download"/);
  assert.match(downloadAstro, /<Landscape/);
  assert.match(downloadAstro, /<Logo\b/);
  assert.doesNotMatch(downloadAstro, /[—–]/);

  const structuredAstro = readText('components/home/StructuredData.astro');
  assert.match(structuredAstro, /getPlatformSchemaRefs\(\['mac', 'windows', 'android'\]\)/);
  assert.doesNotMatch(structuredAstro, /IOS_APP/);
});

test('devices showcase detects visitor platform from client hints, user agent, and iOS desktop mode', () => {
  assert.equal(
    detectPlatform({ userAgentData: { platform: 'Windows' }, userAgent: 'Mozilla/5.0' }),
    'windows',
  );
  assert.equal(
    detectPlatform({
      userAgent: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/140.0.0.0',
      platform: 'Win32',
    }),
    'windows',
  );
  assert.equal(
    detectPlatform({
      userAgent: 'Mozilla/5.0 (Linux; Android 15; Pixel 9) AppleWebKit/537.36 Chrome/140.0.0.0 Mobile',
    }),
    'android',
  );
  assert.equal(
    detectPlatform({
      userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 19_0 like Mac OS X) AppleWebKit/605.1.15',
      maxTouchPoints: 5,
    }),
    'ios',
  );
  assert.equal(
    detectPlatform({
      userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15',
      maxTouchPoints: 5,
    }),
    'ios',
  );
  assert.equal(
    detectPlatform({
      userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36',
      platform: 'MacIntel',
      maxTouchPoints: 0,
    }),
    'mac',
  );
  assert.equal(
    detectPlatform({
      userAgent: 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36',
      platform: 'Linux x86_64',
    }),
    'mac',
  );
});
