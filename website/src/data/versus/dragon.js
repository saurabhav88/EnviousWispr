// Content for /compare/dragon/. The page template owns layout; this file owns facts.
// Dragon facts checked 2026-12-21 at official pages:
// - Mac: nuance.custhelp.com answer 27843 (Dragon Professional Individual for Mac discontinued 10/22/2018,
//   no more sales or updates, version 6 licence is perpetual).
// - dragon.nuance.com/en-us/dragon-professional (v16, Windows 11 and 10, "Contact us", no price; custom
//   commands and macros) and /en-us/dragon (v16 "locally installed", Anywhere editions "cloud-hosted").
// - v16 data sheet (custom words, “play that back”, PowerMic 4, internet for download and activation) and the
//   v16 / Anywhere comparison sheet (hands-free operation, central management, v16 audio files).
// - v16 command cheat sheet (select, correct, format, "Delete last <n> words").
// - Dragon 16 help: about_transcription (.wav .mp3 .wma .dss .ds2 .m4a), about_correction (learns from
//   corrections), dictating_text (optional automatic commas and periods), options_dialog_formatting_tab and
//   about_auto_formatting_rules (formats dates, addresses and numbers as you dictate).
// - support.microsoft.com: dictate-with-punctuation ("Dragon types what you say"), add-words-acronyms (train
//   words), transcribe (not for multiple speakers).
// - nuance.custhelp.com answer 29838 (v16 is a "locally installed" product).
// - /en-us/dragon-professional-anywhere and /en-us/dragon-legal-anywhere (cloud-hosted on Microsoft Azure,
//   Windows client); /en-us/dragon-legal.
// - App Store, Dragon Anywhere version history 1.96 (no longer for sale from July 1, 2026).
// - microsoft.com/en-us/health-solutions/clinical-workflow/dragon-copilot (Dragon Medical One, Dragon Copilot).
// - SEC filing R15 (Microsoft completed the Nuance acquisition on March 4, 2022).
export default {
  rival: { name: 'Dragon', mark: '/home/marks/dragon.png' },
  lead: 'There is no Dragon app for the Mac today. Compare EnviousWispr on Mac, Windows and Android with Dragon on a Windows PC across pricing, accuracy, and daily workflow.',
  answer:
    'Choose EnviousWispr if you want free dictation on a Mac or a Windows 11 PC, with AI polish and your audio kept on your computer. Choose Dragon if you want to edit and run commands by voice on a Windows PC, or need its legal or medical products.',
  // This page also speaks to Windows readers, and this button downloads the Mac app.
  downloadLabel: 'Download for Mac',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'devices', win: 'ours', row: 'Windows PC. No Mac app', head: 'No Dragon for Mac today', text: 'Nuance stopped selling Dragon for Mac in October 2018. Dragon Professional v16 and the Anywhere cloud editions are for Windows PCs. The Dragon Anywhere phone app went off sale in July 2026.', visual: { devices: [['Windows PC', 'lap']] }, why: 'EnviousWispr runs on Mac and Windows, and Dragon has no Mac app today. On Windows PCs, Dragon has more for teams.' },
    { id: 'price', win: 'ours', row: 'Paid. No price on Nuance’s page', why: 'EnviousWispr is free. Dragon is paid software.' },
    { id: 'editing', win: 'theirs', row: 'Yes, on a Windows PC', head: 'Edit by voice on a Windows PC', text: 'Select words, correct them and format them by speaking. You can say “Delete last 4 words” or “Correct that”. Dragon Professional v16 has a long list of commands.', visual: { alt: 'On a Windows PC, you tell Dragon to delete the last four words, and they are gone.', before: 'Lunch on Friday is on me. Within reason, of course.', after: 'Lunch on Friday is on me.', command: '“Delete last 4 words”' }, why: 'Dragon can change text by voice. EnviousWispr cannot yet.' },
    { id: 'say', win: 'theirs', row: 'Custom commands on a Windows PC', head: 'Your own voice commands', text: 'On a Windows PC, make a command that inserts a signature or standard text. Macros can run several steps. Full hands-free use also opens apps and menus by voice.', visual: { alt: 'On a Windows PC, you say the name of your own command and Dragon runs its steps.', say: 'monthly report', app: 'Your command, on a Windows PC', items: ['Open the report template', 'Insert the standard text'], add: 'Add your signature', note: 'You set up the command first.' }, why: 'Dragon runs your commands and macros. EnviousWispr pastes saved text, but does not run tasks.' },
    { id: 'polish', win: 'ours', row: 'Types and formats your words', head: 'It formats as you go', text: 'Dragon writes your words as you speak and can format dates, numbers and addresses. You can say each comma and period, or turn on automatic commas and periods.', visual: { alt: 'On a Windows PC with automatic commas and periods turned on, Dragon types the spoken words and adds punctuation.', stays: 'Let’s do coffee at two, actually three.', added: true, where: 'Dragon on a Windows PC', did: ['Punctuation', 'Formatting'] }, why: 'Both format your words. EnviousWispr can also tidy them with the AI you pick.' },
    { id: 'privacy', win: 'even', row: 'v16 on the PC, Anywhere in the cloud', head: 'It depends on the edition', text: 'Dragon Professional v16 is installed on your Windows PC. It needs the internet to download and activate. The Anywhere editions are cloud-hosted on Microsoft Azure.', visual: { alt: 'With Dragon Professional v16, speech becomes text on the Windows PC.', app: 'Dragon v16 on a Windows PC' }, why: 'Dragon v16 and EnviousWispr are installed on your own computer. Dragon’s Anywhere editions use the cloud.' },
    { id: 'dictionary', win: 'theirs', row: 'Learns, and you can train it', head: 'You can train your Dragon', text: 'Dragon learns from your corrections. On a Windows PC you can add words, train how you say them and import word lists. Dragon Legal comes with a legal vocabulary.', visual: { alt: 'A word is typed into the Dragon vocabulary on a Windows PC and added.', app: 'Vocabulary, on a Windows PC', list: ['Hrkach', 'DPS'], note: 'You can also train how a word sounds.' }, why: 'Dragon gives you more ways to teach it. EnviousWispr can learn a word from a normal fix.' },
    { id: 'files', win: 'ours', row: 'Audio files, one voice, Windows PC', head: 'It transcribes recordings', text: 'Dragon Professional v16 turns WAV, MP3, WMA, DSS, DS2 and M4A recordings into text on a Windows PC. It works with one speaker’s voice, and can process files in batches.', visual: { alt: 'An audio memo becomes text on a Windows PC. Dragon takes WAV, MP3, M4A, WMA, DSS and DS2 files.', file: 'memo.mp3', lines: ['Notes from the site visit.', 'The new roof looks good.'], formatsTitle: 'It takes', formats: ['WAV', 'MP3', 'M4A', 'WMA', 'DSS', 'DS2'], speakers: 'none', note: 'One voice, on a Windows PC.' }, why: 'EnviousWispr also takes video and saves subtitles. On a Mac it labels the speakers too.' },
  ],
  cost: {
    big: 'Ask', per: 'Nuance shows no price for Dragon Professional v16',
    facts: [['How to buy', 'Contact Nuance sales'], ['Runs on', 'Windows 11 and 10 PCs']],
  },
  more: [
    ['Legal and medical', 'No special editions', 'Dragon Legal, Dragon Medical One and Dragon Copilot'],
    ['To get started', 'No account', 'Internet to download and activate v16'],
    ['Hands-free', 'Mac: double-press to lock. Windows: hold Ctrl + Win and press Space', 'Voice control of a Windows PC'],
    ['Your recordings', 'Saved on your computer, if you leave saving on', '“Play that back” plays your dictated audio'],
    ['For teams', 'No team features', 'Shared words and commands, managed centrally'],
    ['Phone', 'Android app, free', 'Dragon Anywhere app off sale since July 2026'],
  ],
  faqs: [
    { q: 'Is there a free Dragon alternative for Mac?', a: 'Yes. EnviousWispr is a free dictation app for Apple Silicon Macs, with no account or subscription. Speech becomes text on your Mac. Nuance stopped selling Dragon for Mac in October 2018.' },
    { q: 'Is there Dragon NaturallySpeaking for Mac?', a: 'No. There is no Dragon app for the Mac on sale today. Current desktop editions, such as Dragon Professional v16, are for Windows PCs.' },
    { q: 'How does Apple Dictation compare with Dragon on Mac?', a: 'Apple Dictation is on your Mac today, and Dragon is not. Apple Dictation is free and built in, and Voice Control, a separate feature, edits text by voice. See [EnviousWispr vs Apple Dictation](/compare/apple-dictation/) for the details.' },
    { q: 'Does Dragon still work on Mac?', a: 'Nuance stopped selling and updating Dragon for Mac on 22 October 2018. It said owners of version 6 may keep using it under their perpetual license. There is no current Dragon app for the Mac.' },
    { q: 'Is Dragon dictation free?', a: 'No. Dragon is paid software. Nuance’s Dragon Professional page shows no price and asks you to contact them. EnviousWispr is free, with no license fee or subscription.' },
    { q: 'Do I need to train EnviousWispr to recognize my voice?', a: 'No. You can start dictating right after setup. You can add your own words, and the app can learn one when you fix it. Dragon learns from corrections and lets you train words.' },
    { q: 'Does EnviousWispr work offline?', a: 'Yes. After a one-time model download, transcription works with no internet. Polish works offline with EG-1, S1-mini by Superwhisper, a local Ollama model or Apple Intelligence (macOS 26+). See the [getting started guide](/blog/getting-started-enviouswispr-under-2-minutes/).' },
    { q: 'Can EnviousWispr do voice commands like Dragon?', a: 'In part. It takes spoken emoji, slash commands, snippets and, once you turn it on, [spoken punctuation](/help/spoken-punctuation-and-emoji/). It does not control apps or run macros. Dragon Professional does, on a Windows PC.' },
    { q: 'What happened to Dragon after Microsoft bought Nuance?', a: 'Microsoft completed the purchase in March 2022. Nuance still lists Dragon Professional v16 for Windows. For clinicians, Microsoft offers Dragon Copilot. Dragon for Mac had already gone off sale in 2018.' },
    { q: 'Is EnviousWispr open source?', a: 'Yes. The app is open source under the GNU General Public License v3 (GPLv3). You can read and build the code [on GitHub](https://github.com/saurabhav88/EnviousWispr).' },
    { q: 'Can EnviousWispr match Dragon’s accuracy for medical or legal terms?', a: 'We have no head-to-head test. Dragon has products made for this work, such as Dragon Legal and Dragon Medical One. EnviousWispr has no medical or legal edition. You can add terms with [custom words](/help/adding-custom-words/).' },
    { q: 'I used Dragon on Mac before 2018. Is EnviousWispr a replacement?', a: 'For everyday dictation, it can be. You press a key, speak, and the text goes into your app, with AI polish if you want it. It does not edit by voice or run macros.' },
    { q: 'Does EnviousWispr work with external microphones?', a: 'Yes. It follows the microphone your Mac is set to, or one you choose under Dictation Settings, then Microphone. USB microphones, Bluetooth headsets and audio interfaces work.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['Dragon for Mac end of life', 'https://nuance.custhelp.com/app/answers/detail/a_id/27843/'], ['Dragon editions', 'https://dragon.nuance.com/en-us/dragon'], ['Dragon Professional v16', 'https://dragon.nuance.com/en-us/dragon-professional'], ['v16 data sheet', 'https://dragon.nuance.com/shared/data-sheets/ds-dragon-professional-v16-en-us.pdf'], ['v16 and Anywhere', 'https://dragon.nuance.com/shared/data-sheets/fm-dragon-professional-v16-and-dragon-professional-anywhere-comparison-en-us.pdf'], ['Voice commands', 'https://dragon.nuance.com/shared/data-sheets/ct-dragon-professional-v16-and-legal-v16-command-cheat-sheet-en-us.pdf'], ['Punctuation', 'https://www.nuance.com/products/help/dragon16/dragon-for-pc/enx/dpg-cp/Content/Dictation/dictating_text.htm'], ['Auto-formatting', 'https://www.nuance.com/products/help/dragon16/dragon-for-pc/enx/dpg-cp/Content/DialogBoxes/options/options_dialog_formatting_tab.htm'], ['Dictating', 'https://support.microsoft.com/en-us/dragon-professional/dragon-professional-dictate-with-punctuation'], ['Corrections', 'https://www.nuance.com/products/help/dragon16/dragon-for-pc/enx/dpg-cp/Content/Correction/about_correction.htm'], ['Vocabulary', 'https://support.microsoft.com/en-us/dragon-professional/dragon-professional-add-words-acronyms'], ['Audio formats', 'https://www.nuance.com/products/help/dragon16/dragon-for-pc/enx/dpg-cp/Content/DictationSources/about_transcription.htm'], ['Transcribing', 'https://support.microsoft.com/en-us/dragon-professional/dragon-professional-transcribe'], ['Local v16', 'https://nuance.custhelp.com/app/answers/detail/a_id/29838/'], ['Professional Anywhere', 'https://dragon.nuance.com/en-us/dragon-professional-anywhere'], ['Legal Anywhere', 'https://dragon.nuance.com/en-us/dragon-legal-anywhere'], ['Dragon Legal', 'https://dragon.nuance.com/en-us/dragon-legal'], ['Dragon Anywhere app', 'https://apps.apple.com/us/app/dragon-anywhere/id1024652126'], ['Dragon Copilot', 'https://www.microsoft.com/en-us/health-solutions/clinical-workflow/dragon-copilot'], ['Microsoft and Nuance', 'https://www.sec.gov/Archives/edgar/data/789019/000156459022026876/R15.htm']] },
  related: [['Apple Dictation', 'apple-dictation'], ['Wispr Flow', 'wisprflow'], ['MacWhisper', 'macwhisper'], ['Superwhisper', 'superwhisper']],
};
