// POST /api/app/help-check (#3275): the app's in-app help check. Logic, contract and
// privacy rules live in ../../_lib/help-check.js; this only reads the request.
import { MAX_BODY_BYTES, countLine, runHelpCheck, sendFeedback } from "../../_lib/help-check.js";
import { readLimited } from "../../_lib/read-limited.js";

const json = (body, status) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } });

// The Cloudflare rate-limit rule that protects this paid route covers only the
// enviouswispr.com zone. The same Function also answers on enviouswispr.pages.dev and
// every preview address, so those hosts are refused here. `request.url` holds the host
// Cloudflare routed, not a header the caller picks. localhost is `wrangler pages dev`.
const ALLOWED_HOSTS = new Set(["enviouswispr.com", "localhost"]);

async function check(request, env, deps) {
  if (!ALLOWED_HOSTS.has(new URL(request.url).hostname)) return [sendFeedback("disabled"), 403];
  const type = request.headers.get("Content-Type") || "";
  if (!/^application\/json\b/i.test(type)) return [sendFeedback("invalid_request"), 415];
  if (Number(request.headers.get("Content-Length")) > MAX_BODY_BYTES) return [sendFeedback("too_large"), 413];
  const bytes = await readLimited(request, MAX_BODY_BYTES);
  if (bytes === "too_large") return [sendFeedback("too_large"), 413];
  if (bytes === "read_failed") return [sendFeedback("invalid_request"), 400];
  let body;
  try {
    body = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
  } catch {
    return [sendFeedback("invalid_request"), 400];
  }
  return [await runHelpCheck(body, env, deps), 200];
}

export async function handleHelpCheck(request, env, deps) {
  const [result, status] = await check(request, env, deps);
  console.log(countLine(result));
  return json(result, status);
}

export function onRequestPost({ request, env }) {
  return handleHelpCheck(request, env);
}
