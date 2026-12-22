// Content for /compare/openwhispr/. The page template owns layout; this file owns facts.
// Rival facts checked 2026-12-21, at release v1.12.7 (github.com/OpenWhispr/openwhispr):
// openwhispr.com/pricing (free plan, Pro $8 a month or $80 a year, plan features), /download,
// docs.openwhispr.com: help/plans-and-limits, help/account/is-openwhispr-free, help/dictation/cleanup,
// help/agent/voice-agent, help/customise/custom-dictionary, guides/meeting-transcription, help/meetings/speaker-labels,
// help/privacy/where-your-data-goes (usage analytics off by default), platform/mobile and platform/android.
// Source at the tag: README.md (platforms, Intel limits, calendars, call detection, translation),
// CHANGELOG.md (Text Edit and self-corrections, Fourier 2B is experimental), LICENSE (MIT),
// src/locales/en/prompts.json (cleanup prompt), src/models/modelRegistryData.json (8 Whisper entries and 10
// other local speech models that are not marked legacy: 18), src/constants/uploadAudioFormats.json,
// src/components/notes/UploadAudioView.tsx (batch, links, speaker detection), src/services/uploadNotes.ts and
// src/helpers/transcriptFormatter.js (TXT, SRT, MD, JSON export), src/hooks/useSettings.ts (auto-learn on),
// src/hooks/useMainProcessNotifications.tsx (learned-word notice with Undo).
import { model, pct } from '../cleanup-test.js';

const skill = (key, type) => pct(model(key).by_type[type].good_pct);
const lists = model('eg1').by_type.spoken_list.cases;

export default {
  rival: { name: 'OpenWhispr', mark: '/home/marks/openwhispr.png' },
  lead: 'Both apps are open source and turn your voice into text. Here they are side by side, in eight rounds. We make EnviousWispr, so we also show you where OpenWhispr wins.',
  answer:
    'Choose EnviousWispr if you want free Mac dictation with cleanup rules that work without AI, and no account or paid plans. Choose OpenWhispr if you want many more models, batch and link imports, a voice assistant, or Windows, Linux and iPhone.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'polish', win: 'ours', row: 'Text Edit, other local models, or cloud AI', head: 'It has its own cleanup models', text: 'AI cleanup removes filler, fixes grammar and follows self-corrections. Run Text Edit or other models on your computer, or pick cloud AI. With cleanup off, you get the speech model’s transcript.', visual: { alt: 'A spoken message is cleaned up by a Text Edit model. Other AI choices are listed below.', where: 'Text Edit, on your computer', did: ['Filler', 'Correction'], picksTitle: 'You choose the AI', picks: ['Text Edit', 'Qwen', 'Gemma', 'OpenAI', 'Claude', 'Gemini'] }, why: 'EnviousWispr’s rules still tidy English numbers and dates with AI off, and EG-1 scored higher than Text Edit 2B in our own test.' },
    { id: 'price', win: 'even', row: 'Free on your computer. Pro is $80 a year', why: 'Both dictate free on your computer with no word limit; OpenWhispr also sells hosted cloud plans.' },
    { id: 'models', win: 'theirs', row: '18 local, plus cloud providers', head: 'A much bigger catalog', text: 'Its own Ribbon 1 sits beside Whisper, Parakeet, Nemotron, Cohere and Oruk models. You can also use cloud speech providers with your own key. Some models are not offered on every computer.', visual: { alt: 'OpenWhispr lists 18 local speech models in version 1.12.7.', count: '18', unit: 'local speech models in 1.12.7', models: ['Ribbon 1', 'Whisper', 'Parakeet', 'Nemotron', 'Cohere Transcribe 2', 'Orukeet', 'Fourier 2B'], note: '8 of the 18 are Whisper sizes.' }, why: 'OpenWhispr has far more models to pick from.' },
    { id: 'files', win: 'theirs', row: 'Yes, with batches and links', head: 'Batches and links', text: 'Drop in several audio or video files, or paste YouTube and media links. Speaker detection is optional. Each transcript becomes a note, and one with timing can be saved as SRT subtitles.', visual: { alt: 'A video is transcribed with two speakers. It can be exported as TXT, SRT, MD or JSON.', formats: ['TXT', 'SRT', 'MD', 'JSON'], formatsTitle: 'Export as', note: 'Takes many files at once, and links.' }, why: 'OpenWhispr takes batches and links, while EnviousWispr takes one file at a time.' },
    { id: 'meetings', win: 'even', row: 'Yes, on device or in its cloud', head: 'Calls, calendars and speaker labels', text: 'It can spot calls, link your calendar and label speakers. No bot joins. Recording on your computer has no hour cap. The free plan includes 5 cloud meeting hours a month.', visual: { alt: 'You ask who will update the pricing page, and the AI chat answers Marcus.', ask: 'Who will update the pricing page?', reply: 'Marcus. He agreed to do it in this meeting.', badge: 'Mac, Windows, Linux', foot: 'AI chat can answer across your notes and transcripts.' }, why: 'Both record without a bot: OpenWhispr runs on more systems and links calendars, and EnviousMeet is free and in Beta.' },
    { id: 'privacy', win: 'even', row: 'Your choice: on device or cloud', head: 'On your device or in the cloud', text: 'Local models keep audio on your computer and work offline. OpenWhispr Cloud or your own cloud key sends it away. Dictation, meetings and uploads each have their own setting.', visual: { alt: 'A spoken sentence becomes text on the Mac or in OpenWhispr Cloud, depending on your setting.', app: 'OpenWhispr', cloud: 'OpenWhispr Cloud' }, why: 'Both can keep your voice on your computer. EnviousWispr always keeps transcription audio there, and OpenWhispr lets you choose.' },
    { id: 'say', win: 'theirs', row: 'Yes, a voice assistant', head: 'A voice assistant on its own shortcut', text: 'Choose a shortcut, then ask a question, draft an email or say how to change highlighted text. It runs on a local or cloud model. With your own key, the provider bills you.', visual: { alt: 'You ask the voice assistant to add Kubernetes to your dictionary, and it appears in the list.', say: 'add Kubernetes to my dictionary', app: 'Dictionary', items: ['Siobhán', 'Saoirse'], add: 'Kubernetes', note: 'It can also rewrite text you select.' }, why: 'OpenWhispr can follow spoken instructions, and EnviousWispr does not.' },
    { id: 'devices', win: 'theirs', row: 'Mac, Windows, Linux, iPhone, iPad, Android', head: 'Desktops and phones, one account', text: 'The Mac app runs on Apple Silicon and Intel. There are also Windows, Linux, iPhone, iPad and Android apps. Business plans add a shared team dictionary and snippets.', visual: { devices: [['Mac', 'lap'], ['Windows', 'lap'], ['Linux', 'lap'], ['iPhone', 'phone'], ['iPad', 'pad'], ['Android', 'phone']] }, why: 'OpenWhispr runs on more devices and has more for teams.' },
  ],
  cost: {
    big: '$80', per: 'a year per person for Pro, or $8 month to month',
    facts: [['Free on your computer', 'Unlimited dictation, no account'], ['Free hosted cloud', '2,000 words a week, 5 meeting hours a month'], ['Your own API keys', 'Your provider bills you']],
  },
  test: {
    keys: ['openwhispr'],
    heading: ['EG-1 and Text Edit 2B,', 'same dictations.'],
    copy: `We tested OpenWhispr Text Edit 2B, the cleanup model OpenWhispr recommends. Where OpenWhispr did well: Text Edit 2B got every number and date text right, and kept every short list in its sentence. EG-1 got ${skill('eg1', 'numbers_dates')} and ${skill('eg1', 'inline_enumeration')} on those. In English, Text Edit 2B also made fewer serious mistakes than EG-1 Micro. Where EG-1 did better: when the speaker changed their mind mid-sentence, EG-1 got ${skill('eg1', 'self_correction')} right and Text Edit 2B got ${skill('openwhispr', 'self_correction')}. Spoken lists change the score. Our rules want a spoken list on separate lines, and Text Edit 2B used separate lines in ${model('openwhispr').by_type.spoken_list.good} of the ${lists} lists. A list kept in a sentence can still be readable: without those ${lists} texts, Text Edit 2B scored ${pct(model('openwhispr').good_pct_without_spoken_lists)} and EG-1 ${pct(model('eg1').good_pct_without_spoken_lists)}.`,
    method: 'We ran the published Text Edit 2B file with OpenWhispr’s published instructions, on its own and not inside the app. Those instructions have an optional language line, which we left out. OpenWhispr also offers smaller and larger Text Edit models, and other local and cloud models. We did not test those here.',
  },
  more: [
    ['Learning from your fixes', 'Checks the sentence before reusing a learned fix', 'Adds the corrected word, with Undo'],
    ['Account', 'Not needed', 'Not needed on your computer; needed for its cloud'],
    ['Source code', 'Open source, GPLv3', 'Open source, MIT'],
    ['Intel Macs', 'Not supported', 'Supported, with some features missing'],
    ['Translation', 'With a cloud model you choose', 'With its own shortcut'],
    ['Usage data', 'Anonymous, on until you turn it off', 'Off until you turn it on'],
  ],
  faqs: [
    { q: 'Is OpenWhispr free like EnviousWispr?', a: 'Yes, for dictation on your computer, with no word limit. OpenWhispr also sells cloud plans. EnviousWispr is free with no account or subscription. With your own cloud AI key or plan, in either app, your provider’s charges and limits apply.' },
    { q: 'Can both apps work offline?', a: 'Yes. Download the models first and choose local processing. EnviousWispr transcribes on your Mac and offers local AI polish. OpenWhispr offers local speech and writing models too. Cloud processing in either app needs an internet connection.' },
    { q: 'What does EnviousWispr clean up without AI?', a: 'Fixed rules handle hesitation sounds, dictionary words and English numbers, dates and money. Some rules cover spoken web and email addresses in other languages too. [Spoken punctuation](/help/spoken-punctuation-and-emoji/) works when you turn it on. General grammar repair still uses AI.' },
    { q: 'Does OpenWhispr have local AI polishing?', a: 'Yes. It runs downloadable models on your computer, including its own Text Edit 0.8B, 2B and 4B cleanup models and standard public models. EnviousWispr offers EG-1, S1-mini by Superwhisper, Apple Intelligence on macOS 26 or later, and local Ollama models.' },
    { q: 'How do the self-learning dictionaries differ?', a: 'OpenWhispr compares your edits with the pasted text, filters likely word fixes and saves the corrected spelling as a hint. EnviousWispr checks the edit on your Mac, stores the mishearing too, and checks the sentence before reusing it. Both offer Undo.' },
    { q: 'Was Orukeet less accurate than Parakeet Ultra in your test?', a: 'In this [recorded-audio component test](/benchmarks/openwhispr-2026-11-06.json), yes. 120 English recordings: frozen Ultra baseline 7.09% word errors, downloaded Orukeet engine 10.45%. 960 source-referenced recordings, 24 languages: 10.10% and 19.23%. These model and runtime versions only; no whole-app, speed or universal accuracy ranking.' },
    { q: 'Can OpenWhispr enhance uploaded recordings with AI?', a: 'Yes. An uploaded recording becomes a note, and AI actions can summarize it, pull out action items or apply a template. EnviousWispr’s [file transcription](/help/transcribe-a-file/) can clean up the transcript itself, with the polisher you pick.' },
    { q: 'Where does OpenWhispr offer more functionality?', a: 'It has more models, a batch queue, link imports, AI note actions, a voice assistant and calendar links. It also runs on Windows, Linux, iPhone, iPad and Android. EnviousWispr transcribes one file at a time.' },
    { q: 'Is one app more private than the other?', a: 'Both offer local processing. EnviousWispr keeps transcription audio on your Mac; cloud polish sends your text and cleanup details to the provider you choose. OpenWhispr offers local or cloud transcription and AI. Judge by the route you pick.' },
    { q: 'How much does OpenWhispr cost?', a: 'On your computer, nothing. Pro is $8 a month or $80 a year on desktop, website and Google Play, and $9.99 a month or $99.99 a year through Apple’s App Store. We checked on 21 December 2026.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['Pricing', 'https://openwhispr.com/pricing'], ['Plans and limits', 'https://docs.openwhispr.com/help/plans-and-limits'], ['Release 1.12.7', 'https://github.com/OpenWhispr/openwhispr/releases/tag/v1.12.7'], ['Platforms and source', 'https://github.com/OpenWhispr/openwhispr/blob/v1.12.7/README.md'], ['Model list', 'https://github.com/OpenWhispr/openwhispr/blob/v1.12.7/src/models/modelRegistryData.json'], ['Dictation cleanup', 'https://docs.openwhispr.com/help/dictation/cleanup'], ['Audio upload', 'https://openwhispr.com/audio-to-text-app'], ['Subtitle export', 'https://github.com/OpenWhispr/openwhispr/blob/v1.12.7/src/helpers/transcriptFormatter.js'], ['Meetings', 'https://docs.openwhispr.com/guides/meeting-transcription'], ['Voice assistant', 'https://docs.openwhispr.com/help/agent/voice-agent'], ['Dictionary', 'https://docs.openwhispr.com/help/customise/custom-dictionary'], ['Privacy', 'https://docs.openwhispr.com/help/privacy/where-your-data-goes'], ['iPhone and iPad', 'https://docs.openwhispr.com/platform/mobile'], ['Android', 'https://docs.openwhispr.com/platform/android']] },
  related: [['Wispr Flow', 'wisprflow'], ['Superwhisper', 'superwhisper'], ['FluidVoice', 'fluidvoice'], ['Handy', 'handy']],
};
