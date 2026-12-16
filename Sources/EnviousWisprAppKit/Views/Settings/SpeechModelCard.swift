import EnviousWisprCore
import SwiftUI

/// #5414: the Speech model card on Dictation Settings: closed (the model in use, or none, with
/// Change or Choose and the "next" line) or open (the model list, or Remove a model). It draws
/// `SpeechModelPage` values only and runs the closures it is given; it reads no settings, no
/// library and no delivery state, so a test renders every state.
struct SpeechModelCard: View {
  enum Shown: Equatable {
    case closed
    case open(SpeechModelChoice.Mode)
  }

  let facts: SpeechModelPage.Facts
  let shown: Shown
  /// Removal refusals and failures, already in words.
  var notices: [String] = []
  /// Change, Choose: opens the list.
  let open: () -> Void
  /// Close, Back, Escape, a press on the row in use.
  let close: () -> Void
  let enterRemove: () -> Void
  let press: (SpeechModelChoice.Action, SpeechModelID) -> Void

  var body: some View {
    BrandedSection {
      switch shown {
      case .closed: closed
      case .open(let mode): list(mode)
      }
    } footer: {
      EmptyView()
    }
    .settingsMapRegistration(.transcriptionEngine)
  }

  // MARK: - Closed

  private var closed: some View {
    let card = SpeechModelPage.card(facts)
    return VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .center, spacing: 12) {
        SettingsRowIcon(systemName: card.icon)
          .opacity(card.model == nil ? 0.5 : 1)
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: card.title).settingsRowLabel()
          Text(verbatim: card.line)
            .font(.stRowHelper)
            .foregroundStyle(card.lineTone == .warning ? Color.stWarning : Color.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
          if let warning = card.warning {
            Text(verbatim: warning)
              .font(.stRowHelper)
              .foregroundStyle(Color.stWarning)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        Spacer(minLength: 8)
        if card.model != nil { inUseMark }
        Button(action: open) {
          EnviousButtonLabel(verbatim: card.button)
        }
        .settingsButton(card.model == nil ? .filled : .outlined, isEnabled: true)
        .settingsArrivalFocusControl()
        .settingsMapRegistration(.transcriptionEngineChange)
      }
      if let next = SpeechModelPage.nextLine(facts) { nextLine(next) }
      noticeLines
    }
    .padding(.horizontal, SettingsLayout.rowPaddingH)
    .padding(.vertical, SettingsLayout.rowPaddingV)
  }

  private var inUseMark: some View {
    Label {
      Text(SpeechModelChoice.inUseText)
    } icon: {
      Image(systemName: "checkmark")
    }
    .font(.stHelper)
    .foregroundStyle(Color.stSuccess)
    .fixedSize()
  }

  private func nextLine(_ next: SpeechModelPage.NextLine) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(verbatim: next.text)
        .font(.stRowHelper)
        .foregroundStyle(next.warning == nil ? Color.stTextSecondary : Color.stWarning)
        .fixedSize(horizontal: false, vertical: true)
      if let percent = next.progress {
        ProgressView(value: Double(percent), total: 100)
          .progressViewStyle(.linear)
          .tint(Color.stAccent)
      }
    }
  }

  @ViewBuilder private var noticeLines: some View {
    ForEach(notices, id: \.self) { notice in
      Text(verbatim: notice)
        .font(.stRowHelper)
        .foregroundStyle(Color.stWarning)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  // MARK: - Open

  private func list(_ mode: SpeechModelChoice.Mode) -> some View {
    let top = SpeechModelPage.listTop(facts, mode: mode)
    let footer = SpeechModelPage.footer(facts)
    let anyReady = facts.rows.contains { facts.install($0.model) == .ready }
    return VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .top, spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: top.title).settingsRowLabel()
          Text(verbatim: top.subtitle)
            .font(.stRowHelper)
            .foregroundStyle(top.subtitleTone == .warning ? Color.stWarning : Color.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
          noticeLines
        }
        Spacer(minLength: 8)
        Button(action: close) {
          EnviousButtonLabel(verbatim: top.button)
        }
        .settingsButton(.outlined, isEnabled: true)
        .settingsArrivalFocusControl()
        .settingsMapRegistration(.transcriptionEngineKeepCurrent)
        // Escape: the open list closes, Remove a model goes back (a dialog takes it first).
        .keyboardShortcut(.cancelAction)
      }
      .padding(.horizontal, SettingsLayout.rowPaddingH)
      .padding(.vertical, SettingsLayout.rowPaddingV)

      SpeechModelChoiceList(
        items: SpeechModelPage.items(facts, mode: mode), mode: mode,
        numbersLanguage: mode == .choose ? SpeechModelPage.numbersLanguage(facts) : nil,
        actions: SpeechModelChoice.Actions(
          use: { press(.use, $0) }, download: { press(.download, $0) },
          pause: { press(.pause, $0) }, resume: { press(.resume, $0) },
          tryAgain: { press(.tryAgain, $0) }, remove: { press(.remove, $0) },
          selectInUse: close,
          removeAModel: anyReady ? enterRemove : nil),
        mapID: { $0.settingsMapID }
      ) {
        if mode == .choose { footerRow(footer) }
      }
    }
  }

  private func footerRow(_ footer: SpeechModelPage.Footer) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      Divider().overlay(Color.stDivider)
      HStack(spacing: 12) {
        Text(verbatim: footer.text)
          .font(.stRowHelper)
          .foregroundStyle(Color.stTextSecondary)
        Spacer(minLength: 8)
        if footer.offersRemove {
          Button(action: enterRemove) {
            Text(SpeechModelChoice.removeAModelText)
              .font(.stRowHelper)
              .foregroundStyle(Color.stAccent)
              .settingsHoverQuiet()
          }
          .buttonStyle(.plain)
          .settingsArrivalFocusControl()
          .settingsMapRegistration(.transcriptionEngineRemoveModel)
        }
      }
      .padding(.horizontal, SettingsLayout.rowPaddingH)
      .padding(.vertical, SettingsLayout.rowPaddingV)
    }
  }
}
