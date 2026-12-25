// Content for /compare/juno/. The page template owns layout; this file owns facts.
// Juno facts checked 2026-12-21:
// - usejuno.co (M2 or newer, macOS 15, 24 GB; free, no usage cap; filler and take-backs; numbers and dates;
//   not a meeting recorder), usejuno.co/download-gate.js (the download is 1.0.9 and applies the same Mac check),
//   usejuno.co/llms.txt.
// - docs.usejuno.co/docs: start/quickstart, start/first-launch, privacy-and-data/overview, reference/models,
//   use-juno/actions, voice-commands, styles, dictionary-and-memory, history.
// - github.com/Cassini-Research/Juno at tag v1.0.11 (the latest tag; MIT). Read: JunoSystemRequirements.swift
//   (24 GB and macOS 15 launch gate), JunoShellApp.swift cancelDictation and workbench/server.py
//   broker_history_cancel_draft (a cancelled dictation keeps its live words in History, to copy),
//   MemoryManagementView.swift (corrections learned from fixes after a paste). Full search of the source found
//   no way to open an audio or video file.
// The setup guide lists M1 as Apple Silicon; no 24 GB stated there. We follow the home page, the download check and the code.
// No source says Juno shows a notice when it learns a word, so the dictionary picture shows its word list.
export default {
  rival: { name: 'Juno', mark: '/home/marks/juno.png' },
  lead: 'Both apps turn your voice into clean text on a Mac for free. Compare their hardware requirements, AI polish models, file transcription, and everyday workflows.',
  answer:
    'Choose EnviousWispr if you have an M1 Mac, less than 24 GB of memory or macOS 14, or you want file transcripts and meeting notes. Choose Juno if your Mac meets its needs and you want to make reminders, notes and alarms, or rewrite selected text, by voice.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'say', win: 'theirs', row: 'Reminders, notes and alarms', head: 'Say “Hey Juno” and it gets done', text: 'Press your shortcut, then say “Hey Juno” to make a note, a reminder or an alarm. They go to Apple Notes, Reminders and Calendar. One sentence can make several. You switch these actions on first.', visual: { alt: 'You ask Juno to remind you to send the agenda. A new reminder appears in your list.', say: 'Hey Juno, remind me tomorrow at 9 to send the agenda', app: 'Reminders', items: ['Book the meeting room', 'Water the office plant'], add: 'Send the agenda', when: 'Tomorrow 9:00', note: 'Added by voice' }, why: 'Juno can run these tasks. EnviousWispr cannot.' },
    { id: 'setup', win: 'ours', row: 'M2, 24 GB, macOS 15', head: 'Check your Mac first', text: 'Juno’s download page asks for an M2 or newer chip, 24 GB of memory and macOS 15. Setup needs two permissions and downloads about 4 GB of models. No account.', visual: { alt: 'Juno setup. Two permissions are allowed, a shortcut is chosen and the voice models download.', app: 'Juno setup', steps: ['Microphone and Accessibility allowed', 'Shortcut chosen', 'Voice models downloaded'] }, why: 'EnviousWispr also runs on M1 and macOS 14, with no 24 GB floor.' },
    { id: 'polish', win: 'even', row: 'On your Mac, with writing styles', head: 'Writing styles for each app', text: 'Juno drops filler and take-backs, and writes numbers and dates the way you would type them. You can give each app its own style. Heavier styles use a Qwen model on your Mac.', visual: { alt: 'A spoken message is cleaned up on the Mac. Six writing styles sit below.', where: 'Cleanup on your Mac', did: ['Filler', 'Correction'], picks: ['Verbatim', 'Casual chat', 'Formal email', 'Structured notes', 'Polished rewrite', 'Commands'], picksTitle: 'Writing styles' }, why: 'EnviousWispr lets you pick the AI. Juno lets you pick a style for each app.' },
    { id: 'editing', win: 'theirs', row: 'Yes, on your Mac', head: 'Select it, then say the change', text: 'Select text and say “make that shorter” or “translate that to Spanish”. It also works on what you just dictated. A model on your Mac does the rewrite.', visual: { alt: 'A long sentence is selected. You say make that shorter, and a short sentence replaces it.', before: 'I just wanted to let you know that the meeting we had planned for Monday has now been moved, and it will take place on Tuesday at 10.', after: 'Monday’s meeting is now on Tuesday at 10.', command: '“Make that shorter”' }, why: 'EnviousWispr does not have this yet.' },
    { id: 'dictionary', win: 'even', row: 'Learns from your fixes', head: 'It learns from your fixes', text: 'When you fix text after Juno pastes it, Juno can learn the correction. You can also add names and terms yourself, and remove any correction that is wrong.', visual: { alt: 'The name Saoirse is added to the word list in Juno.', app: 'Dictionary & Memory', list: ['Avery Chen', 'MLX'], note: 'Juno can also learn from your fixes.' }, why: 'Both can learn from the way you fix your own text.' },
    { id: 'rescue', win: 'ours', row: 'Saves the words in History', head: 'The words wait in History', text: 'Press Escape while you talk, and Juno saves the words it has shown so far. Find them in History and copy them.', visual: { alt: 'Juno History lists a cancelled dictation with the words that were said so far.', app: 'Juno History', items: [['Three ideas for the launch: start with a story', 'Cancelled, today'], ['I will share the proposal by Friday.', 'Today']], note: 'You can copy saved words.' }, why: 'EnviousWispr offers an Undo button right away.' },
    { id: 'privacy', win: 'even', row: 'Stays on your Mac', head: 'It stays on your Mac too', text: 'Juno turns speech into text and rewrites it on your Mac. It has no cloud AI option. It uses the network to download models and updates.', visual: { alt: 'A spoken sentence is turned into text inside the Mac by Juno, with the Wi-Fi off.', app: 'Juno' }, why: 'Both turn your speech into text on your Mac.' },
    { id: 'meetings', win: 'ours', row: 'No meeting recorder', head: 'It is not a meeting recorder', text: 'Juno says it is not a call bot or a meeting recorder. You can still dictate your own notes into Notes, Obsidian or a document.', visual: { alt: 'Juno has no meeting recorder. You can dictate your own notes into any document.', app: 'Juno', none: 'No meeting recorder', foot: 'Dictate your own notes instead.' }, why: 'EnviousMeet records and writes up meetings. Juno does not.' },
    { id: 'price', win: 'even', row: 'Free, with no usage cap', why: 'Both are free, with no account.' },
  ],
  cost: {
    big: '$0', per: 'No paid plan and no account',
    facts: [['Usage cap', 'None'], ['Source code', 'Open, MIT license']],
  },
  more: [
    ['Source code', 'Open source, GPLv3', 'Open source, MIT'],
    ['Words while you talk', 'Live Preview, on from the start', 'Live text on screen'],
    ['Audio and video files', 'Yes, with subtitles', 'No file import'],
    ['Snippets', 'Yes', 'Yes, for all apps or one kind'],
    ['Saved recordings', 'Kept until you delete them, by default', 'Kept 30 days by default'],
    ['Beyond the Mac', 'Android app, Windows on its way', 'Made for the Mac'],
  ],
  moving: {
    heading: ['Bring your words', 'with you.'],
    steps: [
      ['Download EnviousWispr', 'It is free. There is no sign-up.'],
      ['Open Dictionary, then Your Words', 'Click Import and pick Juno.'],
      ['Check the list and save', 'You see each word before it joins your dictionary.'],
    ],
    link: ['/help/importing-and-exporting-custom-words/', 'Read the import guide'],
  },
  faqs: [
    { q: 'Is EnviousWispr free, like Juno?', a: 'Yes. Both are free and open source, with no subscription, usage cap or account. If you choose a cloud AI in EnviousWispr, you use your own plan or key with that provider.' },
    { q: 'What Mac do I need for each app?', a: 'Juno’s download page asks for an M2 or newer chip, 24 GB of memory and macOS 15 or later. EnviousWispr needs Apple Silicon, M1 or later, and macOS 14 or later. Apple Intelligence polish needs macOS 26.' },
    { q: 'Is Juno just a dictation app, or something more?', a: 'Something more. After “Hey Juno”, it can make notes, reminders and alarms. It can also rewrite selected text by voice. EnviousWispr turns speech into text, and also transcribes files and records meetings. It does not run tasks.' },
    { q: 'Does Juno have AI cleanup like EnviousWispr’s EG-1?', a: 'Yes, and it runs on your Mac. Juno uses Whisper Large v3 Turbo for speech and a Qwen3 4B model for heavier styles and rewrites. EG-1 is our own model, free, on your Mac, made to clean up dictation.' },
    { q: 'Can I use EnviousWispr completely offline?', a: 'Yes. After you download the models, transcription works with no internet. AI polish also works offline with EG-1, S1-mini, Apple Intelligence on macOS 26, or a local Ollama model. Cloud AI is optional.' },
    { q: 'Is EnviousWispr open source like Juno?', a: 'Yes, under a different license. EnviousWispr uses GPLv3, so changed versions that you share must stay open under GPLv3. Juno uses the MIT license, which also lets others use its code in closed products.' },
    { q: 'Can I import my Juno custom words into EnviousWispr?', a: 'Yes. Open Dictionary, then Your Words, click Import and pick Juno. You check the list before you save. Only the words you added come over. Read [the import guide](/help/importing-and-exporting-custom-words/).' },
    { q: 'Does Juno support Intel Macs or older Apple Silicon?', a: 'Not Intel. For M1, Juno’s pages differ: the download page asks for M2 or newer, and the setup guide lists M1. EnviousWispr runs on M1 and later, but not on Intel Macs.' },
    { q: 'Can I recover a dictation I cancelled by accident with Juno?', a: 'Yes, in part. Juno saves the words it has shown so far in History, where you can copy them. EnviousWispr offers an Undo button, and keeps the text in History for 24 hours.' },
    { q: 'Can I switch from Juno to EnviousWispr easily?', a: 'Yes. Download EnviousWispr, set your keybind and import your Juno words. Reminders, notes and alarms by voice stay with Juno, because EnviousWispr does not run tasks for you.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['Juno website', 'https://usejuno.co/'], ['Setup', 'https://docs.usejuno.co/docs/start/first-launch'], ['Voice actions', 'https://docs.usejuno.co/docs/use-juno/actions'], ['Voice commands', 'https://docs.usejuno.co/docs/use-juno/voice-commands'], ['Privacy', 'https://docs.usejuno.co/docs/privacy-and-data/overview'], ['Source code', 'https://github.com/Cassini-Research/Juno/tree/v1.0.11']] },
  related: [['Wispr Flow', 'wisprflow'], ['Handy', 'handy'], ['FluidVoice', 'fluidvoice'], ['Superwhisper', 'superwhisper']],
};
