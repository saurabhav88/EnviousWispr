// Shared platform registry for live release status, system requirements,
// download targets, and schema references across the website.
import { APP_REF, WINDOWS_APP_REF, ANDROID_APP_REF } from './entities.js';

export const PLATFORMS = {
  mac: {
    id: 'mac',
    name: 'Mac',
    osLabel: 'macOS',
    shortRequirement: 'macOS 14+',
    requirement: 'macOS 14+ · Apple Silicon',
    isLive: true,
    pageHref: '/',
    downloadHref: '/download?source=onsite',
    ctaLabel: 'Download for Mac',
    schemaRef: APP_REF,
  },
  windows: {
    id: 'windows',
    name: 'Windows',
    osLabel: 'Windows',
    shortRequirement: 'Windows 11',
    requirement: 'Windows 11 · 64-bit Intel or AMD',
    isLive: true,
    pageHref: '/windows/',
    downloadHref: '/windows/download?source=onsite',
    ctaLabel: 'Download for Windows',
    schemaRef: WINDOWS_APP_REF,
  },
  android: {
    id: 'android',
    name: 'Android',
    osLabel: 'Android',
    shortRequirement: 'Android 13+',
    requirement: 'Android 13+ · 64-bit · 6 GB memory or more',
    isLive: true,
    pageHref: '/android/',
    downloadHref: null,
    ctaLabel: 'Get it on Google Play',
    schemaRef: ANDROID_APP_REF,
  },
  ios: {
    id: 'ios',
    name: 'iPhone',
    osLabel: 'iOS',
    shortRequirement: null,
    requirement: null,
    isLive: false,
    pageHref: '/iphone/',
    downloadHref: null,
    ctaLabel: 'Download on the App Store',
    schemaRef: null,
  },
};

export const PLATFORM_ORDER = ['mac', 'windows', 'android', 'ios'];

export function getLivePlatforms() {
  return PLATFORM_ORDER.map((id) => PLATFORMS[id]).filter((p) => p.isLive);
}

export function getPlatform(id) {
  return PLATFORMS[id] ?? null;
}

export function getPlatformSchemaRefs(ids = null) {
  const list = ids ? ids.map((id) => PLATFORMS[id]).filter(Boolean) : PLATFORM_ORDER.map((id) => PLATFORMS[id]);
  return list.filter((p) => p.isLive && p.schemaRef).map((p) => p.schemaRef);
}
