import Foundation

/// Copy for Settings search (#3482 plan §3.3, §3.5): the field, the dropdown and the Find
/// Settings command, plus the result labels of places whose interface title is only known at run
/// time. German ships with the English in the same catalog.
enum SettingsSearchCopy {
  static let placeholder = LocalizedStringResource(
    "Search settings", comment: "Settings sidebar: placeholder in the search field.")
  /// The same "Clear search" the Snippets and Your Words searches use.
  static let clear = LocalizedStringResource("Clear search")
  static let findSettings = LocalizedStringResource(
    "Find Settings",
    comment: "Edit menu: moves the cursor into the Settings search field (Command-F).")
  static let returnHint = LocalizedStringResource(
    "Return", comment: "Settings search: key hint on the selected result; Return opens it.")

  /// "Matches “Parakeet”": why a result was found when its visible title does not say so. The
  /// word is shown exactly as it was written in the vocabulary or interface, never the query.
  static func matches(_ word: String) -> String {
    String(
      localized: "Matches “\(word)”",
      comment: "Settings search result: the word that found this setting. %@ is that word.")
  }

  /// "No settings match “mic”."
  static func noResults(_ query: String) -> String {
    String(
      localized: "No settings match “\(query)”.",
      comment: "Settings search: shown when nothing matches. %@ is what the person typed.")
  }

  /// Spoken after typing pauses.
  static func resultCount(_ count: Int) -> String {
    String(
      localized: "\(count) settings found",
      comment: "Settings search, VoiceOver: how many results the search shows.")
  }

  /// Spoken when a search result opens its place: "Showing Pause duration".
  static func arrived(_ title: String) -> String {
    String(
      localized: "Showing \(title)",
      comment: "Settings search, VoiceOver: the place the chosen result opened. %@ is its name.")
  }

  /// Spoken when the chosen place is hidden and its declared fallback opened instead:
  /// "Showing Stop recording on silence for Pause duration".
  static func arrivedAtFallback(landed: String, chosen: String) -> String {
    String(
      localized: "Showing \(landed) for \(chosen)",
      comment:
        "Settings search, VoiceOver: the chosen setting is hidden right now, so the setting that shows it opened. The first %@ is the place opened, the second the chosen result.")
  }

  /// The line shown on the highlighted row when the chosen control is hidden until a switch is
  /// on: "Turn on “Stop recording on silence” to show “Pause duration”." The first %@ is the
  /// control that opened, the second the chosen result.
  static func turnOnToShow(landed: String, chosen: String) -> String {
    String(
      localized: "Turn on “\(landed)” to show “\(chosen)”.",
      comment:
        "Settings search, shown beside the highlighted row: the chosen setting is hidden until this switch is on. The first %@ is the switch, the second the chosen setting.")
  }

  /// "Choose “OpenAI” to show “OpenAI API Key”.": the chosen control appears once another option
  /// is picked.
  static func chooseToShow(option: String, chosen: String) -> String {
    String(
      localized: "Choose “\(option)” to show “\(chosen)”.",
      comment:
        "Settings search, shown beside the highlighted row: the chosen setting is hidden until this option is picked. The first %@ is the option, the second the chosen setting.")
  }

  /// "Turn on “Enable AI Polish”, then choose “OpenAI” to show “OpenAI API Key”."
  static func turnOnThenChooseToShow(landed: String, option: String, chosen: String) -> String {
    String(
      localized: "Turn on “\(landed)”, then choose “\(option)” to show “\(chosen)”.",
      comment:
        "Settings search, shown beside the highlighted row: the chosen setting needs this switch on and then this option picked. The first %@ is the switch, the second the option, the third the chosen setting.")
  }

  /// "Choose “OpenAI”, then “API key”, to show “OpenAI API Key”.": two picks, the second one
  /// inside the first (OpenAI keeps a saved ChatGPT plan choice, which hides the key field).
  static func chooseThenToShow(option: String, then second: String, chosen: String) -> String {
    String(
      localized: "Choose “\(option)”, then “\(second)”, to show “\(chosen)”.",
      comment:
        "Settings search, shown beside the highlighted row: the chosen setting needs two options picked in turn. The first %@ is the first option, the second the next option, the third the chosen setting.")
  }

  /// "Turn on “Enable AI Polish”, choose “OpenAI”, then “API key”, to show “OpenAI API Key”."
  static func turnOnChooseThenToShow(
    landed: String, option: String, then second: String, chosen: String
  ) -> String {
    String(
      localized: "Turn on “\(landed)”, choose “\(option)”, then “\(second)”, to show “\(chosen)”.",
      comment:
        "Settings search, shown beside the highlighted row: the chosen setting needs this switch on, then two options picked in turn. The first %@ is the switch, the second the first option, the third the next option, the fourth the chosen setting.")
  }

  /// "Select the question mark beside “Language” to find “Reset suggestions”.": the chosen action
  /// sits inside the highlighted row's help.
  static func findInHelp(row: String, chosen: String) -> String {
    String(
      localized: "Select the question mark beside “\(row)” to find “\(chosen)”.",
      comment:
        "Settings search, shown beside the highlighted row: the chosen action is inside this row's question mark help. The first %@ is the row, the second the chosen action.")
  }

  /// Spoken when the arrival also carries the hint: "Showing Stop recording on silence for Pause
  /// duration. Turn on “Stop recording on silence” to show “Pause duration”."
  static func arrivedWithHint(_ arrival: String, hint: String) -> String {
    String(
      localized: "\(arrival). \(hint)",
      comment:
        "Settings search, VoiceOver: what the chosen result opened, then the line that says how to reach the chosen setting. Both %@ are sentences.")
  }

  /// Result labels for searchable places whose map title is dynamic and has no fixed context
  /// (orchestrator-approved table, docs/audits/2026-10-07-settings-search-chunk4-labels.md).
  /// `SettingsSearchPresentationTests` requires every such place to have one.
  enum Label {
    static let currentEngine = LocalizedStringResource(
      "Current speech model",
      comment: "Settings search result: the heading that names the speech model in use.")
    static let microphoneInList = LocalizedStringResource(
      "Microphone in the list",
      comment: "Settings search result: one microphone in the Input device list.")
    static let inputs = LocalizedStringResource(
      "Input 1, Input 2…",
      comment: "Settings search result: the inputs of a microphone with several inputs.")
    static let listenToSound = LocalizedStringResource(
      "Listen to the sound",
      comment: "Settings search result: plays a recording chime so you can hear it.")
    static let fileSteps = LocalizedStringResource(
      "File transcription steps",
      comment: "Settings search result: the steps of Transcribe a File.")
    static let provider = LocalizedStringResource(
      "AI Polish provider",
      comment: "Settings search result: the model card that chooses who polishes the text.")
    static let providerSettings = LocalizedStringResource(
      "Settings for the chosen provider",
      comment: "Settings search result: the setup section of the chosen AI Polish provider.")
    static let testModel = LocalizedStringResource(
      "Test that the model is live",
      comment: "Settings search result: re-checks that the local polish model answers.")
    static let appleIntelligenceStatus = LocalizedStringResource(
      "Apple Intelligence status",
      comment: "Settings search result: whether Apple Intelligence is available on this Mac.")
    static let ollamaModel = LocalizedStringResource(
      "Download a model for Ollama",
      comment: "Settings search result: downloads a model for the Ollama provider.")
    static let getAPIKey = LocalizedStringResource(
      "Get an API key",
      comment: "Settings search result: link to the chosen cloud provider's API key page.")
    static let appLanguages = LocalizedStringResource(
      "Available interface languages",
      comment: "Settings search result: the languages the app itself can be shown in.")
  }
}
