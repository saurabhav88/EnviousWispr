import EnviousWisprServices
import SwiftUI

/// Help tab of the Dictionary page (#5007, founder-approved mock 2026-12-06), in order: how
/// self-learning works (`DictionaryHelpDemo`, a real learned-word pill over a short note), how
/// to add a word yourself, the Quick Add steps below, then always-open answers to common
/// questions in three groups. One eager stack inside the Dictionary pane: no second scroller,
/// no expanding rows (no approved expanding part exists, DESIGN.md Approved parts), and no
/// paused notice (Help holds nothing that Enable Dictionary pauses).
///
/// The Quick Add part below was the Quick Add tab (#2497); its record follows, unchanged
/// except where #5007 changed the facts (noted in place). Quick Add itself shipped in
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
/// reintroduce a placeholder frame — a real recording, or nothing. (#5007's demo is not
/// that frame: it is a finished illustration built from the real pill, about self-learning.)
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
/// The three written steps and the keyboard/menu-bar callouts are the real,
/// final copy — verified
/// against `ShortcutBinding.swift` (default chord) and `MenuBarController.swift`
/// (the menu item's real title and behavior) rather than composed from memory
/// (cloud review, PR caught two invented product claims: a default-off
/// shortcut and a category picker that don't exist).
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
/// menu bar when that happens.
struct DictionaryHelpSection: View {
  @Environment(\.settingsNavigate) private var navigate
  @Environment(SettingsManager.self) private var settings

  /// The chord to teach, or `nil` when Quick Add's configured binding has
  /// lost arbitration to Record or Cancel (`MenuBarController
  /// .shortcutLabel`, the same authority the menu bar's own hint
  /// uses — never a second ownership check re-derived here). Showing a chord
  /// that will not actually trigger Quick Add is worse than showing nothing.
  private var shortcutDisplay: String? {
    MenuBarController.shortcutLabel(for: .quickAdd, bindings: settings.shortcutBindings)
  }

  /// Step 2's full sentence, and now the ONLY place the chord is rendered. It
  /// names the chord only when that chord will actually fire, and otherwise says
  /// nothing about a shortcut at all — the "or the menu bar" half only makes
  /// sense as an ALTERNATIVE when one exists.
  private var triggerStepBody: String {
    if let shortcutDisplay {
      return String(
        localized:
          "Press \(shortcutDisplay), or open the EnviousWispr menu and choose the Add item.",
        comment:
          "Dictionary settings, Quick Add teaching card: step 2. %@ is a key combination. Add is the first word of the menu item; use the same word as that menu item in this language."
      )
    }
    return String(
      localized: "Open the EnviousWispr menu and choose the Add item.",
      comment:
        "Dictionary settings, Quick Add teaching card: step 2 when no keybind is set. Add is the first word of the menu item; use the same word as that menu item in this language."
    )
  }

  var body: some View {
    VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
      BrandedSection(header: DictionaryHelpCopy.demoHeader) {
        DictionaryHelpDemo()
      }
      BrandedSection(header: DictionaryHelpCopy.manualHeader) {
        BrandedRow(showDivider: false) {
          cardRow { manualCards }
        }
      }
      BrandedSection(header: DictionaryHelpCopy.quickAddHeader) {
        BrandedRow(showDivider: false) {
          VStack(alignment: .leading, spacing: 16) {
            cardRow { stepCards }
            calloutRow
          }
        }
      }
      faqGroup(DictionaryHelpCopy.faqSelfLearningHeader, DictionaryHelpCopy.faqSelfLearning)
      faqGroup(DictionaryHelpCopy.faqManualHeader, DictionaryHelpCopy.faqManual)
      faqGroup(DictionaryHelpCopy.faqGeneralHeader, DictionaryHelpCopy.faqGeneral)
    }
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

  @ViewBuilder
  private var manualCards: some View {
    stepCard(
      1, title: String(localized: DictionaryHelpCopy.manualStep1),
      body: String(localized: DictionaryHelpCopy.manualStep1Body))
    stepCard(
      2, title: String(localized: DictionaryHelpCopy.manualStep2),
      body: String(localized: DictionaryHelpCopy.manualStep2Body))
    stepCard(
      3, title: String(localized: DictionaryHelpCopy.manualStep3),
      body: String(localized: DictionaryHelpCopy.manualStep3Body))
  }

  /// One group of questions, every answer always shown.
  private func faqGroup(_ header: LocalizedStringResource, _ items: [DictionaryHelpCopy.Question])
    -> some View
  {
    BrandedSection(header: header) {
      ForEach(Array(items.enumerated()), id: \.offset) { index, item in
        BrandedRow(showDivider: index < items.count - 1) {
          HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: item.icon)
              .foregroundStyle(.stAccent)
              .frame(width: 20)
              .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
              Text(item.question)
                .font(.stRowTitle)
                .foregroundStyle(.stTextPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
              Text(item.answer)
                .foregroundStyle(.stTextBody)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
      }
    }
  }

  @ViewBuilder
  private var stepCards: some View {
    stepCard(
      1,
      title: String(localized: SettingsItemCopy.Dictionary.quickAddStep1),
      body: String(localized: SettingsItemCopy.Dictionary.quickAddStep1Body))
    .settingsMapRegistration(.quickAddStep1)
    stepCard(
      2,
      title: String(localized: SettingsItemCopy.Dictionary.quickAddStep2),
      body: triggerStepBody)
    .settingsMapRegistration(.quickAddStep2)
    stepCard(
      3,
      title: String(localized: SettingsItemCopy.Dictionary.quickAddStep3),
      body: String(localized: SettingsItemCopy.Dictionary.quickAddStep3Body)
    )
    .settingsMapRegistration(.quickAddStep3)
  }

  private func stepCard(_ number: Int, title: String, body: String) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HelpStepNumber(number: number)
      Text(title)
        .settingsRowLabel()
      Text(body)
        .font(.stHelper)
        .foregroundStyle(.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(12)
    .background(Color.stInputBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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
        value: shortcutDisplay.map {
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
    .background(Color.stInputBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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
