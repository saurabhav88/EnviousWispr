# EnviousWispr Design Book

The single source for how the macOS app looks. Every Claude or Codex session looks here, through the lookup under "How to use this book", before it designs, builds or changes any app screen, card, control, icon or animation.

- **Scope:** the macOS app (Settings window, onboarding, the recording pill and its notices). The website is not covered yet (#4508). Marketing visuals follow `.claude/skills/brand-guide/SKILL.md`.
- **Authority:** the values block below is the only place token values are edited. `scripts/design/generate-tokens.py` writes `Sources/EnviousWisprAppKit/Views/Design/DesignTokens.generated.swift` from it. Never edit the generated file. `DesignTokensSyncTests` fails when the two disagree. When adding a color, font, layout or motion token, also add it to the matching `compiled*` table in `DesignTokensSyncTests.swift`.
- **The look is approved.** It came out of many founder review rounds. Reuse it. Do not redesign, "improve" or restyle a part while building a feature. A visible change needs the founder's approval as its own change.

## How to use this book

**Start with the lookup, not with this file:** `python3 scripts/design/ui.py` prints the rules, parts and screens on one page. `python3 scripts/design/ui.py <words or an exact name>` finds a screen, part, setting, token or on-screen text, and gives its Swift file and line, its picture (and whether the picture may be old), the parts it uses, its tests and the founder decisions about it. It reads this book, the atlas, the Settings Map and the code each time, so change those, never the script's output. Read a section here when the lookup points to it.

0. **See it before you build it.** Before you build, describe or mock up any screen, open the screen atlas in `design/atlas/` (`README.md`, `inventory.md`, `index.html`). It has a picture of every Settings page and tab, the three recording pill designs in their states, one picture per kind of pill notice, the logos as files, a starter page, and copy-ready HTML parts on these tokens. Its README lists what it does not show yet. Copy from it instead of drawing EnviousWispr from scratch.
1. **Pick a part from "Approved parts".** If a part exists for the job, use it. Never build a second card, banner, button, row or badge.
2. **Use tokens, never raw values.** Colors, fonts and layout sizes come from the tokens below. `DesignLiteralRatchetTests` rejects new hand-typed corner sizes, font sizes and color literals.
3. **If nothing fits, stop and ask.** Do not invent a new part, color or size. Propose it to the founder with a mockup that uses these tokens.
4. **Both appearances, always.** Every color has a light and a dark value. Check every new screen in light and dark.

## Values

Edit values only here, then run `python3 scripts/design/generate-tokens.py`. Colors are sRGB RGBA decimal arrays `[r, g, b, a]` with a `light` and a `dark` value, resolved at draw time through `Color.stDynamic` so a theme switch re-colors every window. Fonts are SF Pro (system) with `size`, optional `weight` and optional `design`. Layout values, including the `DesignRadius` and `DesignSpacing` scales, are points (`CGFloat`). Motion entries are an ease curve and a duration in seconds. `reasons` holds recorded founder reasons that the generator repeats as comments.

```json design-tokens
{
  "reasons": {
    "colors": [
      "Settings palette: Each token pairs the exact light value shipped before #1047 with a dark night-comfort value (low-chroma surfaces, off-white text, desaturated lavender accent, muted semantics). Consumers read these statics unchanged, so the whole window adapts when `NSApp.appearance` flips.",
      "Onboarding palette: #1047: each token pairs the exact pre-dark light value with a dark night-comfort value via `Color.stDynamic`. `obRainbow` is the brand signature and stays vivid in both modes. `obButtonFill` / `obKeycapTop` are new role tokens (see note below) that resolve a light/dark conflict: `obTextPrimary` was doubling as both heading text AND a primary-button background with white text — inverting it would make that white text vanish on dark, so the button-fill role is now its own token.",
      "Text contrast: #4804 (founder 2026-12-13) moved the quiet, accent link, status and setup text colors along their own hue until each reaches at least 4.6:1 on every surface it sits on, so small text meets WCAG AA (4.5:1)."
    ],
    "fonts": [
      "One small type scale, four roles, used across every Settings page: stSectionHeader — the small uppercased eyebrow above a card/group. stRowTitle — the lead line of a row (control name, engine name). stBody — descriptions + explainer paragraphs (the reading copy). stHelper — captions, hints, status, footnotes (the quiet microcopy). Hierarchy comes from SIZE + WEIGHT, not colour: titles and body share the near-white primary colour so a page never has a bright paragraph shouting over a dim title. Only stHelper steps down to a quieter colour.",
      "14pt is the FLOOR for every piece of Settings text — nothing renders smaller (founder directive 2026-07-03). Hierarchy is built UP from 14 with weight and the title size bump, never down with a smaller size."
    ]
  },
  "colors": {
    "Color.stPageBg": {
      "light": [0.973, 0.961, 1.0, 1], "dark": [0.075, 0.063, 0.098, 1],
      "group": "Settings surfaces", "usage": "Settings page background (#f8f5ff / #131019)."
    },
    "Color.stSectionBg": {
      "light": [1, 1, 1, 1], "dark": [0.125, 0.106, 0.169, 1],
      "group": "Settings surfaces", "usage": "Card surface (#ffffff / #201b2b)."
    },
    "Color.stSidebarBg": {
      "light": [0.910, 0.886, 0.961, 1], "dark": [0.102, 0.086, 0.137, 1],
      "group": "Settings surfaces", "usage": "Sidebar card (#e8e2f5 / #1a1623)."
    },
    "Color.stWindowBg": {
      "light": [0.867, 0.835, 0.933, 1], "dark": [0.051, 0.043, 0.071, 1],
      "group": "Settings surfaces", "usage": "Window canvas (#ddd5ee / #0d0b12).",
      "note": "The window canvas BEHIND the two floating frame cards (sidebar + content). Deliberately darker than every card surface so both panels read as raised, uniformly-inset cards on a common ground (founder, 2026-07-03: sidebar and content as two equal, equally-spaced bordered cards)."
    },
    "Color.stSunlitCanvasShade": {
      "light": [0.663, 0.58, 0.839, 1], "dark": [0.051, 0.043, 0.071, 1],
      "group": "Sunlit", "usage": "Sunlit canvas shade between the window cards (#a994d6). Light only: dark draws each site's own fill.",
      "note": "#5452 (founder 2026-12-17): light mode is Sunlit, the website's lavender wall with still rosy-peach sunrise rays (mock v2 after the Skydive review). The four stSunlit wall colors paint the backdrop pictures through scripts/design/generate-sunlit-art.py; the shade colors are also the plain lavender drawn when Reduce transparency or Increase contrast is on. Dark values repeat today's dark surfaces and are never drawn."
    },
    "Color.stSunlitCanvasSun": {
      "light": [0.953, 0.78, 0.745, 1], "dark": [0.051, 0.043, 0.071, 1],
      "group": "Sunlit", "usage": "Sunlit canvas sunlight (#f3c7be)."
    },
    "Color.stSunlitPageShade": {
      "light": [0.863, 0.835, 0.941, 1], "dark": [0.075, 0.063, 0.098, 1],
      "group": "Sunlit", "usage": "Sunlit page shade under pages, the sidebar, sheets and pop-ups (#dcd5f0)."
    },
    "Color.stSunlitPageSun": {
      "light": [0.988, 0.855, 0.824, 1], "dark": [0.075, 0.063, 0.098, 1],
      "group": "Sunlit", "usage": "Sunlit page sunlight (#fcdad2)."
    },
    "Color.stFrostedCardBg": {
      "light": [1, 0.984, 0.992, 0.71], "dark": [0.125, 0.106, 0.169, 1],
      "group": "Sunlit", "usage": "A card on a Sunlit backdrop: frosted, 71% (#fffbfd at 71%). Drawn through SunlitCardStyle, never on a surface that floats over other apps.",
      "note": "Dark is never drawn (SunlitCardStyle returns the site's own fill in dark); it repeats stSectionBg dark because every color needs a pair."
    },
    "Color.stSunlitCardPlain": {
      "light": [0.96, 0.941, 0.977, 1], "dark": [0.125, 0.106, 0.169, 1],
      "group": "Sunlit", "usage": "The ground under a selected choice's tint in the plain look (SunlitSelectedFill): stFrostedCardBg composited over stSunlitPageShade (#f5f0f9)."
    },
    "Color.pillSunlitShade": {
      "light": [0.973, 0.961, 0.996, 1], "dark": [0.078, 0.078, 0.11, 1],
      "group": "Sunlit", "usage": "Escape-recovery and learned-word pill fill, lavender end of its sunrise gradient (#f8f5fe). Dark is the pill's dark fill.",
      "note": "Opaque, and light enough that every light countdown color keeps 3:1 (EscapeRecoveryPillLayoutTests measures both ends)."
    },
    "Color.pillSunlitSun": {
      "light": [0.996, 0.957, 0.937, 1], "dark": [0.078, 0.078, 0.11, 1],
      "group": "Sunlit", "usage": "The pill gradient's peach end, top right (#fef4ef). Dark is the pill's dark fill."
    },
    "Color.stTextPrimary": {
      "light": [0.059, 0.039, 0.102, 1], "dark": [0.925, 0.914, 0.957, 1],
      "group": "Settings text", "usage": "Titles, labels and reading copy (#0f0a1a / #ece9f4).",
      "note": "Primary is the reading-copy colour: near-black in light, near-white in dark. The dark value is capped below pure white (~92%) to limit halation on the night-comfort surfaces while staying markedly crisper than the secondary grey."
    },
    "Color.stTextSecondary": {
      "light": [0.290, 0.239, 0.376, 1], "dark": [0.667, 0.635, 0.749, 1],
      "group": "Settings text", "usage": "Secondary text (#4a3d60 / #aaa2bf)."
    },
    "Color.stTextTertiary": {
      "light": [0.378, 0.331, 0.473, 1], "dark": [0.574, 0.549, 0.645, 1],
      "group": "Settings text", "usage": "Quiet text and disabled labels (#605479 / #928ca4)."
    },
    "Color.stGraphicQuiet": {
      "light": [0.420, 0.369, 0.525, 1], "dark": [0.478, 0.447, 0.565, 1],
      "group": "Settings text", "usage": "Quiet grey for bars in graphics, never text: History playback bars not yet played, the memory-in-use bar and its legend dot on model size cards (#6b5e86 / #7a7290).",
      "note": "Keeps the pre-#4804 quiet grey for bars drawn next to stAccent or stWarning bars, so the two stay easy to tell apart after stTextTertiary was raised for text contrast."
    },
    "Color.stGraphicWarning": {
      "light": [0.800, 0.439, 0.0, 1], "dark": [0.902, 0.718, 0.400, 1],
      "group": "Settings status", "usage": "Warning orange for bars and dots in graphics, never text: the warned size bar and its legend dot on model size cards (#cc7000 / #e6b766).",
      "note": "Keeps the pre-#4804 warning orange where it is drawn beside an stGraphicQuiet bar, so the two stay easy to tell apart after stWarning was darkened for text contrast."
    },
    "Color.stTextBody": {
      "light": [0.200, 0.176, 0.278, 1], "dark": [0.835, 0.820, 0.886, 1],
      "group": "Settings text", "usage": "Descriptions (#332d47 / #d5d1e2).",
      "note": "Reading-copy body: a \"whiter grey\" — clearly brighter than the secondary grey (which the founder disliked), sitting just under the near-white primary of labels/titles so descriptions read calm but not dim (#1296 pass)."
    },
    "Color.stAccent": {
      "light": [0.423, 0.132, 0.92, 1], "dark": [0.655, 0.545, 0.980, 1],
      "group": "Settings accent", "usage": "Brand purple for TEXT and OUTLINES only (#6c22eb / #a78bfa). Light is one step deeper than the brand #7c3aed so link text passes 4.5:1 (#4804)."
    },
    "Color.stAccentLight": {
      "light": [0.486, 0.227, 0.929, 0.09], "dark": [0.655, 0.545, 0.980, 0.16],
      "group": "Settings accent", "usage": "Faint accent wash behind outlined controls and badges."
    },
    "Color.stAccentSolid": {
      "light": [0.486, 0.227, 0.929, 1], "dark": [0.545, 0.275, 0.941, 1],
      "group": "Settings accent", "usage": "FILLED selected surfaces that carry white text (#7c3aed / #8b46f0).",
      "note": "Solid brand purple for FILLED selected surfaces that carry white text/glyphs (segmented pills, filled check badges). Stays the darker brand #7c3aed in BOTH modes — the desaturated lavender `stAccent` is for text/outlines only; as a fill under white it reads washed-out (founder, 2026-07-03). Dark mode lifts it a hair (#8b46f0) so the pill still pops on the night surface."
    },
    "Color.stAccentSolidHover": {
      "light": [0.427, 0.157, 0.851, 1], "dark": [0.459, 0.208, 0.878, 1],
      "group": "Settings accent", "usage": "A filled button's fill while the pointer is on it (#6d28d9 / #7535e0).",
      "note": "One step darker than `stAccentSolid` in both modes, so the white label keeps 7.1:1 (light) and 6.3:1 (dark). The old hover fill was the lavender `stAccent`, which gave the white label 2.7:1 in dark and no visible change in light (founder approved the darker hover, #4906)."
    },
    "Color.stToggleOn": {
      "light": [0.0, 0.639, 0.400, 1], "dark": [0.361, 0.788, 0.604, 1],
      "group": "Settings toggle", "usage": "Switch track when on (#00a366 / #5cc99a)."
    },
    "Color.stToggleOff": {
      "light": [0.608, 0.557, 0.722, 1], "dark": [0.290, 0.263, 0.376, 1],
      "group": "Settings toggle", "usage": "Switch track when off (#9b8eb8 / #4a4360)."
    },
    "Color.stSuccess": {
      "light": [0.0, 0.407, 0.255, 1], "dark": [0.361, 0.788, 0.604, 1],
      "group": "Settings status", "usage": "Success. Status (semantic — use these, not raw .red/.green/.orange) (#006841 / #5cc99a)."
    },
    "Color.stWarning": {
      "light": [0.534, 0.293, 0.0, 1], "dark": [0.902, 0.718, 0.400, 1],
      "group": "Settings status", "usage": "Warning (#884b00 / #e6b766)."
    },
    "Color.stWarningSoft": {
      "light": [0.800, 0.439, 0.0, 0.10], "dark": [0.902, 0.718, 0.400, 0.14],
      "group": "Settings status", "usage": "Warning wash behind warning notices."
    },
    "Color.stError": {
      "light": [0.645, 0.192, 0.145, 1], "dark": [0.937, 0.486, 0.537, 1],
      "group": "Settings status", "usage": "Error and destructive actions (#a43125 / #ef7c89)."
    },
    "Color.stSpeaker1": {
      "light": [0.184, 0.435, 0.816, 1], "dark": [0.435, 0.659, 0.969, 1],
      "group": "Speakers", "usage": "Speaker 1 (blue): turn name and bar (#2f6fd0 / #6fa8f7).", "note": "Six speaker colors (founder, #4611, 2026-11-16): a turn's name and the thin bar beside its words. Speakers take them in order of first appearance; a seventh reuses the first. Not status colors: never use them for success, warning or error."
    },
    "Color.stSpeaker2": {
      "light": [0.69, 0.471, 0.0, 1], "dark": [0.914, 0.71, 0.306, 1],
      "group": "Speakers", "usage": "Speaker 2 (amber): turn name and bar (#b07800 / #e9b54e)."
    },
    "Color.stSpeaker3": {
      "light": [0.055, 0.561, 0.502, 1], "dark": [0.271, 0.804, 0.733, 1],
      "group": "Speakers", "usage": "Speaker 3 (teal): turn name and bar (#0e8f80 / #45cdbb)."
    },
    "Color.stSpeaker4": {
      "light": [0.761, 0.235, 0.51, 1], "dark": [0.949, 0.49, 0.718, 1],
      "group": "Speakers", "usage": "Speaker 4 (pink): turn name and bar (#c23c82 / #f27db7)."
    },
    "Color.stSpeaker5": {
      "light": [0.784, 0.353, 0.118, 1], "dark": [0.949, 0.604, 0.392, 1],
      "group": "Speakers", "usage": "Speaker 5 (coral): turn name and bar (#c85a1e / #f29a64)."
    },
    "Color.stSpeaker6": {
      "light": [0.357, 0.294, 0.839, 1], "dark": [0.663, 0.608, 0.98, 1],
      "group": "Speakers", "usage": "Speaker 6 (indigo): turn name and bar (#5b4bd6 / #a99bfa)."
    },
    "Color.pillAccent": {
      "light": [0.420, 0.169, 0.800, 1], "dark": [0.769, 0.659, 1.0, 1],
      "group": "Overlay pills", "usage": "The learned-word pill's icon glyph and Undo word (#6b2bcc / #c4a8ff).",
      "note": "Brand purple for TEXT and GLYPHS on a floating pill, tuned to read on the opaque `PillPalette` fills in both appearances (founder #4675: layout from the approved mock, colors from this book). Not the settings accent: the pill sits on its own opaque ground, and the dark value is lighter so the small Undo word keeps its contrast."
    },
    "Color.pillAccentWash": {
      "light": [0.486, 0.227, 0.929, 0.10], "dark": [0.545, 0.361, 0.929, 0.30],
      "group": "Overlay pills", "usage": "The wash behind the learned-word pill's icon disc and Undo button.",
      "note": "A translucent wash over the pill's own opaque fill, so the composited color is the same wherever the pill floats."
    },
    "Color.pillSecondaryText": {
      "light": [0, 0, 0, 0.55], "dark": [1, 1, 1, 0.62],
      "group": "Overlay pills", "usage": "The quieter second line of a pill and its icon-less buttons, such as the learned-word pill's subtitle and ×.",
      "note": "Black or white at a fixed opacity over the pill's own opaque fill (`PillPalette`), so it reads as the pill's text one step quieter in either appearance."
    },
    "Color.pillQuietHover": {
      "light": [0, 0, 0, 0.08], "dark": [1, 1, 1, 0.14],
      "group": "Overlay pills", "usage": "The hover fill of a quiet round pill button such as the learned-word pill's ×.",
      "note": "A translucent fill over the pill's own opaque ground, so the composited color is the same wherever the pill floats."
    },
    "Color.pillClockText": {
      "light": [1, 1, 1, 0.80], "dark": [1, 1, 1, 0.80],
      "group": "Overlay pills", "usage": "The Capsule recording pill's clock.",
      "note": "#5354 Tune-up (approved Focus board): white at 80 %, so the clock reads one step quieter than the lips. The same in both appearances because the Capsule is always dark."
    },
    "Color.pillCapsuleEdge": {
      "light": [1, 1, 1, 0.14], "dark": [1, 1, 1, 0.14],
      "group": "Overlay pills", "usage": "The Capsule recording pill's 0.75 pt edge line.",
      "note": "#5354 Tune-up: replaces the rainbow line under the Capsule recording pill. Always dark, so one value."
    },
    "Color.pillCapsuleHighlight": {
      "light": [1, 1, 1, 0.06], "dark": [1, 1, 1, 0.06],
      "group": "Overlay pills", "usage": "The Capsule recording pill's 1 pt inner top highlight.",
      "note": "#5354 Tune-up: a faint light along the top inside edge, so the dark pill reads as a raised object on any background."
    },
    "Color.stInputBg": {
      "light": [0.965, 0.957, 0.984, 1], "dark": [0.165, 0.145, 0.212, 1],
      "group": "Settings controls", "usage": "Every field, picker box and segmented track (#f6f4fb / #2a2536).",
      "note": "One fill for all of them, so a control reads the same wherever it sits. The dark value is the mockup's purple-grey (#2a2536, the card lifted 7% toward lavender), replacing the near-black boxes (founder, 2026-10-03: \"I want these color boxes. I don't like the black\"). The border below keeps a typable field obvious (founder, 2026-09-10: \"the top box isn't obvious it's editable\")."
    },
    "Color.stInputBorder": {
      "light": [0.541, 0.169, 0.886, 0.20], "dark": [0.722, 0.667, 0.839, 0.30],
      "group": "Settings controls", "usage": "Border of typable fields and picker boxes."
    },
    "Color.stDivider": {
      "light": [0.541, 0.169, 0.886, 0.08], "dark": [0.722, 0.667, 0.839, 0.14],
      "group": "Settings dividers", "usage": "Row dividers and hairlines."
    },
    "Color.obSurface": {
      "light": [0.941, 0.925, 0.976, 1], "dark": [0.125, 0.106, 0.169, 1],
      "group": "Onboarding backgrounds", "usage": "Onboarding window background."
    },
    "Color.obCardBg": {
      "light": [1, 1, 1, 1], "dark": [0.145, 0.122, 0.216, 1],
      "group": "Onboarding backgrounds", "usage": "Onboarding card surface."
    },
    "Color.obTextPrimary": {
      "light": [0.059, 0.039, 0.102, 1], "dark": [0.910, 0.894, 0.945, 1],
      "group": "Onboarding text", "usage": "Onboarding headings and primary text."
    },
    "Color.obTextSecondary": {
      "light": [0.290, 0.239, 0.376, 1], "dark": [0.667, 0.635, 0.749, 1],
      "group": "Onboarding text", "usage": "Onboarding secondary text."
    },
    "Color.obTextTertiary": {
      "light": [0.39, 0.344, 0.473, 1], "dark": [0.574, 0.549, 0.645, 1],
      "group": "Onboarding text", "usage": "Onboarding quiet text."
    },
    "Color.obButtonFill": {
      "light": [0.059, 0.039, 0.102, 1], "dark": [0.420, 0.310, 0.820, 1],
      "group": "Onboarding text", "usage": "Primary onboarding button fill.",
      "note": "Primary button fill — dark in light mode (near-black brand fill), a rich purple in dark mode. White button text reads on both (≈5.8:1 on dark)."
    },
    "Color.obKeycapTop": {
      "light": [1, 1, 1, 1], "dark": [0.180, 0.155, 0.255, 1],
      "group": "Onboarding text", "usage": "Raised keycap face in the shortcut steps.",
      "note": "Keycap top — the raised key face; white in light, a light-violet face in dark so the key still reads as a key against the dark window."
    },
    "Color.obAccent": {
      "light": [0.442, 0.161, 0.923, 1], "dark": [0.655, 0.545, 0.980, 1],
      "group": "Onboarding brand", "usage": "Onboarding accent."
    },
    "Color.obAccentSoft": {
      "light": [0.486, 0.227, 0.929, 0.1], "dark": [0.655, 0.545, 0.980, 0.16],
      "group": "Onboarding brand", "usage": "Onboarding accent wash."
    },
    "Color.obSuccess": {
      "light": [0.0, 0.784, 0.502, 1], "dark": [0.361, 0.788, 0.604, 1],
      "group": "Onboarding semantic", "usage": "Onboarding success."
    },
    "Color.obSuccessSoft": {
      "light": [0.0, 0.784, 0.502, 0.1], "dark": [0.361, 0.788, 0.604, 0.16],
      "group": "Onboarding semantic", "usage": "Onboarding success wash."
    },
    "Color.obSuccessText": {
      "light": [0.0, 0.419, 0.261, 1], "dark": [0.361, 0.788, 0.604, 1],
      "group": "Onboarding semantic", "usage": "Onboarding success text."
    },
    "Color.obWarning": {
      "light": [0.902, 0.761, 0.0, 1], "dark": [0.902, 0.718, 0.400, 1],
      "group": "Onboarding semantic", "usage": "Onboarding warning."
    },
    "Color.obError": {
      "light": [0.902, 0.145, 0.227, 1], "dark": [0.937, 0.486, 0.537, 1],
      "group": "Onboarding semantic", "usage": "Onboarding error."
    },
    "Color.obErrorSoft": {
      "light": [0.902, 0.145, 0.227, 0.1], "dark": [0.937, 0.486, 0.537, 0.16],
      "group": "Onboarding semantic", "usage": "Onboarding error wash."
    },
    "Color.obBorder": {
      "light": [0.541, 0.169, 0.886, 0.06], "dark": [0.722, 0.667, 0.839, 0.14],
      "group": "Onboarding borders", "usage": "Onboarding card borders."
    },
    "Color.firstRunTextTertiary": {"light": [0.394, 0.34, 0.495, 1], "dark": [0.627, 0.596, 0.714, 1], "group": "First-run Setup", "usage": "Setup quiet text (eyebrows, hints). Mockup t3, raised from obTextTertiary to pass 4.5:1 on obSurface and obCardBg in both modes."},
    "Color.firstRunSuccessText": {"light": [0, 0.421, 0.266, 1], "dark": [0.361, 0.788, 0.604, 1], "group": "First-run Setup", "usage": "Setup success text (key valid, checks). Mockup success-text, 4.5:1 on light cards."},
    "Color.firstRunErrorText": {"light": [0.718, 0.108, 0.176, 1], "dark": [0.937, 0.486, 0.537, 1], "group": "First-run Setup", "usage": "Setup error text (failed key check, download stopped). Mockup error-text, 4.5:1."},
    "Color.firstRunButtonHover": {"light": [0.169, 0.133, 0.251, 1], "dark": [0.486, 0.38, 0.871, 1], "group": "First-run Setup", "usage": "Setup primary button fill while hovered."},
    "Color.firstRunSmallButtonHover": {"light": [0.169, 0.133, 0.251, 1], "dark": [0.745, 0.659, 1.0, 1], "group": "First-run Setup", "usage": "Setup small accent button fill while hovered (permission and recovery buttons). Dark is lighter than obAccent so firstRunOnAccent text keeps 9.0:1; firstRunButtonHover gave 4.07:1 there (#4590)."},
    "Color.firstRunButtonDisabled": {"light": [0.89, 0.871, 0.925, 1], "dark": [0.212, 0.188, 0.278, 1], "group": "First-run Setup", "usage": "Setup primary button fill while it cannot be pressed."},
    "Color.firstRunButtonDisabledText": {"light": [0.435, 0.38, 0.537, 1], "dark": [0.604, 0.573, 0.69, 1], "group": "First-run Setup", "usage": "Text on firstRunButtonDisabled (4.26:1 in both modes; disabled controls are exempt from WCAG 1.4.3, kept readable)."},
    "Color.firstRunOnAccent": {"light": [1.0, 1.0, 1.0, 1], "dark": [0.082, 0.071, 0.11, 1], "group": "First-run Setup", "usage": "Text or icon on an obAccent fill (selected tab, step dot)."},
    "Color.firstRunAccentSoft": {"light": [0.486, 0.227, 0.929, 0.1], "dark": [0.655, 0.545, 0.98, 0.12], "group": "First-run Setup", "usage": "Setup accent wash (selected card, greeting bubble). Dark alpha 0.12 instead of obAccentSoft 0.16 so text on it keeps 4.5:1."},
    "Color.firstRunRule": {"light": [0.0, 0.0, 0.0, 0.1], "dark": [1.0, 1.0, 1.0, 0.12], "group": "First-run Setup", "usage": "Setup hairline (mockup --rule): unreached step-strip segments, dividers and keycap edges. obBorder (accent at 6%) is too faint for these."},
    "Color.firstRunFilmWallTop": {"light": [0.796, 0.725, 0.965, 1.0], "dark": [0.173, 0.137, 0.337, 1.0], "group": "First-run film (film scenes only)", "usage": "Closing film Mac desktop (#4528 chunk E): wallpaper gradient, top-left stop (mockup --wall, 160deg)."},
    "Color.firstRunFilmWallMid": {"light": [0.604, 0.722, 0.949, 1.0], "dark": [0.114, 0.169, 0.341, 1.0], "group": "First-run film (film scenes only)", "usage": "Film wallpaper gradient, middle stop at 55% (mockup --wall)."},
    "Color.firstRunFilmWallBottom": {"light": [0.953, 0.761, 0.855, 1.0], "dark": [0.231, 0.129, 0.251, 1.0], "group": "First-run film (film scenes only)", "usage": "Film wallpaper gradient, bottom-right stop (mockup --wall)."},
    "Color.firstRunFilmMenuBar": {"light": [1, 1, 1, 0.55], "dark": [0.118, 0.102, 0.157, 0.6], "group": "First-run film (film scenes only)", "usage": "Film menu bar fill over the wallpaper (mockup --menubar)."},
    "Color.firstRunFilmMenuInk": {"light": [0.114, 0.106, 0.133, 1.0], "dark": [0.933, 0.918, 0.957, 1.0], "group": "First-run film (film scenes only)", "usage": "Film menu bar text and the held-key label (mockup --menuink)."},
    "Color.firstRunFilmDock": {"light": [1, 1, 1, 0.45], "dark": [0.157, 0.141, 0.204, 0.55], "group": "First-run film (film scenes only)", "usage": "Film Dock shelf fill (mockup --dockbg)."},
    "Color.firstRunFilmLightRed": {"light": [1.0, 0.373, 0.341, 1.0], "dark": [1.0, 0.373, 0.341, 1.0], "group": "First-run film (film scenes only)", "usage": "Film active window close light (gen_film.py lights nth-child(1) #FF5F57)."},
    "Color.firstRunFilmLightYellow": {"light": [0.996, 0.737, 0.18, 1.0], "dark": [0.996, 0.737, 0.18, 1.0], "group": "First-run film (film scenes only)", "usage": "Film active window minimize light (gen_film.py lights nth-child(2) #FEBC2E)."},
    "Color.firstRunFilmLightGreen": {"light": [0.157, 0.784, 0.251, 1.0], "dark": [0.157, 0.784, 0.251, 1.0], "group": "First-run film (film scenes only)", "usage": "Film active window zoom light (gen_film.py lights nth-child(3) #28C840)."},
    "Color.firstRunFilmSlack": {"light": [0.29, 0.082, 0.294, 1.0], "dark": [0.29, 0.082, 0.294, 1.0], "group": "First-run film (film scenes only)", "usage": "Film Slack window sidebar (gen_film.py slack mwin #4A154B)."},
    "Color.firstRunFilmMistakeWash": {"light": [0.988, 0.337, 0.522, 0.11], "dark": [0.988, 0.337, 0.522, 0.11], "group": "First-run film (film scenes only)", "usage": "Film wash behind the misheard word (mockup #fc56851c)."},
    "Color.firstRunFilmMistakeText": {"light": [0.694, 0.153, 0.333, 1.0], "dark": [0.879, 0.452, 0.594, 1], "group": "First-run film (film scenes only)", "usage": "Film misheard word text (mockup #b12755; dark raised to #e07397 for 4.5:1 on the washed card, #4804)."},
    "Color.firstRunFilmMistakeStrike": {"light": [0.831, 0.263, 0.42, 1.0], "dark": [0.831, 0.263, 0.42, 1.0], "group": "First-run film (film scenes only)", "usage": "Film line through the misheard word (mockup #d4436b)."}
  },
  "fonts": {
    "Font.stSectionHeader": {
      "size": 14, "weight": "semibold",
      "usage": "Section eyebrow: uppercased label above a card or group (\"ON THIS MAC\")."
    },
    "Font.stRowTitle": {
      "size": 16, "weight": "semibold",
      "usage": "Row / control title: the lead line of a whole section/card (its subject, e.g. \"AI Polish\", an engine name). Used sparingly, one per section."
    },
    "Font.stRowLabel": {
      "size": 14, "weight": "semibold",
      "usage": "Sub-row / control label: the lead line of a control row inside a section (e.g. \"Language suggestions\"). Emphasis via weight, not a bigger size."
    },
    "Font.stBody": {
      "size": 14, "weight": "regular",
      "usage": "Reading-copy body: descriptions and multi-sentence explainers. Regular weight, primary (near-white) colour, one uniform size everywhere."
    },
    "Font.stHelper": {
      "size": 14,
      "usage": "Caption / hint / status microcopy: footnotes, link hints, status lines. Same 14pt floor as body; it reads quieter through colour, not size."
    },
    "Font.stDayTitle": {
      "size": 26, "weight": "bold",
      "usage": "History day heading (\"Sunday, November 15\"), as the approved diary mock draws it (founder 2026-11-15, #4611). History only."
    },
    "Font.stCardText": {
      "size": 16, "weight": "regular",
      "usage": "The dictated words on a History dictation card, larger than settings body copy because they are the card's content (founder 2026-11-15, #4611). History only."
    },
    "Font.stRowHelper": {
      "size": 14,
      "usage": "A settings row's short grey line under its name (#3385). Held at the 14pt floor by founder decision (2026-10-02) rather than the mockup's 13px; kept as its own token so the row line has one owner."
    },
    "Font.stPageTitle": {
      "size": 26, "weight": "bold",
      "usage": "The heading of a Transcribe a File page (\"Ready when you are\") and the big numbers on its Working page (founder 2026-12-22, #5613)."
    },
    "Font.stPageTitleShort": {
      "size": 20, "weight": "bold",
      "usage": "The same heading near the smallest window, and the title of an engine or a problem inside a card or sheet (#5613)."
    },
    "Font.stPageSubtitle": {
      "size": 15, "weight": "regular",
      "usage": "The one line under a Transcribe a File page heading (#5613)."
    },
    "Font.stCardTitle": {
      "size": 17, "weight": "semibold",
      "usage": "The name of a large card on a Transcribe a File page: a feature card, the chosen file, the time a run needs (#5613)."
    },
    "Font.stCelebrationNumber": {
      "size": 44, "weight": "heavy",
      "usage": "The big word count on the star card (approved mock-up 2026-12-21, #5582). One number, never a sentence."
    },
    "Font.stCelebrationTitle": {
      "size": 18, "weight": "bold",
      "usage": "The line under the star card's big number (#5582)."
    },
    "Font.obDisplay": {"size": 22, "weight": "heavy", "design": "rounded", "usage": "Onboarding step headline."},
    "Font.obSubheading": {"size": 14, "weight": "semibold", "usage": "Onboarding subheading and button text."},
    "Font.obBody": {"size": 14, "weight": "regular", "usage": "Onboarding body copy."},
    "Font.obCaption": {"size": 12, "weight": "regular", "usage": "Onboarding caption."},
    "Font.obCaptionSmall": {"size": 11, "weight": "regular", "usage": "Onboarding small caption."},
    "Font.obLabel": {"size": 13, "weight": "medium", "usage": "Onboarding label."},
    "Font.firstRunHero": {"size": 64, "weight": "heavy", "design": "rounded", "usage": "Setup big number (the speed card)."},
    "Font.firstRunDisplay": {"size": 28, "weight": "heavy", "design": "rounded", "usage": "Setup screen title."},
    "Font.firstRunTitle": {"size": 20, "weight": "heavy", "design": "rounded", "usage": "Setup card title and film caption title."},
    "Font.firstRunSay": {"size": 17, "weight": "semibold", "usage": "Setup practice sentence the person reads aloud."},
    "Font.firstRunBody": {"size": 15, "weight": "regular", "usage": "Setup reading copy under a title."},
    "Font.firstRunButton": {"size": 19, "weight": "bold", "design": "rounded", "usage": "Setup primary button text (founder 2026-11-13)."},
    "Font.firstRunLabel": {"size": 15, "weight": "semibold", "usage": "Setup card name and option name, and the star card's button (#5582)."},
    "Font.firstRunCaption": {"size": 13, "weight": "regular", "usage": "Setup card detail lines, hints and film caption subtitle."},
    "Font.firstRunEyebrow": {"size": 11, "weight": "semibold", "usage": "Setup uppercase eyebrow and badge (RECOMMENDED)."},
    "Font.pillNotice": {"size": 11, "weight": "semibold", "usage": "Text of a recording pill notice (bubble or strip).", "note": "#4841, approved mockup 2026-11-22 (Option 2): the notice bubble beside the Capsule and Level Rail and the strip inside the Reading Well."}
  },
  "layout": {
    "SettingsLayout.sectionRadius": {"value": 14, "usage": "Corner radius of a settings card."},
    "SettingsLayout.rowPaddingH": {"value": 14, "usage": "Horizontal padding inside a settings row."},
    "SettingsLayout.rowPaddingV": {"value": 12, "usage": "Vertical padding inside a settings row."},
    "SettingsLayout.sectionSpacing": {"value": 18, "usage": "Gap between settings cards."},
    "SettingsLayout.contentTop": {
      "value": 18, "usage": "Gap above the first content card.",
      "note": "Gap between the top bar and the first content card (the page-header card), so the bar reads as chrome and the header as the first content object."
    },
    "SettingsLayout.contentH": {"value": 24, "usage": "Page side margin."},
    "SettingsLayout.contentBottom": {"value": 32, "usage": "Page bottom margin."},
    "SettingsLayout.windowCardRadius": {
      "value": 18, "usage": "Corner radius of the two window frame cards.",
      "note": "Two-card window frame (#1296): the sidebar card and content card are each inset from the window edge by `windowFrameInset` and separated from one another by the same value, so the spacing reads uniform on all sides. Their corner radius is a touch larger than the inner setting cards so the frame cards clearly contain the content cards rather than competing with them."
    },
    "SettingsLayout.windowFrameInset": {"value": 14, "usage": "Inset of the frame cards from the window edge and from each other."},
    "SettingsLayout.minimumHitTarget": {"value": 20, "usage": "Smallest click region of a control, in each direction.", "note": "Apple's macOS minimum control size (Human Interface Guidelines, Accessibility: default 28 x 28 pt, minimum 20 x 20 pt), #4545. `minimumHitRegion()` widens a smaller icon button's click and accessibility region to it without changing layout or look."},
    "SettingsPR1Layout.rowPaddingV": {
      "value": 10, "usage": "Dictation Settings dense row padding.",
      "note": "#3385: density belongs to Dictation Settings, not every shared consumer."
    },
    "SettingsPR1Layout.headingGap": {"value": 8, "usage": "Dictation Settings dense heading gap."},
    "PillNoticeLayout.gap": {"value": 4, "usage": "Gap between the recording pill and its notice bubble.", "note": "#4841 Option 2: a separate bubble 4 pt from the pill, below it at Top and above it at Bottom."},
    "PillNoticeLayout.paddingV": {"value": 8, "usage": "Top and bottom padding inside a pill notice bubble."},
    "PillNoticeLayout.paddingH": {"value": 12, "usage": "Side padding inside a pill notice bubble."},
    "PillNoticeLayout.iconGap": {"value": 6, "usage": "Gap between the notice mark and its text."},
    "PillNoticeLayout.railMaxWidth": {"value": 210, "usage": "Widest a Level Rail notice bubble may be, inside the rail's 288 pt panel.", "note": "#4841 §14 Q2: the Capsule bubble takes the Capsule's own 185 pt width so the window never widens; the rail bubble is capped narrower than its panel so it reads as a bubble, not a second pill."},
    "PillNoticeLayout.radius": {"value": 13, "usage": "Corner radius of a recording pill notice bubble.", "note": "#4841 approved mockup (Option 2, founder 2026-11-22): a 13 pt rounded bubble in the pill's solid dark fill. Scoped to this one part; it is not a general radius."},
    "PillNoticeLayout.strongEdge": {"value": 1, "usage": "Width of the amber edge on a strong (15 s) silent-mic notice."},
    "DesignRadius.xs": {"value": 4, "usage": "Smallest radius."},
    "DesignRadius.sm": {"value": 6, "usage": "Small radius."},
    "DesignRadius.md": {"value": 8, "usage": "Default small surface (the most-used radius)."},
    "DesignRadius.lg": {"value": 10, "usage": "Medium-large radius."},
    "DesignRadius.xl": {"value": 12, "usage": "Large radius."},
    "DesignRadius.xxl": {"value": 16, "usage": "Largest scale radius."},
    "DesignSpacing.xxs": {"value": 2, "usage": "Hairline gaps."},
    "DesignSpacing.xs": {"value": 4, "usage": "Tight gaps inside a control."},
    "DesignSpacing.sm": {"value": 6, "usage": "Icon-to-label gaps."},
    "DesignSpacing.md": {"value": 8, "usage": "Default stack gap (the most-used spacing)."},
    "DesignSpacing.lg": {"value": 10, "usage": "Gap between related controls."},
    "DesignSpacing.xl": {"value": 12, "usage": "Gap between groups inside a card."},
    "DesignSpacing.xxl": {"value": 16, "usage": "Gap between unrelated blocks."},
    "DesignSpacing.xxxl": {"value": 24, "usage": "Page-level separation."}
  },
  "motion": {
    "DesignMotion.quick": {"curve": "easeInOut", "duration": 0.15, "usage": "Small state changes."},
    "DesignMotion.brisk": {"curve": "easeInOut", "duration": 0.25, "usage": "Short transitions."},
    "DesignMotion.standard": {"curve": "easeInOut", "duration": 0.3, "usage": "Default transition (the most-used duration)."},
    "DesignMotion.gentle": {"curve": "easeInOut", "duration": 0.35, "usage": "Larger panels appearing or moving."},
    "DesignMotion.firstRunScreenIn": {"curve": "timingCurve", "points": [0.22, 1, 0.36, 1], "duration": 0.32, "usage": "Setup screen entering (slide and fade).", "note": "The approved mockup's --ease-out, cubic-bezier(.22,1,.36,1): fast start, long settle."},
    "DesignMotion.firstRunRise": {"curve": "timingCurve", "points": [0.22, 1, 0.36, 1], "duration": 0.4, "usage": "Setup card, caption or check rising into place.", "note": "The approved mockup (the founder's source of truth, 2026-11-12) rises rows and cards with obRise 0.4s on cubic-bezier(.22,1,.36,1)."}
  }
}
```

## Colors

- **Light is Sunlit; dark is night-comfort.** Light mode shows the website's lavender wall with still rosy-peach sunrise rays behind frosted cards (#5452, founder 2026-12-17), on every light-mode window, sheet, pop-up and floating card; the menu bar menu stays system-drawn. Light text colors are deep enough for 4.5:1 on every Sunlit ground (`SunlitContrastTests`). Dark is not a straight invert: low-chroma violet-neutral surfaces, off-white text capped below pure white, a desaturated lavender accent and muted status colors (#1047).
- **Two accent tokens (founder, 2026-07-03).** `stAccent` (lavender in dark) is for text and outlines only. A filled selected surface that carries white text uses `stAccentSolid`; a filled button under the pointer uses the darker `stAccentSolidHover`, never the lavender `stAccent` (#4906).
- **Speaker colors tell speakers apart.** A transcript or meeting turn shows a thin bar in `stSpeaker1`...`stSpeaker6` beside the words (`speakerColor(forIndex:)`); dark mode also draws the speaker's name in that color, while light draws the name in `stTextPrimary`, because no light speaker color reads at 4.5:1 on Sunlit cards (#5452). They mean "who", never "how it went".
- **Status colors are semantic.** Use `stSuccess`, `stWarning`, `stError`, never raw `.red`, `.green` or `.orange`.
- **Marked up shows the old word, then the new one.** A removed or replaced word is `stError`, struck through; the word in its place is `stSuccess`, bold, on `obSuccess` at 22%. The ground is the brighter green because `stSuccess` over itself falls under 4.5:1 in light. `MarkUpPalette` owns it for Transcribe a File and all of History (#5613).
- **One control fill.** Every field, picker box and segmented track uses `stInputBg` with the `stInputBorder` hairline, so a typable field never looks like a label.
- **No default blue.** macOS settings use the brand accent purple, never the system blue.
- Onboarding uses the `ob*` family, which mirrors the Settings values.
- The first-run Setup window (#4528) uses the `firstRun*` family on top of `ob*` surfaces and accent: its type scale (11, 13, 15, 17, 20, 28, 64) and its contrast-raised quiet, success and error text come from the founder-approved Setup mockup. Meetings setup and other `ob*` screens keep their values.
- The closing film's picture of a Mac desktop (wallpaper, menu bar, Dock, traffic lights, a Slack sidebar, a misheard word) uses the `firstRunFilm*` group, copied from the approved Setup mockup. Film scenes only: no other screen uses these colors, except the Dictionary Help tour, which draws its pictures with the same Film parts (#5268).

The founder reasons recorded with the palette and the type scale live in the values block under `reasons`, so the generator can repeat them in the Swift file.

## Typography

- SF Pro (system) only in the app. Plus Jakarta Sans is for the website and marketing.
- **14pt is the floor for every piece of Settings text (founder directive 2026-07-03).** Hierarchy is built UP from 14 with weight and the title size bump, never down with a smaller size.
- One small type scale, four roles, used across every Settings page: `stSectionHeader` (the uppercased eyebrow), `stRowTitle` (the lead line of a section), `stBody` (the reading copy), `stHelper` (captions, hints, status). `stRowLabel` and `stRowHelper` serve control rows.
- **Hierarchy comes from SIZE + WEIGHT, not colour.** Titles and body share the primary color, so a page never has a bright paragraph shouting over a dim title. Only helper text steps down to a quieter color.

## Layout and spacing

- The main window is two floating frame cards (sidebar and content) on a darker canvas, each inset `SettingsLayout.windowFrameInset` (14) from the window and from each other.
- A Settings page is `SettingsContentView` with `contentH` (24) side margins, `contentTop` (18) and `contentBottom` (32).
- Cards are separated by `sectionSpacing` (18). Rows pad `rowPaddingH` (14) by `rowPaddingV` (12), or 10 in the denser Dictation Settings.
- The minimum window width is 750pt. A settings row drops its control below its title when the row is too narrow (#3007).
- Every control's click region is at least `SettingsLayout.minimumHitTarget` (20) in each direction (Apple's macOS minimum). Give a smaller icon button `.minimumHitRegion()`: it widens the click and accessibility region without moving anything (#4545).

## Corner sizes

Approved radii today, with their one owner each:

| Radius | Owner | Used for |
|---|---|---|
| 18 | `SettingsLayout.windowCardRadius` | The two window frame cards |
| 14 | `SettingsLayout.sectionRadius` | Settings cards |
| 10 | `BrandedSegmentedPicker` track | Choice bars |
| 9 | `SettingsHover.rowRadius` | Hover and selection pill on rows |
| 9 | `EnviousButtonFace.roundedRectangle` | Settings and History buttons, wizard buttons, App Settings Allowed badges |
| 7 | `BrandedSegmentedPicker` segment | Selected choice segment |
| capsule | `EnviousButtonFace`, status chips | Button faces outside the Settings and History page contexts, status chips |

For any other surface use the `DesignRadius` scale (4, 6, 8, 10, 12, 16) in the values block. Other radii in the code are hand-typed and are being moved onto these owners (#4506 Phase 2). Do not add a new radius.

## Depth

- **Shadows are rare and soft.** The toggle knob uses a 15% black shadow; focus and selection use an accent-tinted shadow. No dramatic or black-heavy shadows.
- **No blur materials.** Light mode paints its backgrounds with `SunlitBackdrop` and fills cards with `SunlitCardStyle` (`stFrostedCardBg`, 71%); dark mode and every floating menu, fade or surface over other apps use solid tokens. With Reduce transparency or Increase contrast on, light mode draws plain `stSunlitPageShade` / `stSunlitCanvasShade`, and each card draws its own solid fill from before Sunlit, so a box inside a card stays visible (`SunlitRule`, `SunlitCardStyle`); a selected choice's tint sits on `stSunlitCardPlain`. The Setup window always draws that plain look in light (`.sunlitQuiet()`): the sunlight distracts in a window that small (founder 2026-12-17).
- **Hover is a faint tint, never a jump.** Rows use `SettingsHover.rowTint` (accent at 6%), selected rows a white veil (10%), cards `SettingsHover.cardTint` (accent at 5%). Hover color is never suppressed by Reduce Motion; only the fade is.

## Gradients and the rainbow

- The rainbow spectrum (red, orange, gold, lime, spring, cyan, blue, royal, violet) is the brand signature. In the app it is reserved for the logo mark, the recording pill and HUD, and the sound bars that flow into the logo on the Working page of Transcribe a File when one person talks (founder 2026-12-23, #5613), never for reading surfaces.
- **Never put a rainbow or warm-to-cool gradient on text** (founder, 2026-06-18: "rainbow font just never looks good"). For emphasis use solid accent or weight.
- `Color.obRainbow` in `OnboardingDesignTokens.swift` is the app's rainbow gradient.

## Icons

- **SF Symbols only.** No custom icon files and no emoji as icons.
  One exception (founder 2026-11-13, #4528): the Setup closing film's app wall and Dock show real apps with their brands' own logos, fetched from SVGL at a pinned commit by `scripts/design/fetch-app-logos.py` into `Resources/app-logo-*.png` (`FilmAppLogo`). Real brands only, never a stand-in drawing. The Dictionary Help tour (#5268) reuses that same Film Dock in its pictures. Nothing else shows a third-party logo.
- **One symbol per meaning.** Use the symbol the app already uses for that meaning (the most-used meanings today):

| Meaning | Symbol |
|---|---|
| Warning | `exclamationmark.triangle` (`.fill` on a colored badge) |
| Close or dismiss | `xmark` (`xmark.circle.fill` inside a field) |
| Done or success | `checkmark.circle.fill` (`checkmark` inline) |
| Search | `magnifyingglass` |
| Retry or refresh | `arrow.clockwise` |
| Open a web page | `arrow.up.right` |
| Language | `globe` |
| Go deeper | `chevron.right` |
| AI polish | `sparkles` |
| Microphone | `mic` (`mic.slash` when muted or missing) |
| Add | `plus` |
| Copy | `doc.on.doc` |
| Export or share | `square.and.arrow.up`; import `square.and.arrow.down` |
| Help | `questionmark.circle`; more information `info.circle` |
| Delete | `trash` |

- A row's leading icon sits in `SettingsRowIcon`, which holds every glyph to one width so titles share a left edge.
- Decorative glyphs beside a label are hidden from VoiceOver (`.accessibilityHidden(true)`).

## Brand art

Each drawing has one owner file. Never redraw it elsewhere.

The approved logo is the thick rainbow lips (founder 2027-01-01). Places that still show the older thin shape change under #5787. In the 64 unit box each bar is 4.5 wide with a 1.5 corner, and the lips are 3 apart. It is flat, in full color. Only a movement may add a glow.

| Art | Owner |
|---|---|
| The logo: rainbow lips numbers (bar table, recording motion and waiting motion) | `Sources/EnviousWisprAppKit/App/Brand/RainbowLipsGeometry.swift` |
| Logo files for everything outside the app (clear, one color, profile picture, numbers as JSON) | `assets/brand/lips/`, written by `scripts/design/generate-lips.py` from the numbers above |
| Older thin logo, being retired (#5787) | `Sources/EnviousWisprAppKit/Views/Settings/WisprLogoMark.swift` (main window, EnviousMeet card and set-up pictures only; never use it in new work) |
| Rainbow lips icon (still: rainbow, red alert, grey silent mic) | `Sources/EnviousWisprAppKit/App/Brand/RainbowLipsIcon.swift` |
| Rainbow lips in motion (recording pill voice, soft rail while working) | `Sources/EnviousWisprAppKit/App/Brand/RainbowLipsMotionView.swift` |
| Rainbow lips moves (Setup one-shots and tour film poses, from the approved mockup) | `Sources/EnviousWisprAppKit/App/Brand/RainbowLipsMoves.swift` |
| Spectrum wheel | `Sources/EnviousWisprAppKit/App/Brand/SpectrumWheelIcon.swift` |
| Level meter | `Sources/EnviousWisprAppKit/App/Overlay/Views/RainbowLevelMeter.swift` |
| Chime waveform | `Sources/EnviousWisprAppKit/Views/Settings/RecordingChimeWaveform.swift` |
| Sunlit sunrise pictures (`Resources/sunlit-canvas.jpg`, `sunlit-page.jpg`) | `scripts/design/generate-sunlit-art.py` paints them from `website/src/assets/home/hero-light.png` and the four `stSunlit*` wall colors; never edit the pictures by hand |

## Motion

- **One hover curve:** `SettingsHover.animation` (ease out, 0.12 s). Everything in the window fades at that speed.
- Other transitions use the `DesignMotion` scale (ease in-out 0.15, 0.25, 0.3, 0.35 s; 0.3 s is the default). The Setup window adds two entries on the approved mockup's curve, cubic-bezier(0.22, 1, 0.36, 1) (a `timingCurve` token with its points in the values block): `firstRunScreenIn` (0.32 s) and `firstRunRise` (0.4 s). Springs are used for physical movement, such as the switch knob.
- **Respect Reduce Motion.** Gate every animation on `accessibilityReduceMotion`; the state still changes, without the movement.
- **Lips motion runs on Core Animation** (`RainbowLipsMotionView`, #5354), so it keeps settling while the app is busy. At rest the lips are always the full logo. The recording pill's lips rise with your voice and glide back to the logo 150 ms after the last reading (the Rail); waiting screens run a slow wave across the bars (the soft rail). The Setup window uses the same lips (#5456) and stays calm so the text keeps the eye: every page rests on the soft rail. Only three moments play a move once (`RainbowLipsMoves`) and then settle back into it: a newly matched language says its greeting, each pick of another speech or AI polish model sends one strong ripple across the bars, and Practice's "It worked" grins. Practice listening is the pill's voice, and the tour film writes one pose per film moment, so Pause holds them. Under Reduce Motion the bars never move: the recording pill's and Practice's bars glow softly with your voice instead, and the soft rail, Setup moves and film show the still logo.
- **The star card is the one celebration** (`StarPartyCardView` and `StarPartyConfetti`, #5582, approved mock-up 2026-12-21). It shows one time on a Mac. The card appears, the lips cheer once and then rest on the still logo, the word count runs up, and small bars in the nine logo colors fly out behind and in front of the card for about two seconds. The confetti has its own windows, which never take a click. On Star, ten small gold stars jump out of the button. Under Reduce Motion the finished card shows with no movement and no confetti. Do not add confetti anywhere else.
- **The live level meter runs on Core Animation too** (`RainbowLevelMeterMotionView`, #5373). The Level Rail and Reading Well bars step one slot per poll as before; while the app is busy they keep scrolling left and drain to the floor, the way a pause in speech does. Pictures keep the drawn meter.

## Sound

- Recording chimes come in start and stop pairs, one pair per sound style (for example `softHush_start.wav` and `softHush_stop.wav`). A new sound style adds both files.
- Sound is optional feedback; nothing important is conveyed by sound alone.

## Menus and drop-downs

Founder, 2026-11-16: every drop-down opens a menu that looks like the History More menu, and every drop-down button is square like the Snippets Import button, never the system capsule.

- **The open menu looks like the Mac's own menu.** One row per choice: an optional SF Symbol, then the name in regular weight and the reading colour. Hairline dividers separate groups. A delete-type action is red (`Button(role: .destructive)`) and comes last. A choice list marks the current choice with a check only, never a tinted row or an accent name.
- **A short choice list uses `SettingsMenuPicker`.** Its button is the outlined rounded-rectangle face at medium size (the Import button) with the current choice and an up-down chevron. It opens the real Mac menu. Never use a bare `Picker` in menu style: it draws the system capsule.
- **An action menu is a SwiftUI `Menu`** with `Label` rows, `Divider()` groups and a destructive role for delete, as in `HistoryDictationCard`'s More menu.
- **Inside a macOS save or open panel, use the Mac's own pop-up** (`NSPopUpButton`) with a secondary-grey label ending in a colon, as TextEdit does (founder 2026-12-03, #1698). The panel is a system window: our purple face clashed with its grey fields and blue button, and a SwiftUI menu inside the panel's modal loop did not take a choice. `CustomWordsExportPanel`'s File format row is the example.
- **A choice that needs a grey line or a badge under its name** (microphone, AI Polish provider and model, spoken punctuation language) keeps its line and uses `settingsDropdown` with `SettingsDropdownRow`, drawn to read like the Mac menu above (founder decision 2026-11-16).

## Approved parts

Use these. All live in `Sources/EnviousWisprAppKit/Views/Settings/SettingsComponents.swift` unless another file is named.

| Part | Use for | Never instead |
|---|---|---|
| `SettingsContentView` | The body of every Settings page | `Form`, a bare `ScrollView` |
| `.sunlitBackground(_:base:)`, `.sunlitSheet()`, `.sunlitPopoverBackground()` (`Views/Design/SunlitBackdrop.swift`) | The background of a page, window, sheet or pop-up: Sunlit in light, `base` in dark. A new window, sheet or floating card root also takes `.sunlitSurfaceRoot()` | A solid `stPageBg` / `stWindowBg` fill behind content |
| `.sunlitCard(_:)` (`SunlitCardStyle`) | The fill of a card on a Sunlit page; `SunlitOpaqueCardFill` where the card must hide content scrolling under it | A solid `stSectionBg` card on a page |
| `BrandedSection` | A titled card of rows | Your own rounded rectangle card |
| `BrandedPanel` | A card with icon, header, description and footnote | A new header card |
| `BrandedRow` | One row inside a card, with its divider | Hand-padded `HStack`s |
| `SettingsRow` | A setting: icon, title, short grey line, `?` help, control. Enable Dictionary alone has no grey line (`shortLine: .none`, founder 2026-12-07) | Your own row layout |
| `SettingsRowIcon` | The leading icon of a row | A bare `Image` |
| `SettingsSectionHeading` | An eyebrow above a group | Your own uppercased `Text` |
| `SettingsInfoButton` | The `?` help bubble | Hover-only tooltips |
| `SettingsHelpText`, `SettingsHelpArticleLink` | Help copy and a link to a help article | Custom links |
| `SettingsTabStrip` | Tabs across the top of a page | `TabView`, `Picker(.segmented)` |
| `BrandedSegmentedPicker` | A choice between 2-4 options | `Picker(.segmented)` |
| `SettingsMenuPicker` (`SettingsMenuPicker.swift`) | A choice from a short list: square outlined button, Mac menu | A bare `Picker` (system capsule) |
| `settingsDropdown`, `SettingsDropdownRow` (`SettingsDropdown.swift`) | A choice list whose rows need a grey line or a badge, drawn like the Mac menu | Your own popover list |
| `BrandedToggleStyle` | Every on/off switch | `.toggleStyle(.switch)` |
| `BrandedSlider` | A slider with value badge and Low/High labels | A bare `Slider` |
| `.settingsButton(...)` with `EnviousButtonLabel` (`Views/Design/EnviousButtonStyle.swift`) | Every Settings button: `Button { action } label: { EnviousButtonLabel(...) }.settingsButton(emphasis, isEnabled:, shortcut:)`, filled, outlined or quiet; Delete-type actions use `Button(role: .destructive)`, which paints the destructive look. Labels are 14 pt at every size: `regular` is the compact height for rows, sheets and dense lists, `medium` the library toolbar. On hover a filled button darkens (`stAccentSolidHover`), an outlined one keeps its border and deepens its wash, and a destructive one fills `stError` with white (light) or `stPageBg` (dark) words | `.bordered`, `.borderedProminent`, `.plain` buttons, a red `foregroundStyle` |
| `EnviousButtonFace` (`Views/Design/EnviousButtonStyle.swift`) | A drawn-only button inside another control (a label with this face and no `Button`) | A real `Button` nested inside a button |
| `EnviousCloseGlyph` (`Views/Design/EnviousButtonStyle.swift`) | The close X on a sheet: `Button { close } label: { EnviousCloseGlyph() }.buttonStyle(.plain)` plus the sheet's own `.accessibilityLabel` | A second worded Cancel |
| `.settingsFieldChrome(focused:)` | Every text field on a Settings surface | `.textFieldStyle(.roundedBorder)` |
| `SettingsSummaryCard` | A summary with status and choices | A new summary card |
| `EngineCard` | An engine or model choice | A new choice card |
| `OpenAIAuthModeRow` (`ChatGPTPlanRows.swift`) | Two ways to connect one provider, side by side: radio circle, title, one grey line; the chosen card has the accent fill and border (founder 2026-12-15, #5394) | `EngineCard` for a choice with no specs, a segmented control whose options need a line of explanation |
| `PolishWhyBlock` (`PolishSectionViews.swift`) | "Why use" texts: one box per point with an icon, a bold title and a short grey text (founder 2026-12-15, #5394) | Plain paragraphs with a bold first phrase |
| `ProviderStatusChip` | A provider's status | Your own badge |
| `InsetNotice` | A quiet note inside a card. `actionsBeside`: its buttons at the right while they fit (approved click-through 2026-12-23, #5652) | A new notice view |
| `MeetingSendLine` (`MeetingSendLine.swift`) | What became of a meeting's sent note, under the meeting's title, with its buttons (approved click-through 2026-12-23, #5652) | An alert, a pill |
| `MeetingSendPopover` (`MeetingSendPopover.swift`) | Sends one meeting's note, 320 pt under the More button: who the meeting was with in one grey line, the folder, for a known client an empty `NoteAppTickRow` about future meetings, Cancel and one filled Send (approved click-through 2026-12-23, #5652) | A sheet for one send |
| `WrappingHStack` | Chips or tags that wrap | Your own flow layout |
| `LibraryToolbar`, `LibraryToolbarButton` (`LibraryToolbar.swift`) | The search-and-actions row of a library page (Snippets, Dictionary > Your Words): search field, outlined medium actions, the filled primary action last; search above the buttons when narrow (founder 2026-12-18, #5472) | A page's own search row or button sizes |
| `MoreActionsButton` (`Views/Main/HistoryActionMenu.swift`) | Every "•••" More button: the round quiet button that opens the app's own action menu (`HistoryMenuPresenter`), on History cards and pages and the EG-1 size cards. One label, "More actions" | A hand-drawn `ellipsis` button, a SwiftUI `Menu` button face |
| `.settingsHoverRow(...)` (`SettingsHover.swift`) | Hover on a row or card | Your own `onHover` tint |
| `OnboardingButtonStyle` (`OnboardingDesignTokens.swift`) | The onboarding primary button | A new onboarding button |
| Pill notice bubble and strip (`RecordingOverlayView` `noticeBubble`/`noticeStrip`, `OverlayCapsuleBackground` `.bubble`) | Any notice on the live recording pill: a solid dark 13 pt bubble 4 pt from the Capsule or Level Rail (below at Top, above at Bottom), or a strip inside the Reading Well. Sizes from `PillNoticeLayout`, text `Font.pillNotice`, strong level in `stWarning` (approved mockup #4841) | Text inside the capsule, a second floating panel, a new notice view |
| `CorrectionLearnedPillFace` (`App/Overlay/Views/CorrectionLearnedPillView.swift`) | The "word learned" pill and its Undone, removed and Pending states: round icon, word, subtitle, filled Undo, quiet ×, brand countdown line. Colors from `PillPalette` and `Color.pillAccent` / `Color.pillAccentWash`, sizes from `LearnedPillMetrics` | A second learned-word card, a hand-drawn Undo pill in a mockup |
| `.floatingCardSurface()` (`App/PolishSetupCardView.swift`) | The body of a card in the pill's place: 320 pt wide, opaque Sunlit page, 18 pt corners, thin accent border. The overlay window draws the shadow. `PolishSetupCardChrome` (title, line, buttons) and the star card use it | Your own card background |
| `DictionaryHelpTour` (`DictionaryHelpTour.swift`, scenes in `DictionaryHelpTourScenes.swift`) | The Dictionary Help guided tour: a strip of three ways, a stage that plays one short pass of a Film-kit picture (`FilmMacScreen`, `FilmWindow`, `FilmKeyCap`, `FilmRecordingPill`, `FilmLearnedPill`) only while it is seen, numbered captions and a footer with Play again and the way's link (approved mock v3, #5268) | A video, a looping animation, a new picture kit |
| `HelpQuestionRow` (`DictionaryHelpSection.swift`) | A question that opens to show its answer: icon, question in `.stRowLabel`, a chevron that turns 90°, VoiceOver value Expanded or Collapsed | `DisclosureGroup`, an always-open list of answers |
| `pageFrame`, `pageFooter`, `pageTitle` (`TranscribeFilePageShell.swift`) | A step of Transcribe a File: one heading, one line, the page in the middle, and a footer that never scrolls with the privacy line on the left and Back plus one filled button on the right (approved demo 2026-12-22, #5613) | A main button inside the scrolling page, a second filled button |
| `TranscribeFileProblemSheet`, `TranscribeFileProblemLine` (`TranscribeFileProblemSheet.swift`) | A file that could not run: a 440 pt pop-up with an icon tile, what happened, the file and one filled next step. Closed, it leaves one quiet line with "Show help" on the page (approved demo 2026-12-22, #5613) | An orange `InsetNotice` for a refusal, an error with no next step |
| `TranscribeFileVideoBox` (`TranscribeFileVideo.swift`) | The picture of a video on the Done step of Transcribe a File and on History's transcript page (#5655): a 300 by 169 pt card at the top of the column beside the words, or a black band 166 pt high over the words on a half screen, with a quiet "Hide" at its top right. A press on it is Play or Pause. While it stands still, a 44 pt Play sign in the look of the player's round Play button stands in its middle (founder 2026-12-24, #5634). In History a file with a video's name has the place from the start, black and empty, while its original is checked, so the words do not move | Other controls on the picture, a second player, a place held for a file with only sound |
| `TranscribeFileFeatureCards` (`TranscribeFileFeatureCards.swift`) | The three cards on the first page of Transcribe a File. Wide: moving, side by side, soft loops, drawn still under Reduce Motion, resting while another app is in front or the window is out of sight (approved demo 2026-12-22, #5613). Narrow: three small still rows with a title and one sentence (`TranscribeFileSmallCards.swift`, founder 2026-12-23) | A video or GIF, moving cards on another page |
| `EGOneSizeCards` with `style: .list` (`EGOneSizeCards.swift`) | The EG-1 sizes where the page must fit a small window: one row each, a radio circle, Download at the right, and the figures behind "Compare the numbers" (#5613) | The full size cards beside another list |
| `NoteAppPlaceField` (`NoteAppParts.swift`) | The folder of a note with its Change menu and new-folder row, in the send pop-up and a client's edit window (#5652) | A second folder menu |
| `NoteAppClientsSection` (`NoteAppClientsSection.swift`) | One row per client and "Everyone else": icon, name, one line, Edit, switch (approved click-through 2026-12-23, #5652) | A table, a second list of clients |
| `NoteAppClientEditSheet` (`NoteAppClientEditSheet.swift`) | The edit window of a client or of "Everyone else": close X, fields, a destructive remove and one filled Save (approved click-through 2026-12-23, #5652) | Editing in the row |
| `NoteAppTickRow` (`NoteAppParts.swift`) | A thing to include, in a setup sheet: a tick box, a title and one grey line, several under one heading. Also the one choice about future meetings in `MeetingSendPopover` (approved click-through 2026-12-23, #5652) | A switch row for a set where several apply at once |
| `NoteAppFolderField` (`NoteAppParts.swift`) | The folder a setup uses: a folder icon, its name, its path and one button to change it (approved click-through 2026-12-23, #5652) | A text field for a path, a bare path label |
| `NoteSampleCard` (`NoteAppParts.swift`) | A live sample of the note a choice makes, beside the choices (approved click-through 2026-12-23, #5652) | A picture or a fixed text sample |
| `NoteAppSetupLayout` (`NoteAppSetupLayout.swift`) | The setup window of every notes app: choices on the left with `NoteAppSetupHeading` and `NoteAppSetupLine`, the calendar switch (`NoteAppCalendarSection`) last in every app, the sample on the right, Cancel and one filled button (approved click-through 2026-12-23, #5652) | A setup window with its own layout, settings spread over the tab |

A control must answer on the whole area it paints (`code-conventions.md` FACT: view-patterns).

## Do's and don'ts

- **Do** reuse the parts above and the tokens in the values block.
- **Do** check every screen in light and dark, at the 750pt minimum window width.
- **Don't** hand-type a color, corner size or font size.
- **Don't** use Apple's default control looks (grey bordered buttons, blue segmented pickers, rounded-border fields, capsule pop-up buttons). The founder reviewed them side by side on 2026-11-11 and kept ours.
- **Don't** add the generic "AI look": gradient text, purple-to-blue hero washes, emoji as icons, identical cards with one shadow everywhere.
- **Don't** change how an approved part looks while building a feature. Ask first.
