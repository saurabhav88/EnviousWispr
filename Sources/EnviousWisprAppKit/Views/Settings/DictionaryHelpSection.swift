import EnviousWisprServices
import SwiftUI

/// Help tab of the Dictionary page (#5007; redesigned in #5268 from the founder-approved guided
/// tour mock v3, 2026-12-06), in order: the tour (`DictionaryHelpTour`: three ways to teach
/// EnviousWispr words, one moving picture each), the common questions (closed until clicked, with a
/// topic filter), then the compact Quick Add block. One eager stack inside the Dictionary pane: no
/// second scroller, and no paused notice (Help holds nothing that Enable Dictionary pauses).
///
/// The Quick Add block below was the Quick Add tab (#2497); its record follows, unchanged
/// except where #5007 and #5268 changed the facts (noted in place). Quick Add itself shipped in
/// v2.4.6 (#2381) but has no dedicated teaching page. Select a word in another
/// app, trigger Quick Add by shortcut or from the menu bar, and save it to the
/// dictionary without opening this settings window first. This tab teaches
/// that it exists, right where people are already looking at their word list.
/// Read-only: it links to Keybinds for the shortcut and explains the menu bar
/// route; it never touches `QuickAddWiring` or its coordinator.
///
/// **No demo frame here, and that is the shipped decision (#2497, founder
/// 2026-09-02).** The tab originally carried a 16:10 gradient panel captioned
/// "PREVIEW COMING SOON", holding space for a screen recording that was never
/// captured; it shipped that way and Codex reopened #2497 against it. Rather
/// than record the video, the founder cut the panel: the three steps and the
/// two callouts already carry the whole explanation, and a permanent IOU
/// drawn in the release build is a worse claim than no picture at all. Do not
/// reintroduce a placeholder frame — a real recording, or nothing. (#5268's tour pictures are not
/// that frame: they are finished illustrations drawn from the real pills, sheet copy and panel copy.)
///
/// **No standalone intro line either, and that is the same decision.** One was
/// drafted to stand where the frame had been, on the worry that the tab would
/// otherwise open cold on "1. Highlight a word"; the founder rejected the
/// premise, because the Dictionary page always opens on Your Words
/// (`SettingsNavigationState.dictionaryTab` defaults to `.yourWords`) and this tab is only
/// ever reached by clicking a rail row that already reads "Quick Add / Add from
/// any app". Nobody arrives here without having asked for it. (#5007: the steps now sit
/// under their own "Quick Add" heading inside Help, so they still never open cold.)
///
/// The step titles and the keyboard/menu-bar callouts are the real,
/// final copy — verified
/// against `ShortcutBinding.swift` (default chord) and `MenuBarController.swift`
/// (the menu item's real title and behavior) rather than composed from memory
/// (cloud review, PR caught two invented product claims: a default-off
/// shortcut and a category picker that don't exist). #5268 keeps only the step titles here: the
/// tour's third way shows the steps, and the block stays so the five Quick Add search places are
/// always on the page (§3.5).
///
/// **The shortcut shown is the LIVE configured one, run through the SAME
/// ownership check the menu bar's own hint uses
/// (`MenuBarController.shortcutLabel`) rather than a bare format
/// call** — two more cloud-review rounds caught, in order: a hardcoded
/// "Control Option W" that goes wrong the moment someone rebinds Quick Add
/// on Keybinds; and, once that was fixed to read the live binding, that the
/// live binding can still lose arbitration to Record or Cancel
/// (`ShortcutMatcher.ownsItsBinding`) — this tab must not advertise a
/// chord that will not actually fire, so it falls back to pointing at the
/// menu bar when that happens. #5268: the label is worked out once per change of any binding
/// (Record or Cancel can change who owns the chord) and kept, never in `body`: a shortcut label
/// lookup during layout was caught in a main-thread hang (#5222).
struct DictionaryHelpSection: View {
  /// The tour's way, owned by `SettingsNavigationState` (#5268 §3.5).
  @Binding var tourWay: HelpTourWay
  /// Opens another Dictionary tab (the tour's Open Self-Learning and Open Your Words links).
  let openTab: (DictionaryTab) -> Void

  @Environment(\.settingsNavigate) private var navigate
  @Environment(\.dictionaryScrollToTop) private var scrollToTop
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(SettingsManager.self) private var settings

  /// The chord to teach, or `nil` when Quick Add's configured binding has
  /// lost arbitration to Record or Cancel (`MenuBarController
  /// .shortcutLabel`, the same authority the menu bar's own hint
  /// uses — never a second ownership check re-derived here). Showing a chord
  /// that will not actually trigger Quick Add is worse than showing nothing.
  /// Shared by the tour's third picture, its caption and the shortcut callout.
  @State private var shortcutLabel: String?
  /// Raised by "Watch how" to play the tour's third way again.
  @State private var tourReplay = 0
  @State private var topic: DictionaryHelpCopy.Topic?
  /// The questions whose answers are shown. Window life only.
  @State private var openQuestions: Set<String> = []

  var body: some View {
    VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
      DictionaryHelpTour(
        way: $tourWay, replayRequest: $tourReplay, shortcutLabel: shortcutLabel,
        onSelect: { tourWay = $0 }, onOpenLink: openLink)
      questions
      quickAddBlock
    }
    .onChange(of: settings.shortcutBindings, initial: true) { _, bindings in
      let label = MenuBarController.shortcutLabel(for: .quickAdd, bindings: bindings)
      if label != shortcutLabel { shortcutLabel = label }
    }
  }

  private func openLink(_ way: HelpTourWay) {
    switch way {
    case .learns: openTab(.selfLearning)
    case .addWord: openTab(.yourWords)
    case .quickAdd: navigate(.keybinds)
    }
  }

  // MARK: Questions

  private var questions: some View {
    BrandedSection(header: DictionaryHelpCopy.questionsHeader) {
      let shown = DictionaryHelpCopy.questions.filter { topic == nil || $0.topic == topic }
      BrandedRow(showDivider: true) {
        BrandedSegmentedPicker(
          options: [
            (String(localized: DictionaryHelpCopy.filterAll), nil, nil),
            (String(localized: DictionaryHelpCopy.filterSelfLearning), nil, .selfLearning),
            (String(localized: DictionaryHelpCopy.filterAddingWords), nil, .addingWords),
            (String(localized: DictionaryHelpCopy.filterGeneral), nil, .general),
          ],
          selection: $topic, comfortable: true)
      }
      VStack(alignment: .leading, spacing: 0) {
        ForEach(Array(shown.enumerated()), id: \.element.id) { index, item in
          HelpQuestionRow(
            question: item, isOpen: openQuestions.contains(item.id),
            showDivider: index < shown.count - 1, onToggle: { toggle(item.id) })
        }
      }
      // One animation for the whole list (swift-patterns RULE: animate-the-container-not-children);
      // none with Reduce Motion.
      .animation(reduceMotion ? nil : DesignMotion.brisk, value: openQuestions)
      .animation(reduceMotion ? nil : DesignMotion.brisk, value: topic)
    }
  }

  private func toggle(_ id: String) {
    if openQuestions.contains(id) { openQuestions.remove(id) } else { openQuestions.insert(id) }
  }

  // MARK: Quick Add

  /// The step titles and the two callouts, always on the page whatever way or filter is shown:
  /// the five Quick Add search results land here (#5268 §3.5).
  private var quickAddBlock: some View {
    BrandedSection(header: DictionaryHelpCopy.quickAddHeader) {
      BrandedRow(showDivider: false) {
        VStack(alignment: .leading, spacing: DesignSpacing.xxl) {
          stepTitles
          calloutRow
          Button {
            watchHow()
          } label: {
            EnviousButtonLabel(
              DictionaryHelpCopy.watchHow, size: .medium,
              systemImage: "play.circle")
          }
          .settingsButton(.quiet, size: .medium, isEnabled: true)
        }
      }
    }
  }

  /// Shows the tour's third way and plays it again once its picture is back in view.
  private func watchHow() {
    tourWay = .quickAdd
    tourReplay += 1
    scrollToTop()
  }

  /// The three steps' titles, numbered, in a row or a column when the row does not fit.
  private var stepTitles: some View {
    cardRow {
      stepTitle(1, SettingsItemCopy.Dictionary.quickAddStep1)
        .settingsMapRegistration(.quickAddStep1)
      stepTitle(2, SettingsItemCopy.Dictionary.quickAddStep2)
        .settingsMapRegistration(.quickAddStep2)
      stepTitle(3, SettingsItemCopy.Dictionary.quickAddStep3)
        .settingsMapRegistration(.quickAddStep3)
    }
  }

  private func stepTitle(_ number: Int, _ title: LocalizedStringResource) -> some View {
    HStack(spacing: DesignSpacing.lg) {
      HelpStepNumber(number: number)
      Text(title)
        .settingsRowLabel()
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(DesignSpacing.xl)
    .background(Color.stInputBg, in: RoundedRectangle(cornerRadius: DesignRadius.lg, style: .continuous))
    .accessibilityElement(children: .combine)
  }

  /// Three cards in one row, or a column when the row does not fit.
  private func cardRow<Cards: View>(@ViewBuilder _ cards: () -> Cards) -> some View {
    let cards = cards()
    // ViewThatFits: three cards in one row need real width — in a narrow window
    // the Dictionary tab pane is narrow enough that a stacked column reads better
    // than three squeezed cards.
    return ViewThatFits(in: .horizontal) {
      HStack(alignment: .top, spacing: 12) { cards }
      VStack(alignment: .leading, spacing: 12) { cards }
    }
  }

  private var calloutRow: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 12) {
        shortcutCallout
        menuBarCallout
      }
      VStack(spacing: 12) {
        shortcutCallout
        menuBarCallout
      }
    }
  }

  private var shortcutCallout: some View {
    Button {
      navigate(.keybinds)
    } label: {
      calloutContent(
        icon: "keyboard",
        label: String(localized: SettingsItemCopy.Dictionary.quickAddShortcut),
        // The LIVE configured shortcut, not the shipped default — this must
        // stay correct after someone rebinds Quick Add on Keybinds. When it
        // currently conflicts with Record or Cancel, say so rather than
        // showing a chord that will not fire.
        value: shortcutLabel.map {
          String(
            localized: "\($0). Change it under Keybinds.",
            comment:
              "Dictionary settings, Quick Add teaching card: the current shortcut. %@ is a key combination. Keybinds is a settings page name."
          )
        }
          ?? String(
            localized: "Currently unavailable — set one under Keybinds.",
            comment:
              "Dictionary settings, Quick Add teaching card: no shortcut is active. Keybinds is a settings page name."
          )
      )
      // The button's own layout expands to full width and draws its own
      // background; without an explicit content shape the padding around
      // the text is not part of the tappable area.
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityHint("Opens Keybinds")
    .settingsArrivalFocusControl()
    .settingsMapRegistration(.quickAddShortcut)
  }

  private var menuBarCallout: some View {
    calloutContent(
      icon: "circle.grid.2x2",
      label: String(localized: SettingsItemCopy.Dictionary.quickAddMenuBar),
      // Verified against MenuBarController.swift: the item's real title is
      // "Add to Dictionary" (nothing selected) or "Add "<word>"" — never
      // literally "Quick Add".
      value: String(localized: SettingsItemCopy.Dictionary.quickAddMenuBarBody)
    )
    .settingsMapRegistration(.quickAddMenuBar)
  }

  private func calloutContent(icon: String, label: String, value: String) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: icon)
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(.stAccent)
        .frame(width: 26, alignment: .center)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(label)
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
        Text(value)
          .settingsRowLabel()
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(12)
    .background(Color.stInputBg, in: RoundedRectangle(cornerRadius: DesignRadius.lg, style: .continuous))
  }
}

/// The numbered disc on a Help step: the Quick Add card's, shared with the other steps.
struct HelpStepNumber: View {
  let number: Int

  var body: some View {
    Text("\(number)")
      .font(.system(size: 12, weight: .bold))
      .foregroundStyle(.stAccent)
      .frame(width: 22, height: 22)
      .background(Color.stAccentLight, in: Circle())
  }
}

/// One Help question that opens (#5268 §3.3, approved mock v3): a button with the topic icon, the
/// question and a chevron that turns when open, and the answer below it while open. The owner keeps
/// which questions are open and animates the list as one container. It draws its own row padding
/// and divider (as `BrandedRow` would) so the padding sits inside the button and the whole header
/// opens the question.
struct HelpQuestionRow: View {
  let question: DictionaryHelpCopy.Question
  let isOpen: Bool
  let showDivider: Bool
  let onToggle: () -> Void

  /// The icon column's width, so answers line up under the question text.
  static let iconWidth: CGFloat = 20

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Button(action: onToggle) {
        HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.xl) {
          Image(systemName: question.icon)
            .foregroundStyle(.stAccent)
            .frame(width: Self.iconWidth)
            .accessibilityHidden(true)
          Text(question.question)
            .font(.stRowLabel)
            .foregroundStyle(.stTextPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
          Image(systemName: "chevron.right")
            .foregroundStyle(.stTextTertiary)
            .rotationEffect(.degrees(isOpen ? 90 : 0))
            .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, SettingsLayout.rowPaddingH)
        .padding(.top, SettingsLayout.rowPaddingV)
        .padding(.bottom, isOpen ? DesignSpacing.sm : SettingsLayout.rowPaddingV)
        // The whole header, padding included, opens the question.
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityValue(
        Text(isOpen ? DictionaryHelpCopy.questionOpen : DictionaryHelpCopy.questionClosed))
      if isOpen {
        Text(question.answer)
          .foregroundStyle(.stTextBody)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.leading, SettingsLayout.rowPaddingH + Self.iconWidth + DesignSpacing.xl)
          .padding(.trailing, SettingsLayout.rowPaddingH)
          .padding(.bottom, SettingsLayout.rowPaddingV)
      }
      if showDivider {
        Divider()
          .overlay(Color.stDivider)
          .padding(.horizontal, SettingsLayout.rowPaddingH)
      }
    }
  }
}
