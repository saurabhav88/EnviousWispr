---
title: "Dictating Git Commits on Mac for Better Context and Less Typing"
description: "Why typed commit messages collapse to one-liners, and how speaking the body captures the context your future teammates need."
topic: writing-productivity
pubDate: 2026-03-16
updatedDate: 2026-12-25
tags: ["developer", "git", "workflow", "dictation"]
keywords:
  - "dictate git commit messages"
  - "voice dictation terminal mac"
  - "better git commit messages"
  - "developer dictation macos"
draft: false
author: "Saurabh Vaish"
---

Open `git log` on any busy repository six months in and you know what you'll find: `"fix bug"`, `"wip"`, `"update config"`. Those one-liners rarely mean anyone wrote sloppy code. They happen because running `git commit -m "..."` after two hours of debugging nudges you toward the shortest string that lets you hit Return.

EnviousWispr, a free Mac dictation app (open source under GPLv3), runs speech recognition on your computer and pastes where your cursor started. Click into your commit editor or GUI commit panel, hold a keybind, and explain in ten seconds why a workaround exists while the diff is still fresh.

## Why typing traps commits in one-liners

Typing a commit body at a terminal prompt feels like extra paperwork after you've already fixed the bug. Talking out loud flips that friction: when a teammate asks why you changed a module, you immediately say what broke, what you tried first, and why you picked the fallback. Speaking the commit body captures that reasoning in roughly the same time it takes to stare at a blank `$EDITOR` screen.

## Type the subject, dictate the body

Keep typing the conventional header so prefix formatting stays exact, and speak the explanation underneath:

1. **Write the subject line.** In Terminal, run `git commit` to open your `$EDITOR` (`vim`, `nano`, or `code --wait`), type your subject on line 1 (such as `fix(audio): fall back to 48 kHz when Bluetooth switches sample rate`), and press Return twice for a blank line. In GUI tools like GitHub Desktop, Tower, or your editor's source control panel, enter the subject box and click into the description field.
2. **Dictate the body.** Hold your EnviousWispr keybind and talk through the Core Audio fallback out loud:

> Core Audio was throwing a format mismatch whenever AirPods switched to hands-free profile mid-session um wait no it happened right on device connect so I added a 48 kilohertz sample rate fallback and logged the original stream rate before reopening the tap

Cleaned commit body:

> Core Audio was throwing a format mismatch whenever AirPods switched to hands-free profile right on device connect. Added a 48 kHz sample-rate fallback and logged the original stream rate before reopening the tap.

## Terse commit logs vs. useful context

Typing the header and speaking the body takes almost no extra effort while saving future blame archaeology:

**Typed:** `fix bug`
**Header typed + body dictated:**
```
fix(api): keep email_verified field in user endpoint fixture

The integration test compared responses against a stale fixture that
omitted email_verified from the v2.3 schema change. Updated the fixture
and added an assertion for the field.
```

**Typed:** `wip`
**Header typed + body dictated:**
```
docs(setup): add manual install steps beside Homebrew

Running the local setup guide assumed Homebrew was already installed.
Added direct download steps and listed the required environment variables
so new contributors can get running without guessing.
```

**Typed:** `update config`
**Header typed + body dictated:**
```
refactor(db): move pool size and idle timeout into shared module

Three services were configuring connection pools separately with slightly
different timeout defaults. Moved the setup into one shared module so
future changes happen in one place.
```

## Making terminal and IDE dictation accurate

- **Dictionary and Quick Add:** Turn on the **Tech** pack under **Dictionary > Vocabulary Packs** and add repo symbols in **Dictionary > Your Words**. Highlighting a readable word and pressing **Control Shift W** opens the **Quick Add** confirmation panel.
- **Self-Learning Dictionary:** Correcting a misheard term right inside a native commit box, Ghostty (or another terminal that shares its text rows the same way), or VS Code, Cursor, Windsurf, or Antigravity IDE (with **Screen Reader Optimized** mode on) lets the local [Self-Learning Dictionary](/help/self-learning-dictionary/) save the fix on your Mac.
- **Built-in formatting rules:** Local formatting rules convert spoken version numbers (`version 2.5.0`), ports (`localhost:3000`), and dashed dates (`2026-09-26`) before AI polish runs. See [How to Dictate Version Numbers, Ports and Slash Commands](/blog/dictate-version-numbers-ports-slash-commands-mac/).

If you commit over SSH or inside a VM, **Restore clipboard after paste** normally restores your Mac clipboard after local pastes while leaving text on your Mac clipboard for recognized remote screens; see [Dictating Into Remote Desktops and Virtual Machines](/help/dictating-into-remote-desktops-and-virtual-machines/) and [Clipboard Preservation](/help/clipboard-preservation/).

## Keeping unreleased code private

All four speech models (**Parakeet Ultra**, **Cohere Large**, **Cohere Small**, and **Whisper**) run on your Mac, so voice audio never leaves your computer, and local playback clips stay in **History** under **App Settings > Recordings** (**Save new dictation audio**; turning it off stops saving new clips while existing clips remain subject to your retention period until they expire or you delete them). Keep transcript text on your Mac too with **Enable AI Polish** off or an on-Mac model (**EG-1** in [three sizes](/blog/meet-the-new-eg-1-three-sizes/), **Apple Intelligence** on macOS 26+, **S1-mini**, or a downloaded **Ollama** model), while opt-in cloud polish (**OpenAI** via ChatGPT Plus/Pro or API key, **Gemini**, **Claude**, or hosted **Ollama**) sends text straight from your Mac to that provider. See [Privacy Overview](/help/privacy-overview/), [AI Polish and Cloud Data](/help/ai-polish-and-cloud-data/), and [Transcript History](/help/transcript-history/).

To bring the same habit to pull requests, read [How to Dictate Code Reviews and PR Descriptions on Mac](/blog/dictation-for-developers-code-reviews/), [compare dictation tools](/compare/), or [download EnviousWispr free](/#download) (Apple Silicon, macOS 14 or later).
