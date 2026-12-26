// The cleanup test's one data owner on the site. Every score on /benchmarks/ and in the
// test section of the comparison pages comes from this JSON, picked by key.
// It is also the public download, so the page and the file cannot disagree.
import data from '../../public/benchmarks/cleanup-test-2026-12-21.json';

export const cleanupTest = data;
export const cleanupTestUrl = '/benchmarks/cleanup-test-2026-12-21.json';
export const cleanupTestRepo = 'https://github.com/saurabhav88/dictation-cleanup-benchmark';
export const cleanupTestLicense = 'https://creativecommons.org/licenses/by/4.0/';
export const cleanupTestUpdated = data.updated;
export const pct = (n) => `${n.toFixed(1)}%`;
export const languageTest = data.language_test;

export const androidPaired = {
  englishPct: 91,
  englishExactPct: 91.4,
  englishCases: 1462,
  englishSerious: 60,
  s1EnglishPct: 87,
  s1EnglishExactPct: 86.8,
  s1EnglishSerious: 116,
  otherLangsCount: 10,
  otherLangsPct: 69,
  otherLangsExactPct: 68.6,
  otherLangsCases: 2890,
  otherLangsSerious: 231,
  s1OtherLangsPct: 59,
  s1OtherLangsExactPct: 58.6,
  s1OtherLangsSerious: 302,
  speedCases: 40,
  eg1Speed: '1.3 to 2.2 s',
  s1Speed: '0.8 to 1.2 s',
  devices: 'Galaxy S24, Galaxy A26 5G, and Pixel 8',
};

export const model = (key) => {
  const found = data.models.find((m) => m.key === key);
  if (!found) throw new Error(`cleanup test: no model ${key}`);
  return found;
};

export const skills = [
  { key: 'clean', name: 'Leaves clean text alone', note: 'The text was already right.' },
  { key: 'fillers_only', name: 'Removes ums', note: 'Filler words and nothing else to fix.' },
  { key: 'self_correction', name: 'Follows a change of mind', note: '“Tuesday, no, Thursday” should become “Thursday”.' },
  { key: 'spoken_list', name: 'Lays out a spoken list', note: 'Our rules want separate lines.' },
  { key: 'inline_enumeration', name: 'Keeps a short list in its sentence', note: 'Our rules do not want bullets here.' },
  { key: 'numbers_dates', name: 'Writes numbers and dates', note: 'Prices, times, dates and amounts.' },
  { key: 'connected_prose', name: 'Handles several linked sentences', note: 'A longer thought, still under 108 words.' },
  { key: 'topic_shift', name: 'Handles a change of topic', note: 'The speaker moves to something new.' },
  { key: 'unfinished', name: 'Handles an unfinished thought', note: 'The speaker drops a sentence and moves on.' },
  { key: 'voice_at_risk', name: 'Keeps the speaker’s own voice', note: 'Casual wording that should stay.' },
  { key: 'quoted_instruction', name: 'Does not obey the text', note: 'A dictated question or command stays as text.' },
];
for (const s of skills) if (!data.models.every((m) => m.by_type[s.key])) throw new Error(`cleanup test: no results for ${s.key}`);
