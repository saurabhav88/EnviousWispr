// Content for /compare/typewhisper/. The page template owns layout; this file owns facts.
// TypeWhisper facts checked 2026-12-21. Mac source read at release v1.8.3 (published 2026-11-12),
// github.com/TypeWhisper/typewhisper-mac. Windows release v1.3.0, github.com/TypeWhisper/typewhisper-win.
// - Polish: TypeWhisper/Models/Workflow.swift (templates; the Cleaned Text prompt deletes fillers and keeps
//   only the final version of a self-correction) and typewhisper.com/en/docs/mac/workflows/ (AI providers).
// - Price: typewhisper.com/en/pricing (GPLv3 core, no account; Commercial from EUR 5 a month, Individual and
//   Team also sold as Lifetime). Gates: TypeWhisper/Views/PremiumFeatureOverview.swift, README "Premium".
// - Models: add-on pages at typewhisper.com/en/addons/ with a Mac edition that runs locally: Parakeet,
//   WhisperKit, Apple Speech (macOS 26), Cohere (local), Qwen3 ASR, Voxtral, Granite, Canary, GigaAM,
//   SOV-Transcribe (1.8.3+, Apple silicon, 32 GB or more; tag plugin-sov-transcribe-v1.0.0).
//   Community add-ons are not counted. Apart from Apple Speech, these need Apple silicon (manifests, add-on pages).
// - Files: Services/WatchFolderService.swift (md, txt, srt, vtt), Services/SubtitleExporter.swift,
//   typewhisper.com/en/docs/mac/file-transcription/. Speaker detection: Views/SpeakerDetectionToggle.swift.
// - Cloud diarization: TypeWhisperPluginSDK/Plugins/AssemblyAIPlugin labels speakers with the user's key
//   and no license check, so only on-Mac speaker detection is called paid.
// - Privacy: typewhisper.com/en/privacy (no telemetry by default; cloud engines only if you set one up).
// - Dictionary: ViewModels/HistoryViewModel.swift saveEditing() learns with no license check.
//   ViewModels/DictationViewModel.swift gates learning after insertion on a Commercial license;
//   PremiumFeatureOverview.swift leaves it out of the App Store edition.
// - Meetings: typewhisper.com/en/docs/mac/features/ (Recorder), README "Premium" (meeting automation).
// - Devices: typewhisper.com/en/ and /en/android/ (Google Play), App Store id6759319267 (iPhone, iPad,
//   Apple Watch transfer), README (universal binary, macOS 14, Homebrew, Mac App Store).
// - Import: our adapter reads ~/Library/Application Support/TypeWhisper. The App Store edition is
//   sandboxed and keeps its data elsewhere, so the page says "direct download".
export default {
  rival: { name: 'TypeWhisper', mark: '/home/marks/typewhisper.png' },
  lead: 'TypeWhisper and EnviousWispr both turn speech into text, have open source Mac apps and a free core. We make EnviousWispr, so we also show you where TypeWhisper wins.',
  answer:
    'Choose EnviousWispr if you want AI cleanup with no workflow to build, plus free speaker labels and, in Beta, meeting summaries that can be made on your Mac (EG-M needs 16 GB of memory). Choose TypeWhisper if you want more speech engines, watched folders, workflows you shape yourself, or an app for Windows, iPhone or iPad.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'polish', win: 'ours', row: 'Workflows, with an AI you set up', head: 'Workflows do the cleanup', text: 'Make a workflow, pick the Cleaned Text preset and connect an AI, on your Mac or in the cloud. Other presets write email replies, meeting notes, checklists and translations.', visual: { alt: 'A spoken message goes through the Cleaned Text workflow to the AI you chose, which keeps the correction.', where: 'Cleaned Text workflow, your AI', did: ['Filler', 'Correction'], picksTitle: 'AI choices include', picks: ['Apple Intelligence', 'Local LLM', 'Groq', 'OpenAI', 'xAI', 'Gemini', 'Claude', 'OpenAI Compatible'] }, why: 'EnviousWispr has no workflow to build. TypeWhisper gives you more kinds of rewrite.' },
    { id: 'price', win: 'ours', row: 'Free core, paid Premium extras', why: 'EnviousWispr has no paid tier. TypeWhisper keeps some extras for paid licenses.' },
    { id: 'models', win: 'theirs', row: '10 local engines, plus cloud', head: 'A wide shelf of engines', text: 'TypeWhisper has ten local engines for Apple silicon Macs, from Parakeet and WhisperKit to Voxtral and Canary. SOV-Transcribe needs 32 GB of memory. Cloud engines work with your own account or key.', visual: { alt: 'A shelf of the ten local speech engines TypeWhisper offers on a Mac.', count: 10, unit: 'local engines on Mac', models: ['Parakeet', 'WhisperKit', 'Apple Speech', 'Cohere', 'Qwen3 ASR', 'Voxtral', 'Granite', 'Canary', 'GigaAM', 'SOV-Transcribe'], note: 'Most need Apple silicon. Apple Speech needs macOS 26, SOV-Transcribe 32 GB.' }, why: 'TypeWhisper gives you far more engines to choose from.' },
    { id: 'files', win: 'theirs', row: 'Yes, with watched folders and subtitles', head: 'It can watch a folder', text: 'Drop in many files, or let a watched folder save Markdown, text, SRT or WebVTT. Speaker detection on your Mac needs a paid license. Some cloud engines can label speakers too.', visual: { alt: 'A transcript with times, ready to be saved as Markdown, text, SRT or WebVTT.', speakers: false, formatsTitle: 'A watched folder saves', formats: ['SRT', 'VTT', 'MD', 'TXT'], note: 'Speaker detection on the Mac is paid.' }, why: 'TypeWhisper handles new files on its own. Its speaker detection on the Mac is paid, though.' },
    { id: 'privacy', win: 'even', row: 'On your Mac, or a cloud engine', head: 'You pick where it runs', text: 'With a local engine, your Mac turns speech into text. Pick a cloud engine instead and your audio goes to that provider. TypeWhisper says it collects no telemetry by default.', visual: { alt: 'A spoken sentence is turned into text by TypeWhisper on the Mac, or by a cloud engine you choose.', app: 'TypeWhisper', cloud: 'Cloud engine', choices: ['Local engine', 'Cloud engine'] }, why: 'Both can stay on your Mac. TypeWhisper also lets you pick a cloud speech engine.' },
    { id: 'dictionary', win: 'ours', row: 'Learning in other apps is paid', head: 'Free by hand, paid to watch', text: 'Add words yourself, or fix a History entry and it saves the correction. Learning from your edits in other apps needs a paid license and the direct download.', visual: { alt: 'You fix a name, and TypeWhisper, with a paid license, saves the correction to its dictionary.', toast: 'Saved to Dictionary' }, why: 'EnviousWispr learns from a fix in your app for free.' },
    { id: 'meetings', win: 'even', row: 'Yes, records mic and system audio', head: 'A recorder for any call', text: 'The Recorder captures your mic, system audio or both, and saves a transcript. Calendar reminders, automatic recording and speaker detection on the Mac need a paid license.', visual: { alt: 'TypeWhisper’s Recorder takes the microphone and system audio and saves a transcript.', app: 'Recorder', none: 'Mic and system audio', foot: 'Saved with a transcript.' }, why: 'EnviousMeet labels speakers on your Mac for free. TypeWhisper can start from your calendar, when paid.' },
    { id: 'devices', win: 'theirs', row: 'Mac, Windows, iPhone, iPad, Android', head: 'On more of your devices', text: 'TypeWhisper has apps for Mac, Windows, iPhone, iPad and Android, and takes recordings from Apple Watch. Intel Macs work too, mainly with cloud engines. Dictionary sync needs a paid license.', visual: { devices: [['Mac', 'lap'], ['Windows', 'lap'], ['iPhone', 'phone'], ['iPad', 'pad'], ['Android', 'phone'], ['Apple Watch', 'watch']] }, why: 'TypeWhisper runs on Windows, iPhone, iPad and Intel Macs today.' },
  ],
  cost: {
    big: '€0', per: 'Open source core, with no account',
    facts: [['Commercial license', 'From €5 a month, or pay once for life'], ['What it adds', 'Learning from edits, sync, speaker detection on the Mac, calendar recording']],
  },
  more: [
    ['Account', 'Not needed', 'Not needed for the free core'],
    ['Source code', 'Open source, GPLv3', 'Mac and Windows: open source, GPLv3, or a commercial license'],
    ['Intel Macs', 'Not supported', 'Supported'],
    ['Oldest macOS', 'macOS 14', 'macOS 14'],
    ['Words while you speak', 'Yes, on by default', 'With engines that support it'],
    ['Removes ums without AI', 'Yes, on by default', 'With the Filler Words add-on'],
    ['Translation', 'Separate key, with a cloud model', 'Apple Translate (macOS 15+) or an AI'],
  ],
  moving: {
    heading: ['Bring your words', 'with you.'],
    steps: [
      ['Download EnviousWispr', 'It is free. There is no sign-up.'],
      ['Open Dictionary, then Your Words', 'Click Import and pick TypeWhisper. It reads the direct download version.'],
      ['Check the list and save', 'You see each word first. Snippets have their own Import button.'],
    ],
    link: ['/help/importing-and-exporting-custom-words/', 'Read the import guide'],
  },
  faqs: [
    { q: 'Is EnviousWispr free, like TypeWhisper?', a: 'Yes. Both have a free, open source core under GPLv3. TypeWhisper also sells a Commercial license, from €5 a month, with extras such as learning from edits, sync and speaker detection on the Mac. EnviousWispr has no paid tier.' },
    { q: 'How is EnviousWispr different from TypeWhisper?', a: 'EnviousWispr cleans up your words with no workflow to build, and labels speakers on your Mac for free. TypeWhisper offers many more speech engines, watched folders and workflows you shape, and runs on more devices.' },
    { q: 'Does TypeWhisper have AI cleanup like EnviousWispr’s EG-1?', a: 'Yes, through Workflows. Its Cleaned Text preset removes filler words and keeps your final version when you correct yourself. You connect the AI: Apple Intelligence, a local model or a cloud provider. EG-1 is our own model, free, on your Mac.' },
    { q: 'Can I use EnviousWispr completely offline?', a: 'Yes. After you download the models, transcription works with no internet. AI polish can work offline too with a local choice, such as EG-1, our own model, free, on your Mac.' },
    { q: 'Is EnviousWispr open source like TypeWhisper?', a: 'Yes, under the same GPLv3 license. TypeWhisper also offers a Commercial license for people who need other terms. EnviousWispr has no such option.' },
    { q: 'Can I import my TypeWhisper custom words into EnviousWispr?', a: 'Yes, [import your custom words](/help/importing-and-exporting-custom-words/) from the direct download of TypeWhisper on the same Mac. Switched-off entries are skipped. Case sensitivity comes across, match strictness does not. TypeWhisper’s files are not changed.' },
    { q: 'Does TypeWhisper run on Windows?', a: 'Yes. TypeWhisper has a Windows app, and apps for iPhone, iPad and Android too. EnviousWispr runs on Apple Silicon Macs and Android phones, and its Windows app is on its way.' },
    { q: 'Which speech engines does each app use?', a: 'EnviousWispr has Parakeet Ultra, Cohere Large, Cohere Small and Whisper. TypeWhisper on Apple silicon Macs offers Parakeet, WhisperKit, Apple Speech, Cohere, Qwen3 ASR, Voxtral, Granite, Canary, GigaAM and SOV-Transcribe, plus cloud engines. Apple Speech needs macOS 26, and SOV-Transcribe needs 32 GB of memory.' },
    { q: 'Can I switch from TypeWhisper to EnviousWispr easily?', a: 'Yes. Install EnviousWispr, choose your shortcut and import words and [snippets](/help/using-snippets/) from TypeWhisper’s direct download. Your workflows stay behind, and so do snippets with placeholders other than date, time or clipboard.' },
    { q: 'Is TypeWhisper free?', a: 'Yes, the core app is free under GPLv3 and needs no account. Extras such as learning from edits in other apps, sync, speaker detection on the Mac and calendar recording need a paid license.' },
    { q: 'Is there a TypeWhisper for Mac?', a: 'Yes. It needs macOS 14 or later and runs on Apple silicon and Intel Macs. Get it as a direct download, with Homebrew or from the Mac App Store. The App Store version leaves out learning from edits in other apps.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['TypeWhisper website', 'https://www.typewhisper.com/en/'], ['Pricing', 'https://www.typewhisper.com/en/pricing/'], ['Privacy', 'https://www.typewhisper.com/en/privacy/'], ['Mac docs', 'https://www.typewhisper.com/en/docs/mac/features/'], ['File transcription', 'https://www.typewhisper.com/en/docs/mac/file-transcription/'], ['Workflows', 'https://www.typewhisper.com/en/docs/mac/workflows/'], ['Add-ons', 'https://www.typewhisper.com/en/addons/'], ['Mac release 1.8.3', 'https://github.com/TypeWhisper/typewhisper-mac/releases/tag/v1.8.3'], ['Mac source code', 'https://github.com/TypeWhisper/typewhisper-mac/tree/v1.8.3'], ['Windows release 1.3.0', 'https://github.com/TypeWhisper/typewhisper-win/releases/tag/v1.3.0'], ['Android', 'https://www.typewhisper.com/en/android/'], ['App Store', 'https://apps.apple.com/us/app/typewhisper-app/id6759319267']] },
  related: [['Handy', 'handy'], ['FluidVoice', 'fluidvoice'], ['Superwhisper', 'superwhisper'], ['MacWhisper', 'macwhisper']],
};
