// Our side of every round on a page about Android. Same shape as ours.js, plus a `visual` for the phone
// picture (see README.md). Facts trace to the Android help pages in src/content/help/android-*.md
// and the Google Play listing. Change them here only.
const phones = [['Android 13 or later', 'phone']];

export const oursAndroid = {
  polish: {
    label: 'AI polish', ask: 'How do they clean up your words?', row: 'On your phone, or in the cloud with your key',
    head: 'You choose where polish runs',
    text: 'S1-mini by Superwhisper polishes your words on the phone, with no internet. Pick a tone from casual to formal, and turn spoken items into a list. Or connect OpenAI, Gemini or Claude with your own key. You can also turn polish off.',
    visual: {
      alt: 'A spoken message is polished on the phone. Four choices sit below: S1-mini on the phone, or OpenAI, Gemini and Claude in the cloud.',
      where: 'S1-mini on your phone', did: ['um', 'capitals'], plain: true, picksTitle: 'You choose the AI', picks: ['S1-mini, on the phone', 'OpenAI', 'Gemini', 'Claude'],
    },
  },
  privacy: {
    label: 'Your audio', ask: 'Where does your voice go?', row: 'Stays on your phone',
    head: 'It stays on your phone',
    text: 'Speech becomes text on your phone, also with no internet. Text and your custom words go to a cloud AI only if you choose one.',
    visual: { alt: 'A spoken sentence goes into a chip inside the phone and comes out as text, with the Wi-Fi off.', app: 'EnviousWispr' },
  },
  price: {
    label: 'Price', ask: 'What will it cost you?', row: 'Free',
    cost: { big: '$0', per: 'No subscription, no account and no ads', facts: [['Paid plan', 'None'], ['Cloud AI, if you choose one', 'Your own key']] },
  },
  editing: {
    label: 'Editing by voice', ask: 'Can you edit with your voice?', row: 'Not yet',
    head: 'Not yet', text: 'You cannot select old text and tell the app to change it. Tap the text and type, or say that part again.',
    visual: { alt: 'Text that is already in a note. Changing it by voice does not work yet.', notYet: true },
  },
  devices: {
    label: 'Phones', ask: 'Which phones can use it?', row: 'Android 13 or later, 6 GB of memory',
    head: 'Many brands, one set of features',
    text: 'It needs Android 13 or later, a 64-bit phone and at least 6 GB of memory. It works best on recent flagship phones. Many mid-range phones work too, but you wait a few seconds longer.',
    visual: { devices: phones },
  },
  dictionary: {
    label: 'Names and rare words', ask: 'How do you teach it a name?', row: 'You add the word, and how it gets misheard',
    head: 'Add a name once',
    text: 'Type the right spelling, and add the ways it can get misheard. Choose how strict the match is. You can bring in a whole list, and save it again.',
    visual: { alt: 'The word Saoirse is added to the Dictionary list.', app: 'Dictionary', list: ['Priya', 'EnviousWispr'], note: 'Add what it might mishear, too.' },
  },
  rescue: {
    label: 'Finding old text', ask: 'Can you find what you said before?', row: 'History, with search',
    head: 'History keeps your words',
    text: 'Finished dictations stay on your phone. Search them, copy them again, and keep the good ones at the top. Open one to see the words before polish.',
    visual: { alt: 'A History list with three dictations.', app: 'History', items: [['Running ten minutes late, save me a seat', 'Now'], ['Shopping: oats, coffee, lemons', 'Today'], ['Thank you for the lovely dinner', 'Yesterday']], note: 'Saved on your phone.' },
  },
  setup: {
    label: 'Setup', ask: 'What does it take to start?', row: 'One app and two model downloads',
    head: 'A few minutes, once',
    text: 'It downloads two models, about 1.2 GB together. You allow the microphone and Accessibility. Then a bubble shows up beside your keyboard when you can type. You keep the keyboard that you like.',
    visual: { alt: 'The setup list: models downloaded, microphone and Accessibility allowed, and ready.', app: 'EnviousWispr', steps: ['Models downloaded', 'Permissions allowed', 'Bubble is ready'] },
  },
};
