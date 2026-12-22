// Content for /compare/willow-voice/. The page template owns layout; this file owns facts.
// Rival facts checked 2026-12-21: willowvoice.com (home), /pricing, /privacy-policy, /security,
// /changelog, /features/notetaker, /features/scribe; help.willowvoice.com/en/articles/12854184 (plans),
// 12854269 (privacy, cloud models, context), 12772803 (time limit), 12864746 (tones), 13183983 (spoken
// corrections, lists), 13183918 (dictionary, shortcuts, sync), 10878926 (language detection),
// 10876257 (hands-free), 10876111 (account), 15043797 (Scribe), 19073414 (Notetaker is cloud);
// the US App Store page (id6753057525) and Google Play (com.willowvoice.android).
// Where official pages differ: the release notes (19 and 3 Dec 2026) give 20 minutes per Pro dictation on
// Mac and Windows, newer than the help center's 8. The pricing page calls the weaker model unlimited; for
// phones we follow the help center, App Store and Google Play, which give a weekly word limit. Offline: the
// help center lists Mac only and the App Store page does not mention it, while willowvoice.com/blog/
// best-mobile-dictation-apps-iphone-android (10 Dec 2026) says Mac and iOS.
export default {
  rival: { name: 'Willow Voice', mark: '/home/marks/willow-voice.png' },
  lead: 'Willow Voice is a voice dictation app with AI writing for Mac, Windows, iPhone and Android, plus meeting notes on Mac and Windows. We make EnviousWispr, so we also show you where Willow wins.',
  answer:
    'Choose EnviousWispr if you want free dictation with no word limit and your audio kept on your Mac. Choose Willow Voice if you want one account on Mac, Windows, iPhone and Android, editing by voice, or tools for a team.',
  // Our side of each round lives in ./ours.js, shared by every page. This is the rival's side.
  // win: ours | theirs | even. `row` is the short text for the table at the top.
  rounds: [
    { id: 'polish', win: 'even', row: 'Built in, with tones for your apps', head: 'Cleanup and tone, built in', text: 'Willow removes filler, fixes punctuation, formats lists and can follow spoken corrections. On Mac, you pick a writing tone for each group of apps.', visual: { alt: 'A spoken message with a correction is cleaned up by Willow. Its tones for chat apps are listed below.', where: 'Cleanup by Willow', did: ['Filler', 'Correction'], picks: ['Formal', 'Casual', 'Extremely Casual'], picksTitle: 'Tones for chat apps' }, why: 'Willow matches your tone for each app. EnviousWispr lets you choose the AI and keep text on your Mac.' },
    { id: 'price', win: 'ours', row: 'Free plan with limits, Pro $12 to $15 a month', why: 'Willow limits its smarter model on the free plan. EnviousWispr is free with no weekly word limit.' },
    { id: 'privacy', win: 'ours', row: 'Cloud by default, offline mode on Pro', head: 'Cloud first, offline on Pro', text: 'Willow uses cloud models by default. Its Private Mode, on from the start, keeps no audio or dictated text on its servers. Pro adds an offline mode on Mac, without your dictionary words. Release notes show one on Windows too.', visual: { alt: 'Speech becomes text in the Willow cloud, or on the Mac with the offline mode on Pro.', app: 'Willow', cloud: 'Willow cloud', choices: ['Offline mode, Pro', 'Cloud, the default'] }, why: 'With EnviousWispr, your audio stays on your Mac, and offline use costs nothing.' },
    { id: 'languages', win: 'even', row: '100+', head: '100+ languages', text: 'Willow lists more than 100 languages, can detect which one you speak, and can write supported languages in Latin letters.', visual: { count: '100+', unit: 'languages' }, why: 'Both cover far more languages than most people need.' },
    { id: 'devices', win: 'theirs', row: 'Mac, Windows, iPhone, Android', head: 'Four systems, one account', text: 'Your dictionary and shortcuts sync between devices. Teams can share them. Companies can get single sign-on, SOC 2 Type II and HIPAA support.', visual: { devices: [['Mac', 'lap'], ['Windows', 'lap'], ['iPhone', 'phone'], ['Android', 'phone']] }, why: 'Willow runs on more devices and has more for teams.' },
    { id: 'apps', win: 'even', row: 'Reads the app to fit your text', head: 'It reads the app you are in', text: 'Willow uses the app to apply your tone. With Context Awareness on, it can read text near your cursor to spell names and terms. You can turn that off.', visual: { alt: 'The name Siobhán is near your cursor, so Willow spells it correctly in the reply.', name: 'Siobhán', mail: 'Here are the slides for Friday.', say: 'thanks shivawn', hello: 'Thanks,' }, why: 'Willow reads more of your context. EnviousWispr goes back to where you started.' },
    { id: 'meetings', win: 'even', row: 'Yes, in its cloud', head: 'Notes you can ask and share', text: 'No bot joins here either. On Mac and Windows, Willow saves transcripts and notes to its cloud, answers questions across meetings and shares them by link. Free includes 10 meetings a month.', visual: { alt: 'Meeting notes in Willow. You ask who will update the pricing page, and the AI answers Marcus.', ask: 'Who will update the pricing page?', reply: 'Marcus. He agreed to do it in this meeting.', foot: 'Made in the Willow cloud. Mac and Windows.' }, why: 'EnviousMeet can stay on your Mac. Willow does more with your notes.' },
    { id: 'editing', win: 'theirs', row: 'Yes, with Willow Scribe', head: 'Willow Scribe', text: 'Select some text and say what to change. Scribe can also draft a message from your rough idea. The free plan includes 20 Scribe uses a week.', visual: { alt: 'A long sentence is selected. You say make this more concise, and a short sentence replaces it.', before: 'I just wanted to let you know that the meeting we had planned for Monday has now been moved, and it will take place on Tuesday at 10.', after: 'Monday’s meeting is now on Tuesday at 10.', command: '“Make this more concise”' }, why: 'EnviousWispr does not have this yet.' },
  ],
  cost: {
    big: '$144', per: 'a year for Pro, or $15 month to month',
    facts: [['Free on Mac and Windows', '2,000 words a week, then a weaker model'], ['Free on iPhone and Android', '1,000 words a week']],
  },
  more: [
    ['Account', 'Not needed', 'Required'],
    ['Custom words', 'Yes, with matching for words that sound alike', 'Yes, synced, and it learns from your edits on Mac'],
    ['Snippets', 'Yes, kept on your Mac', 'Yes, called Shortcuts, synced between devices'],
    ['Hands-free', 'Double-press to lock', 'Double-tap, or set a separate key'],
    ['Longest recording', 'One hour', 'On Mac and Windows, 5 minutes free and 20 on Pro'],
    ['Cancelled by mistake', 'Undo, on from the start', 'Recovery on Mac and Windows'],
  ],
  faqs: [
    { q: 'Is there a free alternative to Willow Voice?', a: 'Yes. EnviousWispr is free dictation for Apple Silicon Macs, with no account, no word limit and no subscription. Your audio stays on your Mac, and it works offline once the models are downloaded.' },
    { q: 'Is Willow Voice free?', a: 'It has a free plan. Mac and Windows get 2,000 words a week on the smarter model, then a weaker one. iPhone and Android get 1,000 words a week. Pro costs $15 month to month, or 20% less billed yearly.' },
    { q: 'Is EnviousWispr really free with no limits?', a: 'Yes. There is no subscription and no weekly word limit. One recording can be up to an hour long. If you pick a cloud AI, that provider’s plan or bill still applies. The app is open source under GPLv3.' },
    { q: 'Does Willow Voice work offline?', a: 'Partly. Willow uses cloud models by default. Its help center lists an offline mode for Pro on Mac. Its release notes show one on Windows, and its blog also names iOS. Its meeting notes use the cloud.' },
    { q: 'Does EnviousWispr work offline?', a: 'Yes. After you download the models, speech becomes text with no internet. AI polish works offline too if you choose a model on your Mac. Cloud AI needs a connection.' },
    { q: 'Will my audio be used for training?', a: 'Not by us. Your audio becomes text on your Mac, and Envious Labs never receives it. Your recordings stay in History on your Mac until you delete them. You can choose a shorter time, or turn off saving.' },
    { q: 'Can I switch from Willow Voice easily?', a: 'Yes. Download EnviousWispr, choose your shortcut and start dictating. It does not import straight from Willow, but you can [paste a word list or open a CSV file](/help/importing-and-exporting-custom-words/).' },
    { q: 'What Mac do I need?', a: 'You need a Mac with Apple Silicon, M1 or later, and macOS 14 Sonoma or later. Intel Macs are not supported.' },
    { q: 'Does EnviousWispr use the cloud at all?', a: 'Your audio stays on your Mac. If you pick a cloud AI, your text and cleanup details go straight to that provider. The app also sends anonymous usage data and crash reports. You can turn both off in App Settings, under Privacy.' },
    { q: 'Is EnviousWispr open source?', a: 'Yes. The app is open source under the GPLv3 license. Anyone can read the code, build it and suggest a change on GitHub.' },
    { q: 'How does EnviousWispr handle filler words like "um" and "uh"?', a: 'It [removes spoken noises](/help/filler-word-removal/) like “um” and “uh” on your Mac before the text reaches your app. This is on by default and needs no AI polish. Some stay in languages where they are real words.' },
    { q: 'What happens to my clipboard when EnviousWispr pastes text?', a: 'By default, the app puts your clipboard back after it pastes, unless another app changed it in between or the paste failed. When it writes straight into a text box, it does not touch your clipboard.' },
  ],
  sources: { checked: '21 December 2026', note: 'We checked these facts on 21 December 2026.', links: [['Pricing', 'https://willowvoice.com/pricing'], ['Plans and limits', 'https://help.willowvoice.com/en/articles/12854184-willow-pricing-plans-overview'], ['Data and privacy', 'https://help.willowvoice.com/en/articles/12854269-how-willow-protects-your-data-and-privacy'], ['Privacy policy', 'https://willowvoice.com/privacy-policy'], ['Release notes', 'https://willowvoice.com/changelog'], ['Willow blog on mobile apps', 'https://willowvoice.com/blog/best-mobile-dictation-apps-iphone-android'], ['Meetings', 'https://willowvoice.com/features/notetaker'], ['Scribe', 'https://help.willowvoice.com/en/articles/15043797-introduction-to-scribe-in-willow'], ['Security', 'https://willowvoice.com/security'], ['App Store', 'https://apps.apple.com/us/app/willow-dictation-ai-keyboard/id6753057525'], ['Google Play', 'https://play.google.com/store/apps/details?id=com.willowvoice.android']] },
  related: [['Wispr Flow', 'wisprflow'], ['Superwhisper', 'superwhisper'], ['FluidVoice', 'fluidvoice'], ['Apple Dictation', 'apple-dictation']],
};
