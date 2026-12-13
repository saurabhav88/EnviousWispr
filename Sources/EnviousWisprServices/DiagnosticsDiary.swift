import EnviousWisprCore
import Foundation

/// One content-free value kept in the diagnostics diary: the scalar types the dictation telemetry
/// rows carry. Encoded as the bare JSON scalar.
enum DiagnosticsScalar: Codable, Equatable, Sendable {
  case string(String)
  case int(Int)
  case double(Double)
  case bool(Bool)

  /// The scalar for a telemetry property value, or nil for any other type (arrays, dictionaries,
  /// non-finite numbers). `Bool` is matched first and only for a real `Bool`, so a count never
  /// reads as a flag.
  init?(propertyValue value: Any) {
    switch value {
    case let bool as Bool: self = .bool(bool)
    case let int as Int: self = .int(int)
    case let double as Double:
      guard double.isFinite else { return nil }
      self = .double(double)
    case let string as String: self = .string(string)
    default: return nil
    }
  }

  var propertyValue: Any {
    switch self {
    case .string(let value): value
    case .int(let value): value
    case .double(let value): value
    case .bool(let value): value
    }
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let bool = try? container.decode(Bool.self) {
      self = .bool(bool)
    } else if let int = try? container.decode(Int.self) {
      self = .int(int)
    } else if let double = try? container.decode(Double.self) {
      self = .double(double)
    } else {
      self = .string(try container.decode(String.self))
    }
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .string(let value): try container.encode(value)
    case .int(let value): try container.encode(value)
    case .double(let value): try container.encode(value)
    case .bool(let value): try container.encode(value)
    }
  }
}

/// A private, local record of the last 20 dictations and 20 meeting summaries (#3269, #4443), so
/// a user who opts out of usage metrics can still hand the founder something to troubleshoot with,
/// by choice, in one feedback report. Each dictation entry merges one take's `dictation.terminal`
/// and `dictation.completed` rows, and each meeting summary entry records `meeting.summary_finished`
/// fields, reduced to an explicit allowlist of content-free fields after the same redaction PostHog
/// properties get. It records whatever the privacy switches say, and nothing here leaves the Mac:
/// only a user-ticked feedback report attaches a snapshot (chunk 5).
///
/// All state and disk work runs on one serial queue, so callers on the main actor never touch the
/// disk and a snapshot always includes every record enqueued before it. Every failure is silent
/// and local: the diary is a limb and must never throw into dictation.
final class DiagnosticsDiary: @unchecked Sendable {

  /// Which telemetry row an event came from. The dictation rows keep separate objects in an
  /// entry because shared field names (`result`, the transports) mean different things on each row.
  enum Source: Sendable {
    case terminal, completed, meetingSummary
  }

  /// One projected dictation row, ready to merge: built on the caller's actor, merged on the queue.
  struct Event: Sendable, Equatable {
    let source: Source
    let takeID: String
    let fields: [String: DiagnosticsScalar]
  }

  /// One projected meeting summary row (#4443), ready to append on the queue.
  struct MeetingSummaryEvent: Sendable, Equatable {
    let fields: [String: DiagnosticsScalar]
  }

  struct Entry: Codable, Equatable, Sendable {
    var takeID: String
    var firstObservedAt: Date
    var terminal: [String: DiagnosticsScalar]?
    var completed: [String: DiagnosticsScalar]?

    enum CodingKeys: String, CodingKey {
      case takeID = "take_id"
      case firstObservedAt = "first_observed_at"
      case terminal, completed
    }
  }

  struct MeetingSummaryEntry: Codable, Equatable, Sendable {
    var observedAt: Date
    var summary: [String: DiagnosticsScalar]

    enum CodingKeys: String, CodingKey {
      case observedAt = "observed_at"
      case summary
    }
  }

  struct Document: Codable, Equatable {
    var schemaVersion: Int
    var entries: [Entry]
    var meetingSummaries: [MeetingSummaryEntry]?
    var chordModifierClears: [ChordModifierClearEntry]?

    enum CodingKeys: String, CodingKey {
      case schemaVersion = "schema_version"
      case entries
      case meetingSummaries = "meeting_summaries"
      case chordModifierClears = "chord_modifier_clears"
    }
  }

  /// #5331: one key-up clear of a record chord's own Control or Option, whether or not its take
  /// later emitted a row (a cancelled or empty take emits no `dictation.completed`). Closed labels
  /// only: the chord's role and the clear's receipt.
  struct ChordModifierClearEntry: Codable, Equatable, Sendable {
    var observedAt: Date
    var role: String
    var receipt: String

    enum CodingKeys: String, CodingKey {
      case observedAt = "observed_at"
      case role, receipt
    }

    static let receipts: Set<String> = ["none", "confirmed", "unconfirmed"]

    /// Nil unless both labels are from their closed sets.
    init?(observedAt: Date, role: String, receipt: String) {
      guard ShortcutRole(rawValue: role) != nil, Self.receipts.contains(receipt) else {
        return nil
      }
      self.observedAt = observedAt
      self.role = role
      self.receipt = receipt
    }
  }

  static let schemaVersion = 1
  static let maxEntries = 20
  static let maxAge: TimeInterval = 7 * 24 * 60 * 60
  static let fileName = "diary.json"

  /// Fields kept from both rows, each copied from the identically named property.
  static let sharedFields: Set<String> = [
    "result", "selected_transport", "effective_transport", "input_selection_mode",
    "capture_native_rate_hz", "capture_native_channel_count", "capture_input_channel",
    // #3546 §3.7 T1: which speech model the take used, and how far it got.
    "asr_model", "asr_model_revision", "asr_model_variant", "asr_model_loaded",
    "asr_model_inference_reached",
  ]

  /// Fields kept only from `dictation.terminal`.
  static let terminalFields: Set<String> = sharedFields.union([
    "backend", "reason", "delivery_disposition", "input_device_kind", "whole_buffer_rms",
    "max_window_rms", "peak_audio_level", "duration_ms", "vad_raw_sample_count",
    "vad_filtered_sample_count", "vad_retained_ratio", "vad_conditioning_reason",
    "vad_stage_reached", "vad_backend", "vad_input_route", "vad_ready", "vad_model_reused",
    "vad_monitor_to_first_chunk_ms", "vad_first_chunk_latency_ms", "vad_first_chunk_should_stop",
  ])

  /// Fields kept only from `dictation.completed`.
  static let completedFields: Set<String> = sharedFields.union([
    "input_mode", "asr_backend", "llm_provider", "filler_removal", "target_app",
    "focus_owner_state",
    "paste_result", "paste_cgevent_failure", "paste_modifier_clear",
    "e2e_seconds", "asr_seconds", "llm_seconds", "paste_latency_ms", "recording_seconds",
    "stop_reason", "interrupted_by", "asr_salvage_outcome", "asr_retry_outcome",
    "history_save_status", "history_save_error_class", "route_reason", "route_fallback_reason",
    "output_transport", "route_resolution_source", "input_resolution_source",
    "capture_ring_drop_count", "capture_converter_error_count", "capture_zero_output_count",
    "capture_rate_divergence_detected", "capture_format_stabilized", "capture_rebuilt_for_format",
    "salvaged_lead_trim_ms",
  ])

  /// Fields kept only from `meeting.summary_finished` (#4443).
  static let meetingSummaryFields: Set<String> = [
    "outcome", "provider_kind", "provider", "fallback", "failure_reason",
  ]

  /// The diary file for this build: `<StorageRoot.live.dataDirectory>/Diagnostics/<bundle id>/`.
  /// The resolved root, not the plain standard path the history stores still use (#2695): the
  /// diary is short-lived and rebuilt by use, so following the home fallback loses nothing, while
  /// staying on an unwritable standard folder would leave it permanently empty.
  static var productionDirectory: URL {
    StorageRoot.live.dataDirectory
      .appendingPathComponent("Diagnostics", isDirectory: true)
      .appendingPathComponent(
        Bundle.main.bundleIdentifier ?? "com.enviouswispr.app", isDirectory: true)
  }

  /// Reduces one dictation telemetry row to a diary event: redaction first, then the row's
  /// allowlist and scalar check. Nil when the row has no hyphenated-UUID `take_id`, so a take is
  /// never merged into another. Pure, so it runs on the caller's actor before the hop to the queue.
  static func event(source: Source, properties: [String: Any]) -> Event? {
    guard source != .meetingSummary else { return nil }
    let sanitized = ObservabilityBootstrap.sanitizePostHogProperties(properties)
    guard let takeID = sanitized["take_id"] as? String, isHyphenatedUUID(takeID) else {
      return nil
    }
    return Event(source: source, takeID: takeID, fields: project(source: source, sanitized))
  }

  /// Reduces one `meeting.summary_finished` row to a diary event (#4443): redaction first, then
  /// closed-enum validation of every allowed field. Pure, so it runs on the caller's actor.
  static func meetingSummaryEvent(properties: [String: Any]) -> MeetingSummaryEvent? {
    guard let fields = validatedMeetingSummaryFields(properties) else { return nil }
    return MeetingSummaryEvent(fields: fields)
  }

  /// Validates all meeting summary fields against their closed enums and R57 consistency.
  static func validatedMeetingSummaryFields(_ properties: [String: Any])
    -> [String: DiagnosticsScalar]?
  {
    let sanitized = ObservabilityBootstrap.sanitizePostHogProperties(properties)
    let projected = project(source: .meetingSummary, sanitized)
    guard case .string(let rawOutcome) = projected["outcome"],
      let outcome = MeetingSummaryFinishedTelemetry.Outcome(rawValue: rawOutcome),
      case .string(let rawKind) = projected["provider_kind"],
      let providerKind = MeetingSummaryFinishedTelemetry.ProviderKind(rawValue: rawKind),
      (outcome == .noProvider) == (providerKind == .none)
    else { return nil }
    var fields: [String: DiagnosticsScalar] = [
      "outcome": .string(outcome.rawValue),
      "provider_kind": .string(providerKind.rawValue),
    ]
    if case .string(let rawProvider) = projected["provider"],
      let provider = LLMProvider(rawValue: rawProvider),
      (outcome == .noProvider) == (provider == .none)
    {
      fields["provider"] = .string(provider.rawValue)
    }
    let allowsFallback =
      outcome != .noProvider && outcome != .unsupported && outcome != .nothingToSummarize
    var resolvedFallback: MeetingSummaryFinishedTelemetry.Fallback?
    if allowsFallback,
      case .string(let rawFallback) = projected["fallback"],
      let fallback = MeetingSummaryFinishedTelemetry.Fallback(rawValue: rawFallback)
    {
      resolvedFallback = fallback
      fields["fallback"] = .string(fallback.rawValue)
    }
    if (outcome == .failed || resolvedFallback != nil),
      case .string(let rawReason) = projected["failure_reason"],
      let reason = MeetingSummaryFinishedTelemetry.FailureReason(rawValue: rawReason)
    {
      fields["failure_reason"] = .string(reason.rawValue)
    }
    return fields
  }

  static func project(source: Source, _ properties: [String: Any]) -> [String: DiagnosticsScalar] {
    let allowed: Set<String>
    switch source {
    case .terminal: allowed = terminalFields
    case .completed: allowed = completedFields
    case .meetingSummary: allowed = meetingSummaryFields
    }
    var fields: [String: DiagnosticsScalar] = [:]
    for (key, value) in properties where allowed.contains(key) {
      if let scalar = DiagnosticsScalar(propertyValue: value), accepts(scalar, for: key) {
        fields[key] = scalar
      }
    }
    return fields
  }

  /// The value type each allowed field carries on its telemetry row. A value of any other type is
  /// dropped, so a string can never ride in a numeric or flag field. Numbers accept an integral
  /// value too: JSON stores `2.0` as `2`, and `capture_native_rate_hz` is an Int on one row and a
  /// Double on the other.
  private static func accepts(_ value: DiagnosticsScalar, for key: String) -> Bool {
    switch key {
    case "vad_ready", "vad_model_reused", "vad_first_chunk_should_stop",
      "filler_removal", "capture_rate_divergence_detected",
      "capture_format_stabilized", "capture_rebuilt_for_format", "asr_model_loaded",
      "asr_model_inference_reached":
      if case .bool = value { return true }
    case "capture_native_channel_count", "capture_input_channel", "duration_ms",
      "vad_raw_sample_count", "vad_filtered_sample_count", "paste_latency_ms",
      "capture_ring_drop_count", "capture_converter_error_count",
      "capture_zero_output_count", "salvaged_lead_trim_ms":
      if case .int = value { return true }
    case "capture_native_rate_hz", "whole_buffer_rms", "max_window_rms",
      "peak_audio_level", "vad_retained_ratio", "vad_monitor_to_first_chunk_ms",
      "vad_first_chunk_latency_ms", "e2e_seconds", "asr_seconds",
      "llm_seconds", "recording_seconds":
      switch value {
      case .int: return true
      case .double(let number): return number.isFinite
      default: return false
      }
    case "outcome":
      if case .string(let raw) = value {
        return MeetingSummaryFinishedTelemetry.Outcome(rawValue: raw) != nil
      }
    case "provider_kind":
      if case .string(let raw) = value {
        return MeetingSummaryFinishedTelemetry.ProviderKind(rawValue: raw) != nil
      }
    case "provider":
      if case .string(let raw) = value {
        return LLMProvider(rawValue: raw) != nil
      }
    case "fallback":
      if case .string(let raw) = value {
        return MeetingSummaryFinishedTelemetry.Fallback(rawValue: raw) != nil
      }
    case "failure_reason":
      if case .string(let raw) = value {
        return MeetingSummaryFinishedTelemetry.FailureReason(rawValue: raw) != nil
      }
    default:
      if case .string = value { return true }
    }
    return false
  }

  static func isHyphenatedUUID(_ raw: String) -> Bool {
    guard let uuid = UUID(uuidString: raw) else { return false }
    return raw == uuid.uuidString || raw == uuid.uuidString.lowercased()
  }

  private let directory: URL
  private let fileURL: URL
  private let now: @Sendable () -> Date
  private let writeData: @Sendable (Data, URL) throws -> Void
  private let readData: @Sendable (URL) throws -> Data
  private let queue = DispatchQueue(label: "com.enviouswispr.diagnostics-diary", qos: .utility)

  // Queue-confined state.
  private var entries: [Entry] = []
  private var meetingSummaries: [MeetingSummaryEntry] = []
  private var chordModifierClears: [ChordModifierClearEntry] = []
  private var isLoaded = false
  /// True after an unreadable or unsupported file, until a write replaces it.
  private var isUnavailable = false

  /// - Parameters:
  ///   - writeData: test seam for a failing write. Production always passes the durable writer,
  ///     which creates a unique 0600 temp file, syncs it and renames it into place.
  ///   - readData: test seam for a failing read. Production always reads the file.
  init(
    directory: URL,
    now: @escaping @Sendable () -> Date = { Date() },
    writeData: @escaping @Sendable (Data, URL) throws -> Void = { data, url in
      try DurableJSONFile.write(data: data, to: url, tempPrefix: ".diary")
    },
    readData: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }
  ) {
    self.directory = directory
    self.fileURL = directory.appendingPathComponent(Self.fileName)
    self.now = now
    self.writeData = writeData
    self.readData = readData
  }

  static func production() -> DiagnosticsDiary {
    DiagnosticsDiary(directory: productionDirectory)
  }

  /// Launch work: load the file and prune it on the queue, whatever the privacy switches say.
  func activate() {
    queue.async { self.pruneAndPersist() }
  }

  /// The observation time is read here, on the caller's actor, so a take is stamped when its row
  /// was emitted rather than when the queue gets to it.
  func record(_ event: Event) {
    let observedAt = now()
    queue.async { self.merge(event, observedAt: observedAt) }
  }

  /// Records one settled meeting summary attempt (#4443) using caller-actor timestamping.
  func recordMeetingSummary(_ event: MeetingSummaryEvent) {
    let observedAt = now()
    queue.async { self.mergeMeetingSummary(event, observedAt: observedAt) }
  }

  /// #5331: records one key-up clear of a record chord's modifier; labels outside their closed
  /// sets are dropped.
  func recordChordModifierClear(role: String, receipt: String) {
    guard let entry = ChordModifierClearEntry(observedAt: now(), role: role, receipt: receipt)
    else { return }
    queue.async { self.mergeChordModifierClear(entry) }
  }

  /// Test seam: returns once every operation enqueued before it has run. Loads and prunes nothing
  /// itself, so a test can observe what a write or `activate` left on disk.
  func waitForPendingOperations() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      queue.async { continuation.resume() }
    }
  }

  /// The pruned diary as deterministic JSON, or nil when it is empty or unavailable. Runs after
  /// every record enqueued before it.
  func snapshot() async -> Data? {
    await withCheckedContinuation { continuation in
      queue.async { continuation.resume(returning: self.makeSnapshot()) }
    }
  }

  // MARK: - Queue-confined work

  /// False when an existing file could not be read this time: nothing may merge or prune then,
  /// so a passing read error can never let a write replace entries still on disk. The next call
  /// tries again. A file that reads but does not decode is corrupt, and the next write may
  /// replace it.
  @discardableResult
  private func loadIfNeeded() -> Bool {
    guard !isLoaded else { return true }
    DurableJSONFile.prepareDirectory(at: directory)
    DurableJSONFile.tightenFileIfPresent(at: fileURL)
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
      isLoaded = true
      return true
    }
    guard let data = try? readData(fileURL) else { return false }
    isLoaded = true
    guard let decoded = Self.decodeDocument(data) else {
      isUnavailable = true
      return true
    }
    entries = decoded.entries
    meetingSummaries = decoded.meetingSummaries
    chordModifierClears = decoded.chordModifierClears
    return true
  }

  private func merge(_ event: Event, observedAt: Date) {
    guard loadIfNeeded() else { return }
    var nextEntries = entries
    if let index = nextEntries.firstIndex(where: { $0.takeID == event.takeID }) {
      switch event.source {
      case .terminal: nextEntries[index].terminal = event.fields
      case .completed: nextEntries[index].completed = event.fields
      case .meetingSummary: return
      }
    } else {
      guard event.source != .meetingSummary else { return }
      nextEntries.append(
        Entry(
          takeID: event.takeID, firstObservedAt: observedAt,
          terminal: event.source == .terminal ? event.fields : nil,
          completed: event.source == .completed ? event.fields : nil))
    }
    let currentTime = now()
    nextEntries = Self.pruned(nextEntries, now: currentTime)
    let nextSummaries = Self.prunedMeetingSummaries(meetingSummaries, now: currentTime)
    let nextClears = Self.prunedChordModifierClears(chordModifierClears, now: currentTime)
    commit(nextEntries, nextSummaries, nextClears)
  }

  private func mergeMeetingSummary(_ event: MeetingSummaryEvent, observedAt: Date) {
    guard loadIfNeeded() else { return }
    var nextSummaries = meetingSummaries
    nextSummaries.append(MeetingSummaryEntry(observedAt: observedAt, summary: event.fields))
    let currentTime = now()
    let nextEntries = Self.pruned(entries, now: currentTime)
    nextSummaries = Self.prunedMeetingSummaries(nextSummaries, now: currentTime)
    let nextClears = Self.prunedChordModifierClears(chordModifierClears, now: currentTime)
    commit(nextEntries, nextSummaries, nextClears)
  }

  private func mergeChordModifierClear(_ entry: ChordModifierClearEntry) {
    guard loadIfNeeded() else { return }
    let currentTime = now()
    let nextEntries = Self.pruned(entries, now: currentTime)
    let nextSummaries = Self.prunedMeetingSummaries(meetingSummaries, now: currentTime)
    let nextClears = Self.prunedChordModifierClears(
      chordModifierClears + [entry], now: currentTime)
    commit(nextEntries, nextSummaries, nextClears)
  }

  private func commit(
    _ nextEntries: [Entry], _ nextSummaries: [MeetingSummaryEntry],
    _ nextClears: [ChordModifierClearEntry]
  ) {
    if persist(nextEntries, nextSummaries, nextClears) {
      entries = nextEntries
      meetingSummaries = nextSummaries
      chordModifierClears = nextClears
      isUnavailable = false
    }
  }

  @discardableResult
  private func pruneAndPersist() -> Bool {
    guard loadIfNeeded() else { return false }
    guard !isUnavailable else { return false }
    let currentTime = now()
    let nextEntries = Self.pruned(entries, now: currentTime)
    let nextSummaries = Self.prunedMeetingSummaries(meetingSummaries, now: currentTime)
    let nextClears = Self.prunedChordModifierClears(chordModifierClears, now: currentTime)
    guard
      nextEntries != entries || nextSummaries != meetingSummaries
        || nextClears != chordModifierClears
    else { return true }
    guard persist(nextEntries, nextSummaries, nextClears) else { return false }
    entries = nextEntries
    meetingSummaries = nextSummaries
    chordModifierClears = nextClears
    return true
  }

  private func makeSnapshot() -> Data? {
    guard pruneAndPersist(),
      !entries.isEmpty || !meetingSummaries.isEmpty || !chordModifierClears.isEmpty
    else { return nil }
    return try? Self.encode(
      entries, meetingSummaries: meetingSummaries, chordModifierClears: chordModifierClears)
  }

  private func persist(
    _ nextEntries: [Entry], _ nextSummaries: [MeetingSummaryEntry],
    _ nextClears: [ChordModifierClearEntry]
  ) -> Bool {
    guard
      let data = try? Self.encode(
        nextEntries, meetingSummaries: nextSummaries, chordModifierClears: nextClears)
    else { return false }
    do {
      try writeData(data, fileURL)
      return true
    } catch {
      return false
    }
  }

  // MARK: - Pure helpers

  /// Drops entries first seen more than seven days ago, then keeps the 20 newest, newest first
  /// (ties broken by take id so the order is deterministic).
  static func pruned(_ entries: [Entry], now: Date) -> [Entry] {
    let cutoff = now.addingTimeInterval(-maxAge)
    let fresh = entries.filter { $0.firstObservedAt >= cutoff }
    return Array(ordered(fresh).prefix(maxEntries))
  }

  /// Drops meeting summary entries older than seven days, then keeps the 20 newest (#4443).
  static func prunedMeetingSummaries(_ entries: [MeetingSummaryEntry], now: Date)
    -> [MeetingSummaryEntry]
  {
    let cutoff = now.addingTimeInterval(-maxAge)
    let fresh = entries.filter { $0.observedAt >= cutoff }
    return Array(orderedMeetingSummaries(fresh).prefix(maxEntries))
  }

  /// #5331: drops key-up clears older than seven days, then keeps the 20 newest, newest first.
  static func prunedChordModifierClears(_ entries: [ChordModifierClearEntry], now: Date)
    -> [ChordModifierClearEntry]
  {
    let cutoff = now.addingTimeInterval(-maxAge)
    let fresh = entries.filter { $0.observedAt >= cutoff }
    return Array(orderedChordModifierClears(fresh).prefix(maxEntries))
  }

  /// Newest first, ties broken by role then receipt, so every encoding is identical.
  static func orderedChordModifierClears(_ entries: [ChordModifierClearEntry])
    -> [ChordModifierClearEntry]
  {
    entries.sorted {
      if $0.observedAt != $1.observedAt { return $0.observedAt > $1.observedAt }
      return ($0.role, $0.receipt) < ($1.role, $1.receipt)
    }
  }

  /// Newest first, ties broken by take id, so every encoding of the same entries is identical.
  static func ordered(_ entries: [Entry]) -> [Entry] {
    entries.sorted {
      $0.firstObservedAt != $1.firstObservedAt
        ? $0.firstObservedAt > $1.firstObservedAt : $0.takeID < $1.takeID
    }
  }

  /// Newest first, ties broken deterministically by summary fields.
  static func orderedMeetingSummaries(_ entries: [MeetingSummaryEntry]) -> [MeetingSummaryEntry] {
    entries.sorted {
      if $0.observedAt != $1.observedAt { return $0.observedAt > $1.observedAt }
      return summarySortKey($0.summary) < summarySortKey($1.summary)
    }
  }

  private static func summarySortKey(_ fields: [String: DiagnosticsScalar]) -> String {
    fields.sorted { $0.key < $1.key }
      .map { "\($0.key)=\(String(describing: $0.value.propertyValue))" }
      .joined(separator: "|")
  }

  static func encode(
    _ entries: [Entry], meetingSummaries: [MeetingSummaryEntry] = [],
    chordModifierClears: [ChordModifierClearEntry] = []
  ) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    return try encoder.encode(
      Document(
        schemaVersion: schemaVersion, entries: entries,
        meetingSummaries: meetingSummaries.isEmpty ? nil : meetingSummaries,
        chordModifierClears: chordModifierClears.isEmpty ? nil : chordModifierClears))
  }

  /// Decodes a stored file, then re-validates every entry the same way a new row is checked, so a
  /// hand-edited or damaged file cannot carry an extra field or an unredacted value into a
  /// snapshot. Nil for unreadable JSON or an unsupported schema version.
  static func decodeDocument(_ data: Data) -> (
    entries: [Entry], meetingSummaries: [MeetingSummaryEntry],
    chordModifierClears: [ChordModifierClearEntry]
  )? {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let document = try? decoder.decode(Document.self, from: data),
      document.schemaVersion == schemaVersion
    else { return nil }
    var byTake: [String: Entry] = [:]
    for entry in document.entries where isHyphenatedUUID(entry.takeID) {
      guard byTake[entry.takeID] == nil else { continue }
      byTake[entry.takeID] = Entry(
        takeID: entry.takeID, firstObservedAt: entry.firstObservedAt,
        terminal: entry.terminal.map { revalidate($0, source: .terminal) },
        completed: entry.completed.map { revalidate($0, source: .completed) })
    }
    let summaries = (document.meetingSummaries ?? []).compactMap { entry -> MeetingSummaryEntry? in
      guard let fields = validatedMeetingSummaryFields(entry.summary.mapValues(\.propertyValue))
      else { return nil }
      return MeetingSummaryEntry(observedAt: entry.observedAt, summary: fields)
    }
    let clears = (document.chordModifierClears ?? []).compactMap {
      ChordModifierClearEntry(observedAt: $0.observedAt, role: $0.role, receipt: $0.receipt)
    }
    return (Array(byTake.values), summaries, clears)
  }

  static func decode(_ data: Data) -> [Entry]? {
    decodeDocument(data)?.entries
  }

  private static func revalidate(
    _ fields: [String: DiagnosticsScalar], source: Source
  ) -> [String: DiagnosticsScalar] {
    let sanitized = ObservabilityBootstrap.sanitizePostHogProperties(
      fields.mapValues(\.propertyValue))
    return project(source: source, sanitized)
  }
}
