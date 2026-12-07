import EnviousWisprCore
import SwiftUI

/// The three ways the Dictionary Help tour shows (#5268 §3.2): words it learns by itself, a word
/// added by hand, and Quick Add from any app.
enum HelpTourWay: Int, CaseIterable, Sendable {
  case learns = 1
  case addWord = 2
  case quickAdd = 3
}

/// What a tour scene draws at one moment: its phase and, while a word is being typed, how many of
/// its letters are on screen. A scene is a view of this value only (§3.2), so a picture never
/// needs a clock.
struct HelpTourFrame: Equatable, Sendable {
  var phase: Int
  var typed: Int
}

/// One step of a scene's timetable: the frame it shows from `at`, measured from the start of the
/// pass. Every change animates (phase changes and typed letters alike), except the opening picture.
struct HelpTourBeat: Equatable, Sendable {
  let at: Duration
  let frame: HelpTourFrame
  var animates: Bool { at > .zero }
}

/// The tour's one timing authority (#5268 §3.4 E2, E3): every scene plays once in under 5 s, then
/// rests on its last picture. The player, the step strip's progress line and the bold caption all
/// read these tables; nothing else holds a time.
enum HelpTourScript {
  /// The whole pass, last animation frame included, ends by this (WCAG 2.2.2).
  static let budget: Duration = .seconds(5)
  /// Length of a phase change's animation: `DesignMotion.standard`'s 0.3 s.
  static let animationLength: Duration = .milliseconds(300)
  /// The gap between typed letters.
  static let letterGap: Duration = .milliseconds(90)

  /// The timetable for one way, in time order.
  static func beats(for way: HelpTourWay) -> [HelpTourBeat] {
    switch way {
    case .learns: learnsBeats
    case .addWord: addWordBeats
    case .quickAdd: quickAddBeats
    }
  }

  /// The picture a scene rests on: its last beat.
  static func finalFrame(for way: HelpTourWay) -> HelpTourFrame {
    beats(for: way).last?.frame ?? HelpTourFrame(phase: 0, typed: 0)
  }

  /// When the last beat's animation finishes.
  static func lastFrameEnd(for way: HelpTourWay) -> Duration {
    (beats(for: way).last?.at ?? .zero) + animationLength
  }

  /// The index of the latest beat due at `elapsed`; nil before the first one.
  static func dueIndex(for way: HelpTourWay, at elapsed: Duration) -> Int? {
    beats(for: way).lastIndex { $0.at <= elapsed }
  }

  // MARK: - Timetables (§3.4 E3)

  /// S1 It learns by itself: heard, pasted with "twist", "twist" selected, "Tuist" typed, the
  /// learned pill.
  private static let learnsBeats: [HelpTourBeat] =
    [
      beat(0, phase: 0),
      beat(500, phase: 1),
      beat(2_400, phase: 2),
      beat(3_300, phase: 3),
    ]
    + typing(at: 4_000, phase: 4, letters: 5)
    + [beat(4_600, phase: 5, typed: 5)]

  /// S2 Add a word yourself: the list, the sheet, "Tuist" typed, Brand chosen, "twist" typed as a
  /// mishearing, Save and the new row.
  private static let addWordBeats: [HelpTourBeat] =
    [
      beat(0, phase: 0),
      beat(700, phase: 1),
    ]
    + typing(at: 1_000, phase: 2, letters: 5)
    + [beat(2_200, phase: 3, typed: 5)]
    + typing(at: 2_800, phase: 4, letters: 5)
    + [beat(4_400, phase: 5, typed: 5)]

  /// S3 Add from any app: the selection, the shortcut, the panel, the spelling row chosen, the
  /// confirmation.
  private static let quickAddBeats: [HelpTourBeat] = [
    beat(0, phase: 0),
    beat(700, phase: 1),
    beat(1_700, phase: 2),
    beat(3_000, phase: 3),
    beat(4_300, phase: 4),
  ]

  /// A phase change at `milliseconds`.
  private static func beat(_ milliseconds: Int, phase: Int, typed: Int = 0) -> HelpTourBeat {
    HelpTourBeat(at: .milliseconds(milliseconds), frame: HelpTourFrame(phase: phase, typed: typed))
  }

  /// A phase that starts typing a word: the phase change, then one letter every `letterGap`.
  private static func typing(at milliseconds: Int, phase: Int, letters: Int) -> [HelpTourBeat] {
    [beat(milliseconds, phase: phase)]
      + (1...letters).map { count in
        HelpTourBeat(
          at: .milliseconds(milliseconds) + letterGap * count,
          frame: HelpTourFrame(phase: phase, typed: count))
      }
  }
}

/// Plays one way once (#5268 §3.4 E2). Every beat is due at an absolute time from one start, so
/// sleeps never add up; a late wake shows only the latest due frame (with its typed count); a
/// change animates for at most the time left before 5 s; at or after 5 s the last picture
/// appears without animation and the pass ends. Nothing is scheduled after the last beat.
///
/// Before every write the player checks that its task is not cancelled and that its pass is still
/// the current one, with no suspension between the check and the write, so an old pass never
/// paints over a new one. The tour owns the frame; the player only hands it frames.
@MainActor
struct HelpTourPlayer {
  let way: HelpTourWay
  /// Time since this pass started.
  let elapsed: @MainActor () -> Duration
  /// Suspends until `elapsed()` reaches the given time; throws when cancelled.
  let sleepUntil: @MainActor (Duration) async throws -> Void
  /// Whether this pass is still the one the tour wants (its playback key unchanged).
  let isCurrent: @MainActor () -> Bool
  /// Shows a frame; `animation` is the animation length, nil to show it at once.
  let publish: @MainActor (HelpTourFrame, _ animation: Duration?) -> Void

  /// A player on the real monotonic clock, starting now.
  static func live(
    way: HelpTourWay, isCurrent: @escaping @MainActor () -> Bool,
    publish: @escaping @MainActor (HelpTourFrame, Duration?) -> Void
  ) -> HelpTourPlayer {
    let clock = ContinuousClock()
    let start = clock.now
    return HelpTourPlayer(
      way: way, elapsed: { start.duration(to: clock.now) },
      sleepUntil: { try await clock.sleep(until: start.advanced(by: $0)) },
      isCurrent: isCurrent, publish: publish)
  }

  func run() async {
    let beats = HelpTourScript.beats(for: way)
    guard let last = beats.indices.last else { return }
    var shown: Int?
    while true {
      guard !Task.isCancelled, isCurrent() else { return }
      let now = elapsed()
      if now >= HelpTourScript.budget {
        if shown != last { publish(beats[last].frame, nil) }
        return
      }
      if let due = HelpTourScript.dueIndex(for: way, at: now), due != shown {
        let beat = beats[due]
        let left = HelpTourScript.budget - now
        publish(beat.frame, beat.animates ? min(HelpTourScript.animationLength, left) : nil)
        shown = due
      }
      let next = (shown ?? -1) + 1
      guard next <= last else { return }
      do {
        try await sleepUntil(beats[next].at)
      } catch {
        return
      }
    }
  }
}

// MARK: - The pictures (#5268 §3.2)

/// The size every tour picture is drawn at before the stage scales it to the card (§3.1): 16:10
/// at the setup film's stage height. The Film kit's menu bar, windows and keycaps and the app's
/// own pills are fixed-size parts made for a stage `FilmMetrics.stageHeight` tall, so a taller
/// canvas would shrink them against the approved mock.
enum HelpTourCanvas {
  static let size = CGSize(width: FilmMetrics.stageHeight * 1.6, height: FilmMetrics.stageHeight)
}

/// Example words in the pictures. Like the film's "Tuist" and "twist" (`FilmLearnScene`), they
/// are examples, not sentences, and stay as they are in every language.
enum HelpTourWords {
  /// What Quick Add's example selection reads.
  static let quickAddHeard = "sir sha"
  /// The saved word that example spelling is added to.
  static let quickAddWord = "Saoirse"
  /// Stands in for the example word inside a translated sentence until it is styled: a
  /// character no translation contains, so the word is found exactly once in every language.
  static let marker = "\u{2063}"

  /// `line` with `marker` replaced by `word`, styled by `style`.
  static func sentence(
    _ line: String, word: String, style: (inout AttributedString) -> Void
  ) -> AttributedString {
    var text = AttributedString(line)
    guard let range = text.range(of: marker) else { return text }
    var styled = AttributedString(word)
    style(&styled)
    text.replaceSubrange(range, with: styled)
    return text
  }
}

/// Pictures drawn once and reused at every beat.
@MainActor
enum HelpTourPictures {
  /// The menu bar's recording lips, from the renderer the real menu bar uses (#5268 §3.2).
  static let recordingLips = Image(nsImage: MenuBarIconAnimator.renderRecordingLips())
}

/// One way's picture at one frame. A view of `(way, frame)` and the shortcut label only: no
/// clock, no state, nothing to press and no lookups.
struct HelpTourScene: View {
  let way: HelpTourWay
  let frame: HelpTourFrame
  /// The Quick Add shortcut as the menu bar shows it, or nil when it would not fire.
  let shortcutLabel: String?

  var body: some View {
    switch way {
    case .learns: HelpTourLearnsScene(frame: frame)
    case .addWord: HelpTourAddWordScene(frame: frame)
    case .quickAdd: HelpTourQuickAddScene(frame: frame, shortcutLabel: shortcutLabel)
    }
  }
}

/// A plain, unpressable picture of a segmented choice, for the drawn sheet and panel.
struct HelpTourPictureSegments: View {
  let labels: [Text]
  let selected: Int
  let font: Font

  var body: some View {
    HStack(spacing: 0) {
      ForEach(labels.indices, id: \.self) { index in
        labels[index]
          .font(font)
          .foregroundStyle(Color.stTextPrimary)
          .lineLimit(1)
          .frame(maxWidth: .infinity)
          .padding(.vertical, DesignSpacing.xs)
          .background(
            RoundedRectangle(cornerRadius: DesignRadius.sm, style: .continuous)
              .fill(index == selected ? Color.stSectionBg : Color.clear))
      }
    }
    .padding(DesignSpacing.xxs)
    .background(
      RoundedRectangle(cornerRadius: DesignRadius.md, style: .continuous).fill(Color.stInputBg))
  }
}

// MARK: S1 It learns by itself

/// Notes: dictating (the recording pill and the menu bar's recording lips), the text pasted with
/// "twist", "twist" selected, "Tuist" typed, then the learned-word pill.
struct HelpTourLearnsScene: View {
  let frame: HelpTourFrame
  /// How far the learned pill's countdown line is drawn; fixed, as in #5007's Help picture.
  static let railProgress = 0.4

  var body: some View {
    let notes = String(localized: "Notes", comment: "App name in the closing film (Apple Notes).")
    FilmMacScreen(
      first: notes, menuBarIcon: frame.phase == 1 ? HelpTourPictures.recordingLips : nil
    ) {
      ZStack(alignment: .top) {
        FilmWindow(title: notes) { note }
          .frame(width: 380, height: 150)
          .offset(y: 36)
        if frame.phase == 1 {
          VStack(spacing: DesignSpacing.lg) {
            FilmRecordingPill(seconds: 3)
            speech
          }
          .offset(y: 200)
          .transition(.opacity.combined(with: .offset(y: 8)))
        }
        if frame.phase == 5 {
          FilmLearnedPill(word: FilmLearnScene.word, progress: Self.railProgress, reduceMotion: true)
            .offset(y: 200)
            .transition(.opacity.combined(with: .offset(y: 8)))
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
  }

  private var note: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.sm) {
      Text(
        "Monday 9:41",
        comment: "Dictionary Help tour: the date line at the top of a sample note in Apple Notes.")
        .font(.obCaptionSmall)
        .foregroundStyle(Color.obTextSecondary)
        .frame(maxWidth: .infinity)
      Text(
        "Standup",
        comment: "Dictionary Help tour: the title of a sample note about a short daily team meeting.")
        .font(.firstRunLabel)
        .foregroundStyle(Color.obTextPrimary)
      ZStack(alignment: .leading) {
        Text(sentence)
          .opacity(frame.phase >= 2 ? 1 : 0)
        // The cursor waiting where the words will land.
        Capsule().fill(Color.obAccent).frame(width: 2, height: 16)
          .opacity(frame.phase <= 1 ? 1 : 0)
      }
      .font(.obBody)
      .foregroundStyle(Color.obTextPrimary)
      .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, DesignSpacing.xxl + DesignSpacing.xs)
    .padding(.vertical, DesignSpacing.xl)
  }

  /// The dictated sentence: "twist" as pasted, selected in phase 3, then "Tuist" typed letter by
  /// letter in the accent colour. Same catalog entry as #5007's Help picture.
  private var sentence: AttributedString {
    let word =
      switch frame.phase {
      case ...3: FilmLearnScene.heard
      case 4: String(FilmLearnScene.word.prefix(frame.typed))
      default: FilmLearnScene.word
      }
    let line = String(
      localized: "We set up the new project with \(HelpTourWords.marker) this morning.",
      comment:
        "Dictionary Help, self-learning illustration: a dictated sentence in a note. %@ is the word being corrected, shown as the misheard twist and then the right word Tuist; keep it as is."
    )
    let phase = frame.phase
    return HelpTourWords.sentence(line, word: word) { styled in
      if phase == 3 { styled.backgroundColor = Color(nsColor: .selectedTextBackgroundColor) }
      if phase >= 4 {
        styled.foregroundColor = Color.obAccent
        styled.font = .obBody.weight(.semibold)
      }
    }
  }

  /// What the person says while the pill records.
  private var speech: some View {
    HStack(spacing: DesignSpacing.sm) {
      Image(systemName: "mic.fill")
      Text(
        "\u{201C}\u{2026}with Tuist this morning.\u{201D}",
        comment:
          "Dictionary Help tour: what the person says while dictating, the end of 'We set up the new project with Tuist this morning.' Use this language's quotation marks. Tuist is a tool name; keep it."
      )
    }
    .font(.obCaption.weight(.semibold))
    .foregroundStyle(Color.obTextPrimary)
    .padding(.horizontal, DesignSpacing.xl)
    .padding(.vertical, DesignSpacing.sm)
    .background(Capsule().fill(Color.obCardBg))
    .overlay(Capsule().strokeBorder(Color.firstRunRule, lineWidth: 0.5))
  }
}

// MARK: S2 Add a word yourself

/// EnviousWispr's Your Words list, Add word pressed, the Add Custom Word sheet filled in
/// ("Tuist", Brand, the mishearing "twist"), then the new row.
struct HelpTourAddWordScene: View {
  let frame: HelpTourFrame
  /// The drawn sheet is laid out at the real sheet's width and type, then scaled into the window.
  static let sheetScale: CGFloat = 0.46

  private var sheetShown: Bool { (2...4).contains(frame.phase) }

  var body: some View {
    FilmMacScreen(first: "EnviousWispr") {
      ZStack(alignment: .top) {
        FilmWindow(title: "EnviousWispr") {
          HelpTourWordListPicture(phase: frame.phase)
            .overlay { Color.black.opacity(sheetShown ? 0.4 : 0) }
        }
        .frame(width: 470, height: 262)
        .offset(y: 30)
        if sheetShown {
          HelpAddWordSheetPicture(frame: frame)
            .frame(width: HelpAddWordSheetPicture.width)
            .fixedSize(horizontal: false, vertical: true)
            .scaleEffect(Self.sheetScale, anchor: .top)
            .frame(
              width: HelpAddWordSheetPicture.width * Self.sheetScale, height: 240, alignment: .top)
            // Below the window's title bar, above the Dock.
            .offset(y: 58)
            .transition(.opacity.combined(with: .offset(y: -8)))
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
  }
}

/// A small Dictionary page: the sidebar, the tab strip, the word count with Add word, and the
/// word table, with the new "Tuist" row from phase 5.
struct HelpTourWordListPicture: View {
  let phase: Int

  /// Sample saved words (word, category, what it fixes). Examples, kept as they are. Three, so
  /// the table still fits the window once the new row joins it.
  static let sampleRows: [(word: String, category: WordCategory, fixes: String)] = [
    ("Anouk", .person, "a nook"),
    ("API", .acronym, "a p i"),
    ("Arvind", .person, "arv ind, Irvine"),
  ]
  static let tabs: [DictionaryTab] = [.yourWords, .vocabularyPacks, .selfLearning, .help]

  var body: some View {
    HStack(spacing: 0) {
      sidebar
      VStack(alignment: .leading, spacing: DesignSpacing.md) {
        Text(SettingsPage.dictionary.label.uppercased())
          .font(.firstRunEyebrow)
          .foregroundStyle(Color.stAccent)
        tabStrip
        HStack {
          Text(CustomTermsSection<EmptyView>.wordCountLabel(59).uppercased())
            .font(.firstRunEyebrow)
            .foregroundStyle(Color.stAccent)
          Spacer(minLength: DesignSpacing.md)
          EnviousButtonLabel(SettingsItemCopy.Dictionary.addWord, systemImage: "plus")
            .modifier(EnviousButtonFace(emphasis: .filled, size: .regular, paintsEnabled: true))
            .overlay(
              Capsule().strokeBorder(Color.stAccent.opacity(0.35), lineWidth: 3)
                .padding(-DesignSpacing.xs)
                .opacity(phase == 0 ? 1 : 0)
            )
            .scaleEffect(phase == 1 ? 0.94 : 1)
        }
        table
      }
      .padding(DesignSpacing.xl)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    .font(.obCaptionSmall)
    .background(Color.stSectionBg)
  }

  private var sidebar: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
      groupHeading(SettingsGroup.process.heading)
      sidebarItem(SettingsPage.aiPolish.label, selected: false)
      sidebarItem(SettingsPage.dictionary.label, selected: true)
      sidebarItem(SettingsPage.snippets.label, selected: false)
      groupHeading(SettingsGroup.system.heading)
      sidebarItem(SettingsPage.appSettings.label, selected: false)
    }
    .padding(DesignSpacing.md)
    .frame(width: 108, alignment: .topLeading)
    .frame(maxHeight: .infinity, alignment: .top)
    .background(Color.stSidebarBg)
  }

  private func groupHeading(_ text: String) -> some View {
    Text(verbatim: text)
      .font(.firstRunEyebrow)
      .foregroundStyle(Color.stTextTertiary)
      .padding(.horizontal, DesignSpacing.sm)
      .padding(.top, DesignSpacing.md)
  }

  private func sidebarItem(_ text: String, selected: Bool) -> some View {
    Text(verbatim: text)
      .lineLimit(1)
      .foregroundStyle(selected ? Color.white : Color.stTextSecondary)
      .padding(.horizontal, DesignSpacing.sm)
      .padding(.vertical, DesignSpacing.xs)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: DesignRadius.sm, style: .continuous)
          .fill(selected ? Color.stAccentSolid : Color.clear))
  }

  private var tabStrip: some View {
    HStack(spacing: DesignSpacing.xl) {
      ForEach(Self.tabs, id: \.self) { tab in
        Text(verbatim: tab.label)
          .fontWeight(.semibold)
          .lineLimit(1)
          .foregroundStyle(tab == .yourWords ? Color.stAccent : Color.stTextSecondary)
          .padding(.bottom, DesignSpacing.sm)
          .overlay(alignment: .bottom) {
            if tab == .yourWords { Capsule().fill(Color.stAccent).frame(height: 2) }
          }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .overlay(alignment: .bottom) { Rectangle().fill(Color.stDivider).frame(height: 1) }
  }

  private var table: some View {
    VStack(spacing: 0) {
      row(
        Text(WordTableCopy.word), Text(WordTableCopy.category), Text(WordTableCopy.fixesWhenYouSay),
        lead: Color.stTextTertiary, rest: Color.stTextTertiary)
      if phase >= 5 {
        row(
          Text(verbatim: FilmLearnScene.word), Text(verbatim: WordCategory.brand.displayName),
          Text(verbatim: FilmLearnScene.heard), lead: Color.stTextPrimary,
          rest: Color.stTextSecondary
        )
        .background(
          RoundedRectangle(cornerRadius: DesignRadius.sm, style: .continuous)
            .fill(Color.stAccent.opacity(0.14)))
        .transition(.opacity.combined(with: .offset(y: -6)))
      }
      ForEach(Self.sampleRows.indices, id: \.self) { index in
        let sample = Self.sampleRows[index]
        row(
          Text(verbatim: sample.word), Text(verbatim: sample.category.displayName),
          Text(verbatim: sample.fixes), lead: Color.stTextPrimary, rest: Color.stTextSecondary)
      }
    }
  }

  private func row(_ word: Text, _ category: Text, _ fixes: Text, lead: Color, rest: Color)
    -> some View
  {
    HStack(spacing: DesignSpacing.md) {
      word.foregroundStyle(lead).frame(width: 84, alignment: .leading)
      category.foregroundStyle(rest).frame(width: 64, alignment: .leading)
      fixes.foregroundStyle(rest).frame(maxWidth: .infinity, alignment: .leading)
    }
    .lineLimit(1)
    .padding(.horizontal, DesignSpacing.xs)
    .padding(.vertical, DesignSpacing.sm)
    .overlay(alignment: .bottom) { Rectangle().fill(Color.stDivider).frame(height: 1) }
  }
}

/// A drawing of the Add Custom Word sheet (`CustomWordEditSheet`) with its own words, laid out
/// at its width and type. Nothing in it is a field or a button. The title stays "Add Custom Word"
/// while the word is typed; the real sheet keeps it because a new word starts empty.
struct HelpAddWordSheetPicture: View {
  /// The real sheet's width (`CustomWordEditSheet`'s frame).
  static let width: CGFloat = 520
  let frame: HelpTourFrame

  /// The correct word as typed so far.
  private var word: String {
    frame.phase == 2 ? String(FilmLearnScene.word.prefix(frame.typed)) : FilmLearnScene.word
  }
  /// The mishearing being typed; on its last letter it is added (the field empties and a chip
  /// appears), as Add does.
  private var aliasDraft: String {
    frame.phase == 4 && frame.typed < FilmLearnScene.heard.count
      ? String(FilmLearnScene.heard.prefix(frame.typed)) : ""
  }
  private var aliases: [String] {
    frame.phase == 4 && frame.typed >= FilmLearnScene.heard.count ? [FilmLearnScene.heard] : []
  }

  /// Save is drawn pressed on the last typing beat, after the mishearing is added.
  private var savePressed: Bool { !aliases.isEmpty }

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xxl) {
      VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
        Text(CustomWordEditSheetCopy.title(isNew: true))
          .font(.stRowTitle)
          .foregroundStyle(Color.stTextPrimary)
        Text(CustomWordEditSheetCopy.subtitle)
          .font(.stHelper)
          .foregroundStyle(Color.stTextSecondary)
      }
      VStack(alignment: .leading, spacing: DesignSpacing.xs) {
        groupLabel(CustomWordEditSheetCopy.correctWordLabel)
        field(word, placeholder: CustomWordEditSheetCopy.wordPlaceholder, focused: frame.phase < 4)
      }
      VStack(alignment: .leading, spacing: DesignSpacing.xs) {
        groupLabel(CustomWordEditSheetCopy.categoryLabel)
        HelpTourPictureSegments(
          labels: WordCategory.allCases.map { Text(verbatim: $0.displayName) },
          selected: WordCategory.allCases.firstIndex(of: frame.phase >= 3 ? .brand : .general) ?? 0,
          font: .stHelper)
      }
      card {
        HStack(alignment: .firstTextBaseline) {
          groupLabel(CustomWordEditSheetCopy.aliasesLabel)
          Spacer()
          Text(verbatim: CustomWordEditSheet.mishearingCount(aliases.count))
            .font(.stHelper)
            .foregroundStyle(Color.stTextSecondary)
        }
        HStack(spacing: DesignSpacing.md) {
          field(
            aliasDraft, placeholder: CustomWordEditSheetCopy.aliasPlaceholder,
            focused: frame.phase == 4)
          EnviousButtonLabel("Add")
            .modifier(EnviousButtonFace(emphasis: .filled, size: .regular, paintsEnabled: true))
        }
        if aliases.isEmpty {
          Text(CustomWordEditSheetCopy.noAliases)
            .font(.stHelper)
            .foregroundStyle(Color.stTextSecondary)
        } else {
          Text(verbatim: FilmLearnScene.heard)
            .font(.stHelper)
            .foregroundStyle(Color.stAccent)
            .padding(.horizontal, DesignSpacing.md)
            .padding(.vertical, DesignSpacing.xxs + 1)
            .background(
              RoundedRectangle(cornerRadius: DesignRadius.sm, style: .continuous)
                .fill(Color.stAccentLight))
        }
      }
      card {
        groupLabel(CustomWordEditSheetCopy.recognitionLabel)
        Text(CustomWordEditSheetCopy.matchStrictness)
          .font(.stHelper)
          .foregroundStyle(Color.stTextSecondary)
        HelpTourPictureSegments(
          labels: [
            Text(CustomWordEditSheetCopy.loose), Text(CustomWordEditSheetCopy.standard),
            Text(CustomWordEditSheetCopy.strict),
          ],
          selected: 1, font: .stHelper)
      }
      HStack(spacing: DesignSpacing.md) {
        Spacer()
        EnviousButtonLabel("Cancel")
          .modifier(EnviousButtonFace(emphasis: .outlined, size: .regular, paintsEnabled: true))
        EnviousButtonLabel("Save")
          .modifier(
            EnviousButtonFace(emphasis: .filled, size: .regular, paintsEnabled: !word.isEmpty))
          // Pressed once the mishearing is in: the sheet then closes and the row appears.
          .scaleEffect(savePressed ? 0.92 : 1)
      }
    }
    .padding(DesignSpacing.xxl + DesignSpacing.md)
    .background(
      RoundedRectangle(cornerRadius: DesignRadius.xxl, style: .continuous)
        .fill(Color.stWindowBg)
        .shadow(color: .black.opacity(0.35), radius: 24, y: 12))
    .overlay(
      RoundedRectangle(cornerRadius: DesignRadius.xxl, style: .continuous)
        .strokeBorder(Color.stDivider, lineWidth: 1))
  }

  private func groupLabel(_ text: LocalizedStringResource) -> some View {
    Text(text)
      .font(.stRowLabel)
      .foregroundStyle(Color.stTextSecondary)
  }

  /// A drawing of a text field: its words or its placeholder, and the focus ring.
  private func field(_ text: String, placeholder: LocalizedStringKey, focused: Bool) -> some View {
    Group {
      if text.isEmpty {
        Text(placeholder).foregroundStyle(Color.stTextTertiary)
      } else {
        Text(verbatim: text).foregroundStyle(Color.stTextPrimary)
      }
    }
    .font(.stBody)
    .lineLimit(1)
    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
    .padding(.horizontal, DesignSpacing.md)
    .background(
      RoundedRectangle(cornerRadius: DesignRadius.md, style: .continuous).fill(Color.stInputBg))
    .overlay(
      RoundedRectangle(cornerRadius: DesignRadius.md, style: .continuous)
        .strokeBorder(
          focused ? Color.stAccent : Color.stInputBorder, lineWidth: focused ? 2 : 1))
  }

  private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: DesignSpacing.lg, content: content)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(DesignSpacing.xl)
      .background(
        RoundedRectangle(cornerRadius: DesignRadius.lg, style: .continuous).fill(Color.stSectionBg))
      .overlay(
        RoundedRectangle(cornerRadius: DesignRadius.lg, style: .continuous)
          .strokeBorder(Color.stDivider, lineWidth: 1))
  }
}

// MARK: S3 Add from any app

/// Mail: "sir sha" selected, the Quick Add shortcut pressed (or the menu bar's Add item when no
/// shortcut would fire), the Quick Add panel with "Saoirse", the row chosen, the confirmation.
struct HelpTourQuickAddScene: View {
  let frame: HelpTourFrame
  let shortcutLabel: String?

  var body: some View {
    let mail = String(localized: "Mail", comment: "App name in the closing film (Apple Mail).")
    FilmMacScreen(first: mail) {
      ZStack(alignment: .topLeading) {
        FilmWindow(title: mail) { message }
          .frame(width: 330, height: 168)
          .offset(x: 26, y: 36)
        if frame.phase == 2 {
          route
            .transition(.opacity.combined(with: .offset(y: 6)))
        }
        if frame.phase >= 3 {
          HelpQuickAddPanelPicture(picked: frame.phase >= 4)
            .frame(width: 228)
            .offset(x: 300, y: 96)
            .transition(.opacity.combined(with: .scale(scale: 0.97)))
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
  }

  /// The keys of the live shortcut, or the menu bar's Add item when there is none.
  @ViewBuilder private var route: some View {
    if let shortcutLabel {
      HStack(spacing: DesignSpacing.sm) {
        ForEach(Array(Self.keyCaps(shortcutLabel).enumerated()), id: \.offset) { _, key in
          FilmKeyCap(label: key, held: 1)
        }
      }
      .frame(width: 330)
      .offset(x: 26, y: 226)
    } else {
      HelpTourMenuPicture()
        .frame(width: 200)
        .offset(x: 300, y: FilmMetrics.menuBarHeight + DesignSpacing.xxs)
    }
  }

  /// One cap per modifier symbol and one for the key: "⌃⌥ W" draws ⌃, ⌥ and W. A label in any
  /// other shape (a lone modifier key, a named key) is drawn as one cap.
  static func keyCaps(_ label: String) -> [String] {
    let parts = label.split(separator: " ", maxSplits: 1).map(String.init)
    guard parts.count == 2, parts[0].allSatisfy({ "\u{2303}\u{2325}\u{21E7}\u{2318}".contains($0) })
    else { return [label] }
    return parts[0].map(String.init) + [parts[1]]
  }

  private var message: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.lg) {
      HStack(spacing: DesignSpacing.xs) {
        Text("Re: Launch deck", comment: "Dictionary Help tour: subject of a sample email reply.")
          .fontWeight(.semibold)
          .foregroundStyle(Color.obTextPrimary)
        Text(verbatim: "\u{00B7}")
        Text("to Team", comment: "Dictionary Help tour: who a sample email goes to.")
      }
      .font(.obCaptionSmall)
      .foregroundStyle(Color.obTextSecondary)
      Rectangle().fill(Color.firstRunRule).frame(height: 1)
      Text(messageLine)
        .font(.obBody)
        .foregroundStyle(Color.obTextPrimary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, DesignSpacing.xxl)
    .padding(.vertical, DesignSpacing.xl)
  }

  /// The email's sentence with the misheard name, selected from phase 1.
  private var messageLine: AttributedString {
    let line = String(
      localized: "Thanks! I will ask \(HelpTourWords.marker) to send the final version tonight.",
      comment:
        "Dictionary Help tour: a sentence in a sample email. %@ is a misheard name (sir sha); keep it in the sentence."
    )
    let selected = frame.phase >= 1
    return HelpTourWords.sentence(line, word: HelpTourWords.quickAddHeard) { styled in
      if selected { styled.backgroundColor = Color(nsColor: .selectedTextBackgroundColor) }
    }
  }
}

/// A drawing of the Quick Add panel (`QuickAddPanelView`) with its own words: the line above the
/// list, the search field, the "Saoirse" row, Create a new word, the Self-Learning / Hard swap
/// choice and, once the row is picked, the confirmation.
struct HelpQuickAddPanelPicture: View {
  let picked: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.md) {
      Text(verbatim: QuickAddPanelCopy.groupHeader(.confident, heard: HelpTourWords.quickAddHeard))
        .font(.obCaption)
        .foregroundStyle(Color.obTextSecondary)
        .lineLimit(1)
      HStack(spacing: DesignSpacing.sm) {
        Image(systemName: "magnifyingglass")
        Text(verbatim: QuickAddPanelCopy.searchPlaceholder)
      }
      .font(.obCaption)
      .foregroundStyle(Color.stTextTertiary)
      .padding(.horizontal, DesignSpacing.md)
      .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: DesignRadius.md, style: .continuous).fill(Color.stInputBg))
      .overlay(
        RoundedRectangle(cornerRadius: DesignRadius.md, style: .continuous)
          .strokeBorder(Color.stInputBorder, lineWidth: 1))
      HStack {
        Text(verbatim: HelpTourWords.quickAddWord)
          .font(.obCaption.weight(.semibold))
        Spacer(minLength: DesignSpacing.md)
        Text(verbatim: QuickAddPanelCopy.spellingCount(1))
          .font(.obCaptionSmall)
      }
      .foregroundStyle(picked ? Color.white : Color.obTextPrimary)
      .padding(.horizontal, DesignSpacing.md)
      .padding(.vertical, DesignSpacing.sm)
      .background(
        RoundedRectangle(cornerRadius: DesignRadius.md, style: .continuous)
          .fill(picked ? Color.stAccentSolid : Color.stAccent.opacity(0.12)))
      HStack(spacing: DesignSpacing.sm) {
        Image(systemName: "plus")
        Text(verbatim: QuickAddPanelCopy.createNewWord)
      }
      .font(.obCaption)
      .foregroundStyle(Color.stAccent)
      .padding(.horizontal, DesignSpacing.md)
      HelpTourPictureSegments(
        labels: [
          Text(verbatim: QuickAddPanelCopy.selfLearning), Text(verbatim: QuickAddPanelCopy.hardSwap),
        ],
        selected: 0, font: .obCaption)
      if picked {
        HStack(spacing: DesignSpacing.sm) {
          Image(systemName: "checkmark.circle.fill")
          Text(
            verbatim: QuickAddPanelCopy.savedNotice(
              spelling: HelpTourWords.quickAddHeard, word: HelpTourWords.quickAddWord))
        }
        .font(.obCaption.weight(.semibold))
        .foregroundStyle(Color.obSuccess)
        .padding(.top, DesignSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Rectangle().fill(Color.firstRunRule).frame(height: 1) }
        .transition(.opacity)
      }
    }
    .padding(DesignSpacing.xl)
    .background(
      RoundedRectangle(cornerRadius: DesignRadius.xl, style: .continuous)
        .fill(Color.obCardBg)
        .shadow(color: .black.opacity(0.3), radius: 16, y: 10))
    .overlay(
      RoundedRectangle(cornerRadius: DesignRadius.xl, style: .continuous)
        .strokeBorder(Color.firstRunRule, lineWidth: 0.5))
  }
}

/// The EnviousWispr menu open under the menu bar, its Add item highlighted, with the menu's own
/// titles (`MenuBarController`).
struct HelpTourMenuPicture: View {
  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
      Text(
        verbatim: MenuBarController.quickAddItem(
          .ready(HelpTourWords.quickAddHeard), fallbackEnabled: true
        ).title
      )
      .foregroundStyle(Color.white)
      .padding(.horizontal, DesignSpacing.md)
      .padding(.vertical, DesignSpacing.xs)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: DesignRadius.sm, style: .continuous)
          .fill(Color.stAccentSolid))
      Text(verbatim: MenuBarController.pasteLastTitle)
        .foregroundStyle(Color.obTextPrimary)
        .padding(.horizontal, DesignSpacing.md)
        .padding(.vertical, DesignSpacing.xs)
    }
    .font(.obCaption)
    .lineLimit(1)
    .padding(DesignSpacing.xs)
    .background(
      RoundedRectangle(cornerRadius: DesignRadius.md, style: .continuous)
        .fill(Color.obCardBg)
        .shadow(color: .black.opacity(0.25), radius: 12, y: 8))
    .overlay(
      RoundedRectangle(cornerRadius: DesignRadius.md, style: .continuous)
        .strokeBorder(Color.firstRunRule, lineWidth: 0.5))
  }
}
