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
  @State private var burst = 0

  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  @Environment(\.overlayReduceMotionOverride) private var reduceMotionOverride
  private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }

  private var language: LanguageMode? { model.state.choices.languageMode }
  private var parakeetModel: String {
    model.sources.parakeetModelName?() ?? EngineChoicePresentation.parakeetModelName
  }
  private var models: [SpeechModelID] { SetupSpeech.models(cohereOffered: CohereModels.isOffered) }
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
  /// The language the numbers are for: the chosen one, or on Automatic the Mac's.
  private var numbersLanguage: String {
    SetupSpeech.numbersLanguage(language, macLanguage: SpeechModelTable.macLanguage)
  }
  private var numbersLanguageName: String {
    LanguageCatalog.entry(for: numbersLanguage).nameInSentence
  }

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
      // Mockup: a happy bounce when the screen arrives; Compare is the same screen there, so
      // opening it does not bounce again.
      if !comparing, !reduceMotion { burst += 1 }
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

  /// Mockup: the quick models (Parakeet, Cohere Small) bounce fast; the others speak.
  private var shownLipsAnimation: LipsAnimationState {
    switch shown {
    case .parakeet, .cohereSmall: .modelFast
    case .whisper, .cohereLarge: .modelVoice
    }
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
      RainbowLipsView(
        animationState: shownLipsAnimation,
        size: SetupMetrics.screenLips, burst: burst
      )
      .accessibilityHidden(true)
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
            Text(verbatim: EngineChoicePresentation.seconds(row.wait.value))
              .font(.firstRunHero)
              .foregroundStyle(Color.obAccent)
            Text("after you stop talking").font(.firstRunLabel)
            // #5414 decision 5: this line states the measurement, replacing the old source line.
            Text(
              "For 30 seconds of speech on an M1. Newer Macs are faster.",
              comment: "Setup speech card: under the wait time. M1 is Apple's chip name.")
              .font(.firstRunCaption).foregroundStyle(Color.obTextSecondary)
              .multilineTextAlignment(.center)
              .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: DesignSpacing.md) {
              accuracyFact(row)
              fact(
                value: String(
                  localized: "About 2x", comment: "Setup speech card: about twice as fast."),
                caption: String(
                  localized: "faster than typing first drafts",
                  comment: "Setup speech card: caption under About 2x."))
            }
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
        localized: "The most accurate way to dictate.",
        comment: "Setup speech card: Cohere Large's pitch with no language set.")
    case (.cohereSmall, let name?):
      return String(
        localized: "Small and quick, in \(name) and 13 more languages.",
        comment: "Setup speech card: Cohere Small's pitch. %@ is a language name.")
    case (.cohereSmall, nil):
      return String(
        localized: "Small and quick, in 14 languages.",
        comment: "Setup speech card: Cohere Small's pitch with no language set.")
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

  /// "97%" over "accuracy in our Japanese test", or "Not tested" over "accuracy for Hindi".
  private func accuracyFact(_ row: SpeechModelTable.Row) -> some View {
    let numbers = SpeechModelTable.numbers(language: numbersLanguage, rows: [row])[row.model]
    let lang = numbersLanguageName
    if case .percent? = numbers?.accuracy, let text = numbers?.accuracyText {
      return fact(
        value: text,
        caption: String(
          localized: "accuracy in our \(lang) test",
          comment: "Setup speech card: caption under the accuracy figure. %@ is a language name."))
    }
    return fact(
      value: String(localized: SpeechModelTable.notTested),
      caption: String(
        localized: "accuracy for \(lang)",
        comment: "Setup speech card: caption under Not tested. %@ is a language name."))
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
      RoundedRectangle(cornerRadius: DesignRadius.xl, style: .continuous).fill(Color.obCardBg)
    )
    .accessibilityElement(children: .combine)
  }

  // MARK: Compare panel (four rows)

  private var compareRows: [SetupSpeech.CompareRow] {
    SetupSpeech.compareRows(
      models: models, recommended: model.state.recommended.speech, language: language,
      numbersLanguage: numbersLanguage, parakeetModel: parakeetModel,
      memoryGiB: model.sources.adviceMemoryGiB(), fits: fits)
  }

  private var comparePanel: some View {
    let rows = compareRows
    let tableRows = rows.map { SetupSpeech.row($0.model, parakeetModel: parakeetModel) }
    return VStack(spacing: 0) {
      Text("Choose your speech model")
        .font(.firstRunDisplay)
        .fixedSize(horizontal: false, vertical: true)  // a long German title wraps, never truncates
        .multilineTextAlignment(.center)
        .accessibilityAddTraits(.isHeader)
      Text("All of them run on your Mac.", comment: "Setup speech compare: line under the title.")
        .font(.firstRunBody)
        .foregroundStyle(Color.obTextSecondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, DesignSpacing.md)
        .padding(.bottom, DesignSpacing.xl)
      HStack(alignment: .bottom, spacing: DesignSpacing.md) {
        Spacer(minLength: 0)
        Text(SpeechModelTable.accuracyHeading).frame(
          width: Layout.numberColumn, alignment: .trailing)
        Text(SpeechModelTable.waitHeading).frame(width: Layout.numberColumn, alignment: .trailing)
      }
      .font(.firstRunCaption)
      .foregroundStyle(Color.obTextSecondary)
      .multilineTextAlignment(.trailing)
      .lineLimit(2)  // "Tiempo de espera"
      .minimumScaleFactor(0.8)
      .fixedSize(horizontal: false, vertical: true)
      .padding(.trailing, DesignSpacing.xxl)
      .padding(.bottom, DesignSpacing.xs)
      .accessibilityHidden(true)
      VStack(spacing: DesignSpacing.md) {
        ForEach(rows) { row in modelRow(row) }
      }
      .accessibilityElement(children: .contain)
      .accessibilityLabel(Text("Speech model"))
      Text(
        verbatim: SpeechModelTable.accuracyNote(language: numbersLanguage, rows: tableRows) + "\n"
          + String(localized: SpeechModelTable.waitNote)
      )
      .font(.firstRunCaption)
      .foregroundStyle(Color.obTextPrimary)
      .multilineTextAlignment(.center)
      .fixedSize(horizontal: false, vertical: true)
      .padding(.top, DesignSpacing.xs)
    }
  }

  private enum Layout {
    /// Approved Setup design: 70-point rows, 60-point number columns.
    static let rowHeight: CGFloat = 70
    static let numberColumn: CGFloat = 60
  }

  private func modelRow(_ item: SetupSpeech.CompareRow) -> some View {
    let row = SetupSpeech.row(item.model, parakeetModel: parakeetModel)
    let selected = item.model == shown
    let name = SetupSpeech.name(item.model, parakeetModel: parakeetModel)
    return Button {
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
          Text(verbatim: row.languageCountAndSize)
            .font(.firstRunCaption).foregroundStyle(Color.obTextSecondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)  // "Kann diesen Mac verlangsamen"
        .frame(maxWidth: .infinity, alignment: .leading)
        if let numbers = item.numbers {
          numberText(
            numbers.accuracyText, best: numbers.isBestAccuracy,
            small: numbers.accuracy == .notTested)
          numberText(numbers.waitText, best: numbers.isBestWait, small: false)
        }
      }
      .padding(.leading, DesignSpacing.xl)
      .padding(.trailing, DesignSpacing.xl + DesignSpacing.xxs)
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

  private func numberText(_ text: String?, best: Bool, small: Bool) -> some View {
    Text(verbatim: text ?? "")
      .font(small ? .firstRunCaption : .firstRunSay)
      .monospacedDigit()
      .foregroundStyle(best ? Color.firstRunSuccessText : Color.obTextPrimary)
      .lineLimit(1)
      .minimumScaleFactor(0.7)
      .frame(width: Layout.numberColumn, alignment: .trailing)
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
    case .maySlowDown:
      String(
        localized: "May slow down this Mac",
        comment: "Speech model list: warning under Cohere Large on a Mac with 8 GB of memory.")
    }
  }

  /// What VoiceOver reads after the name: strength, languages, size, the numbers, then whether it
  /// is recommended and its warning (mockup `aria`).
  private func rowValue(_ item: SetupSpeech.CompareRow, row: SpeechModelTable.Row) -> String {
    var parts = [
      String(localized: row.strength), String(localized: row.languageCount),
      String(
        localized: "\(SpeechModelTable.sizeText(bytes: row.downloadBytes)) download",
        comment: "Setup speech card: download size row. %@ is a size."),
    ]
    if let numbers = item.numbers {
      if case .percent = numbers.accuracy, let accuracy = numbers.accuracyText {
        parts.append(
          String(
            localized: "\(accuracy) accuracy in our test",
            comment:
              "Setup speech compare, VoiceOver: a model's accuracy. %@ is a percentage text, such as 97%."
          ))
      } else {
        parts.append(
          String(
            localized: "accuracy not tested",
            comment:
              "Setup speech compare, VoiceOver: no accuracy figure for this language. Lowercase; read inside a list."
          ))
      }
      if let wait = numbers.waitText {
        parts.append(
          String(
            localized: "wait time \(wait) after 30 seconds of speech",
            comment:
              "Setup speech compare, VoiceOver: a model's wait time. %@ is a time, such as 0.6 s. Lowercase; read inside a list."
          ))
      }
    }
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
