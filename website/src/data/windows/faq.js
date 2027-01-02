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
      'The app is open source under GPLv3. EG-1, EG-1 Mini, and EG-1 Micro are our own free models under the EG-1 Community Model License.',
    ],
  },
  {
    group: 'Getting started',
    q: 'How do I install it?',
    a: [
      'Download EnviousWispr-Setup.exe from this page and open it. Setup checks your PC, suggests models that fit, and downloads them for you. Then you try your first dictation.',
      'EnviousWispr is signed by Envious Labs LLC and distributed directly as EnviousWispr-Setup.exe. If Windows shows a blue box first, press More info, check that the publisher is Envious Labs LLC, then press Run anyway.',
      '[See the setup guide ↗](/help/windows-setup/)',
    ],
  },
  {
    group: 'Using it every day',
    q: 'How do I start dictating?',
    a: [
      'Hold Ctrl + Win, speak, and let go. Press Space while holding the keys to keep recording hands-free, or assign a mouse side button in Keybinds.',
      'If you dictate with a Bluetooth headset, turn on Fast Bluetooth Mode in Dictation Settings under Microphone. Missed the text box? Press Alt + Shift + Z to paste your last dictation.',
    ],
  },
  {
    group: 'Using it every day',
    q: 'Does it work offline?',
    a: [
      'Yes. Setup downloads a speech model (638 MB for Parakeet Ultra) and, if you want AI polish on your PC, an EG-1 model (EG-1, EG-1 Mini, or EG-1 Micro, from 517 MB to 3.0 GB). After that, dictation and EG-1 polish work with no internet.',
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
    q: 'What does EnviousMeet Beta do on Windows?',
    a: [
      'EnviousMeet identifies speakers and transcribes calls on your PC. Choose local Ollama for offline summaries or connect your own cloud provider. Send notes to Obsidian, Notion or OneNote, or export WAV, SRT, VTT or Markdown.',
    ],
  },
  {
    group: 'Using it every day',
    q: 'Does it sync across my devices?',
    a: [
      'No. There is no account, and your audio never passes through Envious Labs servers. Your Windows PC, Mac, and Android phone each keep their own History and Dictionary locally.',
      '[See all EnviousWispr downloads ↗](/downloads/)',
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
