// EnviousWispr's side of every /compare/<app>/ round: one owner for our own desktop/shared claims.
// Traces to help/what-is-ai-polish, help/transcribe-a-file, help/enviousmeet-record-a-meeting,
// help/how-text-gets-pasted-into-your-app, features/languages, Windows v1.1.0 release notes, and Android 0.6.0.
import { benchmark } from '../features/benchmark.js';
const eg1 = benchmark.rows.find((r) => r.category === 'Overall').values[benchmark.models.findIndex((m) => m.key === 'eg1')][0];

export const ours = {
  polish: {
    label: 'AI polish', ask: 'How do they clean up your words?', row: 'EG-1 on your computer, or your choice of model',
    head: 'Rules first, then EG-1 or your chosen AI',
    text: `Rules fix numbers, dates and names first. Then EG-1 (or EG-1 Micro on Android) polishes the rest, scoring ${eg1}% on [our public English benchmark](/benchmarks/). Also supports Apple Intelligence (macOS 26+), S1-mini (Mac, Windows and Android), Ollama, or your own cloud key.`,
  },
  files: {
    label: 'Audio and video files', ask: 'Can it transcribe a recording?', row: 'Yes, on Mac and Windows, with SRT subtitles',
    head: 'Drop in a recording or a video',
    text: 'Transcribe audio and video files with speaker labels, AI polish and SRT or WebVTT subtitles on Mac and Windows. The recording stays on your computer.',
  },
  privacy: {
    label: 'Your audio', ask: 'Where does your voice go?', row: 'Stays on your device',
    head: 'It stays on your device',
    text: 'Speech becomes text on your device, even with the Wi‑Fi off. Text goes to a cloud AI only if you choose one.',
  },
  price: {
    label: 'Price', ask: 'What will it cost you?', row: 'Free, with no word limit',
    cost: { big: '$0', per: 'No subscription and no account', facts: [['Word limit', 'None'], ['Cloud AI, if you choose one', 'Your own plan or key']] },
  },
  meetings: {
    label: 'Meeting notes', ask: 'How do they handle meetings?', row: 'Yes, on Mac and Windows (Beta)',
    head: 'EnviousMeet records on your computer',
    text: '[EnviousMeet (Beta)](/meetings/) identifies speakers and summarizes calls offline with Ollama on Mac and Windows. Macs with 16 GB or more also support our own EG-M summary model.',
  },
  languages: {
    label: 'Languages', ask: 'Does it speak your language?', row: '99+ with Whisper on Mac and Windows',
    head: '99+ languages, on Mac and Windows',
    text: 'Formats spoken web and email addresses in English and eight other languages, with British spelling too. Android covers 25 European and 14 global languages; Mac and Windows add Whisper (99+) and cloud translation.',
  },
  apps: {
    label: 'Working in your apps', ask: 'How do they fit into your apps?', row: 'Remembers your window',
    head: 'It remembers your window',
    text: 'Start talking on Mac or Windows, then click away. Your words still go back to the text box where you started, with matching spaces and capitals.',
  },
  editing: {
    label: 'Editing by voice', ask: 'Can you edit with your voice?', row: 'Not yet',
    head: 'Not yet', text: 'AI polish can keep the version you meant when you correct yourself. You cannot select old text and tell the app to change it.',
  },
  devices: {
    label: 'Devices and teams', ask: 'Where can you use it?', row: 'Mac, Windows and Android',
    head: 'Mac, Windows and Android', text: 'Our apps for Mac, [Windows](/windows/) and [Android](/android/) are all free. They do not sync with each other. There are no team features.',
  },
  models: {
    label: 'Speech models', ask: 'Which speech models can you use?', row: 'Four on desktop, all on your device',
    head: 'Local models, each with a clear job',
    text: 'Mac and Windows include Parakeet Ultra, Cohere Large, Cohere Small and Whisper; Android includes Parakeet Ultra and Cohere Small. All work with the Wi‑Fi off.',
  },
  say: {
    label: 'Voice shortcuts', ask: 'Can your voice do more than type?', row: 'Snippets, emoji and slash commands',
    head: 'Say a short phrase, paste a long one',
    text: 'Save a link, an address or a sign-off once. Then say your keyword and its name. Emoji and slash commands work too. It does not run tasks for you.',
  },
  rescue: {
    label: 'Cancelled by mistake', ask: 'What if you cancel by mistake?', row: 'Undo brings it back',
    head: 'Press Undo',
    text: 'On Mac and Windows, Escape Recovery is on from the start. It turns the recording you cancelled into text and offers it back, or keeps it in History for 24 hours.',
  },
  dictionary: {
    label: 'Names and rare words', ask: 'Does it learn how you spell a name?', row: 'Learns when you fix a word',
    head: 'Fix a name once',
    text: 'Correct a word you just dictated. Your device checks the change, and can add the word to your dictionary. You can undo it.',
  },
  setup: {
    label: 'Setup', ask: 'What does it take to start?', row: 'One free app, no account',
    head: 'One download, no account',
    text: 'A guide walks you through setup on Mac, Windows or Android. It downloads your chosen speech model and asks for permissions, then lets you test in a practice box.',
  },
  long: {
    label: 'Long dictations', ask: 'What if you stop to think?', row: 'Keeps listening, up to one hour',
    head: 'It waits for you',
    text: 'Double-press your key on desktop to talk with your hands free. A pause does not end the recording unless you turn that on. One recording can be an hour long.',
  },
};
