---
title: "Dictating Git Commits on macOS: Better Messages, Less Typing"
description: "Why typed commit messages collapse to one-liners, and how speaking the body captures the context your future teammates need."
topic: writing-productivity
pubDate: 2026-03-16
updatedDate: 2026-12-19
tags: ["developer", "git", "workflow", "dictation"]
draft: false
author: "Saurabh Vaish"
keywords:
  - "dictate git commit messages"
  - "voice dictation terminal mac"
  - "better git commit messages"
  - "developer dictation macos"
---

Look back through six months of git history on a busy repository and the pattern is familiar: `"fix bug"`, `"update config"`, `"cleanup"`. Those terse messages rarely happen because the author did sloppy work. They happen because shifting from debugging code to composing two explanatory paragraphs at a terminal prompt feels like awkward friction.

EnviousWispr is a free, open-source (GPLv3) dictation app for Apple Silicon Macs running macOS 14 Sonoma or later, with a separate free Android app. Hold a keybind inside your terminal or editor, explain why you made the change, and release. Speech recognition runs on your Mac, and clean text lands where your cursor sits.

## Why speaking captures the why better than typing

Typing optimizes for fewer keystrokes. Your brain starts editing for brevity before your fingers move, shrinking a thoughtful rationale down to `"refactor auth"`.

Speaking optimizes for explanation. When a teammate asks what changed, you explain it in complete thoughts: what broke, why the old path failed, and what trade-off you picked. Dictating commit context uses that habit while the diff is fresh in your head, without forcing a jump into prose composition.

## Type the subject, dictate the body

You do not need to speak conventional commit syntax aloud. Split the commit into two parts:

1. **Type the header:** Type `git commit` (or enter your subject line in your Git client, such as `feat(auth): add rate limiting to login endpoint`). Typing a short conventional prefix takes two seconds and keeps prefixes exact.
2. **Dictate the body:** Press Return for a blank line, hold your EnviousWispr keybind, and explain the reason for the change in plain speech.

Here is how a spoken commit body cleans up in practice:

**Spoken:**
> "so we were getting hammered by credential stuffing bots um so I added a sliding window counter in Redis with a default of five attempts per minute per IP"

**Pasted:**
> Credential stuffing bots were hammering the login endpoint. Added a sliding window counter in Redis with a default of five attempts per minute per IP.

## Before and after: terse typed commits vs. spoken context

In each pair below, the typed line leaves almost no context six months later, while typing the header and speaking the body records the reasoning in roughly the same time:

**Typed:** `fix tests`
**Header typed + body dictated:**
```
fix(api): correct assertion in user endpoint integration tests

The test compared against a stale fixture that omitted the
email_verified field added in v2.3. Updated the fixture and added an
explicit assertion for the field.
```

**Typed:** `update readme`
**Header typed + body dictated:**
```
docs: rewrite local setup steps for clarity

The previous instructions assumed Homebrew and skipped manual installation.
Documented both paths along with required environment variables.
```

**Typed:** `refactor`
**Header typed + body dictated:**
```
refactor(db): extract connection pooling into dedicated module

Connection pool setup was duplicated across three service files.
Moved configuration to a shared module with explicit pool size and
idle timeout settings. Existing tests pass with no behavior change.
```

## Making terminal dictation accurate on technical terms

Three details keep commit messages clean in Terminal, Ghostty, iTerm2, or editor commit panels:

- **Dictionary and Self-Learning Dictionary:** Turn on the **Tech** pack in **Dictionary** > **Vocabulary Packs** and add project symbol names in **Your Words** (or highlight a misheard term and press **Control Shift W**). When you fix a spelling inside Ghostty, another supported terminal, or a native commit box, the local [Self-Learning Dictionary](/help/self-learning-dictionary/) learns both the spelling and mishearing without network calls. In VS Code, Cursor, Windsurf, or Antigravity IDE, enable **Screen Reader Optimized** mode if you want edits inside editor tabs observed too.
- **Technical formatting:** Deterministic rules format spoken version numbers (`version 2.5.0`), ports (`localhost:3000`), and dashed dates (`2026-09-26`) on your Mac before AI polish runs. See [How to Dictate Version Numbers, Ports and Slash Commands](/blog/dictate-version-numbers-ports-slash-commands-mac/).
- **Remote sessions:** If you commit inside a VM or remote desktop window, [Remote Desktop and VM Paste](/help/dictating-into-remote-desktops-and-virtual-machines/) handles clipboard handoff cleanly.

## Privacy for unreleased work

Commit messages describe internal architecture before code ever ships. Both EnviousWispr speech engines (**Fast / Parakeet Ultra** and **All Languages / Whisper Large v3 Turbo via `transcribe.cpp`**) run on your Mac, and audio never leaves it. Recordings sit in an encrypted backup on your Mac during dictation, and deletion is requested once text is saved; transcripts stay in **History** on your Mac until deleted.

Keep polish local with deterministic cleanup (AI Polish off), **EG-1** (three sizes), **Apple Intelligence** (macOS 26+ with Apple Intelligence enabled; earlier macOS falls back to deterministic cleanup), **S1-mini**, or a **downloaded Ollama model** (unlike Ollama hosted models, which run on Ollama's servers). Opt-in OpenAI, Gemini, or Claude polish sends transcript text directly under your API key.

To apply the same workflow to pull requests, read [How to Dictate Code Reviews and PR Descriptions on Mac](/blog/dictation-for-developers-code-reviews/), [compare dictation tools](/compare/), or [download EnviousWispr free](/#download).
