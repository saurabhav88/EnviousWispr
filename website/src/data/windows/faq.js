// The /windows/ questions. WindowsFaq.astro shows them and builds the FAQPage
// JSON-LD from the same array. [label](href) and `code` marks work in answers.
export const windowsFaq = [
  {
    group: 'Getting started',
    q: 'Will it work on my PC?',
    a: [
      'You need Windows 11 on a 64-bit Intel or AMD PC, a microphone, and an internet connection for setup. You do not need a graphics card.',
      '[Check what your PC needs ↗](/help/windows-requirements/)',
    ],
  },
  {
    group: 'Getting started',
    q: 'Is it free?',
    a: [
      'Yes. There is no account, subscription, trial or advertising. If you connect your own cloud AI account, that provider’s charges and terms apply.',
      'The app is open source under GPLv3. EG-1 is our own free model under the EG-1 Community Model License.',
    ],
  },
  {
    group: 'Getting started',
    q: 'How do I install it?',
    a: [
      'Open EnviousWispr-Setup.exe and follow the setup. It checks your PC, suggests models that fit, and downloads them for you. Then you try your first dictation.',
      'EnviousWispr is a new app, so Windows can show a blue box first. Press More info, check that the publisher is Envious Labs LLC, then press Run anyway.',
      '[See the setup guide ↗](/help/windows-setup/)',
    ],
  },
  {
    group: 'Using it every day',
    q: 'Is it the same app as on the Mac?',
    a: [
      'You dictate the same way, and you get EG-1, Dictionary, Snippets, History and file transcription. We built the Windows app for Windows 11 from the ground up.',
      'Each app keeps its own History and Dictionary.',
    ],
  },
  {
    group: 'Using it every day',
    q: 'Does it work offline?',
    a: [
      'Yes. Setup downloads a speech model (638 MB for Parakeet Ultra) and, if you want AI polish on your PC, an EG-1 model (517 MB to 3.0 GB). After that, dictation and EG-1 polish work with no internet.',
    ],
  },
  {
    group: 'Using it every day',
    q: 'Which languages can I dictate in?',
    a: [
      'Parakeet Ultra covers 25 European languages. Cohere Large and Cohere Small cover 14 languages, including Japanese, Chinese, Korean and Arabic. Whisper covers more than 99.',
      'With Record and translate, you talk in one language and get finished text in another. It uses your own cloud AI account.',
    ],
  },
  {
    group: 'Using it every day',
    q: 'What happens in a remote desktop?',
    a: ['Your finished text is copied, ready for you to paste with Ctrl + V.'],
  },
  {
    group: 'Using it every day',
    q: 'How do updates work?',
    a: [
      'EnviousWispr looks for a new version when it starts and about once an hour. A new install updates itself while nobody is using the PC. If you already had the app, it waits until you press Install update. You can change this in App Settings. Your settings, History and models stay.',
    ],
  },
];
