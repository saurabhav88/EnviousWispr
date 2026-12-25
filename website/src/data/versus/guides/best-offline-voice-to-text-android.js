// Content for /compare/best-offline-voice-to-text-android/. Table cells and pictures come from each app's
// own file in src/data/versus/ (and ours-android.js for EnviousWispr), which names the source and check date.
import { androidPaired } from '../../cleanup-test.js';

export default {
  platform: 'android',
  h1: ['Best offline voice to text for Android:', 'pick by what you need.'],
  lead: 'Four offline Android dictation apps compared side by side on price, privacy, AI cleanup, and keyboard compatibility so you can pick the one that fits your phone and workflow.',
  tableTitle: 'Four Android dictation apps at a glance',
  source: 'best-android-hub',
  picks: [
    {
      slug: 'enviouswispr',
      id: 'best-free-ai-polish-android',
      need: 'Free AI polish + keep your keyboard',
      show: 'polish',
      short: 'Keep Gboard or Samsung Keyboard, dictate offline, and get EG-1 Micro AI polish with zero subscription.',
      head: 'You want clean, polished text without switching keyboards.',
      text: 'Tap the floating bubble beside Gboard, Samsung Keyboard, or any keyboard you like, or double-press your Samsung side button on a compatible phone. Parakeet Ultra and Cohere Small transcribe offline, EG-1 Micro or S1-mini polish your words, and [Self-Learning Dictionary](/android/) learns your names.',
      catch: 'Needs Android 13 or later, 64-bit ARM, and at least 6 GB of memory. Does not rewrite already-selected text by voice yet.',
    },
    {
      slug: 'openwispr',
      id: 'best-for-selection-rewrite-and-older-android',
      need: 'Rewrite selected text or Android 7 to 12',
      show: 'editing',
      short: 'Free, MIT-licensed offline dictation on Android 7.0+ with a text-selection Rewrite action.',
      head: 'You want to rewrite selected text or use an older phone.',
      text: 'OpenWispr runs Whisper and its Qwen3-0.6B OpenWispr Cleanup model on your phone with zero in-app analytics. In supported apps, you can open the text-selection menu and choose the OpenWispr action (editable fields replace the selection; read-only selections copy to your clipboard). It also runs on Android 7.0 and later.',
      catch: 'Its macOS app is a self-signed beta, and its Qwen3-0.6B cleanup model is not on our public cleanup benchmark.',
    },
    {
      slug: 'futo-voice-input',
      id: 'best-for-fdroid-and-open-keyboards',
      need: 'F-Droid or open-source keyboard mic',
      show: 'setup',
      short: 'Offline transcription on Android 7.0+ via F-Droid or Play, built for FUTO Keyboard and HeliBoard.',
      head: 'You already use FUTO Keyboard, HeliBoard, or FlorisBoard.',
      text: 'FUTO Voice Input integrates straight into compatible third-party keyboards through Android’s voice IME without needing Accessibility access (FUTO Keyboard users turn on Disable built-in voice input in its settings to use the standalone app). It distributes via Google Play, F-Droid, and standalone APK.',
      catch: 'Explicitly incompatible with Gboard and Samsung Keyboard, has no AI polishing, uses a non-commercial source-available license, and prompts for a $7+ one-time payment.',
    },
    {
      slug: 'gboard-voice-typing',
      id: 'best-built-in-android-keyboard-mic',
      need: 'Nothing extra to install',
      show: 'setup',
      short: 'The microphone already inside Google’s keyboard, with voice editing on recent Pixel phones.',
      head: 'You want a mic button built into Gboard.',
      text: 'If you already type with Gboard, tapping its microphone gives you instant dictation with zero extra setup. On Pixel 6 and later, advanced voice typing runs on-device for supported languages and lets you edit text by voice.',
      catch: 'Offline accuracy and advanced AI features vary widely by phone model, with Rambler and writing tools limited to select Pixel and Gemini devices.',
    },
  ],
  faqs: [
    { q: 'What is the best offline voice-to-text app for Android?', a: 'For polished writing beside your existing keyboard with zero subscription, choose EnviousWispr. For Android 7 to 12 or rewriting selected text, look at OpenWispr. If you use HeliBoard or FUTO Keyboard and want F-Droid, look at FUTO Voice Input.' },
    { q: 'Which offline Android dictation app works with Gboard and Samsung Keyboard?', a: 'EnviousWispr and OpenWispr both float beside your screen so you keep Gboard, Samsung Keyboard, or any keyboard you prefer. FUTO Voice Input is explicitly incompatible with both Gboard and Samsung Keyboard.' },
    { q: 'Do offline Android dictation apps include AI cleanup?', a: `EnviousWispr includes EG-1 Micro (92.4% on our public Mac cleanup test; ${androidPaired.englishPct}% English and ${androidPaired.otherLangsPct}% across ${androidPaired.otherLangsCount} other languages in our paired Android test) and S1-mini on your phone. OpenWispr includes Qwen3-0.6B cleanup. FUTO Voice Input is transcription-only with no AI polish.` },
    { q: 'Does EnviousWispr for Android upload my voice?', a: 'No. Speech recognition and local AI polish run on your phone. Text leaves only if you choose Cloud polish under your own API key. See [privacy on Android](/help/android-privacy/).' },
    { q: 'What phone specs does EnviousWispr for Android need?', a: 'Android 13 or later, 64-bit ARM, at least 6 GB of memory, and about 1.2 GB of free storage for the initial models. See [supported Android phones](/help/android-phone-requirements/).' },
  ],
  how: 'We compared four Android dictation options that can run speech recognition on the device. Facts come from each maker’s own documentation, repositories, and Google Play listings, checked on 25 December 2026. Envious Labs makes EnviousWispr.',
  related: [
    ['Gboard Voice Typing', '/compare/gboard-voice-typing/'],
    ['OpenWispr', '/compare/openwispr/'],
    ['FUTO Voice Input', '/compare/futo-voice-input/'],
    ['EnviousWispr for Android', '/android/'],
  ],
};
