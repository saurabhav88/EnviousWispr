// EnviousWispr's side of every /compare/<app>/ round: one owner for our own claims.
// Traces to help/what-is-ai-polish, help/transcribe-a-file, help/enviousmeet-record-a-meeting,
// help/how-text-gets-pasted-into-your-app and the languages feature page.
import { benchmark } from '../features/benchmark.js';
const eg1 = benchmark.rows.find((r) => r.category === 'Overall').values[benchmark.models.findIndex((m) => m.key === 'eg1')][0];

export const ours = {
  polish: {
    label: 'AI polish', ask: 'How do they clean up your words?', row: 'You choose the model, on your Mac or in the cloud',
    head: 'Two layers, and you pick the AI',
    text: `Rules on your Mac fix numbers, dates and names first. Then AI polishes the rest. Use EG-1, Apple Intelligence, S1-mini or Ollama, or connect ChatGPT, Claude or Gemini. In [our own test](/features/dictation/), EG-1 got ${eg1}% of 1,462 short English dictations right.`,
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
    cost: { big: '$0', per: 'No subscription and no account', facts: [['Word limit', 'None'], ['Cloud AI, if you choose one', 'You pay the provider directly']] },
  },
  meetings: {
    label: 'Meeting notes', ask: 'How do they handle meetings?', row: 'Yes, on your Mac (Beta)',
    head: 'EnviousMeet keeps it on your Mac',
    text: 'No bot joins your call. It writes who said what. On a Mac with 16 GB of memory, our EG-M model can write the summary offline. EnviousMeet is in [Beta](/meetings/).',
  },
  languages: {
    label: 'Languages', ask: 'Does it speak your language?', row: '99+',
    head: '99+ languages, on your Mac',
    text: 'It understands web and email addresses said in eight more languages, and writes British spelling. A separate key translates into 100 languages with a cloud model you choose.',
  },
  apps: {
    label: 'Working in your apps', ask: 'How do they fit into your apps?', row: 'Remembers your window',
    head: 'It remembers your window',
    text: 'Start talking, then click away. Your words still go back to the text box where you started, with matching spaces and capitals.',
  },
  editing: {
    label: 'Editing by voice', ask: 'Can you edit with your voice?', row: 'Not yet',
    head: 'Not yet', text: 'AI polish keeps the version you meant when you correct yourself. You cannot select old text and tell the app to change it.',
  },
  devices: {
    label: 'Devices and teams', ask: 'Where can you use it?', row: 'Mac and Android',
    head: 'Mac and Android today', text: 'Both apps are free. They do not sync with each other. A Windows app is on its way. There are no team features.',
  },
};
