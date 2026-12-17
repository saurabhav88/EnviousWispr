import EnviousWisprCore
import SwiftUI

/// #5414: what the shared speech model list shows, apart from its view: the row values the
/// caller hands in, the one control per row, and the status line. Not generic, so every screen
/// shares one set of types.
enum SpeechModelChoice {
  enum Mode: Sendable, Equatable {
    /// Pick a model: accuracy and wait columns, Use / Download & use / Pause / Resume / Try Again.
    case choose
    /// Remove a model: no numbers, a red Remove on every row with something on this Mac.
    case remove
  }

  /// Where a model stands on this Mac.
  enum Install: Sendable, Equatable {
    case ready
    /// Ready, and the one dictation uses now.
    case inUse
    case notDownloaded
    case downloading(percent: Int)
    case paused(percent: Int)
    /// The download stopped; `saved` is the percent kept, nil when nothing was kept.
    case failed(Failure, saved: Int?)
  }

  /// What the time column is about, with its heading, its note and the mark beside the picked row.
  enum Times: Sendable, Equatable {
    /// The wait after 30 seconds of speech (dictation, Setup).
    case wait
    /// This file's speech-to-text time (Transcribe a File).
    case file
    /// A one-hour meeting's speech-to-text time (EnviousMeet).
    case meeting

    var heading: LocalizedStringResource {
      switch self {
      case .wait: SpeechModelTable.waitHeading
      case .file, .meeting: SpeechModelTable.timeHeading
      }
    }

    var note: LocalizedStringResource {
      switch self {
      case .wait: SpeechModelTable.waitNote
      case .file: SpeechModelTable.fileTimeNote
      case .meeting: SpeechModelPage.MeetingCopy.timeNote
      }
    }

    var pickedText: LocalizedStringResource {
      switch self {
      case .wait, .meeting: inUseText
      case .file: selectedText
      }
    }
  }

  enum Failure: Sendable, Equatable {
    case noInternet
    case connectionLost
    /// The disk is short by `bytes`.
    case needsSpace(bytes: Int64)
    /// After a full-disk stop, enough space was freed: Try Again will work.
    case enoughSpaceNow
  }

  /// A warning that replaces the model's strength under its name.
  enum Warning: Sendable, Equatable {
    /// The model cannot transcribe the chosen language; the name is already translated.
    case doesNotKnow(languageName: String)
    /// Cohere Large on a Mac with 8 GB of memory.
    case slowOnThisMac
  }

  struct Item: Sendable, Identifiable {
    let row: SpeechModelTable.Row
    let install: Install
    var warning: Warning? = nil
    /// From `SpeechModelTable.numbers(language:rows:)`; nil shows no numbers.
    var numbers: SpeechModelTable.Numbers? = nil
    /// Remove mode: who uses the model ("Dictation and EnviousMeet"), already in words. Nil shows
    /// "In use" for the row in use and nothing for the others.
    var usedBy: String? = nil

    var id: SpeechModelID { row.model }
  }

  enum Action: Sendable, Equatable, CaseIterable {
    case use, download, pause, resume, tryAgain, remove

    var title: LocalizedStringResource {
      switch self {
      case .use:
        LocalizedStringResource(
          "Use",
          comment: "Speech model list: button that switches to a model already on this Mac.")
      case .download:
        LocalizedStringResource(
          "Download & use",
          comment:
            "Speech model list: button that downloads a model and switches to it when ready.")
      case .pause:
        LocalizedStringResource("Pause", comment: "Speech model list: pauses a model download.")
      case .resume:
        LocalizedStringResource(
          "Resume", comment: "Speech model list: resumes a paused model download.")
      case .tryAgain:
        LocalizedStringResource(
          "Try Again", comment: "Speech model list: retries a failed model download.")
      case .remove:
        LocalizedStringResource(
          "Remove",
          comment: "Speech model list, Remove a model: deletes a model from this Mac.")
      }
    }
  }

  /// The one thing on the right of a row.
  enum Trailing: Sendable, Equatable {
    case button(Action)
    /// "✓ In use": the row dictation uses now, in the pick list.
    case inUse
    case nothing
  }

  /// One closure per action, each given the row's model.
  struct Actions {
    var use: (SpeechModelID) -> Void
    var download: (SpeechModelID) -> Void
    var pause: (SpeechModelID) -> Void
    var resume: (SpeechModelID) -> Void
    var tryAgain: (SpeechModelID) -> Void
    var remove: (SpeechModelID) -> Void
    /// Clicking the row in use (the approved list closes). Nil: that row does nothing.
    var selectInUse: (() -> Void)? = nil
    /// The "Remove a model" link after a full-disk stop. Nil hides the link.
    var removeAModel: (() -> Void)? = nil

    func perform(_ action: Action, on model: SpeechModelID) {
      switch action {
      case .use: use(model)
      case .download: download(model)
      case .pause: pause(model)
      case .resume: resume(model)
      case .tryAgain: tryAgain(model)
      case .remove: remove(model)
      }
    }
  }

  /// The line under a row's name when something is going on, else the strength shows.
  struct Status: Sendable, Equatable {
    enum Tone: Sendable, Equatable { case plain, warning, success }
    let text: String
    let tone: Tone
    /// Show the inline "Remove a model" link (full disk).
    var offersRemoveAModel = false
  }

  // MARK: - What each row shows

  /// The trailing control for a row. Exhaustive over every install state.
  static func trailing(for install: Install, mode: Mode) -> Trailing {
    switch (mode, install) {
    case (.choose, .ready): .button(.use)
    case (.choose, .inUse): .inUse
    case (.choose, .notDownloaded): .button(.download)
    case (.choose, .downloading): .button(.pause)
    case (.choose, .paused): .button(.resume)
    case (.choose, .failed(_, let saved)): .button((saved ?? 0) > 0 ? .resume : .tryAgain)
    case (.remove, .ready), (.remove, .inUse): .button(.remove)
    case (.remove, .paused(let percent)): percent > 0 ? .button(.remove) : .nothing
    case (.remove, .failed(_, let saved)): (saved ?? 0) > 0 ? .button(.remove) : .nothing
    case (.remove, .notDownloaded), (.remove, .downloading): .nothing
    }
  }

  /// The status line under a row's name, or nil when the strength shows.
  static func status(
    for item: Item, mode: Mode, offersRemoveAModel: Bool = false
  ) -> Status? {
    if mode == .remove {
      if let usedBy = item.usedBy { return Status(text: usedBy, tone: .success) }
      switch item.install {
      case .inUse: return Status(text: String(localized: inUseText), tone: .success)
      case .notDownloaded:
        return Status(text: String(localized: notDownloadedText), tone: .plain)
      case .failed(_, let saved) where (saved ?? 0) == 0:
        return Status(text: String(localized: notDownloadedText), tone: .plain)
      default: break
      }
    }
    if case .downloading(let percent) = item.install {
      return Status(
        text: String(
          localized: "Downloading \(percent)%",
          comment:
            "Speech model list: status while a model downloads. %lld is a percentage."),
        tone: .plain)
    }
    if case .doesNotKnow(let name) = item.warning {
      return Status(text: doesNotKnow(name), tone: .warning)
    }
    switch item.install {
    case .paused(let percent):
      return Status(
        text: String(
          localized: "Paused at \(percent)%",
          comment: "Speech model list: status of a paused download. %lld is a percentage."),
        tone: .plain)
    case .failed(let failure, let saved):
      return failureStatus(failure, saved: saved, offersRemoveAModel: offersRemoveAModel)
    default: break
    }
    if item.warning == .slowOnThisMac {
      return Status(
        text: String(
          localized: "May slow down this Mac",
          comment:
            "Speech model list: warning under Cohere Large on a Mac with 8 GB of memory."),
        tone: .warning)
    }
    return nil
  }

  private static func failureStatus(
    _ failure: Failure, saved: Int?, offersRemoveAModel: Bool
  ) -> Status {
    switch failure {
    case .noInternet:
      guard let saved, saved > 0 else {
        return Status(
          text: String(
            localized: "No internet connection.",
            comment: "Speech model list: a download stopped with no internet."),
          tone: .warning)
      }
      return Status(
        text: String(
          localized: "No internet connection. \(saved)% is saved.",
          comment:
            "Speech model list: a download stopped with no internet; part is kept. %lld is a percentage."
        ), tone: .warning)
    case .connectionLost:
      return Status(
        text: String(
          localized: "Connection lost. \(saved ?? 0)% is saved.",
          comment:
            "Speech model list: a download broke off; part is kept. %lld is a percentage."),
        tone: .warning)
    case .needsSpace(let bytes):
      let size = SpeechModelTable.sizeText(bytes: bytes)
      return Status(
        text: String(
          localized: "Needs \(size) more space.",
          comment:
            "Speech model list: a download stopped because the disk is full. %@ is a size, such as 0.4 GB."
        ), tone: .warning, offersRemoveAModel: offersRemoveAModel)
    case .enoughSpaceNow:
      return Status(
        text: String(
          localized: "There is enough space now.",
          comment:
            "Speech model list: after a full-disk stop, space was freed; Try Again will work."),
        tone: .plain)
    }
  }

  static func doesNotKnow(_ languageName: String) -> String {
    String(
      localized: "Does not know \(languageName)",
      comment:
        "Speech model list: warning under a model that cannot transcribe the chosen language. %@ is a language name, such as Greek."
    )
  }

  static let inUseText = LocalizedStringResource(
    "In use", comment: "Speech model list: beside the model dictation uses now.")
  /// #5414: beside the file's model in Transcribe a File's list, where "In use" would read as
  /// dictation's.
  static let selectedText = LocalizedStringResource(
    "Selected", comment: "Transcribe a File, model list: beside the model chosen for this file.")
  static let notDownloadedText = LocalizedStringResource(
    "Not downloaded", comment: "Speech model list: status of a model that is not on this Mac.")
  static let removeAModelText = LocalizedStringResource(
    "Remove a model",
    comment: "Speech model list: link under the list, and the list's title while removing.")

  /// What VoiceOver reads as the row's value, after its name: the status or strength, the
  /// language count and size, in the pick list the numbers, and last what a click does. All in
  /// the value, not the hint, because people can turn hints off.
  static func accessibilityValue(
    for item: Item, mode: Mode, offersRemoveAModel: Bool = false,
    waitHeading: LocalizedStringResource = SpeechModelTable.waitHeading
  ) -> String {
    let line = status(for: item, mode: mode, offersRemoveAModel: offersRemoveAModel)
    var parts = [
      line?.text ?? String(localized: item.row.strength), item.row.languageCountAndSize,
    ]
    if mode == .choose, let numbers = item.numbers {
      if let accuracy = numbers.accuracyText {
        parts.append(spoken(SpeechModelTable.accuracyHeading, accuracy))
      }
      if let wait = numbers.waitText {
        parts.append(spoken(waitHeading, wait))
      }
    }
    if case .button(let action) = trailing(for: item.install, mode: mode) {
      parts.append(String(localized: action.title))
    }
    return parts.joined(separator: ", ")
  }

  private static func spoken(_ heading: LocalizedStringResource, _ value: String) -> String {
    let label = String(localized: heading)
    return String(
      localized: "\(label), \(value)",
      comment:
        "VoiceOver, speech model list: a column heading, then this row's value, as in Accuracy, 97%."
    )
  }

  /// Sizes from the approved CSS (`lab3.css`): rows at least 80 points high; below 520 points
  /// the icon and the language count hide. The trailing column keeps 142 points at every width
  /// (the CSS narrows it to 124 with no button padding; our button face pads 14 on each side,
  /// so "Download & use" was cut off at 124).
  enum Layout {
    static let minimumRowHeight: CGFloat = 80
    static let compactWidth: CGFloat = 520
    static let numberWidth: CGFloat = 68
    static let compactNumberWidth: CGFloat = 60
    static let trailingWidth: CGFloat = 142
    static let columnGap: CGFloat = 12
    /// The download bar along the row's bottom edge (`.pl`).
    static let progressHeight: CGFloat = 3

    /// The right-hand columns' sizes at one list width. From `growthStartWidth` to
    /// `growthEndWidth` the two number columns, the gap between them and the gap before the
    /// button grow together (to the `wide…` values), so a wide window moves empty space between
    /// the columns instead of leaving it all between the names and the numbers. At and below the
    /// start width they are the sizes that shipped before. Row and header both read this, so a heading stays
    /// over its number.
    struct Columns: Equatable {
      var numberWidth: CGFloat
      /// Between the Accuracy column and the Wait time column.
      var numberGap: CGFloat
      /// Between the Wait time column and the button column.
      var buttonGap: CGFloat
    }

    static let growthStartWidth: CGFloat = 560
    static let growthEndWidth: CGFloat = 1100
    static let wideNumberWidth: CGFloat = 80
    static let wideNumberGap: CGFloat = 36
    static let wideButtonGap: CGFloat = 72

    /// The one definition of compact: measured and narrower than `compactWidth`. A list not
    /// measured yet (width 0) is not compact.
    static func isCompact(listWidth width: CGFloat) -> Bool { width > 0 && width < compactWidth }

    /// `width` is the list's own width. Compact lists keep their narrow sizes; a list not
    /// measured yet (0) and any width up to `growthStartWidth` use the regular sizes that
    /// shipped before the columns grew.
    static func columns(forListWidth width: CGFloat) -> Columns {
      if isCompact(listWidth: width) {
        return Columns(numberWidth: compactNumberWidth, numberGap: columnGap, buttonGap: columnGap)
      }
      let t = min(max((width - growthStartWidth) / (growthEndWidth - growthStartWidth), 0), 1)
      func grown(_ from: CGFloat, _ to: CGFloat) -> CGFloat { (from + (to - from) * t).rounded() }
      return Columns(
        numberWidth: grown(numberWidth, wideNumberWidth),
        numberGap: grown(columnGap, wideNumberGap),
        buttonGap: grown(columnGap, wideButtonGap))
    }
  }
}

/// Where the status line reserved room for the inline "Remove a model" link.
private struct RemoveLinkAnchorKey: PreferenceKey {
  static let defaultValue: Anchor<CGRect>? = nil
  static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
    value = value ?? nextValue()
  }
}

/// A list row's Settings Map place, when its caller gives one. Shared with
/// `SpeechModelPickTable`, so the rows register in one place.
struct SpeechModelRowRegistration: ViewModifier {
  let id: SettingsMapID?

  func body(content: Content) -> some View {
    if let id {
      content.settingsMapRegistration(id)
    } else {
      content
    }
  }
}

/// #5414: the speech model list body that Settings, Setup, Transcribe a File and EnviousMeet
/// share: a columns header, one row per model with one trailing control, the notes, and the
/// caller's footer. Approved design: `final-settings/lab3.js` (`mrow`, `stat`, `nums`, `act`).
///
/// It reads no settings, no library and no delivery state: the caller hands one `Item` per row
/// and one closure per action. Remove is a mode of the same list.
struct SpeechModelChoiceList<Footer: View>: View {
  typealias Mode = SpeechModelChoice.Mode
  typealias Install = SpeechModelChoice.Install
  typealias Item = SpeechModelChoice.Item
  typealias Actions = SpeechModelChoice.Actions
  typealias Status = SpeechModelChoice.Status
  typealias Trailing = SpeechModelChoice.Trailing

  let items: [Item]
  var mode: Mode = .choose
  /// The language the numbers are for, for the accuracy note. Nil hides the notes.
  var numbersLanguage: String? = nil
  let actions: Actions
  /// The Settings Map place each row registers (#5414: Dictation > Speech model only), so a search
  /// result lands on its row while the list is open. Nil elsewhere: Setup, Transcribe a File and
  /// EnviousMeet are not Settings search places.
  var mapID: ((SpeechModelID) -> SettingsMapID)? = nil
  /// #5414: what the time column is about.
  var times: SpeechModelChoice.Times = .wait
  @ViewBuilder var footer: Footer

  @State private var width: CGFloat = 0

  // MARK: - Layout

  private var isCompact: Bool { SpeechModelChoice.Layout.isCompact(listWidth: width) }
  private var columns: SpeechModelChoice.Layout.Columns {
    SpeechModelChoice.Layout.columns(forListWidth: width)
  }
  private var numberWidth: CGFloat { columns.numberWidth }
  private var trailingWidth: CGFloat { SpeechModelChoice.Layout.trailingWidth }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if mode == .choose { columnsHeader }
      // No rule between the columns header and the first row (`.mr.cols+.mr`), nor above the
      // first row of the remove list, whose card edge is its top.
      ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
        if index > 0 { Divider().overlay(Color.stDivider) }
        row(item)
      }
      if mode == .choose, let numbersLanguage {
        Divider().overlay(Color.stDivider)
        notes(language: numbersLanguage)
      }
      footer
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      GeometryReader { proxy in
        Color.clear
          .onAppear { width = proxy.size.width }
          .onChange(of: proxy.size.width) { _, new in width = new }
      })
  }

  private var columnsHeader: some View {
    HStack(alignment: .bottom, spacing: SpeechModelChoice.Layout.columnGap) {
      Spacer(minLength: 0)
      // The same two-column block the rows use, so each heading sits over its number.
      HStack(alignment: .bottom, spacing: columns.numberGap) {
        // A wider accuracy heading runs left into the free space. The wait heading has the
        // accuracy heading there, so it takes a second line ("Tiempo de espera").
        Text(SpeechModelTable.accuracyHeading)
          .lineLimit(1)
          .fixedSize()
          .frame(width: numberWidth, alignment: .trailing)
        Text(times.heading)
          .multilineTextAlignment(.trailing)
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
          .frame(width: numberWidth + columns.numberGap / 2, alignment: .trailing)
          .padding(.leading, -columns.numberGap / 2)
      }
      .padding(.trailing, columns.buttonGap - SpeechModelChoice.Layout.columnGap)
      Color.clear.frame(width: trailingWidth, height: 0)
    }
    .font(.stBody)
    .foregroundStyle(Color.stTextBody)
    .padding(.horizontal, SettingsLayout.rowPaddingH)
    .padding(.top, SettingsPR1Layout.rowPaddingV)
    .padding(.bottom, SettingsPR1Layout.rowPaddingV / 2)
    .accessibilityHidden(true)
  }

  @ViewBuilder
  private func row(_ item: Item) -> some View {
    let trailing = SpeechModelChoice.trailing(for: item.install, mode: mode)
    let status = SpeechModelChoice.status(
      for: item, mode: mode, offersRemoveAModel: actions.removeAModel != nil)
    let rowAction: (() -> Void)? =
      switch trailing {
      case .button(let action): { actions.perform(action, on: item.row.model) }
      case .inUse: actions.selectInUse
      case .nothing: nil
      }
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 0) {
        Button {
          rowAction?()
        } label: {
          rowLabel(item, status: status, trailing: trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The row in use stays enabled so VoiceOver still reaches it; with no `selectInUse` its
        // click does nothing. Only a remove-mode row with nothing to remove is disabled.
        .disabled(trailing == .nothing)
        .settingsArrivalFocusControl()
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.row.name)
        .accessibilityValue(
          SpeechModelChoice.accessibilityValue(
            for: item, mode: mode, offersRemoveAModel: actions.removeAModel != nil,
            waitHeading: times.heading))
        .accessibilityAddTraits(trailing == .inUse ? [.isButton, .isSelected] : .isButton)
      }
    }
    // The inline "Remove a model" link is a SIBLING of the row's button, laid over the room the
    // status line reserved for it, so its click removes and every other point uses the row.
    .overlayPreferenceValue(RemoveLinkAnchorKey.self) { anchor in
      if let anchor, let removeAModel = actions.removeAModel {
        GeometryReader { proxy in
          let rect = proxy[anchor]
          Button(action: removeAModel) { removeLinkText }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .position(x: rect.midX, y: rect.midY)
        }
      }
    }
    .overlay(alignment: .bottom) {
      if case .downloading(let percent) = item.install {
        downloadBar(percent: percent)
      }
    }
    .opacity(mode == .remove && trailing == .nothing ? 0.55 : 1)
    .modifier(SpeechModelRowRegistration(id: mapID?(item.row.model)))
  }

  private func rowLabel(_ item: Item, status: Status?, trailing: Trailing) -> some View {
    HStack(spacing: SpeechModelChoice.Layout.columnGap) {
      if !isCompact { SettingsRowIcon(systemName: item.row.icon) }
      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: item.row.name)
          .font(.stRowLabel)
          .foregroundStyle(Color.stTextPrimary)
        statusLine(item, status: status)
        Text(
          verbatim: isCompact
            ? SpeechModelTable.sizeText(bytes: item.row.downloadBytes)
            : item.row.languageCountAndSize
        )
        .font(.stHelper)
        .monospacedDigit()
        .foregroundStyle(Color.stTextBody)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      if mode == .choose {
        HStack(spacing: columns.numberGap) {
          numberCell(
            item.numbers?.accuracyText, best: item.numbers?.isBestAccuracy ?? false,
            notTested: item.numbers?.accuracy == .notTested)
          numberCell(item.numbers?.waitText, best: item.numbers?.isBestWait ?? false)
        }
        .padding(.trailing, columns.buttonGap - SpeechModelChoice.Layout.columnGap)
      }
      trailingView(trailing)
        .frame(width: trailingWidth, alignment: .trailing)
    }
    .padding(.horizontal, SettingsLayout.rowPaddingH)
    .padding(.vertical, SettingsPR1Layout.rowPaddingV)
    .frame(minHeight: SpeechModelChoice.Layout.minimumRowHeight)
    .settingsHoverRow(isEnabled: trailing != .nothing)
  }

  @ViewBuilder
  private func statusLine(_ item: Item, status: Status?) -> some View {
    if let status {
      // The inline link follows the text when both fit on one line, else it goes below it.
      ViewThatFits(in: .horizontal) {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
          statusText(status)
          if status.offersRemoveAModel { removeLinkRoom }
        }
        VStack(alignment: .leading, spacing: 2) {
          statusText(status)
          if status.offersRemoveAModel { removeLinkRoom }
        }
      }
      .font(.stHelper)
      .fontWeight(status.tone == .success ? .semibold : nil)
      .foregroundStyle(color(for: status.tone))
      .fixedSize(horizontal: false, vertical: true)
    } else {
      Text(item.row.strength)
        .font(.stHelper)
        .foregroundStyle(Color.stTextBody)
    }
  }

  private func statusText(_ status: Status) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 4) {
      if status.tone == .success {
        Image(systemName: "checkmark").accessibilityHidden(true)
      }
      Text(verbatim: status.text)
    }
  }

  /// Room for the link the row overlays; drawn by the overlay, not here.
  private var removeLinkRoom: some View {
    removeLinkText
      .hidden()
      .anchorPreference(key: RemoveLinkAnchorKey.self, value: .bounds) { $0 }
  }

  private var removeLinkText: some View {
    Text(SpeechModelChoice.removeAModelText)
      .font(.stHelper)
      .underline()
      .foregroundStyle(Color.stAccent)
      .fixedSize()
  }

  /// The download bar: a hairline track along the row's bottom edge with the accent fill.
  private func downloadBar(percent: Int) -> some View {
    GeometryReader { proxy in
      ZStack(alignment: .leading) {
        Rectangle().fill(Color.stDivider)
        Rectangle().fill(Color.stAccentSolid)
          .frame(width: proxy.size.width * CGFloat(min(max(percent, 0), 100)) / 100)
      }
    }
    .frame(height: SpeechModelChoice.Layout.progressHeight)
    .accessibilityHidden(true)
  }

  private func color(for tone: Status.Tone) -> Color {
    switch tone {
    case .plain: Color.stTextBody
    case .warning: Color.stWarning
    case .success: Color.stSuccess
    }
  }

  /// A figure (`.num`, 17 semibold in the CSS; the nearest token is the 16 semibold row title).
  /// "Not tested" is the smaller `.num.nt`.
  private func numberCell(_ text: String?, best: Bool, notTested: Bool = false) -> some View {
    Text(verbatim: text ?? "")
      .font(notTested ? .stHelper : .stRowTitle)
      .fontWeight(notTested ? .medium : nil)
      .monospacedDigit()
      .foregroundStyle(best ? Color.stSuccess : Color.stTextPrimary)
      .lineLimit(1)
      .minimumScaleFactor(0.8)
      .frame(width: numberWidth, alignment: .trailing)
  }

  @ViewBuilder
  private func trailingView(_ trailing: Trailing) -> some View {
    switch trailing {
    case .button(let action):
      EnviousButtonLabel(action.title, size: .medium)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .frame(maxWidth: .infinity)
        .modifier(
          EnviousButtonFace(
            emphasis: action == .remove ? .destructive : .outlined, shape: .roundedRect,
            size: .medium, paintsEnabled: true))
    case .inUse:
      HStack(spacing: 6) {
        Image(systemName: "checkmark").accessibilityHidden(true)
        Text(times.pickedText)
      }
      .font(.stRowLabel)
      .foregroundStyle(Color.stSuccess)
      .frame(maxWidth: .infinity)
    case .nothing:
      EmptyView()
    }
  }

  private func notes(language: String) -> some View {
    let rows = items.map(\.row)
    return WrappingHStack(spacing: SpeechModelChoice.Layout.columnGap) {
      Text(verbatim: SpeechModelTable.accuracyNote(language: language, rows: rows))
      Text(times.note)
    }
    .font(.stBody)
    .foregroundStyle(Color.stTextBody)
    .padding(.horizontal, SettingsLayout.rowPaddingH)
    .padding(.vertical, SettingsPR1Layout.rowPaddingV)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

extension SpeechModelChoiceList where Footer == EmptyView {
  init(
    items: [Item], mode: Mode = .choose, numbersLanguage: String? = nil, actions: Actions
  ) {
    self.init(
      items: items, mode: mode, numbersLanguage: numbersLanguage, actions: actions,
      footer: { EmptyView() })
  }
}
