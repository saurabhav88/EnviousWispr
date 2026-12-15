import EnviousWisprCore
import EnviousWisprLLM
import Foundation

/// #5393: the Faster polish switch on AI Polish (OpenAI and Claude, dictation only). Words from
/// the founder-approved mock (2026-12-14), without its measured times and prices: those held for
/// one model on one day.
enum FasterPolishCopy {
  static let title = LocalizedStringResource(
    "Faster polish", comment: "AI Polish: title of the switch that asks the provider for its fast lane.")
  static let shortFast = LocalizedStringResource(
    "Faster replies, at twice the price.",
    comment: "AI Polish: the line under Faster polish when the chosen model has a fast lane.")
  static let shortNoFast = LocalizedStringResource(
    "This model has no fast mode.",
    comment: "AI Polish: the line under the greyed Faster polish switch when the chosen model has no fast lane.")
  /// The line under a model in the model menu that has a fast lane.
  static let modelNote = LocalizedStringResource(
    "Fast mode", comment: "AI Polish, cloud model menu: the line under a model that has a fast lane.")

  /// The "?" for a model with a fast lane. `company` is the provider's company name.
  static func help(company: String) -> String {
    String(
      localized: """
        Faster polish asks \(company) to put your cleanup in its fast lane. \(company) charges \
        twice its usual price for it. When the fast lane is busy or slow, EnviousWispr polishes \
        at normal speed instead. Your text still goes only to \(company).
        """,
      comment: "AI Polish: help behind the question mark on Faster polish. %@ is OpenAI or Anthropic.")
  }

  /// The "?" for a model without a fast lane: the provider's models that have one today, from
  /// the cloud model list.
  static func noFastHelp(company: String, models: [String]) -> String {
    guard !models.isEmpty else {
      return String(
        localized: "This model has no fast mode. No \(company) model has fast mode today.",
        comment: "AI Polish: help on the greyed Faster polish switch when no model of the provider has a fast lane. %@ is OpenAI or Anthropic.")
    }
    let names = models.formatted(.list(type: .and))
    return String(
      localized: "This model has no fast mode. Models with fast mode today: \(names).",
      comment: "AI Polish: help on the greyed Faster polish switch. %@ is a list of model names.")
  }

  /// The provider's company, as the help names it. Brand names, never translated.
  static func company(_ provider: LLMProvider) -> String {
    provider == .claude ? "Anthropic" : "OpenAI"
  }

  /// The provider's visible listed models with a fast lane, in list order, by the name the
  /// model menu shows.
  static func fastModels(_ provider: LLMProvider, list: CloudModelList?) -> [String] {
    (list?.models ?? []).filter { $0.provider == provider && $0.fastMode && !$0.hidden }
      .map {
        CloudModelPresentation.label(for: $0.id, provider: provider, models: [], list: list)
      }
  }
}
