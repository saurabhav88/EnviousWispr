import Foundation
import Testing
import os

@testable import EnviousWisprNoteApps

/// When these fail, the user's Notion sign-in or meeting note goes to another server.
@Suite("Live Notion network (#5652)", .tags(.productOutcome))
struct LiveNotionHTTPTests {
  /// Answers for every server, and moves `/moved` to another one.
  private final class EveryServer: URLProtocol {
    static let asked = OSAllocatedUnfairLock<[String]>(initialState: [])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
      guard let url = request.url else { return }
      Self.asked.withLock { $0.append(url.absoluteString) }
      let isMoved = url.path() == "/moved"
      let elsewhere = "https://elsewhere.example/token"
      guard
        let response = HTTPURLResponse(
          url: url, statusCode: isMoved ? 307 : 200, httpVersion: "HTTP/1.1",
          headerFields: isMoved ? ["Location": elsewhere] : nil)
      else { return }
      if isMoved, let next = URL(string: elsewhere) {
        client?.urlProtocol(
          self, wasRedirectedTo: URLRequest(url: next), redirectResponse: response)
      }
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data("reply".utf8))
      client?.urlProtocolDidFinishLoading(self)
    }
  }

  private static func send(_ address: String) async throws -> (Data, URLResponse) {
    let url = try #require(URL(string: address))
    return try await LiveNotionHTTP(protocolClasses: [EveryServer.self]).send(URLRequest(url: url))
  }

  private static func wasAsked(_ part: String) -> Bool {
    EveryServer.asked.withLock { $0.contains { $0.contains(part) } }
  }

  @Test("a request to Notion's address goes out")
  func notion() async throws {
    let (data, response) = try await Self.send("https://mcp.notion.com/token?ours")
    #expect(String(decoding: data, as: UTF8.self) == "reply")
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
    #expect(Self.wasAsked("?ours"))
  }

  @Test(
    "a request to any other address never leaves",
    arguments: [
      "http://mcp.notion.com/token", "https://notion.com/token",
      "https://mcp.notion.com.elsewhere.example/token",
      "https://mcp.notion.com@elsewhere.example/token", "https://mcp.notion.com:8443/token",
    ])
  func elsewhere(address: String) async throws {
    await #expect(throws: URLError.self) { try await Self.send(address + "?refused") }
    #expect(Self.wasAsked("?refused") == false)
  }

  @Test("a redirect is not followed")
  func redirect() async throws {
    let (_, response) = try await Self.send("https://mcp.notion.com/moved")
    #expect((response as? HTTPURLResponse)?.statusCode == 307)
    #expect(Self.wasAsked("/moved"))
    #expect(Self.wasAsked("elsewhere.example/token") == false)
  }
}
