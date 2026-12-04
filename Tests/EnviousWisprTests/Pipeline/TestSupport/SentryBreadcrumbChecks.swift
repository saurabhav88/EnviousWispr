import CoreFoundation
import Foundation
import Testing

/// The Sentry server scrubbed numeric breadcrumb fields containing "token" in
/// the ASR alignment and local decode reports (#5155).
func expectNoScrubbedNumericBreadcrumbKeys(
  _ data: [String: Any]?, breadcrumb: String, sourceLocation: SourceLocation = #_sourceLocation
) {
  guard let data else { return }
  let keys = data.compactMap { key, value -> String? in
    guard key.lowercased().contains("token"),
      let number = value as? NSNumber,
      CFGetTypeID(number) != CFBooleanGetTypeID()
    else { return nil }
    return key
  }.sorted()
  #expect(
    keys.isEmpty, "Sentry may scrub numeric fields in \(breadcrumb): \(keys)",
    sourceLocation: sourceLocation)
}
