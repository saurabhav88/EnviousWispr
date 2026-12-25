// Our side of every round on a page about Android. Same shape as ours.js, plus a `visual` for the phone
// picture (see README.md). Facts trace to the Android help pages in src/content/help/android-*.md
// and the Google Play listing. Change them here only.
import { androidPaired } from '../cleanup-test.js';
const phones = [['Android 13 or later', 'phone']];

export const oursAndroid = {
  polish: {
    label: 'AI polish', ask: 'How do they clean up your words?', row: 'EG-1 Micro or S1-mini on your phone, or cloud',
    head: 'EG-1 Micro and S1-mini, on your phone',
    text: `Our own EG-1 Micro model (${androidPaired.englishPct}% English and ${androidPaired.otherLangsPct}% across ${androidPaired.otherLangsCount} other languages in our paired test of the Android models) and S1-mini polish your words offline on your phone. Or connect OpenAI, Gemini or Claude with your own key.`,
    visual: {
      alt: 'A spoken message is polished on the phone. Five choices sit below: EG-1 Micro or S1-mini on the phone, or OpenAI, Gemini and Claude in the cloud.',
      where: 'EG-1 Micro on your phone', did: ['um', 'capitals'], plain: true, picksTitle: 'You choose the AI', picks: ['EG-1 Micro, on the phone', 'S1-mini, on the phone', 'OpenAI', 'Gemini', 'Claude'],
    },
  },
  privacy: {
    label: 'Your audio', ask: 'Where does your voice go?', row: 'Stays on your phone',
    head: 'Your voice stays on your phone',
    text: 'Parakeet Ultra (25 European languages) and Cohere Small (14 languages) turn speech into text on your phone, offline. Text and saved custom words go to a cloud AI only if you choose one.',
    visual: { alt: 'A spoken sentence goes into a chip inside the phone and comes out as text, with the Wi-Fi off.', app: 'EnviousWispr' },
  },
  price: {
    label: 'Price', ask: 'What will it cost you?', row: 'Free',
    cost: { big: '$0', per: 'No subscription, no account and no ads', facts: [['Paid plan', 'None'], ['Cloud AI, if you choose one', 'Your own key']] },
  },
  editing: {
    label: 'Editing by voice', ask: 'Can you edit with your voice?', row: 'Not yet',
    head: 'Not yet', text: 'AI polish keeps what you meant when you correct yourself while speaking. You cannot select old text and tell the app to change it yet.',
    visual: { alt: 'Text that is already in a note. Changing it by voice does not work yet.', notYet: true },
  },
  devices: {
    label: 'Phones', ask: 'Which phones can use it?', row: 'Android 13 or later, 64-bit, 6 GB+ RAM',
    head: 'Keep the keyboard you already use',
    text: 'Supports Android 13 or later on 64-bit ARM phones with at least 6 GB of memory. Keep Gboard, Samsung Keyboard or any keyboard you like.',
    visual: { devices: phones },
  },
  dictionary: {
    label: 'Names and rare words', ask: 'How do you teach it a name?', row: 'Self-Learning Dictionary, Contacts & aliases',
    head: 'Learns your names automatically',
    text: 'Self-Learning Dictionary picks up spelling edits you make after dictating. You can also import names from Contacts, add mishearing aliases, and save spoken Snippets for links and sign-offs.',
    visual: { alt: 'The word Saoirse is added to the Dictionary list.', app: 'Dictionary', list: ['Priya', 'EnviousWispr'], note: 'Learns from edits or your own list.' },
  },
  rescue: {
    label: 'Finding old text', ask: 'Can you find what you said before?', row: 'History, with search',
    head: 'History keeps your words',
    text: 'Finished dictations stay on your phone. Search them, copy past dictations from History, or retry insertion if the original paste did not land.',
    visual: { alt: 'A History list with three dictations.', app: 'History', items: [['Running ten minutes late, save me a seat', 'Now'], ['Shopping: oats, coffee, lemons', 'Today'], ['Thank you for the lovely dinner', 'Yesterday']], note: 'Saved on your phone.' },
  },
  setup: {
    label: 'Setup', ask: 'What does it take to start?', row: 'Free app + ~1.2 GB offline models',
    head: 'A few minutes, once',
    text: 'It downloads Parakeet Ultra and S1-mini (about 1.2 GB together) and asks for microphone and Accessibility access so it can insert text at your cursor while leaving your keyboard in place.',
    visual: { alt: 'The setup list: models downloaded, microphone and Accessibility allowed, and ready.', app: 'EnviousWispr', steps: ['Models downloaded', 'Permissions allowed', 'Bubble is ready'] },
  },
};
