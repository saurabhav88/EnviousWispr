// Content for /compare/notta/. The page template owns layout; this file owns facts.
// Rival facts checked 2026-12-21:
//   notta.ai/en (58 languages, desktop capture in the cloud),
//   notta.ai/en/pricing (plans, prices, minutes, uploads, AI summaries, vocabulary),
//   notta.ai/en/features/privacy-mode and /features/bot-free (desktop downloads marked Beta, macOS 13+),
//   notta.ai/en/changelog, the App Store (id1480649572: iPhone, iPad, Apple Watch) and Google Play
//   (com.langogo.transcribe) pages,
//   support.notta.ai articles 20903974921243 (Notta Bot), 48345161234203 (bot-free), 48300234055707
//   (desktop app, Intel and Apple Silicon), 52683417314587 (Privacy Mode: paid plans, cloud features paused),
//   15358519267611 (file import), 15289070397851 (export: Pro and above), 4403247938843 (copy, all plans),
//   18646448413083 (sharing and sync), 4403155631131 (translation), 7410568101019 (vocabulary),
//   45649026891419 (features by plan), 55339089140123 (monthly and annual prices),
//   4403163792027 (speaker identification), 4406372484507 (Chrome extension), 15587863912603 (screen).
// Screen recording in the desktop app too: notta.ai/en/features/bot-free ("Screen and audio") and
// support.notta.ai 48345161234203 (recording source "Screen & audio or Audio only").
// Vocabulary: the pricing page says 3 / 200 / 1,000 words and help article 7410568101019 says 3 / 50 / 200.
// The page states only what both support: 3 words free, more on paid plans.
// Mac system: help article 48300234055707 says macOS 11+ (13+ for system audio), the bot-free page says
// 13+. The page states 13+, which both support for call sound.
// Languages: notta.ai and both store pages say 58. Help article 4403155631131 lists 65 entries with
// regional variants. The page follows notta.ai.
export default {
  rival: { name: 'Notta', mark: '/home/marks/notta.png' },
  lead: 'Notta is a meeting notes service. EnviousWispr is a dictation app that also records meetings on your Mac, with EnviousMeet in Beta. We make EnviousWispr, so we also show you where Notta wins.',
  answer:
    'Choose EnviousWispr if you want free dictation that types into your apps, plus meeting audio that stays on your Mac. Choose Notta if your team shares meeting notes, wants a bot to join calls, or needs one account on the web, computers and phones.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'meetings', win: 'theirs', row: 'Yes, with or without a bot', head: 'Built for meetings', text: 'A bot can join Zoom, Meet, Teams or Webex, or the desktop app records without one. You get a transcript, AI notes and questions across meetings. Teams can share and comment.', visual: { alt: 'A video call. Notta Bot joins it as a guest. The Notta desktop app can also record without a bot.', bot: 'Notta Bot', joined: 'Notta Bot joined. The desktop app can record without it.' }, why: 'Notta does more for teams. EnviousMeet can stay on your Mac.' },
    { id: 'price', win: 'ours', row: 'Free plan, or Pro from $8.17 a month', why: 'It is free, with no monthly minutes to count.' },
    { id: 'privacy', win: 'ours', row: 'Cloud, or on your computer if you pay', head: 'Cloud first, with a Privacy Mode', text: 'Notta transcribes in its cloud by default. Its desktop app, in beta, has a Privacy Mode that works on your computer. It needs a paid plan, and pauses cloud features such as team sharing.', visual: { alt: 'Notta can turn speech into text in its cloud, or on your computer in Privacy Mode.', app: 'Notta', cloud: 'Notta cloud', choices: ['Privacy Mode', 'Cloud Mode'] }, why: 'EnviousWispr keeps your audio on your Mac, free, with nothing to switch on.' },
    { id: 'languages', win: 'even', row: '58, with translation', head: '58 languages and translation', text: 'Notta can follow two languages in one meeting and translate live, with monthly limits on both. Paid plans also translate a finished transcript.', visual: { alt: 'Notta transcribes 58 languages.', count: '58', unit: 'languages' }, why: 'EnviousWispr covers more languages. Notta does more to translate meetings.' },
    { id: 'files', win: 'ours', row: 'Yes, export on paid plans', head: 'It takes audio and video', text: 'The free plan reads 3 minutes of each file. Pro takes 100 files a month, and Business 200 for each seat. Paid plans can export the transcript.', visual: { alt: 'A video file becomes a transcript with speaker labels. Paid plans can save it as TXT, DOCX, PDF, SRT or XLSX.', formats: ['TXT', 'DOCX', 'PDF', 'SRT', 'XLSX'], formatsTitle: 'Paid plans save it as', note: 'The free plan can copy text.' }, why: 'EnviousWispr does not count your files, and they stay on your Mac.' },
    { id: 'apps', win: 'even', row: 'Sends notes to other tools', head: 'It passes your notes on', text: 'Your transcript is kept in Notta, where you can copy it. Slack and Notion connect on the free plan. Salesforce, HubSpot and Zapier need Business.', visual: { alt: 'Notta meeting notes with a Share button. Below are tools they can go to: Slack, Notion, Salesforce and Zapier.', app: 'Weekly product sync', lines: [['Priya', 'If the test passes, we ship on Friday.'], ['Marcus', 'I will update the pricing page.']], note: 'Notes from your meeting', sendsTitle: 'Send them to', sends: ['Slack', 'Notion', 'Salesforce', 'Zapier'] }, why: 'Notta passes meeting notes on. EnviousWispr puts your words where you started.' },
    { id: 'devices', win: 'theirs', row: 'Web, Mac, Windows, iPhone, iPad, Android', head: 'On the web, desktop and phone', text: 'One account syncs your notes across them, and there is a Chrome extension too. The Mac and Windows apps are in beta. Business plans add team workspaces.', visual: { devices: [['Web', 'lap'], ['Mac', 'lap'], ['Windows', 'lap'], ['iPhone', 'phone'], ['iPad', 'pad'], ['Android', 'phone']] }, why: 'It runs in more places and has more tools for teams.' },
    { id: 'dictionary', win: 'ours', row: '3 words free, more if you pay', head: 'You add your words', text: 'You can add names and special terms in English or Japanese. The free plan holds 3 words. Paid plans hold more.', visual: { alt: 'Three names are typed into the Notta vocabulary list, which is the size of the free plan.', app: 'My Vocabulary', list: ['Siobhán', 'Kubernetes'], note: 'The free plan holds 3 words.' }, why: 'EnviousWispr can learn a name from your fix. Notta’s free plan holds 3 words.' },
  ],
  cost: {
    big: '$8.17', per: 'a month for Pro billed yearly, or $13.49 month to month',
    facts: [['Free plan', '120 minutes a month, 3 minutes a conversation'], ['Business, per seat', '$16.67 a month billed yearly, or $27.99 monthly']],
  },
  more: [
    ['Account', 'Not needed', 'Needed on web and desktop'],
    ['Meeting summaries', 'Optional, in Beta. On your Mac, or a cloud AI you choose', '10 a month free, 100 on Pro'],
    ['Records your screen', 'No, audio only', 'Yes, in the web and desktop apps'],
    ['Calendar', 'Can name meetings from it', 'Can send its bot to meetings'],
    ['Pocket recorder', 'None. Your Mac records', 'Notta Memo, sold separately'],
    ['Mac app needs', 'macOS 14+ and Apple Silicon', 'macOS 13+, Apple Silicon or Intel'],
  ],
  faqs: [
    { q: 'Are EnviousWispr and Notta competitors?', a: 'Partly. Both record and transcribe meetings. Notta is a meeting notes service with a bot and team workspaces. EnviousWispr is a dictation app that also records meetings on your Mac, with no bot.' },
    { q: 'Is EnviousWispr really free?', a: 'Yes. There is no subscription, word limit or account. If you choose a cloud AI, you use your own plan or key with that provider. See the [getting started guide](/blog/getting-started-enviouswispr-under-2-minutes/).' },
    { q: 'Does EnviousWispr work offline?', a: 'Yes. After you download the models, transcription works with no internet. AI polish works offline too with a local model. A cloud AI, if you choose one, needs the internet.' },
    { q: 'Can EnviousWispr transcribe meetings?', a: 'Yes. [EnviousMeet](/meetings/), in Beta on the Mac, records calls and in-person meetings with no bot. It writes who said what. Hearing the other side of a call needs macOS 14.2 or later.' },
    { q: 'Will my audio be used for training?', a: 'Not by us. Your audio becomes text on your Mac, and Envious Labs never receives it. Recordings stay on your Mac until deleted, and you can choose a shorter time to keep them.' },
    { q: 'What Mac do I need?', a: 'You need a Mac with Apple Silicon, M1 or later, and macOS 14 Sonoma or later. Intel Macs are not supported.' },
    { q: 'Does Notta have a free plan?', a: 'Yes. It has 120 minutes a month, up to 3 minutes per conversation. Pro costs $13.49 month to month, or $8.17 a month billed yearly, with 1,800 minutes a month.' },
    { q: 'Is EnviousWispr open source?', a: 'Yes. It is open source under the GNU General Public License v3 (GPLv3). You can read, build and contribute to the code on [GitHub](https://github.com/saurabhav88/EnviousWispr).' },
    { q: 'Can I use EnviousWispr to take notes during meetings?', a: 'Yes. EnviousMeet, in Beta, has a notes tab while it records. Afterwards you get a transcript with who said what, and an optional summary. You can keep dictating during the meeting unless you turn that off.' },
    { q: 'Does Notta work for dictation like EnviousWispr?', a: 'You can speak into Notta and get a transcript there, then copy it where you need it. EnviousWispr is built for dictation: press your key, speak, and it pastes your words into the app you are using.' },
    { q: 'I need both meeting notes and dictation. Can I use both?', a: 'Yes. EnviousWispr does both on your Mac. If your team already shares meeting notes in Notta, you can keep Notta for those and use EnviousWispr for dictation.' },
    { q: 'What is Notta Privacy Mode?', a: 'It is a mode in Notta’s desktop app that records and transcribes on your computer. It needs a Pro, Business or Enterprise plan. Cloud features such as sync and team sharing pause while it is on.' },
    { q: 'Is there a free Notta alternative?', a: 'EnviousWispr is free on Mac, with no monthly minutes. It covers dictation, file transcripts and meetings with EnviousMeet, in Beta. It has no team workspace.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['Pricing', 'https://www.notta.ai/en/pricing'], ['Monthly prices', 'https://support.notta.ai/hc/en-us/articles/55339089140123'], ['Privacy Mode', 'https://support.notta.ai/hc/en-us/articles/52683417314587'], ['Notta Bot', 'https://support.notta.ai/hc/en-us/articles/20903974921243'], ['Bot-free recording', 'https://support.notta.ai/hc/en-us/articles/48345161234203'], ['Desktop app', 'https://www.notta.ai/en/features/bot-free'], ['File import', 'https://support.notta.ai/hc/en-us/articles/15358519267611'], ['Export', 'https://support.notta.ai/hc/en-us/articles/15289070397851'], ['Features by plan', 'https://support.notta.ai/hc/en-us/articles/45649026891419'], ['Translation', 'https://support.notta.ai/hc/en-us/articles/4403155631131'], ['Vocabulary', 'https://support.notta.ai/hc/en-us/articles/7410568101019'], ['Screen recording', 'https://support.notta.ai/hc/en-us/articles/15587863912603'], ['App Store', 'https://apps.apple.com/us/app/notta-transcribe-voice-to-text/id1480649572'], ['Google Play', 'https://play.google.com/store/apps/details?id=com.langogo.transcribe']] },
  related: [['Otter', 'otter-ai'], ['MacWhisper', 'macwhisper'], ['Wispr Flow', 'wisprflow'], ['Apple Dictation', 'apple-dictation']],
};
