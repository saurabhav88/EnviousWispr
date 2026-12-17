import EnviousWisprCore

/// Whether launch may warm the selected speech engine (#4528).
///
/// Warming Parakeet on a Mac without the model downloads it (ParakeetUpgradeCoordinator row C,
/// `foregroundUltra`). On a first launch the selected backend is only the default, so an
/// ungated warm fetched the full Parakeet model while Setup was still on Welcome, before the
/// person chose an engine; a person who then picked Whisper got a download they never asked
/// for (fresh-Mac UAT 2026-11-13). Until first-run Setup completes, Setup owns every speech
/// download and warm-up (`OnboardingDownloads.startSpeech`, the Getting ready warm), the same
/// rule the EG-1 upgrade, the word check and the Learn-from-edits judge already follow.
enum LaunchEngineWarm {
  static func allowed(selectedBackend: ASRBackendType, onboardingState: OnboardingState) -> Bool {
    guard onboardingState == .completed else { return false }
    switch selectedBackend {
    // #5414: Cohere warms here too. Its load reads the installed file and never downloads.
    case .parakeet, .cohere: return true
    // Whisper warms through its own setup path, not this one.
    case .whisper: return false
    }
  }

  /// #4837: whether an admitted Parakeet download loads the engine now. Only for a Mac whose
  /// Setup has finished (Setup warms for itself before that) and only while Parakeet is both
  /// selected and the active engine, so a Whisper user's background Parakeet fetch loads nothing.
  static func allowedAfterDownload(
    selectedBackend: ASRBackendType, activeBackend: ASRBackendType,
    onboardingState: OnboardingState
  ) -> Bool {
    allowed(selectedBackend: selectedBackend, onboardingState: onboardingState)
      && selectedBackend == .parakeet && activeBackend == .parakeet
  }
}
