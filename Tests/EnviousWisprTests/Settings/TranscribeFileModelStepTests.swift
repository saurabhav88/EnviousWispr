import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5414: the Transcription step of Transcribe a File, as values.
///
/// **When this fails, a person choosing a model for one file sees the wrong time for their
/// file, a Use that takes a model that cannot write the file's language, a box whose
/// buttons do something else than they say, or a line that says dictation changed.**
@Suite(.tags(.productOutcome))
struct TranscribeFileModelStepTests {
  typealias Step = TranscribeFileModelStep

  private static let rows = SpeechModelTable.rows()
  private static let parakeetName = SpeechModelTable.row(for: .parakeet).name

  /// A 62-minute file, as in the approved screens.
  private func facts(
    model: SpeechModelID = .parakeet, language: LanguageMode = .auto,
    installs: [SpeechModelID: SpeechModelChoice.Install] = [
      .parakeet: .ready, .cohereLarge: .ready, .cohereSmall: .notDownloaded, .whisper: .ready,
    ],
    downloadPick: SpeechModelID? = nil
  ) -> Step.Facts {
    Step.Facts(
      rows: Self.rows, choice: FileSpeechChoice(model: model, language: language),
      dictationModel: .parakeet, installs: installs, downloadPick: downloadPick,
      audioSeconds: 62 * 60)
  }

  private func item(_ items: [SpeechModelChoice.Item], _ model: SpeechModelID)
    -> SpeechModelChoice.Item?
  {
    items.first { $0.row.model == model }
  }

  // MARK: - The list

  @Test("the file's model reads Selected; the Time column is this file's speech-to-text time")
  func listOnAutomatic() throws {
    let items = Step.items(facts())
    #expect(item(items, .parakeet)?.install == .inUse)
    #expect(item(items, .cohereLarge)?.install == .ready)
    #expect(items.allSatisfy { $0.warning == nil })
    // #5414: where Small is suggested, only Large says so, and it stays a model the file can use.
    var suggesting = facts()
    suggesting.suggestsSmall = true
    let suggested = Step.items(suggesting)
    #expect(suggested.filter { $0.warning == .slowOnThisMac }.map(\.row.model) == [.cohereLarge])
    #expect(item(suggested, .cohereLarge)?.install == .ready)
    // 3,720 s of audio on the M6: Parakeet at 404x is 9.2 s; Cohere Large at 78.7x is 47.3 s;
    // Cohere Small at 184x is 20.2 s; Whisper at 48.5x is 76.7 s.
    #expect(item(items, .parakeet)?.cells[.time]?.text == "9 s")
    #expect(item(items, .cohereLarge)?.cells[.time]?.text == "47 s")
    #expect(item(items, .cohereSmall)?.cells[.time]?.text == "20 s")
    #expect(item(items, .whisper)?.cells[.time]?.text == "1 min")
    let best = items.filter { $0.cells[.time]?.isBest == true }.map(\.row.model)
    #expect(best == [.parakeet], "the shortest time is marked once")
    #expect(items.map { $0.cells[.languages]?.text } == ["25", "14", "14", "99+"])
    #expect(items.map { $0.cells[.size]?.text } == ["632 MB", "1.4 GB", "386 MB", "886 MB"])
    #expect(Step.time(facts()) == .file(audioSeconds: 62 * 60))
  }

  @Test("Parakeet v3 still serving under a blocked upgrade is on this Mac for the file")
  func stillServingModelContinues() {
    let live: [SpeechModelID: SpeechModelChoice.Install] = [
      .parakeet: .failed(.couldNotLoad, saved: nil), .whisper: .notDownloaded,
    ]
    let blocked = Step.installs(live, unknown: [], stillServes: [], dictation: .whisper)
    #expect(facts(installs: blocked).canContinue == false)
    let serving = Step.installs(live, unknown: [], stillServes: [.parakeet], dictation: .whisper)
    #expect(serving[.parakeet] == .ready)
    #expect(facts(installs: serving).canContinue)
    let settling = Step.installs([:], unknown: [.whisper], stillServes: [], dictation: .whisper)
    #expect(settling[.whisper] == .ready, "dictation's model counts while its fact settles")
  }

  @Test("a model that does not know the file's language says so and shows no time")
  func listForJapanese() {
    let items = Step.items(facts(model: .cohereLarge, language: .locked("ja")))
    let parakeet = item(items, .parakeet)
    #expect(parakeet?.cells[.time] == nil)
    #expect(parakeet?.cells[.languages]?.text == "25", "the other columns stay")
    if case .doesNotKnow(let name) = parakeet?.warning {
      #expect(
        name == LanguageCatalog.entry(forLockedCode: "ja", spelling: .american).nameInSentence)
    } else {
      Issue.record("Parakeet should say it does not know Japanese")
    }
    #expect(item(items, .cohereLarge)?.cells[.time]?.text == "47 s")
    #expect(item(items, .cohereLarge)?.cells[.time]?.isBest == false)
    #expect(item(items, .cohereSmall)?.cells[.time]?.isBest == true)
  }

  @Test("Try Again on a Parakeet that stopped loading loads it again, and keeps the file's model")
  func couldNotLoad() {
    let f = facts(
      model: .whisper,
      installs: [.parakeet: .failed(.couldNotLoad, saved: nil), .whisper: .ready])
    #expect(Step.press(.tryAgain, on: .parakeet, f) == .retryLoad(.parakeet))
    #expect(Step.press(.removeLeftovers, on: .parakeet, f) == .nothing)
  }

  // MARK: - The line above the buttons

  @Test("Use is on only for a model on this Mac that knows the file's language")
  func continueGate() {
    #expect(facts().canContinue)
    #expect(Step.footer(facts()).text == "All models run on this Mac.")
    #expect(!Step.footer(facts()).isShown, "nothing to say when Use simply works")

    let missing = facts(model: .cohereSmall)
    #expect(!missing.canContinue)
    #expect(
      Step.footer(missing) == Step.Footer(
        text: "Choose a model that is on this Mac, then press Use.", isWarning: true))

    let mismatch = facts(language: .locked("ja"))
    #expect(!mismatch.canContinue)
    let japanese = LanguageCatalog.entry(forLockedCode: "ja", spelling: .american).nameInSentence
    #expect(
      Step.footer(mismatch)
        == Step.Footer(
          text: "\(Self.parakeetName) does not know \(japanese). Choose another model.",
          isWarning: true))
  }

  @Test("while another model downloads, Use still takes the file's model")
  func downloadingLine() {
    var installs = facts().installs
    installs[.cohereSmall] = .downloading(percent: 40)
    let downloading = facts(installs: installs, downloadPick: .cohereSmall)
    #expect(downloading.canContinue)
    #expect(Step.footer(downloading).isShown)
    #expect(
      Step.footer(downloading).text
        == "Cohere Small is downloading, 40%. You can still press Use \(Self.parakeetName).")
    installs[.cohereSmall] = .paused(percent: 40)
    #expect(
      Step.footer(facts(installs: installs, downloadPick: .cohereSmall)).text
        == "Cohere Small is paused at 40%. You can still press Use \(Self.parakeetName).")
  }

  // MARK: - Presses

  @Test("Use on a model that knows the file's language chooses it; Selected does nothing")
  func useKnown() {
    #expect(Step.press(.use, on: .whisper, facts()) == .choose(.whisper))
    #expect(
      Step.press(.download, on: .cohereSmall, facts()) == .download(.cohereSmall, anyway: nil))
    #expect(Step.press(.pause, on: .cohereSmall, facts()) == .pause(.cohereSmall))
  }

  @Test("Resume keeps the yes of Download & use anyway, for the same model and language only")
  func resumeKeepsTheYes() {
    var paused = facts(
      model: .whisper, language: .locked("hi"),
      installs: [.whisper: .ready, .cohereSmall: .paused(percent: 40)],
      downloadPick: .cohereSmall)
    #expect(
      Step.press(.resume, on: .cohereSmall, paused) == .download(.cohereSmall, anyway: nil))
    paused.downloadAnyway = "hi"
    #expect(
      Step.press(.resume, on: .cohereSmall, paused) == .download(.cohereSmall, anyway: "hi"))
    paused.installs[.cohereSmall] = .failed(.connectionLost, saved: nil)
    #expect(
      Step.press(.tryAgain, on: .cohereSmall, paused) == .download(.cohereSmall, anyway: "hi"))
    paused.installs[.cohereSmall] = .paused(percent: 40)
    paused.choice.language = .locked("ru")
    #expect(
      Step.press(.resume, on: .cohereSmall, paused) == .download(.cohereSmall, anyway: nil))
  }

  @Test("Use on a model that does not know the language asks; Use anyway sets Automatic")
  func useUnknownAsks() throws {
    let japanese = facts(model: .cohereLarge, language: .locked("ja"))
    guard case .ask(let dialog) = Step.press(.use, on: .parakeet, japanese) else {
      Issue.record("expected the does-not-know box")
      return
    }
    let name = LanguageCatalog.entry(forLockedCode: "ja", spelling: .american).nameInSentence
    #expect(dialog.title == "\(Self.parakeetName) does not know \(name)")
    #expect(
      dialog.message
        == "If people speak \(name) in this file, the text will be wrong. The file's language changes to Automatic."
    )
    #expect(dialog.accept == "Use anyway")
    #expect(dialog.acceptStep == .chooseWithAutomatic(.parakeet))
    #expect(dialog.other == "Keep Cohere Large")
    #expect(dialog.otherStep == .nothing)
  }

  @Test(
    "a model not on this Mac: Download & use anyway, and the second button offers one that knows")
  func downloadUnknownAsks() throws {
    // The file's model does not know Japanese either, so the box offers Cohere Large instead.
    var installs = facts().installs
    installs[.cohereLarge] = .ready
    installs[.cohereSmall] = .ready
    installs[.parakeet] = .notDownloaded
    let japanese = facts(model: .parakeet, language: .locked("ja"), installs: installs)
    guard case .ask(let dialog) = Step.press(.download, on: .parakeet, japanese) else {
      Issue.record("expected the does-not-know box")
      return
    }
    #expect(dialog.accept == "Download & use anyway")
    #expect(dialog.acceptStep == .download(.parakeet, anyway: "ja"))
    #expect(dialog.other == "Use Cohere Large")
    #expect(dialog.otherStep == .choose(.cohereLarge))
  }

  // MARK: - Words

  @Test("Review names the file's language, or Automatic")
  func languageLine() {
    #expect(Step.languageLine(FileSpeechChoice(model: .parakeet)) == "Language: Automatic")
    let greek = LanguageCatalog.entry(forLockedCode: "el", spelling: .american).nameInSentence
    #expect(
      Step.languageLine(FileSpeechChoice(model: .cohereLarge, language: .locked("el")))
        == "Language: \(greek)")
  }

  @Test("the step's fixed lines read as approved")
  func fixedLines() {
    #expect(
      Step.onlyThisFile(dictation: "Parakeet Ultra")
        == "Only for this file. Dictation keeps Parakeet Ultra.")
    #expect(Step.dictationStillUses("Parakeet Ultra") == "Dictation still uses Parakeet Ultra.")
    #expect(Step.heading == "Choose a speech model")
    #expect(Step.languageTitle == "Language of this file")
    #expect(Step.noLanguageSet == "No language is set.")
  }
}
