// Content for /compare/apple-dictation/. The page template owns layout; this file owns facts.
// Apple facts checked 2026-12-21 at official Apple pages:
// Mac User Guide, macOS 27: "Dictate messages and documents on Mac" (mh40584: setup, keys, 30 seconds, no timeout,
// punctuation, emoji, typing on Apple silicon, underlined words, several languages, M3 + 12GB model in English),
// "Use a custom vocabulary with Voice Control" (mchl3eb7b79a: 1,000 terms, import), "Use Voice Control commands"
// (mh40719: "Replace cat with dog"), "Writing Tools" (mchldcd6c260).
// apple.com/macos/feature-availability: 63 Dictation languages and regions (15 English); shorter lists for
// on-device and auto-punctuation.
// apple.com/legal/privacy/data/en/ask-siri-dictation: on-device or sent to Apple, audio stored only on opt-in,
// contact names, interaction history stored on the device.
// Other devices: iPhone User Guide (iOS 27), iPad User Guide (iPadOS 27), Apple Watch User Guide (watchOS 27),
// Apple Vision Pro User Guide ("Enter text and use Dictation").
export default {
  rival: { name: 'Apple Dictation', mark: '/home/marks/apple-dictation.ico' },
  lead: 'Apple Dictation is already on your Mac. EnviousWispr adds longer recording sessions, custom EG-1 AI polish, and a dictionary that learns from your edits.',
  answer:
    'Choose EnviousWispr if you want AI polish with the model you pick, words it learns from your fixes, and recordings that wait while you think. Choose Apple Dictation if you want nothing to install, dictation on iPhone and Apple Watch, or voice editing through Voice Control.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'setup', win: 'theirs', row: 'Already on your Mac', head: 'It is already there', text: 'Dictation comes with macOS. Turn it on in Keyboard settings. Then press the Microphone key, if your keyboard has one, or your Dictation shortcut.', visual: { alt: 'You press the microphone key and your words appear in a note. There is no app to install.', key: 'F5', text: 'Running five minutes late.' }, why: 'Apple Dictation is already there. EnviousWispr needs a download first.' },
    { id: 'long', win: 'ours', row: 'Stops after 30 seconds of silence', head: 'It stops after 30 quiet seconds', text: 'You can talk for any length of time. When Dictation hears no speech for 30 seconds, it stops. Start it again to carry on.', visual: { alt: 'You stop to think. After 30 seconds without speech, Dictation stops.', stop: '39', stopped: 'Dictation stopped', lost: 'The rest is not typed.' }, why: 'EnviousWispr waits through a pause. Apple has no length limit, but it stops after a long silence.' },
    { id: 'polish', win: 'ours', row: 'Punctuates in supported languages', head: 'Punctuation as you speak', text: 'It adds commas, periods and question marks in supported languages. Apple Intelligence on macOS 27 improves English spelling, punctuation and capitals on M3 or later with 12 GB. With Apple Intelligence, Writing Tools can rewrite selected text afterwards.', visual: { alt: 'You dictate a short message and Apple Dictation adds the punctuation.', plain: true, stays: 'Let’s do coffee at 3.', added: true, where: 'Punctuation added as you talk' }, why: 'EnviousWispr can rewrite rough speech as part of dictation, with the AI you choose.' },
    { id: 'dictionary', win: 'ours', row: 'A word list in Voice Control', head: 'Word lists live in Voice Control', text: 'Voice Control, a separate macOS feature, takes up to 1,000 custom words in supported languages. Standard Dictation is off while it runs. Apple says Dictation may also use your contact names.', visual: { alt: 'A word is typed into the Voice Control vocabulary list and added.', app: 'Voice Control vocabulary', list: ['DIMSTYLE', 'hemianopsia'], note: 'Type each word, or import a list.' }, why: 'EnviousWispr learns from a normal fix. Apple’s word list belongs to a different way of working.' },
    { id: 'privacy', win: 'ours', row: 'On your Mac for some languages', head: 'It depends on your language', text: 'Keyboard settings show whether your speech is processed on your Mac. If not, Apple processes it on its servers. Apple stores your audio only if you opt in.', visual: { alt: 'Depending on your language, speech becomes text on the Mac or on Apple’s servers.', app: 'Dictation', cloud: 'Apple servers', choices: ['Some languages', 'Other languages'] }, why: 'EnviousWispr always turns speech into text on your Mac. With Apple, it depends on your language.' },
    { id: 'editing', win: 'theirs', row: 'Yes, with Voice Control', head: 'Voice Control edits by voice', text: 'Turn on Voice Control, another macOS feature, and say things like “Replace cat with dog”. It works in supported languages, in place of standard Dictation.', visual: { alt: 'With Voice Control, you say Replace Monday with Tuesday, and the sentence changes.', before: 'The meeting is on Monday.', after: 'The meeting is on Tuesday.', command: '“Replace Monday with Tuesday”' }, why: 'Voice Control can change text you already wrote. EnviousWispr cannot yet.' },
    { id: 'price', win: 'even', row: 'Free, built into macOS', why: 'Neither one costs anything.' },
    { id: 'devices', win: 'theirs', row: 'Mac, iPhone, iPad, Watch, Vision Pro', head: 'On your other Apple devices', text: 'Dictation is also on iPhone, iPad, Apple Watch and Apple Vision Pro. Features and languages vary by device.', visual: { devices: [['Mac', 'lap'], ['iPhone', 'phone'], ['iPad', 'pad'], ['Apple Watch', 'watch'], ['Vision Pro', 'visor']] }, why: 'Apple Dictation reaches more Apple devices. EnviousWispr adds Windows and Android.' },
    { id: 'languages', win: 'ours', row: '63 languages and regions', head: '63 languages and regions', text: 'That is Apple’s list for Dictation on Mac, including 15 kinds of English. Automatic punctuation and on-device Dictation cover fewer of them.', visual: { count: '63', unit: 'languages and regions' }, why: 'The EnviousWispr list is longer. Check both lists for your own language.' },
  ],
  cost: {
    big: '$0', per: 'It comes with macOS',
    facts: [['App to install', 'None'], ['Setup', 'Turn it on in Keyboard settings']],
  },
  more: [
    ['When the text appears', 'After you stop. Live Preview can show a draft', 'As you speak. On Apple silicon you can keep typing'],
    ['Punctuation marks by voice', 'Yes, once you turn it on', 'Yes, say the mark’s name'],
    ['Emoji by voice', 'Say the name, then “emoji”', 'In supported languages, say “heart emoji”'],
    ['A wrong word', 'Fix it in your text', 'Unclear words are underlined, with other choices'],
    ['Several languages', 'Automatic, or pick one', 'Add them, then switch with the label by the cursor or the Globe key'],
    ['History', 'Searchable, on your Mac', 'Kept on your device, and may personalize Siri'],
    ['Which Macs', 'Apple Silicon, macOS 14 or later', 'Comes with macOS'],
  ],
  faqs: [
    { q: 'Is there a better alternative to Apple Dictation on Mac?', a: 'It depends on what you need. EnviousWispr is a free Mac app with AI polish, custom words and recordings up to an hour. It runs alongside Apple Dictation, which suits you if you want nothing to install.' },
    { q: 'Can I add custom words to Mac dictation?', a: 'Not to standard Dictation. Voice Control, a separate macOS feature, has a custom word list for supported languages. EnviousWispr has [its own dictionary](/help/adding-custom-words/) and can learn a word when you fix it.' },
    { q: 'Why does Apple Dictation stop listening after 30 seconds?', a: 'Apple’s guide says Dictation stops when it hears no speech for 30 seconds. EnviousWispr keeps recording through pauses unless you turn on Stop recording on silence. One recording can last up to one hour.' },
    { q: 'How do I turn on Dictation on a Mac?', a: 'Open System Settings, click Keyboard, then turn on Dictation. To start, press the Microphone key if your Mac has one, use your Dictation shortcut, or choose Edit, then Start Dictation.' },
    { q: 'Does EnviousWispr replace Apple Dictation?', a: 'No. You can keep both. Use Apple Dictation for a quick line, and EnviousWispr when you want AI polish or your own words. Give each its own shortcut.' },
    { q: 'Is EnviousWispr really free?', a: 'Yes. No subscription, no word limit and no account. The app is open source on [GitHub](https://github.com/saurabhav88/EnviousWispr) under the GPLv3 license.' },
    { q: 'Does EnviousWispr work offline?', a: 'Yes. After a one-time model download, transcription works with no internet. Polish can work offline too, with EG-1, S1-mini by Superwhisper, a local Ollama model or Apple Intelligence (macOS 26 or later).' },
    { q: 'How accurate is EnviousWispr compared to Apple Dictation?', a: 'We have no head-to-head number, so we give no winner. Apple says macOS 27 with Apple Intelligence improves English spelling, punctuation and capitals on M3 or later Macs with 12 GB of memory. Try one paragraph in both and compare.' },
    { q: 'Can EnviousWispr remove filler words from dictation?', a: 'Yes. It [removes sounds like “um”, “uh” and “hmm”](/help/filler-word-removal/) on your Mac by default, even with AI polish off. AI polish is also told to cut filler words.' },
    { q: 'Does EnviousWispr support voice commands like Apple Dictation?', a: 'In part. It takes spoken emoji, on by default, and [spoken punctuation and new lines](/help/spoken-punctuation-and-emoji/) once you turn them on. It has no commands to control apps or edit old text.' },
    { q: 'What Mac do I need?', a: 'A Mac with Apple Silicon (M1 or later) running macOS 14 Sonoma or newer. See the [2-minute getting started guide](/blog/getting-started-enviouswispr-under-2-minutes/).' },
    { q: 'Can I use both Apple Dictation and EnviousWispr at the same time?', a: 'Yes, you can keep both turned on. Give each its own shortcut and record with one at a time. Apple Dictation suits quick notes. EnviousWispr suits longer text that you want polished.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['Dictation on Mac (macOS 27)', 'https://support.apple.com/guide/mac-help/use-dictation-mh40584/mac'], ['Voice Control words (macOS 27)', 'https://support.apple.com/guide/mac-help/use-a-custom-vocabulary-mchl3eb7b79a/mac'], ['Voice Control commands (macOS 27)', 'https://support.apple.com/guide/mac-help/use-voice-control-commands-mh40719/mac'], ['Writing Tools (macOS 27)', 'https://support.apple.com/guide/mac-help/writing-tools-write-improve-summarize-mchldcd6c260/mac'], ['Languages', 'https://www.apple.com/macos/feature-availability/'], ['Privacy', 'https://www.apple.com/legal/privacy/data/en/ask-siri-dictation/'], ['iPhone', 'https://support.apple.com/guide/iphone/dictate-text-iph2c0651d2/ios'], ['iPad', 'https://support.apple.com/guide/ipad/dictate-text-ipad997d9642/ipados'], ['Apple Watch', 'https://support.apple.com/guide/watch/enter-text-apdaf7837856/watchos'], ['Vision Pro', 'https://support.apple.com/guide/apple-vision-pro/enter-text-and-use-dictation-tana14220eef/visionos']] },
  related: [['Wispr Flow', 'wisprflow'], ['Superwhisper', 'superwhisper'], ['MacWhisper', 'macwhisper'], ['VoiceInk', 'voiceink']],
};
