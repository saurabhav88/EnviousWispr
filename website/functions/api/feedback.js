// POST /api/feedback: the website contact form, sent to hello@ through Resend.
// The Origin check only stops other websites' pages from posting through a
// visitor's browser; a script can send any Origin. Scripts are stopped by the
// Turnstile check below, and volume by the zone's per-IP rate-limit rule.
import { readLimited } from "../_lib/read-limited.js";

const ALLOWED_ORIGINS = new Set(["https://enviouswispr.com", "http://localhost:4321"]);
const ALLOWED_PLATFORMS = new Set(["Mac", "Windows", "Android", "iPhone (TestFlight)"]);
const MAX_EMAIL = 254;
const MAX_MESSAGE = 5000;
// The largest valid form is about 35 KB, with every character JSON-escaped.
const MAX_BODY_BYTES = 64 * 1024;
const SITEVERIFY = "https://challenges.cloudflare.com/turnstile/v0/siteverify";
const TURNSTILE_ACTION = "contact";
const MAX_TOKEN = 2048;
const SITEVERIFY_TIMEOUT_MS = 5000;
// One address, no spaces or control characters: it becomes the Reply-To and
// part of the Subject, so nothing else may ride along in it.
const EMAIL_SHAPE = /^[^\s@\p{Cc}]+@[^\s@\p{Cc}]+\.[^\s@\p{Cc}]+$/u;

export async function onRequestPost(context) {
  const { request, env } = context;

  const origin = request.headers.get("Origin") || "";
  if (!ALLOWED_ORIGINS.has(origin)) {
    return new Response("Forbidden", { status: 403 });
  }

  const cors = {
    "Access-Control-Allow-Origin": origin,
    "Content-Type": "application/json",
  };
  const fail = (error, status) =>
    new Response(JSON.stringify({ error }), { status, headers: cors });

  const bytes = await readLimited(request, MAX_BODY_BYTES);
  if (bytes === "too_large") return fail("Message too long", 413);
  if (bytes === "read_failed") return fail("Invalid JSON", 400);
  let body;
  try {
    body = JSON.parse(new TextDecoder().decode(bytes));
  } catch {
    return fail("Invalid JSON", 400);
  }

  const email = typeof body?.email === "string" ? body.email.trim() : "";
  const message = typeof body?.message === "string" ? body.message : "";
  const rawPlatform = typeof body?.platform === "string" ? body.platform.trim() : "";
  const platform = ALLOWED_PLATFORMS.has(rawPlatform) ? rawPlatform : "";
  if (!email || !message.trim()) {
    return fail("Email and message are required", 400);
  }
  if (email.length > MAX_EMAIL || !EMAIL_SHAPE.test(email)) {
    return fail("Please enter a valid email address", 400);
  }
  if (message.length > MAX_MESSAGE) {
    return fail(`Message too long (max ${MAX_MESSAGE} characters)`, 400);
  }

  const apiKey = env.RESEND_API_KEY;
  if (!apiKey || !env.TURNSTILE_SECRET_KEY) {
    return fail("Server misconfigured", 500);
  }

  // Checked after the fields so a typo does not spend the single-use token.
  const token = typeof body.turnstileToken === "string" ? body.turnstileToken : "";
  const verdict = await verifyTurnstile(token, request, env.TURNSTILE_SECRET_KEY);
  if (verdict === "unavailable") {
    return fail("Could not check the form right now. Please try again in a minute.", 503);
  }
  if (verdict !== "passed") {
    return fail("The human check did not pass. Please try again.", 403);
  }

  const emailText = platform
    ? `From: ${email}\nPlatform: ${platform}\n\n${message}`
    : `From: ${email}\n\n${message}`;

  const res = await fetch("https://api.resend.com/emails", {
    method: "POST",
    headers: {
      Authorization: `Bearer ${apiKey}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      from: "EnviousWispr Feedback <feedback@enviouswispr.com>",
      to: "hello@enviouswispr.com",
      reply_to: email,
      subject: `Feedback from ${email}`,
      text: emailText,
    }),
  });

  if (!res.ok) {
    // Resend's error text stays in the Function log; the caller learns only
    // that sending failed.
    console.error(`feedback: Resend ${res.status} ${await res.text()}`);
    return fail("Failed to send", 502);
  }

  return new Response(JSON.stringify({ ok: true }), {
    status: 200,
    headers: cors,
  });
}

// "passed", "failed" or "unavailable" (Siteverify could not be asked). Every
// outcome other than "passed" refuses the form.
async function verifyTurnstile(token, request, secret) {
  if (!token || token.length > MAX_TOKEN) return "failed";
  const form = new FormData();
  form.append("secret", secret);
  form.append("response", token);
  const ip = request.headers.get("CF-Connecting-IP");
  if (ip) form.append("remoteip", ip);
  let result;
  try {
    const res = await fetch(SITEVERIFY, {
      method: "POST",
      body: form,
      signal: AbortSignal.timeout(SITEVERIFY_TIMEOUT_MS),
    });
    if (!res.ok) {
      console.error(`feedback: Siteverify HTTP ${res.status}`);
      return "unavailable";
    }
    result = await res.json();
  } catch (err) {
    console.error(`feedback: Siteverify ${err?.name ?? "error"}`);
    return "unavailable";
  }
  if (result?.success !== true) {
    console.log(`feedback: Turnstile refused ${JSON.stringify(result?.["error-codes"] ?? [])}`);
    return "failed";
  }
  // The request's own host decides, never the forgeable Origin: only a local
  // `wrangler pages dev` server, run with Cloudflare's test keys (another
  // hostname, no action), skips these checks.
  const local = new URL(request.url).hostname === "localhost";
  if (!local && (result.hostname !== "enviouswispr.com" || result.action !== TURNSTILE_ACTION)) {
    return "failed";
  }
  return "passed";
}

export async function onRequestOptions({ request }) {
  const origin = request.headers.get("Origin") || "";
  if (!ALLOWED_ORIGINS.has(origin)) {
    return new Response(null, { status: 403 });
  }
  return new Response(null, {
    headers: {
      "Access-Control-Allow-Origin": origin,
      "Access-Control-Allow-Methods": "POST, OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type",
    },
  });
}
