// Client-side Google Play install-referrer attribution passthrough.
// Keeps the visitor's approved campaign UTMs or external referrer bucket across
// same-tab navigation so Play buttons do not overwrite acquisition origin with
// "enviouswispr.com/website/<placement>". Pure functions avoid DOM globals so
// node --test covers every branch directly.

export const PLAY_LISTING = 'https://play.google.com/store/apps/details?id=com.envi.wispr';
export const STORAGE_KEY = 'ew-play-attribution-v1';

const PLACEMENT_RE = /^[a-z0-9-]{1,40}$/;
// Matches Android's InstallReferral.LABEL contract (builds 315+).
const ANDROID_LABEL_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const HEX32_RE = /[0-9a-f]{32,}/i;
const KEY_PREFIX_RE = /(?:^|[^A-Za-z0-9_])(sk-|phc_|sntrys_|key_|AIza)[A-Za-z0-9_-]{16,}/i;
const EMAIL_RE = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/;
const CAMPAIGN_GRAMMAR_RE =
  /^enviouswispr-(?:20[2-9][0-9](?:0[1-9]|1[0-2])|evergreen)-([a-z0-9][a-z0-9-]*)$/;
const LONG_DIGIT_RUN_RE = /\d{6,}/;
const GOOGLE_SEARCH_HOST_RE = /^(?:(?:www|m|encrypted|news)\.)?google\.[a-z.]{2,}$/;

const APPROVED_SOURCES = new Set([
  'google',
  'bing',
  'duckduckgo',
  'kagi',
  'yahoo',
  'brave',
  'ecosia',
  'chatgpt.com',
  'openai.com',
  'perplexity.ai',
  'claude.ai',
  'gemini.google.com',
  'copilot.microsoft.com',
  'reddit',
  'youtube',
  'facebook',
  'instagram',
  'tiktok',
  'linkedin',
  'twitter',
  'x',
  'hackernews',
  'medium',
  'github',
  'producthunt',
  'discord',
  'newsletter',
  'alternativeto',
  'macupdate',
  'blog',
  'gbp',
  'enviouswispr.com',
  'share',
  'justinpot',
  'slashgear',
  'ifun.de',
  'apfeltalk',
  'other',
]);

const AI_SOURCES = new Set([
  'chatgpt.com',
  'openai.com',
  'perplexity.ai',
  'claude.ai',
  'gemini.google.com',
  'copilot.microsoft.com',
]);

const APPROVED_MEDIA = new Set([
  'organic',
  'social',
  'paid_social',
  'cpc',
  'referral',
  'email',
  'video',
  'ai',
  'local',
  'website',
  'newsletter',
]);

// Explicit aliases for live >64-char historical Mac campaigns so they fit
// Android's 64-char Play label limit without blind truncation.
const CAMPAIGN_ALIASES = Object.freeze({
  'enviouswispr-202609-enviouswispr-live-demo-free-open-source-dictation-for-mac-th':
    'enviouswispr-202609-live-demo',
  'enviouswispr-202611-enviouswispr-260-monthly-update-enviousmeet-learning-diction':
    'enviouswispr-202611-260-monthly-update',
  'enviouswispr-202608-enviouswispr-walkthrough-free-private-dictation-for-mac-full':
    'enviouswispr-202608-walkthrough',
  'enviouswispr-202608-os-enviouswispr-wispr-flow-but-free-open-source-mac-native-d':
    'enviouswispr-202608-reddit-wisprflow-free',
  'enviouswispr-202608-benchmarked-the-three-local-dictation-cleanup-models-on-mac':
    'enviouswispr-202608-reddit-cleanup-models',
});

function isSafeLabel(value) {
  return (
    typeof value === 'string' &&
    ANDROID_LABEL_RE.test(value) &&
    !UUID_RE.test(value) &&
    !HEX32_RE.test(value) &&
    !KEY_PREFIX_RE.test(value) &&
    !EMAIL_RE.test(value)
  );
}

function sanitizeSource(raw) {
  if (typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  if (!isSafeLabel(trimmed)) return null;
  return APPROVED_SOURCES.has(trimmed.toLowerCase()) ? trimmed : null;
}

function sanitizeMedium(raw) {
  if (typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  if (!isSafeLabel(trimmed)) return null;
  return APPROVED_MEDIA.has(trimmed.toLowerCase()) ? trimmed : null;
}

function sanitizeCampaign(raw) {
  if (typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  const lower = trimmed.toLowerCase();
  if (Object.hasOwn(CAMPAIGN_ALIASES, lower)) return CAMPAIGN_ALIASES[lower];
  if (trimmed.length > 64 || !isSafeLabel(trimmed)) return null;
  const match = CAMPAIGN_GRAMMAR_RE.exec(lower);
  if (!match || LONG_DIGIT_RUN_RE.test(match[1])) return null;
  return trimmed;
}

function sanitizePlacement(raw) {
  return typeof raw === 'string' && PLACEMENT_RE.test(raw) ? raw : 'unknown';
}

function matchesDomain(host, domain) {
  return host === domain || host.endsWith('.' + domain);
}

/**
 * Classifies an external document.referrer URL into a bounded { source, medium }
 * pair, checking AI assistants before search engines (so gemini.google.com
 * resolves to AI, not Google Search). Returns null for empty, invalid, or
 * own-host referrers.
 */
export function classifyReferrerHost(referrer, ownHost = 'enviouswispr.com') {
  if (!referrer || typeof referrer !== 'string') return null;
  let host;
  try {
    host = new URL(referrer).hostname.toLowerCase();
  } catch {
    return null;
  }
  if (!host) return null;
  const normalizedOwn = String(ownHost || '').toLowerCase();
  if (
    host === normalizedOwn ||
    host === 'enviouswispr.com' ||
    host === 'www.enviouswispr.com'
  ) {
    return null;
  }

  // AI assistants first so subdomains like gemini.google.com stay AI.
  if (matchesDomain(host, 'chatgpt.com') || matchesDomain(host, 'openai.com')) {
    return { source: 'chatgpt.com', medium: 'ai' };
  }
  if (matchesDomain(host, 'perplexity.ai')) {
    return { source: 'perplexity.ai', medium: 'ai' };
  }
  if (matchesDomain(host, 'claude.ai')) {
    return { source: 'claude.ai', medium: 'ai' };
  }
  if (matchesDomain(host, 'gemini.google.com')) {
    return { source: 'gemini.google.com', medium: 'ai' };
  }
  if (matchesDomain(host, 'copilot.microsoft.com')) {
    return { source: 'copilot.microsoft.com', medium: 'ai' };
  }

  // Search engines.
  if (
    GOOGLE_SEARCH_HOST_RE.test(host) ||
    host === 'com.google.android.googlequicksearchbox'
  ) {
    return { source: 'google', medium: 'organic' };
  }
  if (matchesDomain(host, 'bing.com')) return { source: 'bing', medium: 'organic' };
  if (matchesDomain(host, 'duckduckgo.com')) return { source: 'duckduckgo', medium: 'organic' };
  if (matchesDomain(host, 'kagi.com')) return { source: 'kagi', medium: 'organic' };
  if (matchesDomain(host, 'search.yahoo.com')) return { source: 'yahoo', medium: 'organic' };
  if (matchesDomain(host, 'search.brave.com')) return { source: 'brave', medium: 'organic' };
  if (matchesDomain(host, 'ecosia.org')) return { source: 'ecosia', medium: 'organic' };

  // Social channels matching connectors.yaml tokens.
  if (matchesDomain(host, 'reddit.com') || host === 'com.reddit.frontpage') {
    return { source: 'reddit', medium: 'social' };
  }
  if (matchesDomain(host, 'youtube.com') || matchesDomain(host, 'youtu.be')) {
    return { source: 'youtube', medium: 'social' };
  }
  if (matchesDomain(host, 'facebook.com') || matchesDomain(host, 'fb.com')) {
    return { source: 'facebook', medium: 'social' };
  }
  if (matchesDomain(host, 'instagram.com')) return { source: 'instagram', medium: 'social' };
  if (matchesDomain(host, 'tiktok.com')) return { source: 'tiktok', medium: 'social' };
  if (matchesDomain(host, 'linkedin.com') || matchesDomain(host, 'lnkd.in')) {
    return { source: 'linkedin', medium: 'social' };
  }
  if (
    matchesDomain(host, 'x.com') ||
    matchesDomain(host, 'twitter.com') ||
    host === 't.co'
  ) {
    return { source: 'twitter', medium: 'social' };
  }
  if (host === 'news.ycombinator.com') return { source: 'hackernews', medium: 'social' };

  // Known editorial and directory referrers.
  if (matchesDomain(host, 'medium.com')) return { source: 'medium', medium: 'referral' };
  if (matchesDomain(host, 'github.com')) return { source: 'github', medium: 'referral' };
  if (matchesDomain(host, 'alternativeto.net')) {
    return { source: 'alternativeto', medium: 'referral' };
  }
  if (matchesDomain(host, 'macupdate.com')) return { source: 'macupdate', medium: 'referral' };
  if (matchesDomain(host, 'slashgear.com')) return { source: 'slashgear', medium: 'referral' };
  if (matchesDomain(host, 'ifun.de')) return { source: 'ifun.de', medium: 'referral' };
  if (matchesDomain(host, 'apfeltalk.de')) return { source: 'apfeltalk', medium: 'referral' };

  return { source: 'other', medium: 'referral' };
}

export function validateStoredAttribution(raw) {
  if (!raw || typeof raw !== 'object') return null;
  const source = sanitizeSource(raw.source);
  const medium = sanitizeMedium(raw.medium);
  const origin = raw.origin === 'utm' || raw.origin === 'referrer' ? raw.origin : null;
  if (!source || !medium || !origin) return null;
  const campaign = raw.campaign ? sanitizeCampaign(raw.campaign) : null;
  return { source, medium, campaign, origin };
}

function isSameOriginHost(referrer, ownHost) {
  if (!referrer || typeof referrer !== 'string') return false;
  try {
    const host = new URL(referrer).hostname.toLowerCase();
    const normalizedOwn = String(ownHost || '').toLowerCase();
    return host === normalizedOwn || host === 'enviouswispr.com' || host === 'www.enviouswispr.com';
  } catch {
    return false;
  }
}

export function isSameSiteContinuation({ referrer = '', ownHost = 'enviouswispr.com', isReload = false } = {}) {
  return Boolean(isReload) || isSameOriginHost(referrer, ownHost);
}

/**
 * Resolves the active external attribution for a page visit.
 * Precedence:
 *   1. Recognized explicit utm_source in the URL query.
 *   2. Fresh external document.referrer.
 *   3. Valid stored sessionStorage attribution ONLY on same-origin navigation or reload
 *      (with optional campaign overlay), so a later direct visit in the same tab clears
 *      and never inherits a previous campaign.
 *   4. null (direct visit fallback).
 */
export function resolveVisitAttribution({
  search = '',
  referrer = '',
  ownHost = 'enviouswispr.com',
  stored = null,
  isReload = false,
} = {}) {
  const params = new URLSearchParams(search);
  const explicitSource = sanitizeSource(params.get('utm_source') || '');
  const explicitMedium = sanitizeMedium(params.get('utm_medium') || '');
  const explicitCampaign = sanitizeCampaign(params.get('utm_campaign') || '');

  if (explicitSource) {
    const medium =
      explicitMedium || (AI_SOURCES.has(explicitSource.toLowerCase()) ? 'ai' : 'referral');
    return { source: explicitSource, medium, campaign: explicitCampaign, origin: 'utm' };
  }

  const ref = classifyReferrerHost(referrer, ownHost);
  if (ref) {
    return { source: ref.source, medium: ref.medium, campaign: explicitCampaign, origin: 'referrer' };
  }

  if (isSameSiteContinuation({ referrer, ownHost, isReload })) {
    const prev = validateStoredAttribution(stored);
    if (prev) {
      return {
        source: prev.source,
        medium: prev.medium,
        campaign: explicitCampaign || prev.campaign,
        origin: prev.origin,
      };
    }
  }

  return null;
}

export function buildStaticPlayUrl(placement) {
  const safePlacement = sanitizePlacement(placement);
  const referrer = `utm_source=enviouswispr.com&utm_medium=website&utm_campaign=${safePlacement}`;
  return `${PLAY_LISTING}&referrer=${encodeURIComponent(referrer)}`;
}

/**
 * Builds both the Google Play href and matching PostHog android_store_clicked
 * properties from a single calculation so URL and event never diverge.
 */
export function buildPlayTarget(placement, attribution) {
  const safePlacement = sanitizePlacement(placement);
  const valid = validateStoredAttribution(attribution);
  const resolved = valid
    ? {
        source: valid.source,
        medium: valid.medium,
        campaign: valid.campaign,
        content: safePlacement,
        origin: valid.origin,
      }
    : {
        source: 'enviouswispr.com',
        medium: 'website',
        campaign: safePlacement,
        content: null,
        origin: 'direct',
      };

  const parts = [
    ['utm_source', resolved.source],
    ['utm_medium', resolved.medium],
  ];
  if (resolved.campaign) parts.push(['utm_campaign', resolved.campaign]);
  // Never echo untrusted URL utm_content; stamp the site's own button placement.
  if (resolved.content) parts.push(['utm_content', resolved.content]);

  const inner = parts.map(([k, v]) => `${k}=${encodeURIComponent(v)}`).join('&');
  return {
    href: `${PLAY_LISTING}&referrer=${encodeURIComponent(inner)}`,
    eventProps: {
      attribution_source: resolved.source,
      attribution_medium: resolved.medium,
      ...(resolved.campaign ? { attribution_campaign: resolved.campaign } : {}),
      ...(resolved.content ? { attribution_content: resolved.content } : {}),
      attribution_origin: resolved.origin,
    },
  };
}
