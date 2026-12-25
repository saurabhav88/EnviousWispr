// Content for /compare/handy/. The page template owns layout; this file owns facts.
// Handy facts checked 2026-12-21 at release v0.10.3 (published 2026-12-07), github.com/cjpais/Handy:
// - AI post-processing: off by default, under Experimental Features, its own shortcut
//   (src-tauri/src/settings.rs, AdvancedSettings.tsx, handy.computer/docs/post-processing). Provider
//   names and the built-in "Improve Transcriptions" prompt: settings.rs. Apple Intelligence is offered
//   on Apple silicon Macs only.
// - Models: src-tauri/src/catalog/catalog.json has 78 entries with role "asr" that the app offers
//   (catalog/mod.rs is_offered). VAD, language ID, turn and diarization entries are not counted.
// - Cancel: src-tauri/src/actions.rs and managers/audio.rs cancel_recording discard the samples
//   before any History entry is saved. The cancel shortcut is off on Linux (src-tauri/src/shortcut/mod.rs).
// - No source says the built-in prompt resolves a self-correction, so the polish picture has none
//   (`plain`).
// - Files: commands/history.rs, managers/transcription_jobs.rs and history.rs (save_file_entry sets
//   post_process_requested to false). Full search of src/ and src-tauri/src found no SRT, VTT, save
//   dialog, text export or speaker labels.
// - Meetings: full search of src/, src-tauri/src, src-tauri/swift and the manifests found no meeting
//   or system-audio recorder.
// - Custom words are typed in (CustomWords.tsx, its only writer in the app).
// - Filler removal on by default, translate to English, history limit 5: settings.rs.
// - macOS 10.15 minimum: src-tauri/tauri.conf.json. Platforms: v0.10.3 release assets.
// - No account, local transcription, cloud text goes to the chosen provider: handy.computer/privacy.
export default {
  rival: { name: 'Handy', mark: '/home/marks/handy.png' },
  lead: 'Handy and EnviousWispr are both free, open-source apps that turn speech into text on your own computer. Compare them across AI polish, languages, platforms, and everyday dictation.',
  answer:
    'Choose EnviousWispr if you want AI polish on your normal key, Undo after a cancel, subtitle files and meeting notes on your Mac. Choose Handy if you want a much longer list of speech models, or you use Windows, Linux or an Intel Mac.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'polish', win: 'ours', row: 'Optional, on a second shortcut', head: 'A second shortcut for AI', text: 'Turn it on under Experimental Features and pick a provider. A second shortcut then runs your words through a prompt, which you can edit. Your usual shortcut skips the AI.', visual: { alt: 'A spoken message is sent to the AI provider you chose, using a second shortcut.', plain: true, where: 'Second shortcut, your provider', did: ['Filler', 'Punctuation'], picksTitle: 'AI providers you can pick', picks: ['OpenAI', 'Anthropic', 'OpenRouter', 'Groq', 'Cerebras', 'Z.AI', 'AWS Bedrock (Mantle)', 'Apple Intelligence', 'Custom'] }, why: 'EnviousWispr polishes on your normal key. Handy keeps AI on a separate one.' },
    { id: 'models', win: 'theirs', row: '78, all on your computer', head: '78 models to try', text: 'Handy’s catalog lists 78 speech models, from Parakeet and Whisper to Moonshine and Voxtral. Download the ones you want and switch between them.', visual: { alt: 'A shelf of speech model families in Handy, with a count of 78 models.', count: 78, models: ['Parakeet', 'Whisper', 'Canary', 'Cohere', 'Nemotron', 'Moonshine', 'Voxtral', 'Qwen3-ASR', 'SenseVoice', 'GigaAM', 'Granite', 'Fun-ASR'], note: 'Family names from Handy’s catalog. There are more.' }, why: 'Handy gives you far more models to choose from.' },
    { id: 'privacy', win: 'even', row: 'Stays on your computer', head: 'It stays on your computer', text: 'Handy turns speech into text on your computer. Cloud cleanup is off until you set it up. If you use it, your text goes straight to the provider you chose.', visual: { alt: 'A spoken sentence is turned into text on the computer by Handy, with the Wi-Fi off.', app: 'Handy' }, why: 'Both turn your speech into text on your own computer.' },
    { id: 'dictionary', win: 'ours', row: 'You type words in', head: 'Type the word in', text: 'Add names and special terms to Custom Words. Supported models use them to recognize speech. Handy’s close-spelling fix works with words made of the letters A to Z and numbers.', visual: { alt: 'A name is typed into the Custom Words list in Handy and added.', app: 'Custom words', list: ['Kubernetes', 'Nguyen', 'Raycast'], note: 'You add each word yourself.' }, why: 'EnviousWispr learns from your correction. In Handy you type the word in.' },
    { id: 'rescue', win: 'ours', row: 'The recording is discarded', head: 'Cancel means cancel', text: 'On Mac and Windows, press Escape while recording, or your own cancel key, and Handy throws the audio away. It is not written out and it does not reach History.', visual: { alt: 'Handy’s History lists finished dictations. A cancelled recording is not added.', items: [['Can we move lunch to one?', 'Earlier today'], ['Notes for the Friday demo.', 'Yesterday']], note: 'A cancelled recording is not added here.' }, why: 'EnviousWispr offers the words back. Handy lets them go.' },
    { id: 'files', win: 'ours', row: 'Yes, several at once, as text in History', head: 'Files become text in History', text: 'Pick or drop audio and video files, several at once. Each one lands in History, ready to copy. Files skip AI cleanup, and there are no speaker labels or subtitle export.', visual: { alt: 'The text of a video in Handy’s History, with a button to copy it. No speaker names and no subtitle file.', speakers: 'none', formatsTitle: 'In History', formats: ['Copy the text'], note: 'No speaker names and no subtitle files.' }, why: 'EnviousWispr adds speakers, AI polish and subtitle files.' },
    { id: 'meetings', win: 'ours', row: 'No meeting recorder', head: 'Built for dictation', text: 'Handy has no meeting recorder. If you record a meeting with another tool, you can give Handy the file and get the text.', visual: { alt: 'Handy has dictation and file transcripts, and no meeting recorder.', app: 'Handy', none: 'Dictation and files', foot: 'No meeting recorder.' }, why: 'EnviousMeet records the meeting and writes the notes.' },
    { id: 'price', win: 'even', row: 'Free', why: 'Both are free and open source.' },
    { id: 'devices', win: 'theirs', row: 'Mac, Windows, Linux', head: 'Mac, Windows and Linux', text: 'Handy has builds for Apple silicon and Intel Macs. It also has Windows and Linux builds, for both x64 and Arm.', visual: { devices: [['Mac', 'lap'], ['Windows', 'lap'], ['Linux', 'lap']] }, why: 'Handy runs on Windows, Linux and Intel Macs today.' },
  ],
  cost: {
    big: '$0', per: 'Free and open source, with no account',
    facts: [['Word limit', 'None'], ['Cloud AI, if you choose one', 'You pay the provider directly']],
  },
  more: [
    ['Account', 'Not needed', 'Not needed'],
    ['Source code', 'Open source, GPLv3', 'Open source, MIT'],
    ['Oldest macOS', 'macOS 14', 'macOS 10.15'],
    ['Words while you speak', 'Yes, on by default', 'With streaming models'],
    ['Removes ums without AI', 'Yes, on by default', 'Yes, on by default'],
    ['Translation', 'Separate key, with a cloud model', 'Into English, with some models'],
    ['Dictation history', 'Kept until you delete it', 'Last 5 by default, adjustable'],
  ],
  moving: {
    heading: ['Bring your words', 'with you.'],
    steps: [
      ['Download EnviousWispr', 'It is free. There is no sign-up.'],
      ['Open Dictionary, then Your Words', 'Click Import and pick Handy.'],
      ['Check the list and save', 'You see each word before it joins your dictionary.'],
    ],
    link: ['/help/importing-and-exporting-custom-words/', 'Read the import guide'],
  },
  faqs: [
    { q: 'Is EnviousWispr free, like Handy?', a: 'Yes. Both apps are free and open source, with no account. EnviousWispr has no word limit. If you choose a paid cloud AI for polish or meeting summaries, you pay that provider.' },
    { q: 'How is EnviousWispr different from Handy?', a: 'EnviousWispr polishes on your normal key, brings back cancelled recordings, makes subtitle files and records meetings. Handy offers many more speech models and also runs on Windows, Linux and Intel Macs.' },
    { q: 'Does Handy have AI cleanup or polish?', a: 'Yes. It is called Post-Processing. You turn it on under Experimental Features, choose a provider and use a second shortcut. It comes with a ready-made prompt that you can edit.' },
    { q: 'Can I use EnviousWispr completely offline?', a: 'Yes. After you download the models, transcription works with no internet. AI polish works offline too with a local choice, such as EG-1, our own model, free, on your Mac.' },
    { q: 'Is EnviousWispr open source like Handy?', a: 'Yes, under a different license. EnviousWispr uses GPLv3, so shared changes must stay open. Handy uses MIT, which allows use in closed products too.' },
    { q: 'Can I import my Handy custom words into EnviousWispr?', a: 'Yes. EnviousWispr can [import your custom words](/help/importing-and-exporting-custom-words/) from Handy on the same Mac. You review the list before anything is added, and Handy’s files are not changed.' },
    { q: 'Does EnviousWispr work on Windows or Linux like Handy?', a: 'Not today. EnviousWispr runs on Apple Silicon Macs and Android phones, and a Windows app is on its way. Handy runs on Mac, Windows and Linux now.' },
    { q: 'What Mac do I need for EnviousWispr?', a: 'You need a Mac with Apple Silicon, M1 or later, and macOS 14 Sonoma or later. Intel Macs are not supported. Handy does support Intel Macs.' },
    { q: 'Which speech engines does each app use?', a: 'EnviousWispr has Parakeet Ultra, Cohere Large, Cohere Small and Whisper. Handy’s catalog lists 78 models, including Parakeet, Whisper, Canary, Cohere, Moonshine, Voxtral and SenseVoice. Both turn speech into text on your computer.' },
    { q: 'Can I switch from Handy to EnviousWispr easily?', a: 'Yes. Install EnviousWispr, set your key and import your Handy custom words. Handy’s filler word list, prompts and settings stay behind.' },
    { q: 'Does Handy work on Mac?', a: 'Yes. Handy has separate downloads for Apple silicon Macs and Intel Macs. It also runs on Windows and Linux.' },
    { q: 'Is Handy free?', a: 'Yes. Handy is free and open source under the MIT license, and it needs no account. If you add a paid cloud provider for cleanup, you pay that provider.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['Handy website', 'https://handy.computer'], ['Release v0.10.3', 'https://github.com/cjpais/Handy/releases/tag/v0.10.3'], ['Source code', 'https://github.com/cjpais/Handy/tree/v0.10.3'], ['Model catalog', 'https://github.com/cjpais/Handy/blob/v0.10.3/src-tauri/src/catalog/catalog.json'], ['Post-processing', 'https://handy.computer/docs/post-processing'], ['Privacy', 'https://handy.computer/privacy'], ['Downloads', 'https://handy.computer/download']] },
  related: [['FluidVoice', 'fluidvoice'], ['Wispr Flow', 'wisprflow'], ['Superwhisper', 'superwhisper'], ['MacWhisper', 'macwhisper']],
};
