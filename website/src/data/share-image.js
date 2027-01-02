// Keep the canonical page URL stable. A preview build needs its own image
// origin so a shared preview does not fetch the previous production card.
const imageOrigin = process.env.CF_PAGES_BRANCH === 'android-uat'
  ? 'https://android-uat.enviouswispr.pages.dev'
  : 'https://enviouswispr.com';

export const shareImage = imageOrigin + '/og-image.png?v=mountains';
export const shareImageAlt = 'EnviousWispr. Free, private AI dictation for Mac, Windows, Android, and iOS.';
