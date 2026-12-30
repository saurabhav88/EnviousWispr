// Content for /compare/gboard-voice-typing/. The page template owns layout; this file owns facts.
// This page compares our Android app, so our side comes from ./ours-android.js.
// Gboard facts checked 2026-12-21 (Google changes these features often; recheck before editing):
//   support.google.com/gboard/answer/2781851   voice typing: install, tap a text area, tap Microphone, speak;
//                                              some steps need Android 7.0+; not all languages; Android, iPhone, iPad
//   support.google.com/gboard/answer/11197787  advanced voice typing: Pixel 6+; six languages; text stays on the
//                                              device except Fix it (Pixel 8+) and detailed edits (Pixel 8+, US English);
//                                              with Personalize for you on, transcripts are saved on the device;
//                                              delete / clear; learns from corrected words (Personalize for you);
//                                              may need an update over Wi-Fi; troubleshooting steps
//   support.google.com/gboard/answer/17468539  Rambler: Pixel 10 and 11 series except 10a; default keyboard;
//                                              audio and text processed by Google then deleted; offline basic cleanup;
//                                              voice edits of existing text; Standard voice typing is word for word
//   support.google.com/gboard/answer/16515540  writing tools on a list of phones (includes Pixel 9 Pro, OnePlus 13)
//   support.google.com/gboard/answer/7068415   "Add to dictionary" on an underlined word
//   blog.google .../gemini-3-5-transcribe/     Rambler handles self-corrections and filler words
//   blog.google .../pixel-11-features/         usage limits; some features may need a subscription for higher usage
//   huggingface.co/superwhisper/s1-mini-GGUF   S1-mini by Superwhisper, the on-phone polish model, covers English only
//   www.android.com/gboard/                    free keyboard app; type, swipe, speak or draw; Rambler also on select
//                                              Gemini Intelligence devices; varies by country and language; no Android Go
//   research.google/blog/an-all-neural-on-device-speech-recognizer/  (2019) on-device recognizer works offline,
//                                              Pixel phones, American English
export default {
  platform: 'android',
  rival: { name: 'Gboard', mark: '/home/marks/gboard.png' },
  lead: 'Both turn your voice into text on Android. Compare EnviousWispr’s on-device speech and EG-1 Micro AI polish alongside your keyboard with Gboard’s built-in microphone.',
  answer:
    'Choose EnviousWispr if you want consistent offline speech and EG-1 Micro AI polish across any supported Android 13+ phone, Self-Learning Dictionary, Snippets, and searchable History while keeping your favorite keyboard. Choose Gboard if you want a microphone already inside your keyboard, voice editing on supported Pixels, or dictation on Android 7 to 12.',
  // Our side of each round lives in ./ours-android.js. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'polish', win: 'ours', row: 'Rambler and writing tools, on some phones', head: 'Two tools, on some phones', text: 'Writing tools proofread and rewrite on listed phones, such as Pixel 9 Pro and OnePlus 13. Rambler, which uses Gemini, cleans up speech on Pixel 10 and 11 series (not 10a) and select Gemini Intelligence phones, in some countries and languages.', visual: { alt: 'With Rambler, a spoken message loses its um and keeps the correction, so coffee is at 3.', where: 'Rambler, on supported phones', did: ['Filler', 'Correction'] }, why: 'EnviousWispr brings on-device AI polish to every supported phone: download EG-1 Micro for English and 10 other languages, use S1-mini with Tone, Structure and Context, or connect your own cloud key.' },
    { id: 'privacy', win: 'ours', row: 'On the phone or with Google, by feature', head: 'It depends on the feature', text: 'Advanced voice typing, on Pixel 6 and later, keeps spoken text on the phone, except with Fix it or detailed edits. Rambler has Google process your audio and text, then delete them. Offline, it does basic cleanup.', visual: { alt: 'A spoken sentence becomes text. Advanced voice typing does it on the phone, and Rambler does it with Google.', app: 'Gboard', cloud: 'Google', wifiOn: true, choices: ['Advanced typing', 'Rambler'] }, why: 'EnviousWispr transcribes with Parakeet Ultra or Cohere Small and polishes with EG-1 Micro or S1-mini offline on every phone it supports. Gboard keeps advanced typing on-device only on Pixel 6 and later.' },
    { id: 'dictionary', win: 'ours', row: 'Learns from your fixes, on Pixel 6 and later', head: 'It learns from your fixes', text: 'With Personalize for you on, advanced voice typing learns from words you correct, on Pixel 6 and later. While typing, you can also add an underlined word to Gboard’s dictionary.', visual: { alt: 'A name is corrected in a message, and Gboard learns from the fix.', caption: 'It can remember the word you fixed' }, why: 'EnviousWispr’s Self-Learning Dictionary works on every supported Android 13+ phone, plus Contacts import, mishearing aliases, and spoken Snippets. Gboard’s Personalize for you is Pixel 6 and later only.' },
    { id: 'rescue', win: 'ours', row: 'On-device transcripts with Personalize for you', head: 'Saves transcripts on supported Pixels', text: 'With Personalize for you turned on in advanced voice typing on Pixel 6 and later, Gboard saves transcripts on the phone so you can manage or delete them.', visual: { alt: 'Advanced voice typing settings showing Personalize for you saving transcripts on Pixel.', app: 'Gboard', items: [['Meet at 3 PM', 'Pixel'], ['Send the file', 'Saved']], note: 'Available with Pixel advanced typing.' }, why: 'EnviousWispr keeps searchable dictation History on every supported Android 13+ phone so you can copy past dictations or retry insertion if the original paste did not land.' },
    { id: 'setup', win: 'theirs', row: 'Microphone in the keyboard', head: 'The mic is in the keyboard', text: 'With Gboard as your keyboard, open a text box, tap the microphone and speak. Advanced voice typing on a Pixel may first download an update over Wi-Fi.', visual: { alt: 'Three steps in Gboard: open a text box, tap the microphone, speak.', app: 'Gboard', steps: ['Open a text box', 'Tap the microphone', 'Speak'] }, why: 'Gboard has much less to set up.' },
    { id: 'editing', win: 'theirs', row: 'Yes, on some phones', head: 'Say the change', text: 'Advanced voice typing on Pixel 6 and later takes commands such as delete and clear. On Pixel 8 and later, in US English, you can insert and replace words. Rambler also edits text by voice.', visual: { alt: 'A sentence about apples. You say change apples to oranges, and the word changes.', before: 'Buy some apples at the store.', after: 'Buy some oranges at the store.', command: '“Change apples to oranges”' }, why: 'Gboard can change text by voice on these phones. EnviousWispr cannot yet.' },
    { id: 'devices', win: 'theirs', row: 'Many Android phones; extras vary', head: 'Basic voice typing goes further', text: 'Voice typing comes with Gboard on phones and tablets. The extras depend on the model: advanced voice typing needs Pixel 6 or later and one of six languages. Writing tools and Rambler have their own phone lists.', visual: { devices: [['Android phones', 'phone'], ['Android tablets', 'pad'], ['Pixel extras', 'phone']] }, why: 'Gboard voice typing also reaches Android versions older than 13.' },
    { id: 'price', win: 'even', row: 'Free', why: 'Both are free to use. Extras can cost money: a Google subscription for more AI use, or your own provider’s charges for cloud polish.' },
  ],
  cost: {
    big: '$0', per: 'Gboard is Google’s free keyboard app',
    facts: [['Voice typing', 'Part of Gboard'], ['AI features', 'Usage limits; some may need a subscription for more use']],
  },
  more: [
    ['Where you start', 'Floating bubble beside your keyboard, or Samsung side-button double-press on a compatible phone set up to launch EnviousWispr; Quick Settings and in-app button go to clipboard or History', 'A microphone on the keyboard'],
    ['Your keyboard', 'Keep Gboard, Samsung Keyboard, or any keyboard', 'Gboard is the keyboard'],
    ['Speech languages', '25 European with Parakeet Ultra; 14 with Cohere Small (including Japanese, Chinese, Korean, Arabic)', 'Depends on voice typing mode and device'],
    ['Polish languages', 'EG-1 Micro covers English and 10 other languages; S1-mini offers Tone, Structure and Context', 'Rambler and writing tools vary by country and language'],
    ['Spoken shortcuts', 'Snippets expand saved text and links from a spoken trigger', 'Not built into voice typing'],
    ['Hands-free', 'Tap to start; a recording stops at 10 minutes', 'Advanced typing: double tap to keep the mic on'],
    ['Past dictations', 'Searchable History on every supported phone', 'With Personalize for you on, transcripts are saved on Pixel 6+'],
    ['Other devices', 'Free Mac and Windows apps too', 'Also on iPhone and iPad'],
  ],
  faqs: [
    { q: 'Is EnviousWispr a Gboard voice typing alternative?', a: 'It works beside Gboard. You keep Gboard, Samsung Keyboard, or any keyboard you like, and EnviousWispr adds a floating bubble near the text box plus Samsung side-button support on a compatible phone set up to launch it. Tap it, speak, and polished text lands at your cursor.' },
    { q: 'Is EnviousWispr for Android free?', a: 'Yes. There is no app subscription, trial, account or ads. If you connect your own OpenAI, Anthropic or Google Gemini key for cloud polish, that provider’s charges and terms apply.' },
    { q: 'Does Gboard voice typing send my audio to Google?', a: 'It depends. Advanced voice typing (Pixel 6 and later) keeps spoken text on the phone, except Fix it and detailed edits. Rambler has Google process audio and text, then delete them. Google’s voice typing help does not say how standard voice typing on other phones handles audio.' },
    { q: 'Does EnviousWispr send my audio anywhere?', a: 'No. Speech becomes text on your phone, and audio is never uploaded. With cloud polish on, the selected text and your custom words go directly to the provider you chose. See [privacy on Android](/help/android-privacy/).' },
    { q: 'Which phones does EnviousWispr support?', a: 'Android 13 or later on a 64-bit ARM phone with at least 6 GB of memory and about 1.2 GB of free storage for the initial models. Android Go phones and entry-level chips are not supported.' },
    { q: 'Can I use both?', a: 'Yes. EnviousWispr does not replace your keyboard, so if you use Gboard its microphone stays available. Use whichever suits what you are writing.' },
    { q: 'Does Gboard voice typing work offline?', a: 'In part. Google said in 2019 that Gboard’s on-device recognizer on Pixel phones works offline, starting with American English. Rambler works offline with basic cleanup, punctuation and capitals. Its advanced rewrites wait for a connection.' },
    { q: 'Why is Gboard voice typing not working?', a: 'Check that Gboard may use the microphone. For advanced voice typing, Google suggests Wi-Fi for its update, a restart, or charging overnight. For it, your main Gboard and phone languages must also match. [Google’s steps](https://support.google.com/gboard/answer/11197787) have more.' },
  ],
  sources: { checked: '25 December 2026', note: 'We checked these facts on 25 December 2026.', links: [['Voice typing', 'https://support.google.com/gboard/answer/2781851'], ['Advanced voice typing', 'https://support.google.com/gboard/answer/11197787'], ['Rambler', 'https://support.google.com/gboard/answer/17468539'], ['Writing tools', 'https://support.google.com/gboard/answer/16515540'], ['Dictionary', 'https://support.google.com/gboard/answer/7068415'], ['Self-corrections', 'https://blog.google/innovation-and-ai/models-and-research/gemini-models/gemini-3-5-transcribe/'], ['Usage limits', 'https://blog.google/products-and-platforms/devices/pixel/pixel-11-features/'], ['Gboard', 'https://www.android.com/gboard/'], ['Cleanup benchmarks', '/benchmarks/'], ['Offline recognition', 'https://research.google/blog/an-all-neural-on-device-speech-recognizer/'], ['EnviousWispr for Android', '/help/android-setup/']] },
  related: [['Best Android dictation apps', 'best-offline-voice-to-text-android'], ['OpenWispr', 'openwispr'], ['FUTO Voice Input', 'futo-voice-input'], ['Wispr Flow', 'wisprflow']],
};
