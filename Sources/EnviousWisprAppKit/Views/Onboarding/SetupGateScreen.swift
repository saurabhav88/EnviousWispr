import EnviousWisprCore
import SwiftUI

/// Setup's Downloads and Getting ready (#4528 D4a.2, plan M83; mockup `isGate`, one template for
/// both, copy verbatim where the live facts support it). It renders `SetupGate`'s cards from the
/// live `OnboardingDownloadsPresentation`, read in the body so owner progress and the runtime's
/// slow-network and countdown changes redraw it. Every action goes through the coordinator or the
/// flow's own events; nothing here schedules, polls or decides readiness.
struct SetupGateScreen: View {
  let model: SetupScreenModel
  let epoch: Int
  let screen: SetupGate.Screen

  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  @Environment(\.overlayReduceMotionOverride) private var reduceMotionOverride
  private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }

  /// #5456: Downloads drums while it works and says oops on a problem; Getting ready drums,
  /// thinks and waves. A problem on either screen is the Downloads problem routine.
  static func lipsState(_ screen: SetupGate.Screen, problem: SetupGate.Problem?) -> SetupLipsState {
    if problem != nil { return .downloadsProblem }
    switch screen {
    case .downloads: return .downloadsDownloading
    case .gettingReady: return .gettingReady
    }
  }
  /// #4845: the offer visit and pick last announced to VoiceOver (one announcement per appearance).
  @State private var announcedOffer: SetupSkipAheadOffer?

  private var step: OnboardingStep { screen == .downloads ? .downloads : .gettingReady }

  var body: some View {
    let p = model.sources.downloads?() ?? Self.empty(model.state)
    let names = self.names
    let cards = SetupGate.cards(p, screen: screen, names: names)
    let problem = SetupGate.problem(p, screen: screen)
    let offer = self.offer
    // #4845: the Skip ahead card can make Getting ready taller than the window; like Practice,
    // the screen scrolls only when it does not fit, and otherwise fills the height.
    GeometryReader { proxy in
      ScrollView {
        content(p, cards: cards, problem: problem, names: names, offer: offer)
          .frame(maxWidth: .infinity, minHeight: proxy.size.height)
      }
      .scrollBounceBehavior(.basedOnSize)
    }
    .onAppear {
      model.screenMounted(step, epoch: epoch)
      announce(offer)
    }
    .onChange(of: offer) { _, next in announce(next) }
  }

  @ViewBuilder
  private func content(
    _ p: OnboardingDownloadsPresentation, cards: [SetupGate.Card], problem: SetupGate.Problem?,
    names: SetupGate.Names, offer: SetupSkipAheadOffer
  ) -> some View {
    VStack(spacing: 0) {
      SetupLipsView(state: Self.lipsState(screen, problem: problem))
        .padding(.bottom, DesignSpacing.xl)
      Text(verbatim: SetupGate.title(p, screen: screen, names: names))
        .font(.firstRunDisplay)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader)
      Text(
        verbatim: SetupGate.subtitle(
          p, screen: screen, secondsLeft: offer.secondsLeft, names: names))
        .font(.firstRunBody)
        .foregroundStyle(Color.obTextSecondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, DesignSpacing.md)
        .padding(.bottom, DesignSpacing.xxxl - DesignSpacing.xs)
      VStack(spacing: DesignSpacing.md) {
        ForEach(Array(cards.enumerated()), id: \.element.id) { index, card in
          cardView(card)
            .modifier(SetupRise(delay: 0.05 + Double(index) * 0.08, reduceMotion: reduceMotion))
        }
        // #4845: right under the model cards, so the offer's buttons are in view without
        // scrolling; the permission rows and shared controls follow.
        skipAheadOffer(offer)
        if screen == .gettingReady {
          ForEach(SetupGate.permissionRows(p)) { row in permissionRow(row) }
        }
        sharedControls(p)
      }
      Spacer(minLength: 0)
      footer(p)
    }
    .padding(.top, DesignSpacing.xs)
  }

  // MARK: Skip ahead (#4845 D-B, D-C)

  private var offer: SetupSkipAheadOffer {
    guard screen == .gettingReady, let source = model.sources.skipAhead else { return .hidden }
    return source.offer()
  }

  /// The card, or the one line after Keep waiting. Both act for the visit and the pick this view
  /// showed; the runtime and coordinator refuse a press that no longer matches.
  @ViewBuilder
  private func skipAheadOffer(_ offer: SetupSkipAheadOffer) -> some View {
    if let pick = offer.pick, let source = model.sources.skipAhead {
      switch offer.form {
      case .hidden:
        EmptyView()
      case .card:
        VStack(alignment: .leading, spacing: DesignSpacing.md) {
          HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.md) {
            Image(systemName: "clock")
              .foregroundStyle(Color.obAccent)
              .accessibilityHidden(true)
            Text(verbatim: SetupGate.offerTitle)
              .font(.firstRunLabel)
              .fixedSize(horizontal: false, vertical: true)
          }
          Text(verbatim: SetupGate.offerBody)
            .font(.firstRunCaption)
            .foregroundStyle(Color.obTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
          HStack(spacing: DesignSpacing.md) {
            // VoiceOver: a full-sentence label each, so a button says what it does on its own.
            Button(SetupGate.skipAhead) { source.skip(offer.visit, pick) }
              .buttonStyle(SetupSmallButtonStyle())
              .accessibilityLabel(Text(verbatim: SetupGate.skipAheadLabel))
            Button(SetupGate.keepWaiting) { source.keepWaiting(offer.visit, pick) }
              .buttonStyle(SetupSmallButtonStyle(quiet: true))
              .accessibilityLabel(Text(verbatim: SetupGate.keepWaitingLabel))
          }
        }
        .padding(DesignSpacing.xxl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          RoundedRectangle(cornerRadius: DesignRadius.xxl, style: .continuous)
            .fill(Color.firstRunAccentSoft)
        )
        .overlay(
          RoundedRectangle(cornerRadius: DesignRadius.xxl, style: .continuous)
            .strokeBorder(Color.obAccent, lineWidth: 1.5)
            .allowsHitTesting(false)
        )
        .accessibilityElement(children: .contain)
        .modifier(SetupRise(delay: 0, reduceMotion: reduceMotion))
      case .line:
        Button { source.skip(offer.visit, pick) } label: {
          Text(SetupGate.ratherNotWait)
            .font(.firstRunCaption)
            .foregroundStyle(Color.obTextSecondary)
            .frame(minHeight: SetupMetrics.linksHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: SetupGate.ratherNotWaitLabel))
        .accessibilityHint(Text(verbatim: SetupGate.offerBody))
      }
    }
  }

  /// VoiceOver hears each appearance of the offer once (the header has no live region): the card,
  /// or the one line when it is what returns after eligibility was lost and regained. Keep waiting
  /// turning the card into the line is the person's own action and is not announced.
  private func announce(_ offer: SetupSkipAheadOffer) {
    guard offer.form != .hidden, offer.pick != nil else {
      announcedOffer = nil
      return
    }
    if let announced = announcedOffer, announced.visit == offer.visit, announced.pick == offer.pick {
      return
    }
    announcedOffer = offer
    let message =
      offer.form == .card
      ? SetupGate.offerTitle + " " + SetupGate.offerBody : SetupGate.ratherNotWaitLabel
    AccessibilityNotification.Announcement(message).post()
  }

  // MARK: Names and sizes from the owners

  private var names: SetupGate.Names {
    let sources = model.sources
    let parakeet = sources.parakeetModelName?() ?? EngineChoicePresentation.parakeetModelName
    return SetupGate.Names(
      speech: { SetupSpeech.name($0, parakeetModel: parakeet) },
      speechBytes: { SetupSpeech.downloadBytes($0, parakeetModel: parakeet) },
      polish: { SetupPolish.name($0) },
      polishBytes: { SetupPolish.downloadBytes($0, sources: sources) },
      cloudProvider: model.state.choices.cloudProvider?.displayName)
  }

  /// No live source (render fixtures): the flow state alone, every owner fact unknown.
  static func empty(_ state: OnboardingFlowState) -> OnboardingDownloadsPresentation {
    OnboardingDownloadsPresentation.make(
      state: state, block: nil, warmFailed: false, queuedPolish: nil, isNetworkSlow: false,
      isCountingDown: false, speechPhase: { _ in .unknown }, polishPhase: { _ in nil },
      downloadsFinished: false)
  }

  // MARK: Cards

  private func cardView(_ card: SetupGate.Card) -> some View {
    VStack(alignment: .leading, spacing: DesignSpacing.md) {
      HStack(spacing: DesignSpacing.xl) {
        statusBadge(card.tone)
        VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
          Text(verbatim: card.eyebrow.uppercased())
            .font(.firstRunEyebrow).tracking(0.8)
            .foregroundStyle(Color.firstRunTextTertiary)
          Text(verbatim: card.name).font(.firstRunTitle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        if let percent = card.percent {
          Text(verbatim: "\(percent)%").font(.firstRunLabel).foregroundStyle(Color.obAccent)
        }
      }
      if card.showsBar {
        SetupProgressBar(
          fraction: card.indeterminate ? nil : card.fraction, isError: card.tone == .error,
          label: card.name, reduceMotion: reduceMotion)
      }
      HStack(spacing: DesignSpacing.xl) {
        Text(verbatim: card.status)
          .font(.firstRunCaption)
          .foregroundStyle(statusColor(card.tone))
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
        if let action = card.action, let title = card.actionTitle {
          Button(title) { perform(action) }
            .buttonStyle(SetupSmallButtonStyle())
        }
      }
      .frame(minHeight: SetupMetrics.cardStatusRow)
    }
    .padding(DesignSpacing.xxl)
    .frame(maxWidth: .infinity)
    .background(
      RoundedRectangle(cornerRadius: DesignRadius.xxl, style: .continuous).fill(Color.obSurface)
    )
    .accessibilityElement(children: .contain)
  }

  private func statusBadge(_ tone: SetupGate.Tone) -> some View {
    Group {
      switch tone {
      case .done: SetupCheckBadge().modifier(SetupPop(delay: 0, reduceMotion: reduceMotion))
      case .error:
        Image(systemName: "exclamationmark.circle.fill")
          .resizable()
          .symbolRenderingMode(.palette)
          .foregroundStyle(Color.firstRunErrorText, Color.obErrorSoft)
      case .working: SetupSpinner(reduceMotion: reduceMotion, diameter: SetupMetrics.gateSpinner)
      case .pending:
        Circle().strokeBorder(Color.firstRunTextTertiary.opacity(0.6), lineWidth: 1.8)
      }
    }
    .frame(width: SetupMetrics.check, height: SetupMetrics.check)
    .accessibilityHidden(true)
  }

  private func statusColor(_ tone: SetupGate.Tone) -> Color {
    switch tone {
    case .error: .firstRunErrorText
    case .done: .firstRunSuccessText
    case .pending, .working: .obTextSecondary
    }
  }

  private func permissionRow(_ row: SetupGate.PermissionRow) -> some View {
    HStack(spacing: DesignSpacing.xl) {
      statusBadge(row.done ? .done : .pending)
      VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
        Text(verbatim: row.title).font(.firstRunLabel)
        Text(verbatim: row.status)
          .font(.firstRunCaption)
          .foregroundStyle(row.done ? Color.firstRunSuccessText : Color.obTextSecondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.vertical, DesignSpacing.xl)
    .padding(.horizontal, DesignSpacing.xxl)
    .background(
      RoundedRectangle(cornerRadius: DesignRadius.xl, style: .continuous).fill(Color.obSurface)
    )
    .accessibilityElement(children: .combine)
  }

  /// Both downloads at once: a shared row, labelled for both, never inside one card.
  @ViewBuilder
  private func sharedControls(_ p: OnboardingDownloadsPresentation) -> some View {
    let controls = SetupGate.sharedControls(p, screen: screen)
    if !controls.isEmpty {
      HStack(spacing: DesignSpacing.md) {
        Spacer(minLength: 0)
        ForEach(controls, id: \.self) { control in
          switch control {
          case .retryDownloads:
            Button(
              SetupGate.problem(p, screen: screen).map(Self.isDisk) == true
                ? "Try again" : "Resume downloads"
            ) {
              model.sources.downloadActions.retryDownloads()
            }
            .buttonStyle(SetupSmallButtonStyle())
          case .cancelDownloads:
            SetupLinkButton(title: "Cancel downloads", quiet: true) {
              model.sources.downloadActions.cancelDownloads()
            }
          }
        }
      }
    }
  }

  private func offersAnotherSpeechModel(_ p: OnboardingDownloadsPresentation) -> Bool {
    guard let fits = model.sources.speechFitsOnDisk else { return false }
    return SetupGate.offersAnotherSpeechModel(
      p, models: SetupSpeech.models,
      language: model.state.choices.languageMode, fits: fits)
  }

  private static func isDisk(_ problem: SetupGate.Problem) -> Bool {
    if case .disk = problem { return true }
    return false
  }

  // MARK: Footer

  @ViewBuilder
  private func footer(_ p: OnboardingDownloadsPresentation) -> some View {
    if screen == .downloads {
      SetupFooter(
        title: model.state.downloadsReturn == nil ? "Continue setup" : "Return to setup",
        action: { send(.next) }
      ) {
        if offersAnotherSpeechModel(p) {
          // #5414: after a full disk, Compare with only the models that fit.
          SetupLinkButton(title: "Choose another speech model") { send(.chooseAnotherSpeech) }
        } else if SetupGate.problem(p, screen: .downloads) != nil {
          SetupLinkButton(title: "Change speech model", quiet: true) { send(.changeSpeech) }
          SetupLinkButton(title: "Change AI polish", quiet: true) { send(.changePolish) }
        } else {
          Text(verbatim: SetupGate.note(p))
            .font(.firstRunCaption)
            .foregroundStyle(Color.obTextSecondary)
        }
      }
    } else {
      let actions = SetupGate.recoveryActions(p)
      if !actions.isEmpty {
        VStack(spacing: DesignSpacing.xxs) {
          ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
            SetupLinkButton(title: action.title, quiet: true) { send(action.event) }
          }
        }
      }
      SetupFooter(
        title: "Try your first dictation", isEnabled: model.state.isReadyForPractice,
        action: { send(.next) }
      ) {
        if actions.isEmpty, let close = model.sources.closeSetup {
          SetupLinkButton(
            title: SetupGate.problem(p, screen: screen) == nil
              ? "Close setup. Downloads continue in the menu bar."
              : "Close setup. Retry any time from the menu bar.",
            quiet: true, action: close)
        }
      }
    }
  }

  // MARK: Actions

  private func perform(_ action: SetupGate.CardAction) {
    switch action {
    case .retryWarmup: model.sources.downloadActions.retryWarmup()
    case .retryPolish: model.sources.downloadActions.retryPolish()
    case .turnPolishOn: send(.turnPolishOn)
    case .changePolish: send(.changePolish)
    case .retryDownloads: model.sources.downloadActions.retryDownloads()
    }
  }

  private func send(_ event: OnboardingEvent) {
    guard model.state.step == step, model.routeEpoch == epoch else { return }
    model.send(event)
  }
}

/// The card's small button (mockup `[data-ui="btn-sm"]`): 32 high, 10 corners, accent.
struct SetupSmallButtonStyle: ButtonStyle {
  /// #4845: the secondary variant (mockup `[data-quiet="1"]`): no fill, an outline.
  var quiet = false
  @Environment(\.isEnabled) private var isEnabled
  @State private var hovering = false
  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  @Environment(\.overlayReduceMotionOverride) private var reduceMotionOverride

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.firstRunLabel)
      .foregroundStyle(quiet ? Color.obTextSecondary : Color.firstRunOnAccent)
      .padding(.horizontal, DesignSpacing.xl)
      .frame(height: SetupMetrics.linksHeight)
      .background(
        RoundedRectangle(cornerRadius: DesignRadius.lg, style: .continuous)
          .fill(fill(pressed: hovering || configuration.isPressed))
      )
      .overlay {
        if quiet {
          RoundedRectangle(cornerRadius: DesignRadius.lg, style: .continuous)
            .strokeBorder(Color.firstRunTextTertiary, lineWidth: 1)
            .allowsHitTesting(false)
        }
      }
      .opacity(isEnabled ? 1 : 0.55)
      .contentShape(RoundedRectangle(cornerRadius: DesignRadius.lg, style: .continuous))
      .onHover { hovering = $0 }
      .animation(
        (reduceMotionOverride ?? systemReduceMotion) ? nil : SettingsHover.animation,
        value: hovering)
  }

  private func fill(pressed: Bool) -> Color {
    if quiet { return pressed ? Color.obSurface : .clear }
    return pressed ? Color.firstRunSmallButtonHover : Color.obAccent
  }
}
