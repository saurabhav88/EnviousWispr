import Foundation
import Testing

@testable import EnviousWisprAppKit

/// Settings search with both legs, words and the meaning pass, through the same model the window
/// uses (#3482 plan §3.7a, §18). When this fails, a search the measured winner answers (or a plain
/// name the word leg already answers) shows the wrong setting first in the shipped search box.
@MainActor
@Suite("Settings search with the meaning pass (#3482)", .tags(.productOutcome, .localParallel))
struct SettingsSearchBothLegsTests {
  /// The committed assets.
  static func worker() -> SettingsSearchMeaningWorker {
    SettingsSearchMeaningWorker.bundled(
      assets: SettingsSearchMeaningAssets(
        directory: RepoRoot.sourceURL("Sources/EnviousWispr/Resources/SettingsSearchMeaning")))
  }

  /// A deadline no Debug test process reaches: these rows judge the ranking a completed pass
  /// gives, never the deadline (`SettingsSearchModelTests` owns that, #3545). The shipped
  /// deadline is measured in its own campaign.
  static let noDeadline: @Sendable () async -> Void = {
    try? await Task.sleep(for: .seconds(600))  // test-fixture-timer: a deadline these rows never reach
  }

  static func model(_ language: String) throws -> SettingsSearchModel {
    let index =
      try language == "de"
      ? SettingsSearchMatchingTests.german.get() : SettingsSearchMatchingTests.english.get()
    return SettingsSearchModel(
      loadIndex: { index }, meaningWorker: worker(), meaningDeadlineElapses: noDeadline,
      announce: { _ in },
      announcementDelay: .seconds(60))
  }

  /// Clicks the field, waits until the search data is loaded, then types `query` and waits for the
  /// meaning pass to finish (or be skipped). A search typed during the load keeps its first rows in
  /// place (#5406), so it does not show the ranking these rows judge.
  static func search(_ model: SettingsSearchModel, _ query: String) async -> [String] {
    model.prepareForSearch()
    let loaded = await SettingsSearchModelTests.waitUntil(seconds: 60) {
      guard case .ready = model.indexState else { return false }
      return model.meaningModel == .ready
    }
    #expect(loaded, "the search data did not load for \(query)")
    model.setQuery(query)
    let settled = await SettingsSearchModelTests.waitUntil(seconds: 60) {
      guard case .ready = model.indexState else { return false }
      return !model.isWordSearchPending && model.meaningModel == .ready
        && model.meaningPass != .pending
    }
    #expect(settled, "search did not settle for \(query)")
    return model.results.map(\.entryID)
  }

  @Test("the meaning pass loads from the committed assets and is not skipped")
  func meaningPassRuns() async throws {
    let model = try Self.model("en")
    _ = await Self.search(model, "mic")
    #expect(model.meaningPass == .completed, "the meaning pass was skipped")
  }

  /// The plan's §18 acceptance (first place, and the listed others in the top five) is binding:
  /// no row here is waived. The expected answers are the measured winner's, adopted by the
  /// founder on 2026-10-07 (#3482 §18, option 1a); a failing row is a ranking change.
  func check(_ row: SettingsSearchMatchingTests.Row, _ ids: [String]) {
    guard let first = row.first else {
      #expect(ids.isEmpty, "\(row.testDescription) answered \(Array(ids.prefix(5)))")
      return
    }
    #expect(ids.first == first, "\(row.testDescription): \(Array(ids.prefix(5)))")
    for id in row.alsoInTopFive {
      #expect(
        ids.prefix(5).contains(id), "\(row.testDescription): \(id) not in \(Array(ids.prefix(5)))")
    }
  }

  @Test("each both-legs row shows its setting first, and its others in the top five")
  func bothLegsTable() async throws {
    let english = try Self.model("en")
    let german = try Self.model("de")
    for row in SettingsSearchMatchingTests.bothLegsTable {
      check(row, await Self.search(row.language == "de" ? german : english, row.query))
    }
  }

  /// #4105 / #4320: the EnviousMeet Live Preview and Transcript language rows, by their names in
  /// English and German, through the shipped search with both legs. #4320 founder decision 9: a
  /// search for "Live Preview" shows both dictation's and EnviousMeet's Live Preview, told apart
  /// by their page breadcrumbs; the old meeting name still finds the meeting card.
  @Test(
    "Live Preview finds both dictation's and EnviousMeet's, and Transcript language is found first")
  func meetingLanguageRowsAreFound() async throws {
    let english = try Self.model("en")
    let german = try Self.model("de")
    for (model, query) in [(english, "live preview"), (german, "Live-Vorschau")] {
      let ids = Array(await Self.search(model, query).prefix(5))
      #expect(
        !Set(ids).isDisjoint(with: [
          "livePreview", "dictation.tab.livePreview", "section.livePreview",
        ]),
        "\(query): dictation's Live Preview in \(ids)")
      #expect(ids.contains("meetingLiveWords"), "\(query): EnviousMeet's Live Preview in \(ids)")
    }
    #expect(
      SettingsSearchPresentation.breadcrumb(of: .livePreview)
        != SettingsSearchPresentation.breadcrumb(of: .meetingLiveWords),
      "the two Live Preview results show different pages")
    let rows: [(SettingsSearchModel, String, String)] = [
      (german, "Live-Transkript", "meetingLiveWords"),
      (english, "transcript language", "meetingTranscriptLanguage"),
      (german, "Transkriptsprache", "meetingTranscriptLanguage"),
    ]
    for (model, query, expected) in rows {
      let ids = await Self.search(model, query)
      #expect(ids.first == expected, "\(query): \(Array(ids.prefix(5)))")
    }
    // The engine choices are found under their row.
    let apple = await Self.search(english, "apple live preview in meetings")
    #expect(apple.prefix(5).contains("meetingLiveWords.apple"), "apple: \(Array(apple.prefix(5)))")
    let universal = await Self.search(german, "Universal für die Live-Vorschau im Meeting")
    #expect(
      universal.prefix(5).contains("meetingLiveWords.universal"),
      "universal: \(Array(universal.prefix(5)))")
  }

  /// #3973 PR B, renamed in #5282: the EnviousMeet Transcription tab (id `meetings.tab.models`)
  /// is found by its reviewed phrases in English and German.
  @Test("the EnviousMeet Transcription tab is found first by its phrases in English and German")
  func meetingModelsTabIsFound() async throws {
    let rows: [(SettingsSearchModel, String)] = [
      (try Self.model("en"), "meeting transcription settings"),
      (try Self.model("de"), "Einstellungen für die Transkription von Meetings"),
    ]
    for (model, query) in rows {
      let ids = await Self.search(model, query)
      #expect(ids.first == "meetings.tab.models", "\(query): \(Array(ids.prefix(5)))")
    }
  }

  @Test("the word-leg rows keep their answers with the meaning pass on")
  func wordRowsHold() async throws {
    let english = try Self.model("en")
    let german = try Self.model("de")
    let overrides = SettingsSearchMatchingTests.bothLegsOverrides
    for wordRow in SettingsSearchMatchingTests.queryTable
      + SettingsSearchMatchingTests.sentenceTable
    {
      let row =
        overrides.first { $0.language == wordRow.language && $0.query == wordRow.query } ?? wordRow
      check(row, await Self.search(row.language == "de" ? german : english, row.query))
    }
    // Every override replaces a real word-leg row, so none silently stops being checked.
    for row in overrides {
      #expect(
        (SettingsSearchMatchingTests.queryTable + SettingsSearchMatchingTests.sentenceTable)
          .contains { $0.language == row.language && $0.query == row.query },
        "\(row.testDescription) overrides no word-leg row")
    }
  }

  /// #4473: a search naming an EG-1 size reaches an EG-1 place on the AI Polish page, in English
  /// and German. A user typing "EG-1 Micro" would otherwise find nothing about the card they want.
  /// #4501 added the bare size words below; "smaller model" and "kleineres Modell" still are not
  /// asserted (gaps).
  @Test("searches naming an EG-1 size reach an EG-1 place on the AI Polish page")
  func eg1SizeSearchesReachEG1() async throws {
    let english = try Self.model("en")
    let german = try Self.model("de")
    let places: Set<String> = [
      "aiPolishProvider.egOne", "aiPolish.providerSection", "aiPolish.whyUse.egOne",
      "aiPolishProvider", "section.aiPolishModel",
    ]
    let rows: [(SettingsSearchModel, String)] = [
      (english, "EG-1 Mini"), (english, "EG-1 Micro"), (german, "EG-1 Mini"),
      (german, "EG-1 Micro"),
    ]
    for (model, query) in rows {
      let ids = Array(await Self.search(model, query).prefix(5))
      let landed = ids.contains { places.contains($0) || $0.hasPrefix("localModel.") }
      #expect(landed, "\(query): \(ids)")
    }
  }

  /// #4501: the bare size words and "model size" reach the EG-1 choice (`aiPolishProvider.egOne`,
  /// where the size cards live), measured with each language's real index and a finished meaning
  /// pass. A word entry would score 110 and outrank the microphone titles and S1-mini's title
  /// (100), so "Micro" and "Mini" ride on phrases (45): the microphone places and S1-mini keep
  /// first place and EG-1 joins the top five where the words are unambiguous. In French and
  /// Spanish a bare "micro" means microphone and several places score 110 for it, so EG-1 does
  /// not surface for "Micro" or "Mini" there by design (a microphone place leads "Micro" and an
  /// S1-mini or local-model place leads "Mini"); "taille" and "tamaño" work.
  /// #4841: the silent-microphone switch is found by what a user calls it, with a finished
  /// meaning pass. When this fails, someone looking for the warning switch does not find it.
  @Test("the silent-microphone warning switch is found by its own words (#4841)")
  func silentMicWarningIsFound() async throws {
    let rows: [(String, String)] = [
      ("en", "silent microphone"), ("en", "silence warning"), ("en", "silent input alert"),
      ("de", "Mikrofonstille"), ("de", "Stillehinweis"),
    ]
    for (language, query) in rows {
      let model = try Self.model(language)
      let ids = await Self.search(model, query)
      #expect(model.meaningPass == .completed, "the meaning pass did not finish for \(query)")
      #expect(
        ids.prefix(3).contains("silentMicWarning"), "\(language) \(query): \(Array(ids.prefix(5)))")
    }
  }

  @Test("size searches reach the EG-1 choice without displacing the microphone or S1-mini (#4501)")
  func eg1SizeWordsReachEG1Choice() async throws {
    func model(_ index: Result<SettingsSearchIndex, any Error>) throws -> SettingsSearchModel {
      let index = try index.get()
      return SettingsSearchModel(
        loadIndex: { index }, meaningWorker: Self.worker(), meaningDeadlineElapses: Self.noDeadline,
        announce: { _ in }, announcementDelay: .seconds(60))
    }
    let egOne = "aiPolishProvider.egOne"
    func isS1Place(_ id: String) -> Bool {
      id.hasPrefix("s1") || id.hasPrefix("localModel.")
        || id.localizedCaseInsensitiveContains("s1Mini")
    }
    /// Searches and requires the meaning pass to have finished, so a skipped pass cannot pass.
    func search(_ model: SettingsSearchModel, _ query: String) async -> [String] {
      let ids = await Self.search(model, query)
      #expect(model.meaningPass == .completed, "the meaning pass did not finish for \(query)")
      return ids
    }
    func isMicrophone(_ id: String) -> Bool {
      id.localizedCaseInsensitiveContains("microphone") || id.hasPrefix("micReadiness")
        || id.hasPrefix("inputDevice")
    }
    let s1Mini: Set<String> = ["aiPolish.whyUse.s1Mini", "aiPolishProvider.s1Mini"]

    // "model size" in every language: the EG-1 choice is in the top three.
    let sizeWords: [(String, Result<SettingsSearchIndex, any Error>, String)] = [
      ("en", SettingsSearchMatchingTests.english, "model size"),
      ("de", SettingsSearchMatchingTests.german, "Modellgröße"),
      ("fr", SettingsSearchMatchingTests.french, "taille du modèle"),
      ("es", SettingsSearchMatchingTests.spanish, "tamaño del modelo"),
    ]
    for (language, index, query) in sizeWords {
      let ids = Array(await search(try model(index), query).prefix(3))
      #expect(ids.contains(egOne), "\(language) \(query): \(ids)")
    }

    // "Micro" and "Mini" in English and German: the microphone places or S1-mini stay first. EG-1
    // is in the top five for "Mini" and the top six for "Micro": #4841 added a fifth place whose
    // title names the microphone ("Warn when the microphone is silent"), and a title match outranks
    // EG-1's "EG-1 Micro" phrase by design. Founder decision 2026-11-22: accept sixth place.
    for (language, index) in [
      ("en", SettingsSearchMatchingTests.english), ("de", SettingsSearchMatchingTests.german),
    ] {
      let micro = await search(try model(index), "Micro")
      #expect(micro.first.map(isMicrophone) == true, "\(language) Micro first: \(micro.prefix(5))")
      #expect(micro.prefix(6).contains(egOne), "\(language) Micro: \(micro.prefix(8))")
      let mini = await search(try model(index), "Mini")
      #expect(mini.first.map(s1Mini.contains) == true, "\(language) Mini first: \(mini.prefix(5))")
      #expect(mini.prefix(5).contains(egOne), "\(language) Mini: \(mini.prefix(8))")
    }

    // French and Spanish: the documented limit. Microphone places and S1-mini places lead, and
    // EG-1 is not put above them.
    for (language, index) in [
      ("fr", SettingsSearchMatchingTests.french), ("es", SettingsSearchMatchingTests.spanish),
    ] {
      let micro = await search(try model(index), "Micro")
      #expect(micro.first.map(isMicrophone) == true, "\(language) Micro first: \(micro.prefix(5))")
      #expect(!micro.prefix(1).contains(egOne), "\(language) Micro: EG-1 must not lead")
      let mini = await search(try model(index), "Mini")
      #expect(mini.first.map(isS1Place) == true, "\(language) Mini first: \(mini.prefix(5))")
      #expect(!mini.prefix(1).contains(egOne), "\(language) Mini: EG-1 must not lead")
    }
  }

  @Test("meaning_elapsed_ms counts encoding and scoring, never the model load")
  func elapsedExcludesLoad() async throws {
    let assets = SettingsSearchMeaningAssets(
      directory: RepoRoot.sourceURL("Sources/EnviousWispr/Resources/SettingsSearchMeaning"))
    // The load is held back three seconds on purpose; `search` waits for it before it types.
    let worker = SettingsSearchMeaningWorker {
      try await Task.sleep(for: .seconds(3))  // test-fixture-timer: the delayed load is the control
      return try await SettingsSearchMeaningWorker.loadProduction(assets: assets)
    }
    let index = try SettingsSearchMatchingTests.english.get()
    let model = SettingsSearchModel(
      loadIndex: { index }, meaningWorker: worker, meaningDeadlineElapses: Self.noDeadline,
      announce: { _ in },
      announcementDelay: .seconds(60))
    _ = await Self.search(model, "mic")
    let elapsed = try #require(model.meaningElapsedMilliseconds, "no meaning time recorded")
    guard case .ready(let loadMilliseconds) = await worker.ensureLoaded() else {
      Issue.record("the meaning pass did not load")
      return
    }
    #expect(loadMilliseconds >= 3_000, "the control delay did not happen: \(loadMilliseconds) ms")
    #expect(elapsed < 3_000, "\(elapsed) ms includes the three-second load")
  }

  @Test("a place only the meaning model found carries no match hint")
  func meaningOnlyHasNoHint() async throws {
    let model = try Self.model("en")
    let words = try SettingsSearchMatchingTests.english.get().results(
      for: "use a different microphone")
    _ = await Self.search(model, "use a different microphone")
    let wordIDs = Set(words.map(\.entryID))
    for result in model.results where !wordIDs.contains(result.entryID) {
      #expect(result.hint == nil, "\(result.entryID) invented a hint")
    }
  }
}

/// #3545 plan §3.5: the meaning deadline's measurement. Opt-in: runs only when the runner sets
/// `TEST_RUNNER_EW_MEANING_CAMPAIGN` (`cold:<n>` for one process-cold first pass, or `warm` for
/// one unmeasured warm-up and 30 measured warm passes) and `TEST_RUNNER_EW_MEANING_OUT` (a JSONL
/// file each measured pass is appended to). `scripts/settings-map/meaning-deadline-campaign.sh`
/// drives it. A pass is timed from the moment its search reaches the full index until the model
/// says meaning answered, through the window's own model and the production worker over the
/// committed assets, with a deadline it never reaches, so no sample is cut short.
@MainActor
@Suite(
  "Settings search meaning deadline campaign (#3545, opt-in)", .tags(.harnessContract),
  .enabled(if: ProcessInfo.processInfo.environment["EW_MEANING_CAMPAIGN"] != nil))
struct SettingsSearchMeaningCampaignTests {
  /// The distinct English practice searches of the Phase 0 bench, in fixture order (distinct, so
  /// every measured search is a new query the model runs).
  static func queries() throws -> [String] {
    var seen: Set<String> = []
    return try SettingsSearchBenchParityTests.fixture().golden.filter { $0.lang == "en" }.map(\.q)
      .filter { seen.insert($0).inserted }
  }

  struct Sample: Encodable {
    let phase: String
    let index: Int
    let query: String
    let milliseconds: Double
    let outcome: String
    let meaningElapsedMilliseconds: Double?
    let loadMilliseconds: Double?
  }

  static func append(_ sample: Sample, to path: String) throws {
    var line = try JSONEncoder().encode(sample)
    line.append(0x0A)
    let url = URL(fileURLWithPath: path)
    if !FileManager.default.fileExists(atPath: path) {
      try Data().write(to: url)
    }
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: line)
  }

  static func outcome(_ pass: SettingsSearchModel.MeaningPass) -> String {
    switch pass {
    case .pending: "pending"
    case .completed: "completed"
    case .skipped: "skipped"
    case .abandoned: "abandoned"
    }
  }

  /// Waits until the meaning model is ready and the pass for the current query has ended; false
  /// at the bound. A first search answers by words while the model loads, then runs again with
  /// meaning, so a cold sample is the time until meaning answered.
  static func passEnded(_ model: SettingsSearchModel) async -> Bool {
    await SettingsSearchModelTests.waitUntil(seconds: 120) {
      guard case .ready = model.indexState else { return false }
      return !model.isWordSearchPending && model.meaningModel == .ready
        && model.meaningPass != .pending
    }
  }

  @Test("measure meaning pass wall time")
  func measure() async throws {
    let environment = ProcessInfo.processInfo.environment
    let phase = try #require(environment["EW_MEANING_CAMPAIGN"])
    let out = try #require(environment["EW_MEANING_OUT"], "EW_MEANING_OUT is not set")
    let queries = try Self.queries()
    try #require(queries.count >= 61, "the practice set has \(queries.count) English searches")
    let index = try SettingsSearchMatchingTests.english.get()
    let gate = AsyncGate()
    let worker = SettingsSearchBothLegsTests.worker()
    let model = SettingsSearchModel(
      loadIndex: {
        await gate.wait()
        return index
      }, meaningWorker: worker, meaningDeadlineElapses: SettingsSearchBothLegsTests.noDeadline,
      announce: { _ in }, announcementDelay: .seconds(600))
    func load() async -> Double? {
      if case .ready(let ms) = await worker.ensureLoaded() { return ms }
      return nil
    }

    // The first pass of this process: the search waits on the index, the clock starts as the
    // index arrives, and the pass pays for the model load.
    let first: Int
    if phase.hasPrefix("cold:") {
      first = try #require(Int(phase.dropFirst(5)))
      try #require((0..<30).contains(first), "cold runs are numbered 0 to 29")
    } else {
      try #require(phase == "warm", "EW_MEANING_CAMPAIGN is cold:<n> or warm")
      first = 30
    }
    // #4772: the title index is built before the clock starts, as an open window has it, so the
    // cold samples time the full index and the meaning pass only.
    try #require(await SettingsSearchModelTests.prepared(model), "the title index never arrived")
    model.setQuery(queries[first])
    let started = ContinuousClock.now
    await gate.open()
    try #require(await Self.passEnded(model), "the first pass never ended")
    let firstTime = started.duration(to: .now)
    if phase != "warm" {
      try Self.append(
        Sample(
          phase: "cold", index: first, query: queries[first],
          milliseconds: Self.milliseconds(firstTime), outcome: Self.outcome(model.meaningPass),
          meaningElapsedMilliseconds: model.meaningElapsedMilliseconds,
          loadMilliseconds: await load()), to: out)
      return
    }
    // Warm: the first pass above was the unmeasured warm-up.
    for number in 31..<61 {
      let query = queries[number]
      let start = ContinuousClock.now
      model.setQuery(query)
      try #require(await Self.passEnded(model), "pass \(number) never ended")
      let time = start.duration(to: .now)
      try Self.append(
        Sample(
          phase: "warm", index: number, query: query, milliseconds: Self.milliseconds(time),
          outcome: Self.outcome(model.meaningPass),
          meaningElapsedMilliseconds: model.meaningElapsedMilliseconds,
          loadMilliseconds: await load()), to: out)
    }
  }

  static func milliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
  }
}
