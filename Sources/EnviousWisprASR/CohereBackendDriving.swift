import EnviousWisprCore

/// #5414: what dictation asks of the Cohere engine. One backend serves both sizes and holds at
/// most one of them in memory. The kernel adapter, the engine switch, recovery and file import
/// drive it through this protocol; tests inject a fake.
package protocol CohereBackendDriving: Actor {
  /// The selected model is loaded, warmed and admits decodes.
  var isReady: Bool { get }
  /// `SpeechModelID.cohereLarge` or `.cohereSmall`: the model the next load uses.
  var selectedModel: SpeechModelID { get }
  /// Milliseconds of the last silent warm-up decode, nil until one completed.
  var lastWarmupInferenceMs: Int? { get }

  /// Picks the size. When the other size is loaded or loading, its model is physically freed
  /// before this returns, so two sizes are never in memory together. Loads nothing. The
  /// same size again does nothing. A model that is not a Cohere model is a programming error.
  func select(_ model: SpeechModelID) async

  /// Single-flight load and warm-up of the selected model. Returns only when `isReady`; throws
  /// `ASRError.notReady` while parked or when the model is not installed.
  func prepare() async throws

  /// One decode of the whole recording. A run the engine cut short or stopped for repetition
  /// returns the text it kept with `ASRResult.incomplete` set (the text may be empty); every
  /// other failure throws. `modelID` names the size that ran. Cancellation throws
  /// `CancellationError` only after the native run physically ended. `wordTimes` asks for the
  /// times of the words and segments (a file); dictation reads neither and passes false. It has
  /// no default, so every caller says which. The text is the same either way.
  func transcribe(
    audioSamples: [Float], options: TranscriptionOptions, wordTimes: Bool,
    onInferenceEntered: ASRInferenceEntryObserver?
  ) async throws -> ASRResult

  func unload() async
  /// Engine switch away from Cohere: refuses every later load until `unpark()`, then unloads;
  /// returns once every native session its loads opened is closed.
  func park() async -> UnloadReceipt
  /// Cohere is the active engine again; loads are admitted. Loads nothing itself.
  func unpark() async
  /// Installs the authorizer a memory-pressure unload runs under, then starts the monitor.
  /// Until it ran, `prepare()` waits. The closure returns whether it ran the teardown; the
  /// teardown returns whether the model was really unloaded.
  func bindMemoryPressure(
    authorizer: @escaping @Sendable (_ teardown: @escaping @Sendable () async -> Bool) async -> Bool
  ) async
}
