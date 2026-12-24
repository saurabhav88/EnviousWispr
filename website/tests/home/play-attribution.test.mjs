import test from 'node:test';
import assert from 'node:assert/strict';
import {
  PLAY_LISTING,
  buildPlayTarget,
  buildStaticPlayUrl,
  classifyReferrerHost,
  resolveVisitAttribution,
} from '../../src/utils/play-attribution.js';

const ANDROID_LABEL_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;

function decodeReferrer(href) {
  const outer = new URL(href);
  assert.equal(outer.origin + outer.pathname, 'https://play.google.com/store/apps/details');
  assert.equal(outer.searchParams.get('id'), 'com.envi.wispr');
  const rawReferrer = outer.searchParams.get('referrer');
  assert.ok(rawReferrer, 'referrer parameter must be present');
  const inner = new URLSearchParams(rawReferrer);
  for (const [k, v] of inner.entries()) {
    assert.match(v, ANDROID_LABEL_RE, `${k}=${v} must match Android InstallReferral.LABEL`);
  }
  return Object.fromEntries(inner.entries());
}

test('ChatGPT utm_source without medium maps to chatgpt.com / ai and stamps button placement', () => {
  const attr = resolveVisitAttribution({ search: '?utm_source=chatgpt.com', referrer: '' });
  const { href, eventProps } = buildPlayTarget('android-hero', attr);
  assert.deepEqual(decodeReferrer(href), {
    utm_source: 'chatgpt.com',
    utm_medium: 'ai',
    utm_content: 'android-hero',
  });
  assert.deepEqual(eventProps, {
    attribution_source: 'chatgpt.com',
    attribution_medium: 'ai',
    attribution_content: 'android-hero',
    attribution_origin: 'utm',
  });
});

test('approved explicit UTM campaign is preserved alongside button placement', () => {
  const attr = resolveVisitAttribution({
    search:
      '?utm_source=youtube&utm_medium=social&utm_campaign=enviouswispr-202612-say-the-emoji-on-android&utm_content=550e8400-e29b-41d4-a716-446655440000',
  });
  const { href, eventProps } = buildPlayTarget('android-hero', attr);
  assert.deepEqual(decodeReferrer(href), {
    utm_source: 'youtube',
    utm_medium: 'social',
    utm_campaign: 'enviouswispr-202612-say-the-emoji-on-android',
    utm_content: 'android-hero',
  });
  assert.equal(eventProps.attribution_campaign, 'enviouswispr-202612-say-the-emoji-on-android');
  assert.equal(eventProps.attribution_content, 'android-hero');
});

test('two-page navigation preserves landing attribution from stored session state', () => {
  const landing = resolveVisitAttribution({
    search: '?utm_source=chatgpt.com',
    referrer: '',
  });
  const androidPage = resolveVisitAttribution({
    search: '',
    referrer: 'https://enviouswispr.com/',
    stored: landing,
  });
  const { href } = buildPlayTarget('android-hero', androidPage);
  assert.deepEqual(decodeReferrer(href), {
    utm_source: 'chatgpt.com',
    utm_medium: 'ai',
    utm_content: 'android-hero',
  });

  const googleLanding = resolveVisitAttribution({
    search: '',
    referrer: 'https://www.google.com/',
  });
  const secondPage = resolveVisitAttribution({
    search: '',
    referrer: 'https://enviouswispr.com/features/',
    stored: googleLanding,
  });
  assert.deepEqual(decodeReferrer(buildPlayTarget('android-closing', secondPage).href), {
    utm_source: 'google',
    utm_medium: 'organic',
    utm_content: 'android-closing',
  });
});

test('fresh external referrer overrides stale stored attribution', () => {
  const stored = resolveVisitAttribution({ search: '?utm_source=reddit&utm_medium=social' });
  const fresh = resolveVisitAttribution({
    search: '',
    referrer: 'https://www.bing.com/search?q=enviouswispr',
    stored,
  });
  assert.deepEqual(fresh, {
    source: 'bing',
    medium: 'organic',
    campaign: null,
    origin: 'referrer',
  });
});

test('AI assistants classify before search engines and own/unknown hosts behave safely', () => {
  assert.deepEqual(classifyReferrerHost('https://gemini.google.com/app'), {
    source: 'gemini.google.com',
    medium: 'ai',
  });
  assert.deepEqual(classifyReferrerHost('https://www.google.co.uk/'), {
    source: 'google',
    medium: 'organic',
  });
  assert.deepEqual(classifyReferrerHost('android-app://com.google.android.googlequicksearchbox'), {
    source: 'google',
    medium: 'organic',
  });
  assert.deepEqual(classifyReferrerHost('https://lm.facebook.com/'), {
    source: 'facebook',
    medium: 'social',
  });
  assert.deepEqual(classifyReferrerHost('https://www.reddit.com/r/macapps'), {
    source: 'reddit',
    medium: 'social',
  });
  assert.deepEqual(classifyReferrerHost('https://intranet.private.example/secret?id=123'), {
    source: 'other',
    medium: 'referral',
  });
  assert.equal(classifyReferrerHost('https://enviouswispr.com/blog/'), null);
  assert.equal(classifyReferrerHost('https://www.enviouswispr.com/'), null);
});

test('unapproved or identifier-shaped campaigns and sources are omitted safely', () => {
  const customerSlug = resolveVisitAttribution({
    search: '?utm_source=reddit&utm_medium=social&utm_campaign=enviouswispr-customer-482731',
  });
  assert.equal(customerSlug.campaign, null);
  assert.deepEqual(decodeReferrer(buildPlayTarget('hero', customerSlug).href), {
    utm_source: 'reddit',
    utm_medium: 'social',
    utm_content: 'hero',
  });

  const digitRunSlug = resolveVisitAttribution({
    search: '?utm_source=reddit&utm_medium=social&utm_campaign=enviouswispr-202612-customer-482731',
  });
  assert.equal(digitRunSlug.campaign, null);

  const uuidSourceAndCampaign = resolveVisitAttribution({
    search:
      '?utm_source=550e8400-e29b-41d4-a716-446655440000&utm_campaign=550e8400-e29b-41d4-a716-446655440000',
  });
  assert.equal(uuidSourceAndCampaign, null);

  const unknownSource = resolveVisitAttribution({
    search: '?utm_source=random-user-email-or-site.example&utm_medium=referral',
  });
  assert.equal(unknownSource, null);
});

test('all five historical >64-char EnviousWispr campaign aliases resolve to valid labels', () => {
  const aliases = [
    'enviouswispr-202609-enviouswispr-live-demo-free-open-source-dictation-for-mac-th',
    'enviouswispr-202611-enviouswispr-260-monthly-update-enviousmeet-learning-diction',
    'enviouswispr-202608-enviouswispr-walkthrough-free-private-dictation-for-mac-full',
    'enviouswispr-202608-os-enviouswispr-wispr-flow-but-free-open-source-mac-native-d',
    'enviouswispr-202608-benchmarked-the-three-local-dictation-cleanup-models-on-mac',
  ];
  for (const raw of aliases) {
    const attr = resolveVisitAttribution({
      search: `?utm_source=youtube&utm_medium=social&utm_campaign=${encodeURIComponent(raw)}`,
    });
    assert.ok(attr?.campaign, `alias missing for ${raw}`);
    assert.ok(attr.campaign.length <= 64, `alias too long: ${attr.campaign}`);
    assert.match(attr.campaign, ANDROID_LABEL_RE);
    assert.equal(decodeReferrer(buildPlayTarget('hero', attr).href).utm_campaign, attr.campaign);
  }
});

test('direct visits preserve the exact legacy website Play referrer tuple', () => {
  const staticUrl = buildStaticPlayUrl('android-hero');
  const { href, eventProps } = buildPlayTarget('android-hero', null);
  assert.equal(href, staticUrl);
  assert.equal(
    href,
    `${PLAY_LISTING}&referrer=${encodeURIComponent('utm_source=enviouswispr.com&utm_medium=website&utm_campaign=android-hero')}`,
  );
  assert.deepEqual(decodeReferrer(href), {
    utm_source: 'enviouswispr.com',
    utm_medium: 'website',
    utm_campaign: 'android-hero',
  });
  assert.deepEqual(eventProps, {
    attribution_source: 'enviouswispr.com',
    attribution_medium: 'website',
    attribution_campaign: 'android-hero',
    attribution_origin: 'direct',
  });
});

test('direct return visit in the same tab does not inherit previous campaign', () => {
  const previous = resolveVisitAttribution({ search: '?utm_source=reddit&utm_medium=social' });
  const directReturn = resolveVisitAttribution({
    search: '',
    referrer: '',
    stored: previous,
    isReload: false,
  });
  assert.equal(directReturn, null);

  const reload = resolveVisitAttribution({
    search: '',
    referrer: '',
    stored: previous,
    isReload: true,
  });
  assert.deepEqual(reload, previous);
});

test('direct campaign-only overlay attaches to valid stored attribution on same-site continuation', () => {
  const stored = { source: 'reddit', medium: 'social', campaign: null, origin: 'referrer' };
  const overlaid = resolveVisitAttribution({
    search: '?utm_campaign=enviouswispr-202612-say-the-emoji-on-android',
    referrer: 'https://enviouswispr.com/',
    stored,
  });
  assert.deepEqual(overlaid, {
    source: 'reddit',
    medium: 'social',
    campaign: 'enviouswispr-202612-say-the-emoji-on-android',
    origin: 'referrer',
  });
});
