// /llms.txt (llmstxt.org), built from the site's own sources so it cannot fall
// behind them. The hand-kept public/llms.txt it replaces listed 8 of 70 help
// articles, missed 7 blog posts and one guide page, and carried a Last-updated
// date two weeks older than its last edit. Features come from the catalog in
// data/site-navigation.js, help articles from the help collection in category
// order, blog posts from getPublishedPosts (so a future-dated post appears on the
// day it publishes), and Last-updated is the newest content date among them
// plus the comparison set's date (data/compare.js, the same date the sitemap
// uses). The homepage, the speech-to-text guide, the per-competitor pages and
// the legal pages carry no content date anywhere (seo-operations.md FACT:
// sitemap-and-robots), so they cannot move it.
// Only the summary, the comparison list and the fixed links are written by hand.
import { getCollection } from 'astro:content';
import { catalog } from '../data/site-navigation.js';
import { HELP_CATEGORIES } from '../data/help-categories';
import { BLOG_TOPICS } from '../data/blog-topics.js';
import { getPublishedPosts } from '../utils/posts';
import { updated as comparisonUpdated } from '../data/compare.js';
import { cleanupTestUpdated, androidPaired } from '../data/cleanup-test.js';

const SITE = 'https://enviouswispr.com';

// Pages whose catalog entry has no card line of its own.
const CATALOG_NOTES: Record<string, string> = {
  features: 'Every EnviousWispr feature, each on its own page.',
  privacy: 'What cloud dictation sends away, what EnviousWispr keeps local, and what goes out only if you choose cloud text polish or cloud meeting summaries.',
  customization: 'Record key, start and stop sounds, how text lands, and the overlay position.',
  meetings: 'EnviousMeet, built into the Mac and Windows apps: meeting notes with no bot, a transcript, and an optional summary that can run on your device or use your own AI account.',
  android: 'The free, open-source Android app on Google Play: on-device Parakeet Ultra (25 languages) and Cohere Small (14 languages) speech recognition, EG-1 Micro and S1-mini on-device AI polish, Self-Learning Dictionary, Snippets, and keep-your-own-keyboard text insertion. Android 13+, 64-bit ARM, 6 GB memory or more.',
  windows: 'The free, open-source Windows 11 app: on-device speech recognition with Parakeet Ultra, Cohere or Whisper, EG-1 AI polish on the PC, EnviousMeet Beta (mic and system loopback), Screen Awareness, Self-Learning Dictionary, Snippets, File Transcription and searchable History. 64-bit Intel or AMD.',
  downloads: 'Download EnviousWispr free for Mac (DMG or Homebrew Cask), Windows 11 (installer), or Android (Google Play).',
};

const COMPARISONS: [string, string, string][] = [
  ['best-dictation-apps-for-mac', 'Best dictation apps for Mac', 'Nine Mac dictation apps in 2026, each matched to what you need it for.'],
  ['best-offline-voice-to-text-android', 'Best offline voice to text for Android', 'Four offline Android dictation apps compared side by side on price, privacy, AI polish, and keyboard compatibility.'],
  ['wisprflow-alternatives', 'Wispr Flow alternatives', 'Five free alternatives for Mac, matched to what you would miss, and when to stay with Wispr Flow.'],
  ['wisprflow', 'vs Wispr Flow', 'Free and on-device versus a paid cloud subscription.'],
  ['superwhisper', 'vs Superwhisper', 'Both on-device, with different defaults and model coverage.'],
  ['apple-dictation', 'vs Apple Dictation', 'How EnviousWispr extends the dictation built into macOS.'],
  ['macwhisper', 'vs MacWhisper', 'Dictation and file transcription, with differences in AI cleanup, pricing and export.'],
  ['voiceink', 'vs VoiceInk', 'Two Mac dictation apps, head to head.'],
  ['fluidvoice', 'vs FluidVoice', 'Two Mac dictation apps compared on engines, languages and cleanup.'],
  ['handy', 'vs Handy', 'Two open-source dictation apps compared.'],
  ['hex', 'vs Hex', 'Two free, open-source, on-device dictation apps compared on cleanup, platforms and developer tools.'],
  ['spokenly', 'vs Spokenly', 'Two Mac dictation apps compared.'],
  ['typewhisper', 'vs TypeWhisper', 'Two Mac dictation apps compared on engines and cleanup.'],
  ['vox', 'vs Vox', 'Two Mac dictation apps compared.'],
  ['juno', 'vs Juno', 'Two Mac dictation apps compared.'],
  ['willow-voice', 'vs Willow Voice', 'A free on-device alternative to a cloud-first subscription.'],
  ['openwhispr', 'vs OpenWhispr', 'Two free, open-source dictation apps compared on AI polish, privacy, platforms, and cleanup benchmarks.'],
  ['openwispr', 'vs OpenWispr (Android)', 'Two free, on-device Android dictation apps compared on EG-1 Micro vs Qwen3-0.6B cleanup, Snippets, selection rewrite, and licenses.'],
  ['futo-voice-input', 'vs FUTO Voice Input', 'Offline Android dictation with EG-1 Micro AI polish and Gboard/Samsung Keyboard compatibility versus transcription-only FUTO Voice Input.'],
  ['otter-ai', 'vs Otter.ai', 'Meetings recorded on your Mac with no bot, plus dictation, versus a cloud meeting service.'],
  ['notta', 'vs Notta', 'On-device meeting recording and dictation versus a cloud meeting platform.'],
  ['dragon', 'vs Dragon', 'A modern on-device alternative to legacy desktop dictation.'],
  ['google-docs-voice-typing', 'vs Google Docs voice typing', 'System-wide dictation versus Docs-only voice typing.'],
  ['gboard-voice-typing', 'vs Gboard voice typing', 'Android dictation beside your own keyboard with EG-1 Micro AI polish versus Gboard voice typing.'],
  ['whisper-cpp', 'vs whisper.cpp', 'A finished Mac app versus a command-line library.'],
];

const line = (name: string, path: string, note?: string) => `- [${name}](${SITE}${path})${note ? `: ${note}` : ''}`;
const iso = (d: Date) => d.toISOString().slice(0, 10);

export async function GET() {
  const help = await getCollection('help');
  const posts = await getPublishedPosts();

  const dates = [
    comparisonUpdated,
    cleanupTestUpdated,
    ...catalog.map((e) => e.updated),
    ...help.map((a) => iso(a.data.updated)),
    ...posts.map((p) => iso(p.data.updatedDate ?? p.data.pubDate)),
  ].sort();
  const lastUpdated = dates[dates.length - 1];

  const out: string[] = [
    '# EnviousWispr',
    '',
    `> Free, private voice-to-text for macOS, Windows 11 and Android. Your audio stays on your device. Hold a keybind on Mac or Windows, or tap the floating bubble beside your keyboard on Android, speak, and polished text lands where you type. On Mac, transcription runs on-device with Parakeet Ultra (25 European languages), Cohere Large or Cohere Small (14 languages), or Whisper Large v3 Turbo (99+ languages). Optional AI polish on Mac is led by EG-1 (our own custom dictation model in three sizes, scoring up to 96.8% on our public 1,462-dictation English benchmark at https://enviouswispr.com/benchmarks/), alongside Apple Intelligence, S1-mini, local or hosted Ollama, and OpenAI (ChatGPT Plus or Pro plan or API key), Gemini, and Claude under your own account. On Windows 11 (https://enviouswispr.com/windows/), transcription runs on-device with Parakeet Ultra (25 languages), Cohere Large or Small (14 languages), or Whisper (99+ languages), paired with EG-1, EG-1 Mini, EG-1 Micro, local or hosted Ollama, or cloud AI polish, EnviousMeet Beta (mic and system loopback with Ollama or cloud summaries), File Transcription, Screen Awareness, Live Preview, custom dictionary, snippets, and history. On Android (Google Play: https://play.google.com/store/apps/details?id=com.envi.wispr), transcription runs on-device with Parakeet Ultra (25 European languages) or Cohere Small (14 languages), and AI polish runs on your phone with our EG-1 Micro model (92.4% on our Mac cleanup test; ${androidPaired.englishPct}% English and ${androidPaired.otherLangsPct}% across ${androidPaired.otherLangsCount} other languages in our paired test of the Android models) or S1-mini, plus Self-Learning Dictionary, Contacts import, Snippets, and keep-your-own-keyboard insertion. EnviousMeet, built into the Mac and Windows apps, records calls and in-person meetings with no bot and writes a transcript and AI summary on your device (Mac adds Note Apps export to Obsidian, Notion and Apple Notes, plus speaker labels on File Transcription). EnviousWispr for iPhone is in pre-release development. No account, no subscription. Free download.`,
    '',
    'Maker: Envious Labs LLC (Connecticut, USA). Founder: Saurabh Vaish.',
    'License: Mac, Windows and Android apps are open source under GNU General Public License v3 (GPLv3) on GitHub; EG-1, EG-1 Mini, and EG-1 Micro are Envious Labs\' own free on-device models under the EG-1 Community Model License.',
    'Platform: macOS 14 (Sonoma) or later, Apple Silicon only (https://github.com/saurabhav88/EnviousWispr). Windows app: Windows 11, 64-bit Intel or AMD (https://enviouswispr.com/windows/, source at https://github.com/Envious-Labs-LLC/enviouswispr-windows). Android app: Android 13 or later, 64-bit ARM, 6 GB memory or more (Google Play com.envi.wispr, source at https://github.com/Envious-Labs-LLC/EnviousWispr-Android). Pre-release development: iPhone (internal TestFlight development only; not yet on the App Store).',
    `Last-updated: ${lastUpdated}`,
    '',
    '## Product',
    '',
    line('Homepage', '/', 'Download, core value proposition, and system requirements for Mac, Windows 11 and Android.'),
    line('Local speech to text on Mac', '/speech-to-text-mac/', 'How on-device transcription works on Apple Silicon: models, latency, offline behaviour and limits.'),
    line('Compare to alternatives', '/compare/', 'Side-by-side price, privacy and AI cleanup comparisons, plus the full comparison directory.'),
    line('Cleanup test results', '/benchmarks/', 'Our own test of dictation cleanup models from EnviousWispr and other apps, with scores by skill and language, setup and limits.'),
    '',
    '## Features',
    '',
    ...catalog.map((e) => line(e.name, e.path, e.cardBenefit ?? CATALOG_NOTES[e.slug])),
    '',
    '## Help',
    '',
    line('Help centre', '/help/', 'The full support library, searchable.'),
  ];

  for (const category of HELP_CATEGORIES) {
    const articles = help.filter((a) => a.data.category === category.slug).sort((a, b) => a.data.order - b.data.order);
    if (!articles.length) continue;
    out.push('', `### ${category.label}`, '', line(`${category.label} (category)`, `/help/${category.slug}/`, category.blurb));
    for (const a of articles) out.push(line(a.data.title, `/help/${a.id}/`, a.data.description));
  }

  out.push('', '## Comparisons', '');
  for (const [slug, name, note] of COMPARISONS) out.push(line(name, `/compare/${slug}/`, note));

  out.push('', '## Blog', '', line('Blog', '/blog/', 'All articles, newest first.'));
  for (const topic of BLOG_TOPICS) {
    const inTopic = posts.filter((p) => p.data.topic === topic.id);
    if (!inTopic.length) continue;
    out.push('', `### ${topic.label}`, '');
    for (const p of inTopic) out.push(line(p.data.title, `/blog/${p.id}/`, p.data.description));
  }
  const untopiced = posts.filter((p) => !BLOG_TOPICS.some((t) => t.id === p.data.topic));
  if (untopiced.length) {
    out.push('', '### More articles', '');
    for (const p of untopiced) out.push(line(p.data.title, `/blog/${p.id}/`, p.data.description));
  }

  out.push(
    '',
    '## About',
    '',
    line('Saurabh Vaish, founder', '/authors/saurabh-vaish/'),
    line('Contact', '/contact/'),
    line('Privacy policy', '/privacy-policy/'),
    line('Terms of service', '/terms-of-service/'),
    '- [GitHub (Mac)](https://github.com/saurabhav88/EnviousWispr): Mac app source code, open source under GPLv3.',
    '- [GitHub (Windows)](https://github.com/Envious-Labs-LLC/enviouswispr-windows): Windows app source code, open source under GPLv3.',
    '- [GitHub (Android)](https://github.com/Envious-Labs-LLC/EnviousWispr-Android): Android app source code, open source under GPLv3.',
    '',
  );

  return new Response(out.join('\n'), { headers: { 'Content-Type': 'text/plain; charset=utf-8' } });
}
