// Content for /compare/whisper-cpp/. The page template owns layout; this file owns facts.
// whisper.cpp facts checked 2026-12-21 at release v1.9.6 (published 2026-11-23), github.com/ggml-org/whisper.cpp:
// - README.md: C/C++ program for OpenAI's Whisper, supported platforms (macOS Intel and Arm, iOS, Android,
//   Java, Linux, FreeBSD, WebAssembly, Windows, Raspberry Pi, Docker), offline on an iPhone, ffmpeg conversion,
//   whisper-stream ("a naive example"), tinydiarize speaker turns (experimental), C-style API.
// - examples/cli/README.md and cli.cpp: flac, mp3, ogg, wav; txt, vtt, srt, lrc, csv, json and karaoke script
//   output; --translate, --prompt, stereo --diarize. The help lists no AI cleanup step. (The main README still
//   says 16-bit WAV only; this page follows the CLI code at the tag.)
// - models/README.md: model sizes, .en and -q5_0 files, tdrz speaker model (small.en only).
// - src/whisper.cpp g_lang: 100 entries. Release v1.9.0 and examples/parakeet-cli: Parakeet support.
// - Punctuation: the example output in examples/parakeet-cli/README.md.
// - Search of src/, include/, examples/, bindings/ and scripts/ at the tag found no clipboard, system-wide
//   keyboard shortcut or typing-into-other-apps code. The one exception inside an editor is
//   examples/whisper.nvim: Ctrl-G records and the words are inserted into the Neovim text editor.
// Homebrew checked 2026-12-21: formulae.brew.sh/api/formula/whisper.cpp.json and homebrew-core
//   Formula/w/whisper.cpp.rb. The formula is now "whisper.cpp" (old name "whisper-cpp"); models are not
//   downloaded; it builds whisper-stream (SDL2) and leaves the server out.
// VoiceInk's README (github.com/Beingpax/VoiceInk) credits whisper.cpp. OpenAI Whisper: github.com/openai/whisper.
export default {
  rival: { name: 'whisper.cpp', mark: '/home/marks/whisper-cpp.png' },
  lead: 'whisper.cpp is an excellent free speech-to-text engine that developers build into apps or run by typing commands in the Terminal. EnviousWispr is a finished dictation app. We make EnviousWispr, and this page also shows where whisper.cpp wins.',
  answer:
    'Choose EnviousWispr if you want to press a key, talk and get clean text in your apps, with no Terminal. Choose whisper.cpp if you are building your own software, processing audio files with your own scripts (small programs), or need Linux, Windows or an Intel Mac.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'setup', win: 'ours', row: 'Terminal commands', head: 'It starts in the Terminal', text: 'With Homebrew, a Mac tool installer, one command installs it. You then download a speech model and type a command to transcribe a file.', visual: { alt: 'A Terminal installs whisper.cpp, downloads a model and a sample recording, and prints the words with their times.', terminal: ['brew install whisper.cpp', 'curl -LO https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.en.bin', 'curl -LO https://github.com/ggml-org/whisper.cpp/raw/master/samples/jfk.wav', 'whisper-cli -m ggml-base.en.bin -f jfk.wav', '[00:00:00.000 --> …]  And so my fellow Americans, …'] }, why: 'For a person who wants an app, EnviousWispr is the shorter road.' },
    { id: 'polish', win: 'ours', row: 'No AI polish', head: 'The words, as heard', text: 'whisper.cpp writes out what its speech model hears, with punctuation. It has no AI cleanup step. Developers can add one in their own software.', visual: { alt: 'The words come out in the Terminal as they were said, with punctuation.', title: 'Terminal', stays: 'Let’s do coffee at 2, actually 3.', added: true, where: 'Punctuation from the speech model', noPill: true }, why: 'EnviousWispr tidies the words for you.' },
    { id: 'files', win: 'even', row: 'Yes, many text formats', head: 'Many formats, by command', text: 'It reads FLAC, MP3, OGG and WAV, and saves text, subtitles, or CSV and JSON (data files other programs read). Speaker marks need a stereo recording, or an experimental English model.', visual: { alt: 'A recording becomes a transcript with times, with a choice of six output formats.', formats: ['TXT', 'SRT', 'VTT', 'LRC', 'CSV', 'JSON'], speakers: false, file: 'interview.wav', note: 'As usually installed, it needs a video’s sound saved as an audio file first.' }, why: 'whisper.cpp saves more formats. EnviousWispr takes video as it is and labels speakers.' },
    { id: 'devices', win: 'theirs', row: 'Mac, Windows, Linux, iOS, Android and more', head: 'It runs almost anywhere', text: 'Intel and Apple Silicon Macs, Windows, Linux, FreeBSD, iOS, Android, Raspberry Pi and web browsers. These are places developers can build with it.', visual: { devices: [['Mac', 'lap'], ['Windows', 'lap'], ['Linux', 'lap'], ['iOS', 'phone'], ['Android', 'phone'], ['Raspberry Pi', 'lap']] }, why: 'It runs on far more systems, Intel Macs included.' },
    { id: 'models', win: 'even', row: 'Whisper in many sizes, and Parakeet', head: 'Pick your size', text: 'It runs Whisper from tiny to large, including smaller compressed files. Since version 1.9.0 it also runs NVIDIA’s Parakeet, with a separate command.', visual: { alt: 'A shelf of Whisper model sizes, and Parakeet.', count: '2', unit: 'model families', models: ['tiny', 'base', 'small', 'medium', 'large-v3', 'large-v3-turbo', 'Parakeet'], note: 'Its Whisper code lists 100 languages.' }, why: 'whisper.cpp offers more sizes. EnviousWispr suggests one of four for you.' },
    { id: 'privacy', win: 'even', row: 'Stays on your computer', head: 'It runs on your computer', text: 'The speech model runs on your own machine. The project shows it working fully offline on an iPhone. You download a model first.', visual: { alt: 'A spoken sentence becomes text on the Mac, with the Wi-Fi off.', app: 'Terminal', noPill: true }, why: 'Both can turn your voice into text without the internet.' },
    { id: 'price', win: 'even', row: 'Free, MIT license', why: 'Both are free.' },
    { id: 'apps', win: 'ours', row: 'Terminal or a file', head: 'Text lands in the Terminal', text: 'Its tools print words or save files. whisper-stream can listen to your microphone live. It has no system-wide shortcut key and does not paste into your Mac apps.', visual: { alt: 'The words sit in the Terminal, and the reply box in another app stays empty.', app: 'Terminal', stays: 'Yes, Friday at 10 works for me.', note: 'You copy it over yourself.' }, why: 'EnviousWispr puts your words back where you started.' },
  ],
  cost: {
    big: '$0', per: 'Free and open source under the MIT license',
    facts: [['Speech models', 'A separate free download'], ['Reuse in your own software', 'Allowed by the MIT license']],
  },
  more: [
    ['What you get', 'A Mac app with a menu bar icon', 'A library (code other apps build on) and command-line tools (programs you run by typing)'],
    ['Live microphone', 'Hold or double-press a key', 'whisper-stream, a simple example tool'],
    ['Custom words', 'Yes, with matching for words that sound alike', 'A starting prompt can hint at terms'],
    ['Translation', 'A separate key, with a cloud model you choose', 'Speech into English, on your computer'],
    ['For developers', 'A finished app', 'A C-style interface (a way for code to call it), language bindings (links to other programming languages) and Docker (a packaged way to run it)'],
    ['Source code', 'Open source, GPLv3', 'Open source, MIT'],
  ],
  faqs: [
    { q: 'Is there a GUI for whisper.cpp on Mac?', a: 'A GUI is a window you can click. whisper.cpp ships command-line tools and sample apps, not a finished Mac dictation app. Other apps build on it, such as VoiceInk. EnviousWispr is a finished Mac app, and it does not use whisper.cpp.' },
    { q: 'Can I use whisper.cpp for live dictation on Mac?', a: 'Partly. Its whisper-stream tool writes what your microphone hears to the Terminal. The project calls it a naive example. It has no system-wide shortcut key or paste into your Mac apps, so you would build that, or use a dictation app like EnviousWispr.' },
    { q: 'Is EnviousWispr faster than whisper.cpp?', a: 'We have no side-by-side test. Speed depends on the model and the computer. On one M6 Mac mini with AI polish off, Parakeet Ultra took 0.2 seconds after 30 seconds of speech. Older Macs take longer.' },
    { q: 'Is EnviousWispr open source?', a: 'Yes, under GPLv3. Anyone can read and build the code on GitHub. whisper.cpp uses the MIT license, which puts fewer conditions on people who reuse it.' },
    { q: 'What is the best whisper dictation tool for Mac?', a: 'It depends on what you need. For code and scripts, whisper.cpp is a strong choice. For a Mac app with a shortcut key, AI polish and custom words, try [EnviousWispr](/#download).' },
    { q: 'Can whisper.cpp do AI polish or custom words?', a: 'It has no AI polish: it writes what its speech model hears, punctuation included. It has no word list, but a starting prompt can hint at names. EnviousWispr has AI polish and custom words built in.' },
    { q: 'Do I need to know how to code to use EnviousWispr?', a: 'No. Download it, drag it to Applications and follow the setup guide. See the [getting started guide](/blog/getting-started-enviouswispr-under-2-minutes/). With whisper.cpp, you type commands.' },
    { q: 'I already use whisper.cpp for dictation. Why would I switch?', a: 'If your setup does the job, stay with it. Switch if you want a shortcut key, AI polish and text that lands in your app, without writing your own scripts.' },
    { q: 'Does EnviousWispr use whisper.cpp under the hood?', a: 'No. It runs [Parakeet Ultra](https://huggingface.co/FluidInference/parakeet-ultra-coreml) on the Neural Engine, and Cohere Large, Cohere Small and [Whisper](https://huggingface.co/openai/whisper-large-v3-turbo) through [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp). That is a separate project from whisper.cpp. Both build on ggml, a shared code library for running AI models.' },
    { q: 'Can I use whisper.cpp and EnviousWispr together?', a: 'Yes. Use EnviousWispr to dictate while you work, and whisper.cpp for scripted batches of audio files or inside your own software.' },
    { q: 'How do I brew install whisper-cpp on Mac?', a: 'Homebrew now calls it whisper.cpp and keeps whisper-cpp as the old name. Run `brew install whisper.cpp`, then download a speech model. The install does not fetch one for you.' },
    { q: 'What is the difference between whisper.cpp and OpenAI Whisper?', a: 'OpenAI Whisper is the speech model, released with Python code. whisper.cpp is a separate project that runs that model in plain C and C++, with no Python needed to run it.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['Project page', 'https://github.com/ggml-org/whisper.cpp/blob/v1.9.6/README.md'], ['Command options', 'https://github.com/ggml-org/whisper.cpp/blob/v1.9.6/examples/cli/README.md'], ['Models', 'https://github.com/ggml-org/whisper.cpp/blob/v1.9.6/models/README.md'], ['Live microphone', 'https://github.com/ggml-org/whisper.cpp/blob/v1.9.6/examples/stream/README.md'], ['Parakeet', 'https://github.com/ggml-org/whisper.cpp/blob/v1.9.6/examples/parakeet-cli/README.md'], ['Release 1.9.6', 'https://github.com/ggml-org/whisper.cpp/releases/tag/v1.9.6'], ['Homebrew', 'https://formulae.brew.sh/formula/whisper.cpp'], ['VoiceInk', 'https://github.com/Beingpax/VoiceInk'], ['OpenAI Whisper', 'https://github.com/openai/whisper']] },
  related: [['Handy', 'handy'], ['MacWhisper', 'macwhisper'], ['VoiceInk', 'voiceink'], ['Superwhisper', 'superwhisper']],
};
