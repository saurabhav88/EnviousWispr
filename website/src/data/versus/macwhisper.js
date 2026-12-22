// Content for /compare/macwhisper/. The page template owns layout; this file owns facts.
// Rival facts checked 2026-12-21:
// macwhisper.com: the Free and Pro table (check marks), the €64 price, "over 100 languages", and the
//   page's own questions (Intel Macs, older macOS, iOS, App Store differences).
// goodsnooze.gumroad.com/l/macwhisper: Pro licence option at €69, free and Pro feature lists (cloud
//   transcription services, Parakeet, watch folders, student discount).
// macwhisper.helpscoutdocs.com articles 14 (dictation; not in the App Store version), 62 (on-screen
//   text), 19 (batch), 35 (watch folders), 30 (meetings), 40 (App Store version), 33 (iPhone keyboard).
// macwhisper-site.vercel.app/release_notes.html (15.0 needs macOS 15; Apple's on-device model for AI prompts).
// apps.apple.com/us/app/whisper-transcription/id1668083311 (iPhone, iPad, Mac).
export default {
  rival: { name: 'MacWhisper', mark: '/home/marks/macwhisper.png' },
  lead: 'Both apps turn speech and recordings into text. Here they are side by side, in eight rounds. We make EnviousWispr, so we also show you where MacWhisper wins.',
  answer:
    'Choose EnviousWispr if you want dictation, AI cleanup, file transcripts and meeting notes in one free Mac app. Choose MacWhisper if you handle piles of recordings and want batches, watch folders and more export formats, or you want it on iPhone and iPad.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'files', win: 'theirs', row: 'Yes, more formats and batches', head: 'Built for a pile of files', text: 'SRT, VTT and text export are free. macwhisper.com lists DOCX and PDF under Pro. Pro also adds automatic speaker labels, batch transcription, watch folders and YouTube links.', visual: { alt: 'A video becomes a transcript with speaker labels, with a choice of five export formats.', formats: ['SRT', 'VTT', 'TXT', 'DOCX', 'PDF'], note: 'macwhisper.com lists DOCX and PDF under Pro. Automatic speaker labels, batches and watch folders need Pro.' }, why: 'It has more export formats and more ways to handle many files.' },
    { id: 'apps', win: 'even', row: 'Free system-wide dictation', head: 'Dictation in any app', text: 'Dictation into any text field is free in the version from macwhisper.com. An optional setting reads words on screen to help with names. Pro can use a different AI prompt for each app.', visual: { alt: 'The name Siobhán is on the screen, and the dictated reply uses that spelling.', name: 'Siobhán', mail: 'Here are the slides for Friday.', say: 'thanks shivawn', hello: 'Thanks,' }, why: 'MacWhisper can use words on your screen. EnviousWispr goes back to where you started.' },
    { id: 'polish', win: 'ours', row: 'With Pro, using an AI you pick', head: 'AI cleanup with Pro', text: 'Pro can fix spelling, grammar and punctuation as you dictate, or follow your own prompt. You pick the AI: Apple\'s on-device model on newer Macs, a local one through Ollama or LM Studio, or a cloud service with your key.', visual: { plain: true, alt: 'A spoken message is cleaned up by the AI you picked.', where: 'The AI you picked', did: ['Spelling', 'Grammar'], picksTitle: 'Some of the AI choices', picks: ['Apple', 'OpenAI', 'Claude', 'Gemini', 'Ollama', 'LM Studio'] }, why: 'Cleanup in EnviousWispr is free, and it has a model of its own.' },
    { id: 'price', win: 'ours', row: 'Free plan, Pro €64 to €69 once', why: 'EnviousWispr is free, with no paid plan to move up to.' },
    { id: 'privacy', win: 'even', row: 'On your Mac, or a cloud you pick', head: 'On your Mac, with a cloud option', text: 'Its local models turn speech into text on your Mac. Pro can also send audio to a cloud service you pick, such as OpenAI, ElevenLabs or Deepgram.', visual: { alt: 'Speech becomes text on the Mac, and a switch shows the optional cloud service.', app: 'MacWhisper', cloud: 'ElevenLabs' }, why: 'Both can keep your voice on your Mac. MacWhisper also offers cloud speech services.' },
    { id: 'meetings', win: 'even', row: 'Yes, listed under Pro', head: 'It spots your meetings', text: 'No bot joins your call. The version from macwhisper.com can notice a meeting and offer to record it. You can then transcribe, summarize and chat about it. macwhisper.com lists meeting recording under Pro.', visual: { alt: 'Meeting notes. You ask what was decided, and the AI answers that the team ships on Friday.', ask: 'What did we decide?', reply: 'Ship on Friday, if the test passes.', badge: 'Recorded on this Mac', foot: 'Chat uses an AI service you connect.' }, why: 'Both record calls with no bot. macwhisper.com lists automatic recording under Pro. EnviousMeet is in Beta, and MacWhisper\'s help page calls its automatic recording beta too.' },
    { id: 'languages', win: 'even', row: '100+', head: '100+ languages', text: 'MacWhisper lists over 100 languages for transcription. You can pick one or let the app detect it. Pro can also translate your transcripts.', visual: { count: '100+', unit: 'languages' }, why: 'Both cover far more languages than most people need.' },
    { id: 'devices', win: 'even', row: 'Mac, iPhone, iPad', head: 'On your iPhone and iPad too', text: 'On iPhone and iPad it is called Whisper Transcription. It has a dictation keyboard, and its local models are free there.', visual: { devices: [['Mac', 'lap'], ['iPhone', 'phone'], ['iPad', 'pad']] }, why: 'MacWhisper covers iPhone and iPad. EnviousWispr covers Android.' },
  ],
  cost: {
    big: '€64', per: 'once for Pro on macwhisper.com. Its Gumroad store lists €69.',
    facts: [['Free plan', 'Dictation, files and SRT subtitles'], ['Pro adds', 'AI cleanup, batches, speaker labels, and meeting recording (per macwhisper.com)']],
  },
  more: [
    ['Intel Macs', 'Not supported', 'Runs, though speed may vary'],
    ['Older macOS', 'Needs macOS 14 or later', 'Needs macOS 15. Older builds for Sonoma, Ventura and Monterey'],
    ['Mac versions', 'One download from our site', 'Its site, or the App Store without dictation'],
    ['Online video', 'Saved audio and video files', 'Also YouTube links, with Pro'],
    ['Automation', 'Share menu in Finder and Voice Memos', 'Share menu and Shortcuts. Command line, Zapier and Obsidian with Pro'],
    ['Translation', 'A separate key, with a cloud model you choose', 'Translates transcripts and subtitles, with Pro'],
    ['Discounts', 'Nothing to discount. It is free', '25% off Pro for students, journalists and non-profits'],
  ],
  faqs: [
    { q: 'Is EnviousWispr a MacWhisper alternative?', a: 'Yes. Both offer dictation, file transcripts and meeting recording. EnviousWispr includes free local AI polish on Apple Silicon Macs. MacWhisper offers more export formats, batch transcription, watch folders and a command line tool.' },
    { q: 'Is EnviousWispr really free?', a: 'Yes. Dictation, file transcripts and local AI polish are free, with no account or subscription. A cloud provider may charge you if you choose one. The app is open source under GPLv3. Models have their own licenses.' },
    { q: 'Does EnviousWispr work offline?', a: 'Yes, after you download your speech model and a local polish model. Cloud polish needs the internet, and sends your text and cleanup details straight to the provider you chose.' },
    { q: 'Can I use MacWhisper for dictation?', a: 'Yes. The version from macwhisper.com dictates into any text field, and this is free. Pro adds AI grammar cleanup and your own prompts, using an AI service you choose, including Apple\'s on-device model. The App Store version does not dictate on Mac.' },
    { q: 'What is the difference between MacWhisper free and Pro?', a: 'The free plan covers dictation, file transcripts and subtitle export. Pro, bought once on macwhisper.com, adds AI cleanup in dictation, batch transcription, watch folders, automatic speaker labels and a command line tool. macwhisper.com also lists automatic meeting recording under Pro.' },
    { q: 'What Mac do I need?', a: 'EnviousWispr needs macOS 14 or later and Apple Silicon, M1 or later. Intel Macs are not supported. Apple Intelligence polish needs macOS 26 or later. MacWhisper also runs on Intel Macs, where speed may vary.' },
    { q: 'Does EnviousWispr support subtitle export?', a: 'Yes. [Transcribe a File](/help/transcribe-a-file/) saves SRT and WebVTT subtitles from audio and video files. MacWhisper exports SRT and VTT subtitles too.' },
    { q: 'Is there a free MacWhisper alternative for dictation?', a: 'Yes. EnviousWispr gives you free dictation and local AI cleanup on Apple Silicon Macs. MacWhisper also has free dictation, and keeps its AI cleanup for Pro.' },
    { q: 'Will my audio be used for training?', a: 'Envious Labs does not receive your audio or transcripts. Speech becomes text on your Mac. If you choose a cloud AI for polish or meeting summaries, that provider handles the text it receives under its own terms.' },
    { q: 'Can I use both EnviousWispr and MacWhisper?', a: 'Yes. You could use EnviousWispr for everyday dictation and MacWhisper for a folder full of recordings. Both can import a recording.' },
    { q: 'Does EnviousWispr support speaker diarization?', a: 'Yes, for imported recordings and meetings. Speaker turns are labelled when the app can tell voices apart, and you can rename them. EnviousMeet can also show live labels during a call. MacWhisper offers speaker recognition in Pro, including live in meetings with some models.' },
    { q: 'What happens to my clipboard when EnviousWispr pastes text?', a: 'With clipboard restore on, which is the default, your old clipboard normally comes back after a paste, unless another app changed it. Text inserted straight into a box never touches the clipboard. See [clipboard help](/help/clipboard-preservation/).' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['MacWhisper plans', 'https://www.macwhisper.com/'], ['Gumroad store', 'https://goodsnooze.gumroad.com/l/macwhisper'], ['Dictation', 'https://macwhisper.helpscoutdocs.com/article/14-how-to-use-the-dictation-feature'], ['On-screen text', 'https://macwhisper.helpscoutdocs.com/article/62-dictation-on-macos-273-allowing-macwhisper-in-system-app-protection-override'], ['Meetings', 'https://macwhisper.helpscoutdocs.com/article/30-record-meetings'], ['Watch folders', 'https://macwhisper.helpscoutdocs.com/article/35-automatically-transcribing-files-in-watch-folders'], ['App Store version', 'https://macwhisper.helpscoutdocs.com/article/40-macwhisper-whisper-transcription-difference'], ['iPhone and iPad', 'https://macwhisper.helpscoutdocs.com/article/33-macwhisper-for-ios'], ['App Store', 'https://apps.apple.com/us/app/whisper-transcription/id1668083311'], ['Release notes', 'https://macwhisper-site.vercel.app/release_notes.html']] },
  related: [['Wispr Flow', 'wisprflow'], ['Superwhisper', 'superwhisper'], ['VoiceInk', 'voiceink'], ['Otter.ai', 'otter-ai']],
};
