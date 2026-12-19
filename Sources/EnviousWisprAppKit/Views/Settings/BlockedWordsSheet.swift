import AppKit
import EnviousWisprCore
import EnviousWisprPostProcessing
import Observation
import SwiftUI

/// What the Blocked words window asks of the learning memory (#5006, #4930 phase 6):
/// `CustomWordsCoordinator` in production, a script in tests. Each action is admitted at the click
/// and answers on its receipt.
@MainActor
protocol BlockedWordsActions: AnyObject {
  var blockedPairs: [LearnMemory.BlockedPair] { get }
  func unblock(_ pair: LearnMemory.BlockedPair) -> SerialCommandDrain.Receipt<
    CustomWordsCoordinator.UnblockResult
  >
  func undoUnblock(_ token: LearnMemory.UnblockToken) -> SerialCommandDrain.Receipt<
    CustomWordsCoordinator.UndoUnblockResult
  >
  func forgetLearnMemory() -> SerialCommandDrain.Receipt<Bool>
  func canUndoUnblock(_ token: LearnMemory.UnblockToken) -> Bool
}

extension CustomWordsCoordinator: BlockedWordsActions {
  func canUndoUnblock(_ token: LearnMemory.UnblockToken) -> Bool {
    learnMemory.isRestorable(token)
  }
}

/// The Blocked words window's own wording for Unblock and Reset learning memory (design review,
/// Dictionary / Blocked words). The rest of the window's copy stays in
/// `LearnFromEditsSettingsPresentation`.
private enum BlockedCopy {
  static let intro = LocalizedStringResource(
    "Unblock a correction to let EnviousWispr learn it again.",
    comment: "Blocked words window: what the list is and what the button on each line does.")
  static let unblockTitle = LocalizedStringResource(
    "Unblock", comment: "Blocked words window: button that unblocks one fix.")
  static func unblockAccessibility(heard: String, fixed: String) -> String {
    String(
      localized: "Unblock \(heard), fixed as \(fixed)",
      comment: "Blocked words window: spoken name of an Unblock button. First %@ is what was heard, second %@ the fixed word.")
  }
  static let unblockFailed = LocalizedStringResource(
    "Couldn’t unblock. Try again.", comment: "Blocked words window: Unblock could not save.")
  static let stillStored = LocalizedStringResource(
    "Earlier correction decisions are still stored.",
    comment: "Blocked words window: under the empty list while the learning memory still holds past decisions, so Reset learning memory is still available.")
  static let resetTitle = LocalizedStringResource(
    "Reset learning memory…",
    comment: "Blocked words window: button that opens the reset confirmation.")
  static let resetAlertTitle = String(
    localized: "Reset all learning memory?",
    comment: "Blocked words window: the reset confirmation: the question.")
  static let resetAlertMessage = String(
    localized: "Clears all blocks and past correction decisions, even outside this search. Words in Your Words stay saved.",
    comment: "Blocked words window: the reset confirmation: what resetting clears and what it keeps.")
  static let resetConfirm = String(
    localized: "Reset memory",
    comment: "Blocked words window: the reset confirmation: the destructive button.")
  static let resetFailed = String(
    localized: "Couldn’t reset. Try again.",
    comment: "Blocked words window: shown when the learning memory could not be reset.")
}

/// The window's own state: the one Undo token, the note, and which controls are busy. Every
/// action admits at the click and its feedback lands only while the window is still the one
/// that asked (`close`) and, for Remove and Undo, no Forget was clicked since: a late answer can
/// never offer an Undo that a Forget already made impossible.
@MainActor @Observable
final class BlockedWordsModel {
  private typealias Copy = LearnFromEditsSettingsPresentation

  enum Focus: Equatable {
    case row(String)
    case search
  }
  struct FocusRequest: Equatable {
    let target: Focus
    let serial: Int
  }

  /// What the latest Remove took away; Undo puts exactly that back.
  private(set) var undoToken: LearnMemory.UnblockToken?
  private(set) var undoWord = ""
  private(set) var note: LocalizedStringResource?
  private(set) var focusRequest: FocusRequest?
  /// A Remove or an Undo is waiting for its answer: they share the one token, so one at a time.
  private(set) var isBusy = false
  private(set) var isForgetting = false

  @ObservationIgnored weak var store: (any BlockedWordsActions)?
  @ObservationIgnored private var isOpen = true
  /// Bumped by every Forget click; Remove and Undo feedback from before it is dropped.
  @ObservationIgnored private var epoch = 0
  @ObservationIgnored private var focusSerial = 0

  init(store: (any BlockedWordsActions)? = nil) {
    self.store = store
  }

  /// The window is gone: no answer lands on it any more.
  func markClosed() { isOpen = false }

  func remove(_ pair: LearnMemory.BlockedPair, next: LearnMemory.BlockedPair?) {
    guard isOpen, !isBusy, !isForgetting, let store else { return }
    isBusy = true
    let asked = epoch
    let receipt = store.unblock(pair)
    Task { @MainActor [weak self] in
      let result = await receipt.result()
      guard let self else { return }
      isBusy = false
      guard isOpen, epoch == asked else { return }
      switch result {
      case .removed(let token):
        if store.canUndoUnblock(token) {
          undoToken = token
          undoWord = pair.fixed
        } else {
          undoToken = nil
        }
        note = nil
      case .alreadyGone:
        note = nil
      case .notRemembered:
        note = BlockedCopy.unblockFailed
        return
      }
      // Focus follows what is listed now, not what was listed at the click.
      if let next, store.blockedPairs.contains(next) {
        focus(.row(next.key))
      } else {
        focus(.search)
      }
    }
  }

  func undo() {
    guard isOpen, !isBusy, !isForgetting, let token = undoToken, let store else { return }
    isBusy = true
    let asked = epoch
    let receipt = store.undoUnblock(token)
    Task { @MainActor [weak self] in
      let result = await receipt.result()
      guard let self else { return }
      isBusy = false
      guard isOpen, epoch == asked else { return }
      switch result {
      case .restored:
        undoToken = nil
        note = nil
      case .expired:
        undoToken = nil
        note = Copy.undoExpired
      case .notRemembered:
        note = Copy.undoFailed
      }
    }
  }

  func forgetAll() {
    guard isOpen, !isForgetting, let store else { return }
    epoch += 1
    isForgetting = true
    let receipt = store.forgetLearnMemory()
    Task { @MainActor [weak self] in
      let deleted = await receipt.result()
      guard let self else { return }
      isForgetting = false
      guard isOpen, deleted else { return }
      undoToken = nil
      note = nil
    }
  }

  private func focus(_ target: Focus) {
    focusSerial += 1
    focusRequest = FocusRequest(target: target, serial: focusSerial)
  }
}

/// The Blocked words window (#5006): every fix the user said no to twice, as
/// heard → fixed, with a local search, Unblock (one Undo, for the latest
/// Unblock) and Reset learning memory behind an in-window confirm. The list, its count and
/// every store decision belong to `CustomWordsCoordinator` and `LearnMemory`;
/// this view only shows them and keeps the one Undo token.
struct BlockedWordsSheet: View {
  @Environment(CustomWordsCoordinator.self) private var customWords
  @Environment(\.dismiss) private var dismiss

  private typealias Copy = LearnFromEditsSettingsPresentation

  @State private var searchText = ""
  @FocusState private var searchFocused: Bool
  /// Command-Z reaches Undo only while the search field is not being edited, so typing
  /// keeps its own text undo.
  @State private var model = BlockedWordsModel()
  @State private var confirmingForget = false
  /// Moves keyboard focus to the next Remove after a Remove.
  @FocusState private var focusedRow: String?

  private static let inset = DesignSpacing.xxl

  private var shown: [LearnMemory.BlockedPair] {
    let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else { return customWords.blockedPairs }
    return customWords.blockedPairs.filter {
      $0.heard.localizedCaseInsensitiveContains(query)
        || $0.fixed.localizedCaseInsensitiveContains(query)
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      titleBar
      Divider().overlay(Color.stDivider)
      header
      list
      Divider().overlay(Color.stDivider)
      if confirmingForget { confirm } else { footer }
    }
    .frame(minWidth: 460, minHeight: 420)
    .sunlitBackground(.page, base: .stPageBg)
    .sunlitSurfaceRoot()
    .onAppear {
      model.store = customWords
      customWords.requestLearnMemoryRefresh()
      searchFocused = true
    }
    .onDisappear { model.markClosed() }
    .onChange(of: model.focusRequest) { _, request in
      switch request?.target {
      case .row(let key): focusedRow = key
      case .search: searchFocused = true
      case nil: break
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in
      customWords.requestLearnMemoryRefresh()
    }
    .onExitCommand {
      if confirmingForget { confirmingForget = false } else { dismiss() }
    }
  }

  private var titleBar: some View {
    HStack(spacing: DesignSpacing.md) {
      Text(Copy.blockedTitle).font(.stRowTitle).foregroundStyle(Color.stTextPrimary)
        .accessibilityAddTraits(.isHeader)
      Spacer(minLength: DesignSpacing.xl)
      Button {
        dismiss()
      } label: {
        EnviousCloseGlyph()
      }
      .buttonStyle(.plain)
      .accessibilityLabel(Text(Copy.blockedClose))
    }
    .padding(.horizontal, Self.inset)
    .padding(.vertical, DesignSpacing.xl)
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.lg) {
      Text(BlockedCopy.intro).settingsReadingCopy()
        .fixedSize(horizontal: false, vertical: true)
      // Controls item 05: the shared search box (magnifier, focus ring, inline clear).
      SearchFieldBox(focused: $searchFocused) {
        TextField(String(localized: Copy.blockedSearch), text: $searchText)
          .focused($searchFocused)
          .accessibilityLabel(Text(Copy.blockedSearch))
      } trailing: {
        SearchFieldClearButton(
          isVisible: !searchText.isEmpty, label: LocalizedStringResource("Clear search")
        ) {
          searchText = ""
          searchFocused = true
        }
      }
    }
    .padding(Self.inset)
  }

  private var list: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 0) {
        let rows = shown
        if customWords.blockedPairs.isEmpty {
          emptyLine(String(localized: Copy.nothingBlocked))
          if customWords.learnMemoryStored {
            Text(BlockedCopy.stillStored).font(.stHelper).foregroundStyle(.stTextSecondary)
              .frame(maxWidth: .infinity)
              .padding(.bottom, DesignSpacing.xxxl)
          }
        } else if rows.isEmpty {
          emptyLine(Copy.noMatch(searchText.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        ForEach(rows) { pair in
          row(pair, next: rows.after(pair))
        }
      }
      .padding(.horizontal, Self.inset)
    }
  }

  private func emptyLine(_ text: String) -> some View {
    Text(text).font(.stHelper).foregroundStyle(.stTextSecondary)
      .frame(maxWidth: .infinity)
      .padding(.vertical, DesignSpacing.xxxl)
  }

  private func row(_ pair: LearnMemory.BlockedPair, next: LearnMemory.BlockedPair?) -> some View {
    VStack(spacing: 0) {
      Divider().overlay(Color.stDivider)
      HStack(spacing: DesignSpacing.lg) {
        HStack(spacing: DesignSpacing.sm) {
          Text(verbatim: pair.heard).foregroundStyle(.stTextSecondary)
          Image(systemName: "arrow.right").foregroundStyle(.stTextTertiary)
            .accessibilityHidden(true)
          Text(verbatim: pair.fixed).foregroundStyle(.stTextPrimary)
        }
        .font(.stBody)
        .frame(maxWidth: .infinity, alignment: .leading)
        Button {
          model.remove(pair, next: next)
        } label: {
          EnviousButtonLabel(BlockedCopy.unblockTitle)
        }
        .settingsButton(isEnabled: !model.isBusy && !model.isForgetting)
        .focused($focusedRow, equals: pair.key)
        .accessibilityLabel(BlockedCopy.unblockAccessibility(heard: pair.heard, fixed: pair.fixed))
      }
      .padding(.vertical, DesignSpacing.md)
    }
  }

  private var footer: some View {
    HStack(spacing: DesignSpacing.lg) {
      // A failure note sits beside Undo while the token is still valid, so a
      // failed Undo (or a failed later Remove) can still be retried.
      if let note = model.note {
        Text(note).font(.stHelper).foregroundStyle(.stTextSecondary)
      } else if model.undoToken != nil {
        Text(Copy.canLearnAgain(model.undoWord)).font(.stHelper).foregroundStyle(.stTextSecondary)
      }
      if model.undoToken != nil {
        Button {
          model.undo()
        } label: {
          EnviousButtonLabel(Copy.undoTitle)
        }
        .settingsButton(
          .quiet, isEnabled: !model.isBusy && !model.isForgetting,
          shortcut: searchFocused ? nil : KeyboardShortcut("z", modifiers: .command))
      }
      if customWords.learnMemoryForgetFailed {
        Text(BlockedCopy.resetFailed).font(.stHelper).foregroundStyle(.stTextSecondary)
      }
      Spacer(minLength: DesignSpacing.md)
      Button(role: .destructive) {
        confirmingForget = true
      } label: {
        EnviousButtonLabel(BlockedCopy.resetTitle)
      }
      .settingsButton(isEnabled: customWords.learnMemoryStored && !model.isForgetting)
      Button {
        dismiss()
      } label: {
        EnviousButtonLabel(Copy.doneTitle)
      }
      .settingsButton(.filled, isEnabled: true, shortcut: .defaultAction)
    }
    .padding(.horizontal, Self.inset)
    .padding(.vertical, DesignSpacing.xl)
  }

  private var confirm: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.lg) {
      Text(BlockedCopy.resetAlertTitle).font(.stRowLabel).foregroundStyle(.stTextPrimary)
      Text(BlockedCopy.resetAlertMessage).settingsReadingCopy()
      HStack(spacing: DesignSpacing.lg) {
        Spacer(minLength: 0)
        Button {
          confirmingForget = false
        } label: {
          EnviousButtonLabel(verbatim: Copy.cancelTitle)
        }
        .settingsButton(.quiet, isEnabled: true)
        Button(role: .destructive) {
          confirmingForget = false
          model.forgetAll()
        } label: {
          EnviousButtonLabel(verbatim: BlockedCopy.resetConfirm)
        }
        .settingsButton(isEnabled: !model.isForgetting)
      }
    }
    .padding(.horizontal, Self.inset)
    .padding(.vertical, DesignSpacing.xl)
    .background(Color.stWarningSoft)
  }
}

extension Array where Element: Identifiable {
  /// The element after `element`, else the one before it, for focus after a removal.
  fileprivate func after(_ element: Element) -> Element? {
    guard let index = firstIndex(where: { $0.id == element.id }) else { return nil }
    if index + 1 < count { return self[index + 1] }
    return index > 0 ? self[index - 1] : nil
  }
}
