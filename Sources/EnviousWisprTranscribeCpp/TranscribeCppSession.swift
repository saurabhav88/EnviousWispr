import CTranscribe
import Foundation
import os

/// #3735: the native boundary to transcribe.cpp (our fork `saurabhav88/transcribe.cpp`,
/// release `ew-5414-v0.6.0.1`). Mechanism only: no app policy lives in this module.
///
/// One `TranscribeCppSession` owns one native session, which owns its model
/// (`transcribe_open`). transcribe.cpp 0.x session calls are single-thread-at-a-time and
/// allow one `transcribe_run` in flight per model (`transcribe.h` threading notes), so
/// callers must serialize every call on a session. `requestAbort()` is the one method
/// that may be called from another thread while a run is in flight.
///
/// Internal: app code reaches native work only through `TranscribeCppExecutor.shared`,
/// which is the serializer these threading notes require.
final class TranscribeCppSession: @unchecked Sendable {
  private var handle: OpaquePointer?
  private let abortFlag = TranscribeCppAbortFlag()
  /// The model file this session loaded, for identity checks by callers.
  package let modelPath: String
  /// #5414: what the loaded model can do, from the family the native library reports for it.
  package let capabilities: TranscribeCppModelCapabilities

  /// Loads the GGUF at `modelPath` on Metal and opens a session that owns the model.
  package init(modelPath: String) throws {
    self.modelPath = modelPath
    var loadParams = transcribe_model_load_params()
    transcribe_model_load_params_init(&loadParams)
    loadParams.backend = TRANSCRIBE_BACKEND_METAL
    var session: OpaquePointer?
    let status = modelPath.withCString { path in
      transcribe_open(path, &loadParams, nil, &session)
    }
    guard status == TRANSCRIBE_OK, let session else {
      throw TranscribeCppError(status: status)
    }
    handle = session
    // #5414: the family is the model's own `general.architecture`, as the library loaded it,
    // never the file name. The string is model-owned: copied before anything can free it.
    capabilities = TranscribeCppModelCapabilities(
      family: TranscribeCppModelFamily(
        architecture: Self.repairedString(transcribe_model_arch_string(transcribe_get_model(session)))))
    // Abort is polled by the native run loop on the running thread; the flag is
    // lock-protected so `requestAbort()` may be called from any thread.
    transcribe_set_abort_callback(
      session,
      { userData in
        guard let userData else { return false }
        return Unmanaged<TranscribeCppAbortFlag>.fromOpaque(userData)
          .takeUnretainedValue().isRequested
      },
      Unmanaged.passUnretained(abortFlag).toOpaque())
  }

  deinit {
    close()
  }

  /// Frees the native session and its model. Callers must ensure no call is in flight.
  package func close() {
    guard let session = handle else { return }
    handle = nil
    transcribe_session_free(session)
  }

  /// Asks an in-flight run to stop at its next poll point. Safe from any thread.
  package func requestAbort() {
    abortFlag.set(true)
  }

  /// Clears a previous abort request before the next run.
  package func clearAbort() {
    abortFlag.set(false)
  }

  /// Language identification with a confidence (fork API `transcribe_whisper_detect_language`):
  /// the first 30 s window only (trimmed natively before preprocessing), log-softmax of the
  /// winner over the language tokens. #5414: a model without this capability throws
  /// `TranscribeCppCapabilityError.languageDetectionUnsupported` before any native call.
  package func detectLanguage(samples: [Float]) throws -> TranscribeCppLanguageObservation {
    let session = try liveHandle()
    guard capabilities.detectsLanguage else {
      throw TranscribeCppCapabilityError.languageDetectionUnsupported
    }
    guard !samples.isEmpty else { throw TranscribeCppError(status: TRANSCRIBE_ERR_INVALID_ARG) }
    var code = [CChar](repeating: 0, count: 16)
    var logProb: Float = 0
    // The native API trims to one model window itself, before preprocessing.
    let count = Int64(samples.count)
    let status = samples.withUnsafeBufferPointer { pcm in
      code.withUnsafeMutableBufferPointer { out in
        transcribe_whisper_detect_language(
          session, pcm.baseAddress, count, out.baseAddress, out.count, &logProb)
      }
    }
    guard status == TRANSCRIBE_OK else { throw TranscribeCppError(status: status) }
    let language = String(
      decoding: code.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    return TranscribeCppLanguageObservation(code: language, logProb: Double(logProb))
  }

  /// Transcribes 16 kHz mono Float32 audio in one native long-form run.
  ///
  /// #5414: a run that finished returns its text with a completion state. The native
  /// statuses `TRANSCRIBE_ERR_OUTPUT_TRUNCATED` (18) and `TRANSCRIBE_ERR_OUTPUT_REPETITION` (19)
  /// keep a readable partial result, so they return `.truncated` or `.repetition` with that
  /// text and its segments; an abort and every other status still throw `TranscribeCppError`.
  /// - Parameters:
  ///   - language: ISO code to force, or nil for the model's own detection.
  ///   - wordTimes: #5414: whether the result's segments carry their words
  ///     (`TranscribeCppModelCapabilities.timestampRequest(wordTimes:)`). No effect on Whisper.
  ///   - onProgress: optional progress observer, called on the running thread with
  ///     (done, total); installed only for this run, through the hook of the model's family
  ///     (Whisper: mel frames; Cohere Transcribe 2: audio samples, per finished piece). A model
  ///     with neither hook runs without progress.
  ///   - onInferenceEntered: called synchronously on the running thread immediately before
  ///     `transcribe_run`, after every preparatory step; a run refused earlier never calls it.
  ///   - shouldStop: the caller's cancellation, checked last, together with this session's
  ///     abort flag, immediately before that notification. A stopped run returns the aborted
  ///     status without notifying or entering native work.
  package func run(
    samples: [Float],
    language: String?,
    wordTimes: Bool = false,
    onProgress: ((Int64, Int64) -> Void)? = nil,
    onInferenceEntered: (() -> Void)? = nil,
    shouldStop: (() -> Bool)? = nil
  ) throws -> TranscribeCppRunResult {
    let session = try liveHandle()
    guard !samples.isEmpty else { throw TranscribeCppError(status: TRANSCRIBE_ERR_INVALID_ARG) }
    let timestamps = capabilities.timestampRequest(wordTimes: wordTimes)
    return try Self.performRun(
      capabilities: capabilities, onProgress: onProgress,
      installProgress: { hook, userData in
        Int32(Self.setProgress(hook, session, userData).rawValue)
      },
      decode: {
        var params = transcribe_run_params()
        transcribe_run_params_init(&params)
        switch timestamps {
        case .segments: params.timestamps = TRANSCRIBE_TIMESTAMPS_SEGMENT
        case .words: params.timestamps = TRANSCRIBE_TIMESTAMPS_WORD
        case nil: break
        }
        let count = Int32(clamping: samples.count)
        let status: transcribe_status = samples.withUnsafeBufferPointer { pcm in
          if let language {
            return language.withCString { code in
              params.language = code
              guard !(shouldStop?() ?? false), !abortFlag.isRequested else {
                return TRANSCRIBE_ERR_ABORTED
              }
              onInferenceEntered?()
              return transcribe_run(session, pcm.baseAddress, count, &params)
            }
          }
          params.language = nil
          guard !(shouldStop?() ?? false), !abortFlag.isRequested else {
            return TRANSCRIBE_ERR_ABORTED
          }
          onInferenceEntered?()
          return transcribe_run(session, pcm.baseAddress, count, &params)
        }
        return Int32(status.rawValue)
      },
      copyResult: { completion in
        self.copyResult(session, completion: completion, withWords: timestamps == .words)
      })
  }

  /// #5414: `run`'s control flow around its three native steps, which are injected so the
  /// default test lane exercises this exact code without a model (`TranscribeCppExecutorTests`).
  /// Installs the progress hook of the model's family only when there is an observer and the
  /// family has one (a refused install still throws, as before #5414); a family with no hook
  /// decodes without progress. Statuses 0, 18 and 19 return the copied result with their
  /// completion state; every other status, abort included, throws and copies nothing.
  /// - Parameters:
  ///   - installProgress: installs (non-nil user data) or clears (nil) `hook`; returns the raw
  ///     native status.
  ///   - decode: the native run; returns its raw status.
  ///   - copyResult: copies the session's result, called only for a result-bearing status.
  static func performRun(
    capabilities: TranscribeCppModelCapabilities,
    onProgress: ((Int64, Int64) -> Void)?,
    installProgress: (TranscribeCppModelCapabilities.ProgressHook, UnsafeMutableRawPointer?) -> Int32,
    decode: () -> Int32,
    copyResult: (TranscribeCppCompletion) -> TranscribeCppRunResult
  ) throws -> TranscribeCppRunResult {
    let progressHook = onProgress == nil ? nil : capabilities.progressHook
    let progressBox = progressHook == nil ? nil : onProgress.map(TranscribeCppProgressBox.init)
    if let progressHook, let progressBox {
      let installed = installProgress(
        progressHook, Unmanaged.passUnretained(progressBox).toOpaque())
      guard installed == TranscribeCppError.okStatus else {
        throw TranscribeCppError(rawStatus: installed)
      }
    }
    // The box must outlive the run: cleared here before it is released.
    defer {
      if let progressHook, progressBox != nil {
        _ = installProgress(progressHook, nil)
      }
      withExtendedLifetime(progressBox) {}
    }
    let status = decode()
    guard let completion = TranscribeCppCompletion(rawStatus: status) else {
      throw TranscribeCppError(rawStatus: status)
    }
    return copyResult(completion)
  }

  // MARK: - Private

  /// Installs (non-nil `userData`) or clears (nil) the progress callback of `hook`'s family.
  private static func setProgress(
    _ hook: TranscribeCppModelCapabilities.ProgressHook, _ session: OpaquePointer,
    _ userData: UnsafeMutableRawPointer?
  ) -> transcribe_status {
    switch (hook, userData) {
    case (.whisper, nil): transcribe_whisper_set_progress_callback(session, nil, nil)
    case (.whisper, let userData?):
      transcribe_whisper_set_progress_callback(
        session,
        { done, total, userData in
          guard let userData else { return }
          Unmanaged<TranscribeCppProgressBox>.fromOpaque(userData)
            .takeUnretainedValue().handler(done, total)
        }, userData)
    case (.cohereV2, nil): transcribe_cohere_v2_set_progress_callback(session, nil, nil)
    case (.cohereV2, let userData?):
      transcribe_cohere_v2_set_progress_callback(
        session,
        { done, total, userData in
          guard let userData else { return }
          Unmanaged<TranscribeCppProgressBox>.fromOpaque(userData)
            .takeUnretainedValue().handler(done, total)
        }, userData)
    }
  }

  private func liveHandle() throws -> OpaquePointer {
    guard let handle else { throw TranscribeCppError(status: TRANSCRIBE_ERR_INVALID_ARG) }
    return handle
  }

  /// Copies every borrowed native string before returning: they are valid only until
  /// the next run or `transcribe_session_free` on this session.
  private func copyResult(
    _ session: OpaquePointer, completion: TranscribeCppCompletion, withWords: Bool
  ) -> TranscribeCppRunResult {
    let text = Self.repairedString(transcribe_full_text(session))
    let detected = Self.repairedString(transcribe_detected_language(session))
    var segments: [TranscribeCppSegment] = []
    let segmentCount = transcribe_n_segments(session)
    if segmentCount > 0 {
      segments.reserveCapacity(Int(segmentCount))
      for index in 0..<segmentCount {
        var segment = transcribe_segment()
        transcribe_segment_init(&segment)
        guard transcribe_get_segment(session, index, &segment) == TRANSCRIBE_OK else { continue }
        segments.append(
          TranscribeCppSegment(
            startMs: segment.t0_ms, endMs: segment.t1_ms,
            text: Self.repairedString(segment.text),
            words: withWords ? copyWords(session, of: segment) : []))
      }
    }
    return TranscribeCppRunResult(
      text: text, detectedLanguage: detected.isEmpty ? nil : detected, segments: segments,
      completion: completion)
  }

  /// #5414: the words the library timed inside `segment`, copied like the segments.
  private func copyWords(
    _ session: OpaquePointer, of segment: transcribe_segment
  ) -> [TranscribeCppWord] {
    guard segment.n_words > 0 else { return [] }
    var words: [TranscribeCppWord] = []
    words.reserveCapacity(Int(segment.n_words))
    for index in segment.first_word..<(segment.first_word + segment.n_words) {
      var word = transcribe_word()
      transcribe_word_init(&word)
      guard transcribe_get_word(session, index, &word) == TRANSCRIBE_OK else { continue }
      words.append(
        TranscribeCppWord(
          startMs: word.t0_ms, endMs: word.t1_ms, text: Self.repairedString(word.text)))
    }
    return words
  }

  /// transcribe.cpp can emit invalid UTF-8 mid-string (#3705: 58 of 1,836 rows, mostly
  /// bn/hi), so decode with replacement and drop the replacement characters.
  static func repairedString(_ pointer: UnsafePointer<CChar>?) -> String {
    guard let pointer else { return "" }
    let length = strlen(pointer)
    let bytes = UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self)
    let decoded = String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)
    return decoded.replacingOccurrences(of: "\u{FFFD}", with: "")
  }
}

/// Native status mapped into Swift. `isAborted` distinguishes a requested stop.
public struct TranscribeCppError: Error, Equatable, Sendable, CustomStringConvertible {
  public let status: Int32
  public let message: String

  init(status: transcribe_status) {
    self.init(rawStatus: Int32(status.rawValue))
  }

  /// From a raw `transcribe_status` value (tests build native outcomes with it).
  init(rawStatus: Int32) {
    self.status = rawStatus
    self.message = String(cString: transcribe_status_string(rawStatus))
  }

  static var okStatus: Int32 { Int32(TRANSCRIBE_OK.rawValue) }
  static var abortedStatus: Int32 { Int32(TRANSCRIBE_ERR_ABORTED.rawValue) }
  static var outputTruncatedStatus: Int32 { Int32(TRANSCRIBE_ERR_OUTPUT_TRUNCATED.rawValue) }
  static var outputRepetitionStatus: Int32 { Int32(TRANSCRIBE_ERR_OUTPUT_REPETITION.rawValue) }

  public var isAborted: Bool { status == Int32(TRANSCRIBE_ERR_ABORTED.rawValue) }
  public var description: String { "transcribe.cpp status \(status): \(message)" }
}

/// One timed segment from the model's timestamp tokens, in run-relative milliseconds.
public struct TranscribeCppSegment: Sendable, Equatable {
  public let startMs: Int64
  public let endMs: Int64
  public let text: String
  /// #5414: the words the library timed in this segment, in order; empty unless the run asked
  /// for them, and when the library could not align the segment.
  public internal(set) var words: [TranscribeCppWord] = []
}

/// #5414: one timed word of a Cohere Transcribe 2 run, in run-relative milliseconds. In Japanese
/// and Chinese runs a word is one token. The library leaves out words that are only punctuation.
public struct TranscribeCppWord: Sendable, Equatable {
  public let startMs: Int64
  public let endMs: Int64
  public let text: String
}

/// #5414: how a finished native run ended. Only `.complete` means the model reached its end
/// of output; the other two carry the readable partial text the library kept.
public enum TranscribeCppCompletion: Sendable, Equatable {
  case complete
  /// `TRANSCRIBE_ERR_OUTPUT_TRUNCATED` (18): the decode hit the model's output budget.
  case truncated
  /// `TRANSCRIBE_ERR_OUTPUT_REPETITION` (19): the repeat guard stopped a looping decode.
  case repetition

  /// The result-bearing statuses; nil for every status that must throw.
  init?(status: transcribe_status) {
    self.init(rawStatus: Int32(status.rawValue))
  }

  /// From a raw `transcribe_status` value (tests check the mapping without the C module).
  init?(rawStatus: Int32) {
    switch rawStatus {
    case Int32(TRANSCRIBE_OK.rawValue): self = .complete
    case TranscribeCppError.outputTruncatedStatus: self = .truncated
    case TranscribeCppError.outputRepetitionStatus: self = .repetition
    default: return nil
    }
  }

  /// The native status an incomplete run returned; nil for `.complete`.
  package var incompleteStatus: Int32? {
    switch self {
    case .complete: nil
    case .truncated: TranscribeCppError.outputTruncatedStatus
    case .repetition: TranscribeCppError.outputRepetitionStatus
    }
  }
}

public struct TranscribeCppRunResult: Sendable, Equatable {
  public let text: String
  /// Native auto-detected language; nil whenever a language was forced.
  public let detectedLanguage: String?
  public let segments: [TranscribeCppSegment]
  /// #5414: whether the run reached the model's end of output. Never `.complete` for a
  /// shortened run, so callers that cannot use partial text can refuse it.
  public let completion: TranscribeCppCompletion
  /// #3801: trailing segments the silent-tail filter removed from this decode; `nil` until the
  /// ASR boundary filters it (native results never carry a count).
  package var silentTailDropped: Int? = nil

  /// #3801: lets the ASR module return a shortened copy of a native result
  /// (`WhisperSilentTailFilter`); the memberwise initializer is internal to this module.
  /// #5414: a copy of a run passes its `completion` on, or a shortened run reads complete.
  package init(
    text: String, detectedLanguage: String?, segments: [TranscribeCppSegment],
    silentTailDropped: Int? = nil, completion: TranscribeCppCompletion = .complete
  ) {
    self.text = text
    self.detectedLanguage = detectedLanguage
    self.segments = segments
    self.silentTailDropped = silentTailDropped
    self.completion = completion
  }

  /// #5414: this result if the run completed; otherwise the exact `TranscribeCppError` the
  /// session threw for that status before it returned partial text. For callers whose
  /// behaviour must not change for an incomplete run (every Whisper consumer).
  package func requireComplete() throws -> TranscribeCppRunResult {
    guard let status = completion.incompleteStatus else { return self }
    throw TranscribeCppError(rawStatus: status)
  }
}

/// #5414: the model family the native library reports for a loaded model
/// (`transcribe_model_arch_string`, the GGUF `general.architecture`).
public enum TranscribeCppModelFamily: Sendable, Hashable {
  case whisper
  /// Cohere Transcribe 2 (`cohere_v2`).
  case cohereV2
  case other(String)

  init(architecture: String) {
    switch architecture {
    case "whisper": self = .whisper
    case "cohere_v2": self = .cohereV2
    default: self = .other(architecture)
    }
  }
}

/// #5414: what a loaded model can do, derived only from its family.
public struct TranscribeCppModelCapabilities: Sendable, Hashable {
  /// The fork progress hook a family has, if any.
  enum ProgressHook: Sendable { case whisper, cohereV2 }

  public let family: TranscribeCppModelFamily

  package init(family: TranscribeCppModelFamily) { self.family = family }

  /// `transcribe_whisper_detect_language` (Whisper only).
  public var detectsLanguage: Bool { family == .whisper }
  /// A run can report progress (Whisper seek frames, Cohere Transcribe 2 audio samples).
  public var reportsProgress: Bool { progressHook != nil }

  /// What a run asks the library to time, where it differs from the library's default.
  enum TimestampRequest: Sendable { case segments, words }

  /// Nil leaves the request as `transcribe_run_params_init` made it (every Whisper run). The
  /// default makes Cohere Transcribe 2 align every word (`TRANSCRIBE_TIMESTAMPS_AUTO` resolves to
  /// `WORD`), so a run that wants no word times asks for segments: the alignment reads the
  /// finished text and encoder output and never changes them.
  func timestampRequest(wordTimes: Bool) -> TimestampRequest? {
    switch family {
    case .cohereV2: wordTimes ? .words : .segments
    case .whisper, .other: nil
    }
  }

  var progressHook: ProgressHook? {
    switch family {
    case .whisper: .whisper
    case .cohereV2: .cohereV2
    case .other: nil
    }
  }
}

/// #5414: an operation the loaded model cannot do. Raised before any native call.
public enum TranscribeCppCapabilityError: Error, Equatable, Sendable {
  /// Language detection on a model without it: never answered with a guess.
  case languageDetectionUnsupported
}

public struct TranscribeCppLanguageObservation: Sendable, Equatable {
  public let code: String
  /// Log-probability over the language tokens; `exp(logProb)` is in 0...1.
  public let logProb: Double
}

final class TranscribeCppAbortFlag: @unchecked Sendable {
  private let lock = OSAllocatedUnfairLock(initialState: false)
  var isRequested: Bool { lock.withLock { $0 } }
  func set(_ value: Bool) { lock.withLock { $0 = value } }
}

final class TranscribeCppProgressBox: @unchecked Sendable {
  let handler: (Int64, Int64) -> Void
  init(_ handler: @escaping (Int64, Int64) -> Void) { self.handler = handler }
}
