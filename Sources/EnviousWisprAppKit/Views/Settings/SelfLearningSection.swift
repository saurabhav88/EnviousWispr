import AppKit
import EnviousWisprCore
import EnviousWisprServices
import SwiftUI

/// Self-Learning tab of the Dictionary page (#5007; the learning half of the
/// former Learn from... tab): learn from the user's own edits (#996), fix the
/// words it learned, and the learning memory (#3975). Contacts import moved to
/// its own tab, `ContactsSection`.
///
/// **Its own card, and that is the fix.** The first build put this and Contacts
/// inside one `BrandedSection` as `BrandedRow`s separated by a hairline, so the
/// rows ran together as one column of text with nothing saying where one
/// feature ended (founder, 2026-08-29: "just blends together with no clear UX
/// design"). The approved mockup draws each feature as its own card
/// (`.learn-row`); #5007 gives each its own tab.
struct SelfLearningSection: View {
  @Environment(SettingsManager.self) private var settings
  /// #996 §3.9: whether either switch can work comes from `LearnFromEditsAvailability`, the
  /// value the watcher and the word check read too; this view never asks the model itself.
  @Environment(LearnFromEditsAvailability.self) private var availability
  /// #3975: owns the learning memory the Forget row reads and clears.
  @Environment(CustomWordsCoordinator.self) private var customWords
  /// One value per open request, so the Blocked words window is presented by
  /// item (#5007 §3.3) rather than by a Boolean.
  private struct BlockedWordsRequest: Identifiable {
    let id = UUID()
  }

  @State private var blockedWordsRequest: BlockedWordsRequest?

  var body: some View {
    @Bindable var settings = settings

    VStack(alignment: .leading, spacing: 12) {
      // #5006 (founder 2026-11-26): one heading over both switches, one line
      // each, the learning memory as a third row in the same card.
      Text(LearnFromEditsSettingsPresentation.sectionTitle)
        .font(.stRowTitle)
        .foregroundStyle(.stTextPrimary)
        .accessibilityAddTraits(.isHeader)
      Self.learnCard(verticalPadding: DesignSpacing.xs) {
        VStack(alignment: .leading, spacing: 0) {
          editsLine(settings: $settings)
          Divider().overlay(Color.stDivider)
          fixesLine(settings: $settings)
          if customWords.learnMemoryStored {
            Divider().overlay(Color.stDivider)
            learnMemoryLine
          }
        }
      }
      // On the stack, not the memory row: removing the last blocked fix hides
      // the row while the window and its Undo stay open (#5006 §16.1).
      .sheet(item: $blockedWordsRequest) { _ in
        BlockedWordsSheet().environment(customWords)
      }
    }
    .onAppear {
      customWords.refreshLearnMemorySummary()
      customWords.requestLearnMemoryRefresh()
    }
    // The page itself follows activation too, not only the Blocked words window.
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) {
      _ in customWords.requestLearnMemoryRefresh()
    }
  }

  /// Learn new words (#996 §3.9; "Learn from my edits" until 2026-09-21): one
  /// line with its status word (#5006). The toggle is the stored choice; a
  /// disabled row keeps showing it, and the choice applies again on a Mac that
  /// can act on it. The article link lives in the "?".
  private func editsLine(settings: Bindable<SettingsManager>) -> some View {
    let isAvailable = availability.isAvailable
    let word = LearnFromEditsSettingsPresentation.learningStatus(
      isAvailable: isAvailable, isOn: settings.wrappedValue.learnFromEdits)
    return LearnLine(title: LearnFromEditsSettingsPresentation.rowTitle, status: word.text) {
      SettingsInfoButton(rowTitle: LearnFromEditsSettingsPresentation.rowTitle, tooltip: nil) {
        VStack(alignment: .leading, spacing: DesignSpacing.lg) {
          SettingsHelpText(text: LearnFromEditsSettingsPresentation.learningSwitchHelp)
          // Which apps it works in, how the on-device judge runs and what a
          // remembered word reaches are the article's job, not the card's.
          SettingsHelpArticleLink(
            url: URL(string: LearnFromEditsSettingsPresentation.learnMoreURL),
            label: LearnFromEditsSettingsPresentation.learnMoreLabelResource,
            accessibilityLabel: LearnFromEditsSettingsPresentation.learnMoreAccessibilityLabel)
        }
      }
      // The "Learn more" search result lands on this "?", which holds the
      // article link (#5006, founder 2026-11-26: keep the search result).
      .settingsArrivalFocusControl()
      .settingsMapRegistration(.selfLearningDictionaryLearnMore)
    } trailing: {
      Toggle("", isOn: settings.learnFromEdits)
        .toggleStyle(BrandedToggleStyle())
        .labelsHidden()
        // BrandedToggleStyle wraps label-Spacer-track in a content shape so
        // a labelled row is clickable end to end. With the label hidden its
        // Spacer claims the whole remaining row, which would make the empty
        // middle of this card toggle the switch. `fixedSize` collapses it.
        .fixedSize()
        .disabled(!isAvailable)
        .accessibilityLabel(LearnFromEditsSettingsPresentation.rowTitle)
    }
    .settingsMapRegistration(.selfLearningDictionary)
    .padding(.vertical, DesignSpacing.lg)
  }

  /// Fix words it learned: one line with its status word (#5006), the same for every polish
  /// choice (#5673). Off is the person's own choice and wins; otherwise Enable Dictionary off
  /// shows Paused (switch disabled, no button; the tab's paused notice says why, #5007).
  private func fixesLine(settings: Bindable<SettingsManager>) -> some View {
    let dictionaryOn = settings.wrappedValue.wordCorrectionEnabled
    let word = LearnFromEditsSettingsPresentation.fixingStatus(
      isAvailable: availability.isAvailable, isOn: settings.wrappedValue.fixLearnedWords,
      isDictionaryOn: dictionaryOn)
    let title = String(localized: LearnFromEditsSettingsPresentation.fixesTitle)
    return LearnLine(title: title, status: word.text) {
      SettingsInfoButton(rowTitle: title, tooltip: nil) {
        SettingsHelpText(text: String(localized: LearnFromEditsSettingsPresentation.fixesHelp))
      }
    } trailing: {
      Toggle("", isOn: settings.fixLearnedWords)
        .toggleStyle(BrandedToggleStyle())
        .labelsHidden()
        .fixedSize()
        .disabled(!dictionaryOn)
        .accessibilityLabel(title)
    }
    .settingsMapRegistration(.fixLearnedWords)
    .padding(.vertical, DesignSpacing.lg)
  }

  /// #3975 §3.4, #5006: what the app remembers about the user's fixes, outside
  /// the "?" (founder 2026-11-26). The count opens the Blocked words window,
  /// where one fix or everything can be forgotten.
  private var learnMemoryLine: some View {
    let count = customWords.learnMemoryBlockedCount
    return LearnLine(
      title: String(localized: LearnFromEditsSettingsPresentation.memoryTitle), status: nil,
      trailingDropsBelow: true
    ) {
      SettingsInfoButton(rowTitle: String(localized: LearnFromEditsSettingsPresentation.memoryTitle), tooltip: nil) {
        SettingsHelpText(text: String(localized: LearnFromEditsSettingsPresentation.memoryHelp))
      }
    } trailing: {
      Button {
        blockedWordsRequest = BlockedWordsRequest()
      } label: {
        EnviousButtonLabel(
          verbatim: LearnFromEditsSettingsPresentation.blockedCount(count), trailingSystemImage: "chevron.right")
      }
      .settingsButton(isEnabled: true)
      .accessibilityLabel(LearnFromEditsSettingsPresentation.blockedCountAccessibility(count))
      .settingsArrivalFocusControl()
      .settingsMapRegistration(.selfLearningDictionaryForgetMemory)
    }
    .padding(.vertical, DesignSpacing.lg)
  }

  /// The card each feature sits in, in the shared control fill `stInputBg`, the
  /// same fill the search field on the Your Words tab uses (founder, 2026-10-03).
  /// Shared with `ContactsSection` (#5007), so both tabs draw the same card.
  /// In Sunlit light mode it is frosted like every other page card (#5452); dark keeps `stInputBg`.
  static func learnCard<Content: View>(
    verticalPadding: CGFloat = 14, @ViewBuilder content: () -> Content
  ) -> some View {
    content()
      .padding(.horizontal, 14)
      .padding(.vertical, verticalPadding)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .fill(.sunlitCard(.stInputBg))
      )
      .overlay(
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .strokeBorder(Color.stDivider, lineWidth: 1)
          // A decoration is never in the hit path — these cards contain
          // toggles and a button.
          .allowsHitTesting(false)
      )
  }
}

/// One Learn from line (#5006): title, its "?", a short status word and a trailing
/// control on one line when they fit. When they do not (German or French at the
/// 750 pt window, where this column is about 190 pt wide), the title takes the full
/// width and wraps at word boundaries; its "?", the status word and, with
/// `trailingDropsBelow`, the trailing control follow on the line below; a switch
/// stays on the right.
private struct LearnLine<Help: View, Trailing: View>: View {
  let title: String
  let status: String?
  var trailingDropsBelow = false
  @ViewBuilder let help: () -> Help
  @ViewBuilder let trailing: () -> Trailing

  private var statusText: some View {
    Text(status ?? "").font(.stHelper).foregroundStyle(.stTextSecondary).fixedSize()
  }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(alignment: .center, spacing: DesignSpacing.md) {
        Text(title).settingsRowLabel().fixedSize()
        help()
        if status != nil { statusText }
        Spacer(minLength: DesignSpacing.md)
        trailing()
      }
      HStack(alignment: .center, spacing: DesignSpacing.md) {
        VStack(alignment: .leading, spacing: DesignSpacing.xs) {
          // The title takes the whole width so a long single word ("Korrekturen",
          // "aprendidas") is never split; the "?" and the status follow below it.
          Text(title).settingsRowLabel().fixedSize(horizontal: false, vertical: true)
          HStack(alignment: .center, spacing: DesignSpacing.md) {
            help()
            if status != nil { statusText }
            if trailingDropsBelow { trailing() }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        if !trailingDropsBelow { trailing() }
      }
    }
  }
}
