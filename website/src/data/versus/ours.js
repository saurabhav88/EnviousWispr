// EnviousWispr's side of every /compare/<app>/ round: one owner for our own claims.
// Traces to help/what-is-ai-polish, help/transcribe-a-file, help/enviousmeet-record-a-meeting,
// help/how-text-gets-pasted-into-your-app and the languages feature page. The rounds from `models` down trace to
// help/choosing-a-speech-engine-parakeet-vs-whisperkit, help/using-snippets, help/spoken-punctuation-and-emoji,
// help/escape-recovery, help/self-learning-dictionary, help/download-and-install and help/hands-free-mode-long-dictation.
import { benchmark } from '../features/benchmark.js';
const eg1 = benchmark.rows.find((r) => r.category === 'Overall').values[benchmark.models.findIndex((m) => m.key === 'eg1')][0];

export const ours = {
  polish: {
    label: 'AI polish', ask: 'How do they clean up your words?', row: 'EG-1 on your Mac, or your choice of model',
    head: 'Rules first, then EG-1 or your chosen AI',
    text: `Rules on your Mac fix numbers, dates and known names first. Then EG-1, our own on-device dictation model, polishes the rest, scoring ${eg1}% on [our public 1,462-dictation English benchmark](/benchmarks/). You can also use Apple Intelligence, S1-mini, Ollama, or your own OpenAI, Claude or Gemini key.`,
  },
  files: {
    label: 'Audio and video files', ask: 'Can it transcribe a recording?', row: 'Yes, with SRT subtitles',
    head: 'Drop in a recording or a video',
    text: 'Get speaker labels, AI polish, and SRT or WebVTT subtitles. The recording stays on your Mac.',
  },
  privacy: {
    label: 'Your audio', ask: 'Where does your voice go?', row: 'Stays on your Mac',
    head: 'It stays on your Mac',
    text: 'Speech becomes text on your Mac, even with the Wi‑Fi off. Text goes to a cloud AI only if you choose one.',
  },
  price: {
    label: 'Price', ask: 'What will it cost you?', row: 'Free, with no word limit',
    cost: { big: '$0', per: 'No subscription and no account', facts: [['Word limit', 'None'], ['Cloud AI, if you choose one', 'Your own plan or key']] },
  },
  meetings: {
    label: 'Meeting notes', ask: 'How do they handle meetings?', row: 'Yes, on your Mac (Beta)',
    head: 'EnviousMeet records on your Mac',
    text: 'No bot joins your call. It writes who said what. On a Mac with 16 GB of memory, our EG-M model can write the summary offline. EnviousMeet is in [Beta](/meetings/).',
  },
  languages: {
    label: 'Languages', ask: 'Does it speak your language?', row: '99+ with Whisper',
    head: '99+ languages, on your Mac',
    text: 'It formats spoken web and email addresses in English and eight other languages, and can use British spelling. A separate key translates into 100 languages with a cloud model you choose.',
  },
  apps: {
    label: 'Working in your apps', ask: 'How do they fit into your apps?', row: 'Remembers your window',
    head: 'It remembers your window',
    text: 'Start talking, then click away. Your words still go back to the text box where you started, with matching spaces and capitals.',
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
    label: 'Speech models', ask: 'Which speech models can you use?', row: 'Four, all on your Mac',
    head: 'Four models, each with a clear job',
    text: 'Setup suggests one for your language and your Mac. You can change it later. All four work with the Wi‑Fi off.',
  },
  say: {
    label: 'Voice shortcuts', ask: 'Can your voice do more than type?', row: 'Snippets, emoji and slash commands',
    head: 'Say a short phrase, paste a long one',
    text: 'Save a link, an address or a sign-off once. Then say your keyword and its name. Emoji and slash commands work too. It does not run tasks for you.',
  },
  rescue: {
    label: 'Cancelled by mistake', ask: 'What if you cancel by mistake?', row: 'Undo brings it back',
    head: 'Press Undo',
    text: 'Escape Recovery is on from the start. It turns the recording you cancelled into text and offers it back. If you miss the notice, the text waits in History for 24 hours.',
  },
  dictionary: {
    label: 'Names and rare words', ask: 'Does it learn how you spell a name?', row: 'Learns when you fix a word',
    head: 'Fix a name once',
    text: 'Correct a word you just dictated. Your Mac checks the change, and can add the word to your dictionary. You can undo it.',
  },
  setup: {
    label: 'Setup', ask: 'What does it take to start?', row: 'One free app, no account',
    head: 'One download, no account',
    text: 'A guide walks you through it. It gets a speech model and asks for two permissions. Then you try it in a practice box.',
  },
  long: {
    label: 'Long dictations', ask: 'What if you stop to think?', row: 'Keeps listening, up to one hour',
    head: 'It waits for you',
    text: 'Double-press your key to talk with your hands free. A pause does not end the recording unless you turn that on. One recording can be an hour long.',
  },
};
