/// #5414: the languages Cohere Transcribe 2 was trained for, both sizes. The only copy of the
/// list: the language lock, the engine's language hint and the mismatch question read it.
public enum CohereLanguages {
  public static let codes: Set<String> = [
    "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
  ]
}
