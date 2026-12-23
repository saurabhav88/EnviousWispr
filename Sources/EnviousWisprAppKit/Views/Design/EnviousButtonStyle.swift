import SwiftUI

// The app's button parts (#4506 Phase 2 PR 2): one style, one face, one label and two glyph
// adapters. DESIGN.md "Approved parts" names them; this file owns their paint.

// MARK: - Style

/// A branded action button for settings sheets and rows.
///
/// **Enabled and disabled must not look alike.** The bordered style this
/// replaced rendered both as low-contrast grey on this surface, and every row's
/// button genuinely disables while any other install runs — so the state that
/// mattered was the state that could not be read.
///
/// **And the SYSTEM prominent style is not a substitute, measured rather than
/// assumed.** `.borderedProminent` renders accent-filled inside the sheet and
/// plain grey on the settings page, in the same build, from the same modifier —
/// so a button's affordance depended on which container it landed in. Owning the
/// fill, border and hover here makes the appearance a property of the control
/// rather than of its surroundings.
///
/// #4506: a `PrimitiveButtonStyle`, not a `ButtonStyle`. Every action button was a `Button` with
/// `.buttonStyle(.plain)`, and `PlainButtonStyle` is itself a `PrimitiveButtonStyle` whose pressed
/// dimming and disabled half-strength opacity are drawn by the system. This style delegates both
/// to an inner real `Button` with `.plain` instead of re-drawing them by guessed values. The face
/// paints; the inner button presses, dims and activates. Disabled paint is compared in the design
/// render captures; pressed paint is compared in Live UAT (plan §11.1).
struct EnviousButtonStyle: PrimitiveButtonStyle {
  var emphasis: EnviousButtonFace.Emphasis = .outlined
  /// Nil: the surrounding screen's shape (`EnvironmentValues.enviousButtonShape`).
  var shape: EnviousButtonFace.Shape? = nil
  var size: EnviousButtonFace.Size = .regular
  /// The legacy paint switch: the caller's own `isEnabled`, which decides the enabled or
  /// disabled colours. It never enables anything: activation and hover follow the effective
  /// environment (`.disabled` on this button or any parent).
  var paintsEnabled = true

  func makeBody(configuration: Configuration) -> some View {
    // **The ROLE, not just the colour.** `emphasis` decides how this looks;
    // `role` is what AppKit and VoiceOver read, and the system `Button`s this
    // replaced supplied it. Carrying the tone visually while dropping the
    // semantics would leave an irreversible action indistinguishable from an
    // ordinary one to anyone not looking at the pixels -- which is the same
    // defect as the grey Delete button, one sense over (cloud review, #2447).
    Button(role: configuration.role, action: configuration.trigger) {
      configuration.label
        .modifier(
          EnviousButtonFace(
            emphasis: Self.paint(for: configuration.role, emphasis),
            shape: shape, size: size, paintsEnabled: paintsEnabled))
    }
    .buttonStyle(.plain)
  }

  /// The destructive look follows the ROLE only: a destructive role paints destructive whatever
  /// emphasis was asked for, and `.destructive` asked for on a button without that role paints
  /// `outlined`, so red never appears without the meaning VoiceOver reads. A decorative,
  /// non-control instance keeps the destructive look through `EnviousButtonFace` directly.
  static func paint(for role: ButtonRole?, _ emphasis: EnviousButtonFace.Emphasis)
    -> EnviousButtonFace.Emphasis
  {
    if role == .destructive { return .destructive }
    return emphasis == .destructive ? .outlined : emphasis
  }
}

extension View {
  /// A Settings action button: the style, the search-arrival focus adapter every Settings
  /// action button carries (#3482), the keyboard shortcut and the disabled state, in the order
  /// the retired `SettingsActionButton` wrapper applied them (#4506). Apply to the `Button` itself.
  ///
  /// `isEnabled` is the caller's own enabled condition, written once: it picks the enabled or
  /// disabled paint (`EnviousButtonStyle.paintsEnabled`) and disables the button. A parent's
  /// `.disabled` still disables it as well; the paint then stays as `isEnabled` says and only
  /// the system dimming shows, as it did before.
  ///
  /// `shortcut`: Return or Escape for a sheet's confirm and cancel.
  ///
  /// **A parameter rather than something the call site applies, so the shortcut
  /// lands on a control rather than on a wrapper.** Apple documents
  /// `keyboardShortcut(_:modifiers:)` as assigning the shortcut to "the modified
  /// control"; this type is a composite `View`, not a control, so a call site
  /// writing the modifier on the outside is relying on behaviour the
  /// documentation does not describe. Passed in, it is applied to the `Button`
  /// below, which is unambiguously the control.
  ///
  /// The failure this avoids is a silent one: a footer that swapped `Button` for
  /// this type and kept its own modifier still works when CLICKED, so nothing on
  /// screen would say Escape had stopped answering.
  func settingsButton(
    _ emphasis: EnviousButtonFace.Emphasis = .outlined, shape: EnviousButtonFace.Shape? = nil,
    size: EnviousButtonFace.Size = .regular, isEnabled: Bool, shortcut: KeyboardShortcut? = nil
  ) -> some View {
    buttonStyle(
      EnviousButtonStyle(emphasis: emphasis, shape: shape, size: size, paintsEnabled: isEnabled)
    )
    .settingsArrivalFocusControl()
    .modifier(SettingsButtonShortcut(shortcut: shortcut))
    .disabled(!isEnabled)
  }
}

/// Binds `shortcut` to the `Button`, and leaves the shortcut ALONE when there
/// is none.
///
/// **The branch is the fix, not a style choice.** An unconditional
/// `.keyboardShortcut(shortcut)` also runs for `nil`, and a caller that
/// applies its own modifier on the OUTSIDE of this composite then has it
/// overridden from within -- which is how a Cancel button keeps working when
/// clicked and silently stops answering Escape. Found by review on exactly
/// that: the two #2445 sheet footers had their `.cancelAction` and
/// `.defaultAction` cleared by this type's own default.
private struct SettingsButtonShortcut: ViewModifier {
  let shortcut: KeyboardShortcut?

  @ViewBuilder
  func body(content: Content) -> some View {
    if let shortcut {
      content.keyboardShortcut(shortcut)
    } else {
      content
    }
  }
}

// MARK: - Label

/// The words and optional glyphs inside an action button, at the face's type size.
///
/// The label, already resolved. Callers pass a literal to `title:`, which the catalog
/// extracts by its type, or text that is already translated (or is the user's own) to
/// `verbatimTitle:`. There is deliberately no `String` `title:`: a literal would bind to it
/// and ship in English (#3142).
struct EnviousButtonLabel: View {
  let title: String
  var size: EnviousButtonFace.Size = .regular
  /// An optional leading SF Symbol, for the few actions whose glyph does real
  /// work: Preview's play triangle, Refresh's arrows.
  var systemImage: String? = nil
  /// A trailing SF Symbol, for the prototype's "Continue ->" arrow. Separate from
  /// `systemImage`, which leads, because a button can want one, the other, or neither.
  var trailingSystemImage: String? = nil

  init(
    _ title: LocalizedStringResource, size: EnviousButtonFace.Size = .regular,
    systemImage: String? = nil, trailingSystemImage: String? = nil
  ) {
    self.init(
      verbatim: String(localized: title), size: size, systemImage: systemImage,
      trailingSystemImage: trailingSystemImage)
  }

  init(
    verbatim title: String, size: EnviousButtonFace.Size = .regular, systemImage: String? = nil,
    trailingSystemImage: String? = nil
  ) {
    self.title = title
    self.size = size
    self.systemImage = systemImage
    self.trailingSystemImage = trailingSystemImage
  }

  var body: some View {
    HStack(spacing: 5) {
      if let systemImage {
        Image(systemName: systemImage)
          .font(.system(size: 11, weight: .semibold))
          // Decoration. Without this the symbol contributes its own
          // symbol-derived name beside the title, so "Add term" is announced
          // as a plus sign AND the words -- where the `Label` this replaced
          // announced one thing.
          .accessibilityHidden(true)
      }
      Text(title)
        .font(.system(size: size.fontSize, weight: .semibold))
      if let trailingSystemImage {
        Image(systemName: trailingSystemImage)
          .font(.system(size: size.fontSize - 1, weight: .semibold))
          // Decoration, same reason as the leading glyph above: the arrow in "Continue ->"
          // is the shape of the word, not a second thing to announce.
          .accessibilityHidden(true)
      }
    }
  }
}

// MARK: - Face

/// The treatment, with no control around it. Shared so a decorative instance and a real
/// button cannot drift apart visually — which is the whole reason the drop zone draws one
/// at all.
///
/// A decorative instance is an `EnviousButtonLabel` with this face and NO `Button` around it.
/// #2772 chunk 4: the file-import drop zone is itself a button, and the "Choose a file"
/// inside it is what the design draws to say so. Nesting a real `Button` there put TWO
/// actionable controls in one target: `allowsHitTesting(false)` excludes the pointer and
/// says nothing about keyboard focus or accessibility activation, so a VoiceOver user or
/// anyone tabbing still met the inner one. Found by Codex.
struct EnviousButtonFace: ViewModifier {
  /// How loud this button is. `outlined` is a row-level action, `filled` the one
  /// primary on a surface — a hierarchy the system styles could not express here
  /// because their rendering depended on the container.
  /// `destructive` is `outlined` in the error tone, for Clear / Delete / Remove
  /// All. Those sites reached for `.bordered` plus a red `foregroundStyle`,
  /// which on a settings page rendered as grey with red text — the same
  /// "looks disabled" reading that made the Download buttons unreadable, on the
  /// one class of action where a misread is expensive.
  ///
  /// #2772 finding 9: `quiet` is the SECONDARY of the approved Transcribe a File prototype
  /// — a hairline border in the divider tone, no fill, and the ordinary body colour for the
  /// label. Founder: "Secondary (Back): rounded RECTANGLE ... hairline border, no fill,
  /// plain white label. NOT a pill, NO purple border." `outlined` keeps the purple border.
  enum Emphasis { case outlined, filled, destructive, quiet }

  /// Settings and History set their shape through `EnvironmentValues.enviousButtonShape`.
  /// The file-import wizard uses the prototype's rounded rectangle (#2772 finding 9).
  enum Shape { case capsule, roundedRect }

  static var roundedRectangle: RoundedRectangle {
    RoundedRectangle(cornerRadius: 9, style: .continuous)
  }

  /// How big. The label is never under the 14 pt Settings text floor (DESIGN.md Typography): the
  /// sizes differ by height and padding, not by smaller type.
  ///
  /// `regular` is every row, sheet and dense-list action: the COMPACT height. Its label moved
  /// from 12 pt to 14 pt (Controls review item 03, founder 2026-12-19) and its vertical padding
  /// from 6 to 5, so a row keeps about the height it had (16.7 + 10 against 14.3 + 12) while the
  /// words match the 14 pt row text beside them. `medium` and `large` are the prototype's `.btn`
  /// (14px, 8x14) and `.btn.big` (15px, 10x22), which the founder called "visibly larger than
  /// shipped"; the library toolbar is `medium` and stays as it was. `hero` is the one button of
  /// an empty page, Choose a file on Transcribe a File: the founder asked for it larger than
  /// `large` (2026-12-22, #5613).
  enum Size {
    case regular, medium, large, hero

    var fontSize: CGFloat {
      switch self {
      case .regular, .medium: return 14
      case .large: return 15
      case .hero: return 19
      }
    }

    var horizontalPadding: CGFloat {
      switch self {
      case .regular, .medium: return 14
      case .large: return 22
      case .hero: return 34
      }
    }

    var verticalPadding: CGFloat {
      switch self {
      case .regular: return 5
      case .medium: return 8
      case .large: return 10
      case .hero: return 17
      }
    }
  }

  var emphasis: Emphasis = .outlined
  /// Nil: the surrounding screen's shape (`EnvironmentValues.enviousButtonShape`).
  var shape: Shape? = nil
  var size: Size = .regular
  /// The caller's own enabled flag, for paint only. See `EnviousButtonStyle.paintsEnabled`.
  var paintsEnabled = true

  @Environment(\.enviousButtonShape) private var screenShape
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// A PARENT can disable this control without touching `isEnabled`, and then
  /// the two disagree. See `SettingsHover.respondsToPointer`.
  @Environment(\.isEnabled) private var environmentEnabled
  @State private var pointerInside = false

  /// DERIVED, never stored. See `SettingsHover.respondsToPointer`.
  private var hovering: Bool {
    SettingsHover.respondsToPointer(pointerInside, paintsEnabled, environmentEnabled)
  }

  func body(content: Content) -> some View {
    switch shape ?? screenShape {
    case .capsule: painted(content, in: Capsule())
    case .roundedRect: painted(content, in: Self.roundedRectangle)
    }
  }

  /// The one place `shape` becomes geometry, so the fill, the border and the hit target
  /// cannot end up cut from three different outlines.
  ///
  /// #4506: generic over `InsettableShape`, replacing the type-erased `AnyInsettableShape`, whose
  /// recorded reasons follow as written (historical; they still explain why the outline is an
  /// `InsettableShape` and not an `AnyShape`):
  ///
  /// A type-erased `InsettableShape`, so one button can be cut from either a capsule or a
  /// rounded rectangle without three modifiers each branching on which (#2772 finding 9).
  ///
  /// `AnyShape` exists and is not enough: `strokeBorder` requires `InsettableShape`, which
  /// `AnyShape` does not conform to. `stroke` would compile and draw the border straddling the
  /// edge instead of inside it, which is a 1pt size difference between the two shapes for no
  /// reason a reader could see.
  private func painted(_ content: Content, in outline: some InsettableShape) -> some View {
    let paint = Self.paint(emphasis, hovering: hovering, paintsEnabled: paintsEnabled, colorScheme)
    return
      content
      .padding(.horizontal, size.horizontalPadding)
      .padding(.vertical, size.verticalPadding)
      .foregroundStyle(paint.foreground)
      .background(paint.fill, in: outline)
      // A second layer of the same wash, under the first: the outlined hover's deeper tint.
      .background(paint.underlay, in: outline)
      .overlay(outline.strokeBorder(paint.border, lineWidth: 1).allowsHitTesting(false))
      .contentShape(outline)
      .onHover { pointerInside = $0 }
      .animation(reduceMotion ? nil : SettingsHover.animation, value: hovering)
  }

  /// The colours of one face state. `underlay` is drawn under `fill`; it is clear except on the
  /// outlined hover.
  struct Paint {
    let foreground: Color
    let fill: Color
    let underlay: Color
    let border: Color
  }

  /// The one place emphasis and state become colours. Static and pure so the mapping is pinned by
  /// `EnviousButtonPaintTests` without rendering.
  ///
  /// - Filled: white on `stAccentSolid`, darker `stAccentSolidHover` under the pointer (#4906).
  /// - Outlined: `stAccent` label and border on the `stAccentLight` wash. Under the pointer it
  ///   keeps the border and lays the same wash twice, a deeper tint of the same style, instead of
  ///   turning solid purple, which read as a second primary beside the filled one (Controls review
  ///   item 03). The label turns `stTextPrimary` there: lavender `stAccent` on the doubled wash
  ///   is 3.6:1 on a dark card, under the 4.5:1 target (DESIGN.md Colors); `stTextPrimary` is
  ///   8.3:1 (dark card) and at least 11:1 on the light grounds.
  /// - Destructive: `stError` label and border on a 12% `stError` wash; solid `stError` under the
  ///   pointer. The label on that solid coral is white in light (6.9:1) and the dark page colour
  ///   `stPageBg` in dark (7.1:1): white on the dark coral is 2.7:1 (Controls review item 03).
  /// - Quiet: body colour and divider hairline at rest, accent label and border on hover.
  nonisolated static func paint(
    _ emphasis: Emphasis, hovering: Bool, paintsEnabled: Bool, _ colorScheme: ColorScheme
  ) -> Paint {
    guard paintsEnabled else {
      return Paint(
        foreground: Color.stTextTertiary, fill: Color.clear, underlay: Color.clear,
        border: Color.stDivider)
    }
    switch emphasis {
    case .filled:
      return Paint(
        foreground: Color.white,
        fill: hovering ? Color.stAccentSolidHover : Color.stAccentSolid,
        underlay: Color.clear, border: Color.clear)
    case .outlined:
      return Paint(
        foreground: hovering ? Color.stTextPrimary : Color.stAccent,
        fill: Color.stAccentLight,
        underlay: hovering ? Color.stAccentLight : Color.clear,
        border: Color.stAccent)
    case .destructive:
      return Paint(
        foreground: hovering ? destructiveHoverInk(colorScheme) : Color.stError,
        fill: hovering ? Color.stError : Color.stError.opacity(0.12),
        underlay: Color.clear,
        border: hovering ? Color.clear : Color.stError)
    case .quiet:
      return Paint(
        foreground: hovering ? Color.stAccent : Color.stTextPrimary,
        fill: Color.clear, underlay: Color.clear,
        border: hovering ? Color.stAccent : Color.stDivider)
    }
  }

  /// The label colour on a solid `stError` fill: white in light, the dark page colour in dark.
  nonisolated static func destructiveHoverInk(_ colorScheme: ColorScheme) -> Color {
    colorScheme == .dark ? Color.stPageBg : Color.white
  }
}

// MARK: - Glyph adapters

/// The close control in a settings sheet's title bar: a `Button` with this label and
/// `.buttonStyle(.plain)`. Its hover paint is `settingsHoverQuiet`'s, not a second painter.
///
/// Promoted from the two byte-identical copies in `LivePreviewPackCatalogSheet`
/// and `LanguageLockSheet`, whose own comment said "if a third appears, this is
/// the one to promote". A third appeared.
///
/// Deliberately a symbol rather than a second worded button: the sheet's footer
/// already carries the words, and two worded exits invite the reading that they
/// do different things.
///
/// #4506: each sheet now passes its own `.accessibilityLabel`. The retired wrapper's reason for
/// its `accessibilityTitle` parameter, as written (historical; it is why the label stays at the
/// call site):
///
/// What the assistive label says. The two sheets word it differently on
/// purpose, so it stays a parameter rather than becoming a shared constant.
struct EnviousCloseGlyph: View {
  var body: some View {
    Image(systemName: "xmark")
      .font(.system(size: 11, weight: .bold))
      .foregroundStyle(Color.stTextSecondary)
      .frame(width: 22, height: 22)
      .settingsHoverQuiet()
      .contentShape(Circle())
  }
}

/// A click region at least `side` wide and tall, centred on the view it shapes, never smaller than
/// that view. The shape reads the view's own size at layout time, so no caller states it.
struct MinimumHitShape: Shape {
  let side: CGFloat

  func path(in rect: CGRect) -> Path {
    Path(
      rect.insetBy(dx: min(0, (rect.width - side) / 2), dy: min(0, (rect.height - side) / 2)))
  }
}

extension View {
  /// #4545: widens a small icon button's click and accessibility region to
  /// `SettingsLayout.minimumHitTarget` (Apple's macOS minimum control size) without changing
  /// layout or look. Apply to the button's LABEL.
  func minimumHitRegion() -> some View {
    contentShape(
      [.interaction, .accessibility], MinimumHitShape(side: SettingsLayout.minimumHitTarget))
  }
}

/// The "?" glyph of `SettingsInfoButton`. ONE `Image`; hover changes only its colour value, and
/// the capsule is `settingsHoverQuiet`'s.
struct EnviousHelpGlyph: View {
  /// Whether the pointer is over the button, as the button derives it.
  let hovering: Bool

  var body: some View {
    Image(systemName: "questionmark.circle")
      // The hover colour is a VALUE on this one Image, never a second view: the shared
      // tinted treatment swaps the content for another view while hovering, and under
      // this button's popover that swap is the leading suspect for the bubble closing at
      // once on macOS 15 (#3862).
      .foregroundStyle(hovering ? Color.stAccent : Color.stTextTertiary)
      .font(.system(size: 15, weight: .regular))
      // Accent on hover: the neutral treatment's capsule is the card's own colour,
      // so on a card it never showed (founder, 2026-10-03: "the help icons should
      // have the hover effect").
      .settingsHoverQuiet(tint: .stAccent, recoloursContent: false)
  }
}

extension EnvironmentValues {
  /// The shape of every `EnviousButtonFace` that does not name its own: capsule in Settings,
  /// rounded rectangle across History (founder #4611, 2026-11-17: "everything in history that is
  /// a button rectangular and uniform"; media play buttons stay round).
  @Entry var enviousButtonShape: EnviousButtonFace.Shape = .capsule
}
