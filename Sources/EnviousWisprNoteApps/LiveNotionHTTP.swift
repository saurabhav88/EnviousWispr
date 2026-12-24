import Foundation

/// The live `NotionHTTP` (#5652). Every request here carries the user's sign-in or note, so it goes
/// to Notion's one address or nowhere.
package struct LiveNotionHTTP: Sendable {
  private static let host = "mcp.notion.com"

  private let session: URLSession

  package init() { self.init(protocolClasses: []) }

  /// `protocolClasses`: a test answers in place of the network.
  init(protocolClasses: [AnyClass]) {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = NotionTimeLimit.seconds
    // The first limit starts again with each byte. This one is for the whole request.
    configuration.timeoutIntervalForResource = NotionTimeLimit.seconds
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.protocolClasses = protocolClasses + (configuration.protocolClasses ?? [])
    session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
  }

  /// A redirect is not followed: it comes back as the reply.
  package func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url, url.scheme == "https", url.host() == Self.host, url.port == nil
    else { throw URLError(.unsupportedURL) }
    return try await session.data(for: request)
  }

  private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
    ) async -> URLRequest? {
      nil
    }
  }
}
