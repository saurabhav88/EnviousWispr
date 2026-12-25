// Content for /compare/futo-voice-input/. The page template owns layout; this file owns facts.
// Rival facts checked 2026-12-25 against voiceinput.futo.tech, gitlab.futo.org/alex/voiceinput
// (v2.1 (375), minSdk 24, LICENSE.md, README.md, app/src/main/res/values/strings.xml), and pay2.futo.org:
//   - FUTO Source First License 1.0 (non-commercial source-available, NOT open source)
//   - Free to download on Google Play (org.futo.voiceinput), F-Droid, and standalone APK (~70 MB)
//   - Requests a one-time license starting at $7 via FUTO Pay (also valid for FUTO Keyboard)
//   - Android 7.0+ (minSdk 24); Whisper (17 UI languages), Parakeet, asr4all
//   - Transcription-only with NO AI polishing
//   - Explicitly incompatible with Gboard and Samsung Keyboard per FUTO README and strings.xml
//   - Manual comma-separated Personal Dictionary on supported models; stores no dictation history
import { androidPaired } from '../cleanup-test.js';

export default {
  platform: 'android',
  rival: { name: 'FUTO Voice Input', mark: '/home/marks/futo-voice-input.png' },
  lead: 'Both run speech recognition offline on Android with no cloud audio upload. Compare EnviousWispr (keep Gboard or Samsung Keyboard, plus EG-1 Micro AI polish) with FUTO Voice Input (transcription-only, third-party keyboards).',
  answer:
    'Choose EnviousWispr if you want to keep Gboard or Samsung Keyboard, turn messy speech into polished writing with EG-1 Micro or S1-mini, and use Self-Learning Dictionary, Snippets, and History for free under GPLv3. Choose FUTO Voice Input if you already use FUTO Keyboard or HeliBoard, want F-Droid or Android 7 to 12 support, or prefer raw transcription.',
  rounds: [
    {
      id: 'polish',
      win: 'ours',
      row: 'Transcription only, no AI polish',
      head: 'Raw transcript with no AI rewrite',
      text: 'FUTO Voice Input runs Whisper, Parakeet, or asr4all speech models on your phone and outputs the transcript directly without an AI cleanup or rewrite step.',
      visual: {
        alt: 'FUTO Voice Input outputs raw dictated text without AI cleanup of filler words or self-corrections.',
        stays: 'um, let’s do coffee at 2, actually 3',
        where: 'Transcription only, no AI polish',
        noPill: true,
      },
      why: `EnviousWispr removes filler words and adds on-device AI polish with EG-1 Micro (${androidPaired.englishPct}% English and ${androidPaired.otherLangsPct}% across ${androidPaired.otherLangsCount} other languages in our paired test of the Android models) or S1-mini, or your own cloud key.`,
    },
    {
      id: 'privacy',
      win: 'even',
      row: 'Stays on your phone',
      head: 'Offline speech, no data stored',
      text: 'Speech recognition runs offline on your phone with no account, no ads, and no stored dictation history.',
      visual: {
        alt: 'A spoken sentence is transcribed offline on the phone with Wi-Fi off.',
        app: 'FUTO Voice Input',
      },
      why: 'Both keep audio strictly on your phone. FUTO stores zero history and uses no analytics; EnviousWispr saves searchable History on-device and sends limited anonymous usage/crash reports with audio and words excluded.',
    },
    {
      id: 'price',
      win: 'ours',
      row: 'Free to try; asks for $7+ one-time license',
      why: 'FUTO Voice Input prompts for a one-time license starting at $7 after initial use (still usable without paying) and uses a non-commercial source-available license. EnviousWispr is free ($0) with no payment prompts and is open source under GPLv3.',
    },
    {
      id: 'devices',
      win: 'theirs',
      row: 'Android 7.0+ (incompatible with Gboard & Samsung)',
      head: 'Android 7.0+ on Play, F-Droid, and APK',
      text: 'Runs on Android 7.0 or later (v2.1) via Google Play, F-Droid, or standalone APK (~70 MB), though Gboard and Samsung Keyboard are explicitly incompatible.',
      visual: {
        devices: [['Android 7.0+', 'phone'], ['F-Droid & APK', 'phone']],
      },
      why: 'FUTO Voice Input supports older Android 7 to 12 devices and F-Droid distribution. EnviousWispr requires Android 13+ with 6 GB+ RAM, while working beside Gboard and Samsung Keyboard.',
    },
    {
      id: 'dictionary',
      win: 'ours',
      row: 'Manual comma-separated list on some models',
      head: 'Manual list on supported models',
      text: 'Supported models let you type custom words as a comma-separated Personal Dictionary list. It does not learn from your edits or expand spoken shortcuts.',
      visual: {
        alt: 'FUTO Voice Input Personal Dictionary where custom words are entered as a comma-separated list.',
        app: 'Personal Dictionary',
        list: ['TensorFlow', 'FUTO'],
        note: 'Manual list on supported models.',
      },
      why: 'EnviousWispr adds Self-Learning Dictionary (picks up spelling edits automatically), Contacts import, mishearing aliases, and spoken Snippets across every supported phone.',
    },
    {
      id: 'setup',
      win: 'ours',
      row: 'Requires compatible keyboard (not Gboard/Samsung)',
      head: 'Replaces keyboard voice button on compatible keyboards',
      text: 'Works with compatible keyboards like FUTO Keyboard, HeliBoard, or FlorisBoard without Accessibility access (FUTO Keyboard users must enable Disable built-in voice input in its settings). Incompatible with Gboard and Samsung Keyboard.',
      visual: {
        alt: 'FUTO Voice Input setup requires switching to a compatible keyboard, disabling built-in voice input if using FUTO Keyboard, and downloading a speech model.',
        app: 'FUTO Voice Input',
        steps: ['Switch from Gboard or Samsung (FUTO Keyboard: Disable built-in voice input)', 'Download Whisper or Parakeet', 'Tap keyboard mic key'],
      },
      why: 'FUTO skips Accessibility permission, but forces you off Gboard and Samsung Keyboard (and requires disabling FUTO Keyboard’s built-in voice input). EnviousWispr floats a bubble beside your existing keyboard and supports Samsung side-button launch.',
    },
  ],
  cost: {
    big: '$7+',
    per: 'Suggested one-time license (usable free)',
    facts: [
      ['Source license', 'FUTO Source First License 1.0 (non-commercial)'],
      ['Distribution', 'Google Play, F-Droid, or ~70 MB standalone APK'],
    ],
  },
  more: [
    ['Gboard & Samsung Keyboard', 'Keep Gboard, Samsung Keyboard, or any keyboard', 'Explicitly incompatible; requires a supported third-party keyboard'],
    ['AI polish', 'EG-1 Micro and S1-mini on device, or your cloud key', 'None (raw speech transcription only)'],
    ['App source license', 'Open source (GPLv3); EG-1 Micro under EG-1 Community Model License', 'Source-available, non-commercial (FUTO Source First License 1.0)'],
    ['Speech models', 'Parakeet Ultra (25 languages) and Cohere Small (14 languages)', 'Whisper (17 UI languages), Parakeet, and asr4all'],
    ['Past dictations', 'Searchable local History on your phone', 'No dictation history stored'],
    ['Spoken shortcuts', 'Snippets expand saved text and links from a spoken phrase', 'None'],
    ['Active direction', 'Actively updated on Google Play and GitHub', 'FUTO notes development shifted mainly to FUTO Keyboard'],
  ],
  faqs: [
    { q: 'Does FUTO Voice Input work with Gboard or Samsung Keyboard?', a: 'No. FUTO’s own README and app dialogs state that Gboard and Samsung Keyboard are incompatible because they only use their built-in voice engines. EnviousWispr floats beside your keyboard, so you keep Gboard, Samsung Keyboard, or any keyboard you like.' },
    { q: 'Does FUTO Voice Input include AI cleanup like EnviousWispr?', a: 'No. FUTO Voice Input outputs raw speech recognition from Whisper, Parakeet, or asr4all with no AI polishing. EnviousWispr runs EG-1 Micro or S1-mini on your phone to remove filler words, fix punctuation, and follow self-corrections.' },
    { q: 'Is FUTO Voice Input open source?', a: 'No. Its source code is published under the FUTO Source First License 1.0, which is source-available for non-commercial use only. EnviousWispr’s Android and Mac apps are open source under GPLv3, while EG-1 Micro is free under the EG-1 Community Model License.' },
    { q: 'Is FUTO Voice Input free?', a: 'You can download and use it free, and the app asks for a one-time license starting at $7 (also sold online via FUTO Pay and valid for FUTO Keyboard). EnviousWispr is free with no payment prompts or paid tiers.' },
    { q: 'Which one works on older Android phones or F-Droid?', a: 'FUTO Voice Input supports Android 7.0 or later and is distributed on F-Droid, Google Play, and standalone APK. EnviousWispr is on Google Play and GitHub and requires Android 13 or later with at least 6 GB of memory.' },
    { q: 'Does either app upload my voice?', a: 'No. Both transcribe your voice on your phone offline. EnviousWispr sends text out only if you enable optional Cloud polish with your own API key; see [privacy on Android](/help/android-privacy/).' },
  ],
  sources: {
    checked: '25 December 2026',
    note: 'We checked these facts on 25 December 2026.',
    links: [
      ['FUTO Voice Input website', 'https://voiceinput.futo.tech/'],
      ['FUTO Voice Input GitLab', 'https://gitlab.futo.org/alex/voiceinput'],
      ['FUTO Source First License 1.0', 'https://gitlab.futo.org/alex/voiceinput/-/blob/master/LICENSE.md'],
      ['Google Play (org.futo.voiceinput)', 'https://play.google.com/store/apps/details?id=org.futo.voiceinput'],
      ['FUTO Pay ($7+ license)', 'https://pay2.futo.org/'],
      ['EnviousWispr for Android', '/android/'],
      ['Cleanup benchmarks', '/benchmarks/'],
    ],
  },
  related: [['OpenWispr', 'openwispr'], ['Gboard Voice Typing', 'gboard-voice-typing'], ['Best Android dictation apps', 'best-offline-voice-to-text-android'], ['Wispr Flow', 'wisprflow']],
};
