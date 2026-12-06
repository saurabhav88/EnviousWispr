import SwiftUI

/// "How self-learning works" on the Dictionary Help tab (#5007): a note where the misheard
/// word "twist" is selected, becomes "Tuist", and the real learned-word pill
/// (`CorrectionLearnedPillFace`, as the atlas draws it standalone in `DesignPageCaptures`)
/// appears below, beside three short steps.
///
/// The pill is a picture: fixed progress, the current appearance's palette, no overlay
/// controller, its buttons out of hit testing and accessibility. The whole illustration is
/// one VoiceOver element with one label.
///
/// Motion: the phase lives here, and one `.task(id:)` keyed to whether the demo is on screen
/// and to Reduce Motion plays it. Leaving Help (the leaf unmounts), scrolling it out of the
/// pane or turning Reduce Motion on cancels the task; Reduce Motion shows the final frame only.
/// Help is an eager stack, so scrolling past the demo does not unmount it and `onDisappear`
/// never fires: "on screen" also needs the demo to overlap the scroll view's visible area
/// (#5007 whole-diff review), measured as Apple's `onGeometryChange` example does.
struct DictionaryHelpDemo: View {
  enum Phase { case heard, selected, fixed, learned }

  private struct PlaybackKey: Equatable {
    let isOnScreen: Bool
    let reduceMotion: Bool
  }

  /// The pill the demo shows: the live pill's own copy for a newly added "Tuist".
  static let pill = LearnedCorrectionPillModel(
    id: UUID(), wordID: UUID(), canonical: "Tuist", kind: .added)
  /// How far along the pill's countdown line is drawn; fixed, as in the atlas picture.
  static let railProgress = 0.4
  /// The width at or above which the illustration and its steps sit side by side.
  static let sideBySideMinWidth: CGFloat = 560

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var colorScheme
  @State private var phase: Phase = .heard
  /// False while the main window is minimized, hidden or covered (#5174). Absent outside the
  /// main window, where it counts as seen.
  @Environment(MainWindowOnScreen.self) private var mainWindowOnScreen: MainWindowOnScreen?
  @State private var isMounted = false
  @State private var isInViewport = true
  @State private var width: CGFloat = 0

  /// What is drawn. With Reduce Motion on it is the final frame from the very first render;
  /// the playback task only moves `phase` when motion is allowed.
  private var shownPhase: Phase { reduceMotion ? .learned : phase }

  /// Mounted, the illustration overlapping the visible part of the scroll view, and in a window
  /// someone can see.
  /// Outside a scroll view (no `.scrollView` bounds) the viewport test passes.
  private var isOnScreen: Bool {
    isMounted && isInViewport && (mainWindowOnScreen?.isOnScreen ?? true)
  }

  var body: some View {
    let layout =
      width >= Self.sideBySideMinWidth
      ? AnyLayout(HStackLayout(alignment: .center, spacing: 18))
      : AnyLayout(VStackLayout(alignment: .leading, spacing: 18))
    layout {
      // Only the animated illustration counts: in a narrow window the steps sit below it and
      // can stay in view after it scrolls away.
      illustration
        .onGeometryChange(for: Bool.self) { proxy in
          guard let viewport = proxy.bounds(of: .scrollView) else { return true }
          return proxy.frame(in: .scrollView).intersects(CGRect(origin: .zero, size: viewport.size))
        } action: { isInViewport = $0 }
      steps
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      GeometryReader { proxy in
        Color.clear.onAppear { width = proxy.size.width }
          .onChange(of: proxy.size.width) { _, newWidth in width = newWidth }
      })
    .onAppear { isMounted = true }
    .onDisappear { isMounted = false }
    .task(id: PlaybackKey(isOnScreen: isOnScreen, reduceMotion: reduceMotion)) { await play() }
  }

  /// One pass each time the demo comes into view, then it rests on the final frame. About
  /// 3.7 seconds of motion, under the 5 seconds after which a reader needs a way to stop it
  /// (WCAG 2.2.2 Pause, Stop, Hide; #5007 whole-diff review).
  private func play() async {
    // Reduce Motion: `shownPhase` already draws the final frame; nothing to play.
    guard !reduceMotion, isOnScreen else { return }
    do {
      phase = .heard
      try await Task.sleep(for: .seconds(1.4))
      withAnimation(.easeInOut(duration: 0.25)) { phase = .selected }
      try await Task.sleep(for: .seconds(1.2))
      withAnimation(.easeInOut(duration: 0.2)) { phase = .fixed }
      try await Task.sleep(for: .seconds(0.7))
      withAnimation(.easeOut(duration: 0.35)) { phase = .learned }
    } catch {
      // Cancelled: Help left the screen or Reduce Motion changed. Expected, nothing to report.
    }
  }

  private var illustration: some View {
    ZStack(alignment: .bottom) {
      note
        .frame(maxHeight: .infinity, alignment: .top)
      CorrectionLearnedPillFace(
        line: CorrectionLearnedPillCopy.line(for: Self.pill),
        progress: Self.railProgress,
        palette: PillPalette.forScheme(colorScheme)
      )
      .fixedSize()
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      .opacity(shownPhase == .learned ? 1 : 0)
      .offset(y: shownPhase == .learned ? 0 : 12)
    }
    .padding(14)
    .frame(maxWidth: .infinity)
    .frame(height: 200)
    .background(Color.stWindowBg, in: RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text(DictionaryHelpCopy.demoAccessibility))
    .accessibilityAddTraits(.isImage)
  }

  /// A small app window holding one dictated sentence.
  private var note: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 6) {
        ForEach(0..<3, id: \.self) { _ in
          Circle().fill(Color.stToggleOff).frame(width: 9, height: 9)
        }
        Text(DictionaryHelpCopy.demoAppName)
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
          .padding(.leading, 6)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
      Divider().overlay(Color.stDivider)
      Text(sentence)
        .contentTransition(.interpolate)
        .foregroundStyle(.stTextPrimary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.stSectionBg, in: RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
    .overlay(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
        .strokeBorder(Color.stDivider, lineWidth: 1))
  }

  /// The dictated sentence, with the word styled for the current phase: "twist" as heard,
  /// highlighted while selected, then "Tuist" in the accent colour.
  private var sentence: AttributedString {
    let phase = shownPhase
    let word = phase == .heard || phase == .selected ? "twist" : "Tuist"
    var text = AttributedString(
      String(
        localized: "We set up the new project with \(word) this morning.",
        comment:
          "Dictionary Help, self-learning illustration: a dictated sentence in a note. %@ is the word being corrected, shown as the misheard twist and then the right word Tuist; keep it as is."
      ))
    if let range = text.range(of: word) {
      switch phase {
      case .heard:
        break
      case .selected:
        text[range].backgroundColor = Color.stAccentLight
        text[range].foregroundColor = Color.stAccent
      case .fixed, .learned:
        text[range].foregroundColor = Color.stAccent
      }
    }
    return text
  }

  private var steps: some View {
    VStack(alignment: .leading, spacing: 14) {
      demoStep(1, DictionaryHelpCopy.demoStep1, DictionaryHelpCopy.demoStep1Body)
      demoStep(2, DictionaryHelpCopy.demoStep2, DictionaryHelpCopy.demoStep2Body)
      demoStep(3, DictionaryHelpCopy.demoStep3, DictionaryHelpCopy.demoStep3Body)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func demoStep(
    _ number: Int, _ title: LocalizedStringResource, _ body: LocalizedStringResource
  ) -> some View {
    HStack(alignment: .top, spacing: 10) {
      HelpStepNumber(number: number)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.stRowTitle)
          .foregroundStyle(.stTextPrimary)
        Text(body)
          .foregroundStyle(.stTextBody)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}
