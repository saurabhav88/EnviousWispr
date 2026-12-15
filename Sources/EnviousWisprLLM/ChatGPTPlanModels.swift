import EnviousWisprCore
import Foundation

/// #5394: the models the signed-in ChatGPT plan offers. A plan answers `GET /v1/models` with
/// `models[]` rows, not the `data[]` rows an API key gets, and never shares the API key's cache.
public enum ChatGPTPlanModels {
  /// What a new plan user starts on when the plan offers it: OpenAI's fast small model, the same
  /// one the API key list recommends.
  static let preferredModel = "gpt-6-luna"

  public static func fetch(
    list: CloudModelList?, session: ChatGPTSessionStore = .shared
  ) async throws -> [LLMModelInfo] {
    let request = try LLMModelDiscovery.openAIListRequest(
      apiKey: try await session.accessToken().value)
    let (data, response) = try await LLMNetworkSession.shared.session.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode
    guard status == 200 else {
      await AppLogger.shared.log(
        "ChatGPT plan models refused status=\(status?.description ?? "n/a")", level: .info,
        category: "LLM")
      throw LLMError.providerUnavailable
    }
    return models(from: data, list: list)
  }

  /// The rows the plan marks for pickers, in the plan's own order. A model our cloud model list
  /// does not show is left out, unless that would leave nothing to choose.
  static func models(from data: Data, list: CloudModelList?) -> [LLMModelInfo] {
    guard let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let rows = body["models"] as? [[String: Any]]
    else { return [] }
    let offered = rows.compactMap { row -> LLMModelInfo? in
      guard let slug = row["slug"] as? String, slug.isEmpty == false,
        row["visibility"] as? String == "list"
      else { return nil }
      return LLMModelDiscovery.modelInfo(
        from: .init(
          id: slug, displayName: row["display_name"] as? String ?? slug, isRemote: false),
        provider: .openAI, availability: .available, observedAt: nil)
    }
    let shown = offered.filter {
      LLMProvider.openAI.listedRow(model: $0.id, list: list)?.hidden == false
    }
    return shown.isEmpty ? offered : shown
  }

  public static func defaultModel(in models: [LLMModelInfo]) -> String? {
    models.contains { $0.id == preferredModel } ? preferredModel : models.first?.id
  }
}
