import EnviousWisprAppKitTestSupport
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #3482 chunk 3: how a typed search's vector is scored against the place vectors. **When this
/// fails, the meaning pass ranks the wrong settings, or scores places in a language the user did
/// not ask for.** Vectors here are three numbers long and chosen so the cosines are known by hand.
@Suite("Settings search place vectors (#3482)", .tags(.productOutcome))
struct SettingsSearchPlaceVectorsTests {

  /// Rows: r0 (1,0,0), r1 (0,1,0), r2 (0,0,1), r3 (0.5,0.5,0), r4 (3,4,0). Both r3 and r4 are
  /// exact in half precision and not unit length.
  static let rows: [Float16] = [1, 0, 0, 0, 1, 0, 0, 0, 1, 0.5, 0.5, 0, 3, 4, 0]

  static func vectors() -> SettingsSearchPlaceVectors {
    SettingsSearchPlaceVectors(
      dimension: 3, rowCount: 5, textsSHA256: "t",
      entries: [
        "a": .init(main: ["en": 0, "de": 1], languages: ["en": [3]]),
        "b": .init(main: ["en": 2], languages: ["de": [1], "fr": [0]]),
        "c": .init(main: [:], languages: [:]),
        "d": .init(main: ["en": 4], languages: [:]),
      ], rows: rows)
  }

  static let order = ["a", "b", "c", "d"]

  private func scores(
    _ query: [Float], app: String = "en", languages: [String] = ["en"]
  ) throws -> [Double] {
    let view = try #require(
      Self.vectors().view(entryIDs: Self.order, appLanguage: app, vocabularyLanguages: languages))
    return try #require(view.similarities(query: query)).values
  }

  @Test("a place scores its best row, and a place with no row scores -1")
  func bestRowWins() throws {
    // Active: the English name row and the English words.
    // a: rows r0, r3. b: r2. c: none. d: r4 normalized to (0.6, 0.8, 0).
    // r3 normalized is (0.70711, 0.70711, 0).
    let x = try scores([1, 0, 0])
    #expect(abs(x[0] - 1.0) < 1e-6)  // r0
    #expect(abs(x[1] - 0.0) < 1e-6)
    #expect(x[2] == -1)
    #expect(abs(x[3] - 0.6) < 1e-6)
    let y = try scores([0, 1, 0])
    #expect(abs(y[0] - 0.70710678) < 1e-6)  // r3 beats r0
    #expect(abs(y[3] - 0.8) < 1e-6)  // r4 is scored as a unit vector
  }

  @Test("the typed vector's length does not matter")
  func queryIsNormalized() throws {
    let long = try scores([2, 0, 0])
    let unit = try scores([1, 0, 0])
    #expect(zip(long, unit).allSatisfy { abs($0 - $1) < 1e-6 })
  }

  @Test("only the active languages' rows are scored")
  func activeLanguagesOnly() throws {
    // German words active: b gains r1; a keeps only its English-app name row r0 (en words off).
    let german = try scores([0, 1, 0], languages: ["de"])
    #expect(abs(german[1] - 1.0) < 1e-6)  // b: r2 and r1
    #expect(abs(german[0] - 0.0) < 1e-6)  // a: r0 only
    // French words active: b gains r0.
    let french = try scores([1, 0, 0], languages: ["fr"])
    #expect(abs(french[1] - 1.0) < 1e-6)
    // No vocabulary language: only the name rows. a is r0 and b is r2.
    let none = try scores([0, 0, 1], languages: [])
    #expect(abs(none[1] - 1.0) < 1e-6 && abs(none[0]) < 1e-6)
    // The app language picks the name row: German name row of a is r1.
    let deApp = try scores([0, 1, 0], app: "de", languages: [])
    #expect(abs(deApp[0] - 1.0) < 1e-6)
    #expect(deApp[1] == -1, "b has no German name row and none of its words are active")
  }

  @Test("a place the vectors were not built for refuses the whole view")
  func unknownPlaceRefusesTheView() {
    #expect(
      Self.vectors().view(
        entryIDs: ["a", "no-such-place"], appLanguage: "en", vocabularyLanguages: ["en"]) == nil)
  }

  @Test("an unusable typed vector scores nothing")
  func unusableQueries() throws {
    let view = try #require(
      Self.vectors().view(entryIDs: Self.order, appLanguage: "en", vocabularyLanguages: ["en"]))
    #expect(view.similarities(query: [1, 0]) == nil)
    #expect(view.similarities(query: [0, 0, 0]) == nil)
    #expect(view.similarities(query: [1, .nan, 0]) == nil)
    #expect(view.similarities(query: [.infinity, 0, 0]) == nil)
  }

  // MARK: - Loading

  private struct Built {
    let assets: SettingsSearchMeaningAssets
    let manifest: SettingsSearchMeaningAssets.Manifest
  }

  /// A one-row, three-number asset folder with a matching manifest, then `mutate` may damage it.
  private func build(
    rows: Int = 1, dimension: Int = 3, binBytes: Int? = nil,
    entries: String = #"{"a":{"main":{"en":0},"languages":{}}}"#,
    corruptBinAfterHashing: Bool = false
  ) throws -> Built {
    let directory = TestTemporaryDirectory.url.appendingPathComponent(
      "place-vectors-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let bin = Data(repeating: 0x3C, count: binBytes ?? rows * dimension * 2)
    let index = Data(
      """
      {"schema":"settings-search-place-vectors","version":1,"dimension":\(dimension),\
      "dtype":"float16","rows":\(rows),"textsSHA256":"t","entries":\(entries)}
      """.utf8)
    try bin.write(to: directory.appendingPathComponent("place-vectors.bin"))
    try index.write(to: directory.appendingPathComponent("place-vectors.json"))
    let manifestJSON = """
      {"schema":"settings-search-meaning-assets","version":1,
       "encoder":{"directory":"e.mlmodelc","treeSHA256":"x","sequenceLength":32,"queryPrefix":"query: ",\
      "padTokenID":1,"dimension":\(dimension),"inputs":["input_ids","attention_mask"],"output":"embedding",\
      "sourcePackageSHA256":"x","sourcePackageBytes":1},
       "tokenizer":{"file":"t.unigram","sha256":"x","bytes":1,"source":{}},
       "placeVectors":{"bin":{"sha256":"\(SettingsSearchMeaningAssets.sha256Hex(bin))","bytes":\(bin.count)},
        "index":{"sha256":"\(SettingsSearchMeaningAssets.sha256Hex(index))","bytes":\(index.count)},
        "textsSHA256":"t","rows":\(rows),"dimension":\(dimension),"dtype":"float16"},
       "selfTest":[],
       "sources":{"mapSHA256":"m","vocabularySHA256":"v"}}
      """
    if corruptBinAfterHashing {
      try Data(repeating: 0x00, count: bin.count).write(
        to: directory.appendingPathComponent("place-vectors.bin"))
    }
    let manifest = try JSONDecoder().decode(
      SettingsSearchMeaningAssets.Manifest.self, from: Data(manifestJSON.utf8))
    return Built(assets: SettingsSearchMeaningAssets(directory: directory), manifest: manifest)
  }

  @Test("matching files load")
  func loadsConsistentAssets() throws {
    let built = try build()
    let vectors = try SettingsSearchPlaceVectors.load(
      assets: built.assets, manifest: built.manifest)
    #expect(vectors.rowCount == 1 && vectors.dimension == 3)
    #expect(vectors.entries["a"]?.main == ["en": 0])
  }

  @Test("a vector file that is not the one in the manifest is refused")
  func changedVectorsAreRefused() throws {
    let built = try build(corruptBinAfterHashing: true)
    #expect(throws: SettingsSearchMeaningAssets.AssetError.hashMismatch("place-vectors.bin")) {
      try SettingsSearchPlaceVectors.load(assets: built.assets, manifest: built.manifest)
    }
  }

  @Test("an index that names a row outside the file, or a wrong file size, is refused")
  func inconsistentIndexIsRefused() throws {
    let outside = try build(entries: #"{"a":{"main":{"en":1},"languages":{}}}"#)
    #expect(throws: SettingsSearchPlaceVectors.LoadError.self) {
      try SettingsSearchPlaceVectors.load(assets: outside.assets, manifest: outside.manifest)
    }
    // One row of three half-precision numbers is 6 bytes, not 8.
    let short = try build(binBytes: 8)
    #expect(throws: SettingsSearchPlaceVectors.LoadError.self) {
      try SettingsSearchPlaceVectors.load(assets: short.assets, manifest: short.manifest)
    }
  }

  // MARK: - Score-bit and fused-order golden (#5171)

  /// One golden row: a shipped fixture query vector scored against one active-language snapshot.
  struct Golden {
    let query: String
    let snapshot: String
    /// FNV-1a 64 over every similarity's bit pattern, in catalog order.
    let scoreBits: UInt64
    /// The fused order with no word results (the meaning pass alone decides).
    let meaningOnly: [String]
    /// The fused order with the tie word hits below.
    let withWords: [String]
  }

  /// The snapshots scored: English only (so every non-English fixture query is in an inactive
  /// language), a German app with English and German words active, and English names with no
  /// word language active (21 places have no English name row there and all score -1).
  static let goldenSnapshots: [(name: String, app: String, languages: [String])] = [
    ("en", "en", ["en"]), ("de+en", "de", ["en", "de"]), ("en-names", "en", []),
  ]

  /// Word results with equal coverage and score, so their fused order is decided by the meaning
  /// similarity and, where that is equal too, by the word matcher's order. The two start-word
  /// places have no English name row, so in "en-names" both score -1: a tie the word order
  /// settles (French before German, against the catalog's order).
  static let goldenWordHits = [
    SettingsSearchWordHit(entryID: "theme", coverage: 1, score: 10),
    SettingsSearchWordHit(entryID: "showInDock", coverage: 1, score: 10),
    SettingsSearchWordHit(entryID: "startWordLanguage.fr", coverage: 1, score: 10),
    SettingsSearchWordHit(entryID: "startWordLanguage.de", coverage: 1, score: 10),
  ]

  static func fnv1a(_ values: [Double]) -> UInt64 {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for value in values {
      var bits = value.bitPattern
      for _ in 0..<8 {
        hash ^= bits & 0xff
        hash = hash &* 0x0000_0100_0000_01b3
        bits >>= 8
      }
    }
    return hash
  }

  /// Captured on the unmodified base (99a36e201) before #5171 changed the worker's source
  /// lifetime. Never edit these literals to make a change pass: a difference is a regression in
  /// the projection, its normalization, its matrix order or the scoring call.
  static let golden: [Golden] = [
    .init(query: "restore clipboard", snapshot: "en", scoreBits: 0x78cbded9b0aa83a,
      meaningOnly: ["restoreClipboard", "quickAddClipboardFallback"], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de", "restoreClipboard", "quickAddClipboardFallback"]),
    .init(query: "pill position", snapshot: "en", scoreBits: 0x93960e96f1a48f15,
      meaningOnly: ["pillPosition"], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de", "pillPosition"]),
    .init(query: "unload model", snapshot: "en", scoreBits: 0xa61f5ff5ccb720c8,
      meaningOnly: ["unloadModel", "unloadPolishModel"], withWords: ["theme", "showInDock", "startWordLanguage.fr", "startWordLanguage.de", "unloadModel", "unloadPolishModel"]),
    .init(query: "pause duration", snapshot: "en", scoreBits: 0x8306879ef205af13,
      meaningOnly: ["pauseDuration", "mediaDuringDictation.pause", "localModel.resume"], withWords: ["showInDock", "theme", "startWordLanguage.de", "startWordLanguage.fr", "pauseDuration", "mediaDuringDictation.pause", "localModel.resume"]),
    .init(query: "Zwischenablage wiederherstellen", snapshot: "en", scoreBits: 0x76d28d92c67c4173,
      meaningOnly: [], withWords: ["showInDock", "startWordLanguage.de", "theme", "startWordLanguage.fr"]),
    .init(query: "Position auf dem Bildschirm", snapshot: "en", scoreBits: 0xbb9800ad32289fa5,
      meaningOnly: [], withWords: ["theme", "startWordLanguage.de", "showInDock", "startWordLanguage.fr"]),
    .init(query: "Modell entladen", snapshot: "en", scoreBits: 0x2f196c7d53f68834,
      meaningOnly: [], withWords: ["showInDock", "theme", "startWordLanguage.de", "startWordLanguage.fr"]),
    .init(query: "Pausendauer", snapshot: "en", scoreBits: 0x429a1e083260cdff,
      meaningOnly: ["mediaDuringDictation.pause"], withWords: ["startWordLanguage.de", "theme", "showInDock", "startWordLanguage.fr", "mediaDuringDictation.pause"]),
    .init(query: "presse-papiers", snapshot: "en", scoreBits: 0xb1f5083e399df0af,
      meaningOnly: [], withWords: ["theme", "startWordLanguage.de", "showInDock", "startWordLanguage.fr"]),
    .init(query: "portapapeles", snapshot: "en", scoreBits: 0xafc91abe37f7b3d5,
      meaningOnly: [], withWords: ["theme", "showInDock", "startWordLanguage.de", "startWordLanguage.fr"]),
    .init(query: "ショートカットキー", snapshot: "en", scoreBits: 0x24a1fd372f2e929f,
      meaningOnly: [], withWords: ["theme", "startWordLanguage.fr", "showInDock", "startWordLanguage.de"]),
    .init(query: "不说话了就自动停止录音", snapshot: "en", scoreBits: 0x19f0c505aa520e2b,
      meaningOnly: [], withWords: ["startWordLanguage.de", "showInDock", "startWordLanguage.fr", "theme"]),
    .init(query: "الميكروفون", snapshot: "en", scoreBits: 0x8e9adc0dead94f7b,
      meaningOnly: ["dictation.tab.microphone"], withWords: ["theme", "startWordLanguage.fr", "showInDock", "startWordLanguage.de", "dictation.tab.microphone"]),
    .init(query: "микрофон", snapshot: "en", scoreBits: 0x60b92565dcfca999,
      meaningOnly: ["dictation.tab.microphone"], withWords: ["theme", "startWordLanguage.de", "startWordLanguage.fr", "showInDock", "dictation.tab.microphone"]),
    .init(query: "माइक्रोफ़ोन", snapshot: "en", scoreBits: 0x622d63fc50f4b46c,
      meaningOnly: [], withWords: ["theme", "startWordLanguage.fr", "showInDock", "startWordLanguage.de"]),
    .init(query: "말 안 하면 녹음 자동으로 멈추기", snapshot: "en", scoreBits: 0xe82d0cbdfc51eb73,
      meaningOnly: [], withWords: ["startWordLanguage.fr", "startWordLanguage.de", "showInDock", "theme"]),
    .init(query: "mikrofon", snapshot: "en", scoreBits: 0xd87135201633e7c2,
      meaningOnly: ["dictation.tab.microphone"], withWords: ["theme", "startWordLanguage.de", "showInDock", "startWordLanguage.fr", "dictation.tab.microphone"]),
    .init(query: "restore clipboard", snapshot: "de+en", scoreBits: 0x666f91880b388bfd,
      meaningOnly: ["restoreClipboard"], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de", "restoreClipboard"]),
    .init(query: "pill position", snapshot: "de+en", scoreBits: 0xac2c0ebec09fecef,
      meaningOnly: [], withWords: ["theme", "showInDock", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "unload model", snapshot: "de+en", scoreBits: 0xdee7ebb8d4929d86,
      meaningOnly: [], withWords: ["theme", "showInDock", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "pause duration", snapshot: "de+en", scoreBits: 0x3e76ec38117006ce,
      meaningOnly: ["localModel.resume"], withWords: ["theme", "showInDock", "startWordLanguage.de", "startWordLanguage.fr", "localModel.resume"]),
    .init(query: "Zwischenablage wiederherstellen", snapshot: "de+en", scoreBits: 0x2570bd20342e4e7f,
      meaningOnly: ["restoreClipboard", "dictation.tab.clipboard", "automaticDictationPaste", "quickAddClipboardFallback"], withWords: ["showInDock", "theme", "startWordLanguage.de", "startWordLanguage.fr", "restoreClipboard", "dictation.tab.clipboard", "automaticDictationPaste", "quickAddClipboardFallback"]),
    .init(query: "Position auf dem Bildschirm", snapshot: "de+en", scoreBits: 0xe479b84ecd4c7b9a,
      meaningOnly: ["pillPosition", "pillPosition.bottom", "pillPosition.top"], withWords: ["theme", "showInDock", "startWordLanguage.de", "startWordLanguage.fr", "pillPosition", "pillPosition.bottom", "pillPosition.top"]),
    .init(query: "Modell entladen", snapshot: "de+en", scoreBits: 0x80850fecd49fc432,
      meaningOnly: [], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "Pausendauer", snapshot: "de+en", scoreBits: 0xe5c666a6f76e76e6,
      meaningOnly: ["pauseDuration"], withWords: ["theme", "showInDock", "startWordLanguage.de", "startWordLanguage.fr", "pauseDuration"]),
    .init(query: "presse-papiers", snapshot: "de+en", scoreBits: 0x6766878326b87a1d,
      meaningOnly: ["recordingChime.paperTap"], withWords: ["theme", "showInDock", "startWordLanguage.fr", "startWordLanguage.de", "recordingChime.paperTap"]),
    .init(query: "portapapeles", snapshot: "de+en", scoreBits: 0xb0b3d0b09c22e115,
      meaningOnly: [], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "ショートカットキー", snapshot: "de+en", scoreBits: 0x94eacdd4f96d74d8,
      meaningOnly: [], withWords: ["theme", "startWordLanguage.de", "startWordLanguage.fr", "showInDock"]),
    .init(query: "不说话了就自动停止录音", snapshot: "de+en", scoreBits: 0x43282af82406419d,
      meaningOnly: [], withWords: ["startWordLanguage.de", "startWordLanguage.fr", "showInDock", "theme"]),
    .init(query: "الميكروفون", snapshot: "de+en", scoreBits: 0x915b7dc400edc1b1,
      meaningOnly: [], withWords: ["theme", "startWordLanguage.fr", "startWordLanguage.de", "showInDock"]),
    .init(query: "микрофон", snapshot: "de+en", scoreBits: 0x1d5cb9d48cdee934,
      meaningOnly: ["dictation.tab.microphone", "inputDevice.auto", "inputSocket", "inputDevice"], withWords: ["startWordLanguage.fr", "startWordLanguage.de", "theme", "showInDock", "dictation.tab.microphone", "inputDevice.auto", "inputSocket", "inputDevice"]),
    .init(query: "माइक्रोफ़ोन", snapshot: "de+en", scoreBits: 0xf19e1f4671c704cf,
      meaningOnly: [], withWords: ["theme", "startWordLanguage.fr", "showInDock", "startWordLanguage.de"]),
    .init(query: "말 안 하면 녹음 자동으로 멈추기", snapshot: "de+en", scoreBits: 0x91deb2121c369257,
      meaningOnly: [], withWords: ["startWordLanguage.fr", "startWordLanguage.de", "showInDock", "theme"]),
    .init(query: "mikrofon", snapshot: "de+en", scoreBits: 0x37d3019f17edd1bc,
      meaningOnly: ["dictation.tab.microphone", "inputDevice", "permission.microphone", "inputSocket"], withWords: ["theme", "showInDock", "startWordLanguage.de", "startWordLanguage.fr", "dictation.tab.microphone", "inputDevice", "permission.microphone", "inputSocket"]),
    .init(query: "restore clipboard", snapshot: "en-names", scoreBits: 0xfc76b7fd132046df,
      meaningOnly: [], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "pill position", snapshot: "en-names", scoreBits: 0xbb196ecb1884f174,
      meaningOnly: [], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "unload model", snapshot: "en-names", scoreBits: 0x57aeec7e199c4cc6,
      meaningOnly: [], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "pause duration", snapshot: "en-names", scoreBits: 0x99f2f1f8eabd4297,
      meaningOnly: [], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "Zwischenablage wiederherstellen", snapshot: "en-names", scoreBits: 0x128e3a8bdc67f12a,
      meaningOnly: [], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "Position auf dem Bildschirm", snapshot: "en-names", scoreBits: 0x52eac312c4318e58,
      meaningOnly: [], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "Modell entladen", snapshot: "en-names", scoreBits: 0xefa5d8f63333adac,
      meaningOnly: [], withWords: ["theme", "showInDock", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "Pausendauer", snapshot: "en-names", scoreBits: 0x792d879e5f64323,
      meaningOnly: [], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "presse-papiers", snapshot: "en-names", scoreBits: 0x53d96454a85bb288,
      meaningOnly: [], withWords: ["theme", "showInDock", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "portapapeles", snapshot: "en-names", scoreBits: 0x5b167ec4fbbe238,
      meaningOnly: [], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "ショートカットキー", snapshot: "en-names", scoreBits: 0x85a6901de4d95e99,
      meaningOnly: [], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "不说话了就自动停止录音", snapshot: "en-names", scoreBits: 0xc99cf2fa60d80047,
      meaningOnly: [], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "الميكروفون", snapshot: "en-names", scoreBits: 0x726a2cf0abfcd1bf,
      meaningOnly: [], withWords: ["theme", "showInDock", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "микрофон", snapshot: "en-names", scoreBits: 0x7f0afe4f2e01207e,
      meaningOnly: [], withWords: ["theme", "showInDock", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "माइक्रोफ़ोन", snapshot: "en-names", scoreBits: 0x15be4aa04222643b,
      meaningOnly: [], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "말 안 하면 녹음 자동으로 멈추기", snapshot: "en-names", scoreBits: 0x752a4d3fb7e528c7,
      meaningOnly: [], withWords: ["showInDock", "theme", "startWordLanguage.fr", "startWordLanguage.de"]),
    .init(query: "mikrofon", snapshot: "en-names", scoreBits: 0x97561f23220a8104,
      meaningOnly: [], withWords: ["theme", "showInDock", "startWordLanguage.fr", "startWordLanguage.de"]),
  ]

  @Test("the shipped place vectors score fixture queries to the same bits and fused order")
  func scoreBitAndFusedOrderGolden() throws {
    let assets = SettingsSearchMeaningAssetsTests.assets()
    let manifest = try assets.loadManifest()
    try assets.verifyLoadedFiles(manifest)
    let places = try SettingsSearchPlaceVectors.load(assets: assets, manifest: manifest)
    let ids = SettingsSearchCatalog.entries.map(\.id)
    let fixture = try SettingsSearchMeaningEncoderTests.fixture()
    var actual: [Golden] = []
    var tiedPairs = 0
    for snapshot in Self.goldenSnapshots {
      let view = try #require(
        places.view(
          entryIDs: ids, appLanguage: snapshot.app, vocabularyLanguages: snapshot.languages))
      for item in fixture.queries {
        let similarities = try #require(view.similarities(query: item.vector))
        let values = similarities.values
        let meaningOnly = try #require(
          SettingsSearchMeaningFusion.rank(wordHits: [], similarities: similarities))
        let withWords = try #require(
          SettingsSearchMeaningFusion.rank(
            wordHits: Self.goldenWordHits, similarities: similarities))
        // Neighbours in the fused order with equal similarity: a tie the fusion's order settles.
        let shown = withWords.compactMap { result in ids.firstIndex(of: result.entryID) }
        tiedPairs += zip(shown, shown.dropFirst()).filter { values[$0] == values[$1] }.count
        actual.append(
          Golden(
            query: item.q, snapshot: snapshot.name, scoreBits: Self.fnv1a(values),
            meaningOnly: meaningOnly.map(\.entryID), withWords: withWords.map(\.entryID)))
      }
    }
    let dump = actual.map {
      "    .init(query: \"\($0.query)\", snapshot: \"\($0.snapshot)\", scoreBits: 0x\(String($0.scoreBits, radix: 16)),\n"
        + "      meaningOnly: \($0.meaningOnly), withWords: \($0.withWords)),"
    }.joined(separator: "\n")
    #expect(tiedPairs > 0, "no fused order holds two neighbours with equal similarity")
    #expect(actual.count == Self.golden.count, "golden rows; actual:\n\(dump)")
    for (got, want) in zip(actual, Self.golden) {
      #expect(got.query == want.query && got.snapshot == want.snapshot)
      #expect(got.scoreBits == want.scoreBits, "\(want.query) [\(want.snapshot)] score bits")
      #expect(got.meaningOnly == want.meaningOnly, "\(want.query) [\(want.snapshot)] meaning order")
      #expect(got.withWords == want.withWords, "\(want.query) [\(want.snapshot)] fused order")
    }
  }
}
