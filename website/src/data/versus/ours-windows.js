// EnviousWispr's side of every Windows /compare/ round: one owner for Windows v1.1.0 claims.
// Traces to pages/windows.astro, data/windows/features.js, data/windows/faq.js, and help/windows-*.md.
import { benchmark } from '../features/benchmark.js';
const eg1 = benchmark.rows.find((r) => r.category === 'Overall').values[benchmark.models.findIndex((m) => m.key === 'eg1')][0];

export const oursWindows = {
  polish: {
    label: 'AI polish',
    ask: 'How do they clean up your words?',
    row: 'EG-1 on your PC, or your choice of model',
    head: 'Rules first, then EG-1 or your chosen AI',
    text: `Rules fix numbers, dates and names first. Then EG-1, EG-1 Mini or EG-1 Micro polishes the rest on your PC (scoring ${eg1}% on [our public English benchmark](/benchmarks/)), or use Ollama or your own cloud key.`,
  },
  files: {
    label: 'Audio and video files',
    ask: 'Can it transcribe a recording?',
    row: 'Yes, with SRT and WebVTT subtitles',
    head: 'Drop in a recording or a video',
    text: 'Transcribe audio and video files on your PC with speaker labels and AI polish. Export plain text, SRT, or WebVTT subtitles. The recording never leaves your computer.',
  },
  privacy: {
    label: 'Your audio',
    ask: 'Where does your voice go?',
    row: 'Stays on your PC',
    head: 'It stays on your PC',
    text: 'Speech becomes text on your PC, even with the Wi-Fi off. Text and cleanup context go to a cloud AI only if you choose one.',
  },
  price: {
    label: 'Price',
    ask: 'What will it cost you?',
    row: 'Free, with no word limit',
    cost: {
      big: '$0',
      per: 'No subscription and no account',
      facts: [['Word limit', 'None'], ['Cloud AI, if you choose one', 'Your own key']],
    },
  },
  meetings: {
    label: 'Meeting notes',
    ask: 'How do they handle meetings?',
    row: 'Yes, on your PC with EnviousMeet (Beta)',
    head: 'EnviousMeet records on your PC',
    text: '[EnviousMeet (Beta)](/meetings/) identifies speakers, writes summaries with local Ollama or your chosen cloud provider and sends notes to Obsidian, Notion or OneNote on request.',
  },
  languages: {
    label: 'Languages',
    ask: 'Does it speak your language?',
    row: '99+ with Whisper, plus Parakeet and Cohere',
    head: '99+ languages on your PC',
    text: 'Parakeet Ultra covers 25 European languages, Cohere covers 14, and Whisper covers 99+ with cloud translation. Formats spoken web and email addresses in English and eight other languages, with British spelling too.',
  },
  apps: {
    label: 'Working in your apps',
    ask: 'How do they fit into your apps?',
    row: 'Remembers your window, reads screen names',
    head: 'It remembers your window',
    text: 'Start talking, then click away; your text still returns where you started. Screen Awareness matches names and code on screen when AI polish and auto-paste are on.',
  },
  editing: {
    label: 'Editing by voice',
    ask: 'Can you edit with your voice?',
    row: 'Not yet',
    head: 'Not yet',
    text: 'AI polish keeps the version you meant when you correct yourself while speaking. You cannot select old text and tell the app to change it yet.',
  },
  devices: {
    label: 'Devices and teams',
    ask: 'Where can you use it?',
    row: 'Windows 11, Mac and Android',
    head: 'Windows 11, Mac and Android',
    text: 'Free apps for [Windows 11](/windows/) (64-bit Intel or AMD), Mac and [Android](/android/). Each device keeps its own History and Dictionary locally, with no sync or team tools.',
  },
  models: {
    label: 'Speech models',
    ask: 'Which speech models can you use?',
    row: 'Four on your PC, all offline',
    head: 'Local models, each with a clear job',
    text: 'Includes Parakeet Ultra, Cohere Large, Cohere Small and Whisper. Setup recommends models that fit your PC, and all four run offline.',
  },
  say: {
    label: 'Voice shortcuts',
    ask: 'Can your voice do more than type?',
    row: 'Snippets, emoji and slash commands',
    head: 'Say a short phrase, paste a long one',
    text: 'Save a link, an address or a sign-off once. Say your keyword and its name, or speak emoji and slash commands. It does not run Windows tasks or macros.',
  },
  rescue: {
    label: 'Cancelled by mistake',
    ask: 'What if you cancel by mistake?',
    row: 'Undo brings it back',
    head: 'Press Undo',
    text: 'Escape Recovery is on from the start. It transcribes a cancelled recording and offers Undo, or keeps it in searchable History. Missed the box? Press Alt + Shift + Z.',
  },
  dictionary: {
    label: 'Names and rare words',
    ask: 'Does it learn how you spell a name?',
    row: 'Learns when you fix a word',
    head: 'Fix a name once',
    text: 'Correct a word you just dictated and EnviousWispr can learn it for next time. Add Vocabulary Packs or import your own word list.',
  },
  setup: {
    label: 'Setup',
    ask: 'What does it take to start?',
    row: 'One installer, no account',
    head: 'One installer, no account',
    text: 'Run EnviousWispr-Setup.exe. Setup checks your PC, downloads your speech and EG-1 models, checks your microphone, and lets you test right away.',
  },
  long: {
    label: 'Long dictations',
    ask: 'What if you stop to think?',
    row: 'Keeps listening, hands-free lock',
    head: 'It waits for you',
    text: 'Hold Ctrl + Win (or a mouse side button) and tap Space to lock hands-free. A pause does not end the recording unless you turn that on.',
  },
};
