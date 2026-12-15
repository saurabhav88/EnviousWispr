import EnviousWisprLLM
import Foundation
import Network

/// #5394: the address the browser returns to after the ChatGPT sign-in. Open only while one
/// sign-in waits, only on this Mac (127.0.0.1), on a port macOS picks.
@MainActor
final class ChatGPTLoopbackListener {
  enum Failure: Error { case couldNotListen }

  /// A callback is one short GET; anything longer is not ours.
  private nonisolated static let maxRequestBytes = 16_384

  private let queue = DispatchQueue(label: "com.enviouswispr.chatgpt-sign-in")
  private var listener: NWListener?
  private var evaluate: (([URLQueryItem]) -> ChatGPTCallbackVerdict)?
  private let verdicts = AsyncStream.makeStream(of: ChatGPTCallbackVerdict.self)

  /// Starts listening and returns the address to give OpenAI as `redirect_uri`.
  func start() async throws -> String {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    parameters.acceptLocalOnly = true
    let listener = try NWListener(using: parameters)
    self.listener = listener
    let states = AsyncStream.makeStream(of: NWListener.State.self)
    listener.stateUpdateHandler = { states.continuation.yield($0) }
    listener.newConnectionHandler = { [weak self] connection in
      Task { @MainActor in self?.accept(connection) }
    }
    listener.start(queue: queue)
    for await state in states.stream {
      switch state {
      case .ready:
        guard let port = listener.port else { throw Failure.couldNotListen }
        return "http://127.0.0.1:\(port.rawValue)\(ChatGPTAuth.callbackPath)"
      case .failed, .cancelled: throw Failure.couldNotListen
      case .setup, .waiting: continue
      @unknown default: continue
      }
    }
    throw Failure.couldNotListen
  }

  /// The first answer to THIS sign-in; requests that are not its answer are ignored. Nil when the
  /// listener was stopped or the waiting task was cancelled.
  func answer(
    evaluate: @escaping ([URLQueryItem]) -> ChatGPTCallbackVerdict
  ) async -> ChatGPTCallbackVerdict? {
    self.evaluate = evaluate
    for await verdict in verdicts.stream { return verdict }
    return nil
  }

  func stop() {
    evaluate = nil
    listener?.cancel()
    listener = nil
    verdicts.continuation.finish()
  }

  private func accept(_ connection: NWConnection) {
    connection.start(queue: queue)
    receive(on: connection, so: Data())
  }

  private func receive(on connection: NWConnection, so far: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) {
      [weak self] data, _, isComplete, error in
      let received = far + (data ?? Data())
      Task { @MainActor in
        guard let self, error == nil, received.count <= Self.maxRequestBytes else {
          connection.cancel()
          return
        }
        if received.range(of: Data("\r\n\r\n".utf8)) != nil {
          self.respond(to: String(decoding: received, as: UTF8.self), on: connection)
        } else if isComplete {
          connection.cancel()
        } else {
          self.receive(on: connection, so: received)
        }
      }
    }
  }

  private func respond(to request: String, on connection: NWConnection) {
    let line = request.prefix { $0 != "\r\n" }.split(separator: " ")
    guard line.count == 3, line[0] == "GET",
      let target = URLComponents(string: String(line[1])), target.path == ChatGPTAuth.callbackPath,
      let verdict = evaluate?(target.queryItems ?? []), verdict != .ignore
    else {
      send(status: "404 Not Found", body: "", on: connection) {}
      return
    }
    // One answer per sign-in: a reload of the tab gets a 404.
    evaluate = nil
    let body: String
    switch verdict {
    case .exchange:
      body = String(
        localized: "Go back to EnviousWispr to finish. You can close this tab.",
        comment: "Browser page after the ChatGPT sign-in. EnviousWispr is the app's name; keep it.")
    case .failed, .ignore:
      body = String(
        localized: "Sign-in did not finish. Go back to EnviousWispr and try again.",
        comment: "Browser page after the ChatGPT sign-in. EnviousWispr is the app's name; keep it.")
    }
    // The page goes out first: the verdict ends the wait, and the listener stops with it.
    send(status: "200 OK", body: body, on: connection) { [weak self] in
      self?.verdicts.continuation.yield(verdict)
    }
  }

  private func send(
    status: String, body: String, on connection: NWConnection,
    then done: @escaping @MainActor () -> Void
  ) {
    let page =
      body.isEmpty
      ? ""
      : "<!doctype html><meta charset=\"utf-8\"><title>EnviousWispr</title>"
        + "<body style=\"font:17px -apple-system,sans-serif;margin:20vh auto;text-align:center\">"
        + "<p>\(body)</p></body>"
    let head =
      "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\n"
      + "Content-Length: \(page.utf8.count)\r\nCache-Control: no-store\r\n"
      + "Referrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
    connection.send(
      content: Data((head + page).utf8),
      completion: .contentProcessed { _ in
        connection.cancel()
        Task { @MainActor in done() }
      })
  }
}
