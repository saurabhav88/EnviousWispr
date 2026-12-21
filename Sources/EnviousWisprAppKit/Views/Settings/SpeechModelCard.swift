import EnviousWisprCore
import SwiftUI

/// #5414: the speech model card of Dictation Settings and of EnviousMeet's After the call: closed
/// (the model in use, or none, with Change or Choose and the "next" line) or open (the model list,
/// or Remove a model). It draws `SpeechModelPage` values only and runs the closures it is given;
/// it reads no settings, no library and no delivery state, so a test renders every state.
struct SpeechModelCard: View {
  enum Shown: Equatable {
    case closed
    case open(SpeechModelChoice.Mode)
  }

  /// A line at the bottom of the closed card with its one button.
  struct Note {
    let text: String
    let button: LocalizedStringResource
    let action: () -> Void
  }

  let facts: SpeechModelPage.Facts
  let shown: Shown
  /// Removal refusals and failures, already in words.
  var notices: [String] = []
  /// Change, Choose or a click anywhere on the closed card: opens the list.
  let open: () -> Void
  /// Close, Back, Escape, a press on the row in use.
  let close: () -> Void
  let enterRemove: () -> Void
  let press: (SpeechModelChoice.Action, SpeechModelID) -> Void
  var note: Note? = nil

  var body: some View {
    BrandedSection {
      switch shown {
      case .closed: closed
      case .open(let mode): list(mode)
      }
    } footer: {
      EmptyView()
    }
    .modifier(ClosedCardTarget(isClosed: shown == .closed, open: open))
    .modifier(CardRegistration(part: .card, place: facts.place))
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
        .modifier(CardRegistration(part: .change, place: facts.place))
      }
      if let next = SpeechModelPage.nextLine(facts) { nextLine(next) }
      noticeLines
      if let note { noteLine(note) }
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

  private func noteLine(_ note: Note) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(verbatim: note.text)
        .font(.stRowHelper)
        .foregroundStyle(Color.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
      Button(action: note.action) {
        EnviousButtonLabel(note.button, size: .medium)
      }
      .settingsButton(.quiet, shape: .roundedRect, size: .medium, isEnabled: true)
      .settingsArrivalWithoutInheritedPlace()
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
    let canRemove = SpeechModelPage.canRemove(facts)
    return VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .top, spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: top.title).settingsRowLabel()
          Text(verbatim: top.subtitle)
            .font(.stRowHelper)
            .foregroundStyle(top.subtitleTone == .warning ? Color.stWarning : Color.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
          if let coverage = top.coverage {
            Text(verbatim: coverage)
              .font(.stRowHelper)
              .foregroundStyle(Color.stTextSecondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          noticeLines
        }
        Spacer(minLength: 8)
        Button(action: close) {
          EnviousButtonLabel(verbatim: top.button)
        }
        .settingsButton(.outlined, isEnabled: true)
        .settingsArrivalFocusControl()
        .modifier(CardRegistration(part: .close, place: facts.place))
        // Escape: the open list closes, Remove a model goes back (a dialog takes it first).
        .keyboardShortcut(.cancelAction)
      }
      .padding(.horizontal, SettingsLayout.rowPaddingH)
      .padding(.vertical, SettingsLayout.rowPaddingV)

      SpeechModelPickTable(
        items: SpeechModelPage.items(facts, mode: mode), mode: mode,
        actions: SpeechModelChoice.Actions(
          use: { press(.use, $0) }, download: { press(.download, $0) },
          pause: { press(.pause, $0) }, resume: { press(.resume, $0) },
          tryAgain: { press(.tryAgain, $0) }, remove: { press(.remove, $0) },
          removeLeftovers: { press(.removeLeftovers, $0) },
          selectInUse: close,
          removeAModel: canRemove ? enterRemove : nil),
        mapID: facts.place == .meetings ? nil : { $0.settingsMapID },
        time: SpeechModelPage.time(facts)
      ) {
        usedOnThisMac(footer)
      }
    }
  }

  /// The right of the line under the table: what the models take on this Mac and "Remove a
  /// model".
  private func usedOnThisMac(_ footer: SpeechModelPage.Footer) -> some View {
    HStack(spacing: DesignSpacing.xl) {
      Text(verbatim: footer.text)
        .font(.stHelper)
        .foregroundStyle(Color.stTextSecondary)
      if footer.offersRemove {
        Rectangle().fill(Color.stDivider).frame(width: 1, height: 14)
          .accessibilityHidden(true)
        removeAModelLink
      }
    }
    .fixedSize()
  }

  private var removeAModelLink: some View {
    Button(action: enterRemove) {
      Text(SpeechModelChoice.removeAModelText)
        .font(.stRowHelper)
        .foregroundStyle(Color.stAccent)
        .settingsHoverQuiet()
    }
    .buttonStyle(.plain)
    .settingsArrivalFocusControl()
    .modifier(CardRegistration(part: .removeAModel, place: facts.place))
  }
}

/// #5414: how a page that hosts the card scrolls when it opens, closes or changes mode, the same
/// on Dictation Settings and EnviousMeet (`SpeechModelPage.pageScroll`). The page marks its
/// section (heading, note and card) and its heading with these ids.
@MainActor
enum SpeechModelCardScroll {
  static func apply(
    _ scroll: SpeechModelPage.PageScroll, reader: ScrollViewProxy?, sectionID: String,
    headingID: String, reduceMotion: Bool
  ) {
    guard let reader else { return }
    // A nil anchor scrolls the least amount that shows the view, so nothing moves when it is
    // already in view. Opening from the card never scrolls: an anchored scroll here pulled the
    // heading out of view and slid the rows under the pointer (#5414 design review).
    switch scroll {
    case .stay:
      break
    case .revealHeading:
      // Not animated: the rows are pressable as soon as they show.
      reader.scrollTo(headingID, anchor: nil)
    case .revealSection:
      if reduceMotion {
        reader.scrollTo(sectionID, anchor: nil)
      } else {
        withAnimation(.easeInOut(duration: 0.2)) {
          reader.scrollTo(sectionID, anchor: nil)
        }
      }
    }
  }
}

/// Closed, a click anywhere on the card opens the list (founder 2026-12-17: "the whole button is
/// clickable ... That's how we do it for the ai polish button"). The pattern is
/// `SettingsSummaryCard`'s, itself taken from the AI Polish card: the card hover (accent border,
/// faint tint) and a tap on the whole card. Change or Choose stays the one real control, so the
/// keyboard, VoiceOver and a Settings search still land on it, and its own click wins over this
/// tap: one press opens the list once. The note's button wins the same way. Open, only the list's
/// own controls respond; Close stays the way out, so a click in the list never closes it.
private struct ClosedCardTarget: ViewModifier {
  let isClosed: Bool
  let open: () -> Void

  func body(content: Content) -> some View {
    content
      // Applied to the whole section, above its border, so the hover border shows, and the
      // hover covers exactly the area the tap answers.
      .settingsHoverCard(cornerRadius: SettingsLayout.sectionRadius, isEnabled: isClosed)
      .contentShape(RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
      .gesture(TapGesture().onEnded { open() }, including: isClosed ? .all : .subviews)
  }
}

/// The Settings Map places of the card. On EnviousMeet a search lands on the card or its Change;
/// the list's own controls are places on Dictation Settings only.
private struct CardRegistration: ViewModifier {
  enum Part { case card, change, close, removeAModel }

  let part: Part
  let place: SpeechModelPage.Place

  func body(content: Content) -> some View {
    switch (place, part) {
    case (.dictation, .card): content.settingsMapRegistration(.transcriptionEngine)
    case (.dictation, .change): content.settingsMapRegistration(.transcriptionEngineChange)
    case (.dictation, .close): content.settingsMapRegistration(.transcriptionEngineKeepCurrent)
    case (.dictation, .removeAModel):
      content.settingsMapRegistration(.transcriptionEngineRemoveModel)
    case (.meetings, .card): content.settingsMapRegistration(.meetingTranscriptEngine)
    case (.meetings, .change): content.settingsMapRegistration(.meetingTranscriptEngineChange)
    case (.meetings, .close), (.meetings, .removeAModel): content
    }
  }
}

extension View {
  /// The card's two boxes, the same on both pages: "{M} does not know {Lang}" and "Remove {M}?".
  /// `run` acts on the step a button stands for.
  func speechModelDialog(
    _ dialog: Binding<SpeechModelPage.Dialog?>, facts: @escaping () -> SpeechModelPage.Facts,
    run: @escaping (SpeechModelPage.Step) -> Void
  ) -> some View {
    confirmationDialog(
      Text(verbatim: dialog.wrappedValue?.title ?? ""),
      isPresented: Binding(
        get: { dialog.wrappedValue != nil }, set: { if !$0 { dialog.wrappedValue = nil } }),
      titleVisibility: .visible, presenting: dialog.wrappedValue
    ) { shown in
      switch shown {
      case .language(let box):
        Button {
          dialog.wrappedValue = nil
          run(SpeechModelPage.acceptAnyway(box.model, facts()))
        } label: {
          Text(verbatim: box.accept)
        }
        if let other = box.keepUses {
          Button {
            dialog.wrappedValue = nil
            run(.use(other))
          } label: {
            Text(verbatim: box.keep)
          }
          Button(role: .cancel) {
            dialog.wrappedValue = nil
          } label: {
            Text(verbatim: SpeechModelPage.Copy.cancel)
          }
        } else {
          Button(role: .cancel) {
            dialog.wrappedValue = nil
          } label: {
            Text(verbatim: box.keep)
          }
        }
      case .remove(let box):
        Button(role: .destructive) {
          dialog.wrappedValue = nil
          run(.remove(box.model))
        } label: {
          Text(SpeechModelPage.Copy.removeButton)
        }
        Button(role: .cancel) {
          dialog.wrappedValue = nil
        } label: {
          Text(verbatim: SpeechModelPage.Copy.cancel)
        }
      }
    } message: { shown in
      Text(verbatim: shown.message)
    }
  }
}
