import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprServices
import Foundation

/// PR8 of #763 — routes audio engine + route-change events to the active pipeline;
/// installs the interruption/error/VAD callbacks on `audioCapture` at
/// construction time.
///
/// Lifetime: held by `DictationRuntime`, which is `@State` on
/// `EnviousWisprApp`, so the router lives for the app's lifetime. No `deinit`
/// cleanup: same shape as the prior the former root state code, where these observer
/// blocks and callback slots persisted for the full app lifetime. Tests use
/// fresh spy mocks, so test-side cleanup is not required either.
@MainActor
final class AudioEventRouter {
  let drivers: DictationDriverRoster

  let resolveActiveCaptureBackend: @MainActor () -> ASRBackendType?

  init(
    audioCapture: any AudioCaptureInterface,
    drivers: DictationDriverRoster,
    resolveActiveCaptureBackend: @escaping @MainActor () -> ASRBackendType?
  ) {
    self.drivers = drivers
    self.resolveActiveCaptureBackend = resolveActiveCaptureBackend

    audioCapture.onEngineInterrupted = { [weak self] cause in
      guard let self else { return }
      // #5414: one entry per family in roster order, so the log line and the breadcrumb keys
      // read exactly as they did with two named engines (`parakeet=…, whisper=…`).
      let states = self.drivers.families.map { ($0, self.drivers.driver(for: $0).state) }
      let summary = states.map { "\($0.0.rawValue)=\($0.1)" }.joined(separator: ", ")
      Task {
        await AppLogger.shared.log(
          "[AudioEventRouter] Audio onEngineInterrupted — \(summary)",
          level: .info, category: "Audio"
        )
      }
      var data: [String: String] = [:]
      for (family, state) in states { data[Self.stateKey(family)] = "\(state)" }
      SentryBreadcrumb.add(
        stage: "audio", message: "Audio engine interrupted", level: .error,
        data: data)
      if let backend = self.resolveActiveCaptureBackend() {
        self.drivers.driver(for: backend).handleEngineInterruption(cause)
      }
    }

    // Kernel-owned path: leave a preinstalled single-slot owner intact.
    // If unclaimed, install the legacy App-router fallback.
    if audioCapture.onVADAutoStop == nil {
      audioCapture.onVADAutoStop = { [weak self] in
        guard let self else { return }
        // The first recording driver in roster order (Parakeet before Whisper, as before).
        if let recording = self.drivers.all.first(where: { $0.state == .recording }) {
          Task { await recording.stopAndTranscribe() }
        }
      }
    }

    // #1224 (#1543): the "auto-stop unavailable" notice is now bound directly
    // on the shared `CaptureVADSignalSource` in `WisprBootstrapper` (the VAD
    // source reports a typed readiness fact; the App shell authors the copy),
    // so the former capture-callback arm for that notice is gone.
  }

  /// The breadcrumb key of one engine's state, spelled out because Sentry triage queries read
  /// these names (`HeartPathBreadcrumbLiteralsTests`).
  private static func stateKey(_ family: ASRBackendType) -> String {
    switch family {
    case .parakeet: "parakeet_state"
    case .whisper: "whisper_state"
    case .cohere: "cohere_state"
    }
  }
}
