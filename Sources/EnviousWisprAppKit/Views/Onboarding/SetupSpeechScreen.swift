import EnviousWisprCore
import SwiftUI

/// Setup's Speech pick ("Meet <model>") and Compare (#4528 D2, plan M76; #5414 four models,
/// approved Setup design `setup/final/build.py`, copy verbatim). Both panels show one model: the
/// pending pick, a compatible committed pick or the flow's recommendation. "Use <model>" commits
/// exactly that model through `chooseSpeech`. Opened from Downloads' full-disk card, Compare offers
/// only the models that fit the free space and its Back returns to Downloads.
struct SetupSpeechScreen: View {
  let model: SetupScreenModel
  let epoch: Int
  let comparing: Bool

  @State private var tour = SetupGreetingTour()
  /// #5456: how many times the person picked another row in Compare; each pick ripples the lips.
  @State private var picks = 0

  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  @Environment(\.overlayReduceMotionOverride) private var reduceMotionOverride
  private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }

  private var language: LanguageMode? { model.state.choices.languageMode }
  private var parakeetModel: String {
    model.sources.parakeetModelName?() ?? EngineChoicePresentation.parakeetModelName
  }
  private var models: [SpeechModelID] { SetupSpeech.models }
  /// Full-disk mode: Compare opened from Downloads' "Choose another speech model".
  private var forSpace: Bool { comparing && model.state.choosingForSpace }
  private var fits: ((SpeechModelID) -> Bool)? {
    guard forSpace else { return nil }
    return model.sources.speechFitsOnDisk ?? { _ in true }
  }
  private var shown: SpeechModelID {
    SetupSpeech.displayed(
      draft: model.speechDraft, committed: model.state.choices.speech,
      recommended: model.state.recommended.speech, language: language, models: models,
      allowed: fits ?? { _ in true })
  }
  private var shownName: String { SetupSpeech.name(shown, parakeetModel: parakeetModel) }

  var body: some View {
    VStack(spacing: 0) {
      lips
      if comparing {
        // Mockup: Compare rises in place (obRise 0.3 s); going back re-rises the card and row.
        comparePanel.modifier(SetupRise(delay: 0, reduceMotion: reduceMotion, duration: 0.3))
      } else {
        mainPanel
      }
      Spacer(minLength: 0)
      SetupFooter(title: "Use \(shownName)", action: accept) {
        if comparing {
          SetupLinkButton(title: "Back", quiet: true, action: compareBack)
            .keyboardShortcut(.cancelAction)
        } else {
          SetupLinkButton(title: "Back", quiet: true) { model.send(.back) }
            .keyboardShortcut(.cancelAction)
          SetupLinkButton(title: "Compare speech models") { model.send(.compareSpeech) }
        }
        if model.state.recoveringReadiness {
          SetupLinkButton(title: "Return to getting ready", quiet: true) {
            model.send(.returnToGettingReady)
          }
        }
      }
    }
    .padding(.top, DesignSpacing.xs)
    .onAppear {
      model.screenMounted(comparing ? .speechCompare : .speechPick, epoch: epoch)
    }
    // Pick and Compare share this view, so a move between them reports the new step here.
    .onChange(of: epoch) { _, now in
      model.screenMounted(comparing ? .speechCompare : .speechPick, epoch: now)
    }
    // Keyed on the motion setting too: turning Reduce Motion on stops the tour, off restarts it.
    .task(id: GreetingKey(model: shown, reduceMotion: reduceMotion)) { await cycleGreetings() }
  }

  /// Compare's Back: to Downloads in full-disk mode, else to the recommended model's card
  /// (mockup: going back shows the recommendation again).
  private func compareBack() {
    if !forSpace { model.setSpeechDraft(model.state.recommended.speech) }
    model.send(.back)
  }

  // MARK: Lips and Whisper's world greetings

  private struct GreetingKey: Equatable {
    let model: SpeechModelID
    let reduceMotion: Bool
  }

  private var shownRunsOnDetail: LocalizedStringKey {
    switch shown {
    case .parakeet: "Runs on the Neural Engine. Works offline."
    case .whisper: "Runs on the Apple GPU. Works offline."
    case .cohereLarge, .cohereSmall:
      // APP-TEXT 5.111: the approved words, shorter than the other two.
      LocalizedStringKey("Runs on your Mac")
    }
  }

  private var lips: some View {
    let greetings = SetupSpeech.worldGreetings(for: language)
    let showsGreetings: Bool
    switch shown {
    case .whisper: showsGreetings = !greetings.isEmpty
    case .parakeet, .cohereLarge, .cohereSmall: showsGreetings = false
    }
    let greeting = showsGreetings ? greetings[tour.index % greetings.count] : nil
    return ZStack(alignment: .topLeading) {
      SetupLipsView(state: .selection(changes: picks))
      if let greeting {
        Text(verbatim: greeting.text)
          .font(.firstRunLabel)
          .foregroundStyle(Color.obAccent)
          .fixedSize()
          .padding(.vertical, DesignSpacing.sm)
          .padding(.horizontal, DesignSpacing.xl)
          .background(
            UnevenRoundedRectangle(
              topLeadingRadius: DesignRadius.xl, bottomLeadingRadius: DesignRadius.xs,
              bottomTrailingRadius: DesignRadius.xl, topTrailingRadius: DesignRadius.xl,
              style: .continuous
            ).fill(Color.firstRunAccentSoft)
          )
          .offset(x: SetupMetrics.screenLips + DesignSpacing.xxs, y: SetupMetrics.bubbleTop)
          .transition(reduceMotion ? .identity : .opacity)
          .accessibilityHidden(true)
      }
    }
    // Mockup: the bubble fades in once (obFade 0.3 s), then its text swaps every 1.4 s.
    .animation(
      reduceMotion ? nil : .timingCurve(0.25, 0.1, 0.25, 1, duration: 0.3), value: greeting == nil
    )
    .frame(width: SetupMetrics.screenLips, height: SetupMetrics.screenLips)
    .padding(.bottom, DesignSpacing.xl)
  }

  /// Whisper's greeting tour, one every 1.4 s (mockup); cancelled when the model changes or
  /// the screen leaves. Static (first greeting only) under Reduce Motion.
  private func cycleGreetings() async {
    await tour.run(model: shown, reduceMotion: reduceMotion)
  }

  // MARK: Main panel (one model)

  private var mainPanel: some View {
    let row = SetupSpeech.row(shown, parakeetModel: parakeetModel)
    return VStack(spacing: 0) {
      Text("Meet \(shownName)")
        .font(.firstRunDisplay)
        .fixedSize(horizontal: false, vertical: true)  // a long German title wraps, never truncates
        .multilineTextAlignment(.center)
        .accessibilityAddTraits(.isHeader)
      Text(verbatim: pitch)
        .font(.firstRunBody)
        .foregroundStyle(Color.obTextSecondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, DesignSpacing.md)
        .padding(.bottom, DesignSpacing.xxxl - DesignSpacing.xs)
      VStack(spacing: DesignSpacing.md) {
        SetupCard {
          VStack(spacing: DesignSpacing.md) {
            Text("Your words, transcribed in about")
              .font(.firstRunEyebrow).textCase(.uppercase).tracking(0.8)
              .foregroundStyle(Color.firstRunTextTertiary)
            Text(
              verbatim: EngineChoicePresentation.seconds(
                SetupSpeech.waitColumn(language).seconds(row)))
              .font(.firstRunHero)
              .foregroundStyle(Color.obAccent)
            Text("after you stop talking").font(.firstRunLabel)
            // #5414 decision 5: this line states the measurement, replacing the old source line.
            Text(
              "For 30 seconds of speech on an M6 Mac. Older Macs take longer.",
              comment: "Setup speech card: under the wait time. M6 is Apple's chip name.")
              .font(.firstRunCaption).foregroundStyle(Color.obTextSecondary)
              .multilineTextAlignment(.center)
              .fixedSize(horizontal: false, vertical: true)
            fact(
              value: String(
                localized: "About 2x", comment: "Setup speech card: about twice as fast."),
              caption: String(
                localized: "faster than typing first drafts",
                comment: "Setup speech card: caption under About 2x.")
            )
            .padding(.top, DesignSpacing.xs)
          }
        }
        .modifier(SetupRise(delay: 0.1, reduceMotion: reduceMotion))
        SetupRow(
          symbol: "arrow.down.to.line",
          title: "\(SetupSpeech.sizeText(shown, parakeetModel: parakeetModel)) download",
          detail: shownRunsOnDetail
        )
        .modifier(SetupRise(delay: 0.2, reduceMotion: reduceMotion))
      }
    }
  }

  /// The model's pitch under its name (approved words; "Supports", never "Fluent in").
  private var pitch: String {
    let name = SetupSpeech.languageName(language)
    let cohereCount = DictationLanguageModels.automaticCoverage(for: shown) ?? 0
    switch (shown, name) {
    case (.parakeet, let name?):
      return String(
        localized: "The fastest way to dictate in \(name).",
        comment: "Setup speech card: Parakeet's pitch. %@ is a language name.")
    case (.parakeet, nil):
      return String(
        localized: "The fastest way to dictate.",
        comment: "Setup speech card: Parakeet's pitch with no language set.")
    case (.cohereLarge, let name?):
      return String(
        localized: "The most accurate way to dictate in \(name).",
        comment: "Setup speech card: Cohere Large's pitch. %@ is a language name.")
    case (.cohereLarge, nil):
      return String(
        localized: "The most accurate way to dictate, in \(cohereCount) languages.",
        comment:
          "Setup speech card: Cohere Large's pitch with no language set. %lld is its language count, such as 14."
      )
    case (.cohereSmall, let name?):
      return String(
        localized: "Small and quick, in \(name) and 13 more languages.",
        comment: "Setup speech card: Cohere Small's pitch. %@ is a language name.")
    case (.cohereSmall, nil):
      return String(
        localized: "Small and quick, in \(cohereCount) languages.",
        comment:
          "Setup speech card: Cohere Small's pitch with no language set. %lld is its language count, such as 14."
      )
    case (.whisper, let name?):
      return String(
        localized: "Supports \(name) and 98+ more languages.",
        comment: "Setup speech card: Whisper's pitch. %@ is a language name.")
    case (.whisper, nil):
      return String(
        localized: "Supports 99+ languages.",
        comment: "Setup speech card: Whisper's pitch with no language set.")
    }
  }

  private func fact(value: String, caption: String) -> some View {
    VStack(spacing: DesignSpacing.xxs) {
      Text(verbatim: value).font(.firstRunTitle)
      Text(verbatim: caption)
        .font(.firstRunCaption)
        .foregroundStyle(Color.obTextSecondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, DesignSpacing.xl)
    .padding(.horizontal, DesignSpacing.md)
    .background(
      RoundedRectangle(cornerRadius: DesignRadius.xl, style: .continuous).fill(.sunlitCard(.obCardBg))
    )
    .accessibilityElement(children: .combine)
  }

  // MARK: Compare panel (four rows)

  private var compareRows: [SetupSpeech.CompareRow] {
    SetupSpeech.compareRows(
      models: models, recommended: model.state.recommended.speech, language: language,
      parakeetModel: parakeetModel, suggestsSmall: model.sources.adviceSuggestsSmall(),
      fits: fits)
  }

  private var comparePanel: some View {
    let rows = compareRows
    return VStack(spacing: 0) {
      Text("Choose your speech model")
        .font(.firstRunDisplay)
        .fixedSize(horizontal: false, vertical: true)  // a long German title wraps, never truncates
        .multilineTextAlignment(.center)
        .accessibilityAddTraits(.isHeader)
      let coverage = SetupSpeech.coverageSentence(language: language, rows: rows)
      Text("All of them run on your Mac.", comment: "Setup speech compare: line under the title.")
        .font(.firstRunBody)
        .foregroundStyle(Color.obTextSecondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, DesignSpacing.md)
        .padding(.bottom, coverage == nil ? DesignSpacing.xxl : DesignSpacing.xs)
      // #5508: Cohere's language limit, its own line so Recommended and warnings keep their rows.
      if let coverage {
        Text(verbatim: coverage)
          .font(.firstRunBody)
          .foregroundStyle(Color.obTextSecondary)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.bottom, DesignSpacing.xxl)
      }
      // The model table's headings, in its order (`SetupSpeech.compareColumns`).
      HStack(alignment: .bottom, spacing: DesignSpacing.lg) {
        Spacer(minLength: 0)
        ForEach(SetupSpeech.compareColumns, id: \.self) { column in
          Text(SpeechModelTable.heading(column, time: SetupSpeech.waitColumn(language)))
            .frame(width: Layout.numberColumn)
        }
      }
      .font(.firstRunCaption)
      .foregroundStyle(Color.obTextSecondary)
      .multilineTextAlignment(.center)
      .lineLimit(2)  // "Tiempo de espera"
      .minimumScaleFactor(0.9)  // "Languages"
      .fixedSize(horizontal: false, vertical: true)
      .padding(.trailing, Layout.trailingPadding)
      .padding(.bottom, DesignSpacing.md)
      .accessibilityHidden(true)
      VStack(spacing: DesignSpacing.md) {
        ForEach(rows) { row in modelRow(row) }
      }
      .accessibilityElement(children: .contain)
      .accessibilityLabel(Text("Speech model"))
      Text(SpeechModelTable.waitNote)
      .font(.firstRunCaption)
      .foregroundStyle(Color.obTextSecondary)
      .multilineTextAlignment(.center)
      .fixedSize(horizontal: false, vertical: true)
      .padding(.top, DesignSpacing.md)
    }
  }

  enum Layout {
    /// Approved Setup design: 70-point rows. The value columns hold every value at full size and
    /// every heading word at 90% or more; wider, "Kann diesen Mac verlangsamen" would be cut
    /// (`SetupSpeechScreenLayoutTests`).
    static let rowHeight: CGFloat = 70
    static let numberColumn: CGFloat = 64
    static let leadingPadding: CGFloat = DesignSpacing.xl
    static let trailingPadding: CGFloat = DesignSpacing.xl + DesignSpacing.xxs
  }

  private func modelRow(_ item: SetupSpeech.CompareRow) -> some View {
    let row = SetupSpeech.row(item.model, parakeetModel: parakeetModel)
    let selected = item.model == shown
    let name = SetupSpeech.name(item.model, parakeetModel: parakeetModel)
    return Button {
      if item.model != shown { picks += 1 }
      model.setSpeechDraft(item.model)
    } label: {
      HStack(spacing: DesignSpacing.lg) {
        SetupRadio(selected: selected)
        Image(systemName: row.icon)
          .font(.firstRunLabel)
          .foregroundStyle(Color.obAccent)
          .frame(width: SetupMetrics.tileSize, height: SetupMetrics.tileSize)
          .background(
            RoundedRectangle(cornerRadius: DesignRadius.md, style: .continuous)
              .fill(Color.firstRunAccentSoft)
          )
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 0) {
          Text(verbatim: name).font(.firstRunLabel).foregroundStyle(Color.obTextPrimary)
          tagLine(item, row: row)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)  // "Kann diesen Mac verlangsamen"
        .frame(maxWidth: .infinity, alignment: .leading)
        if !item.cells.isEmpty {
          ForEach(SetupSpeech.compareColumns, id: \.self) { column in
            numberText(item.cells[column])
          }
        }
      }
      .padding(.leading, Layout.leadingPadding)
      .padding(.trailing, Layout.trailingPadding)
      .frame(minHeight: Layout.rowHeight)
    }
    .buttonStyle(SetupChoiceStyle(selected: selected, cornerRadius: DesignRadius.xl))
    .disabled(!item.enabled)
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityLabel(Text(verbatim: name))
    .accessibilityValue(Text(verbatim: rowValue(item, row: row)))
  }

  @ViewBuilder
  private func tagLine(_ item: SetupSpeech.CompareRow, row: SpeechModelTable.Row) -> some View {
    if item.recommended {
      Text(verbatim: Self.recommendedText)
        .font(.firstRunCaption).foregroundStyle(Color.firstRunSuccessText)
    } else if let note = item.note {
      Text(verbatim: Self.noteText(note))
        .font(.firstRunCaption).foregroundStyle(Color.stWarning)
    } else {
      Text(row.strength).font(.firstRunCaption).foregroundStyle(Color.obTextSecondary)
    }
  }

  private func numberText(_ cell: SpeechModelTable.Cell?) -> some View {
    Text(verbatim: cell?.text ?? "")
      .font(.firstRunSay)
      .monospacedDigit()
      .foregroundStyle(cell?.isBest == true ? Color.firstRunSuccessText : Color.obTextPrimary)
      .lineLimit(1)
      .minimumScaleFactor(0.7)
      .frame(width: Layout.numberColumn)
  }

  static var recommendedText: String {
    String(localized: "Recommended", comment: "Setup speech compare: the suggested model's tag.")
  }

  static func noteText(_ note: SetupSpeech.RowNote) -> String {
    switch note {
    case .doesNotKnow(let languageName): SpeechModelChoice.doesNotKnow(languageName)
    case .notEnoughSpace:
      String(
        localized: "Not enough space",
        comment:
          "Setup speech compare: warning under a model too big for the free space; also the Setup Downloads title when the disk is full."
      )
    case .slowOnThisMac:
      String(
        localized: "Slower on this Mac",
        comment:
          "Speech model list: note under Cohere Large on a Mac where Cohere Small is suggested (8 GB of memory, or an M1 chip).")
    }
  }

  /// What VoiceOver reads after the name: the strength, the values with their headings, the
  /// download size, then whether it is recommended and its warning (mockup `aria`).
  private func rowValue(_ item: SetupSpeech.CompareRow, row: SpeechModelTable.Row) -> String {
    var parts = [String(localized: row.strength)]
    parts += SpeechModelTable.spoken(
      item.cells, columns: SetupSpeech.compareColumns, time: SetupSpeech.waitColumn(language))
    parts.append(
      String(
        localized: "\(SpeechModelTable.sizeText(bytes: row.downloadBytes)) download",
        comment: "Setup speech card: download size row. %@ is a size."))
    if item.recommended { parts.append(Self.recommendedText) }
    if let note = item.note { parts.append(Self.noteText(note)) }
    return parts.joined(separator: ", ")
  }

  /// "Use <model>": commits exactly the model the screen names, once.
  private func accept() {
    guard model.state.step == (comparing ? .speechCompare : .speechPick) else { return }
    model.send(.chooseSpeech(shown))
  }
}
