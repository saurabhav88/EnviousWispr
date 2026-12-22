// Content for /compare/google-docs-voice-typing/. The page template owns layout; this file owns facts.
// Rival facts checked 2026-12-21:
// support.google.com/docs/answer/4492226 (Docs, Slides speaker notes and captions; Chrome, Edge, Safari; the browser
// controls speech-to-text; Tools > Voice typing; spoken punctuation; voice commands in English only, not in speaker
// notes; "Delete last word", "Stop listening"; 118 listed languages and accents; right-click alternatives;
// troubleshooting; an administrator may turn it off).
// support.google.com/docs/answer/9109474 (captions in Slides).
// workspaceupdates.googleblog.com/2024/05/voice-typing-and-automatic-captions-in-additional-browsers.html (computer only).
// books.google.com/intl/en-GB/docs/about/ ("For Personal (no cost)"); google.com/docs/about (Google Account).
// Chromium 159.0.8154.113, content/browser/speech/network_speech_recognition_engine_impl.cc and
// speech_recognition_manager_impl.cc (Chrome's web speech goes to google.com/speech-api unless a page asks for
// on-device recognition).
// webkit.org/blog/11648 (Safari uses the Siri speech engine; Siri must be on).
// support.google.com/gemini/answer/17011627 (Gemini app for Mac: Speak to Window, macOS 15, internet).
export default {
  rival: { name: 'Google Docs', mark: '/home/marks/google-docs.png' },
  // The privacy film is about Chrome only, so its labels name the browser.
  filmRival: 'Google Docs in Chrome',
  lead: 'Google Docs voice typing writes in your document while you talk. EnviousWispr is a free app that types into your other apps too. We make EnviousWispr, so we also show you where Google Docs wins.',
  answer:
    'Choose EnviousWispr if you want to dictate into many apps, get AI cleanup and keep your audio on your own device. Choose Google Docs voice typing if you write in Docs, want nothing to install and like to format by voice in English.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'apps', win: 'ours', row: 'Docs and Slides', head: 'At home in Docs and Slides', text: 'It types in Google Docs and in Slides speaker notes, using the latest Chrome, Edge or Safari on a computer. For one document, that may be all you need.', visual: { alt: 'Your words are typed into a Google Docs document. The reply box in another window stays empty.', app: 'Google Docs', stays: 'Minutes of the meeting about having fewer meetings.', note: 'Typed into your document.', action: false }, why: 'Voice typing is made for Docs and Slides. EnviousWispr goes to your other apps too.' },
    { id: 'setup', win: 'theirs', row: 'Already in Docs', head: 'Nothing to download', text: 'Open a document. Choose Tools, then Voice typing. Click the microphone and talk. Your computer’s microphone needs to be on.', visual: { alt: 'Three steps: open a document, choose Voice typing under Tools, and click the microphone.', app: 'Google Docs', steps: ['Open a document', 'Tools, then Voice typing', 'Click the microphone'] }, why: 'It is already in your document. EnviousWispr needs a download and two permissions.' },
    { id: 'privacy', win: 'ours', film: true, row: 'In Chrome, goes to Google', head: 'In Chrome, it goes to Google', text: 'In Chrome, your speech goes to Google’s servers, so you need the internet. Google says your browser controls the speech service. Safari uses the speech engine behind Siri, with Siri turned on.', why: 'Your audio never leaves your Mac, and it works offline.' },
    { id: 'polish', win: 'ours', row: 'You say the punctuation', head: 'You say the punctuation', text: 'Voice typing puts your words on the page. For punctuation, say “period”, “comma” or “question mark”. Google notes that this might not work in every language.', visual: { alt: 'You say a sentence and then the word period. The sentence appears with a full stop.', app: 'Google Docs', title: 'Google Docs', stays: 'The printer has opinions again.', where: 'You say “period” to end it' }, why: 'EnviousWispr can tidy your words with rules and AI after you speak.' },
    { id: 'editing', win: 'theirs', row: 'Yes, in English', head: 'Format and edit by voice', text: 'Say “Select paragraph”, “Bold” or “Delete last word”. Your account and document language must both be English. Voice commands do not work in Slides speaker notes.', visual: { alt: 'You say delete last word, and the last word of the sentence goes.', app: 'Google Docs', before: 'Lunch is on me today', after: 'Lunch is on me', command: '“Delete last word”' }, why: 'Google Docs can change text by voice. EnviousWispr does not have this yet.' },
    { id: 'languages', win: 'even', row: '100+ languages and accents', head: 'A long list of accents', text: 'Google’s help page lists more than 100 languages and accents. Many are regional versions, such as many kinds of Spanish and Arabic.', visual: { count: '100+', unit: 'languages and accents' }, why: 'Google counts accents separately, so compare the lists for your own language.' },
    { id: 'price', win: 'even', row: 'Free for personal use', why: 'Both are free for personal use. Voice typing asks for a Google account.' },
  ],
  cost: {
    big: '$0', per: 'For personal use, with a Google account',
    facts: [['App to install', 'None'], ['At work or school', 'Your administrator can turn it off']],
  },
  more: [
    ['Account', 'Not needed', 'Google account'],
    ['Browser', 'Not needed', 'Chrome, Edge or Safari'],
    ['Recorded files', 'Yes, with speaker labels and subtitles', 'Voice typing uses your microphone'],
    ['Live captions for a talk', 'No', 'Yes, in Google Slides'],
    ['A wrong word', 'Fix it, and it can learn the spelling', 'Right-click a gray underline for other choices'],
    ['How you stop', 'With your dictation key', 'Click the microphone, or say “Stop listening” in English'],
  ],
  faqs: [
    { q: 'Is there a Google Docs voice typing alternative that works outside the browser?', a: 'Yes. EnviousWispr is a native Mac app. You dictate into Slack, VS Code, email, Notes and other apps, with no browser needed.' },
    { q: 'Can I dictate outside Google Docs for free?', a: 'Yes. EnviousWispr is free, with no subscription, word limit or account. A cloud AI, if you choose one, uses your own plan or key. See the [2-minute getting started guide](/blog/getting-started-enviouswispr-under-2-minutes/).' },
    { q: 'Does EnviousWispr work offline?', a: 'Yes. After the speech model downloads, transcription needs no internet. AI polish works offline with an on-device model such as EG-1. Cloud polish needs the internet, with your own key or, for OpenAI, your ChatGPT plan.' },
    { q: 'Does Google Docs voice typing send my audio to the cloud?', a: 'In Chrome, yes: the speech goes to Google’s servers, which needs the internet. Google says your browser controls the speech service, so other browsers work their own way. EnviousWispr turns speech into text on your Mac.' },
    { q: 'Does EnviousWispr have voice commands like Google Docs?', a: 'Not the same kind. Google Docs voice typing can select, format and move by voice, in English. EnviousWispr has [spoken punctuation, emoji and slash commands](/help/spoken-punctuation-and-emoji/), but cannot edit old text by voice. Spoken punctuation is off until you turn it on.' },
    { q: 'What Mac do I need?', a: 'For EnviousWispr, any Mac with Apple Silicon (M1 or later) running macOS 14 Sonoma or newer. Intel Macs are not supported.' },
    { q: 'Can EnviousWispr remove filler words?', a: 'Yes. It removes noises like “um”, “uh” and “hmm” by default, with no AI. Some languages keep a few that are real words. AI polish can also remove false starts and repeated words. See [filler word removal](/help/filler-word-removal/).' },
    { q: 'Is EnviousWispr open source?', a: 'Yes. The app is open source under the GNU General Public License v3 (GPLv3). You can read the code, build it and contribute on GitHub.' },
    { q: 'Can I use Google Docs voice typing in Slack, VS Code, or other apps?', a: 'No. It is for Google Docs and Slides. Google’s separate Gemini app for Mac has Speak to Window for other apps, still rolling out. It needs macOS 15 or later, Apple Silicon and the internet. EnviousWispr types into other apps on macOS 14 or later.' },
    { q: 'Does Google Docs voice typing add punctuation automatically?', a: 'Google’s help page tells you to say it: “period”, “comma”, “exclamation point” or “question mark”. It notes that punctuation might not be available in every language. With EnviousWispr, you can speak naturally and it adds punctuation.' },
    { q: 'Can I teach Google Docs voice typing my company’s terminology?', a: 'Google’s voice typing help does not describe a way to add your own words. It shows how to fix words afterwards, including other choices for gray-underlined words. EnviousWispr has [Custom Words](/help/adding-custom-words/) for names and jargon, and can learn from a word you fix.' },
    { q: 'Is Google Docs voice typing free?', a: 'Yes, for personal use with a Google account. There is nothing extra to install. At work or school, your administrator may have turned it off.' },
    { q: 'Why is Google Docs voice typing not working on my Mac?', a: 'Use the latest Chrome, Edge or Safari. Check that your microphone works, is selected in your Mac’s settings and is not in use by another app. In Safari, turn Siri on. At work or school, ask your administrator.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['Voice typing help', 'https://support.google.com/docs/answer/4492226'], ['Captions in Slides', 'https://support.google.com/docs/answer/9109474'], ['Browsers', 'https://workspaceupdates.googleblog.com/2024/05/voice-typing-and-automatic-captions-in-additional-browsers.html'], ['Google Docs account', 'https://workspace.google.com/products/docs/'], ['Google Docs price', 'https://books.google.com/intl/en-GB/docs/about/'], ['Chrome’s speech code', 'https://chromium.googlesource.com/chromium/src/+/refs/tags/159.0.8154.113/content/browser/speech/network_speech_recognition_engine_impl.cc'], ['Safari speech', 'https://webkit.org/blog/11648/new-webkit-features-in-safari-14-1/'], ['Gemini app for Mac', 'https://support.google.com/gemini/answer/17011627']] },
  related: [['Apple Dictation', 'apple-dictation'], ['Wispr Flow', 'wisprflow'], ['Otter.ai', 'otter-ai'], ['Superwhisper', 'superwhisper']],
};
