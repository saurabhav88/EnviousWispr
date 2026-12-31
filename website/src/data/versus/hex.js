// Content for /compare/hex/. The page template owns layout; this file owns facts.
// This is the new Hex by Anomaly (github.com/anomalyco/hex), not the Swift app by Kit Langton.
// Rival facts checked 2026-12-21 against release v3.9.1 (commit 26e54a836bad1398b825bccd436b67eb573004b5):
// anoma.ly/hex (platforms, price, MIT), /hex/llms.txt (no telemetry statement, offline, Android 12+, iOS 18+),
// /hex/mac (macOS 15, Apple silicon), /hex/meetings (no bot, You/Them, summaries, SRT/VTT), /hex/labs
// (off by default: live text, Keep cancelled words, Apple Intelligence cleanup, Neutral voice, Rewrite as a
// prompt, speaker diarization, Paste dictation audio), /hex/iphone, /hex/android and /hex/privacy.
// Source at the tag: README.md (output steps, per app or website, CLI, local API, SDK, MCP, History 7 days);
// docs/cleanup-v3-runtime.md (fillers and spoken corrections removed, no new words) and
// src/app_settings/dictation_defaults.rs (cleanup and learn-from-corrections on by default);
// src/app_settings/dictation_processing.rs (OpenCode rewrite off by default); docs/opencode-compatibility.md;
// src/transcription/definitions.rs (MODELS has 22 entries: 20 GGUF models outside Labs, Apple Speech on
// Mac, and Parakeet Ultra in Labs; custom GGUF files are extra); src/dictation/cancel_confirm.rs (second
// press to cancel after 5 seconds); src/meeting/generator.rs (chapters and summaries are written by Apple
// Intelligence or OpenCode); src/app_settings/meetings.rs (Slack huddle names, meetings opt-in);
// docs/transforms (anoma.ly/hex/docs/transforms.md). Old app: github.com/kitlangton/Hex (archived).
import { cleanupTest, model, pct } from '../cleanup-test.js';

const eg1 = model('eg1');
const hex = model('hex');
const skill = (m, type) => m.by_type[type];
const cases = cleanupTest.cases.toLocaleString('en-US');

export default {
  rival: { name: 'Hex', mark: '/home/marks/hex.svg' },
  lead: 'Both apps are free, open source, and run transcription on your Mac. Compare them across eight rounds, including public EG-1 cleanup benchmark scores, platforms, and workflows.',
  answer:
    'Choose EnviousWispr if you want AI polish on your Mac that can repair grammar and lay out lists, Undo for a cancelled dictation, or support for macOS 14. Choose Hex if you use Linux or an iPhone, want many more speech models, or want to script your dictation.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'polish', win: 'ours', row: 'Small cleanup model, on for English', head: 'A small model tidies your words', text: 'It removes fillers, follows spoken corrections and fixes punctuation, on your computer. It is on by default for English. Rewrites through OpenCode, or Apple Intelligence in Mac Labs, are off by default.', visual: { alt: 'A spoken message is tidied by a small model on the computer. Optional rewrites are listed below.', where: 'A small model on your computer', did: ['Filler', 'Correction'], picksTitle: 'Optional rewrites, off by default', picks: ['An OpenCode model', 'Apple Intelligence (Mac, Labs)'] }, why: 'EnviousWispr’s AI polish can also repair grammar and lay out lists on your Mac. In Hex, a rewrite takes OpenCode, a Labs switch or your own script.' },
    { id: 'price', win: 'even', row: 'Free and open source, MIT', why: 'Both are free and open source, with no word limit. A cloud AI you choose may charge you in either app.' },
    { id: 'say', win: 'theirs', row: 'Scripts, command line, local API, MCP', head: 'Built for people who script', text: 'Hex has a command line, a local API and a TypeScript SDK. Your own JavaScript can change text or run commands before it pastes. An MCP server lets coding agents read your meetings.', visual: { alt: 'You say ship the fix on Friday. Your own script joins the steps that run before the text is pasted.', say: 'ship the fix on Friday', app: 'Output steps', items: ['Word replacements', 'Built-in cleanups'], add: 'Your own script', when: 'JavaScript', note: 'Steps run before the text is pasted.' }, why: 'EnviousWispr has snippets you set up once, plus emoji and slash commands. If you write code, Hex lets your own scripts act on what you say.' },
    { id: 'devices', win: 'theirs', row: 'Mac, Windows, Linux, iPhone, Android preview', head: 'Desktop and phone', text: 'Hex runs on Apple silicon Macs, Windows and Linux. It has an iPhone keyboard on the App Store, and an Android preview you download from its site.', visual: { devices: [['Mac', 'lap'], ['Windows', 'lap'], ['Linux', 'lap'], ['iPhone', 'phone'], ['Android preview', 'phone']] }, why: 'Both run on Mac and Windows. Hex adds Linux and iPhone.' },
    { id: 'models', win: 'theirs', row: '20+ in its catalog, or your own', head: 'A much longer list', text: 'Parakeet, Whisper, Cohere, Qwen3-ASR, Nemotron, Granite and more run on your computer, including models made for one language. You can also add your own GGUF model file.', visual: { alt: 'Hex lists 20 or more speech models, and you can add your own file.', count: '20+', unit: 'speech models in its catalog', models: ['Parakeet', 'Whisper large-v3-turbo', 'Cohere Transcribe 2', 'Qwen3-ASR', 'Nemotron 3.5', 'Granite Speech 5.0', 'GigaAM', 'Your GGUF file'], note: 'On macOS 26 or later, you can also pick Apple Speech.' }, why: 'Hex has far more speech models to choose from.' },
    { id: 'meetings', win: 'even', row: 'Yes, on Mac, Windows and Linux', head: 'Meetings on three systems', text: 'No bot joins here either. You get a You and Them transcript, with Slack huddle names on Mac and Windows. Apple Intelligence or OpenCode can write chapters and a summary. Telling other voices apart is in Labs.', visual: { alt: 'You ask what was agreed about pricing, and a connected agent answers from the meeting.', ask: 'What did we agree about pricing?', reply: 'The pricing page gets updated this week.', badge: 'Mac, Windows, Linux', foot: 'Questions go through an agent you connect.' }, why: 'Both record with no bot. EnviousMeet writes who said what. It is in Beta and Mac only, while Hex also covers Windows and Linux.' },
    { id: 'rescue', win: 'ours', row: 'Asks before a long cancel. Saving is in Labs', head: 'It asks before a long cancel', text: 'After five seconds of recording, Hex wants a second press to cancel. On Mac, the Labs switch Keep cancelled words also saves what you said to History, which lasts 7 days by default.', visual: { alt: 'Hex History shows a cancelled dictation, labeled Cancelled, when Keep cancelled words is on.', app: 'History', items: [['Three ideas for the launch: start with a story.', 'Cancelled'], ['See you at the airport at 9.', 'Yesterday']], note: 'With Keep cancelled words on, in Mac Labs.' }, why: 'EnviousWispr’s recovery is on from day one. Hex can save the words only on Mac, with a Labs switch.' },
    { id: 'privacy', win: 'even', row: 'Speech to text on your computer', head: 'Speech becomes text on your computer', text: 'It works offline, with no account. Hex says its app has no telemetry. An OpenCode rewrite sends your text to the model you pick. A Mac Labs switch can also paste the audio into the OpenCode desktop app.', visual: { alt: 'A spoken sentence goes into a chip inside the computer and comes out as text, with the Wi-Fi off.', app: 'Hex' }, why: 'Both turn speech into text on your device. Hex says it has no telemetry. EnviousWispr sends anonymous usage and crash reports unless you turn them off.' },
  ],
  cost: {
    big: '$0', per: 'No subscription and no account',
    facts: [['Word limit', 'None'], ['OpenCode rewrite, if you turn it on', 'Your model provider may charge']],
  },
  test: {
    keys: ['hex'],
    heading: ['EG-1 and Hex,', 'same dictations.'],
    copy: `This compares EG-1 with Hex’s standard cleanup. On texts that were already clean, Hex got ${skill(hex, 'clean').good} of ${skill(hex, 'clean').cases} right and EG-1 got ${skill(eg1, 'clean').good}. On short lists inside a sentence, both got ${skill(hex, 'inline_enumeration').good} of ${skill(hex, 'inline_enumeration').cases}. EG-1 did better when the speaker changed their mind: ${pct(skill(eg1, 'self_correction').good_pct)} against ${pct(skill(hex, 'self_correction').good_pct)}. Hex kept the spoken lists as sentences, which our rules count as missed cleanup. Without those ${skill(hex, 'spoken_list').cases} texts, Hex scored ${pct(hex.good_pct_without_spoken_lists)} and EG-1 ${pct(eg1.good_pct_without_spoken_lists)}.`,
    method: 'We used the Mac version of Hex 3.9.1 and its default cleanup model, through Hex’s own offline cleanup command. Hex’s source code shows that live dictation uses the same cleanup step. We did not dictate into the app itself. We did not test Hex’s OpenCode rewrite or its Labs rewrite options, which are off by default and could score differently.',
  },
  more: [
    ['Mac needed', 'Apple Silicon, macOS 14 or later', 'Apple silicon, macOS 15 or later'],
    ['Source code', 'Open source, GPLv3', 'Open source, MIT'],
    ['Cleanup for each app', 'One polish style. S1-mini has style settings', 'Different steps per app or website'],
    ['Words on screen while you talk', 'Live Preview, on unless you switch it off', 'Live text, a Labs switch'],
    ['Custom words', 'Learns when you fix a word', 'One list. Learns from fixes on Mac'],
    ['Audio and video files', 'Drop one in, get SRT or WebVTT', 'The hex transcribe command, or Import audio on Mac'],
  ],
  faqs: [
    { q: 'Is EnviousWispr free, like Hex?', a: 'Yes. Both apps are free and open source, with no account, subscription or word limit. Hex uses the MIT license. EnviousWispr uses GPLv3. If you choose a cloud AI provider in either app, that provider may charge you.' },
    { q: 'What is the main difference between Hex and EnviousWispr?', a: 'Cleanup and reach. Hex’s standard cleanup is a small English model that edits your words. EnviousWispr’s AI polish can also repair grammar and lay out lists and emails. Hex runs on more platforms, offers more speech models and has developer tools.' },
    { q: 'Does Hex have AI polish?', a: 'Yes. A small cleanup model is on by default for English. Rewrites are optional and off: through OpenCode, through your own script, or on Mac through Labs, with Apple Intelligence cleanup, Neutral voice and Rewrite as a prompt.' },
    { q: 'Which app cleans up dictation better, Hex or EnviousWispr?', a: `In our own test of ${cases} short English dictations, EG-1 cleaned up ${pct(eg1.good_pct)} correctly and Hex’s standard cleanup ${pct(hex.good_pct)}. Without the spoken lists, Hex scored ${pct(hex.good_pct_without_spoken_lists)}. We make EG-1 and wrote the test. We did not test Hex’s optional rewrites.` },
    { q: 'Can both apps work offline?', a: 'Yes, once the speech model has downloaded. EnviousWispr can polish offline with EG-1, S1-mini by Superwhisper, Apple Intelligence on macOS 26 or later, or a downloaded Ollama model. Hex’s standard cleanup runs on your computer too.' },
    { q: 'Which Macs do Hex and EnviousWispr support?', a: 'Both need Apple silicon, so neither runs on an Intel Mac. EnviousWispr needs macOS 14 Sonoma or later. Hex needs macOS 15 Sequoia or later.' },
    { q: 'Does EnviousWispr work on Windows, Linux or iPhone like Hex?', a: 'On Windows, yes: there is a free [EnviousWispr app for Windows 11](/windows/), and an [Android app](/android/) too. There is no Linux or iPhone version. Hex runs on Mac, Windows and Linux, has an iPhone app on the App Store, and offers an Android preview.' },
    { q: 'Can I bring my Hex vocabulary into EnviousWispr?', a: 'Yes, as a list. EnviousWispr has no one-click import for Hex. Under Dictionary, paste your words or open a text or CSV file, then review them before they are added. See [importing custom words](/help/importing-and-exporting-custom-words/).' },
    { q: 'Is the old Hex app by Kit Langton the same as this one?', a: 'It is the predecessor. The original Swift app is no longer maintained, and its page sends people to the new Hex from Anomaly, the makers of OpenCode. This comparison covers the new app, version 3.9.1.' },
    { q: 'Can Hex use OpenCode for dictation?', a: 'Yes. Hex can send a dictation to a running OpenCode service for a rewrite, with a model you choose. It is off by default. Dictation and the standard cleanup work without OpenCode.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026, against Hex 3.9.1.', links: [['Hex', 'https://anoma.ly/hex/'], ['Summary for AI tools', 'https://anoma.ly/hex/llms.txt'], ['Hex for Mac', 'https://anoma.ly/hex/mac'], ['Meetings', 'https://anoma.ly/hex/meetings/'], ['Labs', 'https://anoma.ly/hex/labs'], ['iPhone', 'https://anoma.ly/hex/iphone'], ['Android', 'https://anoma.ly/hex/android'], ['Release v3.9.1', 'https://github.com/anomalyco/hex/releases/tag/v3.9.1'], ['README', 'https://github.com/anomalyco/hex/blob/v3.9.1/README.md'], ['Cleanup contract', 'https://github.com/anomalyco/hex/blob/v3.9.1/docs/cleanup-v3-runtime.md'], ['Model list', 'https://github.com/anomalyco/hex/blob/v3.9.1/src/transcription/definitions.rs'], ['Cancel rule', 'https://github.com/anomalyco/hex/blob/v3.9.1/src/dictation/cancel_confirm.rs'], ['Old Swift app', 'https://github.com/kitlangton/Hex']] },
  related: [['Handy', 'handy'], ['FluidVoice', 'fluidvoice'], ['Superwhisper', 'superwhisper'], ['Wispr Flow', 'wisprflow']],
};
