// Content for /compare/otter-ai/. The page template owns layout; this file owns facts.
// Rival facts checked 2026-12-21:
//   otter.ai/pricing (plans, prices, minutes, imports, export formats, history, integrations, SSO, HIPAA),
//   otter.ai/privacy-policy (effective 2026-06-16: trains on de-identified audio recordings and transcriptions),
//   otter.ai/privacy-security (how training data is de-identified),
//   help.otter.ai articles 35973988280215 (desktop app, bot-free, macOS 13+, sign-in),
//   4425393298327 (Notetaker), 9156381229079 (summaries), 360049379794 (channels, AI Chat),
//   360047733574 (import), 360047733634 (export and clipboard), 360047538094 (free plan limits),
//   360047247414 (17 languages), 360048322533 (cloud-based, filler words), 44008744581271 (offline),
//   360048571373 (custom vocabulary), 1500001857021 (Chrome extension), 13627121851799 (Slack),
//   360047247594 (system requirements).
// Workspace size follows otter.ai/pricing (help article 360047872833 disagrees on which plans have one).
// Not used: the pricing page's limited-time sale and country offers.
export default {
  rival: { name: 'Otter', mark: '/home/marks/otter-ai.png' },
  lead: 'Both apps record meetings and write down what was said. We make EnviousWispr, so we also show you where Otter wins. Meetings come first.',
  answer:
    'Choose EnviousWispr if you want free dictation on your Mac, plus meeting audio that stays there. Choose Otter if your team shares meeting notes, or you want one account on the web, your computer and your phone.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'meetings', win: 'theirs', row: 'Yes, with or without a bot', head: 'Built for meetings and teams', text: 'A Notetaker bot can join Zoom, Meet or Teams, or the desktop app records without one. You get a live transcript, speaker labels, summaries and action items. Teams share them and ask AI Chat questions.', visual: { alt: 'A video call. Otter Notetaker joins it as a guest. The Otter desktop app can also record without a bot.', bot: 'Otter Notetaker', joined: 'Notetaker joined. The desktop app can record without it.' }, why: 'Otter does more for teams. EnviousMeet can stay on your Mac.' },
    { id: 'privacy', win: 'ours', row: 'Goes to its cloud', head: 'It goes to Otter’s cloud', text: 'Offline, Otter keeps recording and writes the transcript after you reconnect. Its privacy policy says it trains its AI on de-identified audio recordings and on transcripts.', film: true, why: 'Your audio never leaves your Mac, and it works offline.' },
    { id: 'apps', win: 'even', row: 'Sends notes to other tools', head: 'It passes your notes on', text: 'Otter connects to tools such as Slack, and can copy a transcript to your clipboard. Paid plans add Salesforce, HubSpot and Zapier. The desktop app shows small recording controls over your other apps.', visual: { alt: 'Otter meeting notes with a Share button. Below are tools they can go to: Slack, Salesforce, HubSpot and Zapier.', app: 'Weekly product sync', lines: [['Priya', 'If the test passes, we ship on Friday.'], ['Marcus', 'I will update the pricing page.']], note: 'Notes from your meeting', sendsTitle: 'Send them to', sends: ['Slack', 'Salesforce', 'HubSpot', 'Zapier'] }, why: 'Otter passes meeting notes on. EnviousWispr puts your words where you started.' },
    { id: 'files', win: 'ours', row: 'Yes, 3 files on the free plan', head: 'It takes audio and video', text: 'Otter writes a transcript and summary from your file. The free plan allows 3 imports in total, 30 minutes each. Pro allows 10 a month. Business has no file count limit, up to 6,000 minutes a month.', visual: { alt: 'A video file becomes a transcript with speaker labels. Paid plans can save it as TXT, DOCX, PDF or SRT.', formats: ['TXT', 'DOCX', 'PDF', 'SRT'], formatsTitle: 'Paid plans save it as', note: 'The free plan saves text as TXT only.' }, why: 'EnviousWispr does not count your files, and they stay on your Mac.' },
    { id: 'price', win: 'ours', row: 'Free plan, or Pro from $8.33 a month', why: 'It is free, with no monthly minutes to count.' },
    { id: 'languages', win: 'ours', row: '17', head: '17 languages', text: 'You pick the language before you record or import. With French selected, it can also switch to English by itself. AI Chat can translate a transcript after the meeting.', visual: { alt: 'Otter transcribes 17 languages.', count: '17', unit: 'languages' }, why: 'EnviousWispr covers far more languages.' },
    { id: 'devices', win: 'theirs', row: 'Web, Mac, Windows, iPhone, Android', head: 'On the web, desktop and phone', text: 'One account works on all of these, and there is a Chrome extension too. Business workspaces hold up to 25 members. Enterprise adds single sign-on and a HIPAA add-on.', visual: { devices: [['Web', 'lap'], ['Mac', 'lap'], ['Windows', 'lap'], ['iPhone', 'phone'], ['Android', 'phone']] }, why: 'It runs in more places and has more tools for teams.' },
  ],
  cost: {
    big: '$8.33', per: 'a user a month for Pro billed yearly, or $16.99 month to month',
    facts: [['Free plan', '300 minutes a month, 30 minutes a conversation'], ['Pro', '1,200 recording minutes a month, 90 minutes a meeting']],
  },
  more: [
    ['Account', 'Not needed', 'Required'],
    ['History on the free plan', 'No limit on how much it keeps', 'Shows the 25 most recent'],
    ['Meeting summaries', 'Optional, on your Mac or a cloud AI you choose', 'Yes, with action items, in its cloud'],
    ['Filler words', 'Removed, with a switch', 'Skipped automatically'],
    ['Custom words', 'Your own dictionary', '5 terms free, more on paid plans'],
    ['Mac app needs', 'macOS 14+ and Apple Silicon', 'macOS 13+'],
  ],
  faqs: [
    { q: 'Is EnviousWispr an Otter.ai alternative?', a: 'For many people, yes. EnviousWispr records meetings on your Mac with no bot, and types by voice into your apps. Otter is a cloud service with team sharing and AI Chat across meetings.' },
    { q: 'Can I use EnviousWispr to transcribe meetings?', a: 'Yes. [EnviousMeet](/meetings/), in Beta, records calls and in-person meetings on your Mac, with no bot. You get who said what, your notes and an optional summary. Hearing the other side of a call needs macOS 14.2 or later.' },
    { q: 'Is there a free dictation alternative to Otter.ai?', a: 'Yes. EnviousWispr is free dictation for Mac, with no account, subscription or word limit. You speak, and the text goes into your email, chat or document. See the [getting started guide](/blog/getting-started-enviouswispr-under-2-minutes/).' },
    { q: 'Does EnviousWispr work offline?', a: 'Yes. After you download the models, transcription works with no internet. AI polish works offline too with a local model. A cloud AI, if you choose one, needs the internet.' },
    { q: 'Will my audio be used for training?', a: 'Not by us. Your audio stays on your Mac, so Envious Labs never receives it. Otter’s privacy policy says it trains its AI on de-identified audio recordings and on transcripts.' },
    { q: 'Can I use both Otter.ai and EnviousWispr?', a: 'Yes. You can keep Otter for meetings your team shares, and use EnviousWispr for dictation and for meetings you want to keep on your own Mac.' },
    { q: 'What Mac do I need?', a: 'You need a Mac with Apple Silicon, M1 or later, and macOS 14 Sonoma or later. Intel Macs are not supported.' },
    { q: 'Is EnviousWispr open source?', a: 'Yes. It is open source under the GNU General Public License v3 (GPLv3). You can read, build and contribute to the code on [GitHub](https://github.com/saurabhav88/EnviousWispr).' },
    { q: 'Does Otter.ai work as a dictation tool?', a: 'Otter is built around recording and transcribing conversations. You can copy or export the text from there. EnviousWispr is built for dictation: it pastes your words into the app you are using.' },
    { q: 'Can Otter.ai transcribe on-device?', a: 'No. Otter’s help center says it is entirely cloud-based. It can keep recording offline, then writes the transcript after you reconnect. EnviousWispr turns speech into text on your Mac.' },
    { q: 'Is Otter.ai free?', a: 'There is a free plan with 300 minutes a month, 30 minutes per conversation and 3 file imports in total. Pro costs $16.99 a user a month, or $8.33 on annual billing.' },
    { q: 'Is there an Otter alternative without a bot?', a: 'EnviousMeet records with no bot and keeps the audio on your Mac. Otter also has a desktop app for Mac and Windows that records without a bot, and processes the recording in its cloud.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['Pricing', 'https://otter.ai/pricing'], ['Privacy policy', 'https://otter.ai/privacy-policy'], ['Privacy and security', 'https://otter.ai/privacy-security'], ['Desktop app', 'https://help.otter.ai/hc/en-us/articles/35973988280215'], ['Notetaker', 'https://help.otter.ai/hc/en-us/articles/4425393298327'], ['Offline recording', 'https://help.otter.ai/hc/en-us/articles/44008744581271'], ['File import', 'https://help.otter.ai/hc/en-us/articles/360047733574'], ['Export', 'https://help.otter.ai/hc/en-us/articles/360047733634'], ['Free plan limits', 'https://help.otter.ai/hc/en-us/articles/360047538094'], ['Languages', 'https://help.otter.ai/hc/en-us/articles/360047247414'], ['Accuracy FAQ', 'https://help.otter.ai/hc/en-us/articles/360048322533']] },
  related: [['Wispr Flow', 'wisprflow'], ['MacWhisper', 'macwhisper'], ['Superwhisper', 'superwhisper'], ['Apple Dictation', 'apple-dictation']],
};
