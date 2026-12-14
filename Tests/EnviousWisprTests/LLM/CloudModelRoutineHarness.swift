import CryptoKit
import EnviousWisprCore
import Foundation

@testable import EnviousWisprLLM
@testable import EnviousWisprPipeline

/// #4353 PR 5 (D7 detail, Stage 1 harness): the weekly cloud model routine's fallback sweep.
///
/// It reads each provider's complete catalog (Chunk 1), picks new models (Chunk 2), then
/// polishes three fixed real dictations per picked model through the SHIPPED connectors with the SHIPPED request policy for that id. Every physical request goes
/// through the call ledger (Chunk 3) first. The settings search lives in
/// `CloudModelRoutineSearch.swift`.
enum CloudModelRoutine {

  // MARK: - Inputs and keys

  /// The three fixed dictations, by index into `LiveSweepSupport.realDictations`. The ids are
  /// stable; the settings search reuses them.
  static let inputIndices = [0, 1, 2]

  struct Input: Sendable {
    let id: String
    let text: String
  }

  static var inputs: [Input] {
    inputIndices.map {
      Input(id: "realDictations[\($0)]", text: LiveSweepSupport.realDictations[$0])
    }
  }

  /// The routine's three key variables, read inside the test process (the runner passes them
  /// as `TEST_RUNNER_EW_ROUTINE_*`, and Xcode strips the prefix).
  enum KeyVariable: String, CaseIterable, Encodable, Sendable {
    case openAI = "EW_ROUTINE_OPENAI_KEY"
    case claude = "EW_ROUTINE_CLAUDE_KEY"
    case gemini = "EW_ROUTINE_GEMINI_KEY"

    var provider: LLMProvider {
      switch self {
      case .openAI: return .openAI
      case .claude: return .claude
      case .gemini: return .gemini
      }
    }
  }

  struct Keys: Sendable {
    let values: [LLMProvider: String]

    /// All three keys or the list of missing variable NAMES (never values).
    static func from(environment: [String: String]) -> Result<Keys, MissingKeys> {
      var values: [LLMProvider: String] = [:]
      var missing: [KeyVariable] = []
      for variable in KeyVariable.allCases {
        if let value = environment[variable.rawValue], !value.isEmpty {
          values[variable.provider] = value
        } else {
          missing.append(variable)
        }
      }
      return missing.isEmpty
        ? .success(Keys(values: values)) : .failure(MissingKeys(variables: missing))
    }

    /// An in-memory `.legacyFiles` store with no telemetry: never the production Keychain and
    /// never the dev file store fallback.
    var keychain: KeychainManager {
      KeychainManager(
        backend: .legacyFiles,
        legacyStore: EnvironmentKeyStore(values: [
          KeychainManager.openAIKeyID: values[.openAI] ?? "",
          KeychainManager.claudeKeyID: values[.claude] ?? "",
          KeychainManager.geminiKeyID: values[.gemini] ?? "",
        ]),
        telemetrySink: .noop)
    }
  }

  struct MissingKeys: Error, Equatable {
    let variables: [KeyVariable]
  }

  static func keyID(_ provider: LLMProvider) -> String? {
    switch provider {
    case .openAI: return KeychainManager.openAIKeyID
    case .claude: return KeychainManager.claudeKeyID
    case .gemini: return KeychainManager.geminiKeyID
    case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none: return nil
    }
  }

  // MARK: - Transports

  typealias Executor = @Sendable (URLRequest, LLMTaskMetricsCollector) async throws -> (
    Data, URLResponse
  )

  /// Where requests go. `live` is the shared session; tests script both.
  struct Transports: Sendable {
    let catalog: LLMModelDiscovery.Transport
    let polish: @Sendable (LLMProvider) -> Executor
    /// Tests only: rewrites a polish request BEFORE the meter sees it, to stage a request that
    /// differs from the tested setting. Nil (live) sends the connector's request unchanged.
    var requestEdit: (@Sendable (URLRequest) -> URLRequest)? = nil

    static let live = Transports(
      catalog: { request in try await LLMNetworkSession.shared.session.data(for: request) },
      polish: { _ in
        { request, collector in
          try await LLMNetworkSession.shared.session.data(for: request, delegate: collector)
        }
      })
  }

  // MARK: - Physical boundary

  /// The ledger plus the logical call in progress. Every physical send asks it first; a
  /// refusal throws before the inner executor runs, and that error is not retryable
  /// (`LLMRetryPolicy.isRetryable` returns false for it), so it ends the logical call.
  final class Meter: @unchecked Sendable {
    struct Refused: Error, Equatable {}

    private let lock = NSLock()
    private var ledger = CloudModelRoutineCalls.Ledger()
    private var current: CloudModelRoutineCalls.LogicalCallID?
    private(set) var refusals = 0
    /// OpenAI strip reissues after a retirement probe's 400, stopped before they reach the
    /// vendor. Inconclusive probes, never a run failure; any other second send is a refusal.
    private(set) var suppressedReissues = 0
    /// Allowlisted request-policy facts per granted exchange, in send order: which strippable
    /// OpenAI parameters the body carried. No header and no other body field is kept.
    private var evidence: [PhysicalRequestEvidence] = []

    var requestEvidence: [PhysicalRequestEvidence] { lock.withLock { evidence } }

    func begin(_ call: CloudModelRoutineCalls.LogicalCallID) throws {
      try lock.withLock {
        do {
          try ledger.admit(call)
          current = call
        } catch {
          refusals += 1
          current = nil
          throw Refused()
        }
      }
    }

    func end() { lock.withLock { current = nil } }

    var snapshot: CloudModelRoutineCalls.Ledger { lock.withLock { ledger } }

    func wrap(_ inner: @escaping Executor, provider: LLMProvider) -> Executor {
      { [self] request, collector in
        let exchange: CloudModelRoutineCalls.PhysicalExchangeID = try lock.withLock {
          guard let call = current, call.provider == provider else {
            refusals += 1
            throw Refused()
          }
          do {
            return try ledger.admitExchange(for: call)
          } catch CloudModelRoutineCalls.Refusal.physicalLimit(let refused)
            where refused.phase == .retirement && provider == .openAI
              && ledger.records.last(where: { $0.id.call == refused })?.outcome
                == .replied(status: 400)
          {
            suppressedReissues += 1
            throw Refused()
          } catch {
            refusals += 1
            throw Refused()
          }
        }
        let params = Self.strippableParamsSent(request, provider: provider)
        let isFast = exchange.call.phase == .fast
        let responsesAPI = request.url?.path == "/v1/responses"
        lock.withLock {
          evidence.append(
            PhysicalRequestEvidence(
              id: exchange, sentOpenAIParams: params,
              fastRequested: isFast ? Self.asksForFastLane(request, provider: provider) : nil))
        }
        do {
          let (data, response) = try await inner(request, collector)
          let status = (response as? HTTPURLResponse)?.statusCode ?? 0
          // Recorded before the connector parses the reply, so a parse failure keeps it.
          try lock.withLock {
            try ledger.record(
              exchange, outcome: .replied(status: status),
              usage: CloudModelRoutineCalls.usage(
                provider: provider, body: data, responsesAPI: responsesAPI),
              fastEcho: isFast
                ? CloudModelRoutine.fastEcho(provider: provider, status: status, body: data).rawValue
                : nil)
          }
          return (data, response)
        } catch let error as CloudModelRoutineCalls.Refusal {
          throw error
        } catch {
          try? lock.withLock { try ledger.record(exchange, outcome: .noReply, usage: nil) }
          throw error
        }
      }
    }

    /// #5393: the request asks for the fast lane the way the shipped connector does: OpenAI
    /// `service_tier: "fast"` on the Responses API, Claude `speed: "fast"`.
    static func asksForFastLane(_ request: URLRequest, provider: LLMProvider) -> Bool {
      guard let body = request.httpBody,
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
      else { return false }
      switch provider {
      case .openAI:
        return request.url?.path == "/v1/responses"
          && object["service_tier"] as? String == OpenAIConnector.fastServiceTier
      case .claude:
        return object["speed"] as? String == ClaudeConnector.fastSpeed
      case .gemini, .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none:
        return false
      }
    }

    static func strippableParamsSent(_ request: URLRequest, provider: LLMProvider) -> [String] {
      guard provider == .openAI, let body = request.httpBody,
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
      else { return [] }
      return OpenAIConnector.strippableParams.filter { object[$0] != nil }.sorted()
    }
  }

  /// What one physical request carried, from the strippable-parameter allowlist only.
  struct PhysicalRequestEvidence: Encodable, Equatable, Sendable {
    let id: CloudModelRoutineCalls.PhysicalExchangeID
    let sentOpenAIParams: [String]
    /// #5393: on a fast probe only, whether the request asked for the fast lane.
    var fastRequested: Bool? = nil
  }

  // MARK: - Fast probe (#5393)

  /// What a fast probe's reply said about the fast lane. Closed, so no provider text survives;
  /// `propose.py` FAST_ECHOES is the same vocabulary.
  enum FastEcho: String, Encodable, Sendable {
    case fast, priority, `default`, flex, auto, standard
    /// A 200 whose body carries no tier (OpenAI) or speed (Claude) field.
    case absent
    /// Any other value, a non-JSON body, a 200 the shipped connector would not use (cut off at
    /// the output cap, empty, or declined), or a non-200 reply that is not a refusal.
    case other
    /// HTTP 400 that the shipped connector reads as a refusal of the fast lane.
    case refused
  }

  static func fastEcho(provider: LLMProvider, status: Int, body: Data) -> FastEcho {
    if status == 400 {
      let text = String(decoding: body, as: UTF8.self)
      let refused =
        provider == .openAI
        ? OpenAIConnector.isFastLaneRefusal(errorBody: text)
        : ClaudeConnector.isFastLaneRefusal(errorBody: text)
      return refused ? .refused : .other
    }
    guard status == 200,
      let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
      usable(provider: provider, body: body)
    else { return .other }
    let value: Any? =
      provider == .openAI
      ? object["service_tier"] : (object["usage"] as? [String: Any])?["speed"]
    guard let value else { return .absent }
    guard let text = value as? String else { return .other }
    return FastEcho(rawValue: text).flatMap { $0 == .absent || $0 == .other || $0 == .refused ? nil : $0 }
      ?? .other
  }

  /// Whether the shipped connector's own success parser accepts a 200 body. A fast tier on a
  /// reply the app would throw away proves nothing about the fast lane.
  static func usable(provider: LLMProvider, body: Data) -> Bool {
    if provider == .openAI { return (try? OpenAIConnector.parseResponsesSuccess(data: body)) != nil }
    guard let parsed = try? ClaudeConnector.extractResponseText(from: body) else { return false }
    return !parsed.truncated
  }

  /// The one verdict rule; `propose.py` `fast_verdict` is the same rule. Only an explicit
  /// refusal clears a flag: OpenAI also echoes a standard tier when it downgrades a fast
  /// request under load, so a standard echo proves nothing.
  enum FastVerdict: String, Encodable, Sendable { case fast, notFast, unknown }

  static func fastVerdict(provider: LLMProvider, status: Int?, echo: FastEcho?) -> FastVerdict {
    let served: Set<FastEcho> = provider == .openAI ? [.fast, .priority] : [.fast]
    if status == 200, let echo, served.contains(echo) { return .fast }
    if status == 400, echo == .refused { return .notFast }
    return .unknown
  }

  /// One fast probe of a listed row: input 0, the row's own setting, one send through the
  /// shipped connector's fast operation. Returns the verdict the ledger's record supports, or
  /// nil when nothing was sent (the ledger refused, which already fails the run).
  static func probeFast(
    _ row: CloudModelList.Row, keychain: KeychainManager, list: CloudModelList, meter: Meter,
    transports: Transports
  ) async -> FastVerdict? {
    let provider = row.provider
    guard provider == .openAI || provider == .claude,
      let setting = CloudModelRoutineCalls.Setting(row.request, provider: provider),
      let keyID = keyID(provider)
    else { return nil }
    do {
      let call = CloudModelRoutineCalls.LogicalCallID(
        provider: provider, model: row.id, setting: setting, phase: .fast, input: 0)
      do { try meter.begin(call) } catch { return nil }
      defer { meter.end() }
      if provider == .openAI { OpenAIConnector.resetOmissions(model: row.id) }
      var executor = meter.wrap(transports.polish(provider), provider: provider)
      if let edit = transports.requestEdit {
        let metered = executor
        executor = { request, collector in try await metered(edit(request), collector) }
      }
      let input = inputs[0]
      let capabilities = provider.modelCapabilities(model: row.id, list: list)
      let config = LLMProviderConfig(
        model: row.id, apiKeyKeychainId: keyID,
        outputTokens: LLMPolishStep.outputTokenPolicy(
          provider: provider, textCount: input.text.count, thinks: nil),
        temperature: 0, thinking: capabilities.thinkingControl.resolved, maxRetries: 0)
      let envelope = LiveSweepSupport.productionEnvelope(
        provider: provider, modelID: row.id, transcript: input.text)
      if provider == .openAI {
        _ = try? await OpenAIConnector(
          keychainManager: keychain, cloudModelList: list, requestExecutor: executor
        ).fastProbe(envelope: envelope, config: config)
      } else {
        _ = try? await ClaudeConnector(
          keychainManager: keychain, cloudModelList: list, requestExecutor: executor
        ).fastProbe(envelope: envelope, config: config)
      }
      guard meter.requestEvidence.contains(where: { $0.id.call == call }) else { return nil }
      let record = meter.snapshot.records.last { $0.id.call == call }
      var status: Int?
      if case .replied(let code)? = record?.outcome { status = code }
      return fastVerdict(
        provider: provider, status: status, echo: record?.fastEcho.flatMap(FastEcho.init(rawValue:)))
    }
  }

  static func connector(
    _ provider: LLMProvider, keychain: KeychainManager, list: CloudModelList,
    executor: @escaping Executor
  ) -> (any TranscriptPolisher)? {
    switch provider {
    case .openAI:
      return OpenAIConnector(
        keychainManager: keychain, cloudModelList: list, requestExecutor: executor)
    case .claude:
      return ClaudeConnector(
        keychainManager: keychain, cloudModelList: list, requestExecutor: executor)
    case .gemini:
      return GeminiConnector(keychainManager: keychain, requestExecutor: executor)
    case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none:
      return nil
    }
  }

  // MARK: - Fallback setting and equivalent row

  /// The list request policy that states exactly what the compiled rules send for an unlisted
  /// id. Nil when the compiled answer has no list spelling (then the candidate is not tried).
  static func fallbackPolicy(
    _ provider: LLMProvider, capabilities: LLMModelCapabilities
  ) -> CloudModelList.RequestPolicy? {
    switch provider {
    case .openAI:
      let effort: CloudModelList.OpenAIEffort
      switch capabilities.thinkingControl {
      // Unsupported thinking sends no `reasoning_effort` key: "omit", never "none".
      case .unsupported: effort = .omit
      case .effort(let value):
        guard let parsed = CloudModelList.OpenAIEffort(rawValue: value), parsed != .omit else {
          return nil
        }
        effort = parsed
      case .budget, .level: return nil
      }
      return .openAI(effort: effort, temperature: capabilities.temperaturePolicy)
    case .gemini:
      switch capabilities.thinkingControl {
      case .unsupported: return .gemini(thinking: .none)
      case .budget(let value): return .gemini(thinking: .budget(value))
      case .level(let value): return .gemini(thinking: .level(value))
      case .effort: return nil
      }
    case .claude:
      return .claude(shape: capabilities.claudeRequestShape)
    case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none:
      return nil
    }
  }

  /// A request policy as the list writes it.
  enum RequestJSON: Encodable, Equatable, Sendable {
    case openAI(effort: String, temperature: String)
    case gemini(none: Bool, budget: Int?, level: String?)
    case claude(shape: String)

    init(_ policy: CloudModelList.RequestPolicy) {
      switch policy {
      case .openAI(let effort, let temperature):
        self = .openAI(
          effort: effort.rawValue, temperature: temperature == .include ? "include" : "omit")
      case .gemini(let thinking):
        switch thinking {
        case .none: self = .gemini(none: true, budget: nil, level: nil)
        case .budget(let value): self = .gemini(none: false, budget: value, level: nil)
        case .level(let value): self = .gemini(none: false, budget: nil, level: value)
        }
      case .claude(let shape):
        switch shape {
        case .thinkingDisabled: self = .claude(shape: "thinkingDisabled")
        case .thinkingBetweenTools: self = .claude(shape: "thinkingBetweenTools")
        case .effortLow: self = .claude(shape: "effortLow")
        }
      }
    }

    private struct Key: CodingKey {
      var stringValue: String
      var intValue: Int? { nil }
      init(_ value: String) { stringValue = value }
      init?(stringValue: String) { self.stringValue = stringValue }
      init?(intValue: Int) { nil }
    }

    func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: Key.self)
      switch self {
      case .openAI(let effort, let temperature):
        try container.encode(effort, forKey: Key("openAIEffort"))
        try container.encode(temperature, forKey: Key("temperature"))
      case .gemini(_, let budget?, _):
        var nested = container.nestedContainer(keyedBy: Key.self, forKey: Key("geminiThinking"))
        try nested.encode(budget, forKey: Key("budget"))
      case .gemini(_, _, let level?):
        var nested = container.nestedContainer(keyedBy: Key.self, forKey: Key("geminiThinking"))
        try nested.encode(level, forKey: Key("level"))
      case .gemini:
        try container.encode("none", forKey: Key("geminiThinking"))
      case .claude(let shape):
        try container.encode(shape, forKey: Key("claudeShape"))
      }
    }
  }

  /// A complete list row in the list's own field names. `displayName` is never written, so
  /// the menu keeps today's label.
  struct ProposedRow: Encodable, Equatable, Sendable {
    let provider: String
    let id: String
    let released: String?
    let recommended: Bool
    let hidden: Bool
    let request: RequestJSON
    let supportsChatCompletions: Bool
    let allowsFileBatch: Bool
    let medianPolishMs: Int?
  }

  /// A provider's own date as a list day (UTC), or nil when absent or outside the list's
  /// 2000-2099 range. Never the scan date and never a date read from the id.
  static func releasedDay(_ date: Date?) -> String? {
    guard let date else { return nil }
    let day = CloudModelRoutinePolicy.utcDay(of: date)
    guard let year = Int(day.prefix(4)), (2000...2099).contains(year) else { return nil }
    return day
  }

  /// The captured list with `row` appended, validated by the shipped contract.
  static func listAdding(_ row: ProposedRow, to list: CloudModelList) throws -> CloudModelList {
    guard
      var document = try JSONSerialization.jsonObject(with: list.documentBytes) as? [String: Any],
      var models = document["models"] as? [Any]
    else { throw HarnessFailure.listUnreadable }
    let rowObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(row))
    models.append(rowObject)
    document["models"] = models
    let bytes = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
    switch CloudModelList.validated(from: bytes) {
    case .success(let proposed): return proposed
    case .failure: throw HarnessFailure.rowRejectedByContract
    }
  }

  /// The id and the two dated spellings the list resolves to it (a `-YYYY-MM-DD` and a
  /// `-YYYYMMDD` snapshot suffix, `ProviderModelID.withoutDateSnapshot`). The one owner of
  /// that variant set for the routine.
  static func supportedSpellings(_ id: String) -> [String] {
    [id, "\(id)-2030-01-01", "\(id)-20300101"]
  }

  /// How one spelling resolves in one list, as the shipped code answers.
  struct Resolved: Encodable, Equatable, Sendable {
    /// The request setting label, or nil when the compiled answer has no list spelling.
    let setting: String?
    let supportsChatCompletions: Bool
    let allowsFileBatch: Bool

    init(_ provider: LLMProvider, model: String, list: CloudModelList) {
      let capabilities = provider.modelCapabilities(model: model, list: list)
      let policy =
        provider.listedRow(model: model, list: list)?.request
        ?? CloudModelRoutine.fallbackPolicy(provider, capabilities: capabilities)
      setting = policy.flatMap { CloudModelRoutineCalls.Setting($0, provider: provider) }?.label
      supportsChatCompletions = capabilities.supportsChatCompletions
      allowsFileBatch = provider.allowsFileBatch(model: model, list: list)
    }
  }

  struct VariantResolution: Encodable, Equatable, Sendable {
    let id: String
    let before: Resolved
    let after: Resolved
  }

  static func resolution(
    _ provider: LLMProvider, id: String, before: CloudModelList, after: CloudModelList
  ) -> [VariantResolution] {
    supportedSpellings(id).map {
      VariantResolution(
        id: $0, before: Resolved(provider, model: $0, list: before),
        after: Resolved(provider, model: $0, list: after))
    }
  }

  /// The proposed list resolves the same request policy and file batching as today, for the
  /// id and for both supported dated spellings of it.
  static func resolvesTheSame(
    _ provider: LLMProvider, id: String, before: CloudModelList, after: CloudModelList
  ) -> Bool {
    supportedSpellings(id).allSatisfy { variant in
      provider.modelCapabilities(model: variant, list: before)
        == provider.modelCapabilities(model: variant, list: after)
        && provider.allowsFileBatch(model: variant, list: before)
          == provider.allowsFileBatch(model: variant, list: after)
    }
  }

  enum HarnessFailure: Error, Equatable {
    case listUnreadable
    case rowRejectedByContract
    case secretInOutput
  }

  // MARK: - Outcomes

  enum ErrorClass: String, Encodable, Sendable {
    /// The connector's final error was `LLMError.classified(.badRequest)`: the settings
    /// search starts.
    case requestRejected
    case notAvailable
    case keyRejected
    case quotaOrRate
    case transient
    case unusableOutput
    case harnessRefused
    case other
  }

  static func errorClass(_ error: Error) -> ErrorClass {
    if error is Meter.Refused { return .harnessRefused }
    if error is URLError { return .transient }
    // Catalog reads (`fetchCatalog`) fail with discovery's own errors.
    if let discovery = error as? ModelDiscoveryFailure {
      switch discovery {
      case .httpStatus(let code) where code == 429: return .quotaOrRate
      case .httpStatus(let code) where (500...599).contains(code): return .transient
      case .network: return .transient
      // Text-only `API_KEY_INVALID` is not proof the key was refused (LLMModelDiscovery.geminiFailure).
      case .invalidKeyUnconfirmed: return .other
      case .permissionDenied: return .notAvailable
      default: return .other
      }
    }
    guard let llm = error as? LLMError else { return .other }
    switch llm {
    case .classified(let reason):
      switch reason {
      case .badRequest: return .requestRejected
      case .modelUnavailable, .accessDenied: return .notAvailable
      case .apiKeyMissing, .apiKeyUnreadable, .apiKeyRejected: return .keyRejected
      case .outOfCredits, .rateLimited, .rateLimitedOrQuota: return .quotaOrRate
      case .providerUnreachable, .providerServerError: return .transient
      case .emptyResponse: return .unusableOutput
      default: return .other
      }
    case .invalidAPIKey: return .keyRejected
    case .emptyResponse: return .unusableOutput
    case .modelNotFound: return .notAvailable
    default: return .other
    }
  }
}
