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
  static let notDownloadedText = LocalizedStringResource(
    "Not downloaded", comment: "Speech model list: status of a model that is not on this Mac.")
  static let removeAModelText = LocalizedStringResource(
    "Remove a model",
    comment: "Speech model list: link under the list, and the list's title while removing.")

  /// Sizes from the approved CSS (`lab3.css`): rows at least 80 points high; below 520 points
  /// the icon and the language count hide.
  fileprivate enum Layout {
    static let minimumRowHeight: CGFloat = 80
    static let compactWidth: CGFloat = 520
    static let numberWidth: CGFloat = 68
    static let compactNumberWidth: CGFloat = 60
    static let trailingWidth: CGFloat = 142
    static let compactTrailingWidth: CGFloat = 124
    static let columnGap: CGFloat = 12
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
  @ViewBuilder var footer: Footer

  @State private var width: CGFloat = 0

  // MARK: - Layout

  private var isCompact: Bool { width > 0 && width < SpeechModelChoice.Layout.compactWidth }
  private var numberWidth: CGFloat {
    isCompact ? SpeechModelChoice.Layout.compactNumberWidth : SpeechModelChoice.Layout.numberWidth
  }
  private var trailingWidth: CGFloat {
    isCompact ? SpeechModelChoice.Layout.compactTrailingWidth : SpeechModelChoice.Layout.trailingWidth
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if mode == .choose { columnsHeader }
      ForEach(items) { item in
        Divider().overlay(Color.stDivider)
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
    HStack(spacing: SpeechModelChoice.Layout.columnGap) {
      Spacer(minLength: 0)
      Text(SpeechModelTable.accuracyHeading)
        .frame(width: numberWidth, alignment: .trailing)
      Text(SpeechModelTable.waitHeading)
        .frame(width: numberWidth, alignment: .trailing)
      Color.clear.frame(width: trailingWidth, height: 0)
    }
    .font(.stBody)
    .foregroundStyle(Color.stTextBody)
    .lineLimit(1)
    .padding(.horizontal, SettingsLayout.rowPaddingH)
    .padding(.top, SettingsPR1Layout.rowPaddingV)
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
        .disabled(rowAction == nil)
        .settingsArrivalFocusControl()
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.row.name)
        .accessibilityHint(rowHint(item, status: status))
        .accessibilityAddTraits(trailing == .inUse ? [.isButton, .isSelected] : .isButton)
      }
      if let status, status.offersRemoveAModel, let removeAModel = actions.removeAModel {
        Button(action: removeAModel) {
          Text(SpeechModelChoice.removeAModelText).font(.stHelper)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.stAccent)
        .contentShape(Rectangle())
        .padding(.horizontal, SettingsLayout.rowPaddingH)
        .padding(.bottom, SettingsPR1Layout.rowPaddingV)
      }
      if case .downloading(let percent) = item.install {
        ProgressView(value: Double(min(max(percent, 0), 100)), total: 100)
          .progressViewStyle(.linear)
          .tint(Color.stAccent)
          .padding(.horizontal, SettingsLayout.rowPaddingH)
          .padding(.bottom, SettingsPR1Layout.rowPaddingV)
          .accessibilityHidden(true)
      }
    }
    .opacity(mode == .remove && trailing == .nothing ? 0.55 : 1)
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
        .foregroundStyle(Color.stTextSecondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      if mode == .choose {
        numberCell(item.numbers?.accuracyText, best: item.numbers?.isBestAccuracy ?? false)
        numberCell(item.numbers?.waitText, best: item.numbers?.isBestWait ?? false)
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
      HStack(spacing: 4) {
        if status.tone == .success {
          Image(systemName: "checkmark").accessibilityHidden(true)
        }
        Text(verbatim: status.text)
      }
      .font(.stHelper)
      .fontWeight(status.tone == .success ? .semibold : nil)
      .foregroundStyle(color(for: status.tone))
      .fixedSize(horizontal: false, vertical: true)
    } else {
      Text(item.row.strength)
        .font(.stHelper)
        .foregroundStyle(Color.stTextSecondary)
    }
  }

  private func color(for tone: Status.Tone) -> Color {
    switch tone {
    case .plain: Color.stTextSecondary
    case .warning: Color.stWarning
    case .success: Color.stSuccess
    }
  }

  private func numberCell(_ text: String?, best: Bool) -> some View {
    Text(verbatim: text ?? "")
      .font(.stRowLabel)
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
        .frame(maxWidth: .infinity)
        .modifier(
          EnviousButtonFace(
            emphasis: action == .remove ? .destructive : .outlined, shape: .roundedRect,
            size: .medium, paintsEnabled: true))
    case .inUse:
      HStack(spacing: 6) {
        Image(systemName: "checkmark").accessibilityHidden(true)
        Text(SpeechModelChoice.inUseText)
      }
      .font(.stRowLabel)
      .foregroundStyle(Color.stSuccess)
    case .nothing:
      EmptyView()
    }
  }

  private func notes(language: String) -> some View {
    let rows = items.map(\.row)
    return WrappingHStack(spacing: SpeechModelChoice.Layout.columnGap) {
      Text(verbatim: SpeechModelTable.accuracyNote(language: language, rows: rows))
      Text(SpeechModelTable.waitNote)
    }
    .font(.stBody)
    .foregroundStyle(Color.stTextBody)
    .padding(.horizontal, SettingsLayout.rowPaddingH)
    .padding(.vertical, SettingsPR1Layout.rowPaddingV)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  /// What VoiceOver hears after the name: the status or strength, the count and size, the
  /// numbers, and the action.
  private func rowHint(_ item: Item, status: Status?) -> String {
    var parts = [
      status?.text ?? String(localized: item.row.strength), item.row.languageCountAndSize,
    ]
    if mode == .choose, let numbers = item.numbers {
      if let accuracy = numbers.accuracyText {
        parts.append("\(String(localized: SpeechModelTable.accuracyHeading)): \(accuracy)")
      }
      if let wait = numbers.waitText {
        parts.append("\(String(localized: SpeechModelTable.waitHeading)): \(wait)")
      }
    }
    if case .button(let action) = SpeechModelChoice.trailing(for: item.install, mode: mode) {
      parts.append(String(localized: action.title))
    }
    return parts.joined(separator: ", ")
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
