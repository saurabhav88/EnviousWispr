// Content for /compare/fluidvoice/. The page template owns layout; this file owns facts.
// FluidVoice facts checked 2026-12-21, source code read at release tag v1.6.15 (bfd81e217c6b):
// - github.com/altic-dev/FluidVoice: README (macOS 15+, Intel uses Whisper, platform betas, FluidMeet,
//   Ripple and Splash as research previews), LICENSE (GPLv3), release notes v1.6.11 to v1.6.15.
// - fluidvoice.com (free for personal use), /enterprise (enterprise licensing), /privacy (no accounts,
//   audio history off by default, optional cloud providers), /meet, /windows, /ios, /android, /linux.
// - Sources/Fluid/UI/Models/ModelsScreen.swift (Apple ASR Legacy may process audio on Apple's servers;
//   the other speech models run on the Mac).
// - ContentView.swift (Escape saves a cancelled dictation to History when History is on, no paste).
// - Persistence/SettingsStore.swift (speech model list, history and audio history defaults).
// - Services/ModelRepository.swift (AI providers). UI/SettingsView.swift (Edit Mode, Command Mode).
// - UI/FileTranscriptionView.swift (text and JSON export, speaker labels),
//   Services/FileTranscriptionService.swift (input formats). A search of Sources found no SRT or WebVTT.
// - UI/CustomDictionaryView.swift (Train by Voice, three tries),
//   Services/AutomaticDictionaryTrainingSession.swift ("Added to Dictionary").
import { model, pct } from '../cleanup-test.js';
import speed from '../../../public/benchmarks/fluidvoice-2026-12-21.json';

const [eg1, mini, micro, ripple, splash] = ['eg1', 'eg1-mini', 'eg1-micro', 'ripple', 'splash'].map(model);
const inline = (name) => pct(speed.results[name].good_pct_without_inline_lists);
const seconds = (name) => (Math.round(speed.results[name].cleanup_ms_median_m1_8gb / 10) / 100).toFixed(2);

export default {
  rival: { name: 'FluidVoice', mark: '/home/marks/fluidvoice.png' },
  lead: 'Both apps turn your voice into clean text on a Mac. Here they are side by side, in nine rounds. We make EnviousWispr, so we also show you where FluidVoice wins.',
  answer:
    'Choose EnviousWispr if you run macOS 14, want subtitle files from your recordings, or want Undo after a cancelled dictation. Choose FluidVoice if you want to edit text by voice, run voice commands, try many speech models or use an Intel Mac.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'polish', win: 'even', row: 'Its own models, or your provider', head: 'Its own models, or your provider', text: 'Fluid 1.1 Ripple and Splash clean up on Apple silicon Macs. Both are research previews. You can set strength and tone for work and personal apps, turn on email writing, or connect a cloud provider, Ollama or LM Studio.', visual: { alt: 'A spoken message is cleaned up by FluidVoice. Its AI choices sit below.', where: 'Cleanup on your Mac or your provider', did: ['Filler', 'Correction'], picksTitle: 'Some of the AI choices', picks: ['Fluid 1.1 Ripple', 'Fluid 1.1 Splash', 'OpenAI', 'Anthropic', 'Google', 'Groq', 'Ollama', 'LM Studio'] }, why: 'Both can clean up on your Mac, and both let you choose the AI.' },
    { id: 'rescue', win: 'ours', row: 'Saved to History', head: 'It waits in History', text: 'With History on, pressing Escape still saves what you said to History. FluidVoice does not paste it then. You can copy it, or set up a Paste Last Transcription shortcut.', visual: { alt: 'The FluidVoice history lists the cancelled dictation first.', app: 'History', items: [['Three ideas for the launch: start with a story…', 'Just now'], ['Can you send me the slides before lunch?', 'Earlier today']], note: 'The cancelled one is saved here.' }, why: 'Both keep the words. EnviousWispr also offers an Undo button.' },
    { id: 'privacy', win: 'even', row: 'On your Mac, except one Apple option', head: 'On your Mac, with one exception', text: 'Its speech models run on your Mac, even offline. The one exception, Apple ASR Legacy, may process audio on Apple’s servers, and the app says so. Cloud cleanup gets your text only if you add a provider.', visual: { alt: 'A spoken sentence becomes text on the Mac with FluidVoice, with the Wi-Fi off.', app: 'FluidVoice' }, why: 'Pick a local speech model in either app and your audio stays on your Mac.' },
    { id: 'meetings', win: 'even', row: 'Yes, with FluidMeet', head: 'FluidMeet records and sums up', text: 'No bot joins. It labels up to eight speakers, and you can correct the transcript and play it back. Summaries run on your Mac or with your AI provider. It needs Apple silicon and macOS 15.', visual: { alt: 'Meeting notes in FluidVoice. A summary gives the decision and one task.', badge: 'On this Mac', ask: 'Summarize the meeting.', reply: 'Ship Friday if the test passes. Marcus updates the pricing page.', foot: 'FluidMeet, part of FluidVoice' }, why: 'Both record without a bot and can stay on your Mac.' },
    { id: 'dictionary', win: 'even', row: 'Learns, and can train by voice', head: 'Correct it, or say it', text: 'Fix a word and FluidVoice can offer to save it. With Train by Voice, you say a word three times, see what it heard, then add it to your dictionary.', visual: { alt: 'You change Sasha to Saoirse. After you accept, a notice says it was added to the dictionary.', toast: 'Added to Dictionary' }, why: 'Both learn from your corrections.' },
    { id: 'editing', win: 'theirs', row: 'Yes, with Edit Mode (Beta)', head: 'Edit Mode', text: 'Select text, use the Edit Mode shortcut and say what to change. It can also write new text. It runs on a local model on Apple silicon, or on your own AI provider. It is in Beta.', visual: { alt: 'A long sentence is selected. You say make this shorter, and a short sentence replaces it.', before: 'I just wanted to let you know that the meeting we had planned for Monday has now been moved, and it will take place on Tuesday at 10.', after: 'Monday’s meeting is now on Tuesday at 10.', command: '“Make this shorter”' }, why: 'EnviousWispr does not have this yet.' },
    { id: 'models', win: 'theirs', row: 'More than a dozen choices', head: 'A long menu of speech models', text: 'FluidVoice has its own Fluid Speech models, plus Parakeet, Cohere, Nemotron, Qwen3, Whisper and Apple Speech. Dashboard can recommend one for your Mac.', visual: { alt: 'A shelf of speech model families in FluidVoice.', count: '12+', unit: 'speech choices on Apple silicon', models: ['Fluid Speech Pro', 'Fluid Speech Mini', 'Fluid Speech Pico', 'Parakeet', 'Cohere v2', 'Nemotron 3.5', 'Qwen3 ASR', 'Whisper', 'Apple Speech'], note: 'Intel Macs can use Whisper.' }, why: 'FluidVoice gives you far more speech models to try.' },
    { id: 'files', win: 'ours', row: 'Yes, saved as text or JSON', head: 'Drop in audio or video', text: 'File Transcription takes WAV, MP3, M4A, OGG, OPUS, MP4, MOV and more. It can label speakers on Apple silicon. You can save the result as text or JSON.', visual: { alt: 'A transcript with speaker labels, saved as a text or JSON file.', formats: ['TXT', 'JSON'], note: 'No subtitle files.' }, why: 'Only EnviousWispr saves subtitle files.' },
    { id: 'price', win: 'even', row: 'Free for personal use', why: 'Both cost nothing for your own dictation.' },
  ],
  cost: {
    big: '$0', per: 'Free for personal use, with no account',
    facts: [['Subscription', 'None'], ['Company rollout', 'Enterprise licensing is offered']],
  },
  test: {
    keys: ['ripple', 'splash'],
    heading: ['How did the cleanup', 'models do?'],
    copy: `We ran both apps’ own cleanup models on 1,462 short English dictations. EG-1 got ${pct(eg1.good_pct)} right and EG-1 Mini ${pct(mini.good_pct)}. Fluid 1.1 Ripple got ${pct(ripple.good_pct)}. EG-1 Micro got ${pct(micro.good_pct)}, below Ripple, and Fluid 1.1 Splash ${pct(splash.good_pct)}. Ripple made ${ripple.serious_mistakes} serious mistakes to EG-1 Micro’s ${micro.serious_mistakes}.`,
    method: `We used FluidVoice 1.6.15 (build 36), with its own instructions and default settings, through the app’s local text API with no app context. FluidVoice calls Ripple and Splash research previews. Its email mode was not tested. The EG-1 models are the ones in the current EnviousWispr release. Our rules also mark down bullets in 87 dictations where a sentence and bullets are both reasonable. Without those, the scores are EG-1 ${inline('EG-1')}, EG-1 Mini ${inline('EG-1 Mini')}, Ripple ${inline('Fluid 1.1 Ripple')}, Splash ${inline('Fluid 1.1 Splash')} and EG-1 Micro ${inline('EG-1 Micro')}, so Ripple is then ahead of EG-1 Micro. The overall gaps between EG-1 Micro and either Fluid model, and the gaps in serious mistakes between Ripple and the two larger EG-1 models, are too small to call. In a separate timing of the cleanup step on 122 short texts, on an M1 Mac with 8 GB, the typical time was ${seconds('Fluid 1.1 Ripple')} seconds for Ripple, ${seconds('EG-1 Micro')} for EG-1 Micro, ${seconds('Fluid 1.1 Splash')} for Splash and ${seconds('EG-1 Mini')} for EG-1 Mini. FluidVoice was timed through its app, and the EG-1 models at their local helper. EG-1 was not timed. The FluidVoice scores in other languages are from Splash. [Download the FluidVoice comparison data](/benchmarks/fluidvoice-2026-12-21.json).`,
  },
  more: [
    ['Account', 'Not needed', 'Not needed'],
    ['Source code', 'Open source, GPLv3', 'Mac app open source, GPLv3'],
    ['macOS needed', '14 Sonoma or later', '15 Sequoia or later'],
    ['Intel Macs', 'Not supported', 'Yes, with Whisper'],
    ['Other devices', 'Android. Windows is on its way', 'Windows, iPhone, Android and Linux betas'],
    ['Voice commands on your Mac', 'Does not run tasks', 'Command Mode'],
    ['Saving dictation audio', 'Saved on your Mac; you can turn it off', 'Off unless you turn it on'],
  ],
  moving: {
    heading: ['Bring your words', 'with you.'],
    steps: [
      ['Download EnviousWispr', 'It is free. There is no sign-up.'],
      ['Open Dictionary, then Your Words', 'Click Import and pick FluidVoice.'],
      ['Check the list and save', 'You see each word before it joins your dictionary.'],
    ],
    link: ['/help/importing-and-exporting-custom-words/', 'Read the import guide'],
  },
  faqs: [
    { q: 'Is EnviousWispr free, like FluidVoice?', a: 'Yes. EnviousWispr is free, with no subscription and no account. FluidVoice is free for personal use. Its Mac app can be used at work under GPLv3, and enterprise licensing is offered for company rollouts. Both Mac apps are open source.' },
    { q: 'How is EnviousWispr different from FluidVoice?', a: 'EnviousWispr runs on macOS 14, saves subtitle files and offers Undo after a cancelled dictation. FluidVoice needs macOS 15. It offers more speech models, editing by voice and Command Mode.' },
    { q: 'Does FluidVoice have AI polish like EnviousWispr’s EG-1?', a: 'Yes. Fluid 1.1 Ripple and Splash clean up dictation on Apple silicon Macs; FluidVoice calls them research previews. You can also use your own AI provider. EG-1 is our own model, free, on your Mac.' },
    { q: 'Can I use EnviousWispr completely offline?', a: 'Yes. After you download the models, transcription works with no internet. Polish works offline too with a local choice such as EG-1, or Apple Intelligence on macOS 26. Cloud providers are optional.' },
    { q: 'Is EnviousWispr open source like FluidVoice?', a: 'Yes. Both Mac apps use the GNU General Public License v3. The cleanup models are separate from the app code. EG-1 uses the [EG-1 Community Model License](https://github.com/saurabhav88/EnviousWispr/blob/main/EG-1-MODEL-LICENSE.txt).' },
    { q: 'Can I import my FluidVoice custom words into EnviousWispr?', a: 'Yes. EnviousWispr can [import your words](/help/importing-and-exporting-custom-words/) from FluidVoice on the same Mac. It does not change FluidVoice’s files, and you review every word before it is added.' },
    { q: 'What macOS version do I need for each app?', a: 'EnviousWispr needs macOS 14 Sonoma or later on Apple Silicon. FluidVoice needs macOS 15 Sequoia or later. FluidVoice also runs on Intel Macs with Whisper; its Fluid Speech and local cleanup need Apple silicon.' },
    { q: 'Which speech engines does each app use?', a: 'EnviousWispr has four local models: Parakeet Ultra, Cohere Large, Cohere Small and Whisper. FluidVoice has Fluid Speech, Parakeet, Cohere, Nemotron, Qwen3, Whisper and Apple Speech choices.' },
    { q: 'Does FluidVoice run on Windows or iOS?', a: 'FluidVoice offers a free Windows beta and an iPhone beta through TestFlight. EnviousWispr runs on Apple Silicon Macs and Android phones. A Windows app is on its way.' },
    { q: 'Can I switch from FluidVoice to EnviousWispr easily?', a: 'Yes. Download EnviousWispr, set your keybind and import your FluidVoice custom words. Both apps type into other Mac apps, so you can also keep both while you decide.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['Source code', 'https://github.com/altic-dev/FluidVoice'], ['Version 1.6.15', 'https://github.com/altic-dev/FluidVoice/releases/tag/v1.6.15'], ['Website', 'https://fluidvoice.com'], ['Privacy', 'https://fluidvoice.com/privacy'], ['Meetings', 'https://fluidvoice.com/meet'], ['Enterprise', 'https://fluidvoice.com/enterprise'], ['Windows', 'https://fluidvoice.com/windows'], ['iPhone', 'https://fluidvoice.com/ios'], ['Android', 'https://fluidvoice.com/android'], ['Linux', 'https://fluidvoice.com/linux'], ['Apple speech note', 'https://github.com/altic-dev/FluidVoice/blob/v1.6.15/Sources/Fluid/UI/Models/ModelsScreen.swift']] },
  related: [['Wispr Flow', 'wisprflow'], ['Handy', 'handy'], ['Superwhisper', 'superwhisper'], ['VoiceInk', 'voiceink']],
};
