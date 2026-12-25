// Content for /compare/openwispr/. The page template owns layout; this file owns facts.
// Distinct from /compare/openwhispr/ (OpenWhispr is a separate app).
// Rival facts checked 2026-12-25 against openwispr.dev, github.com/RohitAg13/openWispr (tag v1.11.0),
// and Google Play com.voicerewriter:
//   - Open source under MIT license (v1.11.0 released 2026-12-22)
//   - Android 7.0+ (minSdk 24) arm64 on Google Play (com.voicerewriter) and GitHub Releases APK
//   - macOS 13.3+ (Apple Silicon or Intel) beta via self-signed DMG on GitHub Releases
//   - On-device Whisper / Parakeet STT or cloud OpenAI-compatible STT
//   - Deterministic cleanup + OpenWispr Cleanup (Qwen3-0.6B GGUF) or cloud LLM (OpenAI/Anthropic/OpenRouter)
//   - PROCESS_TEXT selection Rewrite menu and clipboard voice rewrite on Android
//   - Local dictionary, Contacts matching, local history, zero in-app telemetry
import { androidPaired } from '../cleanup-test.js';

export default {
  platform: 'android',
  rival: { name: 'OpenWispr', mark: '/home/marks/openwispr.svg' },
  lead: 'Both run free, offline voice-to-text on Android with local AI cleanup and no account. Compare EnviousWispr and OpenWispr (by Rohit Agarwal) on EG-1 Micro vs Qwen3-0.6B polish, Snippets, selection rewrites, and device support.',
  answer:
    'Choose EnviousWispr if you want our benchmarked EG-1 Micro polish model, S1-mini tone and formatting controls, Cohere Small for 14 languages, spoken Snippets, and Samsung side-button launch. Choose OpenWispr if you want Android 7 to 12 support, text-selection rewrites, or zero in-app analytics.',
  rounds: [
    {
      id: 'polish',
      win: 'ours',
      row: 'Deterministic rules + Qwen3-0.6B or cloud',
      head: 'Qwen3-0.6B cleanup and local GGUFs',
      text: 'OpenWispr runs deterministic cleanup first, then polishes with its OpenWispr Cleanup model (Qwen3-0.6B GGUF) or another local GGUF via llama.cpp, or your cloud key.',
      visual: {
        alt: 'OpenWispr cleaning up a dictated message using OpenWispr Cleanup (Qwen3-0.6B) on the phone.',
        where: 'OpenWispr Cleanup (Qwen3-0.6B)',
        did: ['Filler', 'Correction'],
        picksTitle: 'You choose the AI',
        picks: ['Qwen3-0.6B', 'Local GGUF', 'OpenAI', 'Anthropic', 'OpenRouter'],
      },
      why: `EnviousWispr brings custom-trained EG-1 Micro (${androidPaired.englishPct}% English and ${androidPaired.otherLangsPct}% across ${androidPaired.otherLangsCount} other languages in our paired Android-model test; 92.4% on our Mac cleanup benchmark) plus S1-mini with Tone, Structure, and Context controls.`,
    },
    {
      id: 'privacy',
      win: 'even',
      row: 'On device or cloud; zero in-app analytics',
      head: 'Local pipeline, zero app telemetry',
      text: 'In local mode, speech and cleanup stay on your phone with zero analytics or tracking inside the app. Cloud STT and cloud LLM keys are opt-in in Settings.',
      visual: {
        alt: 'A spoken sentence is transcribed and cleaned inside the phone when local mode is selected, or routed via your own key.',
        app: 'OpenWispr',
        cloud: 'Your key',
        choices: ['On device', 'Cloud key'],
      },
      why: 'Both keep audio and text on your phone offline. OpenWispr has zero in-app analytics; EnviousWispr sends limited anonymous usage and crash diagnostics to PostHog and Sentry with audio and dictated words excluded.',
    },
    {
      id: 'price',
      win: 'even',
      row: 'Free',
      why: 'Both apps are completely free with no subscription, trial, or account. Cloud AI providers charge only if you connect your own API key.',
    },
    {
      id: 'editing',
      win: 'theirs',
      row: 'Rewrites selected text and clipboard',
      head: 'Rewrite selected text in any app',
      text: 'Select text in any Android app and tap Rewrite in the selection toolbar, or copy text and speak a rewrite command over your clipboard.',
      visual: {
        alt: 'Selected text in a note is rewritten after tapping the selection toolbar action.',
        app: 'Notes',
        before: 'let us move the meeting, i have a conflict',
        after: 'Let us move the meeting; I have a conflict.',
        command: '“Make this formal”',
      },
      why: 'OpenWispr can rewrite existing text via Android selection actions and clipboard commands. EnviousWispr handles self-corrections while speaking, but does not rewrite selected text yet.',
    },
    {
      id: 'devices',
      win: 'theirs',
      row: 'Android 7.0+ (arm64); macOS 13.3+ beta',
      head: 'Older Android phones and a Mac beta',
      text: 'The Android app (v1.11.0) runs on Android 7.0 or later on 64-bit ARM phones via Google Play or APK. A self-signed macOS 13.3+ beta is on GitHub.',
      visual: {
        devices: [['Android 7.0+', 'phone'], ['macOS 13.3+ beta', 'lap']],
      },
      why: 'OpenWispr reaches Android 7 through 12 and Intel Macs. EnviousWispr requires Android 13+ with 6 GB+ RAM, while its Mac app is notarized for Apple Silicon.',
    },
    {
      id: 'dictionary',
      win: 'ours',
      row: 'Learns corrections + local Contacts match',
      head: 'Personal dictionary and few-shot learning',
      text: 'OpenWispr builds a personal dictionary from your fixes, biases speech decoding, and matches Contacts locally without uploading them.',
      visual: {
        alt: 'OpenWispr learning a spelling fix and saving it to the personal dictionary.',
        caption: 'Saves fixes and matches local Contacts',
      },
      why: 'Both learn from edits and match Contacts on-device. EnviousWispr adds mishearing aliases and spoken Snippets that expand full links, addresses, and sign-offs.',
    },
    {
      id: 'rescue',
      win: 'even',
      row: 'Local history, searchable and clearable',
      head: 'Local dictation history',
      text: 'Transcripts are saved on your device so you can look back, copy text, delete items, or turn history off completely.',
      visual: {
        alt: 'OpenWispr local dictation history list on the phone.',
        app: 'OpenWispr History',
        items: [['Pushed the fix for the auth bug', 'Today'], ['Thanks, pushing Project Meridian live', 'Yesterday']],
        note: 'Stored on device; can be disabled.',
      },
      why: 'Both store searchable local History on your phone without cloud sync, and EnviousWispr also lets you retry insertion directly from History.',
    },
    {
      id: 'setup',
      win: 'ours',
      row: 'Bubble overlay + Accessibility + model picker',
      head: 'Floating bubble and Accessibility setup',
      text: 'Install from Google Play (com.voicerewriter) or sideload the APK, allow Microphone and Accessibility, then download your Whisper or Qwen model in Settings.',
      visual: {
        alt: 'OpenWispr setup steps: install app, grant Microphone and Accessibility, download local models.',
        app: 'OpenWispr',
        steps: ['Grant Microphone and Accessibility', 'Download Whisper and Qwen3-0.6B', 'Tap floating bubble to speak'],
      },
      why: 'Both use a floating bubble beside your keyboard. EnviousWispr ships default models in one guided setup flow and adds Samsung side-button double-press launch.',
    },
  ],
  cost: {
    big: '$0',
    per: 'Free and open source (MIT license), no account',
    facts: [['Paid plan', 'None'], ['Cloud STT / LLM (optional)', 'Your own API key']],
  },
  more: [
    ['App license', 'Open source (GPLv3); EG-1 Micro under EG-1 Community Model License', 'Open source (MIT license)'],
    ['On-device speech models', 'Parakeet Ultra (25 languages) and Cohere Small (14 languages)', 'Whisper (whisper.cpp) and Parakeet'],
    ['On-device AI polish', 'EG-1 Micro (benchmarked) and S1-mini (Tone/Structure/Context)', 'OpenWispr Cleanup (Qwen3-0.6B) or local GGUF'],
    ['Spoken shortcuts', 'Snippets expand saved text and links from a spoken phrase', 'Clipboard voice rewrite and selection Rewrite menu'],
    ['Hardware launch', 'Samsung side-button double-press + floating bubble', 'Floating bubble and selection toolbar'],
    ['macOS app', 'Notarized Apple Silicon app (macOS 14+)', 'Self-signed beta DMG (macOS 13.3+, Gatekeeper prompt)'],
    ['In-app telemetry', 'Anonymous usage and crash reports (no audio or dictated words)', 'None inside the apps'],
  ],
  faqs: [
    { q: 'Are OpenWispr and OpenWhispr the same app?', a: 'No. OpenWispr (openwispr.dev, by Rohit Agarwal) is an MIT-licensed Android and macOS dictation app on Google Play as com.voicerewriter. OpenWhispr is a separate desktop-first app; see our [OpenWhispr comparison](/compare/openwhispr/).' },
    { q: 'Which cleans up speech better offline, EG-1 Micro or OpenWispr Cleanup?', a: 'EG-1 Micro is trained specifically for dictation cleanup and scored 92.4% on our 1,462-dictation public English benchmark, plus 91% English and 69% across 10 other languages in our paired test of Android polish models. OpenWispr Cleanup uses Qwen3-0.6B and has not been run through our public benchmark yet. See [cleanup benchmarks](/benchmarks/).' },
    { q: 'Do both work alongside Gboard and Samsung Keyboard?', a: 'Yes. Both EnviousWispr and OpenWispr float a bubble over your screen and insert text via Accessibility, so you keep Gboard, Samsung Keyboard, or any keyboard you already use.' },
    { q: 'Does EnviousWispr send my voice or text to the cloud?', a: 'Audio never leaves your phone. Local polish with EG-1 Micro or S1-mini keeps text on your phone too. Text goes out only if you enable Cloud polish with your own API key. See [privacy on Android](/help/android-privacy/).' },
    { q: 'Can I use OpenWispr on an older Android phone?', a: 'Yes. OpenWispr v1.11.0 supports Android 7.0 or later on 64-bit ARM devices. EnviousWispr requires Android 13 or later with at least 6 GB of memory.' },
    { q: 'Can EnviousWispr rewrite text I already selected?', a: 'Not yet. EnviousWispr resolves self-corrections while you speak, while OpenWispr adds a Rewrite option to Android’s text-selection toolbar.' },
  ],
  sources: {
    checked: '25 December 2026',
    note: 'We checked these facts on 25 December 2026.',
    links: [
      ['OpenWispr website', 'https://openwispr.dev/'],
      ['GitHub repo (v1.11.0)', 'https://github.com/RohitAg13/openWispr/releases/tag/v1.11.0'],
      ['Google Play (com.voicerewriter)', 'https://play.google.com/store/apps/details?id=com.voicerewriter'],
      ['OpenWispr Android docs', 'https://github.com/RohitAg13/openWispr/blob/v1.11.0/android/README.md'],
      ['Cleanup benchmarks', '/benchmarks/'],
      ['EnviousWispr for Android', '/android/'],
    ],
  },
  related: [['FUTO Voice Input', 'futo-voice-input'], ['Gboard Voice Typing', 'gboard-voice-typing'], ['Best Android dictation apps', 'best-offline-voice-to-text-android'], ['OpenWhispr (Mac)', 'openwhispr']],
};
