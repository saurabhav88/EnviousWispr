// The two entities every page's JSON-LD talks about, defined once. Pages used to
// describe the publisher five different ways (name "Envious Labs" or "Envious Labs
// LLC", url enviouslabs.co or enviouswispr.com, sameAs on one page of 149). One
// stable @id per entity lets search engines and AI crawlers join them into one
// organisation and one app. The full Organization node, with address, contact and
// sameAs, is published on the homepage (components/home/StructuredData.astro).
export const SITE = 'https://enviouswispr.com';
export const ORG_ID = `${SITE}/#organization`;
export const APP_ID = `${SITE}/#app`;
export const ANDROID_APP_ID = `${SITE}/android/#app`;
export const WINDOWS_APP_ID = `${SITE}/windows/#app`;

/** The publisher, author or employer reference used on every page. */
export const ORG_REF = {
  '@type': 'Organization',
  '@id': ORG_ID,
  name: 'Envious Labs',
  url: 'https://enviouslabs.co',
  logo: { '@type': 'ImageObject', url: `${SITE}/favicon.svg` },
};

export const ORG_SAME_AS = [
  'https://x.com/EnviousLabs',
  'https://www.youtube.com/@EnviousLabs',
  'https://www.linkedin.com/company/envious-labs/',
  'https://github.com/Envious-Labs-LLC',
  'https://github.com/saurabhav88/EnviousWispr',
];

/** The app, as the subject of a feature or guide page. */
export const APP_REF = {
  '@type': 'SoftwareApplication',
  '@id': APP_ID,
  name: 'EnviousWispr',
  operatingSystem: 'macOS 14+',
  applicationCategory: 'ProductivityApplication',
  offers: { '@type': 'Offer', price: '0', priceCurrency: 'USD' },
};

export const WINDOWS_APP_REF = {
  '@type': 'SoftwareApplication',
  '@id': WINDOWS_APP_ID,
  name: 'EnviousWispr for Windows',
  operatingSystem: 'Windows 11',
  applicationCategory: 'ProductivityApplication',
  offers: { '@type': 'Offer', price: '0', priceCurrency: 'USD' },
};

export const ANDROID_APP_REF = {
  '@type': 'MobileApplication',
  '@id': ANDROID_APP_ID,
  name: 'EnviousWispr: Voice to Text',
  operatingSystem: 'Android 13+',
  applicationCategory: 'ProductivityApplication',
  offers: { '@type': 'Offer', price: '0', priceCurrency: 'USD' },
};

/**
 * EnviousWispr for Android (#4161, #4171), the full node: published on the homepage
 * beside the Mac app and on /android/, under one @id. Name, requirement and wording
 * follow the Play listing (EnviousWispr-Android docs/play-listing/store-listing.md).
 */
export const ANDROID_APP = {
  '@type': 'MobileApplication',
  '@id': ANDROID_APP_ID,
  name: 'EnviousWispr: Voice to Text',
  alternateName: 'EnviousWispr for Android',
  operatingSystem: 'Android 13+',
  applicationCategory: 'ProductivityApplication',
  description:
    'Free, open-source on-device dictation for Android with EG-1 Micro AI polish. Keep your own keyboard, speak, and drop finished text at your cursor. Your voice never leaves your phone.',
  url: `${SITE}/android/`,
  installUrl: 'https://play.google.com/store/apps/details?id=com.envi.wispr',
  isAccessibleForFree: true,
  license: 'https://github.com/Envious-Labs-LLC/EnviousWispr-Android/blob/main/LICENSE',
  featureList: [
    'On-device Parakeet Ultra (25 European languages) and Cohere Small (14 languages) speech recognition',
    'On-device AI polish with EG-1 Micro and S1-mini, or cloud polish under your own OpenAI, Claude, or Gemini key',
    'Keep your existing keyboard (Gboard, Samsung Keyboard, or any IME)',
    'Self-Learning Dictionary, Contacts import, custom words, and mishearing aliases',
    'Spoken Snippets and searchable local History',
    'Samsung side-button double-press and Quick Settings tile triggers',
  ],
  sameAs: [
    'https://play.google.com/store/apps/details?id=com.envi.wispr',
    'https://github.com/Envious-Labs-LLC/EnviousWispr-Android',
  ],
  offers: { '@type': 'Offer', price: '0', priceCurrency: 'USD' },
  author: ORG_REF,
  publisher: ORG_REF,
};

/** EnviousWispr for Windows, published on /windows/. */
export const WINDOWS_APP = {
  '@type': 'SoftwareApplication',
  '@id': WINDOWS_APP_ID,
  name: 'EnviousWispr for Windows',
  operatingSystem: 'Windows 11',
  applicationCategory: 'ProductivityApplication',
  description:
    'EnviousWispr for Mac, now on Windows 11: free, open-source dictation with on-device speech recognition and EG-1 AI polish. Hold a key, speak, and finished text lands where you type. Your voice never leaves your PC.',
  url: `${SITE}/windows/`,
  downloadUrl:
    'https://github.com/Envious-Labs-LLC/enviouswispr-windows/releases/latest/download/EnviousWispr-Setup.exe',
  isAccessibleForFree: true,
  license: 'https://github.com/Envious-Labs-LLC/enviouswispr-windows/blob/main/LICENSE',
  sameAs: ['https://github.com/Envious-Labs-LLC/enviouswispr-windows'],
  offers: { '@type': 'Offer', price: '0', priceCurrency: 'USD' },
  author: ORG_REF,
  publisher: ORG_REF,
};
