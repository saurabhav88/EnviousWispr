// The /windows/ feature explorer (components/windows/FeatureSpotlight.astro).
// `alt` describes the drawing to a screen reader. The drawings are matched by id.
// `enabled: false` removes a feature with every trace of it.
const features = [
  {
    id: 'polish',
    name: 'AI polish',
    heading: 'Leave out the ums.',
    text: 'Our EG-1 AI models polish your words right on your PC.',
    alt: 'You say: Hi Maya, um can we go through the homepage Thursday at three PM? Thanks. The um is crossed out, and the words become a finished email with 3 PM written as a number.',
    enabled: true,
  },
  {
    id: 'dictionary',
    name: 'Dictionary',
    heading: 'It learns your spelling.',
    text: 'Correct a word and EnviousWispr can learn it for next time. You can also add word packs or import your own list.',
    alt: 'In a document, you correct Myra to Mayra. Mayra becomes a learned spelling, and your next dictation says: Mayra approved the draft.',
    enabled: true,
  },
  {
    id: 'screen',
    name: 'Screen awareness',
    heading: 'The spelling is right there.',
    text: 'With AI polish on, English dictation can match names and code to what’s on your screen.',
    alt: 'A code editor shows the name retryCount. You say: Increase the retry count after each attempt. The comment is written with retryCount, spelled as it is on the screen.',
    enabled: true,
  },
  {
    id: 'snippets',
    name: 'Snippets',
    heading: 'Say the short version.',
    text: 'Save text you use often. Say your keyword and a short phrase, and the full text appears.',
    alt: 'You say: backslash my signature. Your saved text appears at the end of a letter: Best, Maya Chen, Envious Labs.',
    enabled: true,
  },
  {
    id: 'preview',
    name: 'Live Preview',
    heading: 'See your words as you speak.',
    text: 'Follow your live draft with Parakeet or Whisper.',
    alt: 'The recording pill, four seconds in, shows the words so far: Let’s look at the new homepage together on Thursday.',
    enabled: true,
  },
  {
    id: 'history',
    name: 'History',
    heading: 'Find those words again.',
    text: 'Search past dictations, play them back or try another model. Missed the text box? Use Paste Last Dictation.',
    alt: 'An earlier dictation with its sound wave and its words: Let’s go through the homepage on Thursday. Paste Last Dictation puts the same sentence into a Notes window.',
    enabled: true,
  },
  {
    id: 'files',
    name: 'Files',
    heading: 'Turn recordings into text.',
    text: 'Transcribe audio and video on your PC. Save subtitles in SRT or WebVTT.',
    alt: 'A recording named Homepage review becomes a transcript: The layout looks good. Let’s update the download button. It can be saved as SRT or WebVTT.',
    enabled: true,
  },
  {
    id: 'meet',
    name: 'EnviousMeet',
    badge: 'Beta',
    heading: 'Meeting notes without a bot.',
    text: 'EnviousMeet can notice when a call starts, record it and write the transcript on your PC.',
    alt: 'A call with three people. Below it is the transcript: Can we finish the homepage this week? Yes, Thursday works. Optional summaries with OpenAI, Claude, Gemini or Ollama.',
    enabled: true,
  },
];

export const windowsFeatures = features.filter((feature) => feature.enabled);
