// Dated primary-source facts for the compare hub. Sources are rendered beside
// the table so qualifications and provenance travel with the comparison.
export const updated = '2027-01-01';
export const checked = new Intl.DateTimeFormat('en-GB', {
  day: 'numeric', month: 'long', year: 'numeric', timeZone: 'UTC',
}).format(new Date(updated + 'T00:00:00Z'));

export const products = [
  { id: 'ew', name: 'EnviousWispr', note: 'Free, private dictation', mark: '/favicon.svg', own: true, url: '/features/', sources: [['Features', '/features/'], ['Privacy', '/why-offline/'], ['Languages', '/help/multi-language-dictation/'], ['Downloads', '/downloads/']] },
  { id: 'flow', name: 'Wispr Flow', note: 'Cloud dictation', mark: '/home/marks/wisprflow.png', url: '/compare/wisprflow/', sources: [['Plans', 'https://wisprflow.ai/pricing'], ['How it works', 'https://docs.wisprflow.ai/articles/2772472373-what-is-flow']] },
  { id: 'super', name: 'Superwhisper', note: 'Model and mode choice', mark: '/home/marks/superwhisper.png', url: '/compare/superwhisper/', sources: [['Plans & features', 'https://superwhisper.com/'], ['Offline use', 'https://superwhisper.com/offline-transcription']] },
  { id: 'fluid', name: 'FluidVoice', note: 'Free, configurable dictation', mark: '/home/marks/fluidvoice.png', url: '/compare/fluidvoice/', sources: [['Features & requirements', 'https://github.com/altic-dev/FluidVoice'], ['App license', 'https://github.com/altic-dev/FluidVoice/blob/main/LICENSE']] },
  { id: 'spokenly', name: 'Spokenly', note: 'Local and cloud flexibility', mark: '/home/marks/spokenly.avif', url: '/compare/spokenly/', sources: [['Plans', 'https://spokenly.app/pricing'], ['Offline use', 'https://spokenly.app/docs/local-only-mode'], ['Modes', 'https://spokenly.app/docs/modes'], ['Mac support', 'https://spokenly.app/dictation-for-mac'], ['Source code', 'https://spokenly.app/open-source']] },
];

const cell = (title, note = '') => ({ title, note });
export const groups = [
  { title: 'Cost & setup', rows: [
    { label: 'Price', cells: {
      ew: cell('Free', 'Dictation, file transcription and local AI polish.'),
      flow: cell('Free + Pro', 'On Mac and Windows, Free slows down after 2,000 words a week and stops at 5,000. Pro $15/month, or $12/month billed annually.'),
      super: cell('Free + Pro', 'Unlimited Whisper models free. Pro $8.49/month; annual and lifetime options.'),
      fluid: cell('Free', 'Local dictation and Fluid Intelligence. Cloud provider fees may apply.'),
      spokenly: cell('Free + paid', 'Local models free. Local+ $39 one-time. Pro $15/month, or $12/month billed annually.'),
    } },
    { label: 'Getting started', cells: {
      ew: cell('No account', 'Install the app and download your models.'),
      flow: cell('Sign in', 'An account and internet connection.'),
      super: cell('Choose a model', 'No account needed for offline transcription.'),
      fluid: cell('Choose your setup', 'Grant permissions, set a shortcut and choose your models.'),
      spokenly: cell('No account for local use', 'Install local models. Pro activation depends on purchase source.'),
    } },
  ] },
  { title: 'Privacy & processing', rows: [
    { label: 'Where audio goes', cells: {
      ew: cell('Stays on your device', 'Transcription always runs on-device.'),
      flow: cell('Cloud', 'Audio is sent for cloud transcription.'),
      super: cell('Local or cloud', 'Depends on the voice model you choose.'),
      fluid: cell('On your Mac, with one exception', 'Apple ASR Legacy, an option, may use Apple’s servers. Cloud AI is optional.'),
      spokenly: cell('Local or cloud', 'Local models keep audio on-device. Cloud models send it to a provider.'),
    } },
    { label: 'Works offline', cells: {
      ew: cell('Yes', 'After setup, with local transcription and polish models.'),
      flow: cell('Internet required', 'Cloud-connected dictation.'),
      super: cell('With local models', 'Download the models first.'),
      fluid: cell('With local models', 'Whisper works offline on Intel after download. Built-in Apple Speech may need language files. Fluid Intelligence is optional on Apple Silicon.'),
      spokenly: cell('With local models', 'Local Only Mode blocks its internet connections, except model downloads.'),
    } },
    { label: 'AI text cleanup', cells: {
      ew: cell('Local AI included', 'Cloud polish also available with your own provider.¹'),
      flow: cell('Automatic, in cloud', 'Cleanup is part of the dictation workflow.'),
      super: cell('Local or cloud AI', 'Pro includes local and cloud language models.'),
      fluid: cell('Local or cloud AI', 'Optional Fluid Intelligence download on Apple Silicon, or a cloud provider you choose.'),
      spokenly: cell('Local or cloud AI', 'Its own on-device cleanup model or Apple Intelligence on supported Macs; cloud via your key or Pro.'),
    } },
  ] },
  { title: 'Everyday use', rows: [
    { label: 'Workflow', cells: {
      ew: cell('Dictation, files & meetings', 'Dictation across Mac, Windows and Android; file transcription and EnviousMeet (Beta) on Mac and Windows.'),
      flow: cell('Dictation and meetings', 'Mac, Windows, Linux, iOS and Android. Notetaker records meetings, but not on Android.'),
      super: cell('Dictation & meetings', 'Mac, Windows, Linux, iOS and Android. Voice models, custom prompts and modes.'),
      fluid: cell('Dictation, meetings & voice actions', 'Configurable speech models, FluidMeet, Edit Mode (Beta) and Command Mode.'),
      spokenly: cell('Dictation across devices', 'Mac, Windows, Linux, iOS and Android. Per-mode prompts and models. Meetings on Mac.'),
    } },
    { label: 'Languages', cells: {
      ew: cell('99+ with Whisper', 'Parakeet Ultra (25) and Cohere Small (14) across all three; Cohere Large (14) and Whisper (99+) on Mac and Windows.'),
      flow: cell('100+', 'Language support varies by feature.'),
      super: cell('100+', 'Model-dependent language support.'),
      fluid: cell('99 with Whisper', 'Model-dependent; Parakeet v3 covers 25 languages.'),
      spokenly: cell('100+', 'Model-dependent language support.'),
    } },
    { label: 'Supported devices', cells: {
      ew: cell('Mac, Windows & Android', 'macOS 14+ (Apple Silicon), Windows 11 (64-bit Intel/AMD), Android 13+ (64-bit ARM, 6 GB+ RAM).'),
      flow: cell('Mac, Windows, Linux, iOS, Android', 'Speech processing runs in the cloud.'),
      super: cell('Mac, Windows, Linux, iOS, Android', 'Apple Silicon recommended for offline models.'),
      fluid: cell('Mac (Apple Silicon & Intel)', 'macOS 15+. Intel via Whisper; Windows, mobile and Linux betas.'),
      spokenly: cell('Mac, Windows, Linux, iOS, Android', 'macOS 13.3+. Local model support varies on Intel.'),
    } },
    { label: 'App source code', cells: {
      ew: cell('Open source', 'GPLv3. AI models have their own licenses.'),
      flow: cell('Proprietary'),
      super: cell('Proprietary'),
      fluid: cell('Open-source app', 'GPLv3. Fluid Intelligence is a separate, private runtime.'),
      spokenly: cell('Proprietary'),
    } },
  ] },
];

// Keep the complete directory independent from the shorter at-a-glance set.
// Optional 3rd entry lists the OS filters each comparison applies to (`mac`, `windows`, `android`).
export const directory = [
  ['Apple Dictation', 'apple-dictation', ['mac']],
  ['Dragon', 'dragon', ['mac', 'windows']],
  ['FluidVoice', 'fluidvoice', ['mac']],
  ['FUTO Voice Input', 'futo-voice-input', ['android']],
  ['Gboard Voice Typing', 'gboard-voice-typing', ['android']],
  ['Google Docs Voice Typing', 'google-docs-voice-typing', ['mac', 'windows']],
  ['Handy', 'handy', ['mac', 'windows']],
  ['Hex', 'hex', ['mac', 'windows', 'android']],
  ['Juno', 'juno', ['mac']],
  ['MacWhisper', 'macwhisper', ['mac']],
  ['Notta', 'notta', ['mac', 'windows', 'android']],
  ['OpenWhispr', 'openwhispr', ['mac', 'windows', 'android']],
  ['OpenWispr', 'openwispr', ['android']],
  ['Otter.ai', 'otter-ai', ['mac', 'windows', 'android']],
  ['Spokenly', 'spokenly', ['mac', 'windows', 'android']],
  ['Superwhisper', 'superwhisper', ['mac', 'windows', 'android']],
  ['TypeWhisper', 'typewhisper', ['mac', 'windows', 'android']],
  ['VoiceInk', 'voiceink', ['mac']],
  ['Vox', 'vox', ['mac', 'windows']],
  ['whisper.cpp', 'whisper-cpp', ['mac', 'windows', 'android']],
  ['Willow Voice', 'willow-voice', ['mac', 'windows', 'android']],
  ['Windows Voice Typing', 'windows-voice-typing', ['windows']],
  ['Wispr Flow', 'wisprflow', ['mac', 'windows', 'android']],
];
