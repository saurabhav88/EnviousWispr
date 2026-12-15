import Foundation

/// #5407: the name a person reads for a stored model id. The one owner: menus, help, History and
/// notices all show this name, with or without a key or a saved catalog.
///
/// Display only. Never use it for identity, requests, storage, telemetry or logs.
public enum ModelDisplayName {
  /// `provider` is nil where the stored facts have none (an imported transcript's catalog
  /// summary); the id's shape then decides. An id no rule knows is returned unchanged.
  public static func name(for id: String, provider: LLMProvider?) -> String {
    // Ollama names are exact: people type them.
    if provider == .ollama || id.contains(":") || id.contains("/") { return id }
    for engine in [LLMProvider.appleIntelligence, .egOne, .egM, .s1Mini]
    where LLMProvider.localModel(for: engine, ollamaModel: "") == id {
      return engine.displayName
    }
    let base = ProviderModelID.withoutDateSnapshot(id)
    let words = (base ?? id).split(separator: "-").map(String.init)
    guard let family = words.first else { return id }
    switch family {
    case "gpt":
      // "gpt-6-luna" leads with its version, "gpt-live-1" does not. An id with no version
      // ("gpt-oss") is not one of OpenAI's cloud names.
      guard words.count > 1, words.contains(where: { $0.first?.isNumber == true }) else {
        return id
      }
      return words[1].first?.isNumber == true
        ? openAIName("GPT-\(words[1])", rest: words.dropFirst(2), id: id, base: base)
        : openAIName("GPT", rest: words.dropFirst(), id: id, base: base)
    case "claude":
      // Anthropic writes a version's dot as a dash, and its own names leave the date out.
      return capitalized(joiningVersions(words))
    case "gemini":
      return capitalized(words)
    default:
      // o1, o3-mini, o4-mini: OpenAI writes the "o" in lower case.
      guard family.first == "o", family.count > 1, family.dropFirst().allSatisfy(\.isNumber)
      else { return id }
      return openAIName(family, rest: words.dropFirst(), id: id, base: base)
    }
  }

  /// OpenAI lists a model and its dated copies side by side, so a copy keeps its date.
  private static func openAIName(
    _ head: String, rest: ArraySlice<String>, id: String, base: String?
  ) -> String {
    let lowercase: Set<String> = ["mini", "nano", "pro"]
    let name = ([head] + rest.map { lowercase.contains($0) ? $0 : capitalized([$0]) })
      .joined(separator: " ")
    guard let base else { return name }
    return "\(name) (\(id.dropFirst(base.count + 1)))"
  }

  private static func capitalized(_ words: [String]) -> String {
    words.map { $0 == "customtools" ? "Custom Tools" : $0.prefix(1).uppercased() + $0.dropFirst() }
      .joined(separator: " ")
  }

  /// `["opus", "5", "5"]` reads `["opus", "5.5"]`.
  private static func joiningVersions(_ words: [String]) -> [String] {
    words.reduce(into: []) { result, word in
      if let last = result.last, isVersionPart(last), isVersionPart(word) {
        result[result.count - 1] = "\(last).\(word)"
      } else {
        result.append(word)
      }
    }
  }

  private static func isVersionPart(_ word: String) -> Bool {
    word.count <= 2 && word.allSatisfy(\.isNumber)
  }
}
