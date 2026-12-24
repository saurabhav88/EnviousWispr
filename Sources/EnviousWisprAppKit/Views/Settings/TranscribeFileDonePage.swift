import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI

// Step 4 of Transcribe a File: the transcript, and everything to do with it.

extension TranscribeFileView {
  /// Done (#2817 item 7, #5613): the document is the one scrolling child. The player, the
  /// buttons that hand the words over and the pinned footer never leave the screen, whatever the
  /// document's length. The heading, the notices and the view switch stay fixed above the
  /// document too when the window is tall enough for them.
  ///
  /// **Below `doneFixedHeaderMinimumHeight` the header scrolls with the document.** The
  /// window's floor is 400 points (`WisprBootstrapper`), and the fixed chrome alone (heading,
  /// view switch, player, action row, footer, paddings) is near 300 before a single
  /// notice; nothing outside the one `ScrollView` can be reached by scrolling, so at a short
  /// window a fixed header would push the action row off the bottom, which is the exact
  /// defect this layout exists to remove. Found by Codex. The threshold is a pure rule so a
  /// test can pin it; the rendered result at 400 and 750 points is the Live UAT row.
  func donePage(_ size: TranscribeFilePageSize) -> some View {
    TranscribeFileDoneSoundScope(
      rowID: coordinator.historyID, attempt: coordinator.currentImportAttemptID,
      onFirstPlay: { coordinator.notePlayedAudio() }
    ) { sound in
      VStack(spacing: 0) {
        doneLayout(size, sound)
        doneFooter(size)
      }
    }
    // Copied for two seconds after a press, then the label again (item 8). The revert
    // is a task keyed on the press time, so a second press restarts the clock and
    // leaving the step cancels it; New transcription clears it with the generation.
    .task(id: copiedAt) {
      guard copiedAt != nil else { return }
      try? await Task.sleep(for: .seconds(TranscribeFileExport.copiedHoldSeconds))
      guard !Task.isCancelled else { return }
      copiedAt = nil
    }
    .onChange(of: coordinator.generation) { _, _ in copiedAt = nil }
    .task(id: coordinator.subtitleCapabilitiesCacheKey) { await refreshSubtitleCapabilities() }
  }

  private func doneLayout(_ size: TranscribeFilePageSize, _ sound: TranscribeFileDoneSound)
    -> some View
  {
    GeometryReader { proxy in
      let showsSide = Self.doneShowsSide(pageWidth: size.width)
      let headerFixed = Self.doneHeaderIsFixed(
        availableHeight: proxy.size.height, showsSide: showsSide)
      let gap = Self.doneGap(size)
      VStack(alignment: .leading, spacing: gap) {
        if headerFixed {
          doneHeader(size, isLow: !showsSide && sound.videoSpare.headingIsLow)
            .background(alignment: .top) {
              if !showsSide, let video = sound.video, video.status != .none {
                doneHeadingSpare(size, sound)
              }
            }
            .padding(.bottom, SettingsLayout.sectionSpacing - gap)
        }
        HStack(alignment: .top, spacing: SettingsLayout.sectionSpacing) {
          VStack(alignment: .leading, spacing: gap) {
            doneTranscript(size, sound, headerFixed: headerFixed)
            donePlayer(size, sound)
          }
          if showsSide { doneSide(sound) }
        }
        if !showsSide { doneSlimActions(size, sound) }
      }
      .padding(.vertical, Self.doneEdge(size))
      .padding(.horizontal, SettingsLayout.contentH)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .onPreferenceChange(TranscribeFileVideoPlaceKey.self) { sound.hasVideoPlace = $0 }
    .sunlitBackground(.page, base: .stPageBg)
  }

  /// The window height below which Done's header scrolls with the document instead of
  /// staying fixed above it. Sized for the tallest fixed set the step can show without a
  /// notice (about 300 points of chrome) plus room for two notices and a Try again button
  /// (about 130) plus a readable slice of document (about 170). The player and the chips took
  /// the room the file card had, so the number stands (#5613).
  nonisolated static let doneFixedHeaderMinimumHeight: CGFloat = 600
  /// The slim row and the gap above it, which a page with the cards beside the document does not
  /// have. The window as it first opens has 595 points here.
  nonisolated static let doneSlimRowHeight: CGFloat = 50

  /// Whether the heading, notices and view switch stay fixed above the document
  /// at `availableHeight` (the height handed to `doneLayout`, below the step bar and above
  /// the pinned footer). Pure, so `TranscribeFileDoneLayoutTests` can pin the threshold.
  nonisolated static func doneHeaderIsFixed(availableHeight: CGFloat, showsSide: Bool) -> Bool {
    availableHeight >= doneFixedHeaderMinimumHeight - (showsSide ? doneSlimRowHeight : 0)
  }

  /// Whether "Take it with you" and "Who is talking" stand beside the document. A narrower page
  /// has no room for them: it pins one slim row (Copy everything, Save as, Share and who is
  /// talking) instead, and the names are changed in the document. Exactly one of the two is on
  /// screen, so handing the words over is always one press away. The window first opens with a
  /// page 858 points wide, which has them.
  nonisolated static func doneShowsSide(pageWidth: CGFloat) -> Bool {
    pageWidth >= 840
  }

  /// Near the smallest window the whole player (two rows there) would leave no line of the
  /// transcript in sight, so it is one thin line with its button in the slim row under it. Both
  /// are pinned, as the whole player is.
  nonisolated static func donePlayerIsSmall(_ size: TranscribeFilePageSize) -> Bool {
    size.isShort && !doneShowsSide(pageWidth: size.width)
  }

  /// The view switch and the words, in one card, around the page's one `ScrollView`. When the
  /// header scrolls too it goes inside, above the card. The scroll opens at the top, so every
  /// notice is seen; after that only playback moves it, to the turn being heard, until the
  /// reader scrolls.
  private func doneTranscript(
    _ size: TranscribeFilePageSize, _ sound: TranscribeFileDoneSound, headerFixed: Bool
  ) -> some View {
    // Read once for the whole page: see `renderedTurns`.
    let diffs = coordinator.turnDiffs
    // A picture over the words needs the room of the line that says what the cleanup changed, so
    // that line scrolls with them while the picture shows. Fixed above them, it took the picture
    // away with the first look at Marked up.
    let hasPictureAbove =
      headerFixed && !Self.doneShowsSide(pageWidth: size.width) && sound.showsVideo
    let headingIsLow = hasPictureAbove && sound.videoSpare.headingIsLow
    @Bindable var settings = settings
    @Bindable var sound = sound
    return ScrollViewReader { proxy in
      VStack(spacing: 0) {
        if headerFixed {
          documentControls(size, diffs: diffs, showsChanges: !hasPictureAbove)
        }
        ScrollView {
          VStack(alignment: .leading, spacing: Self.doneGap(size)) {
            if !headerFixed { doneHeader(size) }
            VStack(spacing: 0) {
              if !headerFixed { documentControls(size, diffs: diffs) }
              doneDocument(size, sound, diffs: diffs, showsChanges: hasPictureAbove)
            }
            .modifier(TranscribeFileDoneCard(isDrawn: !headerFixed))
            // Nothing above the words has room for it near the smallest window, or over a picture
            // whose place the heading had to make.
            if size.isShort || headingIsLow, coordinator.isSavedToHistory {
              savedToHistoryChip
                .padding(.horizontal, headingIsLow ? Self.doneTextInset(size) : 0)
                .padding(.bottom, headingIsLow ? DesignSpacing.lg : 0)
            }
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .meetingUserScroll { sound.readerScrolled() }
        .modifier(
          TranscribeFileVideoAboveWords(
            video: sound.video, headerIsFixed: headerFixed,
            isWanted: $settings.transcribeFileShowsVideo, spare: $sound.videoSpare))
      }
      .onPreferenceChange(TranscribeFileVideoChangesKey.self) { sound.videoSpare.changes = $0 }
      .modifier(TranscribeFileDoneCard(isDrawn: headerFixed))
      .overlay(alignment: .bottom) {
        if sound.offersReturnToPlayback {
          HistoryReturnToPlaybackButton { sound.follow = .following }
            .padding(.bottom, DesignSpacing.xl)
        }
      }
      .background {
        if let player = sound.player, let turns = coordinator.turns, !turns.isEmpty {
          MeetingFollowDriver(
            player: player, turns: turns,
            activeTurnID: Binding(get: { sound.activeTurnID }, set: { sound.activeTurnID = $0 }),
            following: sound.follow == .following,
            scroll: { id in
              proxy.scrollTo(TurnRowKey(turnID: id, occurrence: 0), anchor: .center)
            },
            scrollsWhenPlaybackStarts: true
          )
          .id(ObjectIdentifier(player))
        }
      }
    }
  }

  private static func doneTextInset(_ size: TranscribeFilePageSize) -> CGFloat {
    size.isCompact ? DesignSpacing.xxl : 22
  }

  /// Between the parts of the page. On a small page each point is one the words can use: a
  /// longer language takes two lines for the heading.
  private static func doneGap(_ size: TranscribeFilePageSize) -> CGFloat {
    if donePlayerIsSmall(size) { return DesignSpacing.xs }
    return size.isShort ? DesignSpacing.sm : (size.isCompact ? DesignSpacing.md : DesignSpacing.xl)
  }

  /// Above and below the parts of the page.
  private static func doneEdge(_ size: TranscribeFilePageSize) -> CGFloat {
    if donePlayerIsSmall(size) { return DesignSpacing.xs }
    return size.isShort ? DesignSpacing.md : SettingsLayout.contentTop
  }

  /// Above and below the view switch, and above the first words, on a low page.
  private static func doneShortInset(_ size: TranscribeFilePageSize) -> CGFloat {
    donePlayerIsSmall(size) ? DesignSpacing.xs : DesignSpacing.sm
  }

  /// The document on Done (#2817: the transcript appears once, here; Working shows only its
  /// card). When there are real turns to show (#2811, phase 4 of #2807) `TurnDocumentView`
  /// draws them; for any document with nothing turn-shaped it falls back to the wizard's own
  /// rendering below — "a solo memo looks exactly like today" (plan §2.1).
  private func doneDocument(
    _ size: TranscribeFilePageSize, _ sound: TranscribeFileDoneSound,
    diffs: [String: WordDiff.Result]?, showsChanges: Bool
  ) -> some View {
    VStack(alignment: .leading, spacing: 14) {
      if showsChanges { doneChanges(diffs) }
      TurnDocumentView(
        turns: renderedTurns(diffs),
        onRename: { id, name in await coordinator.renameSpeaker(id: id, name: name) },
        onRenameCancelled: { coordinator.noteRenameCancelled() },
        onTurnsDisplayed: { coordinator.noteTurnsDisplayed() },
        onPlayFrom: sound.player.map { player in
          { ms in
            player.seek(toMs: ms)
            player.play()
          }
        },
        activeTurnID: sound.shownTurnID,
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
    // The reading size of History's transcript page (#4611).
    .font(.stCardText)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, Self.doneTextInset(size))
    .padding(
      .vertical,
      size.isShort
        ? Self.doneShortInset(size) : (size.isCompact ? DesignSpacing.lg : DesignSpacing.xxl))
  }

  /// `TurnDocumentView`'s `diffLookup` reads whatever `prepareTurnDiffs` has cached so far —
  /// `nil` for a turn not yet diffed falls back to that turn's cleaned text (chunk-1's own
  /// contract), never blocking. `coordinator.turnDiffs` is read exactly ONCE per page, by
  /// `doneTranscript`, never inside the closure `render` calls once per turn (found by chunk
  /// review): that getter validates its cache against a freshly-rebuilt `turnDiffInput`, which
  /// itself re-slices every turn's text — calling it per-turn made the whole render pass
  /// quadratic in turn count despite the diffs themselves being cached.
  private func renderedTurns(_ diffs: [String: WordDiff.Result]?)
    -> [TranscriptDocumentPresenter.RenderedTurn]?
  {
    TranscriptDocumentPresenter.render(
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
    // The counts stand beside the view switch (`doneChanges`); they and the passages come
    // from the same worker, so the two cannot disagree.
    if coordinator.documentView == .markedUp, !coordinator.parts.isEmpty {
      Group {
        if let passages = coordinator.markedUpPassages {
          LazyVStack(alignment: .leading, spacing: 12) {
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

  /// Everything above the document's card on Done: the heading with the facts line and the
  /// History chip, which engines made the words, then the notices. `doneLayout` decides whether
  /// it is fixed or scrolls. `isLow`: the heading as a low page has it.
  private func doneHeader(_ size: TranscribeFilePageSize, isLow: Bool = false) -> some View {
    VStack(alignment: .leading, spacing: size.isShort ? DesignSpacing.md : DesignSpacing.xl) {
      doneHeading(isLow ? Self.lowPage(size) : size)
      doneNotices
    }
  }

  private func doneHeading(_ size: TranscribeFilePageSize) -> some View {
    VStack(alignment: .leading, spacing: size.isShort ? DesignSpacing.xxs : DesignSpacing.md) {
      doneTitle(size)
      doneCredits(size)
    }
    .environment(\.transcribeFilePageSize, size)
  }

  /// A page as wide as this one and low enough for the low form of what it shows.
  private static func lowPage(_ size: TranscribeFilePageSize) -> TranscribeFilePageSize {
    TranscribeFilePageSize(width: size.width, height: 0)
  }

  /// Tells how much lower the heading is in its low form. Never seen or read out.
  private func doneHeadingSpare(_ size: TranscribeFilePageSize, _ sound: TranscribeFileDoneSound)
    -> some View
  {
    TranscribeFileHeightDifference {
      doneHeading(size)
      doneHeading(Self.lowPage(size))
    }
    .hidden()
    .accessibilityHidden(true)
    .onGeometryChange(for: CGFloat.self) {
      $0.size.height
    } action: {
      sound.videoSpare.heading = $0
    }
    .onDisappear { sound.videoSpare.heading = nil }
  }

  /// Which engines made the words and when, under the facts line: at the end of a long
  /// transcript nobody would meet them. Near the smallest window they are one plain line
  /// instead of chips, so the first lines of the transcript stay in sight below them.
  private func doneCredits(_ size: TranscribeFilePageSize) -> some View {
    VStack(alignment: .leading, spacing: size.isShort ? DesignSpacing.xxs : DesignSpacing.sm) {
      WrappingHStack(spacing: size.isShort ? DesignSpacing.xl : DesignSpacing.md) {
        speechModelChip(size)
        doneChip(polishCredit, size)
        if let documentDate { doneChip(documentDate, size) }
      }
      // #5414: after a file ran on a model dictation does not use, say dictation did not
      // change. Not shown when the file used dictation's own model.
      if let line = doneDictationLine {
        Text(verbatim: line).fixedSize(horizontal: false, vertical: true)
      }
    }
    .font(.stHelper)
    .foregroundStyle(Color.stTextSecondary)
  }

  private func doneTitle(_ size: TranscribeFilePageSize) -> some View {
    pageTitle(
      coordinator.documentWasStopped
        ? String(
          localized: "Stopped",
          comment: "Transcribe a File, Done step: heading after the user stopped the run.")
        : (coordinator.nothingSavedToHistory
          ? String(
            localized: "Transcript not saved to History",
            comment: "Transcribe a File, Done step: heading when the History save failed.")
          : String(
            localized: "Your transcript is ready", comment: "Transcribe a File, Done step: heading."
          )),
      doneFacts
    ) {
      // Near the smallest window the good news waits after the document; bad news never does.
      if !size.isShort || !coordinator.isSavedToHistory { savedToHistoryChip }
    }
  }

  @ViewBuilder
  private var doneNotices: some View {
    // A refusal raised while a document exists lands HERE rather than on Choose a file,
    // because that page's only offer is another file, which clears it. The
    // sentence sits above the words it did not touch.
    problemLine
    // #2772 finding 11, the failure half. The approved plan's table says a failed History
    // write must STOP before polish and show the raw words with Copy and Retry, and must
    // never claim "Saved to History". The words are on screen and only on screen, so this
    // says the actionable thing rather than the diagnostic one.
    // The coordinator owns the WORDING, because it is the only thing that knows whether the
    // original words are safe or whether nothing was saved at all. A single sentence for both
    // would alarm the first user and under-warn the second. Found by Codex.
    if let notice = coordinator.historySaveNotice {
      InsetNotice(verbatim: notice, systemImage: "exclamationmark.triangle", tint: .stWarning)
    }
    // #4353 D9: one notice for the whole document when its cloud polish had no model, or the
    // chosen model no longer works. It sits above both presentations (speaker turns and plain
    // text). The button goes back to the AI polish page with the import's model menu open; it
    // changes no setting and runs nothing until the person picks and starts again.
    if let setup = coordinator.cloudSetupNotice {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        InsetNotice(
          verbatim: Self.cloudSetupSentence(setup), systemImage: "exclamationmark.triangle",
          tint: .stWarning)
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
        systemImage: "person.crop.circle.badge.questionmark", tint: .stWarning)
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
        systemImage: "person.crop.circle.badge.questionmark", tint: .stWarning)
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
  }

  /// The view switch at the top of the document's card, at the regular control
  /// size (#2817 item 6). It was a small control among the header chips, where a caption-size
  /// segmented control read as one more chip rather than as the control that changes what the
  /// whole document shows. The Timestamps switch rides with it because it is the other control
  /// that changes the document; between them stands what the cleanup changed.
  ///
  /// Each control keeps its own gate: the picker needs a cleaned version (it chooses between
  /// cleaned and original words), the switch needs turns (it shows their times). A labeled
  /// document can have turns and no cleaned version, when the polisher never started or after a
  /// Stop; the switch stays offered there. Found by the cloud review of PR #2908.
  ///
  /// One row while the picker and the switch fit side by side, the switch under the picker when
  /// they do not (German and Spanish at the 750 point minimum, #5528), the same choice
  /// `HistoryDocumentHeader` makes for its view row.
  @ViewBuilder
  private func documentControls(
    _ size: TranscribeFilePageSize, diffs: [String: WordDiff.Result]?, showsChanges: Bool = true
  ) -> some View {
    if !coordinator.parts.isEmpty || coordinator.turns != nil {
      // Near the smallest window that line would take one of the few lines of words in sight, so
      // it stands there only while the changes themselves are shown.
      let changes =
        !showsChanges || (size.isShort && coordinator.documentView != .markedUp)
        ? nil : doneChanges(diffs)
      ViewThatFits(in: .horizontal) {
        HStack(spacing: DesignSpacing.xxl) {
          documentViewPicker.fixedSize()
          if let changes { changes.fixedSize() }
          Spacer(minLength: 0)
          timestampsSwitch
        }
        VStack(
          alignment: .leading,
          spacing: Self.donePlayerIsSmall(size) ? DesignSpacing.xxs : DesignSpacing.md
        ) {
          HStack(spacing: 0) {
            documentViewPicker.fixedSize()
            Spacer(minLength: DesignSpacing.md)
            timestampsSwitch
          }
          if let changes { changes.background(Self.changesHeight) }
        }
        VStack(alignment: .leading, spacing: DesignSpacing.md) {
          documentViewPicker
          timestampsSwitch
          if let changes { changes.background(Self.changesHeight) }
        }
      }
      .padding(.horizontal, size.isCompact ? DesignSpacing.xl : DesignSpacing.xxl)
      .padding(.vertical, size.isShort ? Self.doneShortInset(size) : DesignSpacing.xl)
      .frame(maxWidth: .infinity, alignment: .leading)
      Divider()
    }
  }

  /// What the fixed line about the cleanup takes when it has its own row.
  private static var changesHeight: some View {
    GeometryReader {
      Color.clear.preference(
        key: TranscribeFileVideoChangesKey.self, value: $0.size.height + DesignSpacing.md)
    }
  }

  // The page promises the untouched words are kept. This is where the user reads them,
  // and Copy, Save and Share follow Cleaned and Original; Marked up exports Cleaned.
  // Three states want one picker rather than two links (#2773).
  @ViewBuilder
  private var documentViewPicker: some View {
    if coordinator.hasCleanedVersion {
      let modes: [FileImportCoordinator.DocumentView] = [.cleaned, .markedUp, .original]
      BrandedSegmentedPicker(
        options: modes.map { (HistoryTranscriptView.modeLabel($0, polished: false), nil, $0) },
        selection: Binding(
          get: { coordinator.documentView }, set: { coordinator.documentView = $0 })
      )
      .accessibilityElement(children: .contain)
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
          comment: "History transcript and meeting pages: shows or hides each turn's start time."
        )
        .foregroundStyle(Color.stTextPrimary)
      }
      .toggleStyle(BrandedToggleStyle())
      .fixedSize()
    }
  }

  /// "1,204 words removed · 318 changed", once a comparison made for Marked up is there to
  /// read. Counting is that view's work, never started for this line, so before Marked up was
  /// opened nothing stands here.
  private func doneChanges(_ diffs: [String: WordDiff.Result]?) -> DoneChangesLabel? {
    let made =
      coordinator.turns == nil
      ? [coordinator.markedUp].compactMap { $0 } : Array((diffs ?? [:]).values)
    return Self.changesTotal(made, markedUp: coordinator.documentView == .markedUp)
      .map { DoneChangesLabel(legend: $0.legend) }
  }

  /// The counts of every comparison made, or nil when there is nothing to say. No changes at all
  /// is said only while Marked up shows: there it is the answer, the words carry no marks.
  nonisolated static func changesTotal(_ made: [WordDiff.Result], markedUp: Bool)
    -> WordDiff.Result?
  {
    let total = WordDiff.Result(
      segments: [], removedWords: made.reduce(0) { $0 + $1.removedWords },
      changedWords: made.reduce(0) { $0 + $1.changedWords })
    guard !made.isEmpty, markedUp || total.removedWords + total.changedWords > 0 else {
      return nil
    }
    return total
  }

  private struct DoneChangesLabel: View {
    let legend: String
    var body: some View {
      HStack(spacing: DesignSpacing.md) {
        Image(systemName: "sparkles").accessibilityHidden(true)
        Text(verbatim: legend).fixedSize(horizontal: false, vertical: true)
      }
      .font(.stRowLabel)
      .foregroundStyle(Color.stSuccess)
      .accessibilityElement(children: .combine)
      .accessibilityLabel("Cleanup summary: \(legend)")
    }
  }

  /// "Dictation still uses Parakeet Ultra.", only when this file ran on another model.
  private var doneDictationLine: String? {
    guard let run = coordinator.runSpeech else { return nil }
    let dictation = coordinator.dictationModelNow
    guard run.model != dictation else { return nil }
    return TranscribeFileModelStep.dictationStillUses(fileModelFacts.name(dictation))
  }

  /// "Change the polish" and "New transcription" stay in sight at every width. Where their words
  /// do not fit beside the privacy line they first lose their icons; where even that is too wide,
  /// "Change the polish" keeps its icon, with its words for the pointer and VoiceOver. New
  /// transcription clears the page, so it always says so in words.
  @ViewBuilder
  private func doneFooter(_ size: TranscribeFilePageSize) -> some View {
    if size.isNarrow {
      ViewThatFits(in: .horizontal) {
        pageFooter(size) {
          changePolishButton()
          newTranscriptionButton()
        }
        pageFooter(size) {
          changePolishButton(showsIcon: false)
          newTranscriptionButton(showsIcon: false)
        }
        pageFooter(size) {
          Button(action: coordinator.choosePolisherAgain) {
            doneIconLabel("sparkles", title: Self.changePolishTitle, enabled: true)
          }
          .buttonStyle(.plain)
          newTranscriptionButton()
        }
      }
    } else {
      pageFooter(size) {
        changePolishButton()
        newTranscriptionButton()
      }
    }
  }

  private static var changePolishTitle: String {
    String(
      localized: "Change the polish",
      comment:
        "Transcribe a File, Done step: button that opens the AI polish page to clean this transcript again."
    )
  }

  /// Opens the polish page with this document intact.
  ///
  /// Offered in every case: a document that was not polished is exactly the one
  /// a user wants to re-run.
  private func changePolishButton(showsIcon: Bool = true) -> some View {
    wizardSecondary(Self.changePolishTitle, systemImage: showsIcon ? "sparkles" : nil) {
      coordinator.choosePolisherAgain()
    }
  }

  /// New transcription, with its words.
  private func newTranscriptionButton(showsIcon: Bool = true) -> some View {
    wizardSecondary(
      String(
        localized: "New transcription",
        comment: "Transcribe a File, Done step: button that clears this transcript and starts over."
      ),
      systemImage: showsIcon ? "arrow.up" : nil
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
        HStack(spacing: DesignSpacing.md) {
          Image(systemName: "checkmark").accessibilityHidden(true)
          Text("Saved to History")
        }
        .modifier(TranscribeFileDonePill(tint: .stSuccess))
      } else {
        HStack(spacing: DesignSpacing.md) {
          Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
          Text("This version is not saved")
        }
        .modifier(TranscribeFileDonePill(tint: .stWarning))
        .help("These words are only on this screen. Copy or save them before you leave.")
      }
    }
  }

  /// "NASA MAVEN news conference · 1 hr 3 min · 10,197 words · 11 speakers", under the heading.
  /// The speaker count is what the listener found, or the speakers with turns when it gave none.
  private var doneFacts: String {
    let named = MeetingAfterPresentation.speakerColorIndices(turns: coordinator.turns ?? []).count
    let speakers = coordinator.speakersFoundForDisplay ?? (named > 0 ? named : nil)
    return [
      documentTitle,
      coordinator.file.map { FileImportCoordinator.durationText($0.seconds) },
      coordinator.hasDocument ? Self.wordCountChip(coordinator.wordCount, grouped: true) : nil,
      speakers.flatMap { MeetingsPresentation.speakers(.labeled(count: $0)) },
    ].compactMap { $0 }.joined(separator: " · ")
  }

  /// #5414: the speech model that wrote THIS document, beside the polisher, so the two engines
  /// read in the order they ran. Drawn as History names it (the waveform and the model's name,
  /// VoiceOver "Speech engine: Cohere Large") in the "Polished by" chip's shape. Without it
  /// the only model on Done was the "Dictation still uses Cohere Small" line, read as the
  /// file's model (live review, 2026-12-17).
  @ViewBuilder
  private func speechModelChip(_ size: TranscribeFilePageSize) -> some View {
    if let name = Self.speechModelName(coordinator) {
      HStack(spacing: DesignSpacing.xs) {
        Image(systemName: "waveform").accessibilityHidden(true)
        Text(verbatim: name)
      }
      .modifier(TranscribeFileDoneChip(isPlain: size.isShort))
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

  /// What the chip SAYS, which is what happened rather than what was configured.
  ///
  /// **"Polished by EG-1" is a claim about completed work.** The configured provider is not
  /// evidence of any: a refused History write stops the run before a single part is cleaned,
  /// a Stop can land after one of fourteen, and explicit no-polish would still have credited
  /// an engine. None of those carry a passage-level failure note to qualify the claim,
  /// because no passage failed — none ran. Found by Codex.
  ///
  /// **The provider this document was RUN with**, from the frozen configuration, and named by
  /// `LLMProvider.displayName` so the six names have one owner. Reading the live selection
  /// credited whatever was picked after the run: pick Claude, return to Done, and
  /// unchanged EG-1 output was labelled Claude's. Found by Codex.
  ///
  /// **"Polished by", not "Cleanup engine".** The old wording was chosen so it could not
  /// overrule a passage whose polish failed; that passage carries its own note directly
  /// beneath it, which is closer to the words and says the specific thing. The founder asked
  /// for the prototype's phrasing.
  private var polishCredit: String {
    Self.polishCredit(
      provider: coordinator.runConfiguration?.polishProvider,
      egOneSize: coordinator.runConfiguration?.localPolishModel?.size,
      anyPartPolished: coordinator.hasCleanedVersion
        && coordinator.parts.contains(where: \.wasPolished))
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

  /// A readable name for the finished document.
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
  private var documentDate: String? {
    guard let date = coordinator.documentCreatedAt else { return nil }
    return TranscribeFileExport.documentDateFormatter.string(from: date)
  }

  /// The Done step's word count chip. The English has always said "1 words" for one word;
  /// that exact text is kept as its own entry, so other languages can say it naturally.
  /// `grouped` writes the number the way the reader's language does ("10,197").
  static func wordCountChip(_ count: Int, grouped: Bool = false) -> String {
    count == 1
      ? String(
        localized: "1 words",
        comment:
          "Transcribe a File, Done step: chip for a one-word transcript. Translate naturally for one word."
      )
      : String(
        localized: "\(grouped ? count.formatted() : String(count)) words",
        comment: "Transcribe a File, Done step: chip. %@ is the transcript's word count, never 1.")
  }

  private func doneChip(_ text: String, _ size: TranscribeFilePageSize) -> some View {
    Text(verbatim: text).modifier(TranscribeFileDoneChip(isPlain: size.isShort))
  }
}

/// A fact about the document as a grey chip, or as plain words where a chip's height is too much.
private struct TranscribeFileDoneChip: ViewModifier {
  let isPlain: Bool

  func body(content: Content) -> some View {
    content
      .padding(.horizontal, isPlain ? 0 : DesignSpacing.lg)
      .padding(.vertical, isPlain ? 0 : DesignSpacing.xs)
      .background(
        RoundedRectangle(cornerRadius: DesignRadius.md)
          .fill(isPlain ? Color.clear : Color.stDivider.opacity(0.35)))
  }
}

/// The outlined pill beside the heading that says whether History has these words.
private struct TranscribeFileDonePill: ViewModifier {
  let tint: Color

  func body(content: Content) -> some View {
    content
      // One element with the words only. On its own, a hidden symbol is still in the list a
      // screen reader walks (macOS 27.4), and the check mark is called "Selected".
      .accessibilityElement(children: .combine)
      .font(.stRowLabel)
      .foregroundStyle(tint)
      .padding(.horizontal, SettingsLayout.rowPaddingH)
      .padding(.vertical, DesignSpacing.md)
      .overlay(
        Capsule(style: .circular).strokeBorder(tint, lineWidth: 1).allowsHitTesting(false))
  }
}

/// The card around the words, drawn around the whole pane or, when the header scrolls, around
/// the document inside it. One modifier with a switch, so a window dragged past the threshold
/// keeps the same scroll and the reader's place in it.
struct TranscribeFileDoneCard: ViewModifier {
  var isDrawn = true

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: isDrawn ? SettingsLayout.sectionRadius : 0)
    content
      .background(
        isDrawn ? AnyShapeStyle(.sunlitCard(.stSectionBg)) : AnyShapeStyle(.clear), in: shape
      )
      .clipShape(shape)
      .overlay(
        shape.strokeBorder(isDrawn ? Color.stDivider : Color.clear, lineWidth: 1)
          .allowsHitTesting(false)
      )
  }
}
