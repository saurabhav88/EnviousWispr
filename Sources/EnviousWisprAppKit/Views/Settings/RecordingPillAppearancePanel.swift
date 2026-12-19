import EnviousWisprCore
import EnviousWisprModelDelivery
import EnviousWisprServices
import SwiftUI

/// Choose the recording pill's design (#2376 Phase 4, C7; redrawn as pictures in
/// #2435; flattened to one row in #2446).
///
/// **The picker SHOWS each design instead of describing it (#2435).** A user
/// could not previously see what any option looked like without starting a
/// recording and cancelling it. Every option is now the real pill, rendered by
/// the same view the overlay uses, and the words it used to print move into the
/// accessibility label — which is the only channel a macOS user cannot silence
/// (VoiceOver Utility can turn hints and custom content off).
///
/// **ONE row of identical cards, shaped like the theme cards above them**
/// (founder, 2026-08-26, on seeing the alternative rendered). This REPLACES a
/// split into a "Live Preview off" group and a "Live Preview on" group, each
/// with its own heading, state dot and reason line. That split was accurate and
/// it was the wrong subject: a user opens this page to pick a PICTURE, and the
/// page opened by explaining a setting. The pill previews are now scaled to a
/// fixed thumbnail and paired with a name and a tick, which is the same control
/// the theme row already is.
///
/// **The constraint the split encoded has NOT gone away.** A design that shows
/// words is unusable when words are unavailable, and vice versa; that is carried
/// per card by `isEnabled` and by a single line under the row, instead of by two
/// headed groups. Two selections are still remembered behind the one visible
/// tick — see `selected(in:)`.
///
/// **Offerability comes from `PillCatalog`, never from this view.** A design this
/// page greys out is exactly a design the pill would refuse, because `offers` is
/// defined in terms of the same `resolve` the director calls. A local
/// `allCases.filter { $0.canHoldWords == x }` would be a second derivation of
/// that rule even on the day it agreed.
///
/// **The reason is stated ONCE, under the row.** Two precedents were considered
/// and both rejected: `EngineCard` puts a reason inside a card that stays
/// selectable, and `LivePreviewSettingsView` deliberately moved its reason OUT of
/// the disabled control onto another card, on the recorded grounds that two
/// places saying why is how they come to disagree. One line for one row keeps
/// that property with no group to hang it on.
///
/// **#3385 (Recording Pill tab) supersedes the picture-only card, keeping its
/// protections.** The approved design gives each card its visible name and one
/// short line under the picture, and puts the row under a "Style" title with
/// its own "?". The paragraphs above still hold for what they protect: the
/// pictures are the real pill, the screen reader still hears the name AND the
/// full summary, offerability still comes from `PillCatalog`, and the reason is
/// still one line under the row.
struct RecordingPillAppearancePanel: View {

  @Environment(PillAppearanceModel.self) private var model
  @Environment(\.settingsNavigate) private var navigate
  @Environment(SettingsManager.self) private var settings
  @Environment(\.applePreviewSupported) private var isAppleSupported
  @Environment(ModelDeliveryHome.self) private var modelDelivery: ModelDeliveryHome?

  var body: some View {
    // #3385: the panel's "Recording Pill" header is now the tab's section
    // heading (`PillSettingsView`); this is the Style row inside that section.
    VStack(alignment: .leading, spacing: 12) {
      // The help never sits inside a card's Button: the explanation is on the
      // row, and the cards below are only choices.
      SettingsRow(
        map: .id(.pillStyle),
        icon: "waveform.badge.mic",
        help: DictationSettingsCopy.Pill.styleHelp
      ) {
        EmptyView()
      }

      VStack(alignment: .leading, spacing: 10) {
        // **ONE row of identical cards, no with-words / without-words split**
        // (founder, 2026-08-26, on seeing the split rendered). The two groups
        // each carried a heading, a state dot and their own reason line, which
        // put the SETTING's state in front of a user who came here to pick a
        // PICTURE. The constraint that split them has not gone away — it is
        // carried by `isEnabled` per card and one line beneath the row.
        //
        // Deliberately the SAME grid metric as the theme cards above
        // (`AppearanceSettingsView`), because the founder's ask was that these
        // read as the same kind of control. A shared literal would be a second
        // authority for one number, so if these ever need to move together the
        // fix is a named constant on `SettingsLayout`, not a copy here.
        // (#3385: the theme cards stayed on Appearance and these moved to the
        // Recording Pill tab, so "above" is now another page; the metric is kept
        // because 270 is what lets a card hold a readable picture, name and line
        // before the grid reflows to fewer columns.)
        // #3385 lane D supersedes the 270pt reflow above: the approved comparison
        // keeps all three pictures together, with full wrapping captions and a
        // naturally measured equal height instead of a minimum-width card.
        RecordingPillGrid {
          ForEach(Self.displayOrder, id: \.self) { design in
            RecordingPillPreviewTile(
              design: design,
              isSelected: Self.selected(in: model) == design,
              isEnabled: model.offersCoupled(design, capability: model.wordsCapability),
              // **Picking a pill also sets Live Preview to what that pill needs**
              // (founder, 2026-08-26). The slot written is still the design's own,
              // so the two remembered choices survive; what is new is that the
              // capability follows the tap instead of gating it.
              onSelect: { model.chooseCoupled(design) })
          }
        }

        // ONE line for the whole row, and only when something in it is greyed —
        // which is now only a Mac that cannot show words at all.
        let blocker = Self.blocker(
          for: model.wordsCapability, engine: settings.livePreviewEngine,
          appleSupported: isAppleSupported, universalExists: universalExists)
        if let blocker {
          VStack(alignment: .leading, spacing: 8) {
            Text(blocker.text)
              .settingsReadingCopy()
            // A route, never a change: the engine stays the person's choice.
            if blocker.offersLivePreview {
              Button {
                navigate(.dictation(.livePreview))
              } label: {
                EnviousButtonLabel(DictationSettingsCopy.Pill.openLivePreview)
              }
              .settingsButton(isEnabled: true)
              .settingsArrivalWithoutInheritedPlace()
            }
          }
        }

        // **The way out to the settings this choice just turned on** (founder,
        // 2026-08-26). Picking the pill that shows words switches Live Preview on
        // silently, and the user's next question is how to configure it — which
        // lives on another page. Shown only when that pill is the live choice,
        // because it is answering a question nobody else has asked.
        if Self.selected(in: model).canHoldWords {
          Button {
            navigate(.dictation(.livePreview))
          } label: {
            // The hover padding sits INSIDE the label and carries the hit shape, so the
            // painted hover area is also the clickable area.
            Text(SettingsItemCopy.Pill.configureLivePreview)
              .foregroundStyle(Color.stAccent)
              .settingsHoverQuiet()
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityHint("Opens Dictation Settings, Live Preview.")
          .settingsArrivalFocusControl()
          .settingsMapRegistration(.pillStyleConfigureLivePreview)
        }
      }
    }
    // **NO footnote.** "Design and position changes apply the next time the pill
    // appears." was a founder decision earlier in this same work and was DELETED
    // by the founder on 2026-08-26 along with the two instruction lines above it.
    // The page is now three pictures and one link, and a caveat about when a
    // change takes effect is not what a user came here to read.
    //
    // Recorded rather than silently dropped because it was ASKED FOR: the thing
    // it warned about is still true — a design or position change does not touch a
    // recording already on screen.
  }

  /// The order the cards appear in, left to right.
  ///
  /// **The two designs that cannot show words come first, then the one that can**
  /// (founder, 2026-08-26: "the order is wrong"). The enum declares `classic`,
  /// `readingWell`, `levelRail`, which put the odd one out in the MIDDLE and split
  /// the pair that behave alike — and since exactly one side of the row is greyed
  /// at any moment, that also meant the greyed cards were never adjacent.
  ///
  /// Taken from `PillCatalog.designs(holdingWords:)`, whose doc comment already
  /// says it exists "for the picker's ORDER only", rather than by reordering the
  /// enum: the enum's order is a declaration site with other readers, and a
  /// presentation concern has no business moving it.
  nonisolated static var displayOrder: [RecordingPillDesign] {
    PillCatalog.designs(holdingWords: false) + PillCatalog.designs(holdingWords: true)
  }

  /// The design the pill would use for the NEXT recording.
  ///
  /// **The flat row shows one check, and this is what it marks.** Two slots are
  /// still remembered — one for each capability state — so the mark follows the
  /// state the user is actually in rather than a third stored value that could
  /// disagree with both.
  ///
  /// **RESOLVED, not read raw.** Reading the slot directly returned whatever is
  /// persisted, while the recording director puts the same value through
  /// `PillDesignSelections.resolve` and SUBSTITUTES an incompatible one. A
  /// downgrade or a hand-edited plist can leave a words-capable design in the
  /// wordless slot, and the picker then ticked a card the next recording would
  /// not use — and, since the Configure link keys off this, showed or hid the link
  /// against the wrong design. Found by Codex review; it is the same root as
  /// `offersCoupled`, which was routed through the catalog one round earlier while
  /// this second site was missed.
  static func selected(in model: PillAppearanceModel) -> RecordingPillDesign {
    model.resolvedSelection()
  }

  /// Whether the Universal preview engine could run in this build (the alternative to Apple's).
  private var universalExists: Bool {
    guard let modelDelivery else { return false }
    return WhisperPreviewDeliveryWiring.isComposable(modelDelivery: modelDelivery)
  }

  /// The actual blocker under the pictures and whether a route to Live Preview helps.
  struct Blocker: Equatable {
    let text: String
    let offersLivePreview: Bool
  }

  /// Names what blocks Reading Well. The macOS 26 requirement is only the Apple preview's; the
  /// route to Live Preview is offered only when Apple is the selected engine and Universal can
  /// stand in. A model being removed is a separate, temporary notice with no route.
  static func blocker(
    for capability: PillWordsCapability, engine: LivePreviewEngineChoice, appleSupported: Bool,
    universalExists: Bool
  ) -> Blocker? {
    switch capability {
    case .available, .previewOff:
      return nil
    case .modelBeingRemoved:
      return reason(for: capability).map { Blocker(text: $0, offersLivePreview: false) }
    case .engineUnsupported:
      if engine == .apple, !appleSupported {
        return Blocker(
          text: String(localized: DictationSettingsCopy.Pill.blockedMacOS26),
          offersLivePreview: universalExists)
      }
      return reason(for: capability).map { Blocker(text: $0, offersLivePreview: false) }
    }
  }

  /// Why some cards in the row are greyed, in one line, or `nil` when none are.
  ///
  /// **Names the ACTION where there is one.** The greyed cards are the ones that
  /// cannot be used in the current state, and every sentence here is about THEM,
  /// never about the state — a line opening "Live Preview is on" reads as a
  /// status report on a page the user opened to choose a picture.
  static func reason(for capability: PillWordsCapability) -> String? {
    switch capability {
    case .available, .previewOff:
      // **Nothing is greyed in these two states any more, so there is nothing to
      // explain.** Picking a design now sets Live Preview to whatever that design
      // needs, which is what the two sentences here used to instruct the user to
      // go and do by hand.
      return nil
    case .engineUnsupported:
      return String(
        localized: "Your engine cannot show words on this Mac.",
        comment:
          "Recording Pill settings, style picker: why the word-showing pill designs are unavailable."
      )
    case .modelBeingRemoved:
      return String(
        localized: "Unavailable while a removed model finishes clearing.",
        comment: "Recording Pill settings, style picker: why a design is briefly unavailable.")
    }
  }
}

/// The three choices share one comparison row. Each caption measures at its actual
/// column width; the tallest natural card sets the row height, never a fixed line count.
struct RecordingPillGrid: Layout {
  static let spacing: CGFloat = 12

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? 900
    let count = max(1, subviews.count)
    let cardWidth = max(0, (width - Self.spacing * CGFloat(count - 1)) / CGFloat(count))
    let height = subviews.map { $0.sizeThatFits(ProposedViewSize(width: cardWidth, height: nil)).height }.max() ?? 0
    return CGSize(width: width, height: height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let count = max(1, subviews.count)
    let cardWidth = max(0, (bounds.width - Self.spacing * CGFloat(count - 1)) / CGFloat(count))
    for (index, subview) in subviews.enumerated() {
      subview.place(at: CGPoint(x: bounds.minX + CGFloat(index) * (cardWidth + Self.spacing), y: bounds.minY),
        anchor: .topLeading, proposal: ProposedViewSize(width: cardWidth, height: bounds.height))
    }
  }
}

// MARK: - One design, drawn

/// One selectable pill design, shown as the pill itself (#2435).
///
/// `internal` rather than `private` so its accessibility string has a name a test
/// can call. The rendered accessibility TREE is not readable from a hosted view
/// (measured, and recorded in `RenderedPillHarness`), so the label is proven
/// through the function that produces it and confirmed by a VoiceOver pass.
struct RecordingPillPreviewTile: View {
  let design: RecordingPillDesign

  let isSelected: Bool
  let isEnabled: Bool
  let onSelect: () -> Void

  /// **The name AND the description, both in the LABEL.** Once the tile carries
  /// no visible text the drawing IS the content, and WCAG 1.1.1 asks for a text
  /// alternative serving an EQUIVALENT purpose — a bare "Capsule" names the
  /// option and says nothing about the thing every sighted user can now see.
  ///
  /// **Not a hint, and not `accessibilityCustomContent`, and that is a standards
  /// answer rather than a preference.** VoiceOver Utility's Verbosity pane lets a
  /// user set hints and extra content to "Do Nothing", so both can be silenced by
  /// the reader. The label is the only channel guaranteed to be announced, so it
  /// is where a text alternative that must arrive has to live.
  ///
  /// The cost is a longer announcement on every focus, which is accepted: the
  /// summaries are one short sentence each, which bounds it.
  ///
  /// #3385: the card now shows the name and a SHORT line, and the label keeps the
  /// name and the FULL summary unchanged. The visible line is a glance; the label
  /// is still the equivalent text alternative, so it is not shortened to match.
  static func accessibilityLabel(for design: RecordingPillDesign) -> String {
    String(
      localized: "\(design.displayName). \(design.summary)",
      comment:
        "Recording Pill settings, style picker, VoiceOver: a design card. The first %@ is the design's name, the second one sentence about it."
    )
  }

  /// What a card announces as its VALUE.
  ///
  /// **Extracted because a test and a Python harness both depend on the exact
  /// string.** `wispr_eyes.read_cards` compares `AXValue` against "Selected", and
  /// the Runtime UAT decides whether a tap landed by asking it. Reworded inline,
  /// the harness silently stops seeing selection and reports a working picker as
  /// broken. `theSelectedValueIsExactly` pins it.
  static func accessibilityValue(isSelected: Bool) -> String {
    isSelected ? SettingsCopy.selectedValue : ""
  }

  /// **Every card draws its pill into THIS box, each at its own scale.**
  ///
  /// **The CARD matches a theme card exactly** (founder, 2026-08-26: "I want the
  /// dimensions to be identical to the light/dark theme rectangles"). An earlier
  /// pass grew these until they were several times a theme card's height and the
  /// two rows stopped reading as the same kind of control, which was the whole
  /// point of the shape.
  ///
  /// The height is `AppearanceCard`'s drawn thumbnail height — 116 x 0.54 — so
  /// both rows come out the same card height once the shared 12pt padding is
  /// added. The WIDTH is not matched and deliberately so: a theme card spends its
  /// remaining width on an icon and a name, and this card has neither, so the
  /// picture takes that room instead. Same rectangle, more of it given to the
  /// preview.
  ///
  /// #3385 supersedes the exact theme-card size: the approved card adds the name
  /// and a short line under the picture, so the CARD is taller than a theme card.
  /// The 63pt picture box is unchanged, because `maxMagnification` is the
  /// capsule's height budget inside exactly this box; every card is still one
  /// size at a given width (`caption` reserves the tallest design's text).
  static let thumbnailSize = CGSize(width: 300, height: 63)

  /// **Each design fills the box on its OWN scale** (founder, 2026-08-26).
  ///
  /// The alternative — one shared factor taken from the widest design — keeps the
  /// pills' RELATIVE sizes honest, and was rendered and rejected: at a scale that
  /// fits a 400pt reading well, a 185pt capsule is a smudge. Two of the three
  /// previews showed nothing, which fails the only job this picker has (#2435:
  /// SHOW the design rather than describe it).
  ///
  /// What is given up is the sense that one pill takes more screen than another.
  /// That is real information, and it is recoverable the first time the user
  /// dictates; an unreadable thumbnail is not recoverable at all.
  ///
  /// **The life-size cap was LIFTED at the founder's direction** (2026-08-26,
  /// after seeing it: "make the mock ups fill out the useable area more"). It had
  /// been 1, on the argument that magnifying a compact pill misrepresents how much
  /// screen it takes — the same objection as the rejected shared scale, pointed the
  /// other way. That argument is still true and was overruled knowingly: at the
  /// window widths people use, the cards run nearly full width and a life-size
  /// 185pt pill in a 445pt card reads as a mistake rather than as fidelity.
  ///
  /// **`maxMagnification` is what stops it becoming absurd.** Uncapped, the fill
  /// rule would draw a compact pill at nearly 5x in a wide window. The bound keeps
  /// the pictures comparable to each other, which is the property that actually
  /// mattered underneath the life-size argument.

  /// The same rule against a REAL card width, which is what the view uses.
  ///
  /// Split out so a test can ask the question at any width rather than only at the
  /// nominal one — the card reflows, so the nominal width is the one case that is
  /// guaranteed not to be what a user sees.
  static func scale(for design: RecordingPillDesign, inWidth available: CGFloat) -> CGFloat {
    guard available > 0, design.width > 0 else { return 1 }
    // **The card can be WIDER than the picture may safely grow**, because the
    // card's HEIGHT is fixed at a theme card's and the pill's height scales with
    // its width. At a single-column layout the reader is ~370pt, which scales the
    // reading well to ~0.93x — and that pill's fixed 34pt header plus its well
    // insets and text then exceed the 63pt box, so it is drawn clipped. Found by
    // cloud review.
    //
    // Capping the width used for the scale is what closes it WITHOUT a per-design
    // height table the view cannot measure. It also removes the gap that hid the
    // defect: the scale is now the same at every card width at or above the
    // nominal one, so a test taken at the nominal width describes what a user
    // actually gets rather than the one case they never see.
    //
    // The cost, and it is the honest trade: at a wide card the picture stops
    // growing and sits centred with margin either side. It could not have grown
    // safely anyway.
    let usable = min(available, thumbnailSize.width)
    return min(maxMagnification, usable / design.width)
  }

  /// How far past life size a preview may be drawn.
  ///
  /// Chosen, not measured: it is the point at which the narrow designs read as
  /// pictures rather than as stamps, without the widest one and the narrowest one
  /// arriving at visibly the same size — which is the failure the rejected shared
  /// scale had, and the one the fill rule would recreate if nothing bounded it.
  ///
  /// **It also has to keep the tallest-for-its-width design inside
  /// `thumbnailSize.height`, and that is the binding constraint.** The card height
  /// matches a theme card by instruction, so it cannot grow to accommodate a
  /// magnified pill; at 2 the capsule drew 71pt into a 63pt box and was silently
  /// clipped. `thePreviewIsTheRealPillScaled` measures every design against the box
  /// and is what caught it — a new design taller for its width than the capsule
  /// fails there LOUDLY rather than shipping cut off.
  /// **1.4, and the number is the CAPSULE's height budget, not a taste call.** Its
  /// pill is 44pt tall against a 63pt box, so anything above ~1.43 clips it — and
  /// 2 and 1.7 both did, the second only because the card WIDTH happened to bound
  /// the scale below the cap and hid it. Tuned against
  /// `thePreviewIsTheRealPillScaled` rather than derived, because the view cannot
  /// measure a leaf's height; that test is what makes a wrong value loud instead of
  /// silently cropping a pill.
  static let maxMagnification: CGFloat = 1.4

  /// What the pill inside the tile is shown SAYING.
  ///
  /// **Keyed off `canHoldWords`, so the panel names no design.** A design added
  /// later gets the right sample with no edit here.
  ///
  /// `internal` because a size test has to drive the same input through an
  /// independent measurement of the leaf; using a different sentence there would
  /// compare two different pictures and call the difference a defect.
  static func sampleDisplay(for design: RecordingPillDesign) -> LivePreviewDisplay {
    design.canHoldWords
      ? .text(
        String(
          localized: "the quarterly numbers came in",
          comment:
            "Recording Pill settings, style picker: sample live words shown inside the pill preview. Lowercase, no final period, like words mid-sentence."
        ))
      : .off
  }

  /// Mid level, so the meter and the rainbow mark are visibly alive rather than
  /// sitting on the silence floor.
  static let sampleLevel: Float = 0.42

  /// A two digit clock, which is the widest ordinary case.
  static let sampleElapsed: TimeInterval = 12

  /// A plausible sentence's worth of level samples, oldest first (#2435).
  ///
  /// **A still pill has no history to build, so this IS the meter.** With one
  /// poll and nothing after it the rail would draw a single bar at the sample
  /// level and twenty-three at the silence floor — and the Level Rail's whole
  /// identity is that meter, so the picker would misrepresent the design it is
  /// asking the user to choose. Found by cloud review on #2439.
  ///
  /// **Exactly `RainbowLevelMeter.barCount` samples, and it is the whole
  /// picture.** A seeded meter ignores tick changes, so these bars are what
  /// renders on the first frame and on every frame after it — no dependence on
  /// how many times the pill polls or on how `bars` pads a short history.
  ///
  /// Two earlier attempts tuned the LENGTH instead and each only moved the
  /// artifact by one bar; the owner of that reasoning is now
  /// `RainbowLevelMeter.isSeeded`, which is where it belongs.
  ///
  /// It ENDS at `sampleLevel`, because the newest bar and the rainbow mark are
  /// driven by the same instant and a picker drawing them disagreeing would be
  /// showing a pill that cannot occur.
  ///
  /// `internal`, like `sampleDisplay`, because "what the sample pill shows" has
  /// one owner and a test has to be able to read it.
  static let sampleLevelHistory: [CGFloat] = [
    0.06, 0.11, 0.24, 0.38, 0.52, 0.61, 0.55, 0.40,
    0.22, 0.13, 0.09, 0.18, 0.34, 0.49, 0.66, 0.73,
    0.64, 0.47, 0.29, 0.16, 0.10, 0.21, 0.35, CGFloat(sampleLevel),
  ]

  /// The card's visible name and short line (#3385).
  ///
  /// **Every design's caption is laid out, hidden, under this one**, so the text
  /// area is the TALLEST design's at the width the card is given. Equal cards at
  /// any width and in any language, with no line count or height fixed here: a
  /// German line that wraps once more grows every card in the row together.
  /// Hidden copies are not drawn and not announced; the card's label is set
  /// explicitly below.
  private var caption: some View {
    ZStack(alignment: .topLeading) {
      ForEach(RecordingPillDesign.allCases, id: \.self) { other in
        Self.captionText(for: other, highlighted: false).hidden()
      }
      Self.captionText(for: design, highlighted: isSelected && isEnabled)
    }
  }

  /// Name at 14pt row label, line at 14pt helper in the readable secondary colour.
  /// Both wrap; nothing truncates a translation.
  static func captionText(for design: RecordingPillDesign, highlighted: Bool) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(design.displayName)
        .font(.stRowLabel)
        .foregroundStyle(highlighted ? Color.stAccent : Color.stTextPrimary)
        // The tick's name-only slot is reserved even when it is not drawn.
        .padding(.trailing, 26)
      Text(DictationSettingsCopy.Pill.shortDescription(for: design))
        .font(.stRowHelper)
        .foregroundStyle(Color.stTextSecondary)
      // What choosing the design does to Live Preview, so both outcomes are visible before the
      // click. Reading Well's own line already says it turns the preview on.
      if let outcome = DictationSettingsCopy.Pill.previewOutcome(for: design) {
        Text(outcome)
          .font(.stRowHelper)
          .foregroundStyle(Color.stTextSecondary)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  var body: some View {
    Button(action: onSelect) {
      // #3385: the picture on top, the name and short line under it. The tick
      // moved to the text line, so the picture's width no longer depends on
      // selection at all.
      VStack(alignment: .leading, spacing: 10) {
        // **No spacers around the picture.** They were added to centre a fixed-width
        // preview inside a much wider card; now that the preview TAKES the card's
        // width they only compete with it for that width, and the picture ends up
        // smaller than the space it was given. Centring is handled inside the
        // preview instead, by the scale anchor.

        // **Drawn at full size, then scaled WHOLE** — the same move
        // `AppearanceCard` makes with its window thumbnail, and for the same
        // reason: a pill's parts are fixed points, so re-laying it out into a 160
        // point frame would change the proportions of the thing being previewed
        // rather than shrink it.
        // **The preview takes the width the card actually has** (founder,
        // 2026-08-26: "make the mock ups fill out the useable area more"). A fixed
        // box left a wide margin at the window sizes people use, because the cards
        // stack full-width below ~900pt and a 300pt picture in an 890pt card reads
        // as an accident.
        //
        // `GeometryReader` rather than a bigger constant: the card's width is
        // decided by the grid above, which reflows, so any constant is wrong at
        // every width except the one it was picked at.
        GeometryReader { geo in
          RecordingPillPreview(design: self.design)
            // Natural WIDTH, natural height. `scaleEffect` is a draw-time
            // transform and does not change layout, so the frames here are what
            // reserve space; letting the height come from the pill is what keeps a
            // one-line design from reserving a two-line design's box.
            .fixedSize(horizontal: false, vertical: true)
            .scaleEffect(Self.scale(for: design, inWidth: geo.size.width), anchor: .center)
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .frame(height: Self.thumbnailSize.height)
        // The scaled draw can exceed the reserved box by a hair on a design whose
        // natural height is unusually tall; clip rather than let it paint over the
        // tick beside it. (#3385: over the caption under it, now.)
        .clipped()

        // **NO VISIBLE NAME** (founder, 2026-08-26): "people know what it is
        // without explaining the name". The picture is the label, which is the
        // whole thesis of #2435 carried to its end — a name beside a drawing of
        // the thing is the description this redesign existed to delete.
        //
        // **The name is NOT gone, it moved.** `accessibilityLabel(for:)` still
        // announces "<name>. <summary>", so a VoiceOver user gets more than a
        // sighted one rather than less. `theLabelCarriesNameAndDescription`
        // guards that, and it is now the ONLY thing standing between this change
        // and a row of unnamed buttons for anyone who cannot see the drawing.
        //
        // Checked before removing: no help article, blog post or website page
        // refers to a design by name, so nothing in the documentation now points
        // at a label the user cannot find.
        //
        // #3385 supersedes NO VISIBLE NAME: the approved Recording Pill tab shows
        // each design's name and a short line under its picture (founder, Gate 2,
        // 2026-10-02). The label above is still the full name and summary, so a
        // VoiceOver user still gets everything a sighted one does.
        // #3385 lane D supersedes the caption-line slot below: the tick gets
        // its own reserved row, so names and captions use the full card width.
        // Its row exists selected or not, and never changes the picture's box.
        // **The tick's slot is reserved whether or not it is shown, and that is a
        // correctness requirement rather than tidiness.** The preview's scale is
        // computed from the width its `GeometryReader` is handed, so a tick that
        // appears only when selected TAKES that width from the card it is on:
        // selecting a design visibly shrank its own pill while the previous
        // selection grew. Found by Codex review — invisible in a static render,
        // because every render captures one selection and the effect is only
        // legible as a change.
        //
        // An empty frame rather than an overlay, so the picture is never drawn
        // underneath the tick.
        //
        // #3385: the tick now sits on the caption line, not beside the picture,
        // so the picture's width cannot move on selection at all; the reserved
        // slot keeps the CAPTION's width, and so its wrapping and the card's
        // height, the same selected or not.
        // #3385 lane D review r1 supersedes the separate 18+8pt tick row and
        // the empty-frame choice above: only the NAME reserves 26pt at its end.
        // The overlay never takes hits or changes the caption/picture geometry.
        caption
          .frame(maxWidth: .infinity, alignment: .leading)
          .overlay(alignment: .topTrailing) {
            if isSelected {
              Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color.white, isEnabled ? Color.stAccent : Color.stTextSecondary)
                .allowsHitTesting(false)
            }
          }
      }
      .padding(12)
      // Before `.buttonStyle(.plain)`: the reserved tick slot is otherwise dead
      // space rather than part of the hit target.
      .contentShape(Rectangle())
      .background(.sunlitCard(.stSectionBg))
      .clipShape(RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
      // **An unselected card needs a border you can actually see** (founder,
      // 2026-08-26). At `stDivider` and one point it disappeared against the card's
      // own fill, so a row of three read as one undivided block with a highlight
      // floating in it. Heavier than the theme cards above deliberately: those
      // carry a name and an icon that give them an edge, and these are now bare
      // pictures with nothing else to bound them.
      // (#3385: the cards carry a name and a line again, but the row of three
      // still needs visible edges to read as three choices; the border is kept.)
      .overlay(
        RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
          .strokeBorder(
            isSelected && isEnabled ? Color.stAccent : Color.stTextTertiary.opacity(0.5),
            lineWidth: isSelected && isEnabled ? 2 : 1.5)
          // Decoration: a click on the edge belongs to the card (#3385).
          .allowsHitTesting(false)
      )
      // These tiles SHOW the product rather than describing it (#2435), which
      // makes them read as illustrations. Hover is what says they are also the
      // control. Gated on `isEnabled` for the same reason `.disabled` is below:
      // a tile at 45% opacity that still answers the pointer is worse than one
      // that does nothing, because it invites the press it will refuse.
      .settingsHoverCard(
        cornerRadius: SettingsLayout.sectionRadius,
        isEnabled: isEnabled,
        isSelected: isSelected && isEnabled)
    }
    .buttonStyle(.plain)
    // The Style row above holds the setting's registration and no control: the cards beside it are
    // its choices, and the chosen one is where a search arrival lands.
    .settingsArrivalFocusControl(place: .pillStyle, enabled: isSelected)
    .disabled(!isEnabled)
    .opacity(isEnabled ? 1 : 0.45)
    // **Addressed by role and title, never by an accessibility identifier**
    // (swift-patterns). A greyed card must REPORT as disabled rather than merely
    // look it: the mistake `EngineCard` records for itself is a control that is
    // visible and inaudible.
    .accessibilityElement(children: .combine)
    .accessibilityLabel(Self.accessibilityLabel(for: design))
    .accessibilityValue(Self.accessibilityValue(isSelected: isSelected))
    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
  }
}

/// The real recording pill, standing still (#2435).
///
/// **`RecordingOverlayView`, never a drawing of it.** `RecordingPillChrome`
/// exists so ONE table describes each design; a second renderer in Settings would
/// disagree with the overlay the first time a design changed, and would disagree
/// silently, because nothing compares a settings picture to a running pill.
///
/// **The sample state is FIXED and stated, because an unspecified sample is an
/// unspecified picture.** Lock state and preview state both change the pixels, so
/// leaving either to chance would make the tile a picture of some pill rather
/// than of this design.
private struct RecordingPillPreview: View {
  let design: RecordingPillDesign

  ///
  var body: some View {
    let display = RecordingPillPreviewTile.sampleDisplay(for: design)
    RecordingOverlayView(
      // A picture reads no voice; the level is the seed below.
      levelSampleProvider: nil,
      recordingElapsedProvider: { RecordingPillPreviewTile.sampleElapsed },
      livePreviewProvider: { display },
      onContentHeightChange: { _ in },
      // **`self.` is required here and is not a style choice.** A bare `design`
      // is whatever is nearest in scope, so a local of that name introduced above
      // this line would make every card draw one design while this line still
      // reads correctly. `self.design` cannot be shadowed, so writing it is what
      // lets `theTileDrawsItsOwnChrome` be an exact question instead of a
      // name-resolution guess.
      chrome: self.design.chrome,
      // A picker shows no notice, so the bubble's side never matters here.
      position: .top,
      // Hands free is not what is being chosen here, and the locked variants
      // differ per design, so a picker showing ONE mode is the honest one.
      isLocked: false,
      // #1060's banner is a runtime event, not an appearance.
      notice: nil,
      // **Seeded, or the reading well renders empty on its first frame and
      // visibly fills in.** `preview` is `@State`, so this parameter is the only
      // way to make the first frame the right one.
      initialPreview: display,
      // One read to synchronise, then nothing. Three live pills on a settings
      // page would read their providers sixty times a second between them.
      cadence: .still,
      // A settings page is not the place for a permanent two second pulse, and
      // there would be one per capsule tile.
      animatesGlow: false,
      // The meter is the Level Rail's whole identity, and a pill that never polls
      // has no history to build. See `sampleLevelHistory`.
      initialLevelHistory: RecordingPillPreviewTile.sampleLevelHistory,
      // **The last two of the poll's four pieces of state.** Without them the
      // first frame draws the rainbow mark at silence and a 0:00 clock, then
      // snaps to the sample once the single poll lands. The leaf's own doc
      // comment enumerates the set; the wiring guard reads the poll body and
      // requires a seed for each.
      initialLevelSample: AudioLevelSample(
        level: RecordingPillPreviewTile.sampleLevel, capturedAt: 0),
      initialElapsed: RecordingPillPreviewTile.sampleElapsed
    )
    // **A PICTURE does not move, including on the way in.** The leaf animates
    // `audioLevel`, and its first poll moves that from 0 to the sample, so a tile
    // would fade its meter up every time the grid recreates a row or the settings
    // page rebuilds. Rejecting inherited animations is the only reach a caller
    // has: the `.animation` modifiers are inside the leaf.
    .transaction { transaction in
      transaction.disablesAnimations = true
    }
    // **The design's OWN declared width, uniformly — no per design table here.**
    // It is the interaction window rather than the pill: `OverlayRootView`
    // applies it outside the leaf, so the capsule paints at its own content size
    // and centres inside. Passing it matters for the reading well, whose text
    // wraps to the width it is given; for the other two it reserves transparent
    // space either side and changes no pixel of the pill.
    .frame(width: design.width)
  }
}
