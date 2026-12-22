// Content for /compare/voiceink/. The page template owns layout; this file owns facts.
// Rival facts checked 2026-12-21:
// tryvoiceink.com/pricing and /faq (Solo $25, Personal $39, Extended $49, Startup $159 for 10 Macs, 7-day trial, 14-day
// money-back, lifetime updates, macOS 15 or later, Intel Macs with cloud transcription, GPLv3 and free to build),
// tryvoiceink.com/ios and App Store 6751431158 (separate iPhone and iPad app, free during beta, one-time purchase after),
// tryvoiceink.com/docs: privacy-and-data, voiceink-refine, local-models, cloud-providers, custom-models, modes,
// mode-triggers (no website switching in Firefox), context-awareness (needs AI Enhancement, not with Refine),
// auto-learn-dictionary ("Learn this correction?"), transcribe-audio-files, shortcuts (Escape twice cancels), ios-macos-license-confusion.
// github.com/Beingpax/VoiceInk at tag v2.30 (baf4556): TranscriptionModelRegistry.swift (21 local speech models),
// SupportedMedia.swift (file types), App/VoiceInk.swift (iCloud dictionary sync, not in local builds), BUILDING.md (local
// builds have no automatic updates). Whole Swift source searched: no speaker labels, SRT or WebVTT export, or meeting recorder.
// huggingface.co/beingpax/VoiceInk-Refine-Mini and VoiceInk-Refine-V1 (V1 license: use with VoiceInk only).
import { model, pct } from '../cleanup-test.js';

const skill = (key, type) => pct(model(key).by_type[type].good_pct);

export default {
  rival: { name: 'VoiceInk', mark: '/home/marks/voiceink.png' },
  lead: 'Both apps turn your voice into text, and both are open source. Here they are side by side, in seven rounds. We make EnviousWispr, so we also show you where VoiceInk wins.',
  answer:
    'Choose EnviousWispr if you want a free app with AI polish, subtitle files and meeting notes (in Beta) on your Mac. Choose VoiceInk if you want many more speech models, Modes with your own prompts, or an app for iPhone and iPad.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'polish', win: 'even', row: 'Modes, on your Mac or in the cloud', head: 'A Mode for each kind of writing', text: 'Turn on AI Enhancement in a Mode. Use Ollama or a cloud AI with your own prompt, or VoiceInk Refine, which does one fixed cleanup on your Mac.', visual: { alt: 'A spoken message is cleaned up by a VoiceInk Mode. Several AI choices are listed below.', where: 'AI Enhancement in a Mode', did: ['Filler', 'Correction'], picksTitle: 'Pick the AI for each Mode', picks: ['VoiceInk Refine', 'Ollama', 'OpenAI', 'Anthropic', 'Gemini', 'Groq'] }, why: 'Both offer AI on your Mac or in the cloud. VoiceInk adds your own prompts. EnviousWispr adds our own free EG-1 model.' },
    { id: 'price', win: 'ours', row: 'From $25 once, or build it yourself free', why: 'EnviousWispr is free, AI polish included.' },
    { id: 'privacy', win: 'even', row: 'Your choice: local or cloud', head: 'You pick local or cloud', text: 'Local speech models keep your audio on your Mac. Cloud speech models send it to the provider you choose. Cloud AI cleanup gets your text, vocabulary and any context your prompt uses.', visual: { alt: 'A spoken sentence becomes text on the Mac or in the cloud, depending on the model you pick.', app: 'VoiceInk', cloud: 'Cloud model' }, why: 'Both can keep your voice on your Mac. EnviousWispr always does. VoiceInk lets you choose.' },
    { id: 'models', win: 'theirs', row: 'A large catalog, local and cloud', head: 'A much bigger catalog', text: 'Parakeet, Nemotron, Cohere, SenseVoice, Whisper and more run on your Mac. Groq, Deepgram, ElevenLabs and other cloud services work with your own key. You can add custom models too.', visual: { alt: 'VoiceInk lists 21 local speech models in its source code, and cloud models as well.', count: '21', unit: 'local speech models', models: ['Parakeet Ultra', 'Nemotron', 'Cohere Transcribe 2', 'SenseVoice', 'GigaAM', 'Granite Speech', 'Whisper', 'Apple Speech'], note: 'Apple Speech needs macOS 26.' }, why: 'VoiceInk has far more speech models to pick from.' },
    { id: 'apps', win: 'even', row: 'Modes by app and website, can read your screen', head: 'Modes follow your app and website', text: 'A Mode can switch by app or website, though not by website in Firefox. With AI Enhancement, it can also read your screen to spell names correctly. VoiceInk Refine does not use screen context.', visual: { alt: 'The name Siobhán is on the screen, so the reply spells it correctly.', name: 'Siobhán', mail: 'Here are the slides for Friday.', say: 'thanks shivawn', hello: 'Thanks,' }, why: 'VoiceInk adapts to the app and can read your screen. EnviousWispr goes back to where you started.' },
    { id: 'dictionary', win: 'even', row: 'Offers to learn your fixes', head: 'It asks to learn your fix', text: 'Correct a dictated word and, by default, Auto Learn asks to save it as a replacement. You can also add words by hand. The official app syncs your dictionary between Macs with iCloud.', visual: { alt: 'You change Sasha to Saoirse. After you accept, VoiceInk saves the fix as a replacement.', toast: 'Saved as a replacement' }, why: 'Both learn from your fixes. By default, VoiceInk asks first.' },
    { id: 'files', win: 'ours', row: 'Yes, as plain text', head: 'A queue for audio and video', text: 'Drop in several files and run them through a Mode. It takes many formats, including OGG and OPUS. You get text, without speaker names or subtitle files.', visual: { alt: 'A video is transcribed as plain text. Several audio and video file types are listed.', formats: ['MP3', 'M4A', 'WAV', 'MP4', 'MOV', 'FLAC', 'OGG', 'OPUS'], formatsTitle: 'Some of the files it takes', speakers: 'none', note: 'Text only. No subtitle files.' }, why: 'VoiceInk takes more file types. EnviousWispr adds speaker labels and saves subtitle files.' },
  ],
  cost: {
    big: '$25', per: 'once, for one Mac',
    facts: [['More Macs', '$39 for two, $49 for three, $159 for ten'], ['Or build it yourself', 'Free, from the GPLv3 source code']],
  },
  test: {
    keys: ['voiceink-mini'],
    heading: ['EG-1 Mini and Refine Mini,', 'same dictations.'],
    copy: `We tested VoiceInk Refine Mini, the small model VoiceInk recommends for cleanup on your Mac. It did well on casual wording that should stay as spoken: ${skill('voiceink-mini', 'voice_at_risk')}, while EG-1 Mini got ${skill('eg1-mini', 'voice_at_risk')}. On spoken lists, EG-1 Mini got ${skill('eg1-mini', 'spoken_list')} right by our rules, against ${skill('voiceink-mini', 'spoken_list')}, though our rules are not the only good style. EG-1 Mini also did better when the speaker changed their mind: ${skill('eg1-mini', 'self_correction')}, against ${skill('voiceink-mini', 'self_correction')}. Refine Mini also often removed the name at the start of a message, such as “Joseph, can you…”. By an automatic count, that happened in 67 of 229 English texts that open with a name. EG-1 Mini did it in 1.`,
    method: 'We ran the published Refine Mini file with VoiceInk’s published instructions, on its own and not inside the app. VoiceInk also has a larger model, Refine V1. Its license allows use only with the VoiceInk app, so we did not test it.',
  },
  more: [
    ['Trying it', 'Free from the start', '7-day trial, then a paid license'],
    ['Editing selected text by voice', 'Not yet', 'Yes, with a Rewrite Mode using Ollama, a cloud AI or a command line tool'],
    ['Meeting recorder', 'EnviousMeet (Beta), Mac only', 'None'],
    ['Phone and tablet', 'Android', 'iPhone and iPad, as a separate app'],
    ['macOS needed', '14 or later', '15 or later'],
    ['Intel Macs', 'Not supported', 'Supported, with cloud transcription advised'],
    ['Cancelling a dictation', 'Press Escape, then Undo if you want it back', 'Press Escape twice, by default. The recording stays in History'],
  ],
  faqs: [
    { q: 'Is EnviousWispr really free compared to VoiceInk?', a: 'Yes. EnviousWispr has no price, subscription or word limit. If you choose a cloud AI, you use your own plan or key. VoiceInk’s app is paid once: $25 for one Mac, $39 for two, or $49 for three.' },
    { q: 'Both are on-device. Why does the speech engine matter?', a: 'Both can be, and VoiceInk also offers cloud speech. The speech model decides which languages you can dictate, how large the download is and how long you wait. EnviousWispr offers four local models. VoiceInk gives you many more to try.' },
    { q: 'Does EnviousWispr support languages other than English?', a: 'Yes. Parakeet Ultra covers many European languages. The Cohere models include Japanese, Chinese and Korean. Whisper covers the widest range. All run on your Mac. VoiceInk’s language coverage also depends on the model you pick.' },
    { q: 'How does custom vocabulary compare between the two apps?', a: 'EnviousWispr can match your custom words when they are misheard, and can learn from a word you fix. VoiceInk has vocabulary, word replacements and Auto Learn, which by default asks before it saves a correction.' },
    { q: 'What is AI polish and does VoiceInk have it?', a: 'AI polish uses a model to remove filler, fix grammar and format your text. VoiceInk has it, under the name AI Enhancement. It can run on your Mac with VoiceInk Refine or Ollama, or use a cloud provider.' },
    { q: 'Which app is better for non-English languages?', a: 'It depends on your language. VoiceInk has more speech models to try, including Nemotron Multilingual, SenseVoice and GigaAM. EnviousWispr includes Whisper, which covers a wide range. Try both with your own voice.' },
    { q: 'Does VoiceInk have AI text enhancement?', a: 'Yes. Turn it on in a Mode, then pick VoiceInk Refine, Ollama, a command line tool or a cloud provider. Refine does a fixed cleanup. With Ollama or a cloud provider, you can write your own prompt.' },
    { q: 'Can I switch from VoiceInk easily?', a: 'Yes. Download EnviousWispr, set your keybind and start dictating. There is no direct VoiceInk import, but you can [paste or import a list of words](/help/importing-and-exporting-custom-words/) under Dictionary, then Your Words.' },
    { q: 'What Mac do I need?', a: 'EnviousWispr needs Apple Silicon, M1 or later, and macOS 14 Sonoma or later. VoiceInk needs macOS 15 or later. It also runs on Intel Macs, where its maker recommends cloud transcription.' },
    { q: 'Is there a free alternative to VoiceInk?', a: 'Yes. EnviousWispr is a free dictation app for Apple Silicon Macs. It transcribes on your Mac and includes AI polish, with no account or payment.' },
    { q: 'Is EnviousWispr open source?', a: 'Yes. It uses the GNU General Public License v3, the same license VoiceInk uses. You can read, build and change the code on [GitHub](https://github.com/saurabhav88/EnviousWispr).' },
    { q: 'How much does VoiceInk cost?', a: 'On 21 December 2026, VoiceInk listed $25 for one Mac, $39 for two, $49 for three and $159 for ten. You pay once, with lifetime updates, a 7-day free trial and a 14-day money-back guarantee.' },
    { q: 'Is VoiceInk free?', a: 'The ready-made app has a 7-day free trial, then needs a paid license. The source code is free under GPLv3, so you can build it yourself. A local build has no automatic updates or iCloud dictionary sync.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['Pricing', 'https://tryvoiceink.com/pricing'], ['FAQ', 'https://tryvoiceink.com/faq'], ['Privacy and data', 'https://tryvoiceink.com/docs/privacy-and-data'], ['VoiceInk Refine', 'https://tryvoiceink.com/docs/voiceink-refine'], ['Local models', 'https://tryvoiceink.com/docs/local-models'], ['Cloud providers', 'https://tryvoiceink.com/docs/cloud-providers'], ['Mode triggers', 'https://tryvoiceink.com/docs/mode-triggers'], ['Screen context', 'https://tryvoiceink.com/docs/context-awareness'], ['Auto Learn', 'https://tryvoiceink.com/docs/auto-learn-dictionary'], ['File transcription', 'https://tryvoiceink.com/docs/transcribe-audio-files'], ['Shortcuts', 'https://tryvoiceink.com/docs/shortcuts'], ['iPhone and iPad', 'https://tryvoiceink.com/ios'], ['Source code, v2.30', 'https://github.com/Beingpax/VoiceInk/tree/v2.30']] },
  related: [['Superwhisper', 'superwhisper'], ['Wispr Flow', 'wisprflow'], ['FluidVoice', 'fluidvoice'], ['MacWhisper', 'macwhisper']],
};
