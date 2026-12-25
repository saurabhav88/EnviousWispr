// Content for /compare/wisprflow/. The page template owns layout; this file owns facts.
// Rival facts rechecked 2026-12-21: wisprflow.ai/pricing, /privacy, /notetaker, /whats-new, and
// docs.wisprflow.ai articles 7689167034 (no file upload), 3715544288 (2,000 / 5,000 word caps),
// 4497184932 (Notetaker runs in the cloud), 4048537120 (needs internet),
// 4678293671 (on-screen names), 3191899797 (languages and the Hinglish, British and Swiss examples), 5373093536 (filler and
// "2 actually 3"), 2368263928 (tones), 4816967992 (Command Mode), 5284722493 (sync).
// The `more` rows about dictionary, hands-free and insights were checked 2026-10-17.
export default {
  rival: { name: 'Wispr Flow', mark: '/home/marks/wisprflow.png' },
  lead: 'Both apps turn speech into clean, formatted text. Compare EnviousWispr’s free, on-device dictation and EG-1 AI polish with Wispr Flow’s cloud subscription across nine rounds.',
  answer:
    'Choose EnviousWispr if you want dictation, AI polish, file transcripts and meeting notes in one free Mac app, with your audio kept on your Mac. Choose Wispr Flow if you need one account across Mac, Windows, Linux, iPhone and Android, or shared tools for a team.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'polish', win: 'ours', row: 'Built in, runs in its cloud', head: 'Cleanup is built in', text: 'Flow removes filler, adds punctuation and formats lists. On desktop, it can change your tone for each kind of app, in English.', visual: { alt: 'A spoken message is cleaned up once in the Wispr cloud, then you choose a tone.', where: 'Cleanup in the Wispr cloud', did: ['Filler', 'Correction'], tone: 'for each kind of app, in English' }, why: 'You choose the model, and your text can stay on your Mac.' },
    { id: 'files', win: 'ours', row: 'Not possible', head: 'Live speech only', text: 'Flow’s help center says you cannot upload an audio or video file, on any plan.', visual: { alt: 'A video file is dropped on Wispr Flow and bounces back. It does not accept file uploads.', drop: 'No file uploads', note: 'It listens to live speech only.' }, why: 'Only EnviousWispr can do this job.' },
    { id: 'privacy', win: 'ours', row: 'Goes to its servers', head: 'It goes to Wispr’s servers', text: 'Flow needs the internet to turn speech into text. You can turn off cloud storage and model training.', film: true, why: 'Your audio never leaves your Mac, and it works offline.' },
    { id: 'price', win: 'ours', row: 'Free up to a limit, then $12 to $15 a month', why: 'It is free at any number of words.' },
    { id: 'meetings', win: 'even', row: 'Yes, in its cloud', head: 'Notetaker does more with your notes', text: 'No bot joins here either. You can share notes, ask questions across meetings, and record on more devices.', visual: { alt: 'Shared meeting notes. You ask who will update the pricing page, and the AI answers Marcus.', ask: 'Who will update the pricing page?', reply: 'Marcus. He agreed to do it in this meeting.', foot: 'Made in the Wispr cloud. Mac, Windows, Linux, iPhone and iPad.' }, why: 'EnviousMeet can stay on your Mac. Notetaker does more, on more devices.' },
    { id: 'languages', win: 'even', row: '100+', head: '100+ languages', text: 'Flow detects one language per dictation. It also has regional spelling, and Hinglish.', visual: { said: [['hi-Latn', 'Hinglish', 'कल meeting में मिलते हैं', 'Kal meeting mein milte hain'], ['en-GB', 'British English', 'the color of the center', 'the colour of the centre'], ['de-CH', 'Swiss German', 'die nächste Straße', 'die nächste Strasse']] }, why: 'Both cover far more languages than most people need.' },
    { id: 'apps', win: 'even', row: 'Reads names on your screen', head: 'It reads names on your screen', text: 'Flow can use text from the app you are in to spell names correctly. It also fits spacing and capitals to your text.', visual: { alt: 'The name Siobhán is on the screen, so the reply spells it correctly.', name: 'Siobhán', mail: 'Here are the slides for Friday.', say: 'thanks shivawn', hello: 'Thanks,' }, why: 'Flow can read names from your screen. EnviousWispr goes back to where you started.' },
    { id: 'editing', win: 'theirs', row: 'Yes, with Command Mode', head: 'Command Mode', text: 'Select some text and say what to change. It needs a paid plan. Flow also has saved rewrites, called Transforms, and a scratchpad.', visual: { alt: 'A long sentence is selected. You say make this more concise, and a short sentence replaces it.', before: 'I just wanted to let you know that the meeting we had planned for Monday has now been moved, and it will take place on Tuesday at 10.', after: 'Monday’s meeting is now on Tuesday at 10.', command: '“Make this more concise”' }, why: 'EnviousWispr does not have this yet.' },
    { id: 'devices', win: 'theirs', row: 'Mac, Windows, Linux, iPhone, iPad, Android', head: 'Almost everywhere, with one account', text: 'Words and snippets sync between devices. Teams can share them. Companies get SSO, SOC 2 and HIPAA agreements.', visual: { devices: [['Mac', 'lap'], ['Windows', 'lap'], ['Linux', 'lap'], ['iPhone', 'phone'], ['iPad', 'pad'], ['Android', 'phone']] }, why: 'It runs on more devices and has more tools for companies.' },
  ],
  cost: {
    big: '$144', per: 'a year for Pro, or $15 month to month',
    facts: [['Free plan on desktop', 'Slows down after 2,000 words a week'], ['Free plan limit', 'Stops at 5,000 words a week']],
  },
  scores: {
    heading: ['What did an', 'outside tester find?'],
    copy: 'The YouTube channel Mostly Mac ran seven Mac dictation apps through the same passages. EnviousWispr scored higher overall and tied for first. Wispr Flow scored higher for accuracy.',
    rows: [['Overall', 8.5, 7.5], ['Accuracy', 8, 9]],
    url: 'https://www.youtube.com/watch?v=tkV_A_6HFRQ&t=385s',
    note: 'One reviewer’s scores out of 10, September 2026. Both apps have changed since.',
  },
  more: [
    ['Account', 'Not needed', 'Required'],
    ['Source code', 'Open source, GPLv3', 'Closed'],
    ['Custom words', 'Yes, with matching for words that sound alike', 'Yes, learns from corrections and shares with a team'],
    ['Snippets', 'Yes, kept on your Mac', 'Yes, with team sharing'],
    ['Hands-free', 'Double-press to lock', 'Separate optional shortcut'],
    ['Usage insights', 'Word count and time saved', 'Speed, corrections, app breakdown and streaks'],
  ],
  moving: {
    heading: ['Bring your words', 'with you.'],
    steps: [
      ['Download EnviousWispr', 'It is free. There is no sign-up.'],
      ['Open Dictionary, then Your Words', 'Click Import and pick Wispr Flow.'],
      ['Check the list and save', 'You see each word before it joins your dictionary.'],
    ],
    link: ['/help/importing-and-exporting-custom-words/', 'Read the import guide'],
  },
  faqs: [
    { q: 'Is there a free alternative to Wispr Flow?', a: 'Yes. EnviousWispr is a free, open source dictation app for Mac. It also polishes your text with AI, transcribes audio and video files, and records meetings. It needs no account or subscription.' },
    { q: 'Can Wispr Flow transcribe an audio file?', a: 'No. Wispr Flow’s help center says you cannot upload an existing audio or video file on any plan. EnviousWispr can [transcribe a file](/help/transcribe-a-file/) on your Mac, polish the text and export SRT or WebVTT subtitles.' },
    { q: 'Does EnviousWispr work with Apple Intelligence?', a: 'Yes. On macOS 26 or later, Apple Intelligence can polish your dictation and write meeting summaries on your Mac. On macOS 14 and 15 you can use EG-1, our own free model, for polish.' },
    { q: 'Does EnviousWispr work offline?', a: 'Yes. After you download the models, transcription works with no internet. Cleanup works offline too if you choose a local model.' },
    { q: 'Does Wispr Flow keep my audio on my Mac?', a: 'No. Wispr Flow says transcription always happens in the cloud. EnviousWispr always transcribes on your Mac.' },
    { q: 'Does EnviousWispr ever use the cloud?', a: 'Your audio stays on your Mac. If you pick a cloud AI, your text and cleanup details go straight to that provider. The app also sends anonymous usage data and crash reports. You can turn both off in App Settings, under Privacy.' },
    { q: 'Can I move my Wispr Flow dictionary?', a: 'Yes. EnviousWispr can [import your custom words](/help/importing-and-exporting-custom-words/) from Wispr Flow on the same Mac. You can import snippets separately.' },
    { q: 'Will my audio be used for training?', a: 'Not by us. Your audio becomes text on your Mac, and Envious Labs never receives it. Your recordings stay in History on your Mac until you delete them. You can choose a shorter time, or turn off saving.' },
    { q: 'Is EnviousWispr open source?', a: 'Yes. The app is open source under the GPLv3 license. Anyone can read the code, build it and suggest a change on GitHub.' },
    { q: 'What happens to my clipboard when EnviousWispr pastes text?', a: 'The app puts your clipboard back after it pastes. That setting is on from the start. If another app changes the clipboard at the same time, EnviousWispr leaves the new content alone.' },
    { q: 'Does EnviousWispr cut off the first word?', a: 'Rarely. While the microphone is ready, the app keeps the half second before you press the key. Right after a long rest, the first word or two can still be lost.' },
    { q: 'What Mac do I need for EnviousWispr?', a: 'You need a Mac with Apple Silicon, M1 or later, and macOS 14 Sonoma or later. Intel Macs are not supported.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked the rounds on 21 December 2026, and the smaller differences on 17 October 2026.', links: [['Pricing', 'https://wisprflow.ai/pricing'], ['Privacy', 'https://wisprflow.ai/privacy'], ['File uploads', 'https://docs.wisprflow.ai/articles/7689167034-can-i-upload-audio-files-to-wispr-flow-for-transcription'], ['Meetings', 'https://docs.wisprflow.ai/articles/4497184932-notetaker-privacy-and-security-overview'], ['Word limits', 'https://docs.wisprflow.ai/articles/3715544288-weekly-word-limit-not-resetting-troubleshooting-guide'], ['Features', 'https://wisprflow.ai/features'], ['What’s new', 'https://wisprflow.ai/whats-new']] },
  related: [['Superwhisper', 'superwhisper'], ['FluidVoice', 'fluidvoice'], ['Apple Dictation', 'apple-dictation'], ['Willow Voice', 'willow-voice']],
};
