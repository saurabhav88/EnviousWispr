// Content for /compare/vox/. The page template owns layout; this file owns facts.
// Vox is the app from vox.rizenhq.com (Resonance Logic, LLC); other apps share the name.
// Rival facts checked 2026-12-21:
//  - vox.rizenhq.com and /privacy: free at home and at work, no account, no telemetry, audio never written
//    to disk, Apple Intelligence may use Private Cloud Compute, Mac (M1+, macOS 14+) and Windows 10/11,
//    Notch List is Mac only, donations optional.
//  - github.com/KlymSerhii/Vox at tag v1.10.0 (commit 7677ffa), the latest release: models.rs (four Whisper
//    models and Parakeet), modes.rs (built-in modes, self-corrections), DictionaryTab.tsx and ModelsTab.tsx
//    (words typed in by hand; Parakeet does not use them for speech), transcripts.rs (last five, in memory),
//    settings.rs (auto-paste off by default, hands-free on, wake word), lib.rs command list and a search of
//    the source (no file transcription, no meeting recorder, no third-party cloud AI).
//  - The MIT license is on the main branch (commit of 2026-10-11). The v1.10.0 tag, its release notes and the
//    vox-releases LICENSE still ask companies to buy a license. The page follows the website.
export default {
  rival: { name: 'Vox', mark: '/home/marks/vox.png' },
  lead: 'Both apps turn speech into text on your own computer for free. Compare them across nine rounds on AI polish, meeting notes, file transcription, and workflows.',
  answer:
    'Choose EnviousWispr if you want text pasted where you are typing, plus file transcripts and meeting notes, in one free app. Choose Vox if you want a task list you run by voice, writing modes you can edit, or an app for Windows 10.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'say', win: 'theirs', row: 'Runs a task list on Mac', head: 'A to-do list that listens', text: 'On a Mac, Notch List sits at the top of your screen. Speak to add, finish, reorder or remove tasks. You do not need command words.', visual: { alt: 'You say remind me to call the dentist, and Vox adds the task to its Notch List.', say: 'remind me to call the dentist', app: 'Notch List', items: ['Finish the launch deck', 'Water the office plant'], add: 'Call the dentist', note: 'The list changes. Your clipboard does not.' }, why: 'Vox can run a task list by voice. EnviousWispr does not run tasks.' },
    { id: 'polish', win: 'even', row: 'Gemma 4 or Apple Intelligence, with Voice Modes', head: 'Voice Modes you can edit', text: 'A downloaded Gemma 4 model cleans up your words, or Apple Intelligence on macOS 26. Modes set the style for email, chat and notes, and you can write your own.', visual: { alt: 'A spoken message is cleaned up on the computer, with a choice of Voice Modes below.', where: 'Cleanup on your computer', did: ['Filler', 'Correction'], picks: ['General', 'Minimal', 'Email', 'Chat', 'Notes', 'Code Comment', 'Summary', 'Braindump'], picksTitle: 'Voice Modes' }, why: 'Vox has writing styles you can edit. EnviousWispr has more AI choices, including cloud ones.' },
    { id: 'privacy', win: 'even', row: 'Stays on your computer', head: 'It stays on your computer too', text: 'Vox does not write audio to disk, and says it collects no telemetry. Its privacy page notes that Apple may run Apple Intelligence cleanup on Private Cloud Compute.', visual: { alt: 'A spoken sentence goes into a chip inside the computer and comes out as text, with the Wi-Fi off.', app: 'Vox' }, why: 'Both turn speech into text on your own computer.' },
    { id: 'devices', win: 'even', row: 'Mac and Windows', head: 'Mac and Windows', text: 'Vox runs on Apple Silicon Macs with macOS 14 or later, and on Windows 10 and 11. Notch List is for Mac only.', visual: { devices: [['Mac', 'lap'], ['Windows', 'lap']] }, why: 'Both run on Mac and Windows 11. Vox adds Windows 10. EnviousWispr adds Android.' },
    { id: 'dictionary', win: 'ours', row: 'You type words into a list', head: 'A list you fill in', text: 'Add names and terms by hand. Cleanup uses them, and so does the Whisper speech model. The Parakeet speech model does not.', visual: { alt: 'You type the name Saoirse into the Vox dictionary and add it to the list.', app: 'Dictionary', list: ['Anthropic', 'kubectl', 'OAuth'], note: 'You add each word yourself.' }, why: 'EnviousWispr can also learn a word when you correct it.' },
    { id: 'files', win: 'ours', row: 'Live speech only', head: 'Live speech only', text: 'Vox records from your microphone. It has no option to transcribe an audio or video file.', visual: { alt: 'A video file is dropped on Vox and bounces back. Vox does not transcribe files.', drop: 'No file transcripts', note: 'It listens to your microphone.' }, why: 'Only EnviousWispr can do this job.' },
    { id: 'meetings', win: 'ours', row: 'No meeting recorder', head: 'Built for dictation and tasks', text: 'Vox has no meeting recorder. Its Summary mode can shorten something you dictate yourself.', visual: { alt: 'Vox has no meeting recorder.', app: 'Vox', none: 'No meeting recorder', foot: 'It writes what you dictate.' }, why: 'Only EnviousWispr records meetings.' },
    { id: 'models', win: 'even', row: 'Whisper and Parakeet, on your computer', head: 'Whisper in four sizes, plus Parakeet', text: 'Pick a small English model for a light download, a larger Whisper for more languages, or Parakeet. All run on your computer.', visual: { alt: 'Five speech models in Vox: four Whisper models and Parakeet.', count: '5', models: ['Whisper Tiny English', 'Whisper Small English', 'Whisper Large v3 Turbo', 'Whisper Large v3', 'Parakeet TDT v3'] }, why: 'Both give you a choice of models that run on your computer.' },
    { id: 'price', win: 'even', row: 'Free', why: 'Both are free, and neither needs an account.' },
  ],
  cost: {
    big: '$0', per: 'Free at home and at work, says Vox’s website',
    facts: [['Account or license key', 'Not needed'], ['Donations', 'Optional']],
  },
  more: [
    ['Finished text', 'Pastes where you were typing', 'Copies it; auto-paste is a setting'],
    ['Hands-free', 'Double-press to lock', 'Press to start and stop, or say “Hey Vox”'],
    ['Past dictations', 'In History until you delete them', 'The last five, until you quit'],
    ['Cancel key', 'Escape, with Undo', 'Escape, or a double press if you choose'],
    ['Cloud AI for cleanup', 'Optional, with your key or ChatGPT plan', 'No outside AI provider to pick'],
    ['Source code', 'Open source, GPLv3', 'On GitHub, MIT license'],
  ],
  moving: {
    heading: ['Bring your words', 'with you.'],
    steps: [
      ['Download EnviousWispr', 'It is free. There is no sign-up.'],
      ['Open Dictionary, then Your Words', 'Click Import and pick Vox.'],
      ['Check the list and save', 'You see each word before it joins your dictionary.'],
    ],
    link: ['/help/importing-and-exporting-custom-words/', 'Read the import guide'],
  },
  faqs: [
    { q: 'Is EnviousWispr free, like Vox?', a: 'Yes. Both are free, and neither needs an account. EnviousWispr is open source under GPLv3. Vox’s website says it is free at home and at work, and donations are optional.' },
    { q: 'Do EnviousWispr and Vox both work offline?', a: 'Yes, after you download the models. Vox can clean up text offline with Gemma 4. EnviousWispr can do it with EG-1, its own free model. A cloud AI, if you pick one, needs the internet.' },
    { q: 'Does Vox have AI cleanup like EnviousWispr’s EG-1?', a: 'Yes. Vox cleans up with a downloaded Gemma 4 model, or Apple Intelligence on Macs with macOS 26 or later. Its Voice Modes set the style. EG-1 is our own free model for macOS 14 and later.' },
    { q: 'What is VoxNotch?', a: 'It is a task list at the top of a Mac screen, also called Notch List. You add, finish, remove, reorder and reprioritize tasks by speaking naturally.' },
    { q: 'Is Vox open source?', a: 'Yes. Vox’s source code is on GitHub, now under the MIT license. EnviousWispr is open source under GPLv3.' },
    { q: 'Which Macs do EnviousWispr and Vox support?', a: 'Both need Apple Silicon, M1 or later, and macOS 14 or later. Neither supports Intel Macs. Vox also runs on Windows 10 and 11. EnviousWispr also runs on [Windows 11](/windows/) and Android.' },
    { q: 'Does Vox dictation work on Mac?', a: 'Yes. Use its shortcut and speak. Vox puts the cleaned-up text on your clipboard, ready to paste. You can turn on auto-paste in its settings.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['Vox website', 'https://vox.rizenhq.com/'], ['Vox privacy', 'https://vox.rizenhq.com/privacy'], ['Source code at 1.10.0', 'https://github.com/KlymSerhii/Vox/tree/v1.10.0'], ['License', 'https://github.com/KlymSerhii/Vox/blob/main/LICENSE'], ['Releases', 'https://github.com/KlymSerhii/vox-releases/releases']] },
  related: [['Superwhisper', 'superwhisper'], ['FluidVoice', 'fluidvoice'], ['Handy', 'handy'], ['Juno', 'juno']],
};
