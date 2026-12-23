import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI

// Step 4 of Transcribe a File: the transcript, and everything to do with it.

extension TranscribeFileView {
  /// Done (#2817 item 7): the document is the one scrolling child. The action row and the
  /// pinned footer never leave the screen, whatever the document's length. The heading, the
  /// notices, the header card and the view switch stay fixed above the document too when the
  /// window is tall enough for them, which is what the prototype does (`.doc{flex:1;
  /// overflow-y:auto}` between two fixed cards).
  ///
  /// **Below `doneFixedHeaderMinimumHeight` the header scrolls with the document.** The
  /// window's floor is 400 points (`WisprBootstrapper`), and the fixed chrome alone (heading,
  /// header card, switch row, action row, footer, paddings) is near 300 before a single
  /// notice; nothing outside the one `ScrollView` can be reached by scrolling, so at a short
  /// window a fixed header would push the action row off the bottom, which is the exact
  /// defect this layout exists to remove. Found by Codex. The threshold is a pure rule so a
  /// test can pin it; the rendered result at 400 and 750 points is the Live UAT row.
  func donePage(_ size: TranscribeFilePageSize) -> some View {
    VStack(spacing: 0) {
      doneLayout
      pageFooter(size) {}
    }
  }

  private var doneLayout: some View {
    GeometryReader { proxy in
      let headerFixed = Self.doneHeaderIsFixed(availableHeight: proxy.size.height)
      let slim = Self.doneUsesSlimActions(availableHeight: proxy.size.height)
      VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
        if headerFixed {
          doneFixedTop
        }
        ScrollView {
          VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
            if !headerFixed {
              doneFixedTop
            }
            doneDocument
            // Short window: New transcription and the "Dictation still uses" line (#5414)
            // scroll after the document. The main actions stay pinned below, slim, so a long transcript
            // never hides them. The scroll opens at the top, so every notice is seen.
            if slim {
              doneDictationTail
            }
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        doneActions(slim: slim)
      }
      .padding(.top, SettingsLayout.contentTop)
      .padding(.horizontal, SettingsLayout.contentH)
      .padding(.bottom, SettingsLayout.contentBottom)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .sunlitBackground(.page, base: .stPageBg)
  }

  /// The window height below which Done's header scrolls with the document instead of
  /// staying fixed above it. Sized for the tallest fixed set the step can show without a
  /// notice (about 300 points of chrome) plus room for two notices and a Try again button
  /// (about 130) plus a readable slice of document (about 170).
  nonisolated static let doneFixedHeaderMinimumHeight: CGFloat = 600

  /// Whether the heading, notices, header card and view switch stay fixed above the document
  /// at `availableHeight` (the height handed to `doneLayout`, below the step bar and above
  /// the pinned footer). Pure, so `TranscribeFileDoneLayoutTests` can pin the threshold.
  nonisolated static func doneHeaderIsFixed(availableHeight: CGFloat) -> Bool {
    availableHeight >= doneFixedHeaderMinimumHeight
  }

  /// Whether Done pins a slim action row (Copy everything, Save as and Share) at
  /// `availableHeight`, with the "Dictation still uses" line and New transcription after the
  /// document, instead of the full action box: exactly when the header scrolls too. Pure, so
  /// `TranscribeFileDoneLayoutTests` can pin it.
  nonisolated static func doneUsesSlimActions(availableHeight: CGFloat) -> Bool {
    !doneHeaderIsFixed(availableHeight: availableHeight)
  }


  /// The document on Done (#2817: the transcript appears once, here; Working shows only its
  /// card). When there are real turns to show (#2811, phase 4 of #2807) `TurnDocumentView`
  /// draws them; for any document with nothing turn-shaped it falls back to the wizard's own
  /// rendering below — "a solo memo looks exactly like today" (plan §2.1).
  private var doneDocument: some View {
    VStack(alignment: .leading, spacing: 14) {
      TurnDocumentView(
        turns: renderedTurns,
        onRename: { id, name in await coordinator.renameSpeaker(id: id, name: name) },
        onRenameCancelled: { coordinator.noteRenameCancelled() },
        onTurnsDisplayed: { coordinator.noteTurnsDisplayed() },
        fallback: { legacyTranscriptContent }
      )
      .task(
        id: FileImportCoordinator.TurnDiffRequest(
          input: coordinator.turnDiffInput, markedUp: coordinator.documentView == .markedUp)
      ) {
        guard coordinator.documentView == .markedUp else { return }
        await coordinator.prepareTurnDiffs()
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 16)
    .padding(.vertical, 14)
    .background(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius).fill(.sunlitCard(.stSectionBg)))
  }

  /// `TurnDocumentView`'s `diffLookup` reads whatever `prepareTurnDiffs` has cached so far —
  /// `nil` for a turn not yet diffed falls back to that turn's cleaned text (chunk-1's own
  /// contract), never blocking. `coordinator.turnDiffs` is read exactly ONCE here, outside
  /// the closure `render` calls once per turn (found by chunk review): that getter validates
  /// its cache against a freshly-rebuilt `turnDiffInput`, which itself re-slices every turn's
  /// text — calling it per-turn made the whole render pass quadratic in turn count despite the
  /// diffs themselves being cached.
  private var renderedTurns: [TranscriptDocumentPresenter.RenderedTurn]? {
    let diffs = coordinator.turnDiffs
    return TranscriptDocumentPresenter.render(
      turns: coordinator.turns, rawText: coordinator.rawTranscript,
      speakerNames: coordinator.speakerNames, mode: coordinator.documentView,
      timesOn: coordinator.timesOn,
      // Finished, stopped or refused, with no speaker pass still writing or aligning: the
      // same question History asks (`isSettlingTurns`). While the turn text is still being
      // settled, a turn without its words yet is not "unpolished", it is next.
      documentFinished: !coordinator.isSettlingTurns,
      diffLookup: { turn in diffs?[turn.id] })
  }

  /// The wizard's own plain-text rendering — `TurnDocumentView`'s fallback for `turns == nil`.
  /// Done only since #2817; the Working step no longer draws any words.
  @ViewBuilder
  private var legacyTranscriptContent: some View {
    ForEach(
      coordinator.screenShowsRawWords || coordinator.documentView == .markedUp
        ? [] : coordinator.parts
    ) { part in
      VStack(alignment: .leading, spacing: 4) {
        Text(part.text)
          .lineSpacing(6)
          .foregroundStyle(Color.stTextBody)
          .textSelection(.enabled)
        // Only a FAILED polish is marked. A document the user chose not to
        // have polished is not a document with fourteen problems in it.
        if part.isUnpolished {
          Text("This passage could not be cleaned up. These are the raw words.")
            .font(.stHelper)
            .foregroundStyle(Color.stTextSecondary)
        }
      }
    }
    // The marked-up view (#2773): the original words with the cleanup on them, and the
    // counts that are the point. One attributed `Text` PER PASSAGE in a lazy stack (#2817
    // item 5), the shape the turn view already has, so the passages read as paragraphs
    // like the Cleaned view's and only the visible ones are laid out. Measured on the
    // 8,352-word solo memo (PR #2817 items 4+5): main-thread time during a 5 s scroll did
    // not change against the one-text version; the two-hour case was not reproducible.
    // The legend reads the fold; the passages come from the same worker, so the two
    // cannot disagree.
    if coordinator.documentView == .markedUp, !coordinator.parts.isEmpty {
      Group {
        if let markedUp = coordinator.markedUp, let passages = coordinator.markedUpPassages {
          LazyVStack(alignment: .leading, spacing: 12) {
            Text(markedUp.legend)
              .font(.stHelper)
              .foregroundStyle(Color.stTextSecondary)
              .accessibilityLabel("Cleanup summary: \(markedUp.legend)")
            ForEach(Array(passages.enumerated()), id: \.offset) { _, passage in
              MarkedUpPassageText(segments: passage.segments)
                .lineSpacing(6)
            }
          }
        } else {
          ProgressView("Comparing words")
            .controlSize(.small)
        }
      }
      .task(id: coordinator.markedUpInput) { await coordinator.prepareMarkedUp() }
    }
    // The "Original" view and the empty-document floor.
    if coordinator.screenShowsRawWords, !coordinator.rawTranscript.isEmpty {
      Text(coordinator.rawTranscript)
        .lineSpacing(6)
        .foregroundStyle(Color.stTextSecondary)
        .textSelection(.enabled)
    }
  }

  /// #4353 D9: the document notice's words, from the reviewed chunk 3 copy, naming the
  /// provider and model the run used (frozen in the part outcome), never the live selection.
  static func cloudSetupSentence(_ setup: CloudPolishSetupOutcome) -> String {
    switch setup {
    case .noModelChosen(let provider): return PolishSetupSurfaceCopy.chooseModelTitle(provider)
    case .modelUnavailable(let provider, let model):
      return PolishSetupSurfaceCopy.modelNoLongerWorksNotice(model, provider: provider)
    }
  }

  /// Everything above the document on Done: heading, notices, the header card and the view
  /// switch. Fixed on screen; `doneLayout` puts the document's own `ScrollView` under it.
  @ViewBuilder
  private var doneFixedTop: some View {
    pageTitle(
      coordinator.state == .stopped
        ? String(
          localized: "Stopped",
          comment: "Transcribe a File, Done step: heading after the user stopped the run.")
        : (coordinator.nothingSavedToHistory
          ? String(
            localized: "Transcript not saved to History",
            comment: "Transcribe a File, Done step: heading when the History save failed.")
          : String(
            localized: "Your transcript is ready", comment: "Transcribe a File, Done step: heading.")))
    // A refusal raised while a document exists lands HERE rather than on Choose a file,
    // because that page's only offer is another file, which clears it. The
    // sentence sits above the words it did not touch.
    if let reason = visibleRejection {
      InsetNotice(
        verbatim: Self.sentence(for: reason), systemImage: "exclamationmark.triangle", tint: .orange
      )
    }
    // #2772 finding 11, the failure half. The approved plan's table says a failed History
    // write must STOP before polish and show the raw words with Copy and Retry, and must
    // never claim "Saved to History". The words are on screen and only on screen, so this
    // says the actionable thing rather than the diagnostic one.
    // The coordinator owns the WORDING, because it is the only thing that knows whether the
    // original words are safe or whether nothing was saved at all. A single sentence for both
    // would alarm the first user and under-warn the second. Found by Codex.
    if let notice = coordinator.historySaveNotice {
      InsetNotice(verbatim: notice, systemImage: "exclamationmark.triangle", tint: .orange)
    }
    // #4353 D9: one notice for the whole document when its cloud polish had no model, or the
    // chosen model no longer works. It sits above both presentations (speaker turns and plain
    // text). The button goes back to the AI polish page with the import's model menu open; it
    // changes no setting and runs nothing until the person picks and starts again.
    if let setup = coordinator.cloudSetupNotice {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        InsetNotice(
          verbatim: Self.cloudSetupSentence(setup), systemImage: "exclamationmark.triangle",
          tint: .orange)
        Button(PolishSetupSurfaceCopy.selectNewCloudModel) {
          navigation?.requestModelMenu(on: .fileImport)
          coordinator.choosePolisherAgain()
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.stAccent)
      }
    }
    // Background speaker work outlives the visible Working step (#2811 §3 Design correction)
    // and Done has no other Stop, so this one line carries its own. ONE line, saying what is
    // happening ("Finding speakers", then "Cleaning speaker turns: 120 of 372"); the count
    // is what a 48-minute file needs (founder UAT, 2026-09-13).
    if let label = coordinator.speakerStatusLabel {
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        Text(label).foregroundStyle(Color.stTextSecondary)
        Spacer(minLength: 12)
        wizardSecondary(
          String(
            localized: "Stop",
            comment:
              "Transcribe a File, Done step: button that stops the speaker labelling still running."
          )
        ) {
          coordinator.stop()
        }
      }
    }
    // Two distinct stored outcomes (found by chunk review), each with its own honestly-scoped
    // wording (#2811 §3e: neither may imply a retry will fix a cause it cannot, such as
    // #2838's CJK/space-free-script gap) — collapsing them into one message is exactly the
    // "success transitions straight to a silently-unresolved state" gap §3 Design warns about.
    switch coordinator.speakerNoticeReason {
    case .none:
      EmptyView()
    case .failed:
      // Not "couldn't find distinct speakers": `.failed(.noWordTimings)` is reached when the
      // analyzer DID find several and the word timings could not bind them (a space-free
      // script, #2838), so that wording was false for one of this case's own reasons (found
      // by second-pass review). This is true for every stored failure reason.
      InsetNotice(
        text: "Couldn't add speaker labels to this recording.",
        systemImage: "person.crop.circle.badge.questionmark", tint: .orange)
      // Absent, not inert, when a retry could only reach the same failure (no usable word
      // timings): offering it would promise what the retry cannot deliver (§3e).
      if coordinator.canRetrySpeakerAnalysis {
        wizardSecondary(
          String(
            localized: "Try again",
            comment: "Transcribe a File, Done step: button that retries speaker labelling.")
        ) {
          coordinator.retrySpeakerAnalysis()
        }
      }
    case .unresolved:
      InsetNotice(
        text: "Speaker detection didn't finish for this recording.",
        systemImage: "person.crop.circle.badge.questionmark", tint: .orange)
      if coordinator.canRetrySpeakerAnalysis {
        wizardSecondary(
          String(
            localized: "Try again",
            comment: "Transcribe a File, Done step: button that retries speaker labelling.")
        ) {
          coordinator.retrySpeakerAnalysis()
        }
      }
    }
    // ONE row, which is finding 12. Founder, on the shipped two-row version: "You see how
    // cleaned up by EG-1 is on the wrong line and looks unpolished?" The prototype puts the
    // title on the left and a right-aligned run of chips after it, the polisher among them.
    //
    // **`ViewThatFits`, not a `Spacer` inside `WrappingHStack`.** That layout measures each
    // child against the full width and places them in sequence; it never distributes leftover
    // space, so a `Spacer` there does not right-align anything and can take a whole line to
    // itself. A real `HStack` when the row fits, a stacked layout when it does not. Found by
    // Codex.
    BrandedSection {
      ViewThatFits(in: .horizontal) {
        HStack(alignment: .top, spacing: 12) {
          doneTitle.fixedSize(horizontal: true, vertical: false)
          Spacer(minLength: 12)
          doneMetadata.fixedSize(horizontal: true, vertical: false)
        }
        VStack(alignment: .leading, spacing: 10) {
          doneTitle
          doneMetadata.frame(maxWidth: .infinity, alignment: .trailing)
        }
      }
      .padding(.horizontal, SettingsLayout.rowPaddingH)
      .padding(.vertical, SettingsLayout.rowPaddingV)
    }
    documentControls
  }

  /// The view switch on its own row directly above the document, at the regular control
  /// size (#2817 item 6). It was a small control among the header chips, where a caption-size
  /// segmented control read as one more chip rather than as the control that changes what the
  /// whole document shows. The Timestamps switch rides with it because it is the other control
  /// that changes the document; the chips stay chips.
  ///
  /// Each control keeps the gate it had in the chip run: the picker needs parts (it chooses
  /// between cleaned and original words), the switch needs turns (it shows their times). A
  /// labeled document can have turns and no parts, when the polisher never started or a
  /// Stop landed before the first section; the switch stays offered there. Found by the cloud
  /// review of PR #2908.
  ///
  /// One row while the picker and the switch fit side by side, the switch under the picker when
  /// they do not (German and Spanish at the 750 point minimum, #5528), the same choice
  /// `HistoryDocumentHeader` makes for its view row.
  @ViewBuilder
  private var documentControls: some View {
    if !coordinator.parts.isEmpty || coordinator.turns != nil {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 12) {
          documentViewPicker
          Spacer(minLength: 12)
          timestampsSwitch
        }
        VStack(alignment: .leading, spacing: 8) {
          documentViewPicker
          timestampsSwitch
        }
      }
    }
  }

  // The page promises the untouched words are kept. This is where the user reads them,
  // and Copy, Save and Share follow Cleaned and Original; Marked up exports Cleaned.
  // Three states want one picker rather than two links (#2773).
  @ViewBuilder
  private var documentViewPicker: some View {
    if !coordinator.parts.isEmpty {
      Picker(
        "View",
        selection: Binding(
          get: { coordinator.documentView }, set: { coordinator.documentView = $0 })
      ) {
        Text("Cleaned").tag(FileImportCoordinator.DocumentView.cleaned)
        Text("Marked up").tag(FileImportCoordinator.DocumentView.markedUp)
        Text("Original").tag(FileImportCoordinator.DocumentView.original)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .controlSize(.regular)
      .accessibilityLabel("Which words to show")
    }
  }

  // Timestamps on/off (#2811 §2.1) — only meaningful once there are turns to time. The same
  // word History uses; `fixedSize` lets the row above report its true width (#5528).
  @ViewBuilder
  private var timestampsSwitch: some View {
    if coordinator.turns != nil {
      Toggle(
        isOn: Binding(get: { coordinator.timesOn }, set: { coordinator.timesOn = $0 })
      ) {
        Text(
          "Timestamps",
          comment: "History transcript and meeting pages: shows or hides each turn's start time.")
      }
      .controlSize(.regular)
      .toggleStyle(.switch)
      .fixedSize()
    }
  }

  /// "Dictation still uses Parakeet Ultra.", only when this file ran on another model.
  private var doneDictationLine: String? {
    guard let run = coordinator.runSpeech else { return nil }
    let dictation = coordinator.dictationModelNow
    guard run.model != dictation else { return nil }
    return TranscribeFileModelStep.dictationStillUses(fileModelFacts.name(dictation))
  }

  /// How the Done buttons are drawn. `spread` and `wrapped` are the full action box (the last
  /// button at the far edge, or wrapping). `slim` is the short window's pinned row: Copy,
  /// Save as and Share with their words (New transcription scrolls after the transcript).
  /// `slimIcons` is the same row when the words do not fit one row (a longer language): only
  /// Copy keeps its words.
  enum DoneButtonStyle { case spread, wrapped, slim, slimIcons }

  /// An icon-only button face for Save as and Share in the slim row's fallback. The words stay the accessibility name and the
  /// tooltip, so nothing is lost to VoiceOver or the pointer.
  private func doneIconLabel(_ image: String, title: String, chevron: Bool = false, enabled: Bool)
    -> some View
  {
    HStack(spacing: 4) {
      Image(systemName: image)
      if chevron { Image(systemName: "chevron.down") }
    }
    .fontWeight(.semibold)
    .modifier(
      EnviousButtonFace(
        emphasis: .quiet, shape: .roundedRect, size: .medium, paintsEnabled: enabled)
    )
    .accessibilityLabel(title)
    .help(title)
  }

  /// Copy, Save as and Share, plus New transcription in the full action box, in the given style.
  @ViewBuilder
  private func doneButtons(style: DoneButtonStyle) -> some View {
    // **Offered only when there is something to hand over.** Stopping before
    // the first words arrive lands on this step with an empty document, and
    // Copy would then CLEAR the user's clipboard while Save wrote an empty
    // file — both of which destroy something the user had, to give them
    // nothing. Found enumerating (step, state) rather than by review.
    // No trailing arrow on any of these: the arrow means "this moves you forward a
    // step", and copying, saving and starting over do not. Titles relabel while Marked
    // up is showing, disclosing that Copy/Save/Share hand over the CLEANED text instead
    // (#2811 §2.1, generalized from the founder's existing export-substitution rule).
    // Copied for two seconds after a press, then the label again (item 8). The revert
    // is a task keyed on the press time, so a second press restarts the clock and
    // leaving the step cancels it; New transcription clears it with the generation.
    let copy = TranscribeFileExport.copyButtonPresentation(
      label: coordinator.exportButtonLabels.copy, copiedAt: copiedAt, now: Date())
    wizardPrimary(
      copy.title, isEnabled: coordinator.hasDocument,
      systemImage: copy.systemImage, showsArrow: false,
      action: {
        TranscribeFileExport.copy(coordinator.exportText)
        coordinator.noteCopyPressed()
        copiedAt = Date()
      }
    )
    .task(id: copiedAt) {
      guard copiedAt != nil else { return }
      try? await Task.sleep(for: .seconds(TranscribeFileExport.copiedHoldSeconds))
      guard !Task.isCancelled else { return }
      copiedAt = nil
    }
    .onChange(of: coordinator.generation) { _, _ in copiedAt = nil }
    let savePlainText = {
      guard activePickerTask == nil else { return }
      let originatingGeneration = coordinator.generation
      let originatingPresentation = coordinator.wizardPresentationGeneration
      activePickerTask = Task { @MainActor in
        defer { activePickerTask = nil }
        let outcome = await TranscribeFileExport.save(
          suggestedName: coordinator.file?.name,
          isEligible: {
            coordinator.generation == originatingGeneration
              && coordinator.wizardPresentationGeneration == originatingPresentation
          },
          text: { coordinator.exportText }
        )
        guard !Task.isCancelled,
          coordinator.generation == originatingGeneration,
          coordinator.wizardPresentationGeneration == originatingPresentation
        else { return }
        switch outcome {
        case .saved(let fileName): coordinator.noteSaveSucceeded(fileName: fileName)
        case .failed(let error): coordinator.noteSaveFailed(error)
        case nil: break
        }
      }
    }
    let subtitleCapKey = coordinator.subtitleCapabilitiesCacheKey
    let subtitleCaps =
      cachedSubtitleCaps?.key == subtitleCapKey
      ? cachedSubtitleCaps!.capabilities : .unavailable
    let showOriginalSubtitleHint =
      cachedSubtitleCaps?.key == subtitleCapKey
      && (cachedSubtitleCaps?.originalFallbackAvailable ?? false)
    Menu {
      Button(
        String(
          localized: "Plain text (.txt)…",
          comment: "Transcribe a File, Save menu: saves the transcript as a plain text file."
        ),
        action: savePlainText)
      Divider()
      Button(
        String(
          localized: "SRT (.srt)…",
          comment: "Transcribe a File, Save menu: exports timed subtitles in SRT format."
        )
      ) {
        TranscribeFileExport.saveSubtitles(
          coordinator: coordinator, format: .srt, capabilities: subtitleCaps)
      }
      .disabled(!subtitleCaps.canExport)
      Button(
        String(
          localized: "WebVTT (.vtt)…",
          comment: "Transcribe a File, Save menu: exports timed subtitles in WebVTT format."
        )
      ) {
        TranscribeFileExport.saveSubtitles(
          coordinator: coordinator, format: .vtt, capabilities: subtitleCaps)
      }
      .disabled(!subtitleCaps.canExport)
      if showOriginalSubtitleHint {
        Divider()
        Button(SubtitleUnavailableReason.cleanedTimingUnavailable.userFacingMessage) {}
          .disabled(true)
      }
    } label: {
      if style == .slimIcons {
        doneIconLabel(
          "square.and.arrow.down", title: coordinator.exportButtonLabels.save, chevron: true,
          enabled: coordinator.hasDocument)
      } else {
        EnviousButtonLabel(
          verbatim: coordinator.exportButtonLabels.save,
          size: .medium,
          systemImage: "square.and.arrow.down",
          trailingSystemImage: "chevron.down"
        )
        .modifier(
          EnviousButtonFace(
            emphasis: .quiet, shape: .roundedRect, size: .medium,
            paintsEnabled: coordinator.hasDocument)
        )
      }
    }
    .menuStyle(.button)
    .menuIndicator(.hidden)
    .buttonStyle(.plain)
    .fixedSize()
    .disabled(!coordinator.hasDocument)
    // The icon-only row has no visible words, so the control itself carries its name.
    .accessibilityLabel(coordinator.exportButtonLabels.save)
    // #2772 finding 10a: the prototype has FOUR buttons and this one was missing
    // entirely. Anchored to its own frame so the macOS picker points at the button the
    // user pressed rather than at the window corner.
    shareButton(iconOnly: style == .slimIcons)
    // The short window's pinned row ends at Share; New transcription scrolls after the
    // transcript (`doneDictationTail`).
    if style == .spread || style == .wrapped {
      if style == .spread { Spacer(minLength: 12) }
      newTranscriptionButton
    }
  }

  /// New transcription, with its words.
  private var newTranscriptionButton: some View {
    wizardSecondary(
      String(
        localized: "New transcription",
        comment: "Transcribe a File, Done step: button that clears this transcript and starts over."
      ),
      systemImage: "arrow.up"
    ) {
      requestStartOver()
    }
  }

  /// Clears the document, asking first when History does not hold the words on screen.
  func requestStartOver() {
    if coordinator.startOverDiscardsUnsavedWork {
      confirmingDiscard = true
    } else {
      coordinator.startOver()
    }
  }

  /// What a short window shows after the document: the "Dictation still uses" line when there
  /// is one, then New transcription with its words.
  private var doneDictationTail: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let line = doneDictationLine {
        Text(verbatim: line)
          .font(.stHelper)
          .foregroundStyle(Color.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      newTranscriptionButton
    }
    .padding(.horizontal, SettingsLayout.rowPaddingH)
  }

  /// The action row and the save message: fixed under the document's scroll on Done. `slim` is
  /// the short window's version: the save message above one row of buttons, with the
  /// "Dictation still uses" line moved after the document (`doneDictationTail`).
  @ViewBuilder
  private func doneActions(slim: Bool) -> some View {
    BrandedSection {
      VStack(alignment: .leading, spacing: 8) {
        if slim {
          // Seen where the press happened: a message after a long transcript would be missed.
          if let message = coordinator.saveMessage {
            Text(message)
              .font(.stHelper)
              .foregroundStyle(Color.stTextSecondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { doneButtons(style: .slim) }
            HStack(spacing: 10) { doneButtons(style: .slimIcons) }
          }
        } else {
          // #5414: after a file ran on a model dictation does not use, say dictation did not
          // change. Not shown when the file used dictation's own model.
          if let line = doneDictationLine {
            Text(verbatim: line)
              .font(.stHelper)
              .foregroundStyle(Color.stTextSecondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          // One row where it fits, else the buttons wrap: squeezed, their titles broke mid-word.
          ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { doneButtons(style: .spread) }
            WrappingHStack(spacing: 10) { doneButtons(style: .wrapped) }
          }
        }
      }
      .padding(.horizontal, SettingsLayout.rowPaddingH)
      .padding(.vertical, SettingsLayout.rowPaddingV)
      .task(id: coordinator.subtitleCapabilitiesCacheKey) {
        let key = coordinator.subtitleCapabilitiesCacheKey
        guard cachedSubtitleCaps?.key != key else { return }
        guard let inputs = coordinator.makeSubtitleCapabilityInputs() else {
          cachedSubtitleCaps = SubtitleCapCache(
            key: key, capabilities: .unavailable, originalFallbackAvailable: false)
          return
        }
        let result = await HistoryDelivery.computeOffMain { () -> (SubtitleCapabilities, Bool) in
          guard !Task.isCancelled else { return (.unavailable, false) }
          let caps = SubtitleExporter.documentCapabilities(
            rawText: inputs.rawText, cleanedText: inputs.cleanedText, turns: inputs.turns,
            speakerNames: inputs.speakerNames, language: inputs.language, sidecar: inputs.sidecar,
            mode: inputs.mode)
          guard !Task.isCancelled else { return (.unavailable, false) }
          let originalFallback =
            !caps.canExport && inputs.mode == .cleaned
            && SubtitleExporter.documentCapabilities(
              rawText: inputs.rawText, cleanedText: nil, turns: inputs.turns,
              speakerNames: inputs.speakerNames, language: inputs.language,
              sidecar: inputs.sidecar, mode: .original
            ).canExport
          return (caps, originalFallback)
        }
        guard !Task.isCancelled else { return }
        cachedSubtitleCaps = SubtitleCapCache(
          key: key, capabilities: result.0, originalFallbackAvailable: result.1)
      }
    }
    // Sits directly under the buttons that produce it, and stays there, because
    // New transcription is one click away and it clears the document.
    if !slim, let message = coordinator.saveMessage {
      Text(message).foregroundStyle(Color.stTextSecondary)
    }
  }

  /// #2772 finding 11: the badge the approved plan named, and it says only what happened.
  ///
  /// **Three states, not two.** Saved is a green outline. NOT saved says so, in the warning
  /// tone, because a user who is about to close the window needs to know the words are only
  /// on this screen. And a run with no words at all shows nothing rather than reassuring
  /// somebody about a document that does not exist.
  @ViewBuilder
  private var savedToHistoryChip: some View {
    if coordinator.hasDocument {
      if coordinator.isSavedToHistory {
        HStack(spacing: 4) {
          Image(systemName: "checkmark.circle")
          Text("Saved to History")
        }
        .font(.stHelper)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .foregroundStyle(Color.stSuccess)
        .overlay(Capsule().strokeBorder(Color.stSuccess.opacity(0.5)))
      } else {
        HStack(spacing: 4) {
          Image(systemName: "exclamationmark.triangle")
          Text("This version is not saved")
        }
        .font(.stHelper)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .foregroundStyle(Color.stWarning)
        .overlay(Capsule().strokeBorder(Color.stWarning.opacity(0.5)))
        .help("These words are only on this screen. Copy or save them before you leave.")
      }
    }
  }

  private var doneTitle: some View {
    VStack(alignment: .leading, spacing: 1) {
      Text(documentTitle).font(.stRowTitle)
        .lineLimit(1).truncationMode(.middle)
      if let subtitle = documentSubtitle {
        Text(subtitle).font(.stHelper).foregroundStyle(Color.stTextTertiary)
      }
    }
  }

  /// The chips, which wrap among themselves when the row is narrow.
  private var doneMetadata: some View {
    WrappingHStack(spacing: 10) {
      chip(Self.wordCountChip(coordinator.wordCount))
      if let file = coordinator.file {
        chip(FileImportCoordinator.durationText(file.seconds))
      }
      savedToHistoryChip
      speechModelChip
      polishedByChip
    }
  }

  /// #5414: the speech model that wrote THIS document, beside the polisher, so the two engines
  /// read in the order they ran. Drawn as History names it (the waveform and the model's name,
  /// VoiceOver "Speech engine: Cohere Large") in the "Polished by" chip's shape. Without it
  /// the only model on Done was the "Dictation still uses Cohere Small" line, read as the
  /// file's model (live review, 2026-12-17).
  @ViewBuilder
  private var speechModelChip: some View {
    if let name = Self.speechModelName(coordinator) {
      HStack(spacing: DesignSpacing.xs) {
        Image(systemName: "waveform").accessibilityHidden(true)
        Text(verbatim: name)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 4)
      .background(
        RoundedRectangle(cornerRadius: DesignRadius.md).fill(Color.stDivider.opacity(0.35))
      )
      .accessibilityElement(children: .combine)
      .accessibilityLabel(Self.speechModelSpoken(name))
    }
  }

  /// The model's name from the run's frozen choice (`runSpeech`), never the file's list as it
  /// stands now or dictation's model: a pick or a Settings change after the run, and Clean it
  /// again, keep the model that wrote the words. The same names History gives a stored row
  /// (`SpeechModelID.displayName`). Nil before any run, and nil with no words (a Stop before
  /// the first words lands on Done with an empty document), so nothing is claimed.
  static func speechModelName(_ coordinator: FileImportCoordinator) -> String? {
    guard coordinator.hasDocument else { return nil }
    return coordinator.runSpeech?.model.displayName
  }

  /// What VoiceOver reads for the chip: History's own words for the same fact.
  static func speechModelSpoken(_ name: String) -> String {
    String(
      localized: "Speech engine: \(name)",
      comment:
        "History page header, VoiceOver: the speech engine that wrote the words. %@ is its name.")
  }

  /// The polisher, as a CHIP in the same right-hand run rather than on a second line.
  ///
  /// **The provider this document was RUN with**, from the frozen configuration, and named by
  /// `LLMProvider.displayName` so the six names have one owner. Reading the live selection
  /// credited whatever was picked after the run: pick Claude on Change, return to Done, and
  /// unchanged EG-1 output was labelled Claude's. Found by Codex.
  ///
  /// **"Polished by", not "Cleanup engine".** The old wording was chosen so it could not
  /// overrule a passage whose polish failed; that passage carries its own note directly
  /// beneath it, which is closer to the words and says the specific thing. The founder asked
  /// for the prototype's phrasing.
  private var polishedByChip: some View {
    HStack(spacing: 6) {
      Text(polishCredit)
      Button("Change") { coordinator.choosePolisherAgain() }
        .buttonStyle(.plain)
        .foregroundStyle(Color.stAccent)
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 4)
    .background(RoundedRectangle(cornerRadius: DesignRadius.md).fill(Color.stDivider.opacity(0.35)))
  }

  /// What the chip SAYS, which is what happened rather than what was configured.
  ///
  /// **"Polished by EG-1" is a claim about completed work.** The configured provider is not
  /// evidence of any: a refused History write stops the run before a single part is cleaned,
  /// a Stop can land after one of fourteen, and explicit no-polish would still have credited
  /// an engine. None of those carry a passage-level failure note to qualify the claim,
  /// because no passage failed — none ran. Found by Codex.
  ///
  /// Change stays offered in every case: a document that was not polished is exactly the one
  /// a user wants to re-run.
  private var polishCredit: String {
    Self.polishCredit(
      provider: coordinator.runConfiguration?.polishProvider,
      egOneSize: coordinator.runConfiguration?.localPolishModel?.size,
      anyPartPolished: coordinator.parts.contains(where: \.wasPolished))
  }

  /// The rule behind the chip (#2817 item 4, founder 2026-09-12): "Polished by X" whenever
  /// the polisher ran and any part was polished; the exception lives on the section that
  /// kept its raw words ("Not fully polished" beneath it), never on the chip. No provider,
  /// or the provider `None`, reads "No AI polish"; a provider that polished nothing reads
  /// "No AI polish applied". There is no "Partly polished" any more.
  ///
  /// #5442: an EG-1 credit names the size the run froze ("Polished by EG-1 Mini"); nil, a frozen
  /// size this build did not know, reads plain "EG-1".
  static func polishCredit(
    provider: LLMProvider?, egOneSize: EGOneSize?, anyPartPolished: Bool
  ) -> String {
    guard let provider, provider != LLMProvider.none else {
      return String(
        localized: "No AI polish",
        comment: "Transcribe a File, Done step: chip: no cleanup engine was chosen.")
    }
    guard anyPartPolished else {
      return String(
        localized: "No AI polish applied",
        comment: "Transcribe a File, Done step: chip: the cleanup engine ran but cleaned nothing.")
    }
    return String(
      localized: "Polished by \(PolishSetupSurfaceCopy.engineName(provider, egOneSize: egOneSize))",
      comment: "Transcribe a File, Done step: chip. %@ is the cleanup engine's name.")
  }

  /// A readable name for the finished document, and the date under it.
  ///
  /// #2772 finding 12: the founder asked for "Marketing sync . 4 September 2026" rather than
  /// "import-demo.m4a". A file name is what the FILESYSTEM calls the recording; this screen
  /// is about the meeting. Derived rather than asked for, because asking would be a form on
  /// the screen that exists to hand the words over.
  private var documentTitle: String {
    guard let name = coordinator.file?.name else {
      return String(
        localized: "Transcript",
        comment: "Transcribe a File, Done step: the document title when the file has no name.")
    }
    return TranscribeFileExport.readableTitle(fromFileName: name)
  }

  /// The date this DOCUMENT was made, taken from the History row the run created. `Date()`
  /// described today, so a transcript left open overnight relabelled itself. Found by Codex.
  private var documentSubtitle: String? {
    guard let date = coordinator.documentCreatedAt else { return nil }
    return TranscribeFileExport.documentDateFormatter.string(from: date)
  }

  /// The Done step's word count chip. The English has always said "1 words" for one word;
  /// that exact text is kept as its own entry, so other languages can say it naturally.
  static func wordCountChip(_ count: Int) -> String {
    count == 1
      ? String(
        localized: "1 words",
        comment:
          "Transcribe a File, Done step: chip for a one-word transcript. Translate naturally for one word."
      )
      : String(
        localized: "\(String(count)) words",
        comment: "Transcribe a File, Done step: chip. %@ is the transcript's word count, never 1.")
  }

  private func chip(_ text: String) -> some View {
    Text(text)
      .padding(.horizontal, 10)
      .padding(.vertical, 4)
      .background(RoundedRectangle(cornerRadius: DesignRadius.md).fill(Color.stDivider.opacity(0.35)))
  }

  /// Hands the document to whatever the user has: Messages, Mail, AirDrop, Notes.
  ///
  /// **`ShareLink` with a custom label**, which is the platform control and takes this row's
  /// own button as its label. I first wrapped `NSSharingServicePicker` in a 1x1 anchor view
  /// on the stated reason that `ShareLink` renders its own treatment and could not match the
  /// other three buttons. That was false: Apple provides a label initialiser, and chunk 4
  /// already made `SettingsActionButton` usable without an action (since #4506: a label with
  /// `EnviousButtonFace` and no `Button`). Found by Codex; the anchor
  /// machinery is deleted rather than kept beside a correction.
  ///
  /// Shares the TEXT, and the text it shares is whatever is on screen: with "Show original
  /// words" on, the original travels, which is the rule Copy and Save follow. Sharing the
  /// FILE would hand over the recording rather than the transcript, and the recording is the
  /// thing this feature exists to keep on the Mac.
  @ViewBuilder
  private func shareButton(iconOnly: Bool = false) -> some View {
    ShareLink(item: coordinator.exportText) {
      if iconOnly {
        doneIconLabel(
          "square.and.arrow.up", title: coordinator.exportButtonLabels.share,
          enabled: coordinator.hasDocument
        )
        .disabled(!coordinator.hasDocument)
      } else {
        EnviousButtonLabel(
          verbatim: coordinator.exportButtonLabels.share,
          size: .medium,
          systemImage: "square.and.arrow.up"
        )
        .modifier(
          EnviousButtonFace(
            emphasis: .quiet, shape: .roundedRect, size: .medium,
            paintsEnabled: coordinator.hasDocument)
        )
        .disabled(!coordinator.hasDocument)
      }
    }
    .buttonStyle(.plain)
    // Same rule as Copy and Save: nothing to hand over means no offer, rather than a sheet
    // that shares an empty string.
    .disabled(!coordinator.hasDocument || coordinator.exportText.isEmpty)
    .accessibilityLabel(coordinator.exportButtonLabels.share)
  }
}
