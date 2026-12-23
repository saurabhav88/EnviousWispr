// GENERATED from DESIGN.md by scripts/design/generate-tokens.py. Do not edit.
// Edit the values block in DESIGN.md, then run: python3 scripts/design/generate-tokens.py

import SwiftUI

// MARK: - Colors (light and dark pairs, resolved per appearance by Color.stDynamic)
//
// Settings palette: Each token pairs the exact light value shipped before #1047 with a dark night-comfort value (low-chroma surfaces, off-white text, desaturated lavender accent, muted semantics). Consumers read these statics unchanged, so the whole window adapts when `NSApp.appearance` flips.
//
// Onboarding palette: #1047: each token pairs the exact pre-dark light value with a dark night-comfort value via `Color.stDynamic`. `obRainbow` is the brand signature and stays vivid in both modes. `obButtonFill` / `obKeycapTop` are new role tokens (see note below) that resolve a light/dark conflict: `obTextPrimary` was doubling as both heading text AND a primary-button background with white text — inverting it would make that white text vanish on dark, so the button-fill role is now its own token.
//
// Text contrast: #4804 (founder 2026-12-13) moved the quiet, accent link, status and setup text colors along their own hue until each reaches at least 4.6:1 on every surface it sits on, so small text meets WCAG AA (4.5:1).

extension Color {
  // Settings surfaces
  /// Settings page background (#f8f5ff / #131019).
  static let stPageBg = stDynamic(
    lightRGB: (0.973, 0.961, 1.0, 1), darkRGB: (0.075, 0.063, 0.098, 1))
  /// Card surface (#ffffff / #201b2b).
  static let stSectionBg = stDynamic(
    lightRGB: (1, 1, 1, 1), darkRGB: (0.125, 0.106, 0.169, 1))
  /// Sidebar card (#e8e2f5 / #1a1623).
  static let stSidebarBg = stDynamic(
    lightRGB: (0.91, 0.886, 0.961, 1), darkRGB: (0.102, 0.086, 0.137, 1))
  /// Window canvas (#ddd5ee / #0d0b12).
  ///
  /// The window canvas BEHIND the two floating frame cards (sidebar + content). Deliberately darker than every card surface so both panels read as raised, uniformly-inset cards on a common ground (founder, 2026-07-03: sidebar and content as two equal, equally-spaced bordered cards).
  static let stWindowBg = stDynamic(
    lightRGB: (0.867, 0.835, 0.933, 1), darkRGB: (0.051, 0.043, 0.071, 1))
  // Sunlit
  /// Sunlit canvas shade between the window cards (#a994d6). Light only: dark draws each site's own fill.
  ///
  /// #5452 (founder 2026-12-17): light mode is Sunlit, the website's lavender wall with still rosy-peach sunrise rays (mock v2 after the Skydive review). The four stSunlit wall colors paint the backdrop pictures through scripts/design/generate-sunlit-art.py; the shade colors are also the plain lavender drawn when Reduce transparency or Increase contrast is on. Dark values repeat today's dark surfaces and are never drawn.
  static let stSunlitCanvasShade = stDynamic(
    lightRGB: (0.663, 0.58, 0.839, 1), darkRGB: (0.051, 0.043, 0.071, 1))
  /// Sunlit canvas sunlight (#f3c7be).
  static let stSunlitCanvasSun = stDynamic(
    lightRGB: (0.953, 0.78, 0.745, 1), darkRGB: (0.051, 0.043, 0.071, 1))
  /// Sunlit page shade under pages, the sidebar, sheets and pop-ups (#dcd5f0).
  static let stSunlitPageShade = stDynamic(
    lightRGB: (0.863, 0.835, 0.941, 1), darkRGB: (0.075, 0.063, 0.098, 1))
  /// Sunlit page sunlight (#fcdad2).
  static let stSunlitPageSun = stDynamic(
    lightRGB: (0.988, 0.855, 0.824, 1), darkRGB: (0.075, 0.063, 0.098, 1))
  /// A card on a Sunlit backdrop: frosted, 71% (#fffbfd at 71%). Drawn through SunlitCardStyle, never on a surface that floats over other apps.
  ///
  /// Dark is never drawn (SunlitCardStyle returns the site's own fill in dark); it repeats stSectionBg dark because every color needs a pair.
  static let stFrostedCardBg = stDynamic(
    lightRGB: (1, 0.984, 0.992, 0.71), darkRGB: (0.125, 0.106, 0.169, 1))
  /// The ground under a selected choice's tint in the plain look (SunlitSelectedFill): stFrostedCardBg composited over stSunlitPageShade (#f5f0f9).
  static let stSunlitCardPlain = stDynamic(
    lightRGB: (0.96, 0.941, 0.977, 1), darkRGB: (0.125, 0.106, 0.169, 1))
  /// Escape-recovery and learned-word pill fill, lavender end of its sunrise gradient (#f8f5fe). Dark is the pill's dark fill.
  ///
  /// Opaque, and light enough that every light countdown color keeps 3:1 (EscapeRecoveryPillLayoutTests measures both ends).
  static let pillSunlitShade = stDynamic(
    lightRGB: (0.973, 0.961, 0.996, 1), darkRGB: (0.078, 0.078, 0.11, 1))
  /// The pill gradient's peach end, top right (#fef4ef). Dark is the pill's dark fill.
  static let pillSunlitSun = stDynamic(
    lightRGB: (0.996, 0.957, 0.937, 1), darkRGB: (0.078, 0.078, 0.11, 1))
  // Settings text
  /// Titles, labels and reading copy (#0f0a1a / #ece9f4).
  ///
  /// Primary is the reading-copy colour: near-black in light, near-white in dark. The dark value is capped below pure white (~92%) to limit halation on the night-comfort surfaces while staying markedly crisper than the secondary grey.
  static let stTextPrimary = stDynamic(
    lightRGB: (0.059, 0.039, 0.102, 1), darkRGB: (0.925, 0.914, 0.957, 1))
  /// Secondary text (#4a3d60 / #aaa2bf).
  static let stTextSecondary = stDynamic(
    lightRGB: (0.29, 0.239, 0.376, 1), darkRGB: (0.667, 0.635, 0.749, 1))
  /// Quiet text and disabled labels (#605479 / #928ca4).
  static let stTextTertiary = stDynamic(
    lightRGB: (0.378, 0.331, 0.473, 1), darkRGB: (0.574, 0.549, 0.645, 1))
  /// Quiet grey for bars in graphics, never text: History playback bars not yet played, the memory-in-use bar and its legend dot on model size cards (#6b5e86 / #7a7290).
  ///
  /// Keeps the pre-#4804 quiet grey for bars drawn next to stAccent or stWarning bars, so the two stay easy to tell apart after stTextTertiary was raised for text contrast.
  static let stGraphicQuiet = stDynamic(
    lightRGB: (0.42, 0.369, 0.525, 1), darkRGB: (0.478, 0.447, 0.565, 1))
  // Settings status
  /// Warning orange for bars and dots in graphics, never text: the warned size bar and its legend dot on model size cards (#cc7000 / #e6b766).
  ///
  /// Keeps the pre-#4804 warning orange where it is drawn beside an stGraphicQuiet bar, so the two stay easy to tell apart after stWarning was darkened for text contrast.
  static let stGraphicWarning = stDynamic(
    lightRGB: (0.8, 0.439, 0.0, 1), darkRGB: (0.902, 0.718, 0.4, 1))
  // Settings text
  /// Descriptions (#332d47 / #d5d1e2).
  ///
  /// Reading-copy body: a "whiter grey" — clearly brighter than the secondary grey (which the founder disliked), sitting just under the near-white primary of labels/titles so descriptions read calm but not dim (#1296 pass).
  static let stTextBody = stDynamic(
    lightRGB: (0.2, 0.176, 0.278, 1), darkRGB: (0.835, 0.82, 0.886, 1))
  // Settings accent
  /// Brand purple for TEXT and OUTLINES only (#6c22eb / #a78bfa). Light is one step deeper than the brand #7c3aed so link text passes 4.5:1 (#4804).
  static let stAccent = stDynamic(
    lightRGB: (0.423, 0.132, 0.92, 1), darkRGB: (0.655, 0.545, 0.98, 1))
  /// Faint accent wash behind outlined controls and badges.
  static let stAccentLight = stDynamic(
    lightRGB: (0.486, 0.227, 0.929, 0.09), darkRGB: (0.655, 0.545, 0.98, 0.16))
  /// FILLED selected surfaces that carry white text (#7c3aed / #8b46f0).
  ///
  /// Solid brand purple for FILLED selected surfaces that carry white text/glyphs (segmented pills, filled check badges). Stays the darker brand #7c3aed in BOTH modes — the desaturated lavender `stAccent` is for text/outlines only; as a fill under white it reads washed-out (founder, 2026-07-03). Dark mode lifts it a hair (#8b46f0) so the pill still pops on the night surface.
  static let stAccentSolid = stDynamic(
    lightRGB: (0.486, 0.227, 0.929, 1), darkRGB: (0.545, 0.275, 0.941, 1))
  /// A filled button's fill while the pointer is on it (#6d28d9 / #7535e0).
  ///
  /// One step darker than `stAccentSolid` in both modes, so the white label keeps 7.1:1 (light) and 6.3:1 (dark). The old hover fill was the lavender `stAccent`, which gave the white label 2.7:1 in dark and no visible change in light (founder approved the darker hover, #4906).
  static let stAccentSolidHover = stDynamic(
    lightRGB: (0.427, 0.157, 0.851, 1), darkRGB: (0.459, 0.208, 0.878, 1))
  // Settings toggle
  /// Switch track when on (#00a366 / #5cc99a).
  static let stToggleOn = stDynamic(
    lightRGB: (0.0, 0.639, 0.4, 1), darkRGB: (0.361, 0.788, 0.604, 1))
  /// Switch track when off (#9b8eb8 / #4a4360).
  static let stToggleOff = stDynamic(
    lightRGB: (0.608, 0.557, 0.722, 1), darkRGB: (0.29, 0.263, 0.376, 1))
  // Settings status
  /// Success. Status (semantic — use these, not raw .red/.green/.orange) (#006841 / #5cc99a).
  static let stSuccess = stDynamic(
    lightRGB: (0.0, 0.407, 0.255, 1), darkRGB: (0.361, 0.788, 0.604, 1))
  /// Warning (#884b00 / #e6b766).
  static let stWarning = stDynamic(
    lightRGB: (0.534, 0.293, 0.0, 1), darkRGB: (0.902, 0.718, 0.4, 1))
  /// Warning wash behind warning notices.
  static let stWarningSoft = stDynamic(
    lightRGB: (0.8, 0.439, 0.0, 0.1), darkRGB: (0.902, 0.718, 0.4, 0.14))
  /// Error and destructive actions (#a43125 / #ef7c89).
  static let stError = stDynamic(
    lightRGB: (0.645, 0.192, 0.145, 1), darkRGB: (0.937, 0.486, 0.537, 1))
  // Speakers
  /// Speaker 1 (blue): turn name and bar (#2f6fd0 / #6fa8f7).
  ///
  /// Six speaker colors (founder, #4611, 2026-11-16): a turn's name and the thin bar beside its words. Speakers take them in order of first appearance; a seventh reuses the first. Not status colors: never use them for success, warning or error.
  static let stSpeaker1 = stDynamic(
    lightRGB: (0.184, 0.435, 0.816, 1), darkRGB: (0.435, 0.659, 0.969, 1))
  /// Speaker 2 (amber): turn name and bar (#b07800 / #e9b54e).
  static let stSpeaker2 = stDynamic(
    lightRGB: (0.69, 0.471, 0.0, 1), darkRGB: (0.914, 0.71, 0.306, 1))
  /// Speaker 3 (teal): turn name and bar (#0e8f80 / #45cdbb).
  static let stSpeaker3 = stDynamic(
    lightRGB: (0.055, 0.561, 0.502, 1), darkRGB: (0.271, 0.804, 0.733, 1))
  /// Speaker 4 (pink): turn name and bar (#c23c82 / #f27db7).
  static let stSpeaker4 = stDynamic(
    lightRGB: (0.761, 0.235, 0.51, 1), darkRGB: (0.949, 0.49, 0.718, 1))
  /// Speaker 5 (coral): turn name and bar (#c85a1e / #f29a64).
  static let stSpeaker5 = stDynamic(
    lightRGB: (0.784, 0.353, 0.118, 1), darkRGB: (0.949, 0.604, 0.392, 1))
  /// Speaker 6 (indigo): turn name and bar (#5b4bd6 / #a99bfa).
  static let stSpeaker6 = stDynamic(
    lightRGB: (0.357, 0.294, 0.839, 1), darkRGB: (0.663, 0.608, 0.98, 1))
  // Overlay pills
  /// The learned-word pill's icon glyph and Undo word (#6b2bcc / #c4a8ff).
  ///
  /// Brand purple for TEXT and GLYPHS on a floating pill, tuned to read on the opaque `PillPalette` fills in both appearances (founder #4675: layout from the approved mock, colors from this book). Not the settings accent: the pill sits on its own opaque ground, and the dark value is lighter so the small Undo word keeps its contrast.
  static let pillAccent = stDynamic(
    lightRGB: (0.42, 0.169, 0.8, 1), darkRGB: (0.769, 0.659, 1.0, 1))
  /// The wash behind the learned-word pill's icon disc and Undo button.
  ///
  /// A translucent wash over the pill's own opaque fill, so the composited color is the same wherever the pill floats.
  static let pillAccentWash = stDynamic(
    lightRGB: (0.486, 0.227, 0.929, 0.1), darkRGB: (0.545, 0.361, 0.929, 0.3))
  /// The quieter second line of a pill and its icon-less buttons, such as the learned-word pill's subtitle and ×.
  ///
  /// Black or white at a fixed opacity over the pill's own opaque fill (`PillPalette`), so it reads as the pill's text one step quieter in either appearance.
  static let pillSecondaryText = stDynamic(
    lightRGB: (0, 0, 0, 0.55), darkRGB: (1, 1, 1, 0.62))
  /// The hover fill of a quiet round pill button such as the learned-word pill's ×.
  ///
  /// A translucent fill over the pill's own opaque ground, so the composited color is the same wherever the pill floats.
  static let pillQuietHover = stDynamic(
    lightRGB: (0, 0, 0, 0.08), darkRGB: (1, 1, 1, 0.14))
  /// The Capsule recording pill's clock.
  ///
  /// #5354 Tune-up (approved Focus board): white at 80 %, so the clock reads one step quieter than the lips. The same in both appearances because the Capsule is always dark.
  static let pillClockText = stDynamic(
    lightRGB: (1, 1, 1, 0.8), darkRGB: (1, 1, 1, 0.8))
  /// The Capsule recording pill's 0.75 pt edge line.
  ///
  /// #5354 Tune-up: replaces the rainbow line under the Capsule recording pill. Always dark, so one value.
  static let pillCapsuleEdge = stDynamic(
    lightRGB: (1, 1, 1, 0.14), darkRGB: (1, 1, 1, 0.14))
  /// The Capsule recording pill's 1 pt inner top highlight.
  ///
  /// #5354 Tune-up: a faint light along the top inside edge, so the dark pill reads as a raised object on any background.
  static let pillCapsuleHighlight = stDynamic(
    lightRGB: (1, 1, 1, 0.06), darkRGB: (1, 1, 1, 0.06))
  // Settings controls
  /// Every field, picker box and segmented track (#f6f4fb / #2a2536).
  ///
  /// One fill for all of them, so a control reads the same wherever it sits. The dark value is the mockup's purple-grey (#2a2536, the card lifted 7% toward lavender), replacing the near-black boxes (founder, 2026-10-03: "I want these color boxes. I don't like the black"). The border below keeps a typable field obvious (founder, 2026-09-10: "the top box isn't obvious it's editable").
  static let stInputBg = stDynamic(
    lightRGB: (0.965, 0.957, 0.984, 1), darkRGB: (0.165, 0.145, 0.212, 1))
  /// Border of typable fields and picker boxes.
  static let stInputBorder = stDynamic(
    lightRGB: (0.541, 0.169, 0.886, 0.2), darkRGB: (0.722, 0.667, 0.839, 0.3))
  // Settings dividers
  /// Row dividers and hairlines.
  static let stDivider = stDynamic(
    lightRGB: (0.541, 0.169, 0.886, 0.08), darkRGB: (0.722, 0.667, 0.839, 0.14))
  // Onboarding backgrounds
  /// Onboarding window background.
  static let obSurface = stDynamic(
    lightRGB: (0.941, 0.925, 0.976, 1), darkRGB: (0.125, 0.106, 0.169, 1))
  /// Onboarding card surface.
  static let obCardBg = stDynamic(
    lightRGB: (1, 1, 1, 1), darkRGB: (0.145, 0.122, 0.216, 1))
  // Onboarding text
  /// Onboarding headings and primary text.
  static let obTextPrimary = stDynamic(
    lightRGB: (0.059, 0.039, 0.102, 1), darkRGB: (0.91, 0.894, 0.945, 1))
  /// Onboarding secondary text.
  static let obTextSecondary = stDynamic(
    lightRGB: (0.29, 0.239, 0.376, 1), darkRGB: (0.667, 0.635, 0.749, 1))
  /// Onboarding quiet text.
  static let obTextTertiary = stDynamic(
    lightRGB: (0.39, 0.344, 0.473, 1), darkRGB: (0.574, 0.549, 0.645, 1))
  /// Primary onboarding button fill.
  ///
  /// Primary button fill — dark in light mode (near-black brand fill), a rich purple in dark mode. White button text reads on both (≈5.8:1 on dark).
  static let obButtonFill = stDynamic(
    lightRGB: (0.059, 0.039, 0.102, 1), darkRGB: (0.42, 0.31, 0.82, 1))
  /// Raised keycap face in the shortcut steps.
  ///
  /// Keycap top — the raised key face; white in light, a light-violet face in dark so the key still reads as a key against the dark window.
  static let obKeycapTop = stDynamic(
    lightRGB: (1, 1, 1, 1), darkRGB: (0.18, 0.155, 0.255, 1))
  // Onboarding brand
  /// Onboarding accent.
  static let obAccent = stDynamic(
    lightRGB: (0.442, 0.161, 0.923, 1), darkRGB: (0.655, 0.545, 0.98, 1))
  /// Onboarding accent wash.
  static let obAccentSoft = stDynamic(
    lightRGB: (0.486, 0.227, 0.929, 0.1), darkRGB: (0.655, 0.545, 0.98, 0.16))
  // Onboarding semantic
  /// Onboarding success.
  static let obSuccess = stDynamic(
    lightRGB: (0.0, 0.784, 0.502, 1), darkRGB: (0.361, 0.788, 0.604, 1))
  /// Onboarding success wash.
  static let obSuccessSoft = stDynamic(
    lightRGB: (0.0, 0.784, 0.502, 0.1), darkRGB: (0.361, 0.788, 0.604, 0.16))
  /// Onboarding success text.
  static let obSuccessText = stDynamic(
    lightRGB: (0.0, 0.419, 0.261, 1), darkRGB: (0.361, 0.788, 0.604, 1))
  /// Onboarding warning.
  static let obWarning = stDynamic(
    lightRGB: (0.902, 0.761, 0.0, 1), darkRGB: (0.902, 0.718, 0.4, 1))
  /// Onboarding error.
  static let obError = stDynamic(
    lightRGB: (0.902, 0.145, 0.227, 1), darkRGB: (0.937, 0.486, 0.537, 1))
  /// Onboarding error wash.
  static let obErrorSoft = stDynamic(
    lightRGB: (0.902, 0.145, 0.227, 0.1), darkRGB: (0.937, 0.486, 0.537, 0.16))
  // Onboarding borders
  /// Onboarding card borders.
  static let obBorder = stDynamic(
    lightRGB: (0.541, 0.169, 0.886, 0.06), darkRGB: (0.722, 0.667, 0.839, 0.14))
  // First-run Setup
  /// Setup quiet text (eyebrows, hints). Mockup t3, raised from obTextTertiary to pass 4.5:1 on obSurface and obCardBg in both modes.
  static let firstRunTextTertiary = stDynamic(
    lightRGB: (0.394, 0.34, 0.495, 1), darkRGB: (0.627, 0.596, 0.714, 1))
  /// Setup success text (key valid, checks). Mockup success-text, 4.5:1 on light cards.
  static let firstRunSuccessText = stDynamic(
    lightRGB: (0, 0.421, 0.266, 1), darkRGB: (0.361, 0.788, 0.604, 1))
  /// Setup error text (failed key check, download stopped). Mockup error-text, 4.5:1.
  static let firstRunErrorText = stDynamic(
    lightRGB: (0.718, 0.108, 0.176, 1), darkRGB: (0.937, 0.486, 0.537, 1))
  /// Setup primary button fill while hovered.
  static let firstRunButtonHover = stDynamic(
    lightRGB: (0.169, 0.133, 0.251, 1), darkRGB: (0.486, 0.38, 0.871, 1))
  /// Setup small accent button fill while hovered (permission and recovery buttons). Dark is lighter than obAccent so firstRunOnAccent text keeps 9.0:1; firstRunButtonHover gave 4.07:1 there (#4590).
  static let firstRunSmallButtonHover = stDynamic(
    lightRGB: (0.169, 0.133, 0.251, 1), darkRGB: (0.745, 0.659, 1.0, 1))
  /// Setup primary button fill while it cannot be pressed.
  static let firstRunButtonDisabled = stDynamic(
    lightRGB: (0.89, 0.871, 0.925, 1), darkRGB: (0.212, 0.188, 0.278, 1))
  /// Text on firstRunButtonDisabled (4.26:1 in both modes; disabled controls are exempt from WCAG 1.4.3, kept readable).
  static let firstRunButtonDisabledText = stDynamic(
    lightRGB: (0.435, 0.38, 0.537, 1), darkRGB: (0.604, 0.573, 0.69, 1))
  /// Text or icon on an obAccent fill (selected tab, step dot).
  static let firstRunOnAccent = stDynamic(
    lightRGB: (1.0, 1.0, 1.0, 1), darkRGB: (0.082, 0.071, 0.11, 1))
  /// Setup accent wash (selected card, greeting bubble). Dark alpha 0.12 instead of obAccentSoft 0.16 so text on it keeps 4.5:1.
  static let firstRunAccentSoft = stDynamic(
    lightRGB: (0.486, 0.227, 0.929, 0.1), darkRGB: (0.655, 0.545, 0.98, 0.12))
  /// Setup hairline (mockup --rule): unreached step-strip segments, dividers and keycap edges. obBorder (accent at 6%) is too faint for these.
  static let firstRunRule = stDynamic(
    lightRGB: (0.0, 0.0, 0.0, 0.1), darkRGB: (1.0, 1.0, 1.0, 0.12))
  // First-run film (film scenes only)
  /// Closing film Mac desktop (#4528 chunk E): wallpaper gradient, top-left stop (mockup --wall, 160deg).
  static let firstRunFilmWallTop = stDynamic(
    lightRGB: (0.796, 0.725, 0.965, 1.0), darkRGB: (0.173, 0.137, 0.337, 1.0))
  /// Film wallpaper gradient, middle stop at 55% (mockup --wall).
  static let firstRunFilmWallMid = stDynamic(
    lightRGB: (0.604, 0.722, 0.949, 1.0), darkRGB: (0.114, 0.169, 0.341, 1.0))
  /// Film wallpaper gradient, bottom-right stop (mockup --wall).
  static let firstRunFilmWallBottom = stDynamic(
    lightRGB: (0.953, 0.761, 0.855, 1.0), darkRGB: (0.231, 0.129, 0.251, 1.0))
  /// Film menu bar fill over the wallpaper (mockup --menubar).
  static let firstRunFilmMenuBar = stDynamic(
    lightRGB: (1, 1, 1, 0.55), darkRGB: (0.118, 0.102, 0.157, 0.6))
  /// Film menu bar text and the held-key label (mockup --menuink).
  static let firstRunFilmMenuInk = stDynamic(
    lightRGB: (0.114, 0.106, 0.133, 1.0), darkRGB: (0.933, 0.918, 0.957, 1.0))
  /// Film Dock shelf fill (mockup --dockbg).
  static let firstRunFilmDock = stDynamic(
    lightRGB: (1, 1, 1, 0.45), darkRGB: (0.157, 0.141, 0.204, 0.55))
  /// Film active window close light (gen_film.py lights nth-child(1) #FF5F57).
  static let firstRunFilmLightRed = stDynamic(
    lightRGB: (1.0, 0.373, 0.341, 1.0), darkRGB: (1.0, 0.373, 0.341, 1.0))
  /// Film active window minimize light (gen_film.py lights nth-child(2) #FEBC2E).
  static let firstRunFilmLightYellow = stDynamic(
    lightRGB: (0.996, 0.737, 0.18, 1.0), darkRGB: (0.996, 0.737, 0.18, 1.0))
  /// Film active window zoom light (gen_film.py lights nth-child(3) #28C840).
  static let firstRunFilmLightGreen = stDynamic(
    lightRGB: (0.157, 0.784, 0.251, 1.0), darkRGB: (0.157, 0.784, 0.251, 1.0))
  /// Film Slack window sidebar (gen_film.py slack mwin #4A154B).
  static let firstRunFilmSlack = stDynamic(
    lightRGB: (0.29, 0.082, 0.294, 1.0), darkRGB: (0.29, 0.082, 0.294, 1.0))
  /// Film wash behind the misheard word (mockup #fc56851c).
  static let firstRunFilmMistakeWash = stDynamic(
    lightRGB: (0.988, 0.337, 0.522, 0.11), darkRGB: (0.988, 0.337, 0.522, 0.11))
  /// Film misheard word text (mockup #b12755; dark raised to #e07397 for 4.5:1 on the washed card, #4804).
  static let firstRunFilmMistakeText = stDynamic(
    lightRGB: (0.694, 0.153, 0.333, 1.0), darkRGB: (0.879, 0.452, 0.594, 1))
  /// Film line through the misheard word (mockup #d4436b).
  static let firstRunFilmMistakeStrike = stDynamic(
    lightRGB: (0.831, 0.263, 0.42, 1.0), darkRGB: (0.831, 0.263, 0.42, 1.0))
}

// MARK: - Fonts (SF Pro)
//
// One small type scale, four roles, used across every Settings page: stSectionHeader — the small uppercased eyebrow above a card/group. stRowTitle — the lead line of a row (control name, engine name). stBody — descriptions + explainer paragraphs (the reading copy). stHelper — captions, hints, status, footnotes (the quiet microcopy). Hierarchy comes from SIZE + WEIGHT, not colour: titles and body share the near-white primary colour so a page never has a bright paragraph shouting over a dim title. Only stHelper steps down to a quieter colour.
//
// 14pt is the FLOOR for every piece of Settings text — nothing renders smaller (founder directive 2026-07-03). Hierarchy is built UP from 14 with weight and the title size bump, never down with a smaller size.

extension Font {
  /// Section eyebrow: uppercased label above a card or group ("ON THIS MAC").
  static let stSectionHeader = Font.system(size: 14, weight: .semibold)
  /// Row / control title: the lead line of a whole section/card (its subject, e.g. "AI Polish", an engine name). Used sparingly, one per section.
  static let stRowTitle = Font.system(size: 16, weight: .semibold)
  /// Sub-row / control label: the lead line of a control row inside a section (e.g. "Language suggestions"). Emphasis via weight, not a bigger size.
  static let stRowLabel = Font.system(size: 14, weight: .semibold)
  /// Reading-copy body: descriptions and multi-sentence explainers. Regular weight, primary (near-white) colour, one uniform size everywhere.
  static let stBody = Font.system(size: 14, weight: .regular)
  /// Caption / hint / status microcopy: footnotes, link hints, status lines. Same 14pt floor as body; it reads quieter through colour, not size.
  static let stHelper = Font.system(size: 14)
  /// History day heading ("Sunday, November 15"), as the approved diary mock draws it (founder 2026-11-15, #4611). History only.
  static let stDayTitle = Font.system(size: 26, weight: .bold)
  /// The dictated words on a History dictation card, larger than settings body copy because they are the card's content (founder 2026-11-15, #4611). History only.
  static let stCardText = Font.system(size: 16, weight: .regular)
  /// A settings row's short grey line under its name (#3385). Held at the 14pt floor by founder decision (2026-10-02) rather than the mockup's 13px; kept as its own token so the row line has one owner.
  static let stRowHelper = Font.system(size: 14)
  /// The heading of a Transcribe a File page ("Ready when you are") and the big numbers on its Working page (founder 2026-12-22, #5613).
  static let stPageTitle = Font.system(size: 26, weight: .bold)
  /// The same heading near the smallest window, and the title of an engine or a problem inside a card or sheet (#5613).
  static let stPageTitleShort = Font.system(size: 20, weight: .bold)
  /// The one line under a Transcribe a File page heading (#5613).
  static let stPageSubtitle = Font.system(size: 15, weight: .regular)
  /// The name of a large card on a Transcribe a File page: a feature card, the chosen file, the time a run needs (#5613).
  static let stCardTitle = Font.system(size: 17, weight: .semibold)
  /// The big word count on the star card (approved mock-up 2026-12-21, #5582). One number, never a sentence.
  static let stCelebrationNumber = Font.system(size: 44, weight: .heavy)
  /// The line under the star card's big number (#5582).
  static let stCelebrationTitle = Font.system(size: 18, weight: .bold)
  /// Onboarding step headline.
  static let obDisplay = Font.system(size: 22, weight: .heavy, design: .rounded)
  /// Onboarding subheading and button text.
  static let obSubheading = Font.system(size: 14, weight: .semibold)
  /// Onboarding body copy.
  static let obBody = Font.system(size: 14, weight: .regular)
  /// Onboarding caption.
  static let obCaption = Font.system(size: 12, weight: .regular)
  /// Onboarding small caption.
  static let obCaptionSmall = Font.system(size: 11, weight: .regular)
  /// Onboarding label.
  static let obLabel = Font.system(size: 13, weight: .medium)
  /// Setup big number (the speed card).
  static let firstRunHero = Font.system(size: 64, weight: .heavy, design: .rounded)
  /// Setup screen title.
  static let firstRunDisplay = Font.system(size: 28, weight: .heavy, design: .rounded)
  /// Setup card title and film caption title.
  static let firstRunTitle = Font.system(size: 20, weight: .heavy, design: .rounded)
  /// Setup practice sentence the person reads aloud.
  static let firstRunSay = Font.system(size: 17, weight: .semibold)
  /// Setup reading copy under a title.
  static let firstRunBody = Font.system(size: 15, weight: .regular)
  /// Setup primary button text (founder 2026-11-13).
  static let firstRunButton = Font.system(size: 19, weight: .bold, design: .rounded)
  /// Setup card name and option name, and the star card's button (#5582).
  static let firstRunLabel = Font.system(size: 15, weight: .semibold)
  /// Setup card detail lines, hints and film caption subtitle.
  static let firstRunCaption = Font.system(size: 13, weight: .regular)
  /// Setup uppercase eyebrow and badge (RECOMMENDED).
  static let firstRunEyebrow = Font.system(size: 11, weight: .semibold)
  /// Text of a recording pill notice (bubble or strip).
  ///
  /// #4841, approved mockup 2026-11-22 (Option 2): the notice bubble beside the Capsule and Level Rail and the strip inside the Reading Well.
  static let pillNotice = Font.system(size: 11, weight: .semibold)
}

// MARK: - Layout (points)

enum SettingsLayout {
  /// Corner radius of a settings card.
  static let sectionRadius: CGFloat = 14
  /// Horizontal padding inside a settings row.
  static let rowPaddingH: CGFloat = 14
  /// Vertical padding inside a settings row.
  static let rowPaddingV: CGFloat = 12
  /// Gap between settings cards.
  static let sectionSpacing: CGFloat = 18
  /// Gap above the first content card.
  ///
  /// Gap between the top bar and the first content card (the page-header card), so the bar reads as chrome and the header as the first content object.
  static let contentTop: CGFloat = 18
  /// Page side margin.
  static let contentH: CGFloat = 24
  /// Page bottom margin.
  static let contentBottom: CGFloat = 32
  /// Corner radius of the two window frame cards.
  ///
  /// Two-card window frame (#1296): the sidebar card and content card are each inset from the window edge by `windowFrameInset` and separated from one another by the same value, so the spacing reads uniform on all sides. Their corner radius is a touch larger than the inner setting cards so the frame cards clearly contain the content cards rather than competing with them.
  static let windowCardRadius: CGFloat = 18
  /// Inset of the frame cards from the window edge and from each other.
  static let windowFrameInset: CGFloat = 14
  /// Smallest click region of a control, in each direction.
  ///
  /// Apple's macOS minimum control size (Human Interface Guidelines, Accessibility: default 28 x 28 pt, minimum 20 x 20 pt), #4545. `minimumHitRegion()` widens a smaller icon button's click and accessibility region to it without changing layout or look.
  static let minimumHitTarget: CGFloat = 20
}

enum SettingsPR1Layout {
  /// Dictation Settings dense row padding.
  ///
  /// #3385: density belongs to Dictation Settings, not every shared consumer.
  static let rowPaddingV: CGFloat = 10
  /// Dictation Settings dense heading gap.
  static let headingGap: CGFloat = 8
}

enum PillNoticeLayout {
  /// Gap between the recording pill and its notice bubble.
  ///
  /// #4841 Option 2: a separate bubble 4 pt from the pill, below it at Top and above it at Bottom.
  static let gap: CGFloat = 4
  /// Top and bottom padding inside a pill notice bubble.
  static let paddingV: CGFloat = 8
  /// Side padding inside a pill notice bubble.
  static let paddingH: CGFloat = 12
  /// Gap between the notice mark and its text.
  static let iconGap: CGFloat = 6
  /// Widest a Level Rail notice bubble may be, inside the rail's 288 pt panel.
  ///
  /// #4841 §14 Q2: the Capsule bubble takes the Capsule's own 185 pt width so the window never widens; the rail bubble is capped narrower than its panel so it reads as a bubble, not a second pill.
  static let railMaxWidth: CGFloat = 210
  /// Corner radius of a recording pill notice bubble.
  ///
  /// #4841 approved mockup (Option 2, founder 2026-11-22): a 13 pt rounded bubble in the pill's solid dark fill. Scoped to this one part; it is not a general radius.
  static let radius: CGFloat = 13
  /// Width of the amber edge on a strong (15 s) silent-mic notice.
  static let strongEdge: CGFloat = 1
}

enum DesignRadius {
  /// Smallest radius.
  static let xs: CGFloat = 4
  /// Small radius.
  static let sm: CGFloat = 6
  /// Default small surface (the most-used radius).
  static let md: CGFloat = 8
  /// Medium-large radius.
  static let lg: CGFloat = 10
  /// Large radius.
  static let xl: CGFloat = 12
  /// Largest scale radius.
  static let xxl: CGFloat = 16
}

enum DesignSpacing {
  /// Hairline gaps.
  static let xxs: CGFloat = 2
  /// Tight gaps inside a control.
  static let xs: CGFloat = 4
  /// Icon-to-label gaps.
  static let sm: CGFloat = 6
  /// Default stack gap (the most-used spacing).
  static let md: CGFloat = 8
  /// Gap between related controls.
  static let lg: CGFloat = 10
  /// Gap between groups inside a card.
  static let xl: CGFloat = 12
  /// Gap between unrelated blocks.
  static let xxl: CGFloat = 16
  /// Page-level separation.
  static let xxxl: CGFloat = 24
}

// MARK: - Motion

enum DesignMotion {
  /// Small state changes.
  static let quick = Animation.easeInOut(duration: 0.15)
  /// Short transitions.
  static let brisk = Animation.easeInOut(duration: 0.25)
  /// Default transition (the most-used duration).
  static let standard = Animation.easeInOut(duration: 0.3)
  /// Larger panels appearing or moving.
  static let gentle = Animation.easeInOut(duration: 0.35)
  /// Setup screen entering (slide and fade).
  ///
  /// The approved mockup's --ease-out, cubic-bezier(.22,1,.36,1): fast start, long settle.
  static let firstRunScreenIn = Animation.timingCurve(0.22, 1, 0.36, 1, duration: 0.32)
  /// Setup card, caption or check rising into place.
  ///
  /// The approved mockup (the founder's source of truth, 2026-11-12) rises rows and cards with obRise 0.4s on cubic-bezier(.22,1,.36,1).
  static let firstRunRise = Animation.timingCurve(0.22, 1, 0.36, 1, duration: 0.4)
}
