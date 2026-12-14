import Foundation

@testable import EnviousWisprLLM

/// #4353 D6: the committed seed list (`website/public/cloud-models-v2.json`, byte-identical to the
/// bundled copy), validated by the production parser. Tests that need today's listed request
/// policy pass this as the operation's captured list.
enum CloudModelListSeed {
  static func list() throws -> CloudModelList {
    try CloudModelList.validated(
      from: Data(contentsOf: RepoRoot.sourceURL("website/public/cloud-models-v2.json"))
    ).get()
  }
}

extension CloudModelListSeed {
  /// The seed as an operation's captured list. Nil only when the committed seed fails to
  /// load, which makes every listed expectation fail loudly instead of passing.
  static let current: CloudModelList? = try? list()
}

extension CloudModelListSeed {
  /// The seed with the named rows pinned visible, Recommended only for `recommended`, so a
  /// routine hide of a real model the provider retired (#5339) cannot change a test that names
  /// it. Every other field is the seed's; the routine never edits them.
  static func pinned(visible: Set<String>, recommended: Set<String>) -> CloudModelList? {
    let url = RepoRoot.sourceURL("website/public/cloud-models-v2.json")
    guard let data = try? Data(contentsOf: url),
      var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let rows = object["models"] as? [[String: Any]]
    else { return nil }
    object["models"] = rows.map { row -> [String: Any] in
      guard let id = row["id"] as? String, visible.contains(id) else { return row }
      var pinned = row
      pinned["hidden"] = false
      pinned["hiddenReason"] = nil
      pinned["recommended"] = recommended.contains(id)
      return pinned
    }
    guard let json = try? JSONSerialization.data(withJSONObject: object) else { return nil }
    return try? CloudModelList.validated(from: json).get()
  }
}
