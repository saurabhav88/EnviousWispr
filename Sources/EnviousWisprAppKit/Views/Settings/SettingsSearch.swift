import Foundation
import NaturalLanguage

// Settings search: the pure word-matching core (#3482 plan §3.2, §3.2a, §3.7a). It builds an
// index from the Settings Map's searchable places joined to the reviewed vocabulary, and answers
// a typed search with ranked places. No UI, no navigation and no telemetry live here; the
// meaning-model second pass (§3.7a) runs on top of these word results and never delays them.
//
// Scoring follows the Phase 0 winner's word leg (bench run `r6-lexical-all`, branch
// feat/3482-settings-search-bench `scripts/eval/settings_search_bench`): the §3.2 field weights,
// plus a whole-title bonus of 150, typo targets that include the page and tab words, and -80 for
// Transcribe a File places so a choice repeated there prefers its home page.

/// How search text is folded and split into words, the same way for the places' text, the
/// vocabulary and what the user types.
enum SearchText {
  /// Case, diacritics and width removed, "ß" as "ss"; every character that is not a letter, digit
  /// or combining mark becomes a word break ("self-learning" is "self learning").
  static func normalize(_ text: String) -> String {
    let folded = text.replacingOccurrences(of: "ß", with: "ss")
      .replacingOccurrences(of: "ẞ", with: "ss")
      .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    return String(
      String.UnicodeScalarView(folded.unicodeScalars.map { isWordScalar($0) ? $0 : " " }))
  }

  /// The folded words of a text.
  static func words(_ text: String) -> [String] {
    surfaceWords(text).map(\.folded)
  }

  /// Each folded word with the text it came from, as written. Chinese, Japanese and Thai write
  /// words without spaces, so text in those scripts is split by the system word tokenizer first.
  static func surfaceWords(_ text: String) -> [(folded: String, surface: String)] {
    var pieces: [Substring] = []
    if text.unicodeScalars.contains(where: isUnspacedScript) {
      let tokenizer = NLTokenizer(unit: .word)
      tokenizer.string = text
      tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
        pieces.append(text[range])
        return true
      }
    } else {
      pieces = [text[...]]
    }
    var out: [(String, String)] = []
    for piece in pieces {
      for surface in piece.split(whereSeparator: { !$0.unicodeScalars.allSatisfy(isWordScalar) }) {
        for folded in normalize(String(surface)).split(separator: " ") {
          out.append((String(folded), String(surface)))
        }
      }
    }
    return out
  }

  /// Letters, digits and combining marks. Marks stay inside a word: Hindi vowel signs and
  /// viramas are combining marks, and breaking on them would cut every Hindi word apart.
  static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
    CharacterSet.alphanumerics.contains(scalar) || CharacterSet.nonBaseCharacters.contains(scalar)
  }

  static func isUnspacedScript(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x3040...0x30FF, 0x31F0...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,
      0xFF66...0xFF9F, 0x0E00...0x0E7F, 0x20000...0x2FA1F:
      true
    default:
      false
    }
  }

  /// Optimal string alignment distance, stopping early above `limit`: a swap of two neighbouring
  /// letters is one edit. Returns the exact distance when `<= limit`, or `limit + 1` otherwise.
  static func editDistance(_ a: String, _ b: String, limit: Int) -> Int {
    guard limit >= 0 else { return limit + 1 }
    let x = Array(a)
    let y = Array(b)
    if abs(x.count - y.count) > limit { return limit + 1 }
    if x.isEmpty || y.isEmpty {
      let distance = max(x.count, y.count)
      return distance <= limit ? distance : limit + 1
    }
    let width = y.count + 1
    var twoBack = [Int](repeating: 0, count: width)
    var oneBack = Array(0..<width)
    var current = [Int](repeating: 0, count: width)
    var oneBackMin = 0

    for i in 1...x.count {
      current[0] = i
      var rowMin = i
      let xi = x[i - 1]
      let xPrev = i > 1 ? x[i - 2] : xi
      for j in 1...y.count {
        let yj = y[j - 1]
        let cost = xi == yj ? 0 : 1
        var value = min(oneBack[j] + 1, current[j - 1] + 1, oneBack[j - 1] + cost)
        if i > 1, j > 1, xi == y[j - 2], xPrev == yj {
          value = min(value, twoBack[j - 2] + 1)
        }
        current[j] = value
        if value < rowMin { rowMin = value }
      }
      if i >= 2, rowMin > limit, oneBackMin > limit {
        return limit + 1
      }
      swap(&twoBack, &oneBack)
      swap(&oneBack, &current)
      oneBackMin = rowMin
    }
    let distance = oneBack[y.count]
    return distance <= limit ? distance : limit + 1
  }
}

/// Which vocabulary languages one window's search uses (plan §3.7a): English, the app language,
/// then each of the Mac's preferred languages that has a reviewed block, in order, without
/// repeats. Searching every language made English and German results worse in Phase 0, so an
/// unsupported preference never widens the set.
enum SettingsSearchLanguages {
  static func active(
    appLanguage: String, preferred: [String],
    supported: Set<String> = Set(SettingsSearchVocabulary.declaredLanguages)
  ) -> [String] {
    var result: [String] = []
    for code in ["en", appLanguage] + preferred.compactMap(blockCode) where supported.contains(code)
    {
      if !result.contains(code) { result.append(code) }
    }
    return result
  }

  /// The vocabulary block for one preferred-language identifier, or nil when none applies.
  /// Portuguese of any region is "pt"; Chinese is "zh" for Simplified script only, because the
  /// block has no reviewed Traditional words; a script the block does not use (sr-Latn) has none.
  static func blockCode(_ identifier: String) -> String? {
    let language = Locale.Language(identifier: identifier)
    guard let code = language.languageCode?.identifier.lowercased() else { return nil }
    let script = language.script?.identifier
    switch code {
    case "zh":
      // A bare "zh" names no script; macOS always writes one, so treat it as unknown.
      return script == "Hans" ? "zh" : nil
    case "sr":
      return nil
    default:
      return code
    }
  }
}

/// One place a search found.
struct SettingsSearchResult: Equatable, Sendable {
  /// The Settings Map id of the place.
  let entryID: String
  let kind: SettingsMapItemKind
  /// Matched meaningful words over all meaningful words.
  let coverage: Double
  let score: Double
  /// The authored word that explains the match when the place's visible title does not contain
  /// it, for example "Parakeet" for the engine choice titled Fast (plan §3.3). Never query text.
  let hint: String?
}

/// Each place's searchable words, built once per window life, and the search over them.
struct SettingsSearchIndex: Sendable {
  /// Where interface text comes from. Production resolves each copy owner's resource in the
  /// requested language; tests may resolve through the built app's catalog.
  struct Copy: Sendable {
    let title: @Sendable (SettingsMapTitle, String) -> String?
    let description: @Sendable (SettingsMapDescription, String) -> String?
    /// The reviewed result label of a place whose title is only known at run time, in a
    /// language; the title-only index and a place that lost vocabulary blocks read it (#3545).
    /// nil: no label.
    var dynamicLabel: @Sendable (SettingsMapID, String) -> String? = { _, _ in nil }

    static let interface = Copy(
      title: { title, language in
        switch title {
        case .resource(let resource): resolve(resource, language)
        case .verbatim(let name): name
        // A runtime name (a device, a provider) is never sampled into the index.
        case .dynamic: nil
        }
      },
      description: { description, language in
        switch description {
        case .resource(let resource): resolve(resource, language)
        case .runtime: nil
        }
      },
      dynamicLabel: { id, language in
        SettingsSearchPresentation.dynamicTitle(of: id, language: language)
      })

    private static func resolve(_ resource: LocalizedStringResource, _ language: String) -> String {
      var localized = resource
      localized.locale = Locale(identifier: language)
      return String(localized: localized)
    }
  }

  /// Plan §3.2 scoring, with the Phase 0 winner's additions.
  enum Weight {
    static let meaningExact = 110.0
    static let meaningPrefix = 50.0
    static let meaningSubstring = 30.0
    static let titlePrefix = 100.0
    static let titleSubstring = 60.0
    static let phraseExact = 45.0
    static let phrasePrefix = 35.0
    static let descriptionPrefix = 20.0
    static let descriptionSubstring = 15.0
    static let contextPrefix = 10.0
    static let contextSubstring = 5.0
    static let typo = 8.0
    static let exactTitleBonus = 150.0
    static let transcribeFilePage = -80.0
    /// #3973 C3: EnviousMeet's transcript engine menu repeats dictation's engine names as its
    /// whole titles, so both choices score the size of a whole-title match lower on every
    /// search: a bare engine name lands on dictation's choice first, even after the meaning
    /// pass. A search that also names the meeting setting ("meeting parakeet") still finds them
    /// first, since dictation's choice does not match "meeting".
    static let meetingEngineChoice = -(titlePrefix + exactTitleBonus)
    /// One point lower on every search, so the row loses exact ties, such as a misspelt engine
    /// name both it and dictation's engine choice match by typo.
    static let meetingEngineRow = -1.0
    /// #4287: the Summaries tab's engine cards repeat AI Polish's provider names as their whole
    /// titles, so they take the same lowering as the transcript engine choices: a bare provider
    /// name ("openai", "ollama") lands on AI Polish's choice first; "summary openai" still finds
    /// the summary card first.
    static let meetingSummaryEngineChoice = meetingEngineChoice
    /// #5109: "Record without AI Polish" carries AI Polish's localized name in its title and
    /// sits earlier in the Settings Map than AI Polish itself, so one point lower keeps generic
    /// polish searches ("polish", "retouche", "pulido", "nachbearbeitung") landing on Enable AI
    /// Polish first while explicit unpolished-shortcut searches still put this row first.
    static let recordUnpolishedKeybind = -1.0
    /// #5393: Faster polish carries AI Polish's localized name in its title ("Retouche plus
    /// rapide", "Pulido más rápido") and in reviewed words ("retouche rapide", "pulido rápido"),
    /// so a bare generic polish word meets it as an exact word (110) while Enable AI Polish meets
    /// it only by title (100). One point under that gap keeps generic polish searches on Enable
    /// AI Polish first; the row's own title or "fast mode" still finds it first.
    static let fasterPolish = -(meaningExact - titlePrefix + 1)
    /// #5394: "ChatGPT plan or API key" holds "API key" in its title and sits before the key
    /// field in the Settings Map, so it scores lower and "api key" lands on the key field first.
    /// One point is enough for the word order, but the meaning pass finds both about equally
    /// close (0.726 and 0.723, 2026-12-15), so ten points keep the key field first there too.
    /// A search that names ChatGPT still finds the choice first.
    static let openAIAuthMode = -10.0
  }

  static let resultCap = 30

  /// Searches whose first result the founder chose, by folded query (2026-12-15, #5406). The bare
  /// word "shortcut" met Quick Add's help card first, because only that title holds the word. A
  /// weight cannot change that alone: one low enough for "shortcut" also takes "hotkey" and
  /// "keyboard" away from the card. The plural found nothing but the card, as a typo.
  /// The same words in the other interface languages follow the same choice.
  static let chosenFirst: [String: SettingsMapID] = Dictionary(
    uniqueKeysWithValues: [
      "shortcut", "shortcuts", "Tastenkürzel", "raccourci", "raccourcis", "atajo", "atajos",
    ].map { (SearchText.words($0).joined(separator: " "), SettingsMapID.recordKeybind) })

  /// `results` with the chosen place for `query` first; every other result keeps its order. A
  /// chosen place the index did not find is added: the title-only index, which answers while the
  /// full one loads, has no word that finds the recording shortcut.
  static func withChosenFirst(
    _ results: [SettingsSearchResult], for query: String
  ) -> [SettingsSearchResult] {
    guard let id = chosenFirst[SearchText.words(query).joined(separator: " ")]?.rawValue,
      let kind = SettingsSearchCatalog.kindsByID[id]
    else { return results }
    let chosen =
      results.first { $0.entryID == id }
      ?? SettingsSearchResult(entryID: id, kind: kind, coverage: 0, score: 0, hint: nil)
    return [chosen] + results.filter { $0.entryID != id }
  }

  /// Intent and negation words from plan §3.2: never filler, never the one word a long search may
  /// miss. The vocabulary adds each active language's reviewed markers.
  static let baseMarkers: Set<String> = Set(
    [
      "stop", "change", "off", "not", "no", "never", "without", "aus", "ändern", "nicht", "niemals",
      "ohne", "kein", "keine", "keinen", "keinem", "keiner", "keines",
    ].flatMap(SearchText.words))

  /// Folded word to the authored text it came from.
  typealias Field = [String: String]

  struct Place: Sendable {
    struct TypoTarget: Sendable {
      let word: String
      let count: Int
      let surface: String
    }

    let id: String
    let kind: SettingsMapItemKind
    /// Title words in the app language: what the result row shows.
    var visibleTitle: Field = [:]
    /// Title words in the other active languages (English under a German interface, and the
    /// extra languages' block titles).
    var otherTitle: Field = [:]
    var meaning: Field = [:]
    var phrase: Field = [:]
    var description: Field = [:]
    var context: Field = [:]
    /// Pre-sorted after choice-to-parent merges in `init` so typo lookup never sorts per query.
    var sortedTypoTargets: [TypoTarget] = []
    var wholeTitles: Set<String> = []
    var bias = 0.0
  }

  let places: [Place]
  let languages: [String]
  /// The interface language the index was built for, one of
  /// `SettingsSearchVocabulary.interfaceLanguages`.
  let appLanguage: String
  let stop: Set<String>
  let markers: Set<String>
  /// The vocabulary problems whose data this index left out, for the DEBUG log.
  var leftOut: [String] = []

  /// Loads the bundled vocabulary and builds the index. A broken block or entry is left out and
  /// its place keeps its title (#3545 plan §3.5); a document that cannot be used at all is a
  /// typed failure, never an empty index (plan §3.2a), and the window searches by title.
  static func load(
    appLanguage: String, preferredLanguages: [String], bundle: Bundle = .module,
    copy: Copy = .interface
  ) -> Result<SettingsSearchIndex, SettingsSearchVocabularyError> {
    SettingsSearchVocabulary.loadForSearch(bundle: bundle).map { usable in
      var index = SettingsSearchIndex(
        joined: SettingsSearchCatalog.joinAvailable(usable.vocabulary),
        vocabulary: usable.vocabulary, appLanguage: appLanguage,
        languages: SettingsSearchLanguages.active(
          appLanguage: appLanguage, preferred: preferredLanguages),
        copy: copy)
      index.leftOut = usable.dropped
      return index
    }
  }

  /// One searchable place as the index sees it, whatever it was read from: the Settings Map in
  /// the app, the Phase 0 bench inventory in the parity test.
  struct Document: Sendable {
    let id: String
    let kind: SettingsMapItemKind
    /// The setting a choice belongs to, for typo matching.
    let parentID: String?
    /// The interface title and description per interface language.
    let titles: [String: String]
    let descriptions: [String: String]
    /// Per interface language: the names around the place (its parent item, page and tab).
    let context: [String: [String]]
    /// Added to every score, so a choice repeated on Transcribe a File prefers its home page.
    let bias: Double
  }

  /// The map's searchable places as index documents, with their interface text in each of
  /// `interface`. `dynamicTitle` names a place whose title is only known at run time, in the
  /// language asked; nil leaves it untitled (the vocabulary's block title names it instead).
  static func documents(
    _ entries: [SettingsSearchCatalog.Entry], interface: [String], copy: Copy,
    dynamicTitle: ((SettingsMapID, String) -> String?)? = nil
  ) -> [Document] {
    entries.map { entry in
      let node = entry.node
      let ancestors = Self.ancestors(of: node)
      var titles: [String: String] = [:]
      var descriptions: [String: String] = [:]
      var context: [String: [String]] = [:]
      for language in interface {
        titles[language] = copy.title(node.title, language) ?? dynamicTitle?(node.id, language)
        descriptions[language] = node.description.flatMap { copy.description($0, language) }
        context[language] = ancestors.compactMap { copy.title($0.title, language) }
      }
      return Document(
        id: entry.id, kind: entry.kind, parentID: node.parent?.rawValue,
        titles: titles, descriptions: descriptions, context: context,
        bias: bias(for: node))
    }
  }

  private static func bias(for node: SettingsMapNode) -> Double {
    if node.destination == .transcribeFile { return Weight.transcribeFilePage }
    if node.parent == .meetingTranscriptEngine { return Weight.meetingEngineChoice }
    if node.id == .meetingTranscriptEngine { return Weight.meetingEngineRow }
    if node.parent == .meetingSummaryEngine, node.item == .choice {
      return Weight.meetingSummaryEngineChoice
    }
    if node.id == .recordUnpolishedKeybind { return Weight.recordUnpolishedKeybind }
    if node.id == .fasterPolish { return Weight.fasterPolish }
    if node.id == .openAIAuthMode { return Weight.openAIAuthMode }
    return 0
  }

  /// The index search answers from before the vocabulary has loaded, or when it cannot be used
  /// (#3545 plan §3.5): every searchable place by its interface title, description and page, built
  /// synchronously from the Settings Map and the app's own strings. No vocabulary words, no
  /// meaning model. A place whose title is only known at run time uses its reviewed result label.
  static func titleOnly(
    appLanguage: String, preferredLanguages: [String], copy: Copy = .interface
  ) -> SettingsSearchIndex {
    let languages = SettingsSearchLanguages.active(
      appLanguage: appLanguage, preferred: preferredLanguages)
    let interface = languages.filter(SettingsSearchVocabulary.interfaceLanguages.contains)
    let places = Self.documents(
      SettingsSearchCatalog.offeredEntries, interface: interface, copy: copy,
      dynamicTitle: copy.dynamicLabel)
    return SettingsSearchIndex(
      documents: places, blocks: [:], appLanguage: appLanguage, interface: interface,
      languages: languages, stop: [], markers: baseMarkers)
  }

  /// The Settings window's index: the map's searchable places in the active languages.
  init(
    joined: [SettingsSearchCatalog.JoinedEntry], vocabulary: SettingsSearchVocabulary,
    appLanguage: String, languages: [String], copy: Copy
  ) {
    let interface = languages.filter(SettingsSearchVocabulary.interfaceLanguages.contains)
    // A place that lost vocabulary blocks may have lost the only words that name it (a run-time
    // title has no interface text), so it takes its reviewed result label, as in the title-only
    // index. A complete place keeps exactly the reviewed fields.
    let complete = SettingsSearchVocabulary.declaredLanguages.count
    let degraded = Set(joined.filter { $0.blocks.count < complete }.map(\.entry.id))
    let documents = Self.documents(
      joined.map(\.entry), interface: interface, copy: copy,
      dynamicTitle: degraded.isEmpty
        ? nil
        : { id, language in degraded.contains(id.rawValue) ? copy.dynamicLabel(id, language) : nil }
    )
    // One language's filler can be another's setting word or marker; the active union loses both.
    var markers = Self.baseMarkers
    var stop: Set<String> = []
    var guarded: Set<String> = []
    for language in languages {
      if let data = vocabulary.languageData[language] {
        markers.formUnion(data.markers.flatMap(SearchText.words))
        stop.formUnion(data.stop.flatMap(SearchText.words))
      }
      for blocks in vocabulary.entries.values {
        guard let block = blocks[language] else { continue }
        guarded.formUnion(block.title.map(Self.singleWords) ?? [])
        for word in block.words { guarded.formUnion(Self.singleWords(word)) }
      }
    }
    for document in documents {
      for title in document.titles.values { guarded.formUnion(Self.singleWords(title)) }
    }
    self.init(
      documents: documents, blocks: vocabulary.entries, appLanguage: appLanguage,
      interface: interface, languages: languages,
      stop: stop.subtracting(markers).subtracting(guarded), markers: markers)
  }

  /// The index over any documents, with the filler and intent words already decided. The scoring
  /// is the Phase 0 winner's word leg; `SettingsSearchBenchParityTests` runs this initializer on
  /// the bench's own inventory and vocabulary and compares every practice search with the bench.
  init(
    documents: [Document], blocks: [String: [String: SettingsSearchVocabulary.Block]],
    appLanguage: String, interface: [String], languages: [String], stop: Set<String>,
    markers: Set<String>
  ) {
    self.languages = languages
    self.appLanguage = appLanguage
    self.stop = stop
    self.markers = markers

    func add(_ text: String?, to field: inout Field) {
      guard let text else { return }
      for (folded, surface) in SearchText.surfaceWords(text) where field[folded] == nil {
        field[folded] = surface
      }
    }
    /// A vocabulary term: every word maps back to the whole term as authored.
    func addTerm(_ term: String, to field: inout Field) {
      for folded in SearchText.words(term) where field[folded] == nil { field[folded] = term }
    }

    var built: [Place] = []
    var typoTargetsByPlace: [Field] = []
    for document in documents {
      var place = Place(id: document.id, kind: document.kind)
      for language in interface {
        let title = document.titles[language]
        if language == appLanguage {
          add(title, to: &place.visibleTitle)
        } else {
          add(title, to: &place.otherTitle)
        }
        if let title { place.wholeTitles.insert(SearchText.words(title).joined(separator: " ")) }
        add(document.descriptions[language], to: &place.description)
        for name in document.context[language] ?? [] { add(name, to: &place.context) }
      }
      for language in languages {
        guard let block = blocks[document.id]?[language] else { continue }
        if let title = block.title {
          add(title, to: &place.otherTitle)
          place.wholeTitles.insert(SearchText.words(title).joined(separator: " "))
        }
        for word in block.words { addTerm(word, to: &place.meaning) }
        for phrase in block.phrases { addTerm(phrase, to: &place.phrase) }
      }
      let typoTargets = place.visibleTitle.merging(place.otherTitle) { first, _ in first }
        .merging(place.meaning) { first, _ in first }
        .merging(place.context) { first, _ in first }
      place.bias = document.bias
      built.append(place)
      typoTargetsByPlace.append(typoTargets)
    }
    // A choice's title words also lead a typo to its parent setting.
    let indexByID = Dictionary(
      built.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first }
    )
    for (index, document) in documents.enumerated() where document.kind == .choice {
      guard let parent = document.parentID, let parentIndex = indexByID[parent] else { continue }
      let titles = built[index].visibleTitle.merging(built[index].otherTitle) { first, _ in first }
      typoTargetsByPlace[parentIndex].merge(titles) { first, _ in first }
    }
    for index in built.indices {
      let targets = typoTargetsByPlace[index]
      built[index].sortedTypoTargets = targets.keys.sorted().compactMap { word in
        targets[word].map { Place.TypoTarget(word: word, count: word.count, surface: $0) }
      }
    }
    places = built
  }

  /// The place's parent when that is an item (a choice's or action's setting), and the page and
  /// tab it lives on.
  private static func ancestors(of node: SettingsMapNode) -> [SettingsMapNode] {
    var result: [SettingsMapNode] = []
    var seen: Set<SettingsMapID> = [node.id]
    var current = node.parent
    var isDirectParent = true
    while let id = current, seen.insert(id).inserted, let parent = SettingsMap.byID[id] {
      if parent.structure == .page || parent.structure == .tab
        || (isDirectParent && parent.item != nil)
      {
        result.append(parent)
      }
      isDirectParent = false
      current = parent.parent
    }
    return result
  }

  private static func singleWords(_ term: String) -> [String] {
    let words = SearchText.words(term)
    return words.count == 1 ? words : []
  }

  // MARK: - Search

  /// The distinct meaningful words of a search: filler removed unless every word is filler.
  func tokens(_ query: String) -> [String] {
    tokens(from: SearchText.words(query))
  }

  private func tokens(from rawWords: [String]) -> [String] {
    var seen: Set<String> = []
    let all = rawWords.filter { seen.insert($0).inserted }
    let meaningful = all.filter { !stop.contains($0) }
    return meaningful.isEmpty ? all : meaningful
  }

  enum Strength: Int, Comparable {
    case none, substring, prefix, exact
    static func < (a: Strength, b: Strength) -> Bool { a.rawValue < b.rawValue }
  }

  /// How a token meets a field: an equal word, a word it begins, or (three letters or more) a
  /// word containing it ("eingang" in "Mikrofoneingang"). With the authored text it met.
  static func match(_ token: String, in field: Field) -> (Strength, String?) {
    if let surface = field[token] { return (.exact, surface) }
    var substring: String?
    for (word, surface) in field {
      if word.hasPrefix(token) { return (.prefix, surface) }
      if substring == nil, token.count >= 3, word.contains(token) { substring = surface }
    }
    return substring.map { (.substring, $0) } ?? (.none, nil)
  }

  /// A token's best field score in one place, and the hint that explains it when the visible
  /// title does not.
  private func score(_ token: String, _ place: Place) -> (score: Double, hint: String?)? {
    var best: (score: Double, hint: String?)?
    func take(_ value: Double, _ hint: String?) {
      if value > (best?.score ?? -1) { best = (value, hint) }
    }
    let visible = Self.match(token, in: place.visibleTitle)
    switch visible.0 {
    case .exact, .prefix: take(Weight.titlePrefix, nil)
    case .substring: take(Weight.titleSubstring, nil)
    case .none: break
    }
    let other = Self.match(token, in: place.otherTitle)
    switch other.0 {
    case .exact, .prefix: take(Weight.titlePrefix, other.1)
    case .substring: take(Weight.titleSubstring, other.1)
    case .none: break
    }
    let meaning = Self.match(token, in: place.meaning)
    switch meaning.0 {
    case .exact: take(Weight.meaningExact, meaning.1)
    case .prefix: take(Weight.meaningPrefix, meaning.1)
    case .substring: take(Weight.meaningSubstring, meaning.1)
    case .none: break
    }
    switch Self.match(token, in: place.phrase).0 {
    // Phrases are whole sentences; showing one as a hint would crowd the row.
    case .exact: take(Weight.phraseExact, nil)
    case .prefix: take(Weight.phrasePrefix, nil)
    default: break
    }
    let description = Self.match(token, in: place.description)
    switch description.0 {
    case .exact, .prefix: take(Weight.descriptionPrefix, description.1)
    case .substring: take(Weight.descriptionSubstring, description.1)
    case .none: break
    }
    switch Self.match(token, in: place.context).0 {
    case .exact, .prefix: take(Weight.contextPrefix, nil)
    case .substring: take(Weight.contextSubstring, nil)
    case .none: break
    }
    // The visible title explains the match whenever it matches at all.
    if visible.0 != .none, let current = best { best = (current.score, nil) }
    return best
  }

  /// The ranked places for a search (plan §3.2): coverage first, then score, then kind (setting,
  /// choice, feature, action), then map order; at most 30.
  func results(for query: String) -> [SettingsSearchResult] {
    resultsAndWordCount(for: query)?.results ?? []
  }

  /// Cooperative, cancellation-aware search returning ranked places plus the pre-deduplication
  /// folded word count for failed-search telemetry (#4928), or `nil` when cancelled.
  func resultsAndWordCount(
    for query: String, isCancelled: () -> Bool = { false }
  ) -> (results: [SettingsSearchResult], wordCount: Int)? {
    if isCancelled() { return nil }
    let rawWords = SearchText.words(query)
    let wordCount = rawWords.count
    let tokens = tokens(from: rawWords)
    guard !tokens.isEmpty else { return ([], wordCount) }
    let wholeQuery = rawWords.joined(separator: " ")
    let joinedTokens = tokens.joined(separator: " ")
    // Typo tolerance only for a long token that matches nothing anywhere.
    var typoTokens: [String: Int] = [:]
    for token in tokens {
      let tokenCount = token.count
      guard tokenCount >= 5 else { continue }
      if isCancelled() { return nil }
      var matchedAny = false
      for place in places {
        if isCancelled() { return nil }
        if score(token, place) != nil {
          matchedAny = true
          break
        }
      }
      if !matchedAny { typoTokens[token] = tokenCount }
    }
    var ranked: [(index: Int, result: SettingsSearchResult)] = []
    for (index, place) in places.enumerated() {
      if isCancelled() { return nil }
      var total = place.bias
      var missed: [String] = []
      var hint: String?
      var visibleExplainsAll = true
      for token in tokens {
        if isCancelled() { return nil }
        if let hit = score(token, place) {
          total += hit.score
          if hit.hint != nil { visibleExplainsAll = false }
          if hint == nil { hint = hit.hint }
        } else if let tokenCount = typoTokens[token],
          let target = typoTarget(token, tokenCount: tokenCount, place, isCancelled: isCancelled)
        {
          if isCancelled() { return nil }
          total += Weight.typo
          if !typoIsVisible(token, tokenCount: tokenCount, place, isCancelled: isCancelled) {
            if isCancelled() { return nil }
            if hint == nil { hint = target }
            visibleExplainsAll = false
          }
        } else {
          if isCancelled() { return nil }
          missed.append(token)
        }
      }
      // With three or more meaningful words one may be missing, but never an intent word.
      let allowedMisses = tokens.count >= 3 ? 1 : 0
      guard missed.count <= allowedMisses, !missed.contains(where: markers.contains) else {
        continue
      }
      if place.wholeTitles.contains(wholeQuery) || place.wholeTitles.contains(joinedTokens) {
        total += Weight.exactTitleBonus
      }
      let coverage = Double(tokens.count - missed.count) / Double(tokens.count)
      ranked.append(
        (
          index,
          SettingsSearchResult(
            entryID: place.id, kind: place.kind, coverage: coverage, score: total,
            hint: visibleExplainsAll ? nil : hint)
        ))
    }
    if isCancelled() { return nil }
    ranked.sort {
      if $0.result.coverage != $1.result.coverage { return $0.result.coverage > $1.result.coverage }
      if $0.result.score != $1.result.score { return $0.result.score > $1.result.score }
      let kinds = (Self.kindRank($0.result.kind), Self.kindRank($1.result.kind))
      if kinds.0 != kinds.1 { return kinds.0 < kinds.1 }
      return $0.index < $1.index
    }
    if isCancelled() { return nil }
    return (ranked.prefix(Self.resultCap).map(\.result), wordCount)
  }

  private func typoTarget(
    _ token: String, tokenCount: Int, _ place: Place, isCancelled: () -> Bool
  ) -> String? {
    let limit = tokenCount >= 9 ? 2 : 1
    // `sortedTypoTargets` is pre-sorted alphabetically so the same search always shows the same hint.
    for entry in place.sortedTypoTargets {
      if isCancelled() { return nil }
      if abs(entry.count - tokenCount) > limit { continue }
      if SearchText.editDistance(token, entry.word, limit: limit) <= limit {
        return entry.surface
      }
    }
    return nil
  }

  /// Whether a typo landed on a word the row already shows, so it needs no hint.
  private func typoIsVisible(
    _ token: String, tokenCount: Int, _ place: Place, isCancelled: () -> Bool
  ) -> Bool {
    let limit = tokenCount >= 9 ? 2 : 1
    for word in place.visibleTitle.keys {
      if isCancelled() { return false }
      if SearchText.editDistance(token, word, limit: limit) <= limit {
        return true
      }
    }
    return false
  }

  private static func kindRank(_ kind: SettingsMapItemKind) -> Int {
    switch kind {
    case .setting: 0
    case .choice: 1
    case .feature: 2
    case .action: 3
    }
  }
}
