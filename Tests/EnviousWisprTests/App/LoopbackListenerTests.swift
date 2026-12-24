import Foundation
import Testing

@testable import EnviousWisprAppKit

/// When these fail, another program ends the user's sign-in, or the browser shows the wrong words.
@MainActor
@Suite("Sign-in address on this Mac (#5652)", .tags(.productOutcome))
struct LoopbackListenerTests {
  private static func get(_ address: String, _ query: String) async throws -> (Int?, String) {
    let url = try #require(URL(string: address + query))
    let (data, response) = try await URLSession(configuration: .ephemeral).data(from: url)
    return ((response as? HTTPURLResponse)?.statusCode, String(decoding: data, as: UTF8.self))
  }

  @Test(
    "the first answer counts and shows its caller's words; everything else is not found",
    .timeLimit(.minutes(1)))
  func oneAnswer() async throws {
    let listener = LoopbackListener<String>(callbackPath: "/back", queueLabel: "test") { verdict in
      verdict == "stranger" ? nil : "Words for \(verdict)"
    }
    defer { listener.stop() }
    let address = try await listener.start()
    #expect(address.hasPrefix("http://127.0.0.1:"))
    #expect(address.hasSuffix("/back"))
    let answer = Task { await listener.answer { $0.first?.value ?? "stranger" } }

    #expect(try await Self.get(address, "/other?a=first") == (404, ""))
    #expect(try await Self.get(address, "") == (404, ""))
    let (status, page) = try await Self.get(address, "?a=first")
    #expect(status == 200)
    #expect(page.contains("<p>Words for first</p>"))
    #expect(try await Self.get(address, "?a=second") == (404, ""))
    #expect(await answer.value == "first")
  }
}
