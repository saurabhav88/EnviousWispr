// Deletes old production copies of the website from Cloudflare Pages.
//
// Every publish leaves a copy at its own <hash>.enviouswispr.pages.dev address that keeps
// running its old code with the keys it was published with, so a fix on the live site never
// reaches it (577 such copies on 2026-12-27). Keeps the live copy and the newest KEEP others
// for a quick rollback. Preview copies hold no keys and are left alone.
//
// CLOUDFLARE_API_TOKEN=... CLOUDFLARE_ACCOUNT_ID=... node scripts/prune-deployments.mjs [--keep N] [--dry-run]
import { pathToFileURL } from 'node:url';

const PROJECT = 'enviouswispr';
const KEEP = 5;

export function pickOld(deployments, liveId, keep) {
  // A publish while the pages are read can list the same copy twice.
  // A failed or unfinished publish serves nothing, so it takes no rollback place and stays.
  const production = [
    ...new Map(deployments.map((d) => [d.id, d])).values(),
  ].filter((d) => d.environment === 'production' && d.latest_stage?.name === 'deploy' && d.latest_stage.status === 'success');
  if (!production.some((d) => d.id === liveId)) {
    throw new Error('the live copy is not in the list; nothing was deleted');
  }
  return production
    .filter((d) => d.id !== liveId)
    .sort((a, b) => b.created_on.localeCompare(a.created_on))
    .slice(keep);
}

async function api(path, method = 'GET') {
  const { CLOUDFLARE_API_TOKEN: token, CLOUDFLARE_ACCOUNT_ID: account } = process.env;
  const base = `https://api.cloudflare.com/client/v4/accounts/${account}/pages/projects/${PROJECT}`;
  const response = await fetch(base + path, {
    method,
    headers: { Authorization: `Bearer ${token}` },
    signal: AbortSignal.timeout(30_000),
  });
  const body = await response.json();
  if (!body.success) {
    throw new Error(`${method} ${path}: ${response.status} ${JSON.stringify(body.errors)}`);
  }
  return body.result;
}

async function main(args) {
  const keepAt = args.indexOf('--keep');
  const keep = keepAt === -1 ? KEEP : Number(args[keepAt + 1]);
  if (!Number.isInteger(keep) || keep < 0) throw new Error('--keep needs a whole number');

  const live = (await api('')).canonical_deployment;
  if (!live) throw new Error('Cloudflare named no live copy; nothing was deleted');
  const all = [];
  for (let page = 1; ; page += 1) {
    const rows = await api(`/deployments?per_page=25&page=${page}`);
    if (rows.length === 0) break;
    all.push(...rows);
  }

  const old = pickOld(all, live.id, keep);
  console.log(`${all.length} copies; live ${live.url}; keep ${keep} more; ${old.length} to delete`);
  if (args.includes('--dry-run')) return;

  const queue = [...old];
  let deleted = 0;
  const worker = async () => {
    for (let d = queue.shift(); d; d = queue.shift()) {
      // A rollback during the run can make a queued copy the live one.
      if ((await api('')).canonical_deployment?.id !== live.id) {
        throw new Error('the live copy changed during the cleanup; stopped');
      }
      await api(`/deployments/${d.id}`, 'DELETE');
      deleted += 1;
      if (deleted % 50 === 0) console.log(`deleted ${deleted}`);
    }
  };
  await Promise.all([worker(), worker(), worker(), worker()]);
  console.log(`Deleted ${deleted} old copies.`);
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) await main(process.argv.slice(2));
