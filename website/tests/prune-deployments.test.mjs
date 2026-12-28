import assert from 'node:assert/strict';
import { test } from 'node:test';
import { pickOld } from '../scripts/prune-deployments.mjs';

const copy = (id, day, environment = 'production', status = 'success') => ({
  id,
  environment,
  created_on: `2026-12-${day}T00:00:00Z`,
  latest_stage: { name: 'deploy', status },
});

test('only old production copies are picked: never the live copy, the newest ones or a preview', () => {
  // `live` is older than the kept copies, as it is after a rollback.
  const all = [copy('a', '01'), copy('live', '02'), copy('p', '01', 'preview'), copy('b', '03'), copy('c', '04'), copy('f', '05', 'production', 'failure')];
  const ids = (keep) => pickOld(all, 'live', keep).map((d) => d.id);
  assert.deepEqual(ids(2), ['a']);
  assert.deepEqual(ids(0), ['c', 'b', 'a']);
  assert.deepEqual(pickOld([...all, copy('c', '04')], 'live', 2).map((d) => d.id), ['a']);
});

test('nothing is picked when the live copy is not in the list', () => {
  assert.throws(() => pickOld([copy('a', '01')], 'live', 0), /nothing was deleted/);
});
