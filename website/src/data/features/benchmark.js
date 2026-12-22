// AI Polished Dictation page evidence (#2816, new run #5561). Every number
// comes from the December 21, 2026 JSON, picked by model key, never by position.
// The August 2026 archive stays unchanged at /features/benchmark-record.json.
import data from './english-polish-benchmark-2026-12-21.json';

export const benchmark = data;

const score = (category, key) => {
  const row = data.rows.find((r) => r.category === category);
  const i = data.models.findIndex((m) => m.key === key);
  if (!row || i < 0) throw new Error(`benchmark: no result for ${key} in ${category}`);
  return `${row.values[i][0].toFixed(1)}%`;
};

export const highlights = [
  { label: 'EG-1 overall', value: score('Overall', 'eg1'), note: `Highest Fluid pass rate: ${score('Overall', 'ripple')} (Ripple)` },
  { label: 'EG-1 changes of mind', value: score('Self-correction', 'eg1'), note: `Highest Fluid pass rate: ${score('Self-correction', 'splash')} (Splash)` },
  { label: 'EG-1 spoken lists', value: score('Spoken list', 'eg1'), note: `Highest Fluid pass rate: ${score('Spoken list', 'ripple')} (Ripple)` },
];

export const speedCards = data.speed.map((s) => ({ key: s.key, name: s.name, median: s.median, p95: `${s.p95.toLocaleString('en-US')} ms at p95` }));

export const runDate = 'December 2026';
export const provenanceLine = ['Our own test · 1,462 short English texts · Speed on an M1 Mac with 8 GB', 'EG-1 scores from November 2026 · FluidVoice 1.6.15 run on December 21, 2026'];
export const benchmarkResultsUrl = '/benchmarks/fluidvoice-2026-12-21.json';
export const archiveRecordUrl = '/features/benchmark-record.json';
