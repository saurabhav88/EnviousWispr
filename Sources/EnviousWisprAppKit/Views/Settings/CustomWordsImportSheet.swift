import EnviousWisprCore
import EnviousWisprPostProcessing
import SwiftUI

/// The Custom Words import sheet (#1657 PR-F1 shell, #1669 PR-F2c review).
///
/// One observable model, one root `switch`, one container-level `.animation()`
/// — one root switch without timers or
/// permissions logic. Paste, file, and supported-app sources all feed the same
/// review and commit path.
///
/// The sheet is reachable through the "Import" button in Your Words, shipped to
/// release users from v2.4.1.
/// Dismissing at any point cancels in-flight work and writes nothing.
struct CustomWordsImportSheet: View {
  /// #4866: with Reduce Motion on, a screen change swaps at once (no 20 pt slide, no fade);
  /// the state still changes. Same swap shape as swift-patterns RULE: swap-whole-screens-without-animation.
  private static func screenTransition(reduceMotion: Bool) -> AnyTransition {
    reduceMotion
      ? .identity
      : .asymmetric(
        insertion: .opacity.combined(with: .offset(y: 20)),
        removal: .opacity
      )
  }

  /// The one container animation for a screen change; nil under Reduce Motion (#4866).
  static func stepAnimation(reduceMotion: Bool) -> Animation? {
    reduceMotion ? nil : .easeInOut(duration: 0.25)
  }

  @State private var model: CustomWordsImportFlowModel
  @State private var showDiscardConfirm = false
  @Environment(\.dismiss) private var dismiss
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  /// `startingWith` opens on that method's screen instead of the method picker (#3034).
  init(
    dependencies: CustomWordsImportFlowModel.Dependencies,
    startingWith method: CustomWordsImportFlowModel.Method? = nil
  ) {
    _model = State(
      initialValue: method.map {
        CustomWordsImportFlowModel.starting(at: $0, dependencies: dependencies)
      } ?? CustomWordsImportFlowModel(dependencies: dependencies))
  }

  var body: some View {
    // The macOS-15+ native window-close protection (#1700) is a second,
    // deliberately separate, best-effort layer for the OS-level window-close
    // trigger only — it is NOT proven reliable for this app's real nested
    // sheet-inside-window topology (see the plan's empirical findings), so it
    // is never relied on for Cancel/Escape/Done, which always use the local
    // dialog below on every macOS version.
    if #available(macOS 15.0, *) {
      sheetContent
        .sunlitSheet()
        .dismissalConfirmationDialog(
          "You've entered words. This will discard them.",
          shouldPresent: model.hasDiscardableDraft
        ) {
          Button("Discard", role: .destructive) { model.cancel() }
          Button("Keep editing", role: .cancel) {
            model.keepEditingDiscardableDraft()
          }
        }
    } else {
      sheetContent.sunlitSheet()
    }
  }

  private var sheetContent: some View {
    VStack(alignment: .leading, spacing: 16) {
      header

      ZStack {
        let transition = Self.screenTransition(reduceMotion: reduceMotion)
        switch model.step {
        case .methodPicker:
          ImportMethodPickerScreen(model: model)
            .transition(transition)
        case .paste:
          ImportPasteScreen(model: model)
            .transition(transition)
        case .upload:
          ImportUploadScreen(model: model)
            .transition(transition)
        case .smartImportAppPicker:
          ImportSmartAppPickerScreen(model: model)
            .transition(transition)
        case .review:
          ImportReviewScreen(model: model)
            .transition(transition)
        case .working(let work):
          ImportWorkingScreen(work: work)
            .transition(transition)
        case .result(let result):
          ImportResultScreen(
            result: result,
            droppedAliasCollisionCount: model.droppedAliasCollisionCount
          )
          .transition(transition)
        }
      }
      .animation(Self.stepAnimation(reduceMotion: reduceMotion), value: model.step)

      footer
    }
    .padding(24)
    .frame(width: 480)
    // The footer's Cancel is not the only way out: closing the settings window
    // or clearing the sheet route dismisses without it, and an in-flight load
    // or comparison would otherwise keep running against a sheet that is gone.
    .onDisappear { model.cancel() }
    // Single mechanism for Cancel, Escape, and Done, on every macOS version
    // (#1700) — see `requestCancel()`.
    .confirmationDialog(
      "You've entered words. This will discard them.",
      isPresented: $showDiscardConfirm,
      titleVisibility: .visible
    ) {
      Button("Discard", role: .destructive) {
        model.cancel()
        dismiss()
      }
      Button("Keep editing", role: .cancel) {
        model.keepEditingDiscardableDraft()
      }
    }
  }

  /// Single authority for every explicit discard action (Cancel, Escape via
  /// the same `.keyboardShortcut(.cancelAction)`, and Done) (#1700). Calls
  /// `model.cancel()` explicitly on the no-draft path rather than relying
  /// solely on `.onDisappear`, so cleanup is part of the action's own
  /// contract, not a lifecycle side effect.
  private func requestCancel() {
    if model.hasDiscardableDraft {
      showDiscardConfirm = true
    } else {
      model.cancel()
      dismiss()
    }
  }

  private var header: some View {
    HStack(spacing: 8) {
      if model.canGoBack {
        Button { model.goBack() } label: {
          EnviousButtonLabel("Back")
        }
        .settingsButton(isEnabled: true)
      }
      Text(title)
        .font(.title3)
        .bold()
      Spacer(minLength: 0)
    }
  }

  @ViewBuilder
  private var footer: some View {
    HStack {
      Spacer()
      switch model.step {
      case .result:
        // Routed through requestCancel() (#1700): a `.nothingFound`,
        // `.nothingCompatible` or `.failed` result still holds an uncommitted
        // draft, so Done confirms first in those cases;
        // `.completed`/`.nothingApproved`/`.alreadyHaveAll` proceed silently
        // unless a paste draft from a different method was abandoned, same
        // as before. The overlaid, zero-opacity button gives Escape the same
        // route: without it, this screen has no `.cancelAction` button at
        // all, so Escape would dismiss the system sheet directly and reach
        // `.onDisappear`'s unconfirmed cleanup — the exact bug this issue is
        // about, left open on the one screen this change touches (Codex
        // code-diff review). `.overlay` rather than a second sibling button:
        // a sibling would reserve its own layout footprint, visibly shifting
        // Done off the trailing edge (Codex, round 3). `.opacity(0)` rather
        // than `.hidden()`: `.hidden()` views cannot receive or respond to
        // interactions at all per Apple's own documentation, which would
        // silently reintroduce the exact Escape bug this button exists to
        // fix (Codex, round 4) — `.opacity` only affects rendering, not hit
        // testing or shortcut dispatch. `.accessibilityHidden(true)` keeps
        // VoiceOver/Full Keyboard Access from exposing two overlapping
        // "Done" controls at the same location (Codex, round 6) — it only
        // affects the accessibility tree, not keyboard shortcut dispatch.
        //
        // #2447 restyles the VISIBLE button only. The zero-opacity overlay below
        // stays a raw `Button` deliberately: it exists to carry `.cancelAction`
        // and is never seen, so a hover treatment on it would be decoration for
        // a control nobody can look at -- and every word of the comment above
        // describes constraints on THAT button, which restyling risks quietly
        // invalidating.
        Button {
          requestCancel()
        } label: {
          EnviousButtonLabel("Done")
        }
        .settingsButton(.filled, isEnabled: true, shortcut: .defaultAction)
        .overlay {
          Button("Done") { requestCancel() }
            .keyboardShortcut(.cancelAction)
            .opacity(0)
            .accessibilityHidden(true)
            // **`.opacity(0)` hides it from the EYE, not from the POINTER.** The
            // comment above records why `.hidden()` was rejected -- a hidden view
            // receives no interaction, which killed shortcut dispatch. What that
            // left behind is a fully hit-testable control sitting on top of the
            // visible one: clicks reached the same action so nothing looked
            // wrong, and the visible button's hover never fired because the
            // pointer never reached it (cloud review, #2447).
            //
            // Hit testing and shortcut dispatch are separate paths: Apple
            // documents `allowsHitTesting` as governing "hit test operations"
            // and pointer interaction, while a keyboard shortcut fires for a
            // control "anywhere in the frontmost window", which is a presence
            // condition. This restores the pointer to the button underneath
            // while leaving Escape's route intact -- verified by pressing Escape
            // on this screen, not inferred from the two doc pages.
            .allowsHitTesting(false)
        }
      case .review:
        Button {
          requestCancel()
        } label: {
          EnviousButtonLabel("Cancel")
        }
        .settingsButton(isEnabled: true, shortcut: .cancelAction)
        Button {
          model.confirm()
        } label: {
          EnviousButtonLabel(verbatim: confirmTitle)
        }
        .settingsButton(.filled, isEnabled: true, shortcut: .defaultAction)
      case .methodPicker, .paste, .upload, .smartImportAppPicker, .working:
        Button {
          requestCancel()
        } label: {
          EnviousButtonLabel("Cancel")
        }
        .settingsButton(isEnabled: true, shortcut: .cancelAction)
      }
    }
  }

  /// Names the actual consequence, so Confirm is never a mystery button.
  private var confirmTitle: String {
    CustomWordsImportReviewCopy.confirmTitle(approvedCount: model.approvedRows.count)
  }

  private var title: String {
    switch model.step {
    case .methodPicker:
      return String(
        localized: "Import words",
        comment: "Your Words, import words: sheet title, the sheet's first step.")
    case .paste:
      return String(
        localized: "Paste words", comment: "Your Words, import words: sheet title, pasting a list.")
    case .upload:
      return String(
        localized: "Open a file", comment: "Your Words, import words: sheet title, choosing a file."
      )
    case .smartImportAppPicker:
      return String(
        localized: "From another app",
        comment: "Your Words, import words: sheet title, choosing another dictation app.")
    case .review:
      return String(
        localized: "Review & Merge",
        comment: "Your Words, import words: sheet title, reviewing what will be added.")
    case .working(.loadingCandidates):
      return String(
        localized: "Finding words", comment: "Your Words, import words: sheet title, working.")
    case .working(.comparing):
      return String(
        localized: "Checking your list", comment: "Your Words, import words: sheet title, working.")
    case .working(.committing):
      return String(localized: "Saving", comment: "Your Words, import words: sheet title, working.")
    case .result(.completed):
      return String(
        localized: "Import complete", comment: "Your Words, import words: sheet title, done.")
    case .result(.nothingFound):
      return String(
        localized: "Nothing to import",
        comment: "Your Words, import words: sheet title, the source had no words.")
    case .result(.nothingCompatible):
      return String(
        localized: "Nothing compatible",
        comment: "Your Words, import words: sheet title, no word could be imported.")
    case .result(.nothingApproved), .result(.alreadyHaveAll):
      return String(
        localized: "Nothing added",
        comment: "Your Words, import words: sheet title, the user added none.")
    case .result(.failed):
      return String(
        localized: "Import didn't finish", comment: "Your Words, import words: sheet title, failed."
      )
    }
  }
}

// MARK: - Method picker

private struct ImportMethodPickerScreen: View {
  let model: CustomWordsImportFlowModel

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Bring your words in from anywhere. Nothing is added until you review it.")
        .settingsReadingCopy()

      ImportMethodCard(
        icon: "doc.on.clipboard",
        title: String(
          localized: "Paste words", comment: "Your Words, import words: method card title."),
        subtitle: String(
          localized: "Paste a list of words from anywhere.",
          comment: "Your Words, import words: method card description.")
      ) {
        model.select(.paste)
      }
      // "Upload" implied a cloud destination for a purely local file read,
      // which fights the local-and-private positioning this whole feature is
      // built on. The copy also names the actual file and BOTH journeys, since
      // six later phases treat the export as their safety net and the person on
      // this screen is often recovering on the same Mac, not migrating (#1699).
      //
      // It deliberately does NOT say "restore". Import is additive: an existing
      // word is reported and skipped, and its aliases and settings are never
      // touched (D15; `confirmWithAllSkippedWritesNothing`). So importing a
      // backup over a library that still has those words restores nothing, and
      // promising otherwise would let someone believe their old settings came
      // back when they did not (Codex review r2, P2). "Bringing your words
      // back" is true of the additive behaviour; the second sentence states the
      // limit rather than leaving the user to discover it.
      ImportMethodCard(
        icon: "square.and.arrow.down",
        title: String(
          localized: "Open a file", comment: "Your Words, import words: method card title."),
        subtitle: String(
          localized:
            "Moving Macs, or bringing your words back? Pick the \(CustomWordsExportPanel.defaultFilename) you exported, a spreadsheet saved as CSV, or a plain list. Words you already have are left as they are.",
          comment:
            "Your Words, import words: method card description. %@ is the export file's name; keep it as written."
        )
      ) {
        model.select(.upload)
      }
      ImportMethodCard(
        icon: "sparkles",
        title: String(
          localized: "From another app", comment: "Your Words, import words: method card title."),
        subtitle: String(
          localized: "Bring your dictionary over from another dictation app.",
          comment: "Your Words, import words: method card description.")
      ) {
        model.select(.smartImport)
      }
    }
  }
}

// MARK: - Review & Merge (PR-F2c)

private struct ImportReviewScreen: View {
  let model: CustomWordsImportFlowModel

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if let staleNotice = model.staleNotice {
        InsetNotice(verbatim: staleNotice)
      }

      Text(summary)
        .settingsReadingCopy()

      ScrollView {
        LazyVStack(alignment: .leading, spacing: 8) {
          ForEach(model.rows) { row in
            ImportReviewRowView(row: row) { decision in
              model.setDecision(decision, forRow: row.id)
            }
          }
        }
      }
      .frame(maxHeight: 280)
    }
  }

  private var summary: String {
    let addable = model.rows.filter(\.isAddable).count
    return CustomWordsImportReviewCopy.summary(
      newCount: addable, existingCount: model.rows.count - addable)
  }

}

private struct ImportReviewRowView: View {
  let row: CustomWordsImportReviewRow
  let setDecision: (CustomWordsImportDecision) -> Void

  var body: some View {
    HStack(alignment: .top, spacing: 11) {
      VStack(alignment: .leading, spacing: 3) {
        Text(row.canonical)
          .font(.stRowLabel)
          .foregroundStyle(.stTextPrimary)
        if let matchSummary = row.matchSummary {
          Text(matchSummary)
            .font(.stHelper)
            .foregroundStyle(.stTextSecondary)
        }
        if let collisionNote = row.collisionNote {
          Text(collisionNote)
            .font(.stHelper)
            .foregroundStyle(.stWarning)
        }
      }
      Spacer(minLength: 0)

      if row.isAddable {
        Toggle(
          "Add",
          isOn: Binding(
            get: { row.decision == .add },
            set: { setDecision($0 ? .add : .skip) }
          )
        )
        .toggleStyle(.checkbox)
        .accessibilityLabel(
          String(
            localized: "import.words.addRow", defaultValue: "Add \(row.canonical)",
            comment:
              "Your Words, import review, VoiceOver: the checkbox that adds a word. %@ is the word."
          ))
      } else {
        Text("Skipped")
          .font(.stHelper)
          .foregroundStyle(.stTextTertiary)
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.sunlitCard(.stSectionBg), in: RoundedRectangle(cornerRadius: 10))
    .overlay(
      RoundedRectangle(cornerRadius: 10).strokeBorder(Color.stDivider, lineWidth: 1)
    )
  }
}

// MARK: - Paste words (PR-P1)

private struct ImportPasteScreen: View {
  @Bindable var model: CustomWordsImportFlowModel
  @FocusState private var isEditorFocused: Bool

  /// Recomputed when the draft changes, NOT on every render (code review r2).
  ///
  /// As a computed property this re-parsed the entire draft on every view
  /// update, on the main actor — so a large pasted list made the editor
  /// progressively less responsive the more it contained.
  @State private var wordCount = 0
  @State private var parseProblem: String?
  /// The in-flight count, so the next edit can cancel it.
  @State private var countingTask: Task<Void, Never>?
  /// True while the on-screen count belongs to an older draft than the one in
  /// the editor. Continue stays disabled until the current draft is counted.
  @State private var isCounting = false

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Paste your words, one per line or separated by commas.")
        .settingsReadingCopy()

      // Bound to the model, not to local state: the sheet rebuilds this screen
      // on every step change, so Back from Review would otherwise hand the
      // user an empty editor and lose their list (code review r1).
      TextEditor(text: $model.pasteDraft)
        .focused($isEditorFocused)
        .font(.body)
        .scrollContentBackground(.hidden)
        .padding(8)
        .frame(height: 200)
        .background(.sunlitCard(.stSectionBg), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
          RoundedRectangle(cornerRadius: 10).strokeBorder(Color.stDivider, lineWidth: 1)
        )
        .accessibilityLabel("Words to import")

      HStack {
        // Says what will actually happen, including the two cases people trip
        // on: nothing typed yet, and duplicates collapsing to fewer words.
        Text(summary)
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
        Spacer(minLength: 0)
        // Over-limit is a refusal, not a warning: Confirm would throw and land
        // the user on the terminal failure screen, which has no Back, so the
        // draft they could have split is gone. Block it where they can still
        // edit it (cloud review, #1683) -- and #2447 makes that refusal VISIBLE,
        // since the system style drew the blocked and the ready states in the
        // same grey.
        Button {
          model.begin(with: PasteWordsImportSource(text: model.pasteDraft))
        } label: {
          EnviousButtonLabel("Continue")
        }
        .settingsButton(
          .filled,
          isEnabled: !(isCounting || wordCount == 0
            || wordCount > CustomWordsImportLimits.maximumCandidates), shortcut: .defaultAction)
      }
    }
    .onAppear {
      isEditorFocused = true
      // Back from Review returns to an existing draft, so the count has to be
      // right on arrival, not only after the next keystroke.
      recount(model.pasteDraft)
    }
    .onChange(of: model.pasteDraft) { _, draft in
      recount(draft)
    }
  }

  /// Counts OFF the main actor, and keeps the parse failure rather than
  /// collapsing it to a zero count.
  ///
  /// Two separate lessons, one function. `try?` here turned a real, actionable
  /// error — an entry longer than the limit — into "No words found", which is
  /// false and left the user stuck with Continue disabled and nothing to act
  /// on (Codex review, #1683). And counting on the main actor made typing feel
  /// heavy: bounded work is still work, and at the ceiling it is 25,000 words
  /// per keystroke (code review r5, #1686).
  ///
  /// Off-main means results can land out of order, so each edit cancels the
  /// previous count and a result is applied only while its draft is still the
  /// current one — otherwise a slow count of a long list could finish after
  /// the user cleared the box and re-enable Continue for text that no longer
  /// exists (code review r6, #1686).
  private func recount(_ draft: String) {
    countingTask?.cancel()
    // The count belongs to the PREVIOUS draft until the new one is counted.
    // Leaving it on screen kept Continue enabled across the gap, so clearing
    // a valid paste — or replacing it with an over-limit one — could still be
    // submitted, landing on a terminal screen with no Back (Codex review,
    // #1686). Moving the count off the main actor is what opened that window;
    // an answer that is merely late must not be treated as current.
    isCounting = true
    countingTask = Task {
      do {
        let counted = try await PasteWordsParser.countWords(
          draft, limit: CustomWordsImportLimits.maximumCandidates)
        guard !Task.isCancelled, draft == model.pasteDraft else { return }
        wordCount = counted
        parseProblem = nil
        isCounting = false
      } catch is CancellationError {
        return
      } catch {
        guard !Task.isCancelled, draft == model.pasteDraft else { return }
        wordCount = 0
        parseProblem = error.localizedDescription
        isCounting = false
      }
    }
  }

  private var summary: String {
    // Says it is still working rather than reporting a stale number as
    // current, or flashing "no words found" at text nobody has counted yet.
    if isCounting {
      return String(
        localized: "Counting…", comment: "Your Words, import words: pasted text is being counted.")
    }
    if let parseProblem { return parseProblem }
    let count = wordCount
    switch count {
    case 0 where model.pasteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
      return String(
        localized: "Nothing pasted yet.",
        comment: "Your Words, import words: the paste box is empty.")
    case 0:
      return String(
        localized: "No words found in that text.",
        comment: "Your Words, import words: the pasted text had no words.")
    case 1:
      return String(
        localized: "1 word ready to review.",
        comment: "Your Words, import words: one word found in the pasted text.")
    case let n where n > CustomWordsImportLimits.maximumCandidates:
      // The scan stops one past the limit, so this count is a sentinel rather
      // than a total — and none of these words are "ready to review", because
      // Confirm will refuse the batch. Saying so here beats letting the user
      // find out at the end (Codex review, #1683).
      return String(
        localized:
          "That's more than \(String(CustomWordsImportLimits.maximumCandidates)) words. Paste a smaller batch.",
        comment: "Your Words, import words: the paste is too long. %@ is the limit.")
    default:
      return String(
        localized: "\(String(count)) words ready to review.",
        comment:
          "Your Words, import words: %@ is the number of words found in the pasted text, never 1."
      )
    }
  }
}

// MARK: - Open a file (PR-U1)

/// Deliberately never says "restore" (founder, 2026-07-19).
///
/// v1 import ADDS words you don't have and SKIPS ones you do, leaving existing
/// words and their alternate spellings completely untouched. "Restore" would
/// promise that a word you had edited comes back as it was, which is exactly
/// the overwriting this scope rules out. The screen says what it does.
private struct ImportUploadScreen: View {
  let model: CustomWordsImportFlowModel
  @State private var chooseTask: Task<Void, Never>?
  @State private var chooseRequestID: UUID?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      // One owner for this sentence: the file picker shows the same one.
      Text(verbatim: CustomWordsImportFilePanel.messageText)
        .settingsReadingCopy()

      Text("Words you already have are left exactly as they are.")
        .font(.stHelper)
        .foregroundStyle(.stTextSecondary)

      Button {
        guard chooseTask == nil else { return }
        let requestID = UUID()
        let expectedModel = model
        chooseRequestID = requestID
        chooseTask = Task { @MainActor in
          defer {
            if chooseRequestID == requestID {
              chooseRequestID = nil
              chooseTask = nil
            }
          }
          // The panel is opened first and the file read only after a choice, so
          // cancelling reads nothing and starts no work.
          guard let url = await CustomWordsImportFilePanel.chooseFile() else { return }
          guard !Task.isCancelled,
            chooseRequestID == requestID,
            expectedModel === model,
            expectedModel.step == .upload
          else { return }
          expectedModel.begin(with: FileImportSource(url: url))
        }
      } label: {
        EnviousButtonLabel("Choose a file", systemImage: "folder")
      }
      .settingsButton(.filled, isEnabled: true)
    }
    .onDisappear {
      chooseRequestID = nil
      chooseTask?.cancel()
      chooseTask = nil
    }
  }
}

// MARK: - From another app (PR-4a/b/c)

private struct ImportSmartAppPickerScreen: View {
  let model: CustomWordsImportFlowModel
  /// Detection runs when this screen appears, not at launch or when the sheet
  /// opens: an installed competitor is never quietly inspected in the
  /// background, only when the user has asked to see this list.
  @State private var installed: [String] = []
  @State private var didLookForApps = false

  private var registry: SmartImportRegistry { .v1 }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Bring the words across from another dictation app you use.")
        .settingsReadingCopy()

      if !didLookForApps {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("Looking for apps on this Mac.").settingsReadingCopy()
        }
      } else if installed.isEmpty {
        InsetNotice(
          text: """
            No supported dictation apps found on this Mac. \
            EnviousWispr can read \(SmartImportSupportedAppsCopy.sentence(for: registry)).
            """)
      } else {
        ForEach(registry.adapters.filter { installed.contains($0.identifier) }, id: \.identifier) {
          adapter in
          ImportMethodCard(
            icon: "app.badge",
            title: adapter.displayName,
            subtitle: String(
              localized: "Read your words from \(adapter.displayName).",
              comment: "Your Words, import words: another app's card. %@ is that app's name.")
          ) {
            model.begin(with: SmartImportSource(adapter: adapter))
          }
        }
      }

      // Says the honest shape of the migration before they commit to it: this
      // brings NEW words across WITH the alternate spellings that correct
      // them. Every match against a word already in the library is Skip-only
      // (CustomWordsImportReviewRow.allowedDecisions) — this sentence must
      // not read as a promise to enrich those (GitHub cloud review, PR #1748).
      Text(
        "New words come across with the alternate spellings you set up in the other app."
      )
      .font(.stHelper)
      .foregroundStyle(.stTextSecondary)
    }
    .task {
      // Off the main actor: this touches the filesystem.
      let detect = model.detectInstalledApps
      let found = await Task.detached { () -> [String] in
        // Detached rather than a plain Task: a plain Task inherits MainActor
        // from this view, and these are disk existence checks across several
        // locations. Nothing here needs actor context.
        detect()
      }.value
      installed = found
      didLookForApps = true
    }
  }
}

private struct ImportWorkingScreen: View {
  let work: CustomWordsImportFlowModel.Work

  var body: some View { ImportWorkingRow(label: label) }

  private var label: String {
    switch work {
    case .loadingCandidates:
      return String(
        localized: "Looking for words to import.", comment: "Your Words, import words: working.")
    case .comparing:
      return String(
        localized: "Comparing against your existing words.",
        comment: "Your Words, import words: working.")
    case .committing:
      return String(
        localized: "Saving your approved changes.", comment: "Your Words, import words: working.")
    }
  }
}

private struct ImportResultScreen: View {
  let result: CustomWordsImportFlowModel.Result
  let droppedAliasCollisionCount: Int

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Image(systemName: icon)
          .font(.system(size: 14, weight: .medium))
          .foregroundStyle(tint)
          .accessibilityHidden(true)
        Text(message)
          .settingsReadingCopy()
        Spacer(minLength: 0)
      }

      if droppedAliasCollisionCount > 0, case .completed = result {
        Text(droppedCollisionMessage)
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
      }
    }
  }

  private var icon: String {
    switch result {
    case .completed: return "checkmark.circle.fill"
    case .nothingFound, .nothingCompatible, .nothingApproved, .alreadyHaveAll: return "info.circle"
    case .failed: return "exclamationmark.triangle"
    }
  }

  private var tint: Color {
    switch result {
    case .completed: return .stSuccess
    case .nothingFound, .nothingCompatible, .nothingApproved, .alreadyHaveAll: return .stAccent
    case .failed: return .stWarning
    }
  }

  private var message: String { CustomWordsImportResultCopy.message(for: result) }

  private var droppedCollisionMessage: String {
    CustomWordsImportResultCopy.droppedCollisionMessage(count: droppedAliasCollisionCount)
  }
}

/// The Review & Merge summary line (#3142), outside the private screen so tests can pin it.
enum CustomWordsImportReviewCopy {
  /// The confirm button, whole, by count (#3142).
  static func confirmTitle(approvedCount count: Int) -> String {
    switch count {
    case 0:
      return String(
        localized: "Add nothing",
        comment: "Your Words, import words: confirm button when no word is chosen.")
    case 1:
      return String(
        localized: "Add 1 word", comment: "Your Words, import words: confirm button for one word.")
    default:
      return String(
        localized: "Add \(String(count)) words",
        comment: "Your Words, import words: confirm button. %@ is the number of words, never 1.")
    }
  }

  /// Whole sentences chosen by the two counts, never "word" or "words" spliced in (#3142).
  static func summary(newCount: Int, existingCount: Int) -> String {
    switch (newCount, existingCount) {
    case (0, 0):
      return String(
        localized: "Nothing to review.",
        comment: "Your Words, import review: the file had no words.")
    case (1, 0):
      return String(
        localized: "1 new word found.", comment: "Your Words, import review: one new word.")
    case (let new, 0):
      return String(
        localized: "\(String(new)) new words found.",
        comment: "Your Words, import review: %@ is the number of new words, never 1.")
    case (0, let have):
      return String(
        localized: "You already have all \(String(have)) of these.",
        comment:
          "Your Words, import review: every word in the file is already in the list. %@ is how many."
      )
    case (1, let have):
      return String(
        localized: "1 new word found. \(String(have)) you already have.",
        comment: "Your Words, import review: one new word. %@ is the number already in the list.")
    case (let new, let have):
      return String(
        localized: "\(String(new)) new words found. \(String(have)) you already have.",
        comment:
          "Your Words, import review: the first %@ is the number of new words (never 1), the second the number already in the list."
      )
    }
  }
}

/// The picker's "EnviousWispr can read …" list, built from the registry.
///
/// The registry owns the NAMES and this owns the SENTENCE. Keeping the
/// formatter in AppKit rather than pushing user-facing English down into
/// PostProcessing is deliberate: moving presentation copy a layer down purely
/// so a PostProcessing test could reach it is the "convenience is not
/// justification" case, and the AppKit test target can reach it here anyway.
///
/// Generated rather than hand-written because a page that wrongly LEAVES AN
/// APP OUT contains no mention of it to find — the omission is invisible to any
/// sweep for the new app's name (#1944). A hand-maintained list goes stale on
/// the next adapter; this one cannot.
package enum SmartImportSupportedAppsCopy {
  package static func sentence(for registry: SmartImportRegistry) -> String {
    sentence(joining: registry.displayNames)
  }

  /// The same sentence for any registry's names; the snippet picker (#2997) passes
  /// `SnippetImportAppRegistry.displayNames`.
  package static func sentence(joining names: [String]) -> String {
    switch names.count {
    // Localized list formats, each its own key (#3142). The comma between earlier names stays a
    // comma; the format decides the joining word and the final punctuation.
    case 0:
      return String(
        localized: "no apps yet",
        comment:
          "Import: ends the sentence EnviousWispr can read …; used only when no app is supported. Lowercase."
      )
    case 1: return names[0]
    case 2:
      return String(
        localized: "import.appList.two", defaultValue: "\(names[0]) and \(names[1])",
        comment: "Import: two app names in a sentence, as in A and B.")
    default:
      return String(
        localized: "import.appList.more",
        defaultValue: "\(names.dropLast().joined(separator: ", ")), and \(names[names.count - 1])",
        comment:
          "Import: three or more app names. The first %@ is the earlier names already separated by commas, the second the last name."
      )
    }
  }
}
