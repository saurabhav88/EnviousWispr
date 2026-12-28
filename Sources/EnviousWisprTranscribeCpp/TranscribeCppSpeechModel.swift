import CTranscribe
import Foundation

/// #1780: the native speech detector (Silero), one loaded model plus one stream session.
///
/// One owner calls it one call at a time (the detector actor): a native session is not thread
/// safe. It does not go through `TranscribeCppExecutor`, because live detection must not wait
/// behind a Whisper run. It is a CPU model of its own, never the same model as a
/// `transcribe_run`. It is freed with its detector, and a quit with one alive exits cleanly
/// (#1780 plan §2.5 item 4).
package final class TranscribeCppSpeechModel: @unchecked Sendable {
  private let model: OpaquePointer
  private let session: OpaquePointer

  /// Loads the GGUF at `modelPath` on the CPU and opens a one-thread stream session.
  package init(modelPath: String) throws {
    var loadParams = transcribe_model_load_params()
    transcribe_model_load_params_init(&loadParams)
    loadParams.backend = TRANSCRIBE_BACKEND_CPU
    var loaded: OpaquePointer?
    let loadStatus = modelPath.withCString { path in
      transcribe_model_load_file(path, &loadParams, &loaded)
    }
    guard loadStatus == TRANSCRIBE_OK, let loaded else {
      transcribe_model_free(loaded)
      throw TranscribeCppError(status: loadStatus)
    }
    var sessionParams = transcribe_vad_session_params()
    transcribe_vad_session_params_init(&sessionParams)
    sessionParams.n_threads = 1
    var opened: OpaquePointer?
    let sessionStatus = transcribe_vad_session_init(loaded, &sessionParams, &opened)
    guard sessionStatus == TRANSCRIBE_OK, let opened else {
      transcribe_model_free(loaded)
      throw TranscribeCppError(status: sessionStatus)
    }
    model = loaded
    session = opened
  }

  deinit {
    transcribe_vad_session_free(session)
    transcribe_model_free(model)
  }

  /// Feeds the next samples of the stream (16 kHz mono) and returns one speech probability for
  /// each 512-sample frame completed by them; a part frame waits for the next call.
  package func probabilities(_ samples: [Float]) throws -> [Float] {
    let fed = samples.withUnsafeBufferPointer { pcm in
      transcribe_vad_stream_feed(session, pcm.baseAddress, Int32(clamping: pcm.count))
    }
    guard fed == TRANSCRIBE_OK else { throw TranscribeCppError(status: fed) }
    var result = transcribe_vad_result()
    transcribe_vad_result_init(&result)
    let read = transcribe_vad_get_result(session, &result)
    guard read == TRANSCRIBE_OK else { throw TranscribeCppError(status: read) }
    guard result.n_probs > 0, let first = transcribe_vad_probs(session) else { return [] }
    // The pointer is valid only until the next call on the session: copied now.
    return Array(UnsafeBufferPointer(start: first, count: Int(result.n_probs)))
  }

  /// Starts a new stream: model state, part frame and frame count are cleared.
  package func reset() {
    transcribe_vad_stream_reset(session)
  }
}
