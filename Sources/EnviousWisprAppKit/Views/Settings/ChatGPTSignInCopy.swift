import Foundation

/// #5394: the words of "Sign in with ChatGPT" on the OpenAI card (founder-approved mock v3,
/// 2026-12-14). "Continue with ChatGPT", the first-use notice and "Manage usage" follow OpenAI's
/// own interface guide.
enum ChatGPTSignInCopy {
  static let modeTitle = LocalizedStringResource(
    "ChatGPT plan or API key",
    comment:
      "AI Polish, OpenAI: the two ways to connect, shown under OpenAI's name and spoken as the name of the switch between them. ChatGPT is a product name; keep it."
  )
  static let planOption = LocalizedStringResource(
    "ChatGPT plan",
    comment: "AI Polish, OpenAI: choice card, use the person's ChatGPT subscription.")
  static let planDetail = LocalizedStringResource(
    "Use your Plus or Pro plan.",
    comment: "AI Polish, OpenAI: under the ChatGPT plan choice card. Plus and Pro are ChatGPT plan names.")
  static let keyOption = LocalizedStringResource(
    "API key", comment: "AI Polish, OpenAI: switch option, use the person's own OpenAI API key.")
  static let keyDetail = LocalizedStringResource(
    "Use your own OpenAI API key.", comment: "AI Polish, OpenAI: under the API key choice card.")
  static let usingPlan = LocalizedStringResource(
    "Using ChatGPT plan",
    comment: "AI Polish provider card: the line under OpenAI's name while signed in with ChatGPT.")

  // MARK: - Status chips

  static let chipSignIn = LocalizedStringResource(
    "Sign in to finish setup", comment: "AI Polish provider status chip: no ChatGPT sign-in yet.")
  static let needsSignIn = LocalizedStringResource(
    "Needs sign-in",
    comment: "Transcribe a File, Polish step: the line under OpenAI's name. No ChatGPT sign-in yet.")
  static let chipWaiting = LocalizedStringResource(
    "Waiting for sign-in",
    comment: "AI Polish provider status chip: the ChatGPT sign-in is open in the browser.")
  static let chipPlanLimit = LocalizedStringResource(
    "Plan limit reached",
    comment: "AI Polish provider status chip: the ChatGPT plan has no usage left for now.")
  static let chipNotEligible = LocalizedStringResource(
    "Not available for this account",
    comment: "AI Polish provider status chip: this ChatGPT account cannot be used in the app.")
  static let chipPlanUseOff = LocalizedStringResource(
    "Plan use is off",
    comment:
      "AI Polish provider status chip: signed in, but the person did not allow the app to use the ChatGPT plan."
  )
  static let chipSignedOut = LocalizedStringResource(
    "Sign in again", comment: "AI Polish: ChatGPT signed the person out. Status chip and button.")

  // MARK: - Signing in

  static let continueWithChatGPT = LocalizedStringResource(
    "Continue with ChatGPT",
    comment: "AI Polish: button that starts the ChatGPT sign-in. ChatGPT is a product name; keep it.")
  static let planLimits = LocalizedStringResource(
    "Subject to your plan limits.", comment: "AI Polish: beside the Continue with ChatGPT button.")
  static let audioStays = LocalizedStringResource(
    "Audio stays on this Mac. Only text is sent to OpenAI.",
    comment: "AI Polish: under the Continue with ChatGPT button.")
  static let privacyDetails = LocalizedStringResource(
    "Privacy details", comment: "AI Polish: button that opens the text about what is sent to OpenAI.")
  static let finishInBrowser = LocalizedStringResource(
    "Finish in your browser",
    comment: "AI Polish: the ChatGPT sign-in page is open in the browser.")
  static let finishing = LocalizedStringResource(
    "Finishing sign-in…", comment: "AI Polish: the browser answered; the sign-in is being saved.")
  static let openBrowserAgain = LocalizedStringResource(
    "Open browser again", comment: "AI Polish: button that opens the ChatGPT sign-in page again.")
  static let cancel = LocalizedStringResource(
    "Cancel", comment: "AI Polish: stops waiting for the ChatGPT sign-in.")
  static let didNotFinish = LocalizedStringResource(
    "Sign-in did not finish.", comment: "AI Polish: the ChatGPT sign-in stopped before the end.")
  static let tryAgain = LocalizedStringResource(
    "Try again", comment: "AI Polish: starts the ChatGPT sign-in again.")

  // MARK: - Signed in

  static func signedIn(_ email: String?) -> String {
    guard let email else {
      return String(
        localized: "Signed in", comment: "AI Polish: signed in with ChatGPT, email not known.")
    }
    return String(
      localized: "Signed in as \(email)", comment: "AI Polish: %@ is the ChatGPT account's email.")
  }
  static let signOut = LocalizedStringResource(
    "Sign out", comment: "AI Polish: button that signs out of ChatGPT.")
  static let manageUsage = LocalizedStringResource(
    "Manage usage", comment: "AI Polish: button that opens the usage page on chatgpt.com.")
  static let firstUse = LocalizedStringResource(
    "You're using your ChatGPT plan. Polish counts toward your ChatGPT usage.",
    comment:
      "AI Polish: shown once after the first ChatGPT sign-in. Polish is the text clean-up feature.")
  static let gotIt = LocalizedStringResource(
    "Got it", comment: "AI Polish: closes the one-time note about ChatGPT usage.")

  // MARK: - When the plan cannot be used

  static func planLimit(on surface: ProviderSetupSurface) -> LocalizedStringResource {
    switch surface {
    case .dictation:
      LocalizedStringResource(
        "Plan limit reached. Dictations paste without AI polish.",
        comment: "AI Polish: the ChatGPT plan has no usage left for now.")
    case .fileImport:
      LocalizedStringResource(
        "Plan limit reached. Files are transcribed without AI polish.",
        comment: "Transcribe a File, Polish step: the ChatGPT plan has no usage left for now.")
    case .meetingSummary:
      LocalizedStringResource(
        "Plan limit reached. Summaries are not written.",
        comment: "EnviousMeet, Summaries tab: the ChatGPT plan has no usage left for now.")
    }
  }
  static let tryPlanAgain = LocalizedStringResource(
    "Try plan again",
    comment: "AI Polish: button, use the ChatGPT plan again after its limit was reached.")
  static let useOnDevice = LocalizedStringResource(
    "Use on-device polish",
    comment: "AI Polish: button that switches to a polish model that runs on this Mac.")

  static func notEligible(_ email: String?) -> String {
    guard let email else {
      return String(
        localized: "This account can't use its ChatGPT plan here.",
        comment: "AI Polish: OpenAI does not let this ChatGPT account use its plan in the app.")
    }
    return String(
      localized: "\(email) can't use its ChatGPT plan here.",
      comment:
        "AI Polish: OpenAI does not let this ChatGPT account use its plan in the app. %@ is its email."
    )
  }
  static let useAnotherAccount = LocalizedStringResource(
    "Use another account", comment: "AI Polish: button, sign in with another ChatGPT account.")
  static let planUseOff = LocalizedStringResource(
    "Plan use is off for this account.",
    comment: "AI Polish: signed in, but the person did not allow the app to use the ChatGPT plan.")
  static let turnOnPlanUse = LocalizedStringResource(
    "Turn on plan use",
    comment: "AI Polish: button that asks for permission to use the ChatGPT plan, in the browser.")
  static let signedOut = LocalizedStringResource(
    "You were signed out of ChatGPT.",
    comment: "AI Polish, leave pop-up reason. ChatGPT is a product name; keep it.")
  static let revocationUnconfirmed = LocalizedStringResource(
    "Couldn't confirm sign-out with OpenAI. You can disconnect EnviousWispr in ChatGPT settings.",
    comment:
      "AI Polish: signed out on this Mac, but OpenAI did not confirm it. EnviousWispr and ChatGPT are names; keep them."
  )
  static let openChatGPTSettings = LocalizedStringResource(
    "Open ChatGPT settings", comment: "AI Polish: button that opens the settings on chatgpt.com.")

  // MARK: - Models

  static func modelUnavailable(_ name: String) -> String {
    String(
      localized: "\(name) is not available with your ChatGPT plan. Choose another.",
      comment:
        "AI Polish, under the model menu: the chosen model is not one the ChatGPT plan offers. %@ is a model name; keep it as is."
    )
  }
  static let whyTitle = LocalizedStringResource(
    "Longer recordings, lists and code",
    comment:
      "AI Polish, Why use OpenAI, Gemini and Claude: title of the text about what the provider is good at."
  )
  static let whyUse = LocalizedStringResource(
    "Apple Intelligence cleans up short dictation well. OpenAI is a step up for harder text.",
    comment:
      "AI Polish, Why use OpenAI: what OpenAI is good at, under the title Longer recordings, lists and code."
  )
  static let sentTitle = LocalizedStringResource(
    "Your audio stays on this Mac", comment: "AI Polish, Why use OpenAI: title of the privacy text.")
  static let whatIsSent = LocalizedStringResource(
    "OpenAI gets your transcribed text, the active app name and your custom words. EnviousWispr asks OpenAI not to store them.",
    comment: "AI Polish, Why use OpenAI: what is sent when a ChatGPT plan is used.")
  static let planModelsTitle = LocalizedStringResource(
    "Models in your plan", comment: "AI Polish, Why use OpenAI: title of the text about models.")
  static let missingModels = LocalizedStringResource(
    "The list shows the models your ChatGPT plan offers here. Use an API key for other OpenAI models.",
    comment: "AI Polish, Why use OpenAI: why a model may be missing on a ChatGPT plan.")

  // MARK: - Pages on chatgpt.com

  static let usageURL = URL(string: "https://chatgpt.com/settings/usage")!
  static let settingsURL = URL(string: "https://chatgpt.com/settings")!
}
