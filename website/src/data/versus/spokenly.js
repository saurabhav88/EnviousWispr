// Content for /compare/spokenly/. The page template owns layout; this file owns facts.
// Rival facts checked 2026-12-21:
// spokenly.app/llms.txt and llms-full.txt (system requirements, plans and prices, features, and the docs below),
// spokenly.app/pricing, /open-source (proprietary; Mac 14.4 for meetings), /privacy (dated 16 December 2026), /releases/macos (2.36.13, 21 December 2026),
// /releases/android, /android, /windows, /linux, /blog/audio-to-srt (SRT and VTT export),
// docs: local-model-cleanup (on device, off by default, spoken corrections; Mac needs Apple silicon and macOS 15),
// local-only-mode (what it blocks; the default model, ElevenLabs Scribe, is a cloud one), model-comparison (speech model lists),
// models (your own keys, Ollama, Apple Intelligence), modes (AI Instructions, app and website triggers),
// modes/agentic-actions (Mac only), transcribe-file (several files, speaker labels, export), macos/cli (srt and vtt),
// macos/voice-for-agents (MCP, only in the Mac app from spokenly.app), word-replacements (patterns), custom-dictionary.
// huggingface.co/spokenly/cleanup-1 (the Mac app runs the Core ML version; Windows and Linux run the GGUF file).
// play.google.com/store/apps/details?id=app.spokenly.android (Wear OS dictation).
import { model, pct } from '../cleanup-test.js';

const skill = (key, type) => pct(model(key).by_type[type].good_pct);
const lists = model('eg1').by_type.spoken_list.cases;

export default {
  rival: { name: 'Spokenly', mark: '/home/marks/spokenly.avif' },
  lead: 'Both apps turn your voice into text, and both can do it free on your Mac. Here they are side by side, in eight rounds. We make EnviousWispr, so we also show you where Spokenly wins.',
  answer:
    'Choose EnviousWispr if you want open source dictation with AI polish and meeting notes, all free, with your audio kept on your Mac. Choose Spokenly if you want voice actions, many more speech models, or dictation on Windows, Linux and iPhone too.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'polish', win: 'even', row: 'On-device cleanup, plus your own Modes', head: 'Local cleanup, plus Modes', text: 'Local Model Cleanup removes filler and follows spoken corrections on your computer. It is off at first, and on a Mac needs Apple silicon and macOS 15. Modes add your own AI instructions and model.', visual: { alt: 'A spoken message is cleaned up by Spokenly on the Mac. Several AI choices for Modes are listed below.', where: 'Local Model Cleanup, on your Mac', did: ['Filler', 'Correction'], picksTitle: 'Pick the AI for a Mode', picks: ['Claude', 'GPT', 'Gemini', 'Ollama', 'Apple Intelligence'] }, why: 'Both can clean up free on your Mac. EG-1 starts at macOS 14, and Spokenly’s Modes give you more control.' },
    { id: 'price', win: 'even', row: 'Free for local use, with paid extras', why: 'Local dictation is free in both. Spokenly sells extras and cloud models; EnviousWispr has no paid plan.' },
    { id: 'privacy', win: 'even', row: 'Your choice: on device or cloud', head: 'You pick device or cloud', text: 'Local models keep audio on your device. With Spokenly’s cloud models, audio passes through its servers, which it says do not store recordings. With your key, it goes to your provider. Local Only Mode blocks internet use, except model downloads.', visual: { alt: 'A spoken sentence becomes text on the Mac or in the cloud, depending on the model you pick.', app: 'Spokenly', cloud: 'Cloud model' }, why: 'Both can keep your voice on your Mac. EnviousWispr always does. Spokenly lets you choose.' },
    { id: 'files', win: 'theirs', row: 'Yes, several at once, with subtitles', head: 'A whole stack of files', text: 'Drop in several audio or video files at once. Label the speakers, edit the text, and export text, SRT or VTT. On a Mac, speaker labels can run on the device.', visual: { alt: 'A video is transcribed with two speakers and can be saved as SRT, VTT or text.', formats: ['SRT', 'VTT', 'Text'], note: 'Takes several files at once.' }, why: 'Both make subtitles and label speakers. Spokenly also takes several files at once.' },
    { id: 'meetings', win: 'even', row: 'Yes, on Mac with macOS 14.4 or later', head: 'Record now, transcribe after', text: 'On a Mac, it records your microphone and the call sound, with no bot in the call. You can transcribe the saved recording later, with a local or a cloud model.', visual: { alt: 'Spokenly records a meeting on the Mac, and you transcribe it afterwards.', app: 'Spokenly', none: 'Record, then transcribe', foot: 'Mac, macOS 14.4 or later. No bot.' }, why: 'Both record a meeting on a Mac with no bot. EnviousMeet is still in Beta.' },
    { id: 'say', win: 'theirs', row: 'Yes, voice actions on Mac', head: 'Your voice can run things', text: 'On a Mac, a Mode with Agentic Actions can search Google or YouTube, ask ChatGPT or Claude, open apps, or run a Shortcut. The app from spokenly.app can also quit apps and press keys.', visual: { alt: 'You ask for coffee near the station, and a Spokenly Mode runs a Google search.', say: 'search for coffee near the station', app: 'Agentic Actions', items: ['Ask ChatGPT or Claude', 'Open an app', 'Run a Shortcut'], add: 'Google Search', when: 'now', note: 'On Mac, in a Mode you set up.' }, why: 'Spokenly can act on what you say. EnviousWispr does not.' },
    { id: 'devices', win: 'theirs', row: 'Mac, Windows, Linux, iPhone, iPad, Android, watches', head: 'Desktop, phone and watch', text: 'There is also a Chrome extension. A phone or Apple Watch can type into your computer, without limit on Local+ or Pro. Settings can sync on those plans too.', visual: { devices: [['Mac', 'lap'], ['Windows', 'lap'], ['Linux', 'lap'], ['iPhone', 'phone'], ['iPad', 'pad'], ['Android', 'phone'], ['Apple Watch', 'watch'], ['Wear OS', 'watch']] }, why: 'Spokenly runs on many more devices.' },
    { id: 'models', win: 'theirs', row: 'Many, local and cloud', head: 'A very long list', text: 'Parakeet, Cohere, Whisper and more run on your device. Scribe, Soniox, Nova-3 and others run in the cloud, with Pro or, for some, your own key. Some local models need Apple silicon.', visual: { alt: 'Spokenly lists more than 30 speech models, on the device and in the cloud.', count: '30+', unit: 'speech models in its docs', models: ['Parakeet Ultra', 'Cohere Transcribe 2', 'Whisper', 'Nemotron 3.5', 'Bark 3.0', 'Scribe', 'Soniox', 'Nova-3', 'Grok STT', 'GPT Transcribe'], note: 'Local models are free.' }, why: 'Spokenly has far more speech models to pick from.' },
  ],
  cost: {
    big: '$0', per: 'to Spokenly for local models or your own keys. Your provider bills key use.',
    facts: [['Local+, paid once', '$39'], ['Pro, with cloud models', '$15 a month, or $144 a year']],
  },
  test: {
    keys: ['spokenly'],
    heading: ['EG-1 and Cleanup 1,', 'same dictations.'],
    copy: `We tested Spokenly Cleanup 1, the model behind Local Model Cleanup. It left ${skill('spokenly', 'clean')} of already clean texts correct, and got ${skill('spokenly', 'numbers_dates')} of number and date texts right. In English, it made fewer serious mistakes than EG-1 Micro. EG-1 did better when the speaker changed their mind: ${skill('eg1', 'self_correction')}, against ${skill('spokenly', 'self_correction')}. On texts that only needed the ums removed, EG-1 got ${skill('eg1', 'fillers_only')} and Cleanup 1 got ${skill('spokenly', 'fillers_only')}; our filler step ran before EG-1. Spoken lists change the score: our rules want separate lines, and none of Cleanup 1’s answers to the ${lists} list texts passed. A list kept in a sentence can still be readable. Without those texts, Cleanup 1 scores ${pct(model('spokenly').good_pct_without_spoken_lists)} and EG-1 ${pct(model('eg1').good_pct_without_spoken_lists)}.`,
    method: 'We ran the published Cleanup 1 file for Windows and Linux with Spokenly’s published instructions, on its own and not inside the app. On the Mac, Spokenly uses another version of the same model. The feature is off by default. We did not test Spokenly’s Modes, or its other local and cloud AI options.',
  },
  more: [
    ['Account', 'Not needed', 'Not needed for local models or your own keys'],
    ['Source code', 'Open source, GPLv3', 'Closed'],
    ['Speech model at the start', 'A local one, on your Mac', 'A cloud one by default'],
    ['Custom words', 'Learns from your fix, matches words that sound alike', 'Find and replace with patterns, word hints for some models'],
    ['Coding agents', 'No dedicated plugin', 'Voice answers and transcript search over MCP, in the Mac app from spokenly.app'],
    ['Older Macs', 'Apple Silicon, macOS 14 or later', 'macOS 13.3 or later, Intel too, with limits'],
  ],
  moving: {
    heading: ['Bring your words', 'with you.'],
    steps: [
      ['Download EnviousWispr', 'It is free. There is no sign-up.'],
      ['Open Dictionary, then Your Words', 'Click Import and pick Spokenly.'],
      ['Check the list and save', 'You see each word first. Rules written as patterns are skipped.'],
    ],
    link: ['/help/importing-and-exporting-custom-words/', 'Read the import guide'],
  },
  faqs: [
    { q: 'Is EnviousWispr free, like Spokenly?', a: 'Yes, and EnviousWispr has no paid plan. Spokenly is free with local models. With your own API key it adds no fee, but the provider bills you. It also sells Local+ for $39 once, and Pro for $15 a month or $144 a year.' },
    { q: 'How is EnviousWispr different from Spokenly?', a: 'EnviousWispr is open source and always transcribes on your own device. It runs on Mac and Android. Spokenly is closed source, adds voice actions and many more models, and also runs on Windows, Linux and iPhone.' },
    { q: 'Is Spokenly open source?', a: 'No. Spokenly’s own site says it is not open source and not on GitHub, though it is free to use with local models. EnviousWispr is open source under GPLv3, so anyone can read the code.' },
    { q: 'Does Spokenly have AI cleanup like EnviousWispr’s EG-1?', a: 'Yes. Local Model Cleanup is a small on-device model, off by default. On a Mac it needs Apple silicon and macOS 15. Modes can also clean text with your own instructions. EG-1, our own free model, runs on macOS 14 or later.' },
    { q: 'Can I use EnviousWispr completely offline?', a: 'Yes. After the model downloads, transcription needs no internet. AI polish can work offline too, with EG-1, S1-mini by Superwhisper, a downloaded Ollama model, or Apple Intelligence on macOS 26 or later.' },
    { q: 'Can I import my Spokenly custom words into EnviousWispr?', a: 'Yes. [Import](/help/importing-and-exporting-custom-words/) reads your Spokenly words on your Mac and changes nothing in Spokenly. You check the list before it is saved. Rules written as patterns are skipped.' },
    { q: 'Does Spokenly run on Windows or iOS?', a: 'Yes. Spokenly runs on Windows and iPhone, and also on Mac, Linux and Android. EnviousWispr runs on Apple Silicon Macs and Android phones, and a Windows app is on its way.' },
    { q: 'What is Spokenly’s MCP integration for?', a: 'It lets Claude Code, Codex or Cursor ask you a question, and you answer by voice, using `ask_user_dictation`. Since version 2.36.11, MCP can also read and search your transcripts. It is in the Mac app from spokenly.app, not the Mac App Store version.' },
    { q: 'Can I switch from Spokenly to EnviousWispr easily?', a: 'Yes. Download EnviousWispr, choose your shortcut key, and [import your Spokenly words](/help/importing-and-exporting-custom-words/) from Dictionary, then Your Words. Check the list and save.' },
    { q: 'Does Spokenly work on a Mac?', a: 'Yes. It needs macOS 13.3 or later, on Apple silicon or Intel. Some features need Apple silicon, and meeting recording needs macOS 14.4. EnviousWispr needs Apple Silicon and macOS 14 or later.' },
    { q: 'What are some Spokenly alternatives?', a: 'EnviousWispr is free and open source on Apple Silicon Macs. [Handy](/compare/handy/) is free, open source, and also runs on Windows and Linux. [Superwhisper](/compare/superwhisper/) has custom writing modes. Apple Dictation is already on your Mac.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['Plans and features', 'https://spokenly.app/llms.txt'], ['Pricing', 'https://spokenly.app/pricing'], ['Local cleanup', 'https://spokenly.app/docs/local-model-cleanup'], ['Local Only Mode', 'https://spokenly.app/docs/local-only-mode'], ['Privacy', 'https://spokenly.app/privacy'], ['File transcription', 'https://spokenly.app/docs/transcribe-file'], ['Subtitles', 'https://spokenly.app/blog/audio-to-srt'], ['Modes', 'https://spokenly.app/docs/modes'], ['Voice actions', 'https://spokenly.app/docs/modes/agentic-actions'], ['Speech models', 'https://spokenly.app/docs/model-comparison'], ['Open source', 'https://spokenly.app/open-source'], ['Android', 'https://spokenly.app/android'], ['Changelog', 'https://spokenly.app/releases/macos']] },
  related: [['Superwhisper', 'superwhisper'], ['Wispr Flow', 'wisprflow'], ['Handy', 'handy'], ['FluidVoice', 'fluidvoice']],
};
