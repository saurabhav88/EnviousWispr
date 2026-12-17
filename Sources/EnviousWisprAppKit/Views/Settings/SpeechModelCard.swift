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
  /// Change, Choose: opens the list.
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

      if mode == .choose && facts.place == .dictation {
        // #5414: Dictation's own table (founder's pictures, 2026-12-17); EnviousMeet and
        // Remove a model keep the shared list.
        SpeechModelPickTable(
          items: SpeechModelPage.items(facts, mode: mode),
          actions: SpeechModelChoice.Actions(
            use: { press(.use, $0) }, download: { press(.download, $0) },
            pause: { press(.pause, $0) }, resume: { press(.resume, $0) },
            tryAgain: { press(.tryAgain, $0) }, remove: { press(.remove, $0) },
            selectInUse: close,
            removeAModel: canRemove ? enterRemove : nil),
          mapID: { $0.settingsMapID }, times: .wait
        ) {
          tableFooter(footer, note: SpeechModelChoice.Times.wait.note)
        }
      } else {
        SpeechModelChoiceList(
          items: SpeechModelPage.items(facts, mode: mode), mode: mode,
          numbersLanguage: mode == .choose ? SpeechModelPage.numbersLanguage(facts) : nil,
          actions: SpeechModelChoice.Actions(
            use: { press(.use, $0) }, download: { press(.download, $0) },
            pause: { press(.pause, $0) }, resume: { press(.resume, $0) },
            tryAgain: { press(.tryAgain, $0) }, remove: { press(.remove, $0) },
            selectInUse: close,
            removeAModel: canRemove ? enterRemove : nil),
          mapID: facts.place == .meetings ? nil : { $0.settingsMapID },
          times: facts.place == .meetings ? .meeting : .wait
        ) {
          if mode == .choose { footerRow(footer) }
        }
      }
    }
  }

  /// The table's last line: the wait note on the left, what the models take on this Mac and
  /// "Remove a model" on the right, on one line when both fit.
  private func tableFooter(_ footer: SpeechModelPage.Footer, note: LocalizedStringResource)
    -> some View
  {
    VStack(alignment: .leading, spacing: 0) {
      Divider().overlay(Color.stDivider)
      OneLineOrStacked(spacing: DesignSpacing.xxl, lineSpacing: DesignSpacing.sm) {
        Text(note)
          .font(.stHelper)
          .foregroundStyle(Color.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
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
      .padding(.horizontal, SettingsLayout.rowPaddingH)
      .padding(.vertical, SettingsLayout.rowPaddingV)
    }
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

  private func footerRow(_ footer: SpeechModelPage.Footer) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      Divider().overlay(Color.stDivider)
      HStack(spacing: 12) {
        Text(verbatim: footer.text)
          .font(.stRowHelper)
          .foregroundStyle(Color.stTextSecondary)
        Spacer(minLength: 8)
        if footer.offersRemove { removeAModelLink }
      }
      .padding(.horizontal, SettingsLayout.rowPaddingH)
      .padding(.vertical, SettingsLayout.rowPaddingV)
    }
  }
}

/// Two views on one line, the first at the leading edge and the second at the trailing edge,
/// when both fit at their natural widths; else the second goes under the first.
private struct OneLineOrStacked: Layout {
  var spacing: CGFloat
  var lineSpacing: CGFloat

  private func fitsOneLine(_ width: CGFloat?, _ sizes: [CGSize]) -> Bool {
    guard let width else { return true }
    return sizes.map(\.width).reduce(0, +) + spacing * CGFloat(max(sizes.count - 1, 0)) <= width
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let ideal = subviews.map { $0.sizeThatFits(.unspecified) }
    if fitsOneLine(proposal.width, ideal) {
      let width = proposal.width ?? ideal.map(\.width).reduce(spacing, +)
      return CGSize(width: width, height: ideal.map(\.height).max() ?? 0)
    }
    let width = proposal.width ?? 0
    let heights = subviews.map {
      $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
    }
    return CGSize(
      width: width,
      height: heights.reduce(0, +) + lineSpacing * CGFloat(max(heights.count - 1, 0)))
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    let ideal = subviews.map { $0.sizeThatFits(.unspecified) }
    if fitsOneLine(bounds.width, ideal) {
      for (index, subview) in subviews.enumerated() {
        let x = index == 0 ? bounds.minX : bounds.maxX - ideal[index].width
        subview.place(
          at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
          proposal: ProposedViewSize(ideal[index]))
      }
      return
    }
    var y = bounds.minY
    for subview in subviews {
      let proposal = ProposedViewSize(width: bounds.width, height: nil)
      let height = subview.sizeThatFits(proposal).height
      subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: proposal)
      y += height + lineSpacing
    }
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
