import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import SwiftUI

/// #5394: where "Sign in with ChatGPT" stands, as the OpenAI card and its status chip show it.
/// One decision from the saved session and the sign-in under way, so the two never disagree.
enum ChatGPTSetupState: Equatable {
  /// The saved session could not be read, or has not answered yet.
  case unknown
  /// `returning`: the account that signed out is still remembered, so the card also offers another.
  case signIn(revocationUnconfirmed: Bool, returning: Bool)
  case waitingForBrowser
  case finishing
  /// `signedIn`: the account from before is still connected, so the card still offers Sign out.
  case didNotFinish(signedIn: Bool)
  /// `hasModel`: false until the plan's models arrive and one is chosen for this screen.
  case ready(email: String?, hasModel: Bool)
  case planLimit(email: String?)
  case notEligible(email: String?)
  case planUseOff
  case signedOutByServer

  static func resolve(
    session: ChatGPTSessionStatus, phase: ChatGPTSignInCoordinator.Phase,
    revocationUnconfirmed: Bool, hasModel: Bool
  ) -> ChatGPTSetupState {
    switch phase {
    case .waitingForBrowser: return .waitingForBrowser
    case .finishing: return .finishing
    case .failed:
      if case .signedIn = session { return .didNotFinish(signedIn: true) }
      return .didNotFinish(signedIn: false)
    case .idle: break
    }
    switch session {
    case .unknown: return .unknown
    case .signedOut(let account):
      return .signIn(revocationUnconfirmed: revocationUnconfirmed, returning: account != nil)
    case .signedOutByServer: return .signedOutByServer
    case .signedIn(_, false, _): return .planUseOff
    case .signedIn(let email, true, let block):
      switch block {
      case .limitReached: return .planLimit(email: email)
      case .notEligible: return .notEligible(email: email)
      case nil: return .ready(email: email, hasModel: hasModel)
      }
    }
  }

  /// Whether the plan's models are worth showing: an account that can use its plan.
  var showsModels: Bool {
    switch self {
    case .ready, .planLimit: return true
    case .unknown, .signIn, .waitingForBrowser, .finishing, .didNotFinish, .notEligible,
      .planUseOff, .signedOutByServer:
      return false
    }
  }

  /// `selected`: OpenAI is the provider in use. The list names other providers' setup steps in
  /// the neutral tone, because nothing is wrong with a provider nobody chose.
  func chip(selected: Bool) -> ProviderStatus {
    let setup: ProviderStatusTone = selected ? .needsSetup : .unavailable
    func status(_ label: LocalizedStringResource, _ tone: ProviderStatusTone) -> ProviderStatus {
      ProviderStatus(label: String(localized: label), tone: tone)
    }
    switch self {
    case .unknown:
      return ProviderStatus(
        label: String(
          localized: "Could not check",
          comment: "AI Polish provider status chip: the saved API key could not be read."),
        tone: setup)
    case .signIn, .didNotFinish: return status(ChatGPTSignInCopy.chipSignIn, setup)
    case .waitingForBrowser, .finishing: return status(ChatGPTSignInCopy.chipWaiting, setup)
    case .ready(_, hasModel: false):
      return ProviderStatus(label: PolishSetupSurfaceCopy.chooseAModel, tone: setup)
    case .ready:
      return ProviderStatus(
        label: String(localized: "Ready", comment: "AI Polish provider status chip."), tone: .ready)
    case .planLimit: return status(ChatGPTSignInCopy.chipPlanLimit, setup)
    case .notEligible: return status(ChatGPTSignInCopy.chipNotEligible, setup)
    case .planUseOff: return status(ChatGPTSignInCopy.chipPlanUseOff, setup)
    case .signedOutByServer: return status(ChatGPTSignInCopy.chipSignedOut, setup)
    }
  }
}

extension ChatGPTSignInCoordinator {
  /// nil while the OpenAI card is on "API key".
  func setupState(on surface: ProviderSetupSurface) -> ChatGPTSetupState? {
    guard account.planFact != nil else { return nil }
    return .resolve(
      session: account.session, phase: phase, revocationUnconfirmed: revocationUnconfirmed,
      hasModel: account.modelChoice(on: surface) == .chosen)
  }
}

/// The two ways to use OpenAI, side by side; always the card's first row (founder 2026-12-15).
struct OpenAIAuthModeRow: View {
  @Environment(SettingsManager.self) private var settings
  @Environment(ChatGPTSignInCoordinator.self) private var signIn

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      card(.chatGPTPlan, ChatGPTSignInCopy.planOption, ChatGPTSignInCopy.planDetail)
      card(.apiKey, ChatGPTSignInCopy.keyOption, ChatGPTSignInCopy.keyDetail)
    }
    // One height for both cards, the taller card's.
    .fixedSize(horizontal: false, vertical: true)
    .disabled(signIn.isBusy)
    .opacity(signIn.isBusy ? 0.55 : 1)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(Text(ChatGPTSignInCopy.modeTitle))
    .padding(.horizontal, PolishSectionLayout.rowPaddingH)
    .padding(.vertical, PolishSectionLayout.rowPaddingV)
    .settingsMapRegistration(.openAIAuthMode)
  }

  private func card(
    _ mode: OpenAIAuthMode, _ title: LocalizedStringResource, _ detail: LocalizedStringResource
  ) -> some View {
    RadioChoiceCard(
      title: title, detail: detail, isSelected: settings.openAIAuthMode == mode
    ) { settings.openAIAuthMode = mode }
  }
}

/// The approved radio choice card (founder #5394): radio circle, one title, one grey line, the
/// accent fill and border when chosen. The OpenAI switch and Transcribe a File's "No AI polish"
/// row both draw it, so there is one card.
struct RadioChoiceCard: View {
  let title: LocalizedStringResource
  let detail: LocalizedStringResource
  let isSelected: Bool
  let action: () -> Void

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: DesignRadius.lg, style: .continuous)
    Button(action: action) {
      HStack(spacing: 12) {
        Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
          .font(.stBody)
          .imageScale(.large)
          .foregroundStyle(isSelected ? Color.stAccent : Color.stTextTertiary)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(title).font(.stRowLabel).foregroundStyle(Color.stTextPrimary)
          Text(detail).font(.stHelper).foregroundStyle(Color.stTextSecondary)
        }
        .fixedSize(horizontal: false, vertical: true)
      }
      .padding(14)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
      .settingsHoverRow(cornerRadius: DesignRadius.lg)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .settingsArrivalFocusControl()
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    .background(shape.fill(isSelected ? Color.stAccentLight : Color.stInputBg))
    .overlay(
      shape.strokeBorder(
        isSelected ? Color.stAccentSolid : Color.stDivider, lineWidth: isSelected ? 1.5 : 1
      )
      .allowsHitTesting(false))
  }
}

/// What the OpenAI card shows under the switch on "ChatGPT plan": the sign-in, the account, or
/// what stands in the way, each with its one next step.
struct ChatGPTPlanRows: View {
  let state: ChatGPTSetupState
  let surface: ProviderSetupSurface
  /// Opens the text about what is sent; nil where the card has no such text or already shows it.
  let showPrivacyDetails: (() -> Void)?

  @Environment(SettingsManager.self) private var settings
  @Environment(ChatGPTSignInCoordinator.self) private var signIn
  @Environment(AIAvailabilityCoordinator.self) private var aiAvailability
  @Environment(\.openURL) private var openURL

  var body: some View {
    switch state {
    case .unknown: signInRow()
    case .signIn(let revocationUnconfirmed, let returning):
      signInRow(offersAnotherAccount: returning)
      if revocationUnconfirmed {
        notice(ChatGPTSignInCopy.revocationUnconfirmed) {
          button(ChatGPTSignInCopy.openChatGPTSettings, .quiet) {
            openURL(ChatGPTSignInCopy.settingsURL)
          }
        }
      }
    case .waitingForBrowser:
      PolishRow(
        notInSettingsMap: .statusLine, icon: "safari", showsSpinner: true,
        title: String(localized: ChatGPTSignInCopy.finishInBrowser), adaptsTrailing: true
      ) {
        HStack(spacing: 8) {
          button(ChatGPTSignInCopy.openBrowserAgain, .quiet) { signIn.openBrowserAgain() }
          button(ChatGPTSignInCopy.cancel, .quiet) { signIn.cancel() }
        }
      }
    case .finishing:
      PolishRow(
        notInSettingsMap: .statusLine, icon: "safari", showsSpinner: true,
        title: String(localized: ChatGPTSignInCopy.finishing)
      ) { EmptyView() }
    case .didNotFinish(let signedIn):
      notice(ChatGPTSignInCopy.didNotFinish) {
        button(ChatGPTSignInCopy.tryAgain, .filled) { signIn.retry() }
        if signedIn { signOutButton }
      }
    case .ready(let email, _):
      accountRow(email)
      if !settings.chatGPTPlanNoticeAcknowledged {
        notice(ChatGPTSignInCopy.firstUse, systemImage: "info.circle", tint: .stAccent) {
          button(ChatGPTSignInCopy.gotIt, .quiet) { settings.acknowledgeChatGPTPlanNotice() }
        }
      }
    case .planLimit(let email):
      accountRow(email, showsUsage: false)
      notice(ChatGPTSignInCopy.planLimit(on: surface)) {
        button(ChatGPTSignInCopy.manageUsage, .filled) { openURL(ChatGPTSignInCopy.usageURL) }
        button(ChatGPTSignInCopy.tryPlanAgain, .quiet) { Task { await signIn.tryPlanAgain() } }
        // The other two screens show their own engine choices beside this card.
        if surface == .dictation {
          button(ChatGPTSignInCopy.useOnDevice, .quiet) { useOnDevicePolish() }
        }
      }
    case .notEligible(let email):
      notice(verbatim: ChatGPTSignInCopy.notEligible(email)) {
        useAnotherAccountButton(.filled)
        signOutButton
      }
    case .planUseOff:
      notice(ChatGPTSignInCopy.planUseOff) {
        button(ChatGPTSignInCopy.turnOnPlanUse, .filled) { signIn.start(.turnOnPlanUse) }
        signOutButton
      }
    case .signedOutByServer:
      notice(ChatGPTSignInCopy.signedOut) {
        button(ChatGPTSignInCopy.chipSignedOut, .filled) { signIn.start(.signIn) }
        useAnotherAccountButton(.quiet)
      }
    }
  }

  @ViewBuilder
  private func signInRow(offersAnotherAccount: Bool = false) -> some View {
    // One line where everything fits, else the second button goes under the first.
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 14) {
        continueButton
        planLimitsText
        Spacer(minLength: 0)
        if offersAnotherAccount { useAnotherAccountButton(.quiet) }
      }
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 14) {
          continueButton
          planLimitsText
          Spacer(minLength: 0)
        }
        if offersAnotherAccount { useAnotherAccountButton(.quiet) }
      }
    }
    .padding(.horizontal, PolishSectionLayout.rowPaddingH)
    .padding(.bottom, PolishSectionLayout.rowPaddingV)
    PolishRowDivider()
    HStack(spacing: 10) {
      Image(systemName: "checkmark.shield")
        .foregroundStyle(Color.stTextSecondary)
        // The text starts where the WHY USE title under it starts.
        .frame(width: PolishSectionLayout.textIndent - PolishSectionLayout.rowPaddingH - 10)
        .accessibilityHidden(true)
      Text(ChatGPTSignInCopy.audioStays)
        .font(.stRowHelper)
        .foregroundStyle(Color.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 8)
      if let showPrivacyDetails {
        button(ChatGPTSignInCopy.privacyDetails, .quiet, action: showPrivacyDetails)
      }
    }
    .padding(.horizontal, PolishSectionLayout.rowPaddingH)
    .padding(.vertical, PolishSectionLayout.rowPaddingV)
  }

  private var continueButton: some View {
    Button {
      signIn.start(.signIn)
    } label: {
      EnviousButtonLabel(ChatGPTSignInCopy.continueWithChatGPT, size: .large)
    }
    .settingsButton(.filled, size: .large, isEnabled: true)
    .fixedSize()
  }

  private var planLimitsText: some View {
    Text(ChatGPTSignInCopy.planLimits)
      .font(.stRowHelper)
      .foregroundStyle(Color.stTextSecondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  /// `showsUsage`: false where the notice under the row has the same button.
  private func accountRow(_ email: String?, showsUsage: Bool = true) -> some View {
    PolishRow(
      notInSettingsMap: .statusLine, icon: "person.crop.circle",
      title: ChatGPTSignInCopy.signedIn(email), adaptsTrailing: true
    ) {
      HStack(spacing: 8) {
        if showsUsage {
          button(ChatGPTSignInCopy.manageUsage, .quiet) { openURL(ChatGPTSignInCopy.usageURL) }
        }
        signOutButton
      }
    }
  }

  private func useAnotherAccountButton(_ emphasis: EnviousButtonFace.Emphasis) -> some View {
    button(ChatGPTSignInCopy.useAnotherAccount, emphasis) { signIn.start(.useAnotherAccount) }
  }

  private var signOutButton: some View {
    button(ChatGPTSignInCopy.signOut, .quiet) { Task { await signIn.signOut() } }
  }

  private func button(
    _ title: LocalizedStringResource, _ emphasis: EnviousButtonFace.Emphasis,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) { EnviousButtonLabel(title, size: .medium) }
      .settingsButton(emphasis, size: .medium, isEnabled: true)
  }

  private func notice(
    _ text: LocalizedStringResource, systemImage: String = "exclamationmark.triangle",
    tint: Color = .stWarning, @ViewBuilder actions: () -> some View
  ) -> some View {
    notice(
      verbatim: String(localized: text), systemImage: systemImage, tint: tint, actions: actions)
  }

  private func notice(
    verbatim text: String, systemImage: String = "exclamationmark.triangle",
    tint: Color = .stWarning, @ViewBuilder actions: () -> some View
  ) -> some View {
    InsetNotice(verbatim: text, systemImage: systemImage, tint: tint, actions: actions)
      .padding(.horizontal, PolishSectionLayout.rowPaddingH)
      .padding(.vertical, PolishSectionLayout.rowPaddingV)
  }

  /// Apple Intelligence where this Mac has it, else EG-1, whose card offers the download.
  private func useOnDevicePolish() {
    Task {
      if aiAvailability.latestReport == nil {
        await aiAvailability.checkAvailability(trigger: "provider_switch")
      }
      guard settings.llmProvider == .openAI else { return }
      settings.llmProvider =
        aiAvailability.latestReport?.overallStatus == .available ? .appleIntelligence : .egOne
    }
  }
}
