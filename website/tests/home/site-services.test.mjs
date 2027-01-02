import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';

const SRC_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../src');

test('SiteServices session replay masks reflected help-search status text', () => {
  const services = fs.readFileSync(path.join(SRC_DIR, 'components/SiteServices.astro'), 'utf8');
  const helpSearch = fs.readFileSync(path.join(SRC_DIR, 'components/HelpSearch.astro'), 'utf8');
  assert.match(helpSearch, /id="help-search-status"/);
  assert.match(services, /maskTextSelector:\s*['"][^'"]*#help-search-status[^'"]*['"]/);
});

test('SiteServices syncs attribution storage only inside PostHog loaded callback after opt-in check', async () => {
  const services = fs.readFileSync(path.join(SRC_DIR, 'components/SiteServices.astro'), 'utf8');
  const scriptMatch = services.match(/<script>([\s\S]*?)<\/script>/i);
  assert.ok(scriptMatch, 'SiteServices must contain a bundled script block');
  const body = scriptMatch[1].replace(/import\s*\{[\s\S]*?\}\s*from\s*'[^']+';/, '');
  const playAttr = await import('../../src/utils/play-attribution.js');

  function runScript({ search = '', referrer = '', storedInitial = null, isReload = false }) {
    const ops = [];
    const store = new Map();
    if (storedInitial !== null) store.set(playAttr.STORAGE_KEY, JSON.stringify(storedInitial));
    const link = { dataset: { playSource: 'android-hero' }, href: '' };
    const captured = [];
    const listeners = {};

    const documentObj = {
      referrer,
      createElement: () => ({}),
      getElementsByTagName: () => [{ parentNode: { insertBefore: () => {} } }],
      head: { appendChild: () => {} },
      querySelectorAll: () => [link],
      addEventListener: (ev, fn) => { listeners[ev] = fn; },
    };
    const context = {
      document: documentObj,
      setTimeout: () => {},
      location: { search, hostname: 'enviouswispr.com', pathname: '/android/' },
      addEventListener: () => {},
      removeEventListener: () => {},
      performance: { getEntriesByType: () => [{ type: isReload ? 'reload' : 'navigate' }] },
      sessionStorage: {
        getItem: (k) => { ops.push(['get', k]); return store.get(k) ?? null; },
        setItem: (k, v) => { ops.push(['set', k, v]); store.set(k, v); },
        removeItem: (k) => { ops.push(['remove', k]); store.delete(k); },
      },
      STORAGE_KEY: playAttr.STORAGE_KEY,
      isSameSiteContinuation: playAttr.isSameSiteContinuation,
      resolveVisitAttribution: playAttr.resolveVisitAttribution,
      buildPlayTarget: playAttr.buildPlayTarget,
    };
    context.window = context;
    vm.runInNewContext(body, context);
    const initCall = context.posthog._i[0];
    const loadedCb = initCall[1].loaded;
    context.posthog.capture = (name, props) => captured.push([name, props]);
    return { ops, store, link, loadedCb, listeners, captured };
  }

  // 1. Opted-out visitor on a campaign link: ZERO storage reads or writes before AND after loaded().
  const optedOut = runScript({
    search: '?utm_source=reddit&utm_medium=social',
    storedInitial: { source: 'google', medium: 'organic', campaign: null, origin: 'referrer' },
  });
  assert.deepEqual(optedOut.ops, [], 'must not touch sessionStorage before SDK loads');
  optedOut.loadedCb({ has_opted_out_capturing: () => true });
  assert.deepEqual(optedOut.ops, [], 'must not touch sessionStorage when opted out');
  assert.match(optedOut.link.href, /utm_source%3Dreddit/);

  // 2. Opted-in visitor on same-site continuation restores stored attribution.
  const cont = runScript({
    search: '',
    referrer: 'https://enviouswispr.com/',
    storedInitial: { source: 'chatgpt.com', medium: 'ai', campaign: null, origin: 'utm' },
  });
  assert.deepEqual(cont.ops, [], 'must not read storage before SDK loads');
  cont.loadedCb({ has_opted_out_capturing: () => false });
  assert.match(cont.link.href, /utm_source%3Dchatgpt\.com/);
  assert.match(cont.link.href, /utm_medium%3Dai/);

  // 3. Opted-in direct return visit clears stale campaign instead of reusing it.
  const direct = runScript({
    search: '',
    referrer: '',
    storedInitial: { source: 'reddit', medium: 'social', campaign: null, origin: 'utm' },
  });
  direct.loadedCb({ has_opted_out_capturing: () => false });
  assert.match(direct.link.href, /utm_source%3Denviouswispr\.com/);
  assert.equal(direct.store.has(playAttr.STORAGE_KEY), false);
});
