import AppKit
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprServices
import SwiftUI

// MARK: - Provider status (one authority for the card and the dropdown)
//
// #1286 introduced one summary mapping so the page never carried a sixth ad-hoc status
// switch. #3385 (founder's Claude Design, 2026-10-03) shows a status on the provider card AND
// on every row of the provider dropdown, so the same mapping now answers for providers that
// are not selected too. That is where most of the honesty lives: only the SELECTED local
// engine is health-probed (`ProviderSetupLifecycle`), the key-validation coordinator holds ONE
// provider's verdict (`LLMModelDiscoveryCoordinator.stateProvider`), and the Ollama status
// watch runs only while Ollama is on screen. Every word below is one the app can stand behind
// for the provider and context it is shown in.

// The facts it reads are `PolishSetupFacts` (PolishSetupFacts.swift), shared with the import
// gate and the setup warnings so the three can disagree on policy but never on facts (#3438).

/// Where a status is shown. `selected` is the provider the surface has chosen;
/// `healthApplies` is true only where the engine's live health is actually probed (the chosen
/// engine on the AI Polish page, never on Transcribe a File, which may not start the server).
struct ProviderStatusContext: Equatable {
  let selected: Bool
  let healthApplies: Bool
  /// #5394: the ChatGPT sign-in while OpenAI is on "ChatGPT plan"; nil on "API key".
  var chatGPT: ChatGPTSetupState? = nil
}

/// The one place provider -> (label, tone) is decided. Pure, so `ProviderStatusMappingTests`
/// can walk every state for a selected and an unselected provider. Switches on the provider
/// FIRST and reads only that provider's own state (no cross-provider leak, Codex r2 of #1286).
/// nil means "say nothing": a stale or never-observed state is not shown as if it were current.
enum ProviderStatusMapping {
  static func status(
    for provider: LLMProvider, context: ProviderStatusContext, facts: PolishSetupFacts
  ) -> ProviderStatus? {
    switch provider {
    case .egOne:
      return local(
        install: facts.egOneInstall, health: facts.egOneHealth,
        healthApplies: context.selected && context.healthApplies)
    case .egM:
      return local(install: facts.egMInstall, health: .green, healthApplies: false)
    case .s1Mini:
      return local(
        install: facts.s1MiniInstall, health: facts.s1MiniHealth,
        healthApplies: context.selected && context.healthApplies)
    case .appleIntelligence:
      return apple(
        facts.appleStatus, isChecking: context.selected && facts.appleIsChecking)
    case .ollama:
      return ollama(facts.ollamaSetup, selected: context.selected)
    case .openAI, .gemini, .claude:
      if provider == .openAI, let chatGPT = context.chatGPT {
        return chatGPT.chip(selected: context.selected)
      }
      return cloud(provider, selected: context.selected, facts: facts)
    case .none:
      return ProviderStatus(
        label: String(
          localized: "Off", comment: "AI Polish provider status chip: AI Polish is off."),
        tone: .unavailable)
    }
  }

  // A bundled-server engine. Install state is a stable fact for any row. Health is added
  // only where it was probed: an unselected engine sits at its default not-running reading,
  // which would label every installed engine "Not working".
  private static func local(
    install: EGOneInstallState, health: EGOneHealth, healthApplies: Bool
  ) -> ProviderStatus {
    switch install {
    case .notInstalled:
      return ProviderStatus(
        label: String(localized: "Not installed", comment: "AI Polish provider status chip."),
        tone: .unavailable)
    // #2109: an interrupted first install. The user chose to stop and their progress is kept,
    // so this is a setup state, never an error.
    case .paused:
      return ProviderStatus(
        label: String(localized: "Download paused", comment: "AI Polish provider status chip."),
        tone: .needsSetup)
    // A working older model is on disk but the pinned one is not, so cleanup is genuinely
    // off. The chip agrees with the detailed row rather than reassuring.
    case .updatePaused:
      return ProviderStatus(
        label: String(localized: "Update paused", comment: "AI Polish provider status chip."),
        tone: .error)
    // When the detailed row says "Upgrading to EG-1 V1.2", a chip reading "Downloading"
    // describes a different event beside it.
    case .downloading(_, let upgrade):
      return ProviderStatus(
        label: upgrade == nil
          ? String(localized: "Downloading", comment: "AI Polish provider status chip.")
          : String(localized: "Upgrading", comment: "AI Polish provider status chip."),
        tone: .needsSetup)
    case .verifying:
      return ProviderStatus(
        label: String(localized: "Verifying", comment: "AI Polish provider status chip."),
        tone: .needsSetup)
    case .failed:
      return ProviderStatus(
        label: String(localized: "Needs attention", comment: "AI Polish provider status chip."),
        tone: .error)
    case .installed:
      let installed = ProviderStatus(
        label: String(localized: "Installed", comment: "AI Polish provider status chip."),
        tone: .ready)
      guard healthApplies else { return installed }
      switch health {
      case .green: return installed
      // #3988, #5537: yellow states that are not a start in progress get their own word.
      case .yellow(reason: "stopped_outside"), .yellow(reason: "paused_for_memory"):
        return ProviderStatus(
          label: String(localized: "Stopped", comment: "AI Polish provider status chip."),
          tone: .needsSetup)
      case .yellow(reason: "ready_unchecked"):
        return ProviderStatus(
          label: String(localized: "Ready", comment: "AI Polish provider status chip."),
          tone: .needsSetup)
      case .yellow:
        return ProviderStatus(
          label: String(localized: "Starting", comment: "AI Polish provider status chip."),
          tone: .needsSetup)
      case .red:
        return ProviderStatus(
          label: String(localized: "Not working", comment: "AI Polish provider status chip."),
          tone: .error)
      }
    }
  }

  // Apple Intelligence: the latest report, which is the last observation for any row.
  // "Checking" only for a check actually running for the chosen provider.
  private static func apple(_ status: AIAvailabilityStatus?, isChecking: Bool) -> ProviderStatus {
    if isChecking {
      return ProviderStatus(
        label: String(localized: "Checking", comment: "AI Polish provider status chip."),
        tone: .needsSetup)
    }
    switch status {
    case .available:
      return ProviderStatus(
        label: String(localized: "Available", comment: "AI Polish provider status chip."),
        tone: .ready)
    case .degraded:
      return ProviderStatus(
        label: String(localized: "Degraded", comment: "AI Polish provider status chip."),
        tone: .needsSetup)
    case .unavailable:
      return ProviderStatus(
        label: String(localized: "Unavailable", comment: "AI Polish provider status chip."),
        tone: .error)
    case .unknown:
      return ProviderStatus(
        label: String(localized: "Unknown", comment: "AI Polish provider status chip."),
        tone: .unavailable)
    case nil:
      return ProviderStatus(
        label: String(localized: "Not checked", comment: "AI Polish provider status chip."),
        tone: .unavailable)
    }
  }

  // Ollama. Chosen: the live setup state, which the status watch keeps current. Not chosen:
  // the watch is off, so only what does not go stale is said: whether Ollama is installed, and
  // a download the service is still running.
  private static func ollama(_ state: OllamaSetupState, selected: Bool) -> ProviderStatus? {
    let installed = ProviderStatus(
      label: String(localized: "Installed", comment: "AI Polish provider status chip."),
      tone: .ready)
    let notInstalled = ProviderStatus(
      label: String(localized: "Not installed", comment: "AI Polish provider status chip."),
      tone: .unavailable)
    let downloading = ProviderStatus(
      label: String(localized: "Downloading", comment: "AI Polish provider status chip."),
      tone: .needsSetup)
    switch state {
    case .detecting:
      return selected
        ? ProviderStatus(
          label: String(localized: "Checking", comment: "AI Polish provider status chip."),
          tone: .needsSetup)
        : nil
    case .notInstalled:
      return notInstalled
    case .installedNotRunning:
      return selected
        ? ProviderStatus(
          label: String(localized: "Not running", comment: "AI Polish provider status chip."),
          tone: .needsSetup)
        : installed
    case .runningNoModels:
      return selected
        ? ProviderStatus(
          label: String(localized: "No model", comment: "AI Polish provider status chip."),
          tone: .needsSetup)
        : installed
    case .pullingModel:
      return downloading
    case .ready:
      return installed
    case .error:
      return selected
        ? ProviderStatus(
          label: String(localized: "Error", comment: "AI Polish provider status chip."),
          tone: .error)
        : nil
    }
  }

  // Cloud. The saved-key read is three-valued; a failed read is said as such, never as "no
  // key". Validation counts only for the chosen provider AND only when the coordinator's
  // verdict is about it. `.invalid` carries every failure (a rejected key, no network, a
  // provider error), so it reads "Check failed" with the reason in the row, never "Key invalid".
  private static func cloud(
    _ provider: LLMProvider, selected: Bool, facts: PolishSetupFacts
  ) -> ProviderStatus {
    guard let saved = facts.savedKey(for: provider) else {
      return ProviderStatus(
        label: String(
          localized: "Could not check",
          comment: "AI Polish provider status chip: the saved API key could not be read."),
        tone: .needsSetup)
    }
    guard saved else {
      return ProviderStatus(
        label: String(localized: "Key needed", comment: "AI Polish provider status chip."),
        tone: .unavailable)
    }
    let keySaved = ProviderStatus(
      label: String(
        localized: "Key saved",
        comment: "AI Polish provider status chip: an API key is saved but was not checked here."),
      tone: .unavailable)
    let notChecked = ProviderStatus(
      label: String(localized: "Not checked", comment: "AI Polish provider status chip."),
      tone: .unavailable)
    let checking = ProviderStatus(
      label: String(localized: "Checking", comment: "AI Polish provider status chip."),
      tone: .needsSetup)
    let keyValid = ProviderStatus(
      label: String(localized: "Key valid", comment: "AI Polish provider status chip."),
      tone: .ready)
    let checkFailed = ProviderStatus(
      label: String(
        localized: "Check failed",
        comment: "AI Polish provider status chip: checking the saved API key did not succeed."),
      tone: .error)
    guard selected else { return keySaved }
    let live = facts.validationProvider == provider ? facts.cloudValidation : nil
    // A check this page started and still running shows as checking.
    if case .validating = live { return checking }
    // #4721: the stored answer about the key saved NOW. A definitive one (accepted or refused)
    // is the newest thing known about this key: the check that just finished wrote it at the
    // same moment as the live state, and a later dictation or launch answer replaces it. So it
    // wins over a finished live state, which never carries its own age.
    let verdict = facts.cloudVerdicts[provider].flatMap { verdict in
      verdict.provider == provider
        && facts.credentialRevisions[provider] == verdict.credentialRevision
        ? verdict : nil
    }
    switch verdict?.result {
    case .accepted: return keyValid
    case .rejected: return checkFailed
    case .checking, .inconclusive, nil: break
    }
    // Otherwise a finished check this page ran says what it found (a check that could not
    // tell reads "Check failed", with the reason in the row).
    switch live {
    case .valid: return keyValid
    case .invalid: return checkFailed
    case .validating, .idle, nil: break
    }
    guard let verdict else { return live == nil ? keySaved : notChecked }
    switch verdict.result {
    case .checking: return checking
    case .inconclusive:
      // A check that could not tell keeps the last definitive answer about this key.
      guard let known = verdict.definitive else { return notChecked }
      return known.rejected ? checkFailed : keyValid
    case .accepted: return keyValid
    case .rejected: return checkFailed
    }
  }
}

// MARK: - Provider catalog

/// The three founder-approved provider groups (#1914, 2026-08-04): the dropdown's group
/// headings and the card's group label.
///
/// The previous binary classification could describe only "this Mac" or "cloud". That was
/// insufficient for Ollama, whose selected model may run locally or on Ollama's servers.
///
/// This enum centralizes the heading and the spoken accessibility phrase. The policy remains
/// provider-level, so `.yourOwnSetup` uses copy that is accurate for every Ollama model.
enum PolishRailGroup: CaseIterable {
  case onThisMac
  case yourOwnSetup
  case cloud

  var heading: String {
    switch self {
    case .onThisMac:
      return String(localized: "On this Mac", comment: "AI Polish provider list: group heading.")
    case .yourOwnSetup:
      return String(localized: "Your own setup", comment: "AI Polish provider list: group heading.")
    case .cloud:
      return String(localized: "Cloud", comment: "AI Polish provider list: group heading.")
    }
  }

  /// Spoken after the row name by VoiceOver.
  var accessibilityPhrase: String {
    switch self {
    case .onThisMac:
      return String(
        localized: "on this Mac",
        comment:
          "AI Polish provider list: VoiceOver reads it after a provider name (\"EG-1, on this Mac\")."
      )
    case .yourOwnSetup:
      return String(
        localized: "your own setup",
        comment:
          "AI Polish provider list: VoiceOver reads it after a provider name (\"EG-1, on this Mac\")."
      )
    case .cloud:
      return String(
        localized: "cloud",
        comment:
          "AI Polish provider list: VoiceOver reads it after a provider name (\"EG-1, on this Mac\")."
      )
    }
  }
}

/// One provider's presentation data: its dropdown row (name, tagline) and its card (name,
/// short line). EG-1 is pinned first and Recommended. (The "Rail" in these names is historical:
/// the provider list was a rail until the 2026-10-03 design made it a card with a dropdown.)
struct PolishRailProvider: Identifiable, Equatable {
  let provider: LLMProvider
  let name: String
  /// The line under the name in the dropdown; the Settings Map (#3482) reads the same resource.
  let taglineResource: LocalizedStringResource
  /// The line under the name on the provider card (founder's Claude Design, 2026-10-03).
  let short: String
  let group: PolishRailGroup
  /// The provider Setup recommends (#4528 B3): read from the one recommendation policy
  /// (`SetupAdvice.recommendedPolishProvider`), never a per-row constant.
  var recommended: Bool { provider == SetupAdvice.recommendedPolishProvider() }

  var id: LLMProvider { provider }
  var tagline: String { String(localized: taglineResource) }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.provider == rhs.provider && lhs.name == rhs.name && lhs.tagline == rhs.tagline
      && lhs.short == rhs.short && lhs.group == rhs.group
  }
}

enum PolishRailCatalog {
  /// The Gemini row's name: the vendor's product name, shared with the Settings Map (#3482).
  static let geminiName = "Google Gemini"

  static let egM = PolishRailProvider(
    provider: .egM, name: LLMProvider.egM.displayName,
    taglineResource: LocalizedStringResource(
      "Our tuned meeting model",
      comment: "EnviousMeet summary engine card: EG-M tagline."),
    short: String(
      localized: "Our model for writing meeting summaries on this Mac.",
      comment: "EnviousMeet summary engine card: EG-M description."),
    group: .onThisMac)

  /// Flattened in render order (the dropdown's order). `providers(in:)` derives group
  /// membership from this list.
  ///
  /// Every `name` that IS the provider's display name reads `LLMProvider.displayName`
  /// (#2650) rather than restating it; the one row whose name deliberately differs says so.
  static let all: [PolishRailProvider] = [
    PolishRailProvider(
      provider: .egOne, name: LLMProvider.egOne.displayName,
      taglineResource: LocalizedStringResource(
        "Our tuned model",
        comment: "AI Polish provider list: description under a provider name. EG-1, our own model."),
      short: String(
        localized: "Our model for cleaning up dictation on this Mac.",
        comment: "AI Polish provider card: the line under EG-1's name."),
      group: .onThisMac),
    // #2649. Founder placement: beside EG-1 on this Mac, never above it; the 2026-10-03 design
    // puts it second. EG-1 is the recommended engine (`SetupAdvice`), and since #4528 (D1) a fresh
    // install selects it too. The tagline says what the model IS rather than praising it, because it is
    // somebody else's model and the licence binds the name.
    PolishRailProvider(
      provider: .s1Mini, name: LLMProvider.s1Mini.displayName,
      // Founder 2026-09-04: the credit must be READABLE wherever the model is listed.
      // Capitalisation is fixed by the licence's ADDITIONAL TERM: "Superwhisper", lower-case
      // w, not "SuperWhisper". The card's short line carries the credit too.
      taglineResource: LocalizedStringResource(
        "by Superwhisper",
        comment:
          "AI Polish provider list: description under a provider name. Required licence credit; keep Superwhisper as written."
      ),
      short: String(
        localized: "Small model by Superwhisper, on this Mac and happiest in English.",
        comment:
          "AI Polish provider card: the line under S1-mini's name. Required licence credit; keep Superwhisper as written."
      ),
      group: .onThisMac),
    PolishRailProvider(
      provider: .appleIntelligence, name: LLMProvider.appleIntelligence.displayName,
      taglineResource: LocalizedStringResource(
        "Built into macOS",
        comment: "AI Polish provider list: description under a provider name. Apple Intelligence."),
      short: String(
        localized: "On-device polish on supported Macs with macOS 26+.",
        comment: "AI Polish provider card: the line under Apple Intelligence's name."),
      group: .onThisMac),
    PolishRailProvider(
      provider: .ollama, name: LLMProvider.ollama.displayName,
      taglineResource: LocalizedStringResource(
        "Your models, local or hosted",
        comment: "AI Polish provider list: description under a provider name. Ollama."),
      short: String(
        localized: "Your models, local or hosted.",
        comment: "AI Polish provider card: the line under Ollama's name."),
      group: .yourOwnSetup),
    PolishRailProvider(
      provider: .openAI, name: LLMProvider.openAI.displayName,
      taglineResource: ChatGPTSignInCopy.modeTitle,
      short: String(
        localized: "Use your OpenAI API key for cloud polish.",
        comment: "AI Polish provider card: the line under OpenAI's name."),
      group: .cloud),
    // Intentionally NOT `LLMProvider.gemini.displayName` ("Gemini"): the list carries the
    // vendor so the row reads as a cloud service beside OpenAI and Claude.
    // `PolishRailCatalogTests` pins this exact copy.
    PolishRailProvider(
      provider: .gemini, name: geminiName,
      taglineResource: LocalizedStringResource(
        "Your API key",
        comment:
          "AI Polish provider list: description under a provider name. A cloud provider on the user's own key."
      ),
      short: String(
        localized: "Use your Gemini API key for cloud polish.",
        comment: "AI Polish provider card: the line under Google Gemini's name."),
      group: .cloud),
    PolishRailProvider(
      provider: .claude, name: LLMProvider.claude.displayName,
      taglineResource: LocalizedStringResource(
        "Your API key",
        comment:
          "AI Polish provider list: description under a provider name. A cloud provider on the user's own key."
      ),
      short: String(
        localized: "Use your Claude API key for cloud polish.",
        comment: "AI Polish provider card: the line under Claude's name."),
      group: .cloud),
  ]

  /// The line under the provider's name on the card. OpenAI's says how it is connected, or both
  /// ways while it is not set up (#5394).
  static func cardLine(
    for entry: PolishRailProvider, chatGPT: ChatGPTSetupState?, openAIKeySaved: Bool?
  ) -> String {
    guard entry.provider == .openAI else { return entry.short }
    if chatGPT?.showsModels == true { return String(localized: ChatGPTSignInCopy.usingPlan) }
    guard chatGPT == nil, openAIKeySaved != false else { return entry.tagline }
    return entry.short
  }

  static func providers(in group: PolishRailGroup) -> [PolishRailProvider] {
    all.filter { $0.group == group }
  }

  static func entry(for provider: LLMProvider) -> PolishRailProvider? {
    if provider == .egM { return egM }
    return all.first { $0.provider == provider }
  }
}

// MARK: - Logo tile

/// The rounded logo tile. One swap site for all six marks:
/// - EG-1: the app's own animated brand mark (`RainbowLipsIcon`) drawn STATIC
///   (audioLevel 0) so there is no fourth copy of the bar coordinates (plan §3c).
/// - Apple: the `apple.logo` SF Symbol (empirically confirmed available).
/// - OpenAI / Gemini / Ollama / Claude: their brand marks as inline SVG
///   rendered via `NSImage(data:)`, template-tinted so one foreground color
///   handles light/dark and selected/unselected (plan §3).
/// Any mark that fails to build falls back to a lettered monogram so a row is
/// never blank (the "Apple tile was empty" class from the preview, plan §7/§9).
struct ProviderLogoTile: View {
  let provider: LLMProvider
  let size: CGFloat
  let isSelected: Bool

  private var cornerRadius: CGFloat { size * 0.28 }

  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .fill(tileBackground)
      mark
        .frame(width: size, height: size)
    }
    .frame(width: size, height: size)
    .accessibilityHidden(true)  // decorative; the row's text label is the identifier
  }

  // EG-1 keeps its colored soundwave on a fixed dark chip so the brand mark
  // always reads; every other tile follows the selected/unselected treatment.
  private var tileBackground: Color {
    if provider == .egOne || provider == .egM {
      return Color(red: 0.075, green: 0.063, blue: 0.098)  // brand ink, matches #131019
    }
    return isSelected ? Color.stAccent : Color.stAccentLight
  }

  private var markTint: Color {
    isSelected ? Color.white : Color.stTextSecondary
  }

  @ViewBuilder
  private var mark: some View {
    switch provider {
    case .egOne, .egM:
      // Reuse the existing brand drawing statically (no audio drive). The mark
      // fills ~78% of the tile with a little inset.
      RainbowLipsIcon(size: size * 0.82)
    case .appleIntelligence:
      appleMark
    case .openAI:
      svgMark(ProviderLogoSVG.openAI, inset: 0.62)
    case .gemini:
      svgMark(ProviderLogoSVG.gemini, inset: 0.60)
    case .ollama:
      svgMark(ProviderLogoSVG.ollama, inset: 0.60)
    case .claude:
      svgMark(ProviderLogoSVG.claude, inset: 0.60)
    case .s1Mini:
      // Their own mark, credited (founder 2026-09-04). This replaced an "S1"
      // monogram chosen when we had no licence read on their branding; the
      // reasoning that still holds is the second half of that old note, and it
      // is why `RainbowLipsIcon` is not reachable from here: our brand must
      // never stand in for a third party's model. `svgMark` falls back to the
      // monogram on its own if the image will not render.
      svgMark(ProviderLogoSVG.superwhisper, inset: 0.58)
    case .none:
      monogram("--")
    }
  }

  @ViewBuilder
  private var appleMark: some View {
    if NSImage(systemSymbolName: "apple.logo", accessibilityDescription: nil) != nil {
      Image(systemName: "apple.logo")
        .resizable()
        .aspectRatio(contentMode: .fit)
        .frame(width: size * 0.52, height: size * 0.52)
        .foregroundStyle(markTint)
    } else {
      monogram("A")  // Apple glyph unavailable on the macOS-14 floor → letter fallback
    }
  }

  /// Renders an inline SVG brand mark, template-tinted. `inset` is the fraction
  /// of the tile the glyph occupies. Falls back to a monogram if the SVG fails
  /// to rasterize (macOS-14-floor guard — plan §7 fallback).
  @ViewBuilder
  private func svgMark(_ svg: String, inset: CGFloat) -> some View {
    if let image = ProviderLogoSVG.templateImage(svg) {
      Image(nsImage: image)
        .resizable()
        .aspectRatio(contentMode: .fit)
        .frame(width: size * inset, height: size * inset)
        .foregroundStyle(markTint)
    } else {
      monogram(ProviderLogoSVG.monogram(for: provider))
    }
  }

  private func monogram(_ letters: String) -> some View {
    Text(letters)
      .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
      .foregroundStyle(markTint)
  }
}

/// Brand-mark SVG strings + the `NSImage(data:)` render helper. The four
/// monochrome marks (OpenAI / Gemini / Ollama / Claude) are set
/// `isTemplate = true` so SwiftUI `.foregroundStyle` tints them. Marks are
/// used nominatively — solely to identify the provider being configured,
/// monochrome, no endorsement.
enum ProviderLogoSVG {
  /// Each mark is parsed once per launch. The provider list draws seven tiles at a time and
  /// redraws on every status change, and parsing SVG on every redraw was work for nothing.
  /// A failed parse is cached as nil too, so it is not retried on every redraw either.
  @MainActor private static var cache: [String: NSImage?] = [:]

  @MainActor
  static func templateImage(_ svg: String) -> NSImage? {
    if let cached = cache[svg] { return cached }
    var image: NSImage?
    if let data = svg.data(using: .utf8), let parsed = NSImage(data: data), parsed.isValid {
      parsed.isTemplate = true
      image = parsed
    }
    cache[svg] = image
    return image
  }

  static func monogram(for provider: LLMProvider) -> String {
    switch provider {
    case .openAI: return "OA"
    case .gemini: return "G"
    case .claude: return "CL"
    case .ollama: return "OL"
    case .egOne: return "EG"
    case .egM: return "EM"
    case .s1Mini: return "S1"
    case .appleIntelligence: return ""
    case .none: return "--"
    }
  }

  private static func wrap(_ path: String) -> String {
    "<svg viewBox=\"0 0 24 24\" width=\"24\" height=\"24\" fill=\"currentColor\">"
      + "<path d=\"\(path)\"/></svg>"
  }

  static let openAI = wrap(
    "M9.205 8.658v-2.26c0-.19.072-.333.238-.428l4.543-2.616c.619-.357 1.356-.523 2.117-.523 2.854 0 4.662 2.212 4.662 4.566 0 .167 0 .357-.024.547l-4.71-2.759a.797.797 0 00-.856 0l-5.97 3.473zm10.609 8.8V12.06c0-.333-.143-.57-.429-.737l-5.97-3.473 1.95-1.118a.433.433 0 01.476 0l4.543 2.617c1.309.76 2.189 2.378 2.189 3.948 0 1.808-1.07 3.473-2.76 4.163zM7.802 12.703l-1.95-1.142c-.167-.095-.239-.238-.239-.428V5.899c0-2.545 1.95-4.472 4.591-4.472 1 0 1.927.333 2.712.928L8.23 5.067c-.285.166-.428.404-.428.737v6.898zM12 15.128l-2.795-1.57v-3.33L12 8.658l2.795 1.57v3.33L12 15.128zm1.796 7.23c-1 0-1.927-.332-2.712-.927l4.686-2.712c.285-.166.428-.404.428-.737v-6.898l1.974 1.142c.167.095.238.238.238.428v5.233c0 2.545-1.974 4.472-4.614 4.472zm-5.637-5.303l-4.544-2.617c-1.308-.761-2.188-2.378-2.188-3.948A4.482 4.482 0 014.21 6.327v5.423c0 .333.143.571.428.738l5.947 3.449-1.95 1.118a.432.432 0 01-.476 0zm-.262 3.9c-2.688 0-4.662-2.021-4.662-4.519 0-.19.024-.38.047-.57l4.686 2.71c.286.167.571.167.856 0l5.97-3.448v2.26c0 .19-.07.333-.237.428l-4.543 2.616c-.619.357-1.356.523-2.117.523zm5.899 2.83a5.947 5.947 0 005.827-4.756C22.287 18.339 24 15.84 24 13.296c0-1.665-.713-3.282-1.998-4.448.119-.5.19-.999.19-1.498 0-3.401-2.759-5.947-5.946-5.947-.642 0-1.26.095-1.88.31A5.962 5.962 0 0010.205 0a5.947 5.947 0 00-5.827 4.757C1.713 5.447 0 7.945 0 10.49c0 1.666.713 3.283 1.998 4.448-.119.5-.19 1-.19 1.499 0 3.401 2.759 5.946 5.946 5.946.642 0 1.26-.095 1.88-.309a5.96 5.96 0 004.162 1.713z"
  )

  static let gemini = wrap(
    "M11.04 19.32Q12 21.51 12 24q0-2.49.93-4.68.96-2.19 2.58-3.81t3.81-2.55Q21.51 12 24 12q-2.49 0-4.68-.93a12.3 12.3 0 0 1-3.81-2.58 12.3 12.3 0 0 1-2.58-3.81Q12 2.49 12 0q0 2.49-.96 4.68-.93 2.19-2.55 3.81a12.3 12.3 0 0 1-3.81 2.58Q2.49 12 0 12q2.49 0 4.68.96 2.19.93 3.81 2.55t2.55 3.81"
  )

  static let claude = wrap(
    "m4.7144 15.9555 4.7174-2.6471.079-.2307-.079-.1275h-.2307l-.7893-.0486-2.6956-.0729-2.3375-.0971-2.2646-.1214-.5707-.1215-.5343-.7042.0546-.3522.4797-.3218.686.0608 1.5179.1032 2.2767.1578 1.6514.0972 2.4468.255h.3886l.0546-.1579-.1336-.0971-.1032-.0972L6.973 9.8356l-2.55-1.6879-1.3356-.9714-.7225-.4918-.3643-.4614-.1578-1.0078.6557-.7225.8803.0607.2246.0607.8925.686 1.9064 1.4754 2.4893 1.8336.3643.3035.1457-.1032.0182-.0728-.164-.2733-1.3539-2.4467-1.445-2.4893-.6435-1.032-.17-.6194c-.0607-.255-.1032-.4674-.1032-.7285L6.287.1335 6.6997 0l.9957.1336.419.3642.6192 1.4147 1.0018 2.2282 1.5543 3.0296.4553.8985.2429.8318.091.255h.1579v-.1457l.1275-1.706.2368-2.0947.2307-2.6957.0789-.7589.3764-.9107.7468-.4918.5828.2793.4797.686-.0668.4433-.2853 1.8517-.5586 2.9021-.3643 1.9429h.2125l.2429-.2429.9835-1.3053 1.6514-2.0643.7286-.8196.85-.9046.5464-.4311h1.0321l.759 1.1293-.34 1.1657-1.0625 1.3478-.8804 1.1414-1.2628 1.7-.7893 1.36.0729.1093.1882-.0183 2.8535-.607 1.5421-.2794 1.8396-.3157.8318.3886.091.3946-.3278.8075-1.967.4857-2.3072.4614-3.4364.8136-.0425.0304.0486.0607 1.5482.1457.6618.0364h1.621l3.0175.2247.7892.522.4736.6376-.079.4857-1.2142.6193-1.6393-.3886-3.825-.9107-1.3113-.3279h-.1822v.1093l1.0929 1.0686 2.0035 1.8092 2.5075 2.3314.1275.5768-.3218.4554-.34-.0486-2.2039-1.6575-.85-.7468-1.9246-1.621h-.1275v.17l.4432.6496 2.3436 3.5214.1214 1.0807-.17.3521-.6071.2125-.6679-.1214-1.3721-1.9246L14.38 17.959l-1.1414-1.9428-.1397.079-.674 7.2552-.3156.3703-.7286.2793-.6071-.4614-.3218-.7468.3218-1.4753.3886-1.9246.3157-1.53.2853-1.9004.17-.6314-.0121-.0425-.1397.0182-1.4328 1.9672-2.1796 2.9446-1.7243 1.8456-.4128.164-.7164-.3704.0667-.6618.4008-.5889 2.386-3.0357 1.4389-1.882.929-1.0868-.0062-.1579h-.0546l-6.3385 4.1164-1.1293.1457-.4857-.4554.0608-.7467.2307-.2429 1.9064-1.3114Z"
  )

  /// Superwhisper's own logo, byte-for-byte from the SVG they publish at
  /// `https://superwhisper.com/icon/superwhisper.svg` (fetched 2026-09-04).
  /// Not `wrap`ped: theirs carries its own 828x755 viewBox and an even-odd fill
  /// that makes the hollow centre, and re-authoring it into our 24x24 helper
  /// would mean redrawing somebody's trademark by hand.
  ///
  /// **Rendered as a TEMPLATE image, so it is tinted rather than reproduced in
  /// their silver.** That is how every other third-party mark here is treated
  /// (OpenAI, Gemini, Claude, Ollama), and a flat tint of the real shape is
  /// more faithful than an approximation of their gradient would be.
  ///
  /// Founder decision 2026-09-04: *"It's an open source model that they're
  /// providing. Not showing their logo would be doing them a disservice."*
  /// The licence's Apache-2.0 grant explicitly does NOT cover trademarks
  /// (section 6), which reserves the mark except for "reasonable and customary
  /// use in describing the origin of the Work" — identifying whose model this
  /// is, in a picker of model makers, is that use and nothing more. There is no
  /// S1-specific mark to prefer: their model card ships only a wide banner,
  /// which carries this same logo.
  static let superwhisper = """
    <svg width="828" height="755" viewBox="0 0 828 755" fill="none" xmlns="http://www.w3.org/2000/svg">
    <g clip-path="url(#clip0_1232_3)">
    <path fill-rule="evenodd" clip-rule="evenodd" d="M531.147 67.6699C479.376 -22.5565 348.472 -22.5567 296.701 67.6698L17.9125 553.543C-33.3743 642.926 31.5864 754.027 135.135 754.027H692.712C796.261 754.027 861.222 642.926 809.935 553.543L531.147 67.6699ZM413.924 197.368C351.676 234.479 218.218 363.624 182.363 583.318C267.02 620.429 478.163 672.384 645.484 583.318C635.525 496.727 575.269 298.309 413.924 197.368Z" fill="white"/>
    </g>
    <defs>
    <clipPath id="clip0_1232_3">
    <rect width="828" height="755" fill="white"/>
    </clipPath>
    </defs>
    </svg>
    """

  static let ollama = wrap(
    "M16.361 10.26a.894.894 0 0 0-.558.47l-.072.148.001.207c0 .193.004.217.059.353.076.193.152.312.291.448.24.238.51.3.872.205a.86.86 0 0 0 .517-.436.752.752 0 0 0 .08-.498c-.064-.453-.33-.782-.724-.897a1.06 1.06 0 0 0-.466 0zm-9.203.005c-.305.096-.533.32-.65.639a1.187 1.187 0 0 0-.06.52c.057.309.31.59.598.667.362.095.632.033.872-.205.14-.136.215-.255.291-.448.055-.136.059-.16.059-.353l.001-.207-.072-.148a.894.894 0 0 0-.565-.472 1.02 1.02 0 0 0-.474.007Zm4.184 2c-.131.071-.223.25-.195.383.031.143.157.288.353.407.105.063.112.072.117.136.004.038-.01.146-.029.243-.02.094-.036.194-.036.222.002.074.07.195.143.253.064.052.076.054.255.059.164.005.198.001.264-.03.169-.082.212-.234.15-.525-.052-.243-.042-.28.087-.355.137-.08.281-.219.324-.314a.365.365 0 0 0-.175-.48.394.394 0 0 0-.181-.033c-.126 0-.207.03-.355.124l-.085.053-.053-.032c-.219-.13-.259-.145-.391-.143a.396.396 0 0 0-.193.032zm.39-2.195c-.373.036-.475.05-.654.086-.291.06-.68.195-.951.328-.94.46-1.589 1.226-1.787 2.114-.04.176-.045.234-.045.53 0 .294.005.357.043.524.264 1.16 1.332 2.017 2.714 2.173.3.033 1.596.033 1.896 0 1.11-.125 2.064-.727 2.493-1.571.114-.226.169-.372.22-.602.039-.167.044-.23.044-.523 0-.297-.005-.355-.045-.531-.288-1.29-1.539-2.304-3.072-2.497a6.873 6.873 0 0 0-.855-.031zm.645.937a3.283 3.283 0 0 1 1.44.514c.223.148.537.458.671.662.166.251.26.508.303.82.02.143.01.251-.043.482-.08.345-.332.705-.672.957a3.115 3.115 0 0 1-.689.348c-.382.122-.632.144-1.525.138-.582-.006-.686-.01-.853-.042-.57-.107-1.022-.334-1.35-.68-.264-.28-.385-.535-.45-.946-.03-.192.025-.509.137-.776.136-.326.488-.73.836-.963.403-.269.934-.46 1.422-.512.187-.02.586-.02.773-.002zm-5.503-11a1.653 1.653 0 0 0-.683.298C5.617.74 5.173 1.666 4.985 2.819c-.07.436-.119 1.04-.119 1.503 0 .544.064 1.24.155 1.721.02.107.031.202.023.208a8.12 8.12 0 0 1-.187.152 5.324 5.324 0 0 0-.949 1.02 5.49 5.49 0 0 0-.94 2.339 6.625 6.625 0 0 0-.023 1.357c.091.78.325 1.438.727 2.04l.13.195-.037.064c-.269.452-.498 1.105-.605 1.732-.084.496-.095.629-.095 1.294 0 .67.009.803.088 1.266.095.555.288 1.143.503 1.534.071.128.243.393.264.407.007.003-.014.067-.046.141a7.405 7.405 0 0 0-.548 1.873c-.062.417-.071.552-.071.991 0 .56.031.832.148 1.279L3.42 24h1.478l-.05-.091c-.297-.552-.325-1.575-.068-2.597.117-.472.25-.819.498-1.296l.148-.29v-.177c0-.165-.003-.184-.057-.293a.915.915 0 0 0-.194-.25 1.74 1.74 0 0 1-.385-.543c-.424-.92-.506-2.286-.208-3.451.124-.486.329-.918.544-1.154a.787.787 0 0 0 .223-.531c0-.195-.07-.355-.224-.522a3.136 3.136 0 0 1-.817-1.729c-.14-.96.114-2.005.69-2.834.563-.814 1.353-1.336 2.237-1.475.199-.033.57-.028.776.01.226.04.367.028.512-.041.179-.085.268-.19.374-.431.093-.215.165-.333.36-.576.234-.29.46-.489.822-.729.413-.27.884-.467 1.352-.561.17-.035.25-.04.569-.04.319 0 .398.005.569.04a4.07 4.07 0 0 1 1.914.997c.117.109.398.457.488.602.034.057.095.177.132.267.105.241.195.346.374.43.14.068.286.082.503.045.343-.058.607-.053.943.016 1.144.23 2.14 1.173 2.581 2.437.385 1.108.276 2.267-.296 3.153-.097.15-.193.27-.333.419-.301.322-.301.722-.001 1.053.493.539.801 1.866.708 3.036-.062.772-.26 1.463-.533 1.854a2.096 2.096 0 0 1-.224.258.916.916 0 0 0-.194.25c-.054.109-.057.128-.057.293v.178l.148.29c.248.476.38.823.498 1.295.253 1.008.231 2.01-.059 2.581a.845.845 0 0 0-.044.098c0 .006.329.009.732.009h.73l.02-.074.036-.134c.019-.076.057-.3.088-.516.029-.217.029-1.016 0-1.258-.11-.875-.295-1.57-.597-2.226-.032-.074-.053-.138-.046-.141.008-.005.057-.074.108-.152.376-.569.607-1.284.724-2.228.031-.26.031-1.378 0-1.628-.083-.645-.182-1.082-.348-1.525a6.083 6.083 0 0 0-.329-.7l-.038-.064.131-.194c.402-.604.636-1.262.727-2.04a6.625 6.625 0 0 0-.024-1.358 5.512 5.512 0 0 0-.939-2.339 5.325 5.325 0 0 0-.95-1.02 8.097 8.097 0 0 1-.186-.152.692.692 0 0 1 .023-.208c.208-1.087.201-2.443-.017-3.503-.19-.924-.535-1.658-.98-2.082-.354-.338-.716-.482-1.15-.455-.996.059-1.8 1.205-2.116 3.01a6.805 6.805 0 0 0-.097.726c0 .036-.007.066-.015.066a.96.96 0 0 1-.149-.078A4.857 4.857 0 0 0 12 3.03c-.832 0-1.687.243-2.456.698a.958.958 0 0 1-.148.078c-.008 0-.015-.03-.015-.066a6.71 6.71 0 0 0-.097-.725C8.997 1.392 8.337.319 7.46.048a2.096 2.096 0 0 0-.585-.041Zm.293 1.402c.248.197.523.759.682 1.388.03.113.06.244.069.292.007.047.026.152.041.233.067.365.098.76.102 1.24l.002.475-.12.175-.118.178h-.278c-.324 0-.646.041-.954.124l-.238.06c-.033.007-.038-.003-.057-.144a8.438 8.438 0 0 1 .016-2.323c.124-.788.413-1.501.696-1.711.067-.05.079-.049.157.013zm9.825-.012c.17.126.358.46.498.888.28.854.36 2.028.212 3.145-.019.14-.024.151-.057.144l-.238-.06a3.693 3.693 0 0 0-.954-.124h-.278l-.119-.178-.119-.175.002-.474c.004-.669.066-1.19.214-1.772.157-.623.434-1.185.68-1.382.078-.062.09-.063.159-.012z"
  )
}
