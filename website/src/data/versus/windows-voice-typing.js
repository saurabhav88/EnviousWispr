// Content for /compare/windows-voice-typing/. The page template owns layout; this file owns facts.
// Microsoft Windows 11 Voice Typing & Voice Access facts checked 2027-01-01 at official Microsoft Support pages:
// - "Use voice typing to talk instead of type on your PC" (support.microsoft.com/en-us/accessibility/windows/use-voice-typing-to-talk-instead-of-type-on-your-pc):
//   Win + H or touch keyboard mic; uses online speech recognition powered by Azure Speech services; requires internet,
//   working mic, cursor in text box; echo cancellation; 46 supported languages & regional variants (6 English locales);
//   settings: launcher, automatic punctuation, filter profanity, default mic, wait time before acting;
//   Fluid dictation (Copilot+ PCs only, English locales, on-device Phi Silica SLM via Windows Update, "Revert" / "Undo that" / Ctrl+Z);
//   voice typing commands ("Delete that", "Select that", Stop/Pause, Enter/Backspace/Tab/Space).
// - "Speech, voice activation, inking, typing, and privacy" (support.microsoft.com/en-us/windows/privacy/speech-voice-activation-inking-typing-and-privacy):
//   Voice typing converts speech using online speech recognition; turning off Online speech recognition stops Voice typing;
//   optional voice clip contribution (unavailable on work/school accounts); Inking & typing personalization word list
//   associated with Microsoft account; Windows 10 support ended October 14, 2025.
// - "Fluid dictation" (support.microsoft.com/en-us/accessibility/windows/voice-access/fluid-dictation):
//   Copilot+ PC + English locales, automatic grammar/punctuation/filler cleanup.
// - Voice access offline use & supported languages (learn.microsoft.com/en-us/answers/questions/4123211/voice-access-for-offline-use,
//   support.microsoft.com/en-us/accessibility/windows/voice-access/voice-access-command-list):
//   on-device offline recognition after initial download in 6 languages (English, Spanish, French, German, Chinese, Japanese).
export default {
  platform: 'windows',
  rival: { name: 'Windows Voice Typing', mark: '/home/marks/windows-voice-typing.svg' },
  lead: 'Windows 11 already includes Voice Typing with Win + H. EnviousWispr keeps your voice offline on 64-bit Intel or AMD PCs running Windows 11 and adds EG-1 AI polish, file transcription, and meeting notes.',
  answer:
    'Choose EnviousWispr if you want offline dictation in 99+ languages, EG-1 AI cleanup without a Copilot+ PC, file subtitles, and EnviousMeet Beta on Windows 11. Choose Windows Voice Typing if you want nothing to install, built-in voice editing commands, or Windows 10 support.',
  rounds: [
    {
      id: 'setup',
      win: 'theirs',
      row: 'Already in Windows 11',
      head: 'Already there with Win + H',
      text: 'Voice typing comes with Windows 11 and Windows 10. Turn on Online speech recognition in Privacy & security, place your cursor in a text box, and press Windows key + H.',
      visual: {
        alt: 'Three steps in Windows 11: turn on Online speech recognition, click inside a text box, and press Windows key + H.',
        app: 'Windows 11',
        steps: ['Online speech recognition on', 'Click inside a text box', 'Press Windows key + H'],
      },
      why: 'Windows Voice Typing requires nothing extra to install. EnviousWispr needs a quick setup and model download first.',
    },
    {
      id: 'privacy',
      win: 'ours',
      row: 'Cloud for Voice typing; Voice access offline',
      head: 'Voice typing sends audio to Azure',
      text: 'Windows Voice Typing uses Microsoft’s Azure Speech cloud and requires the internet. Turning off Online speech recognition stops it. For offline dictation in six languages, Windows 11 offers Voice access instead.',
      visual: {
        alt: 'Windows 11 sends Voice typing speech to Azure Speech in the cloud, or runs Voice access offline in select languages.',
        app: 'Windows 11',
        cloud: 'Azure Speech',
        choices: ['Voice access (offline)', 'Voice typing (cloud)'],
      },
      why: 'EnviousWispr keeps your audio on your PC across every supported model and language, with no internet required.',
    },
    {
      id: 'polish',
      win: 'ours',
      row: 'Auto-punctuation; Fluid dictation on Copilot+ PCs',
      head: 'Punctuation, or Fluid dictation on Copilot+ PCs',
      text: 'Standard Windows 11 PCs get optional automatic punctuation and profanity filtering. On Copilot+ PCs with an NPU, Fluid dictation adds on-device Phi Silica grammar and filler cleanup in English.',
      visual: {
        alt: 'On standard Windows 11 PCs, Voice typing adds automatic punctuation; Fluid dictation adds AI cleanup on Copilot+ PCs.',
        where: 'Auto-punctuation (all PCs)',
        did: ['Commas', 'Periods'],
        picksTitle: 'Copilot+ PCs add',
        picks: ['Fluid dictation (English)'],
      },
      why: 'EnviousWispr brings EG-1 AI polish, self-correction cleanup, and Ollama or cloud models to any 64-bit Windows 11 PC.',
    },
    {
      id: 'editing',
      win: 'theirs',
      row: 'Yes, voice typing commands and Voice access',
      head: 'Edit and select by voice',
      text: 'Say “Delete that” or “Select that” inside Voice typing, or switch to Windows Voice access to click buttons, scroll, and edit documents across your PC by voice.',
      visual: {
        alt: 'You say Delete that in Windows 11 Voice typing and the last spoken phrase is removed.',
        before: 'Let’s move Tuesday’s meeting to three.',
        after: 'Let’s move Tuesday’s meeting',
        command: '“Delete that”',
      },
      why: 'Windows can delete or select text and control the PC by voice. EnviousWispr cannot edit existing text by voice yet.',
    },
    {
      id: 'files',
      win: 'ours',
      row: 'Live microphone only',
      head: 'Live speech only',
      text: 'Microsoft’s Voice typing guide covers live microphone dictation into a text box, with echo cancellation for speaker playback. It does not transcribe audio or video files.',
      visual: {
        alt: 'A video file is dropped on Windows Voice Typing and bounces back. It transcribes live microphone input only.',
        drop: 'No file transcripts',
        note: 'Live microphone speech only.',
      },
      why: 'EnviousWispr transcribes audio and video files on your PC and exports plain text, SRT, or WebVTT subtitles.',
    },
    {
      id: 'meetings',
      win: 'ours',
      row: 'No meeting recorder',
      head: 'Built for live text boxes',
      text: 'Voice typing writes into the focused text field and does not record system call audio alongside your mic or generate meeting transcripts and summaries.',
      visual: {
        alt: 'Windows Voice Typing has no meeting recorder.',
        app: 'Voice typing',
        none: 'Live dictation only',
        foot: 'No call audio capture or summaries.',
      },
      why: 'EnviousMeet (Beta) records your mic and system call audio on your PC with no bot joining the call.',
    },
    {
      id: 'languages',
      win: 'ours',
      row: '46 languages and regional variants',
      head: '46 languages and variants',
      text: 'Microsoft’s Windows 11 Voice typing list covers 46 languages and regional variants, including six English locales. Offline Voice access supports six languages.',
      visual: { count: '46', unit: 'languages and regional variants' },
      why: 'EnviousWispr covers 99+ languages with Whisper, 25 with Parakeet Ultra, and 14 with Cohere, all running locally on your PC.',
    },
    {
      id: 'devices',
      win: 'even',
      row: 'Windows 11 and Windows 10',
      head: 'Built for Windows PCs',
      text: 'Windows Voice Typing is built into Windows 11 and Windows 10 (Microsoft ended Windows 10 support on October 14, 2025). EnviousWispr supports Windows 11, Mac, and Android.',
      visual: { devices: [['Windows 11', 'lap'], ['Windows 10', 'lap']] },
      why: 'Windows Voice Typing covers Windows 10 PCs too. EnviousWispr requires Windows 11 on desktop and also runs on Mac and Android.',
    },
    {
      id: 'price',
      win: 'even',
      row: 'Free, built into Windows',
      why: 'Both are free with no subscription or weekly word limit.',
    },
  ],
  cost: {
    big: '$0',
    per: 'Included with Windows 11 and Windows 10',
    facts: [
      ['App to install', 'None'],
      ['Requirement', 'Internet and Online speech recognition on'],
    ],
  },
  more: [
    ['Account', 'Not needed', 'Optional; typing word list syncs with a Microsoft account'],
    ['Mouse side button trigger', 'Yes, assign in Keybinds', 'No; starts with Win + H or touch keyboard'],
    ['Bluetooth headset mode', 'Fast Bluetooth Mode included', 'Uses default Windows microphone'],
    ['Custom words & snippets', 'Learns fixes; Vocabulary Packs and Snippets', 'Account typing word list; no dictation snippets'],
    ['Cancelled recording rescue', 'Escape Recovery with Undo and History', 'Not available'],
    ['Echo cancellation', 'Relies on your mic and Windows audio', 'Built-in echo cancellation'],
  ],
  faqs: [
    { q: 'Is there a better free alternative to Windows 11 Voice Typing?', a: 'If you want offline privacy, AI polish on 64-bit Intel or AMD PCs running Windows 11, custom dictionaries, snippets, file transcription, or meeting notes, EnviousWispr adds those free with no account. Keep Windows Voice Typing if you want zero setup or built-in voice commands.' },
    { q: 'Does Windows 11 Voice Typing work offline?', a: 'No. Microsoft’s support documentation states that Voice typing (Win + H) uses online speech recognition powered by Azure Speech services and requires an internet connection. For offline dictation in six languages, Windows 11 includes Voice access under Accessibility settings.' },
    { q: 'What is Fluid Dictation in Windows 11?', a: 'Fluid dictation is a built-in feature in Voice typing and Voice access that uses on-device Phi Silica models to fix grammar, punctuation, and filler words. Microsoft notes that it requires a Copilot+ PC with an NPU and works in English locales.' },
    { q: 'Does EnviousWispr need a Copilot+ PC or graphics card?', a: 'No. EnviousWispr runs on any 64-bit Intel or AMD Windows 11 PC with a microphone. You do not need an NPU or dedicated graphics card for on-device speech recognition or EG-1 AI polish.' },
    { q: 'Is EnviousWispr really free and open source?', a: 'Yes. The Windows, Mac, and Android apps are free with no subscription or weekly word limit, open source under GPLv3. EG-1, EG-1 Mini, and EG-1 Micro are our own free on-device models under the EG-1 Community Model License.' },
    { q: 'Can EnviousWispr transcribe audio files and meetings on Windows?', a: 'Yes. On Windows 11, EnviousWispr transcribes audio and video files to plain text, SRT, or WebVTT, and EnviousMeet (Beta) records your mic and system call audio locally with Ollama or cloud summaries. You can label speakers in files and send meeting notes to Obsidian, Notion or OneNote.' },
    { q: 'Can I use both EnviousWispr and Win + H on the same PC?', a: 'Yes. EnviousWispr defaults to Ctrl + Win (or a mouse side button), while Windows Voice Typing uses Win + H, so both can stay enabled without conflict.' },
    { q: 'Does EnviousWispr sync my dictionary across Windows, Mac, and Android?', a: 'No. Each device stores its own History, Snippets, and Dictionary locally with no account and no cross-device sync.' },
  ],
  sources: {
    checked: '1 January 2027',
    note: 'We checked these facts on 1 January 2027 against official Microsoft Support documentation.',
    links: [
      ['Voice typing on PC', 'https://support.microsoft.com/en-us/accessibility/windows/use-voice-typing-to-talk-instead-of-type-on-your-pc'],
      ['Speech & privacy', 'https://support.microsoft.com/en-us/windows/privacy/speech-voice-activation-inking-typing-and-privacy'],
      ['Fluid dictation', 'https://support.microsoft.com/en-us/accessibility/windows/voice-access/fluid-dictation'],
      ['Voice access commands', 'https://support.microsoft.com/en-us/accessibility/windows/voice-access/voice-access-command-list'],
      ['Voice access offline use', 'https://learn.microsoft.com/en-us/answers/questions/4123211/voice-access-for-offline-use'],
    ],
  },
  related: [['Dragon', 'dragon'], ['Handy', 'handy'], ['OpenWhispr', 'openwhispr'], ['Wispr Flow', 'wisprflow']],
};
