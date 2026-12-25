// Content for /compare/superwhisper/. The page template owns layout; this file owns facts.
// Rival facts checked 2026-12-21:
// superwhisper.com (plans and prices, Intel Macs), superwhisper.com/changelog (Mac 3.9.1; 3.9.0 names S2-Voice; 3.6.0 adds Cohere Transcribe 2 and 2 Nano),
// superwhisper.com/docs: billing/plans (Free vs Pro, 3,000 trial words, $8.49, $84.99, $249.99, Meetings is Pro),
// modes/modes and modes/built-in (tone, Polish, per-app modes, Super commands on selected text, context),
// models/voice and models/language (model lists; S1-mini is Pro, English, Message and Mail modes; own API keys),
// get-started/transcribe-files (Pro, active mode, MP3, MP4, MOV, mono WAV at 16 kHz), get-started/interface-vocabulary (CSV and app import),
// meetings/overview, meetings/offline and meetings/share, get-started/coding-agents, get-started/ios and android.
// superwhisper.com/vs/macwhisper (their own table: "Subtitle export: No"), /transcribe (speaker labels on files),
// /linux ("It learns your vocabulary"), /android (Android 13 or later), /privacy (cloud audio not stored or trained on).
// App Store listing 6471464415 (iPhone and iPad).
import { model, pct } from '../cleanup-test.js';

const skill = (key, type) => pct(model(key).by_type[type].good_pct);

export default {
  rival: { name: 'Superwhisper', mark: '/home/marks/superwhisper.png' },
  lead: 'Both apps turn your voice into clean text on your device. Compare pricing, EG-1 vs S1-mini cleanup scores, speech models, and platforms across eight rounds.',
  answer:
    'Choose EnviousWispr if you want dictation, AI polish, subtitle files and meeting notes free on your Mac, with no account. Choose Superwhisper if you want many more models, custom writing modes, or dictation on Windows, Linux and iPhone too.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'polish', win: 'even', row: 'Writing modes, with Pro', head: 'A mode for each kind of writing', text: 'With Pro, modes clean and reshape your words. Set a tone, switch modes by app, or write your own instructions. Use cloud models, or S1-mini on your computer for English messages and mail.', visual: { alt: 'A spoken message is cleaned up by a Superwhisper mode. Several AI models are listed below.', where: 'A writing mode, with Pro', did: ['Filler', 'Correction'], picksTitle: 'Pick the AI for each mode', picks: ['S2-Language', 'S1-mini', 'Claude', 'GPT', 'Gemini'] }, why: 'EnviousWispr’s AI polish is free. Superwhisper gives you more control over style, with Pro.' },
    { id: 'price', win: 'ours', row: 'Free plan, or Pro at $8.49 a month or $84.99 a year', why: 'EnviousWispr is free, AI polish included.' },
    { id: 'privacy', win: 'even', row: 'Your choice: on device or cloud', head: 'You pick device or cloud', text: 'Local voice models keep your audio on your device and work offline. Cloud models send it away to become text. Superwhisper says its own cloud models do not store your audio or train on it.', visual: { alt: 'A spoken sentence becomes text on the Mac or in the cloud, depending on the model you pick.', app: 'Superwhisper', cloud: 'Cloud model' }, why: 'Both can keep your voice on your Mac. EnviousWispr always does. Superwhisper lets you choose.' },
    { id: 'files', win: 'ours', row: 'Yes, with Pro', head: 'File transcription, with Pro', text: 'It takes audio and video files and runs them through your current mode. It can label speakers, but labeled transcripts skip the mode’s AI. Superwhisper’s own comparison table says it has no subtitle export.', visual: { alt: 'A video is transcribed with two speakers. MP3, MP4, MOV and Mono WAV are listed as good file types.', formats: ['MP3', 'MP4', 'MOV', 'Mono WAV'], formatsTitle: 'Files that work well', note: 'Needs Pro. No subtitle export.' }, why: 'EnviousWispr does this free, and saves subtitle files.' },
    { id: 'meetings', win: 'even', row: 'Yes, on Mac, with Pro', head: 'A Meetings tab with live speakers', text: 'No bot joins here either. Speakers are labeled live, and a summary follows. It can run offline. You can share summaries or connect Claude or ChatGPT. After the trial words, it needs Pro.', visual: { alt: 'You ask who will update the pricing page, and a connected AI answers Marcus.', ask: 'Who will update the pricing page?', reply: 'Marcus. He agreed to do it in this meeting.', badge: 'Mac, with Pro', foot: 'Questions go through an agent you connect.' }, why: 'EnviousMeet is free and in Beta. Superwhisper needs Pro, and adds sharing and agent links.' },
    { id: 'models', win: 'theirs', row: 'A large library, local and cloud', head: 'A much bigger shelf', text: 'Whisper, Cohere, Parakeet, Nova and its own S2 turn speech into text. Claude, GPT and Gemini can rewrite it. You can add your own API keys. On Mac, local Whisper is free; the rest needs Pro.', visual: { alt: 'Superwhisper offers more than 20 voice models, plus AI models for rewriting.', count: '20+', unit: 'voice models in its docs', models: ['S2-Voice', 'Cohere Transcribe 2', 'Parakeet', 'Whisper', 'Nova 3', 'Scribe', 'Claude', 'GPT', 'Gemini', 'S1-mini'], note: 'Local Whisper models are free.' }, why: 'Superwhisper has far more models to pick from.' },
    { id: 'dictionary', win: 'even', row: 'Word list, replacements and imports', head: 'Words and replacements', text: 'Add a name so the voice model can catch it. Set a replacement for a word it keeps missing. Import from a CSV file or other apps. Its Linux app also learns your vocabulary.', visual: { alt: 'You add the name Saoirse to the Superwhisper vocabulary list.', app: 'Vocabulary', list: ['Siobhán', 'Kubernetes', 'by the way → BTW'], note: 'Words and replacements share one list.' }, why: 'Both handle your own words and fix ones they keep missing. On Mac, EnviousWispr can also learn a word from your fix.' },
    { id: 'devices', win: 'theirs', row: 'Mac, Windows, Linux, iPhone, iPad, Android', head: 'Almost everywhere, with one license', text: 'One Pro license covers all your devices. Teams get central billing and model controls. Modes and vocabulary do not sync to your phone yet.', visual: { devices: [['Mac', 'lap'], ['Windows', 'lap'], ['Linux', 'lap'], ['iPhone', 'phone'], ['iPad', 'pad'], ['Android', 'phone']] }, why: 'Superwhisper runs on more devices and has plans for teams.' },
  ],
  cost: {
    big: '$84.99', per: 'a year for Pro, or $8.49 month to month',
    facts: [['Free plan on Mac', 'Unlimited local Whisper dictation, no AI cleanup'], ['Pay once instead', '$249.99 for a lifetime license']],
  },
  test: {
    keys: ['s1-lists', 's1-prose'],
    heading: ['EG-1 and S1-mini,', 'same dictations.'],
    copy: `S1-mini is Superwhisper’s small public cleanup model. EnviousWispr offers it too, free, which is our compliment to them. With either list setting, S1-mini got ${skill('s1-lists', 'numbers_dates')} of number and date texts right; EG-1 got ${skill('eg1', 'numbers_dates')}. With lists on, S1-mini also beat EG-1 on texts with several linked sentences: ${skill('s1-lists', 'connected_prose')} and ${skill('eg1', 'connected_prose')}. EG-1 did better when the speaker changed their mind: ${skill('eg1', 'self_correction')}, against ${skill('s1-lists', 'self_correction')} with lists on and ${skill('s1-prose', 'self_correction')} with lists off.`,
    method: 'We ran the public S1-mini file, which EnviousWispr also uses, with its published instructions and the semi-formal style. We ran it twice: once set to make lists, and once set to write plain sentences. Superwhisper 3.0.2, which we inspected in October 2026, installs a newer build that we did not test. We did not test its cloud writing modes.',
  },
  more: [
    ['Trying it', 'Everything is free from the start', 'Pro features are free for 3,000 words'],
    ['Editing by voice', 'Not yet', 'Super mode can reformat selected text, with Pro'],
    ['Screen context for AI', 'The app name, with some AI choices', 'App, selection and clipboard, in Super and Custom modes (Pro)'],
    ['Translation', 'With a cloud model you choose', 'Into English, or other languages with a Custom mode (Pro)'],
    ['Coding agents', 'No dedicated plugin', 'Connects to Claude Code, Codex, Cursor and more'],
    ['Intel Macs', 'Not supported', 'Supported, works best with cloud models'],
  ],
  moving: {
    heading: ['Bring your words', 'with you.'],
    steps: [
      ['Download EnviousWispr', 'It is free. There is no sign-up.'],
      ['Open Dictionary, then Your Words', 'Click Import and pick Superwhisper.'],
      ['Check the list and save', 'You see each word before it joins your dictionary.'],
    ],
    link: ['/help/importing-and-exporting-custom-words/', 'Read the import guide'],
  },
  faqs: [
    { q: 'Is there a free alternative to Superwhisper?', a: 'Yes. EnviousWispr is a free, open source dictation app for Apple Silicon Macs. It includes AI polish, file transcripts and meeting notes, with no account or subscription. Superwhisper also has a free plan, with local Whisper dictation and no AI cleanup.' },
    { q: 'How is EnviousWispr different from Superwhisper?', a: 'EnviousWispr is free, open source under GPLv3, and always transcribes on your Mac. Superwhisper offers many more models, writing modes and devices. Its AI cleanup, file transcription and meetings need Pro, after 3,000 trial words.' },
    { q: 'How does EnviousWispr compare to Superwhisper for accuracy?', a: 'There is no fair single number. Superwhisper publishes [word error rates for its speech models](https://superwhisper.com/benchmarks). [Our cleanup test](/benchmarks/) measures text cleanup only, with EG-1 and the public S1-mini. Try both apps with your own voice and words.' },
    { q: 'Can I use EnviousWispr completely offline?', a: 'Yes. After the model downloads, transcription works with no internet. AI polish can too, with EG-1, S1-mini by Superwhisper, Ollama with a local model, or Apple Intelligence on macOS 26 or later.' },
    { q: 'Does Superwhisper have offline AI polish?', a: 'Yes, with Pro. Its S1-mini model cleans up English on your computer in Message and Mail modes. With a local voice model, that works with no internet. Meetings have their own offline models.' },
    { q: 'Is EnviousWispr really free?', a: 'Yes. There is no subscription, no word limit and no account. The source code is on [GitHub](https://github.com/saurabhav88/EnviousWispr) under GPLv3. If you choose a cloud AI provider, you pay that provider directly.' },
    { q: 'What is Parakeet Ultra?', a: 'It is one of EnviousWispr’s four speech models, built on NVIDIA Parakeet. It covers many European languages and runs on your Mac. The app labels it Fastest. [Compare the speech models](/help/choosing-a-speech-engine-parakeet-vs-whisperkit/).' },
    { q: 'Can I switch from Superwhisper easily?', a: 'Yes. Download EnviousWispr, then open Dictionary, Your Words, and [import your Superwhisper words](/help/importing-and-exporting-custom-words/). It reads them on your Mac. You check the list before it is saved.' },
    { q: 'What Mac do I need?', a: 'For EnviousWispr, you need a Mac with Apple Silicon, M1 or later, and macOS 14 Sonoma or later. Intel Macs are not supported.' },
    { q: 'Is EnviousWispr open source?', a: 'Yes. It uses the GNU General Public License v3. You can read, build and change the code on [GitHub](https://github.com/saurabhav88/EnviousWispr).' },
    { q: 'Superwhisper free vs Pro: what is the difference?', a: 'On Mac, Free has unlimited local Whisper dictation, custom words and two modes without AI. Pro adds cloud models, AI cleanup, file transcription, meetings and more. New users get 3,000 words of Pro features.' },
    { q: 'How much does Superwhisper Pro cost?', a: 'Superwhisper lists Pro at $8.49 a month, $84.99 a year, or $249.99 once for a lifetime license. It offers 40% off for students. We checked on 21 December 2026.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['Plans and prices', 'https://superwhisper.com/docs/billing/plans'], ['Modes', 'https://superwhisper.com/docs/modes/modes'], ['Voice models', 'https://superwhisper.com/docs/models/voice'], ['Language models', 'https://superwhisper.com/docs/models/language'], ['File transcription', 'https://superwhisper.com/docs/get-started/transcribe-files'], ['Subtitle export', 'https://superwhisper.com/vs/macwhisper'], ['Meetings', 'https://superwhisper.com/docs/meetings/overview'], ['Vocabulary', 'https://superwhisper.com/docs/get-started/interface-vocabulary'], ['Linux', 'https://superwhisper.com/linux'], ['Privacy', 'https://superwhisper.com/privacy'], ['Changelog', 'https://superwhisper.com/changelog']] },
  related: [['Wispr Flow', 'wisprflow'], ['MacWhisper', 'macwhisper'], ['VoiceInk', 'voiceink'], ['FluidVoice', 'fluidvoice']],
};
