import EnviousWisprAppKitTestSupport
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// Settings search word matching (#3482 plan §3.2, §3.2a, §3.7a). When this fails, the user types
/// "mic" or "Tastenkürzel ändern" into Settings search and does not see the setting they meant.
///
/// The expectations are the plan's §18.1 and §18.1b tables, written before the matcher existed.
/// Plan ids that the Settings Map renamed are renamed here, never re-derived from search output:
/// openAIKey, geminiKey, claudeKey → apiKey.openAI, apiKey.gemini, apiKey.claude;
/// recordingKeybind → recordKeybind; removeFillerWords → fillerRemoval;
/// transcriptionEngine.parakeet / .whisper → transcriptionEngine.fast / .allLanguages;
/// learnFromEdits → selfLearningDictionary; aiPolishEngine.ollama → aiPolishProvider.ollama;
/// exportWords → yourWords.export; playRecordingSounds → recordingChimes.
@Suite("Settings search matching (#3482)", .tags(.productOutcome, .localParallel))
struct SettingsSearchMatchingTests {
  /// Interface text from the built app's compiled catalog, the copy users actually read; English
  /// and German resolve the same way the Settings Map export does.
  static let builtCatalog = SettingsSearchIndex.Copy(
    title: { title, language in
      switch title {
      case .resource(let resource): try? SettingsMapExportTests.resolve(resource, language)
      case .verbatim(let name): name
      case .dynamic: nil
      }
    },
    description: { description, language in
      switch description {
      case .resource(let resource): try? SettingsMapExportTests.resolve(resource, language)
      case .runtime: nil
      }
    })

  static func index(_ appLanguage: String, preferred: [String] = []) throws -> SettingsSearchIndex {
    try SettingsSearchIndex.load(
      appLanguage: appLanguage, preferredLanguages: preferred, copy: builtCatalog
    ).get()
  }

  static let english = Result { try index("en", preferred: ["en-US"]) }
  static let german = Result { try index("de", preferred: ["de-DE", "en-US"]) }
  static let french = Result { try index("fr", preferred: ["fr-FR", "en-US"]) }
  static let spanish = Result { try index("es", preferred: ["es-MX", "en-US"]) }

  static func search(_ query: String, _ language: String) throws -> [SettingsSearchResult] {
    let index =
      switch language {
      case "de": german
      case "fr": french
      case "es": spanish
      default: english
      }
    return try index.get().results(for: query)
  }

  struct Row: CustomTestStringConvertible, Sendable {
    let language: String
    let query: String
    let first: String?
    var alsoInTopFive: [String] = []
    /// The word leg's own first answer where the meaning pass then puts `first` on top.
    var wordLegFirst: String?
    var testDescription: String { "\(language): \(query)" }
  }

  /// Plan §18.1 rows the word leg answers on its own. Adjusted to the Settings Map, never to search
  /// output: Theme's choices are entries now, so "dark"/"dunkel" expect the Dark choice, which
  /// arrives on the same Theme row; the AI Polish provider list has one entry per provider, so
  /// "openai" expects the OpenAI provider first and its key in the top five; the plan's
  /// OpenAI-specific model entry has no subject (one shared polishModel setting).
  static let queryTable: [Row] = [
    Row(language: "en", query: "mic", first: "inputDevice", alsoInTopFive: ["micReadiness"]),
    Row(language: "en", query: "dark", first: "theme.dark", alsoInTopFive: ["theme.system"]),
    Row(language: "en", query: "silence", first: "stopOnSilence", alsoInTopFive: ["pauseDuration"]),
    Row(
      language: "en", query: "api key", first: "apiKey.openAI",
      alsoInTopFive: ["apiKey.gemini", "apiKey.claude"]),
    Row(language: "en", query: "filler", first: "fillerRemoval"),
    Row(language: "en", query: "dock", first: "showInDock"),
    Row(language: "en", query: "clipboard restore", first: "restoreClipboard"),
    Row(language: "en", query: "zzqx", first: nil),
    Row(language: "de", query: "mikro", first: "inputDevice", alsoInTopFive: ["micReadiness"]),
    Row(language: "de", query: "dunkel", first: "theme.dark"),
    Row(language: "de", query: "dark", first: "theme.dark"),
    Row(language: "de", query: "stille", first: "stopOnSilence"),
    Row(language: "de", query: "Bluetooth", first: "bluetoothGuide"),
    Row(
      language: "de", query: "openai", first: "aiPolishProvider.openAI",
      alsoInTopFive: ["apiKey.openAI"]),
    Row(language: "en", query: "parakeet", first: "transcriptionEngine.fast"),
    // #5414: the row is titled with the model's name, and in the word leg a choice's title words
    // lead a typo to its setting first; the finished search shows the model first.
    Row(
      language: "en", query: "parakeat", first: "transcriptionEngine.fast",
      alsoInTopFive: ["transcriptionEngine"], wordLegFirst: "transcriptionEngine"),
    // #5007: the Self-Learning tab's own title now answers this; its first row is the switch.
    Row(language: "en", query: "self-learning", first: "dictionary.tab.selfLearning"),
    Row(language: "en", query: "ollama", first: "aiPolishProvider.ollama"),
    Row(language: "en", query: "microfone", first: "inputDevice"),
    Row(language: "de", query: "parakeet", first: "transcriptionEngine.fast"),
    // #3973 C3: a bare engine name is dictation's; naming the meeting setting finds its choice.
    Row(language: "en", query: "meeting parakeet", first: "meetingTranscriptEngine.parakeet"),
    Row(language: "en", query: "meeting whisper", first: "meetingTranscriptEngine.whisper"),
    Row(
      language: "en", query: "meeting cohere large", first: "meetingTranscriptEngine.cohereLarge"),
    Row(
      language: "en", query: "meeting cohere small", first: "meetingTranscriptEngine.cohereSmall"),
    Row(language: "de", query: "selbstlernend", first: "selfLearningDictionary"),
  ]

  /// Plan §18.1b sentences the word leg answers on its own. Known regressions, not held-out
  /// evidence.
  static let sentenceTable: [Row] = [
    Row(language: "en", query: "turn off the sound", first: "recordingChimes"),
    Row(language: "de", query: "bei einer Sprechpause aufhören", first: "stopOnSilence"),
    // #5007: the retired Quick Add tab's phrases moved to the first Quick Add step on Help.
    Row(language: "en", query: "how do I add words from another app", first: "quickAdd.step1"),
    Row(
      language: "es", query: "cómo añadir palabras al diccionario desde otra app",
      first: "quickAdd.step1"),
  ]

  /// Plan §18.1 / §18.1b rows the measured winner answers with BOTH legs, words plus the meaning
  /// pass (§3.7a; the word leg alone put the right place first for 73% of the Phase 0 practice
  /// searches, both legs 82%). Word results here are the bench's own (see
  /// SettingsSearchBenchParityTests), so these rows are checked once the meaning pass is wired.
  /// Founder decision 2026-10-07 (#3482 §18, option 1a): the measured winner's answers are the
  /// expected ones; the plan's original first places stay in the top five where the winner keeps
  /// them, and "WhisperKit" joined the All Languages engine's reviewed words. A change to any row
  /// is a ranking change for the founder, not a tuning edit.
  /// Founder decision 2026-12-15 (#5406): a bare "shortcut" shows the recording shortcut first
  /// (`SettingsSearchIndex.chosenFirst`); "keyboard shortcut" still finds Quick Add's card.
  static let bothLegsTable: [Row] = [
    Row(
      language: "en", query: "shortcut", first: "recordKeybind",
      alsoInTopFive: ["quickAdd.shortcut"]),
    Row(language: "de", query: "Shortcut", first: "recordKeybind"),
    Row(language: "en", query: "shortcuts", first: "recordKeybind"),
    Row(language: "de", query: "Tastenkürzel", first: "recordKeybind"),
    Row(language: "fr", query: "raccourci", first: "recordKeybind"),
    Row(language: "fr", query: "raccourcis", first: "recordKeybind"),
    Row(language: "es", query: "atajo", first: "recordKeybind"),
    Row(language: "es", query: "atajos", first: "recordKeybind"),
    Row(language: "en", query: "keyboard shortcut", first: "quickAdd.shortcut"),
    Row(
      language: "de", query: "kürzel", first: "yourWords.category.acronym",
      alsoInTopFive: ["recordKeybind"]),
    Row(language: "en", query: "whisperkit", first: "transcriptionEngine.allLanguages"),
    Row(
      language: "en", query: "quiet", first: "mediaDuringDictation.lower",
      alsoInTopFive: ["stopOnSilence"]),
    Row(
      language: "en", query: "export", first: "snippets.export",
      alsoInTopFive: ["yourWords.export"]),
    Row(
      language: "en", query: "make it stop when I pause", first: "mediaDuringDictation.pause",
      alsoInTopFive: ["stopOnSilence"]),
    Row(
      language: "en", query: "use a different microphone", first: "dictation.tab.microphone",
      alsoInTopFive: ["inputDevice"]),
    Row(
      language: "de", query: "ein anderes Mikrofon verwenden", first: "aiPolish.whyUse.egOne",
      alsoInTopFive: ["inputDevice"]),
    Row(
      language: "de", query: "den Signalton ausschalten", first: "recordingChime",
      alsoInTopFive: ["recordingChimes"]),
    Row(
      language: "en", query: "how do I change the shortcut", first: "quickAdd.shortcut",
      alsoInTopFive: ["recordKeybind"]),
    Row(
      language: "de", query: "Tastenkürzel ändern", first: "quickAdd.shortcut",
      alsoInTopFive: ["recordKeybind"]),
    Row(language: "en", query: "sign in with chatgpt", first: "openAIAuthMode"),
    Row(language: "de", query: "mit chatgpt anmelden", first: "openAIAuthMode"),
    Row(
      language: "de", query: "api-schlüssel", first: "apiKey.openAI",
      alsoInTopFive: ["openAIAuthMode"]),
  ]

  /// Word-leg rows whose answer the meaning pass changes (founder decision 2026-10-07, option
  /// 1a): with both legs these are expected instead of the word-leg row of the same search.
  static let bothLegsOverrides: [Row] = [
    Row(
      language: "en", query: "microfone", first: "dictation.tab.microphone",
      alsoInTopFive: ["inputDevice.device"]),
    Row(
      language: "en", query: "turn off the sound", first: "mediaDuringDictation.mute",
      alsoInTopFive: ["recordingChimes"]),
  ]

  @Test("each §18.1 search shows the expected setting first", arguments: queryTable)
  func queryTableRow(_ row: Row) throws {
    try check(row)
  }

  @Test("the two Bluetooth switches are distinct search results in every interface language")
  func bluetoothSwitches() throws {
    for (language, mode, tips) in [
      ("en", "Fast Bluetooth Mode", "Show Bluetooth tips"),
      ("de", "Schneller Bluetooth-Modus", "Bluetooth-Tipps anzeigen"),
      ("es", "Modo Bluetooth rápido", "Mostrar consejos sobre Bluetooth"),
      ("fr", "Mode Bluetooth rapide", "Afficher les conseils Bluetooth"),
    ] {
      #expect(try Self.search(mode, language).first?.entryID == "fastBluetoothMode")
      #expect(try Self.search(tips, language).first?.entryID == "showBluetoothTips")
    }
  }

  @Test("each §18.1b sentence shows the expected setting first", arguments: sentenceTable)
  func sentenceTableRow(_ row: Row) throws {
    try check(row)
  }

  func check(_ row: Row) throws {
    let results = try Self.search(row.query, row.language)
    let ids = results.map(\.entryID)
    guard let first = row.first else {
      #expect(ids.isEmpty, "\(row.testDescription) answered \(ids.prefix(5))")
      return
    }
    #expect(
      ids.first == row.wordLegFirst ?? first, "\(row.testDescription): top five \(ids.prefix(5))")
    for id in [first] + row.alsoInTopFive {
      #expect(ids.prefix(5).contains(id), "\(row.testDescription): \(id) not in \(ids.prefix(5))")
    }
  }

  // MARK: - Folding and typing

  @Test("case, trailing space, ß and hyphens do not change what a search finds")
  func foldingKeepsTheAnswer() throws {
    let mic = try Self.search("mic", "en").map(\.entryID)
    #expect(try Self.search("MIC", "en").map(\.entryID) == mic)
    #expect(try Self.search("Mic ", "en").map(\.entryID) == mic)
    #expect(try Self.search("self learning", "en").first?.entryID == "dictionary.tab.selfLearning")
    #expect(
      try Self.search("self learning", "en").map(\.entryID)
        == Self.search("self-learning", "en").map(\.entryID))
    #expect(SearchText.words("Größe") == SearchText.words("grosse"))
    #expect(SearchText.words("self-learning") == ["self", "learning"])
  }

  @Test("an empty search shows nothing, and one letter matches only word starts")
  func emptyAndOneLetter() throws {
    #expect(try Self.search("", "en").isEmpty)
    #expect(try Self.search("   ", "en").isEmpty)
    let index = try Self.english.get()
    // "k" begins many words but sits inside many more; only word starts may count.
    for result in index.results(for: "k") {
      let place = try #require(index.places.first { $0.id == result.entryID })
      let fields = [
        place.visibleTitle, place.otherTitle, place.meaning, place.phrase, place.description,
        place.context,
      ]
      #expect(
        fields.contains { $0.keys.contains { $0.hasPrefix("k") } },
        "\(result.entryID) matched \"k\" without a word starting with k")
    }
  }

  @Test("a typo is forgiven only near a real word and only for long words")
  func typoBoundaries() throws {
    // Distance 2 from "microphone" (ten letters) is allowed; a neighbouring swap is one edit.
    #expect(try Self.search("micorphone", "en").first?.entryID == "inputDevice")
    #expect(SearchText.editDistance("micorphone", "microphone", limit: 2) == 1)
    // Four letters is too short for a typo, and three edits from anything finds nothing.
    #expect(try Self.search("dokc", "en").isEmpty)
    #expect(try Self.search("parxkxxt", "en").isEmpty)
  }

  @Test(
    "bounded edit distance matches full OSA matrix recurrence within limit and above-limit accept/reject (#4928)"
  )
  func editDistanceMatchesMatrixRecurrence() {
    func matrixOSA(_ a: String, _ b: String) -> Int {
      let x = Array(a)
      let y = Array(b)
      if x.isEmpty || y.isEmpty { return max(x.count, y.count) }
      var d = Array(repeating: Array(repeating: 0, count: y.count + 1), count: x.count + 1)
      for i in 0...x.count { d[i][0] = i }
      for j in 0...y.count { d[0][j] = j }
      for i in 1...x.count {
        for j in 1...y.count {
          let cost = x[i - 1] == y[j - 1] ? 0 : 1
          d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
          if i > 1, j > 1, x[i - 1] == y[j - 2], x[i - 2] == y[j - 1] {
            d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1)
          }
        }
      }
      return d[x.count][y.count]
    }
    let pairs = [
      ("", ""), ("", "a"), ("ab", ""), ("ab", "ba"), ("abcd", "badc"), ("xxxx", "yyyy"),
      ("micorphone", "microphone"), ("parakeat", "parakeet"), ("ca", "abc"), ("abcdef", "azced"),
    ]
    for limit in 0...2 {
      for (a, b) in pairs {
        let exact = matrixOSA(a, b)
        let got = SearchText.editDistance(a, b, limit: limit)
        if exact <= limit {
          #expect(got == exact, "\(a) vs \(b) limit \(limit): got \(got), exact \(exact)")
        } else {
          #expect(got > limit, "\(a) vs \(b) limit \(limit): got \(got), expected > \(limit)")
        }
      }
    }
  }

  @Test("filler is dropped but intent words stay, and a repeated word counts once")
  func fillerAndIntent() throws {
    let index = try Self.english.get()
    // "the" is English filler; "turn" is not in the reviewed English stop list; "off" is intent.
    #expect(index.tokens("turn off the sound") == ["turn", "off", "sound"])
    #expect(index.tokens("stop stop stop") == ["stop"])
    // Every word is filler: keep them all rather than search for nothing.
    #expect(index.tokens("the it") == ["the", "it"])
    // A long search may miss one word, never an intent word: every place a three-word search
    // with "not" returns must itself contain a word "not" meets.
    for result in index.results(for: "sound chime not") {
      let place = try #require(index.places.first { $0.id == result.entryID })
      let fields = [
        place.visibleTitle, place.otherTitle, place.meaning, place.phrase, place.description,
        place.context,
      ]
      #expect(
        fields.contains { SettingsSearchIndex.match("not", in: $0).0 != .none },
        "\(result.entryID) answered a search whose \"not\" it ignored")
    }
  }

  // MARK: - Hints

  @Test(
    "a choice found by a hidden word names that word as authored; a visible match shows no hint")
  func matchHints() throws {
    let parakeet = try #require(try Self.search("parakeet", "en").first)
    #expect(parakeet.entryID == "transcriptionEngine.fast")
    #expect(parakeet.hint == nil)
    let whisperKit = try #require(try Self.search("whisperkit", "en").first)
    #expect(whisperKit.entryID == "transcriptionEngine.allLanguages")
    #expect(whisperKit.hint == "WhisperKit")
    // #5007: "self-learning" is now the Self-Learning tab's visible title, so the hidden
    // word is reached by its own one-word spelling.
    let selfLearning = try #require(try Self.search("selflearning", "en").first)
    #expect(selfLearning.entryID == "selfLearningDictionary")
    #expect(selfLearning.hint == "selflearning")
    let selfLearningTab = try #require(try Self.search("self-learning", "en").first)
    #expect(selfLearningTab.entryID == "dictionary.tab.selfLearning")
    #expect(selfLearningTab.hint == nil)
    let learningTitle = try #require(try Self.search("learn new words", "en").first)
    #expect(learningTitle.entryID == "selfLearningDictionary")
    #expect(learningTitle.hint == nil)
    let dock = try #require(try Self.search("dock", "en").first)
    #expect(dock.hint == nil)
    // The hint is the vocabulary's word, never the user's spelling.
    let typo = try #require(try Self.search("PARAKEAT", "en").first)
    #expect(typo.hint == "Parakeet")
  }

  // MARK: - Languages

  @Test("the active languages are English, the app language, then supported preferences")
  func activeLanguages() {
    func active(_ app: String, _ preferred: [String]) -> [String] {
      SettingsSearchLanguages.active(appLanguage: app, preferred: preferred)
    }
    #expect(active("en", ["fr-FR", "en-US"]) == ["en", "fr"])
    #expect(active("de", ["de-DE", "pt-BR", "it-IT"]) == ["en", "de", "pt", "it"])
    #expect(active("en", ["pt-PT"]) == ["en", "pt"])
    #expect(active("en", ["zh-Hans-CN", "zh-Hant-TW", "sr-Latn-RS"]) == ["en", "zh"])
    // A language with no block never widens the search.
    #expect(active("en", ["is-IS", "sw"]) == ["en"])
    #expect(active("de", []) == ["en", "de"])
  }

  @Test("a user whose Mac prefers another language finds a setting by its name in that language")
  func extraLanguageTitle() throws {
    // The reviewed Japanese block names Theme "テーマ".
    let japanese = try Self.index("en", preferred: ["ja-JP"])
    let theme = try #require(japanese.results(for: "テーマ").first)
    #expect(theme.entryID == "theme")
    // The best-scoring authored word explains the match: the keyword カラーテーマ contains テーマ.
    #expect(theme.hint.map { $0.contains("テーマ") } == true, "\(String(describing: theme.hint))")
    #expect(try Self.search("テーマ", "en").isEmpty, "Japanese is searched only for Japanese users")
    // French filler ("le") is dropped only when French is one of the user's languages.
    let french = try Self.index("en", preferred: ["fr-FR"])
    #expect(try Self.english.get().tokens("le thème") == ["le", "theme"])
    #expect(french.tokens("le thème") == ["theme"])
  }

  /// #3142 French slice: French is an interface language, so its titles come from the French
  /// catalog (the vocabulary's French blocks carry words and phrases only).
  @Test("a French interface finds a place by its French catalog title")
  func frenchInterfaceTitle() throws {
    let french = try Self.french.get()
    #expect(french.appLanguage == "fr")
    let theme = try #require(french.results(for: "thème").first)
    #expect(theme.entryID == "theme")
    // English stays an active language under a French interface.
    #expect(try #require(french.results(for: "theme").first).entryID == "theme")
    // "Thème" folds to the English "Theme", so it cannot tell the catalogs apart; "retouche" can:
    // only the French title "Activer la retouche IA" carries it, and English search lacks it.
    let polish = try #require(french.results(for: "retouche").first)
    #expect(polish.entryID == "enableAIPolish")
    #expect(
      try Self.english.get().results(for: "retouche").contains { $0.entryID == "enableAIPolish" }
        == false)
  }

  /// #3142 French slice: a place named only at run time has no catalog title and, now that French
  /// is an interface language, no French vocabulary title either; its reviewed French label must
  /// still find it from the reviewed French words and phrases.
  @Test("a French interface finds every runtime-named place by its French label")
  func frenchRuntimeNamedLabels() throws {
    let french = try Self.french.get()
    var checked = 0
    var missed: [String] = []
    for entry in SettingsSearchCatalog.entries {
      guard case .dynamic = entry.node.title else { continue }
      let id = entry.node.id
      let label: String
      if let resource = SettingsSearchPresentation.dynamicTitleResource(of: id) {
        label = try SettingsMapExportTests.resolve(resource, "fr")
      } else {
        label = SettingsSearchPresentation.dynamicTitle(of: id, language: "fr")
      }
      checked += 1
      let ids = french.results(for: label).map(\.entryID)
      if !ids.prefix(5).contains(id.rawValue) {
        let rank = ids.firstIndex(of: id.rawValue).map { "rank \($0 + 1)" } ?? "absent"
        missed.append("\(id.rawValue) «\(label)» \(rank); top \(ids.prefix(5))")
      }
    }
    #expect(checked == 23, "runtime-named searchable places: \(checked)")
    #expect(missed.isEmpty, "runtime-named places a French label does not find: \(missed)")
  }

  /// #3142 Spanish slice: Spanish is an interface language, so its titles come from the Spanish
  /// catalog. "pulido" is only in the Spanish title "Activar Pulido con IA"; English lacks it.
  @Test("a Spanish interface finds a place by its Spanish catalog title")
  func spanishInterfaceTitle() throws {
    let spanish = try Self.spanish.get()
    #expect(spanish.appLanguage == "es")
    #expect(try #require(spanish.results(for: "tema").first).entryID == "theme")
    // English stays an active language under a Spanish interface.
    #expect(try #require(spanish.results(for: "theme").first).entryID == "theme")
    let polish = try #require(spanish.results(for: "pulido").first)
    #expect(polish.entryID == "enableAIPolish")
    #expect(
      try Self.english.get().results(for: "pulido").contains { $0.entryID == "enableAIPolish" }
        == false)
  }

  /// #3142 Spanish slice: the Spanish twin of the French runtime-named check: with no Spanish
  /// vocabulary title, each place named only at run time is still found by its Spanish label.
  @Test("a Spanish interface finds every runtime-named place by its Spanish label")
  func spanishRuntimeNamedLabels() throws {
    let spanish = try Self.spanish.get()
    var checked = 0
    var missed: [String] = []
    for entry in SettingsSearchCatalog.entries {
      guard case .dynamic = entry.node.title else { continue }
      let id = entry.node.id
      let label: String
      if let resource = SettingsSearchPresentation.dynamicTitleResource(of: id) {
        label = try SettingsMapExportTests.resolve(resource, "es")
      } else {
        label = SettingsSearchPresentation.dynamicTitle(of: id, language: "es")
      }
      checked += 1
      let ids = spanish.results(for: label).map(\.entryID)
      if !ids.prefix(5).contains(id.rawValue) {
        let rank = ids.firstIndex(of: id.rawValue).map { "rank \($0 + 1)" } ?? "absent"
        missed.append("\(id.rawValue) «\(label)» \(rank); top \(ids.prefix(5))")
      }
    }
    #expect(checked == 23, "runtime-named searchable places: \(checked)")
    #expect(missed.isEmpty, "runtime-named places a Spanish label does not find: \(missed)")
  }

  @Test(
    "Record without AI Polish ranks first for explicit queries while generic polish stays on Enable AI Polish"
  )
  func recordUnpolishedKeybindMatchesInFourLanguages() throws {
    let cases:
      [(lang: String, index: Result<SettingsSearchIndex, Error>, explicit: String, generic: String)] =
        [
          ("en", Self.english, "Record without AI Polish", "polish"),
          ("de", Self.german, "Ohne KI-Nachbearbeitung aufnehmen", "nachbearbeitung"),
          ("fr", Self.french, "Enregistrer sans Retouche IA", "retouche"),
          ("es", Self.spanish, "Grabar sin Pulido con IA", "pulido"),
        ]
    for (lang, index, explicit, generic) in cases {
      let resolved = try index.get()
      let explicitResults = resolved.results(for: explicit)
      let hit = try #require(
        explicitResults.first,
        "\(lang) query '\(explicit)' returned no results"
      )
      #expect(
        hit.entryID == "recordUnpolishedKeybind",
        "\(lang) query '\(explicit)' ranked \(explicitResults.prefix(5).map(\.entryID))")
      #expect(
        SettingsMap.node(.recordUnpolishedKeybind).destination == .keybinds,
        "\(lang) hit \(hit.entryID) must route to Keybinds")

      let genericResults = resolved.results(for: generic)
      let genericIDs = genericResults.map(\.entryID)
      let polishRank = try #require(
        genericIDs.firstIndex(of: "enableAIPolish"),
        "\(lang) generic query '\(generic)' missed enableAIPolish; got \(genericIDs.prefix(5))"
      )
      if let unpolishedRank = genericIDs.firstIndex(of: "recordUnpolishedKeybind") {
        #expect(
          polishRank < unpolishedRank,
          "\(lang) generic query '\(generic)' put recordUnpolishedKeybind ahead of enableAIPolish: \(genericIDs.prefix(5))"
        )
      }
      if lang == "fr" || lang == "es" {
        #expect(
          genericIDs.first == "enableAIPolish",
          "\(lang) generic query '\(generic)' ranked \(genericIDs.prefix(5))")
      }
    }
    let enAIPolish = try Self.english.get().results(for: "ai polish").map(\.entryID)
    #expect(
      enAIPolish.first == "enableAIPolish",
      "en generic query 'ai polish' ranked \(enAIPolish.prefix(5))")
  }

  /// #5393: Faster polish starts its title with AI Polish's localized name, so its own title finds
  /// it first while the bare generic word still lands on Enable AI Polish ahead of it.
  @Test("Faster polish is found by its title in four languages without taking the generic polish word")
  func fasterPolishMatchesInFourLanguages() throws {
    let cases: [(lang: String, index: Result<SettingsSearchIndex, Error>, title: String, generic: String)] = [
      ("en", Self.english, "Faster polish", "polish"),
      ("de", Self.german, "Schnellere Nachbearbeitung", "nachbearbeitung"),
      ("fr", Self.french, "Retouche plus rapide", "retouche"),
      ("es", Self.spanish, "Pulido más rápido", "pulido"),
    ]
    for (lang, index, title, generic) in cases {
      let resolved = try index.get()
      let titled = resolved.results(for: title).map(\.entryID)
      #expect(titled.first == "fasterPolish", "\(lang) query '\(title)' ranked \(titled.prefix(5))")
      let genericIDs = resolved.results(for: generic).map(\.entryID)
      let polishRank = try #require(
        genericIDs.firstIndex(of: "enableAIPolish"),
        "\(lang) generic query '\(generic)' missed enableAIPolish; got \(genericIDs.prefix(5))")
      if let fastRank = genericIDs.firstIndex(of: "fasterPolish") {
        #expect(
          polishRank < fastRank,
          "\(lang) generic query '\(generic)' put fasterPolish ahead of enableAIPolish: \(genericIDs.prefix(5))")
      }
      let fastMode = resolved.results(for: "fast mode").map(\.entryID)
      #expect(fastMode.first == "fasterPolish", "\(lang) query 'fast mode' ranked \(fastMode.prefix(5))")
    }
  }

  /// #5480: Install updates automatically is found by its localized title and auto/background
  /// update queries in all four interface languages without stealing the gold-lips alert row.
  @Test("Install updates automatically matches in four languages without stealing menu bar alert")
  func installUpdatesAutomaticallyMatchesInFourLanguages() throws {
    let node = SettingsMap.node(.installUpdatesAutomatically)
    #expect(node.destination == .appSettings(.appearance))
    #expect(node.visibility == .always)
    #expect(node.target == .installUpdatesAutomatically)
    let cases:
      [(lang: String, index: Result<SettingsSearchIndex, Error>, queries: [String], alertQuery: String)] =
        [
          (
            "en", Self.english,
            ["Install updates automatically", "auto-update", "background updates"],
            "gold lips"
          ),
          (
            "de", Self.german,
            ["Updates automatisch installieren", "Auto-Update", "Hintergrundupdates"],
            "goldene Lippen"
          ),
          (
            "fr", Self.french,
            [
              "Installer automatiquement les mises à jour", "mises à jour automatiques",
              "mises à jour en arrière-plan",
            ],
            "lèvres dorées"
          ),
          (
            "es", Self.spanish,
            [
              "Instalar actualizaciones automáticamente", "actualizaciones automáticas",
              "actualizaciones en segundo plano",
            ],
            "labios dorados"
          ),
        ]
    for (lang, index, queries, alertQuery) in cases {
      let resolved = try index.get()
      for query in queries {
        let ids = resolved.results(for: query).map(\.entryID)
        #expect(
          ids.first == "installUpdatesAutomatically",
          "\(lang) query '\(query)' ranked \(ids.prefix(5))")
      }
      let alertIDs = resolved.results(for: alertQuery).map(\.entryID)
      #expect(
        alertIDs.first == "updateAlertInMenuBar",
        "\(lang) alert query '\(alertQuery)' ranked \(alertIDs.prefix(5))")
    }
  }

  /// #5394: a person who looks for the ChatGPT sign-in lands on the choice that shows it, and one
  /// who looks for the key field still lands on the key field.
  @Test("ChatGPT sign-in searches land on the plan or key choice; key searches keep the key field")
  func chatGPTSignInSearches() throws {
    let cases: [(index: Result<SettingsSearchIndex, Error>, queries: [String], key: String)] = [
      (Self.english, ["sign in with chatgpt", "chatgpt plan", "sign out of chatgpt"], "openai api key"),
      (Self.german, ["mit chatgpt anmelden", "chatgpt-abo"], "openai-api-schlüssel"),
      (Self.french, ["se connecter avec chatgpt", "forfait chatgpt"], "clé d’api openai"),
      (Self.spanish, ["iniciar sesión con chatgpt", "cuenta de chatgpt"], "clave de api de openai"),
    ]
    for (index, queries, key) in cases {
      let resolved = try index.get()
      for query in queries {
        let ids = resolved.results(for: query).map(\.entryID)
        #expect(ids.first == "openAIAuthMode", "'\(query)' ranked \(ids.prefix(5))")
      }
      let ids = resolved.results(for: key).map(\.entryID)
      #expect(ids.first == "apiKey.openAI", "'\(key)' ranked \(ids.prefix(5))")
    }
  }

  /// #5005: the output language moved from the AI Polish picker to the Record and translate
  /// keybind, so translation and output-language searches land on that Keybinds row. The row is
  /// always mapped and is its own arrival target, so a greyed (ineligible) row is still found.
  @Test("translate and output-language searches find Record and translate in four languages")
  func recordTranslatedKeybindMatchesInFourLanguages() throws {
    let node = SettingsMap.node(.recordTranslatedKeybind)
    #expect(node.destination == .keybinds)
    #expect(node.visibility == .always)
    #expect(node.target == .recordTranslatedKeybind)
    let cases: [(lang: String, index: Result<SettingsSearchIndex, Error>, queries: [String])] = [
      ("en", Self.english, ["Record and translate", "translate", "output language", "target language"]),
      ("de", Self.german, ["Aufnehmen und übersetzen", "übersetzen", "Zielsprache", "Ausgabesprache"]),
      ("fr", Self.french, ["Enregistrer et traduire", "traduire", "langue de sortie", "langue cible"]),
      ("es", Self.spanish, ["Grabar y traducir", "traducir", "idioma de salida", "lengua de destino"]),
    ]
    for (lang, index, queries) in cases {
      let resolved = try index.get()
      for query in queries {
        let ids = resolved.results(for: query).map(\.entryID)
        #expect(
          ids.first == "recordTranslatedKeybind",
          "\(lang) query '\(query)' ranked \(ids.prefix(5))")
      }
    }
  }

  @Test("Chinese, Japanese and Thai searches are split into words; Hindi marks stay in the word")
  func segmentation() {
    #expect(SearchText.words("麦克风设置").count >= 2)
    #expect(SearchText.words("マイクの設定").count >= 2)
    #expect(SearchText.words("ตั้งค่าไมโครโฟน").count >= 2)
    // "माइक्रोफ़ोन" (microphone) is one word; its vowel signs and virama are combining marks.
    #expect(SearchText.words("माइक्रोफ़ोन").count == 1)
    #expect(SearchText.words("मेरा माइक्रोफ़ोन").count == 2)
  }

  // MARK: - Loading and speed

  @Test("the index loads every searchable place from the shipped vocabulary")
  func loadsEveryPlace() throws {
    let index = try Self.english.get()
    #expect(index.places.map(\.id) == SettingsSearchCatalog.entries.map(\.id))
    let empty = TestTemporaryDirectory.url
      .appendingPathComponent("settings-search-empty-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: empty) }
    let missing = SettingsSearchIndex.load(
      appLanguage: "en", preferredLanguages: [], bundle: try #require(Bundle(url: empty)))
    guard case .failure(.missingResource) = missing else {
      Issue.record("a bundle without the vocabulary must fail, not load an empty index")
      return
    }
  }

  /// Plan §3.2a: under 50 ms per keystroke for match and rank on this Mac. This Mac only; it
  /// says nothing about an M1.
  // #4405: a millisecond bound is decided by how busy the Mac is, so it runs only in the opt-in
  // `scripts/xcode-test.sh --real-boundary` run; the matching tests above stay in the everyday lane.
  @Test(
    "one keystroke's search takes under 50 ms on this Mac",
    .tags(.realBoundary), .realBoundaryRun,
    .enabled(
      if: (ProcessInfo.processInfo.environment["CI"] ?? "").isEmpty,
      "Plan §3.2a is a local benchmark; hosted runs do not measure this Mac."))
  func keystrokeTiming() throws {
    let index = try Self.index("de", preferred: ["de-DE", "fr-FR", "ja-JP", "en-US"])
    let typed = "ein anderes Mikrofon verwenden"
    var worst = Duration.zero
    let clock = ContinuousClock()
    for end in typed.indices.dropFirst() {
      let prefix = String(typed[..<end])
      let elapsed = clock.measure { _ = index.results(for: prefix) }
      worst = max(worst, elapsed)
    }
    print("SettingsSearch keystroke worst (this Mac only): \(worst)")
    #expect(worst < .milliseconds(50))
  }
}
