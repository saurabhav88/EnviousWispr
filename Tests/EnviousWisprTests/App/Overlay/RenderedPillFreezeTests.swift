import AppKit
import EnviousWisprCore
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// What every pill measures on `main` at `e062ab4d`, before Phase 4 moves a line
/// (#2376 C1).
///
/// **Every number here was RUN and TRANSCRIBED, never computed from the code it
/// freezes.** A table derived from the implementation agrees with every future
/// version of that implementation, which is the one thing a freeze must not do.
/// The capture that produced them is in the commit message; re-take them by
/// printing `RenderedPillHarness.rootSize` per row rather than by reading the
/// views.
///
/// **A Drift Guard, deliberately, and not a Product Outcome test.** When a row
/// here fails the user sees nothing yet — it says WE changed our own rendering,
/// which is exactly what Phase 4 does on purpose in some chunks and must not do
/// by accident in others. The sentence "when this fails the user sees ___" has
/// no ending, so it is not product coverage and is not counted as any.
@MainActor
@Suite(.tags(.driftGuard))
struct RenderedPillFreezeTests {

  init() { _ = NSApplication.shared }

  // MARK: - The frozen table

  /// **Is this a machine whose text metrics the frozen tables were taken on?**
  ///
  /// `scripts/xcode-test.sh` forwards `CI` as `TEST_RUNNER_CI`, because an
  /// inherited variable does not reach the test process — measured both ways, and
  /// the direction is what matters: a gate reading the runner's own `CI` fails
  /// OPEN, so it runs the machine-dependent rows on the machine it meant to
  /// exclude. An EMPTY value is a local run, since the script forwards the
  /// variable unconditionally and it is unset here.
  nonisolated static var isDeveloperMachine: Bool {
    (ProcessInfo.processInfo.environment["CI"] ?? "").isEmpty
  }

  /// **The macOS build the absolute table was taken on.** A frozen table of point
  /// sizes freezes the HOST as well as the code (`validation-discipline.md`
  /// RULE: measure-with-the-real-tool-never-a-simulation): the same table read
  /// one point taller on four rows the day the development Mac moved from
  /// macOS 26 to 27.0 (#2790), with no code change. So the absolute rows run
  /// only on the build that took them and SKIP elsewhere; a skipped receipt is
  /// not a passed receipt, and the portable companion below is the claim that
  /// travels. Re-take the table on a new build, and move this string with it.
  nonisolated static let frozenOnBuild = "26B5101f"

  /// `sw_vers -buildVersion`, read from the process rather than shelled out:
  /// `operatingSystemVersionString` is "Version 27.0 (Build 26A428)".
  nonisolated static var hostBuild: String {
    build(from: ProcessInfo.processInfo.operatingSystemVersionString)
  }

  /// Empty when the string carries no build, so a parse failure reads as "not the
  /// machine" and the absolute rows SKIP rather than run against a wrong table.
  nonisolated static func build(from versionString: String) -> String {
    guard let open = versionString.range(of: "(Build "),
      let close = versionString[open.upperBound...].firstIndex(of: ")")
    else { return "" }
    return String(versionString[open.upperBound..<close])
  }

  nonisolated static var isTheMachineTheTableWasTakenOn: Bool {
    isDeveloperMachine && hostBuild == frozenOnBuild
  }

  /// Sizes of the routed content, measured 2026-08-25 on `e062ab4d` (macOS 26),
  /// re-taken 2026-09-13 on `f117c127` under macOS 27.0, where four rows grew one
  /// point in height and nothing else moved (#2790), and re-taken 2026-10-17 under
  /// macOS 27.2 (`frozenOnBuild`) for #3912: the message pills now wrap at
  /// `PillCatalog.messageWidth`, so their widths are that proposal. The hinted
  /// advisory read 68, not 52, with no #3912 change to it.
  ///
  /// Read `RenderedPillHarness`'s own doc for what a row means: it is the
  /// content at the width the definition asks for, which is not the window's
  /// size, and it is blind to paint.
  nonisolated static let frozenNotices:
    [(label: String, request: PillCatalogRequest, width: CGFloat, height: CGFloat)] = [
      ("processing.transcribing", .processing(phase: .transcribing), 151.5, 44),
      ("clipboardFallback", .clipboardFallback, 226.5, 44),
      ("accessibilityToast", .accessibilityToast, 300, 52),
      ("warning.polishFailed", .warning(reason: .polishFailed), 320, 38),
      ("error.asrFailed", .error(reason: .asrFailed), 320, 39),
      // The first row whose width was a PROPOSAL rather than an ideal (#3912 made
      // every message pill one). At its
      // real 360 it wraps to 68pt; unproposed it reports 927 x 39, a single
      // unwrapped line — which is the reading two earlier capture rounds took
      // and the reason the harness proposes a width at all.
      ("advisory.zeroSignal", .advisory(reason: .zeroSignal), 360, 68),
      // #2664: the hinted variant names the device, same requested width.
      // Measured 2026-09-05 at 52; 68 on the 2026-10-17 re-take.
      (
        "advisory.zeroSignal.hinted",
        .advisory(
          reason: .zeroSignal, hint: MultiInputAdvisoryHint(deviceName: "Scarlett 2i2 USB")),
        360, 68
      ),
      ("interruption.deviceRemoved", .interruption(reason: .deviceRemoved), 320, 44),
      ("cachingModel", .cachingModel(engineLabel: "Parakeet"), 320, 51),
      ("processing.loadingModel", .processing(phase: .loadingModel(engineLabel: "Whisper")), 320, 51),
      ("engineReady", .engineReady, 320, 41),
      ("recoveringLastRecording", .recoveringLastRecording, 320, 67),
      ("recoverySucceeded", .recoverySucceeded, 320, 51),
      ("importStatus", .importStatus(message: "Imported 12 words"), 170, 39),
    ]

  /// **TEXT LAYOUT IS A PROPERTY OF THE MACHINE, so the exact-size half of this
  /// suite runs on a development Mac and reports SKIPPED on a hosted runner.**
  ///
  /// Measured, and this is the whole justification rather than a precaution: this
  /// table passed locally at 6,958 tests and failed on CI at ELEVEN of its twelve
  /// rows, on the same commit, with every other suite in the run agreeing. Font
  /// metrics, system version and rendering defaults all differ, and a freeze over
  /// absolute point sizes cannot survive that by construction — the numbers are a
  /// reading of one Mac on one day.
  ///
  /// **What that costs is stated rather than hidden: on CI this row proves
  /// nothing, and a skipped receipt is not a passed receipt.** The claim that
  /// travels is the companion below, which asserts the RELATIONS these numbers
  /// happen to satisfy and holds on any machine. Two tests because there are two
  /// claims, and only one of them is portable.
  ///
  /// The frozen values keep their evidential job either way: they are the
  /// pre-Phase-4 reading, and the parity they were written to prove was
  /// established on the machine that took them.
  @Test(
    "every notice pill renders exactly what it rendered before Phase 4",
    .enabled(if: RenderedPillFreezeTests.isTheMachineTheTableWasTakenOn),
    arguments: RenderedPillFreezeTests.frozenNotices)
  func noticeRowsAreFrozen(
    row: (label: String, request: PillCatalogRequest, width: CGFloat, height: CGFloat)
  ) throws {
    let size = RenderedPillHarness.rootSize(for: row.request)
    // The instrument control comes FIRST and is a `#require`: a hosting view
    // measured before layout reports `.zero`, and a table of zeroes would freeze
    // perfectly for ever.
    try #require(
      size.width > 0 && size.height > 0,
      "\(row.label) measured \(size) — the harness returned nothing, which is not a pass")
    #expect(
      size.width == row.width && size.height == row.height,
      """
      \(row.label) measured \(size.width) x \(size.height), frozen at \
      \(row.width) x \(row.height). Either this pill is routed through a different \
      leaf now, or its treatment changed. (This is build \(Self.hostBuild), the one the \
      table was taken on, so the host is not the explanation.) Phase 4 changes where a \
      leaf's WORDS come from and must not change what any of them draws.
      """)
  }

  /// The gate's own two-way control: the parser reads the build out of the string
  /// the OS gives, and a string without one reads as no machine at all. Run
  /// everywhere, because a parser that silently returned "" on the developer Mac
  /// would skip the absolute rows there for ever with nothing red.
  @Test("the host build is read from the OS version string, and only from a real one")
  func hostBuildIsParsedFromTheVersionString() {
    #expect(Self.build(from: "Version 27.0 (Build 26A428)") == "26A428")
    #expect(Self.build(from: "Version 26.1 (Build 25B77)") == "25B77")
    #expect(Self.build(from: "Version 27.0") == "")
    #expect(Self.build(from: "") == "")
    // On any real host the string carries a build; an empty read here means the
    // format moved and the gate above is skipping for the wrong reason.
    #expect(
      !Self.hostBuild.isEmpty,
      "no build in \(ProcessInfo.processInfo.operatingSystemVersionString)")
  }

  /// **The portable half, and the one CI actually runs.** Every claim here is a
  /// RELATION between measurements taken in the same process, so it holds
  /// whatever that process's font metrics are.
  ///
  /// Two properties, each of which a real regression would break, and NEITHER of
  /// them a size: every notice is drawn at all, and a notice whose definition
  /// asks for a FIXED width is given that width rather than its unwrapped ideal.
  ///
  /// **Deliberately NOT asserted here: that a notice fits the recording pill's
  /// reserved box.** These are standalone pills with their own windows, not
  /// content inside the capsule, so that budget is not theirs and asserting it
  /// would be a claim about the wrong subject that happens to hold today. The
  /// in-panel notices, which DO inherit that box and have no headroom in it, are
  /// covered by `inPanelNoticesFitTheReservedBox` below.
  @Test(
    "every notice pill is drawn, and a fixed width is honoured",
    arguments: RenderedPillFreezeTests.frozenNotices)
  func noticeRowsSatisfyTheirPortableRelations(
    row: (label: String, request: PillCatalogRequest, width: CGFloat, height: CGFloat)
  ) throws {
    let definition = try #require(
      PillCatalog.entry(for: row.request, id: RenderedPillHarness.id()).definition,
      "\(row.label) produced no definition at all, so nothing below is about a pill")
    let size = RenderedPillHarness.rootSize(for: definition)
    try #require(
      size.width > 0 && size.height > 0,
      "\(row.label) measured \(size) — the harness returned nothing, which is not a pass")

    // The advisory is the one such row today, and it is the row two capture
    // rounds got wrong by reading its unwrapped 927 instead of its real 360.
    if case .fixed(let requested) = definition.requestedWidth,
      definition.reservesFixedHeight == nil, requested > 0
    {
      #expect(
        size.width == requested,
        """
        \(row.label) asked for a fixed \(requested) and measured \(size.width). \
        A width that is not the one requested means the proposal never reached the \
        content, so its height is the height of some other layout entirely.
        """)
    }
  }

  /// **The one product CONSTANT the frozen table was silently carrying, pinned
  /// where a hosted runner can see it** (#2376 Phase 4, round 4).
  ///
  /// Gating `noticeRowsAreFrozen` to a development Mac was right — its numbers are
  /// rendered measurements — but it took a real guard with it. That table was the
  /// only thing binding the advisory's 360pt REQUEST, and a request is not a
  /// measurement: it is a value in the catalog, identical on every machine. So it
  /// belongs in an always-enabled case, and narrowing it is caught everywhere
  /// rather than only here.
  ///
  /// Note what the portable relations case CANNOT do instead: it asserts the
  /// rendered width equals the REQUESTED one, so moving the request moves both
  /// sides and it stays green. A test that follows the value it is checking binds
  /// nothing.
  @Test("the advisory asks for the width the panel reserves for it")
  func advisoryWidthIsPinned() throws {
    let definition = try #require(
      PillCatalog.entry(for: .advisory(reason: .zeroSignal), id: RenderedPillHarness.id())
        .definition)
    guard case .fixed(let requested) = definition.requestedWidth else {
      Issue.record("the advisory no longer asks for a fixed width at all")
      return
    }
    #expect(
      requested == 360,
      """
      the advisory asks for \(requested)pt, not the 360 the overlay panel reserves. \
      #1891: unconstrained it measures 927 and wraps to nothing sensible, so this \
      number is what makes the pill legible rather than a style choice.
      """)
  }

  /// **THE LEVEL RAIL MUST NOT LOOK THE SAME WHEN THE MICROPHONE STAYS OPEN**
  /// (#2376 Phase 4, cloud review round 5, P1).
  ///
  /// Hands-free keeps recording after the key is released, so a design that renders
  /// identically in both states lets a user walk away from a live capture believing
  /// it ended. `.levelRail` shipped exactly that way: every visual property in its
  /// branch was independent of the lock, so the container's animation
  /// had nothing to animate.
  ///
  /// **Nothing caught it because `levelRail` appears NOWHERE in the frozen
  /// recording table** — the design this phase ADDED is the one the fixture never
  /// grew a row for. Ask of any fixture what it makes impossible, not what it
  /// covers.
  ///
  /// A relation between two measurements in one process, so it is portable.
  @Test("the level rail announces hands-free by asking for more room")
  func theLevelRailAnnouncesHandsFree() throws {
    // WIDTH, not height, and that is forced rather than chosen: the badge is
    // INLINE — the reserved-box guard refused a second row — so it adds no height
    // at all. Width is the observable the inline form preserves.
    let unlocked = RenderedPillHarness.recordingContentNaturalWidth(
      design: .levelRail, locked: false)
    let locked = RenderedPillHarness.recordingContentNaturalWidth(
      design: .levelRail, locked: true)

    try #require(
      unlocked > 0 && locked > 0,
      "measured \(unlocked)/\(locked) — the harness returned nothing, which is not a pass")

    #expect(
      locked > unlocked,
      """
      the level rail wants \(locked)pt locked and \(unlocked)pt unlocked, so it looks \
      IDENTICAL in hands-free. That mode keeps the microphone open after the key is \
      released, and this design would give the user nothing to read it from. Add a \
      treatment; do not relax this.
      """)

    // And it must still FIT, or the badge is announced into a clipped region. The
    // pill's width is fixed, so content wider than it is silently cut.
    #expect(
      locked <= RecordingPillDesign.levelRail.width,
      """
      locked content wants \(locked)pt inside a \(RecordingPillDesign.levelRail.width)pt \
      pill, so the badge or the rail is CLIPPED with nothing reporting it. Shorten the \
      copy or widen the design; do not relax this.
      """)
  }

  /// **KNOWN LIMIT, STATED SO THE NEXT READER DOES NOT REDISCOVER IT BY WRITING THE
  /// TEST ABOVE FOR ALL THREE DESIGNS.** The obvious generalisation — every design
  /// renders differently when locked — goes RED on `.classic` and `.readingWell`,
  /// and BOTH of them have a treatment:
  ///
  /// | design | treatment | why height cannot see it |
  /// |---|---|---|
  /// | `.classic` | a lock glyph after the clock (#5354; before it, the lips doubled and the clock hid) | the glyph is shorter than the lips box; 34pt either way |
  /// | `.readingWell` | filled badge replaces the quiet mode text | same font, same row; 34pt either way |
  /// | `.levelRail` | badge on a NEW row | genuinely taller, which is what the case above reads |
  ///
  /// `RenderedPillHarness` already records why there is no better probe here:
  /// `fittingSize` is blind to paint and `scaleEffect`, and the accessibility tree
  /// is not readable from a hosted view. So "the pill LOOKS different" has no
  /// complete in-process observer, and a version of the case above that passed for
  /// all three would be binding nothing. Those two are Live UAT rows.
  ///
  /// This case is the CONTROL for that claim rather than prose about it: it holds
  /// lock CONSTANT and requires the same answer twice, so a harness returning a
  /// different number per call could not have produced the table above.
  @Test(
    "the same design at the same lock state measures the same twice",
    arguments: RecordingPillDesign.allCases)
  func contentHeightIsStable(design: RecordingPillDesign) throws {
    let first = try RenderedPillHarness.recordingContentHeight(
      design: design, locked: true, width: design.width)
    let second = try RenderedPillHarness.recordingContentHeight(
      design: design, locked: true, width: design.width)
    #expect(
      first == second,
      "\(design) measured \(first) then \(second) with nothing changed between them")
  }

  // MARK: - The instrument's own controls

  /// **An empty slot must be distinguishable from every pill**, or a harness
  /// that silently measured nothing would agree with a table of the right shape.
  @Test("an empty slot measures nothing, and nothing measures like a pill")
  func emptySlotIsDistinguishable() {
    let empty = RenderedPillHarness.rootSize(for: nil as PillDefinition?)
    #expect(empty == .zero, "an empty slot measured \(empty)")
    for row in Self.frozenNotices {
      #expect(
        !(row.width == empty.width && row.height == empty.height),
        "\(row.label) is frozen at the empty-slot size, so its row proves nothing")
    }
  }

  /// **The four notification severities must not all measure the same, and the
  /// TEXT is held constant so that claim is about the severity.**
  ///
  /// An earlier version drove four different catalog requests — `.warning`,
  /// `.error`, `.advisory`, `.interruption` — each carrying its own copy. Cloud
  /// review refuted it: those four measure differently because their MESSAGES
  /// differ, so the control passes just as well against a build that routes every
  /// severity through one style, while claiming to prove the opposite. A control
  /// that cannot fail for the reason it names buys confidence without cover.
  ///
  /// Holding the sentence fixed and varying only the severity makes a collapsed
  /// mapping fail: the four would then measure identically.
  ///
  /// **The first correction held the MESSAGE constant and left a second axis
  /// varying, which cloud review then refuted on the same case.** `isMultiline`
  /// was set for `.advisory` alone, so that row wrapped where the others did not
  /// and could measure differently even under a collapsed mapping — the same
  /// defect the first fix was for, one axis over. A control varies ONE thing;
  /// "the message is now constant" is not that claim, and only enumerating what
  /// else the definition carries gets there.
  ///
  /// Re-measured 2026-08-25 with one sentence, `isMultiline: false` throughout,
  /// at a fixed 280pt: **warning 37, error 38, distress 44, advisory 39** (the
  /// advisory's 52 in the previous revision was its wrapping, not its style).
  /// Three of the four gaps are ONE point, from the SF Symbols' differing
  /// heights — real, small, and the reason this suite claims discrimination
  /// rather than claiming to see paint. The heights are pinned below as well as
  /// compared, because at a one-point spread a mapping could collapse two styles
  /// onto a third and still produce four distinct numbers.
  @Test("the notification severities are told apart by the instrument")
  func severitiesAreDiscriminated() {
    let text = "Something went wrong while polishing your text."
    // EVERY field but `severity` is held fixed. That is the claim.
    let expected: [(NoticeModel.Severity, CGFloat)] = [
      (.warning, 37), (.error, 38), (.distress, 44), (.advisory, 39),
    ]
    let sizes = expected.map { severity, _ in
      RenderedPillHarness.rootSize(
        for: PillDefinition(
          id: RenderedPillHarness.id(),
          content: .notice(
            NoticeModel(
              kind: .notification, text: text, severity: severity,
              isMultiline: false)),
          expiry: .untilReplaced, requestedWidth: .fixed(280)))
    }
    #expect(
      Set(sizes.map { "\($0.width)x\($0.height)" }).count == sizes.count,
      """
      two or more notification severities measured identically on ONE sentence with \
      one wrapping mode: \(sizes). Either the severity-to-style mapping has \
      collapsed, or this instrument cannot tell the treatments apart — and every \
      frozen row above is a claim it cannot support.
      """)
    // **The exact heights are NOT asserted here, and that is deliberate.** They
    // are a reading of one Mac (recorded above as evidence), and the row that
    // pins absolute sizes is skipped on CI for exactly that reason. What travels
    // is the ORDER, which is a relation between measurements in one process: the
    // distress style is the tallest treatment, and it is the one whose height
    // comes from its own chrome rather than from the sentence.
    let tallest = zip(expected, sizes).max(by: { $0.1.height < $1.1.height })
    #expect(
      tallest?.0.0 == .distress,
      """
      \(String(describing: tallest?.0.0)) measured tallest, not .distress. \
      Distinctness alone would not have caught this: with the four barely a point \
      apart, two styles can collapse onto a third and still give four different \
      numbers, so the ordering is the part that says WHICH treatment each got.
      """)
  }

  /// The paired case, so the row above cannot pass merely because five inputs
  /// give five answers: `.neutral` has no style of its own and maps to
  /// `.warning`, so it must measure IDENTICALLY to it. A harness that returned a
  /// different number for every input would fail here.
  @Test("the styleless severity measures as the style it maps to")
  func neutralMeasuresAsWarning() {
    let text = "Something went wrong while polishing your text."
    func size(_ severity: NoticeModel.Severity) -> CGSize {
      RenderedPillHarness.rootSize(
        for: PillDefinition(
          id: RenderedPillHarness.id(),
          content: .notice(NoticeModel(kind: .notification, text: text, severity: severity)),
          expiry: .untilReplaced, requestedWidth: .fixed(280)))
    }
    #expect(
      size(.neutral) == size(.warning),
      """
      `.neutral` measured \(size(.neutral)) against `.warning`'s \(size(.warning)). \
      `OverlayRootView.style(for:)` maps the styleless severity to `.warning` \
      deliberately, so a row landing there is styled-wrong-but-VISIBLE rather than \
      unstyled; if these differ, that mapping moved.
      """)
  }

  /// Reconciles this instrument against a number pinned independently, by a
  /// different rig, before this suite existed. A disagreement here indicts the
  /// harness rather than the app.
  @Test("the classic capsule measures what its own suite already pins")
  func classicAgreesWithTheIndependentPin() throws {
    let contentHeight = try RenderedPillHarness.recordingContentHeight(
      design: .classic, width: 185)
    #expect(
      abs(contentHeight - 34) < 0.01,
      """
      the capsule's content measured \(contentHeight)pt, against the 34pt \
      `RecordingOverlayPreviewChromeTests.capsuleHeightIsPinned` pins (44pt from \
      #2202 until the #5354 Tune-up). Two rigs disagreeing about one pill means one \
      of them is wrong, and this is the newer one.
      """)
  }

  // MARK: - Recording pills

  nonisolated static let frozenRecording:
    [(label: String, design: RecordingPillDesign, locked: Bool, width: CGFloat, height: CGFloat)] =
      [
        // #4841: content-sized; the 92-point reserved box is gone.
        // #5354: the Tune-up Capsule is 34pt in both lock states.
        ("classic.unlocked", .classic, false, 185, 34),
        ("classic.locked", .classic, true, 185, 34),
        ("readingWell.unlocked", .readingWell, false, 400, 34),
        ("readingWell.locked", .readingWell, true, 400, 34),
      ]

  @Test(
    "every recording pill renders exactly what it rendered before Phase 4",
    arguments: RenderedPillFreezeTests.frozenRecording)
  func recordingRowsAreFrozen(
    row: (
      label: String, design: RecordingPillDesign, locked: Bool, width: CGFloat, height: CGFloat
    )
  ) throws {
    let size = RenderedPillHarness.recordingRootSize(design: row.design, locked: row.locked)
    try #require(size.width > 0 && size.height > 0, "\(row.label) measured \(size)")
    #expect(
      size.width == row.width && size.height == row.height,
      "\(row.label) measured \(size.width) x \(size.height), frozen at \(row.width) x \(row.height)"
    )
  }

  /// The reading well earns its height a line at a time, and that growth is the
  /// feature. Frozen as a specific measurement rather than as "taller", because
  /// "taller" also passes if it grows to the wrong size.
  @Test("the reading well grows for words, and by exactly as much as it did")
  func readingWellGrowsForWords() {
    let words = RenderedPillHarness.recordingRootSize(
      design: .readingWell,
      display: .text("the quarterly numbers came in ahead of plan and the board was pleased"))
    #expect(words.width == 400 && words.height == 99, "the reading well measured \(words)")
  }

  // MARK: - The measurement nobody had taken

  /// #4841: every notice now sits in a bubble (Capsule, Level Rail) or a strip
  /// (Reading Well) and the window grows to fit it, so the old 92-point box is
  /// gone. What must still hold is that the longest reviewed copy, in every
  /// interface language, stays a short notice at the existing width: at most
  /// four lines of 11 pt text, never a wall of text beside a 44 pt pill.
  ///
  /// Product Outcome: when this fails, a notice wraps into a tall block that
  /// covers the app behind the pill, or a translation is cut short.
  static let longestNotices: [(reason: RecordingNoticeReason, text: String)] = [
    (.approachingCap, DictationNarrator.copy(for: .approachingCap)),
    (.autoStopUnavailable, DictationNarrator.copy(for: .autoStopUnavailable)),
    (.secureInputActive, DictationNarrator.copy(for: .secureInputActive)),
    (.micSilent(.calm), DictationNarrator.copy(for: .micSilent(.calm))),
    (.micSilent(.strong), DictationNarrator.copy(for: .micSilent(.strong))),
    // The catalog's reviewed translations of the longest notices (literals, so a
    // copy change fails here rather than passing on the new value), typed so the
    // silence lines measure with their mark.
    (.secureInputActive, "Sichere Tastatureingabe aktiv: einige Tastaturfunktionen pausiert"),
    // The longest translation of each remaining reason (character counts read from
    // Localizable.xcstrings): French cap 88, Spanish Secure Input 88, Spanish auto-stop 75.
    (
      .approachingCap,
      "L’enregistrement s’arrête automatiquement dans moins d’une minute (limite de 60 minutes)"
    ),
    (
      .secureInputActive,
      "La entrada segura está activada, por lo que algunas funciones del teclado están en pausa"
    ),
    (
      .autoStopUnavailable,
      "La detención automática al detectar silencio no está disponible ahora mismo"
    ),
    (
      .micSilent(.strong),
      "Dein Mikrofon liefert keinen Ton. Beende die Aufnahme und prüfe es in den Einstellungen."
    ),
    (
      .micSilent(.strong), "Tu micrófono no envía sonido. Detén la grabación y revísalo en Ajustes."
    ),
    (
      .micSilent(.strong),
      "Votre micro n’envoie aucun son. Arrêtez l’enregistrement et vérifiez-le dans Réglages."
    ),
  ]

  @Test(
    "the longest reviewed notice in every language stays within four lines on every design",
    arguments: RecordingPillDesign.allCases)
  func longestNoticesStayShort(design: RecordingPillDesign) throws {
    let bare = try RenderedPillHarness.recordingContentHeight(design: design, width: design.width)
    // Four lines of 11 pt semibold text (measured line height 14.1 pt, so 14.5
    // leaves rounding room but not a fifth line) plus the bubble's 8 pt padding
    // top and bottom and the 4 pt gap: 4 x 14.5 + 16 + 4 = 78.
    let ceiling = bare + 78
    for notice in Self.longestNotices {
      let height = try RenderedPillHarness.recordingContentHeight(
        design: design, notice: notice.text, noticeReason: notice.reason, width: design.width)
      #expect(height > bare, "\(design): the notice never rendered (\(notice.text))")
      #expect(
        height <= ceiling,
        "\(design): \(height)pt with the notice against \(ceiling)pt allowed: \(notice.text)")
    }
  }

  /// The paired case, so the row above cannot pass by measuring nothing. A
  /// notice must make the pill genuinely taller than a bare one.
  @Test("a notice is what makes the capsule grow at all")
  func aNoticeGrowsTheCapsule() throws {
    let bare = try RenderedPillHarness.recordingContentHeight(
      design: .classic, width: 185)
    let withNotice = try RenderedPillHarness.recordingContentHeight(
      design: .classic,
      notice: DictationNarrator.copy(for: .approachingCap), width: 185)
    #expect(
      withNotice > bare,
      "a notice measured \(withNotice)pt against a bare \(bare)pt — the banner never rendered")
  }
}
