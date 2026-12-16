import EnviousWisprCore
import Testing

@testable import EnviousWisprAppKit

/// #4578 §3.3: the one rule for which speech engine a job may use. When this fails, a job
/// starts on a missing engine (and downloads it), dictation silently switches engines, or a
/// meeting loses its transcript although another engine is downloaded.
@Suite(.tags(.productOutcome))
struct SpeechJobAdmissionTests {
  typealias Job = SpeechJobAdmission.Job

  /// Every job with the requested engine installed: it is used, alone or beside the other.
  @Test(
    "the requested engine, when downloaded, is always the one used",
    arguments: [
      Job.dictation, .fileImport, .recoveryReplay, .benchmark, .meetingStart, .meetingTranscript,
      .importedFileRetranscribe,
    ])
  func requestedInstalled(job: Job) {
    #expect(
      SpeechJobAdmission.decide(job, requested: .parakeet, installed: [.parakeet])
        == .use(.parakeet))
    #expect(
      SpeechJobAdmission.decide(job, requested: .whisper, installed: [.parakeet, .whisper])
        == .use(.whisper))
  }

  @Test(
    "a job on one model never switches engines: the missing one is named",
    arguments: [Job.dictation, .fileImport, .recoveryReplay, .benchmark, .meetingTranscript])
  func personPresentJobsStop(job: Job) {
    #expect(
      SpeechJobAdmission.decide(job, requested: .parakeet, installed: [.whisper])
        == .stop(.engineNotDownloaded(.parakeet)))
    #expect(
      SpeechJobAdmission.decide(job, requested: .whisper, installed: [])
        == .stop(.engineNotDownloaded(.whisper)))
  }

  @Test("Transcribe again with a named model never substitutes; with nothing downloaded it says so")
  func importedRetranscribe() {
    #expect(
      SpeechJobAdmission.decide(.importedFileRetranscribe, requested: .parakeet, installed: [.whisper])
        == .stop(.engineNotDownloaded(.parakeet)))
    #expect(
      SpeechJobAdmission.decide(.importedFileRetranscribe, requested: .whisper, installed: [])
        == .stop(.noEngineDownloaded))
  }

  @Test("a meeting records when any engine is downloaded, and not at all when none is")
  func meetingStart() {
    #expect(
      SpeechJobAdmission.decide(.meetingStart, requested: .parakeet, installed: [.whisper])
        == .use(.parakeet))
    #expect(
      SpeechJobAdmission.decide(.meetingStart, requested: .whisper, installed: [])
        == .stop(.noEngineDownloaded))
  }

  // MARK: - #5414 §3.9: the model a meeting's transcript runs on

  typealias Decision = SpeechJobAdmission.MeetingModelDecision
  typealias Availability = SpeechJobAdmission.MeetingModelAvailability

  /// Languages of these tests, not the real lists. "every" is known to all four models; "wide"
  /// only to Whisper and Cohere; "cohere" only to Cohere; "fast" only to Parakeet; "none" to none.
  static let known: [String: Set<SpeechModelID>] = [
    "every": [.parakeet, .whisper, .cohereLarge, .cohereSmall],
    "wide": [.whisper, .cohereLarge, .cohereSmall],
    "cohere": [.cohereLarge, .cohereSmall],
    "fast": [.parakeet],
    "none": [],
  ]

  static func decide(
    _ chosen: SpeechModelID, _ language: String?, installed: Set<SpeechModelID>,
    missing: Availability = .notDownloaded
  ) -> Decision {
    SpeechJobAdmission.meetingModel(
      chosen: chosen, language: language,
      availability: { installed.contains($0) ? .installed : missing },
      knows: { known[$1]?.contains($0) == true })
  }

  struct Row: Sendable, CustomTestStringConvertible {
    let chosen: SpeechModelID
    let language: String?
    let installed: Set<SpeechModelID>
    let expected: Decision
    init(
      _ chosen: SpeechModelID, _ language: String?, _ installed: Set<SpeechModelID>,
      _ expected: Decision
    ) {
      self.chosen = chosen
      self.language = language
      self.installed = installed
      self.expected = expected
    }
    var testDescription: String {
      "\(chosen.rawValue) \(language ?? "auto") on \(installed.map(\.rawValue).sorted())"
    }
  }

  static let all: Set<SpeechModelID> = [.parakeet, .whisper, .cohereLarge, .cohereSmall]

  /// Written by hand from the plan's table, one model fewer at a time.
  static let rows: [Row] = [
    // Cohere Large: Small, Whisper, Parakeet.
    Row(.cohereLarge, nil, all, .use(.cohereLarge, language: nil)),
    Row(.cohereLarge, "every", all, .use(.cohereLarge, language: "every")),
    Row(
      .cohereLarge, "every", [.cohereSmall, .whisper, .parakeet],
      .fallback(.cohereSmall, .notDownloaded, language: "every")),
    Row(
      .cohereLarge, "every", [.whisper, .parakeet],
      .fallback(.whisper, .notDownloaded, language: "every")),
    Row(
      .cohereLarge, "every", [.parakeet],
      .fallback(.parakeet, .notDownloaded, language: "every")),
    Row(.cohereLarge, nil, [.whisper, .parakeet], .fallback(.whisper, .notDownloaded, language: nil)),
    Row(.cohereLarge, "fast", all, .fallback(.parakeet, .languageNotSupported, language: "fast")),
    // Cohere Small: Large, Whisper, Parakeet.
    Row(.cohereSmall, "cohere", all, .use(.cohereSmall, language: "cohere")),
    Row(
      .cohereSmall, nil, [.cohereLarge, .whisper, .parakeet],
      .fallback(.cohereLarge, .notDownloaded, language: nil)),
    Row(
      .cohereSmall, "wide", [.whisper, .parakeet],
      .fallback(.whisper, .notDownloaded, language: "wide")),
    Row(.cohereSmall, nil, [.parakeet], .fallback(.parakeet, .notDownloaded, language: nil)),
    Row(
      .cohereSmall, "fast", [.cohereSmall, .whisper, .parakeet],
      .fallback(.parakeet, .languageNotSupported, language: "fast")),
    // Parakeet: Whisper, Cohere Large, Cohere Small.
    Row(.parakeet, nil, all, .use(.parakeet, language: nil)),
    Row(.parakeet, "wide", all, .fallback(.whisper, .languageNotSupported, language: "wide")),
    Row(
      .parakeet, "wide", [.parakeet, .cohereLarge, .cohereSmall],
      .fallback(.cohereLarge, .languageNotSupported, language: "wide")),
    Row(
      .parakeet, "wide", [.parakeet, .cohereSmall],
      .fallback(.cohereSmall, .languageNotSupported, language: "wide")),
    Row(
      .parakeet, nil, [.whisper, .cohereLarge, .cohereSmall],
      .fallback(.whisper, .notDownloaded, language: nil)),
    // Whisper: Parakeet, Cohere Large, Cohere Small.
    Row(.whisper, "every", all, .use(.whisper, language: "every")),
    Row(
      .whisper, "every", [.parakeet, .cohereLarge, .cohereSmall],
      .fallback(.parakeet, .notDownloaded, language: "every")),
    Row(
      .whisper, "wide", [.parakeet, .cohereLarge, .cohereSmall],
      .fallback(.cohereLarge, .notDownloaded, language: "wide")),
    Row(.whisper, nil, [.cohereSmall], .fallback(.cohereSmall, .notDownloaded, language: nil)),
    // No installed model knows the language: today's rule, on Auto, and no language note.
    Row(.parakeet, "wide", [.parakeet], .use(.parakeet, language: nil)),
    Row(.cohereLarge, "none", all, .use(.cohereLarge, language: nil)),
    Row(
      .whisper, "wide", [.parakeet], .fallback(.parakeet, .notDownloaded, language: nil)),
    Row(
      .cohereLarge, "none", [.cohereSmall, .whisper],
      .fallback(.cohereSmall, .notDownloaded, language: nil)),
    // Nothing installed.
    Row(.parakeet, nil, [], .stop), Row(.whisper, "every", [], .stop),
    Row(.cohereLarge, "every", [], .stop), Row(.cohereSmall, nil, [], .stop),
  ]

  @Test("a meeting's model follows the approved order, and the language set for it", arguments: rows)
  func meetingModelTable(row: Row) {
    #expect(Self.decide(row.chosen, row.language, installed: row.installed) == row.expected)
  }

  @Test(
    "why the chosen model cannot run is kept as the reason",
    arguments: [
      (Availability.notDownloaded, MeetingTranscriptFallbackReason.notDownloaded),
      (.deliveryDisabled, .deliveryDisabled), (.modelUnavailable, .modelUnavailable),
    ])
  func meetingModelReason(missing: Availability, reason: MeetingTranscriptFallbackReason) {
    // The same reason with and without a language the chosen model also lacks.
    for language in [nil, "every", "fast"] {
      #expect(
        Self.decide(.cohereLarge, language, installed: [.parakeet], missing: missing)
          == .fallback(.parakeet, reason, language: language))
    }
  }

  /// Every chosen model, installed set and language: the promises no single row shows.
  @Test("a meeting's model is always installed, and the chosen one whenever it fits")
  func meetingModelInvariants() {
    let models = SpeechModelID.allCases
    var checked = 0
    for chosen in models {
      for mask in 0..<(1 << models.count) {
        let installed = Set(models.indices.filter { mask & (1 << $0) != 0 }.map { models[$0] })
        for language in [nil] + Self.known.keys.sorted().map(Optional.some) {
          checked += 1
          let fits = language.map { Self.known[$0]!.contains(chosen) } ?? true
          let anyFits = language.map { !Self.known[$0]!.isDisjoint(with: installed) } ?? true
          let context = "\(chosen) \(language ?? "auto") \(installed)"
          switch Self.decide(chosen, language, installed: installed) {
          case .use(let model, let used):
            #expect(model == chosen && installed.contains(chosen), "\(context)")
            #expect(fits || !anyFits, "another model knew the language: \(context)")
            #expect(used == (fits ? language : nil), "\(context)")
          case .fallback(let model, let reason, let used):
            #expect(model != chosen && installed.contains(model), "\(context)")
            #expect(!(installed.contains(chosen) && fits), "\(context)")
            #expect(
              (reason == .languageNotSupported) == installed.contains(chosen), "\(context)")
            #expect(used == (anyFits ? language : nil), "\(context)")
          case .stop:
            #expect(installed.isEmpty, "\(context)")
          }
        }
      }
    }
    #expect(checked == 4 * 16 * 6)
  }
}
