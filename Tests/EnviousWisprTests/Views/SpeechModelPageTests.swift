import EnviousWisprCore
import EnviousWisprModelDelivery
import EnviousWisprPipeline
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5414: every decision the Speech model page draws: the closed card, the "next" line, the open
/// list's top, row warnings, the footer, both dialogs, what each press does and Faster
/// Transcription. When this fails, the page says the wrong thing about a model or a press does
/// something the approved design (`final-settings/lab3.js`) does not.
@Suite(.tags(.productOutcome))
@MainActor
struct SpeechModelPageTests {
  typealias P = SpeechModelPage

  private static let rows = SpeechModelTable.rows()

  private func facts(
    selected: SpeechModelID = .parakeet,
    _ installs: [SpeechModelID: SpeechModelChoice.Install] = [
      .parakeet: .ready
    ], language: String? = nil, languageName: String = "", held: SpeechModelID? = nil,
    anyway: String? = nil, last: SpeechModelID? = nil, note: SpeechModelID? = nil,
    suggestsSmall: Bool = false
  ) -> P.Facts {
    P.Facts(
      rows: Self.rows, selected: selected, installs: installs, language: language,
      languageName: languageName, heldPick: held,
      acceptedAnyway: anyway.flatMap { code in
        (held ?? last).map { .init(model: $0, language: code) }
      }, lastDownloadPick: last,
      languageNote: note, suggestsSmall: suggestsSmall)
  }

  private func name(_ model: SpeechModelID) -> String { SpeechModelTable.row(for: model).name }

  // MARK: - Parakeet's background Ultra download (Codex B2)

  /// 2.6.3's engine card showed the background Ultra download while v3 served: its progress with
  /// Pause, and once paused "Download paused. Resume anytime." with Resume (the pause is kept
  /// across launches, so without Resume the person never gets Ultra). Idle, waiting for disk
  /// space and failed showed nothing. The list shows the same on the Parakeet row, which stays
  /// in use (or selectable) because v3 keeps working.
  @Test("the background Ultra download: progress with Pause, then Resume, while v3 stays in use")
  func backgroundUpgradePauseAndResume() {
    #expect(
      P.upgrade(
        rowIsBackgroundUpgrade: true, needsRetry: false,
        background: .downloading(fraction: 0.426, bytesWritten: 1, totalBytes: 2))
        == .downloading(percent: 42))
    #expect(P.upgrade(rowIsBackgroundUpgrade: true, needsRetry: false, background: .declined) == .paused)
    for quiet in [ParakeetUpgradeCoordinator.BackgroundUpgradeState.idle, .deferredDisk, .failed] {
      #expect(P.upgrade(rowIsBackgroundUpgrade: true, needsRetry: false, background: quiet) == nil)
    }
    // Ultra serving, or a Try Again owed: the download is not the row's business.
    #expect(P.upgrade(rowIsBackgroundUpgrade: false, needsRetry: false, background: .declined) == nil)
    #expect(P.upgrade(rowIsBackgroundUpgrade: true, needsRetry: true, background: .declined) == nil)

    // Paused, Parakeet in use: the row stays in use, says it is paused and offers Resume.
    var paused = facts()
    paused.upgrade = .paused
    let item = P.items(paused, mode: .choose)[0]
    #expect(item.row.model == .parakeet && item.install == .inUse && item.upgrade == .paused)
    #expect(SpeechModelChoice.lead(for: item.install) == .radio(selected: true))
    #expect(
      SpeechModelChoice.right(for: item.install, upgrade: item.upgrade) == .button(.resume))
    #expect(
      SpeechModelChoice.status(for: item, mode: .choose)?.text
        == "Download paused. Resume anytime.")
    #expect(SpeechModelChoice.rowAction(for: item.install) == nil, "the row press still closes")
    #expect(SpeechModelChoice.needsRight([item]))
    #expect(P.press(.resume, on: .parakeet, paused) == .resumeUpgrade)
    #expect(P.card(paused).model == .parakeet)
    // Remove a model never shows it.
    #expect(P.items(paused, mode: .remove)[0].upgrade == nil)
    // Every other row: untouched.
    #expect(P.items(paused, mode: .choose).dropFirst().allSatisfy { $0.upgrade == nil })

    // Downloading, another model in use: Parakeet keeps Use on a press; its control is the
    // progress with the stop button, which pauses the upgrade.
    var running = facts(selected: .cohereSmall, [.parakeet: .ready, .cohereSmall: .ready])
    running.upgrade = .downloading(percent: 42)
    let parakeet = P.items(running, mode: .choose)[0]
    #expect(parakeet.install == .ready)
    #expect(
      SpeechModelChoice.right(for: parakeet.install, upgrade: parakeet.upgrade)
        == .progress(percent: 42))
    #expect(SpeechModelChoice.rowAction(for: parakeet.install) == .use)
    #expect(P.press(.use, on: .parakeet, running) == .use(.parakeet))
    #expect(P.press(.pause, on: .parakeet, running) == .pauseUpgrade)
    #expect(
      SpeechModelChoice.accessibilityValue(for: parakeet, mode: .choose, time: P.time(running))
        == "Fastest, Wait time, 0.2 s, Languages, 25, Size, 632 MB, Downloading 42%, Use")
    // A Pause on any other model's own download is that download's.
    #expect(P.press(.pause, on: .cohereLarge, running) == .pause(.cohereLarge))
  }

  // MARK: - Closed card

  @Test("Whisper's files are not offered as leftovers while its state is being read again")
  func noWhisperLeftoversWhileChecking() {
    let found: Set<SpeechModelID> = [.whisper, .cohereSmall]
    #expect(P.offeredLeftovers(found, whisperState: .checking) == [.cohereSmall])
    #expect(P.offeredLeftovers(found, whisperState: .notDownloaded) == found)
    #expect(P.offeredLeftovers(found, whisperState: nil) == found)
  }

  @Test("the closed card names the model in use with Change, and no model with Choose")
  func closedCard() {
    let live = P.card(facts())
    #expect(live.model == .parakeet && live.button == "Change" && live.warning == nil)
    #expect(live.title == name(.parakeet))

    let gone = P.card(facts(selected: .whisper, [.parakeet: .ready]))
    #expect(gone.model == nil, "a saved model whose files are gone is never shown as in use")
    #expect(gone.title == "No model in use" && gone.button == "Choose")
    #expect(gone.line == "Dictation is off until you choose a model." && gone.lineTone == .warning)

    let firstDownload = P.card(
      facts(selected: .cohereSmall, [.cohereSmall: .downloading(percent: 40)], held: .cohereSmall))
    #expect(firstDownload.line == "Dictation is off for now.")
  }

  @Test("an unsettled install fact keeps the saved model in use, so the card does not flash")
  func unknownCountsAsInUse() {
    var f = facts(selected: .whisper, [:])
    f.unknown = [.whisper]
    #expect(P.card(f).model == .whisper)
  }

  @Test("the model in use that does not know the set language says so on the card")
  func cardLanguageWarning() {
    let f = facts(selected: .parakeet, language: "hi", languageName: "Hindi")
    #expect(P.card(f).warning == "Does not know Hindi")
  }

  // MARK: - Next line

  @Test("the next line: downloading, paused and failed, with and without a model in use")
  func nextLines() {
    let downloading = P.nextLine(
      facts([.parakeet: .ready, .cohereLarge: .downloading(percent: 42)], held: .cohereLarge))
    #expect(
      downloading?.text
        == "\(name(.cohereLarge)) is downloading, 42%. \(name(.parakeet)) stays in use until it is ready."
    )
    #expect(downloading?.progress == 42)

    let offDownloading = P.nextLine(
      facts(selected: .cohereLarge, [.cohereLarge: .downloading(percent: 5)], held: .cohereLarge))
    #expect(
      offDownloading?.text
        == "\(name(.cohereLarge)) is downloading, 5%. Dictation starts when it is ready.")

    let paused = P.nextLine(
      facts([.parakeet: .ready, .whisper: .paused(percent: 30)], last: .whisper))
    #expect(
      paused?.text == "\(name(.whisper)) is paused at 30%.",
      "a paused pick that will be used needs no tail")

    let failed = P.nextLine(
      facts(
        [.parakeet: .ready, .cohereSmall: .failed(.noInternet, saved: nil)], last: .cohereSmall))
    #expect(failed?.text == "\(name(.cohereSmall)) did not download. No internet connection.")
    #expect(failed?.warning == "No internet connection.")

    #expect(P.nextLine(facts()) == nil, "nothing pending: no line")
  }

  @Test("a pending pick that does not know the language says who stays in use")
  func nextLineLanguage() {
    let f = facts(
      [.parakeet: .ready, .cohereLarge: .paused(percent: 10)], language: "hi",
      languageName: "Hindi", last: .cohereLarge)
    #expect(
      P.nextLine(f)?.text
        == "\(name(.cohereLarge)) is paused at 10%. It does not know Hindi, so \(name(.parakeet)) stays in use."
    )
    let off = facts(
      selected: .cohereLarge, [.cohereLarge: .paused(percent: 10)], language: "hi",
      languageName: "Hindi", last: .cohereLarge)
    #expect(
      P.nextLine(off)?.text
        == "\(name(.cohereLarge)) is paused at 10%. It does not know Hindi, so dictation stays off."
    )
  }

  @Test("an accepted anyway for this language keeps the ordinary download tail")
  func anywayTail() {
    let f = facts(
      [.parakeet: .ready, .cohereLarge: .downloading(percent: 9)], language: "hi",
      languageName: "Hindi", held: .cohereLarge, anyway: "hi")
    #expect(
      P.nextLine(f)?.text.hasSuffix("\(name(.parakeet)) stays in use until it is ready.") == true)
    let changed = facts(
      [.parakeet: .ready, .cohereLarge: .downloading(percent: 9)], language: "th",
      languageName: "Thai", held: .cohereLarge, anyway: "hi")
    #expect(P.nextLine(changed)?.text.contains("It does not know Thai") == true)
  }

  @Test("a finished pick that does not know the language: the note, until it is no longer true")
  func languageNote() {
    let f = facts(
      [.parakeet: .ready, .cohereSmall: .ready], language: "hi", languageName: "Hindi",
      note: .cohereSmall)
    #expect(
      P.nextLine(f)?.text
        == "\(name(.cohereSmall)) is ready, but it does not know Hindi. \(name(.parakeet)) stays in use."
    )
    let off = facts(
      selected: .whisper, [.cohereSmall: .ready], language: "hi", languageName: "Hindi",
      note: .cohereSmall)
    #expect(P.nextLine(off)?.text.hasSuffix("Dictation is off.") == true)
    #expect(
      P.nextLine(facts([.parakeet: .ready, .cohereSmall: .ready], note: .cohereSmall)) == nil)
  }

  // MARK: - Open list

  @Test("the open list's top: title, line and Close; Remove a model with Back")
  func listTop() {
    let open = P.listTop(facts(), mode: .choose)
    #expect(
      open
        == P.ListTop(
          title: "Choose a model", subtitle: "All models run on your Mac.", subtitleTone: .plain,
          button: "Close", coverage: "Cohere supports 14 languages. Others may be transcribed incorrectly."))
    let off = P.listTop(facts(selected: .whisper, [:]), mode: .choose)
    #expect(off.subtitle == "No model in use. Dictation is off until you choose a model.")
    #expect(off.subtitleTone == .warning)
    let loading = P.listTop(
      facts([.parakeet: .ready, .whisper: .downloading(percent: 3)], held: .whisper), mode: .choose)
    #expect(
      loading.subtitle
        == "\(name(.whisper)) is downloading. \(name(.parakeet)) stays in use until it is ready.")
    let remove = P.listTop(facts(), mode: .remove)
    #expect(
      remove
        == P.ListTop(
          title: "Remove a model", subtitle: "You can download it again later.",
          subtitleTone: .plain, button: "Back"))
    let full = P.listTop(
      facts([.parakeet: .ready, .cohereLarge: .failed(.needsSpace(bytes: 400_000_000), saved: nil)]
      ),
      mode: .remove)
    #expect(
      full.subtitle
        == "\(name(.cohereLarge)) needs \(SpeechModelTable.sizeText(bytes: 400_000_000)) more space."
    )
  }

  @Test("rows: the model in use shows In use; warnings follow the language and this Mac's memory")
  func items() {
    let f = facts(
      [.parakeet: .ready, .cohereLarge: .notDownloaded], language: "hi", languageName: "Hindi",
      suggestsSmall: true)
    let items = Dictionary(uniqueKeysWithValues: P.items(f, mode: .choose).map { ($0.id, $0) })
    #expect(items[.parakeet]?.install == .inUse)
    #expect(items[.parakeet]?.warning == .doesNotKnow(languageName: "Hindi"))
    #expect(items[.whisper]?.warning == nil)
    #expect(items[.cohereLarge]?.warning == .doesNotKnow(languageName: "Hindi"))
    let auto = Dictionary(
      uniqueKeysWithValues: P.items(facts(suggestsSmall: true), mode: .choose).map { ($0.id, $0) })
    #expect(auto[.cohereLarge]?.warning == .slowOnThisMac)
    #expect(auto[.cohereSmall]?.warning == nil)
    // #5414: where Small is suggested, Large stays listed and its row still downloads and uses it.
    #expect(
      auto[.cohereLarge].map { SpeechModelChoice.rowAction(for: $0.install) } == .some(.download))
    let big = Dictionary(
      uniqueKeysWithValues: P.items(facts(suggestsSmall: false), mode: .choose).map { ($0.id, $0) })
    #expect(big[.cohereLarge]?.warning == nil)
    // Hindi: only Whisper knows it, so only Whisper has a time; nothing to compare it with.
    #expect(items[.whisper]?.cells[.time] == .init(text: "1.1 s", isBest: false))
    #expect(items[.parakeet]?.cells[.time] == nil && items[.cohereLarge]?.cells[.time] == nil)
    #expect(items[.parakeet]?.cells[.size]?.text == "632 MB")
    // Automatic: every model has its wait, the shortest in green.
    #expect(auto[.parakeet]?.cells[.time] == .init(text: "0.2 s", isBest: true))
    #expect(auto[.whisper]?.cells[.time] == .init(text: "2.7 s", isBest: false))
    #expect(P.time(f) == .wait(languageSet: true) && P.time(facts()) == .wait(languageSet: false))
  }

  @Test("the footer adds every model on this Mac, or says none")
  func footer() {
    #expect(
      P.footer(facts(selected: .whisper, [:]))
        == P.Footer(text: "No models on this Mac", offersRemove: false))
    let both = P.footer(facts([.parakeet: .ready, .whisper: .ready]))
    let bytes =
      SpeechModelTable.row(for: .parakeet).downloadBytes
      + SpeechModelTable.row(for: .whisper).downloadBytes
    #expect(
      both
        == P.Footer(
          text: "\(SpeechModelTable.sizeText(bytes: bytes)) used on this Mac", offersRemove: true))
  }

  // MARK: - Presses

  @Test("Use on a model that knows the language switches; one that does not asks first")
  func usePress() {
    #expect(
      P.press(.use, on: .whisper, facts([.parakeet: .ready, .whisper: .ready])) == .use(.whisper))
    let f = facts([.whisper: .ready, .parakeet: .ready], language: "hi", languageName: "Hindi")
    guard case .ask(.language(let d)) = P.press(.use, on: .parakeet, f) else {
      Issue.record("expected the language dialog")
      return
    }
    #expect(d.title == "\(name(.parakeet)) does not know Hindi")
    #expect(
      d.message == "If you switch, Spoken language changes to Automatic and you can't dictate in Hindi.")
    #expect(d.accept == "Switch anyway" && d.keep == "Keep \(name(.parakeet))")
    #expect(P.acceptAnyway(.parakeet, f) == .useWithAutomatic(.parakeet))
  }

  @Test("Download & use asks first about the language, before any disk or network error")
  func downloadPress() {
    let f = facts(language: "hi", languageName: "Hindi")
    guard case .ask(.language(let d)) = P.press(.download, on: .cohereLarge, f) else {
      Issue.record("expected the language dialog")
      return
    }
    #expect(
      d.message
        == "When the download is ready, \(name(.cohereLarge)) replaces \(name(.parakeet)) and Spoken language changes to Automatic. Then you can't dictate in Hindi."
    )
    #expect(d.accept == "Download & use anyway")
    #expect(P.acceptAnyway(.cohereLarge, f) == .download(.cohereLarge, anyway: "hi"))
    let off = facts(selected: .cohereLarge, [:], language: "hi", languageName: "Hindi")
    guard case .ask(.language(let o)) = P.press(.download, on: .cohereLarge, off) else {
      Issue.record("expected the language dialog")
      return
    }
    #expect(o.message.hasPrefix("When the download is ready, dictation starts with"))
    #expect(o.keep == "Cancel")
    let fullDisk = facts(
      [.parakeet: .ready, .cohereLarge: .failed(.needsSpace(bytes: 1), saved: nil)],
      language: "hi", languageName: "Hindi")
    if case .ask(.language) = P.press(.tryAgain, on: .cohereLarge, fullDisk) {
    } else {
      Issue.record("Try Again with nothing saved asks about the language first")
    }
    #expect(P.press(.download, on: .whisper, facts()) == .download(.whisper, anyway: nil))
  }

  @Test("Resume, and Try Again with part saved, never ask")
  func resumeNeverAsks() {
    let f = facts(
      [
        .parakeet: .ready, .cohereLarge: .paused(percent: 20),
        .cohereSmall: .failed(.connectionLost, saved: 30),
      ],
      language: "hi", languageName: "Hindi")
    #expect(P.press(.resume, on: .cohereLarge, f) == .download(.cohereLarge, anyway: nil))
    #expect(P.press(.resume, on: .cohereSmall, f) == .download(.cohereSmall, anyway: nil))
    let accepted = facts(
      [.parakeet: .ready, .cohereLarge: .paused(percent: 20)], language: "hi",
      languageName: "Hindi",
      held: .cohereLarge, anyway: "hi")
    #expect(P.press(.resume, on: .cohereLarge, accepted) == .download(.cohereLarge, anyway: "hi"))
    // A pause ends the held pick; the accepted answer stays.
    let paused = facts(
      [.parakeet: .ready, .cohereLarge: .paused(percent: 20)], language: "hi",
      languageName: "Hindi", anyway: "hi", last: .cohereLarge)
    #expect(P.press(.resume, on: .cohereLarge, paused) == .download(.cohereLarge, anyway: "hi"))
  }

  @Test("the saved part of a stopped download can be removed with no model on this Mac")
  func savedPartCanBeRemoved() {
    let stopped = facts(
      selected: .cohereLarge, [.cohereLarge: .failed(.needsSpace(bytes: 1), saved: 80)])
    #expect(P.footer(stopped).offersRemove && P.canRemove(stopped), "no way to free the disk")
    #expect(
      !P.canRemove(facts(selected: .cohereLarge, [.cohereLarge: .failed(.noInternet, saved: 0)])))
  }

  @Test("Remove asks with what it frees, or what stops working")
  func removeDialog() {
    let other = P.removeDialog(.whisper, facts([.parakeet: .ready, .whisper: .ready]))
    #expect(other.title == "Remove \(name(.whisper))?")
    #expect(
      other.message
        == "This frees \(SpeechModelTable.sizeText(bytes: SpeechModelTable.row(for: .whisper).downloadBytes))."
    )
    // After a server change more is on disk than the percent says; the real size counts.
    var stopped = facts([.parakeet: .ready, .cohereLarge: .paused(percent: 50)])
    stopped.savedBytes = [.cohereLarge: 1_900_000_000]
    #expect(
      P.removeDialog(.cohereLarge, stopped).message
        == "This frees \(SpeechModelTable.sizeText(bytes: 1_900_000_000)).")
    #expect(
      P.removeDialog(.parakeet, facts([.parakeet: .ready, .whisper: .ready])).message
        == "Dictation won't work until you choose or download a model.")
    #expect(
      P.removeDialog(.parakeet, facts()).message
        == "Dictation won't work until you download a model.")
    if case .ask(.remove) = P.press(
      .remove, on: .whisper, facts([.parakeet: .ready, .whisper: .ready]))
    {
    } else {
      Issue.record("Remove always asks")
    }
  }

  // MARK: - Faster Transcription and delivery facts

  @Test("Faster Transcription: off with Cohere, today's lines for Parakeet and Whisper")
  func fasterTranscription() {
    let cohere = P.fasterTranscription(model: .cohereSmall, name: "Cohere Small", languageSet: true)
    #expect(
      cohere == P.FasterTranscription(short: "Not available with Cohere Small.", isEnabled: false))
    #expect(
      P.fasterTranscription(model: .parakeet, name: "", languageSet: false).short
        == "Works during recording; may miss the last words.")
    #expect(P.fasterTranscription(model: .whisper, name: "", languageSet: false).isEnabled == false)
  }

  @Test("delivery states become list installs; a full disk says how much more space")
  func deliveryInstalls() {
    #expect(
      P.install(
        installed: true, removing: false, delivery: .notReady, savedPercent: nil, freeBytes: nil)
        == .ready)
    #expect(
      P.install(
        installed: true, removing: true, delivery: .notReady, savedPercent: nil, freeBytes: nil)
        == .notDownloaded, "a model being removed is never shown as on this Mac")
    #expect(
      P.install(
        installed: false, removing: false,
        delivery: .downloading(fractionCompleted: 0.426, bytesWritten: 1, totalBytes: 2),
        savedPercent: nil, freeBytes: nil) == .downloading(percent: 42))
    #expect(
      P.install(
        installed: false, removing: false, delivery: .cancelled(resumable: true), savedPercent: 37,
        freeBytes: nil) == .paused(percent: 37))
    #expect(
      P.install(
        installed: false, removing: false, delivery: .notReady, savedPercent: 37, freeBytes: nil)
        == .paused(percent: 37), "a relaunch hid the saved part")
    let disk = DeliveryFailure(reason: .insufficientDisk, requiredBytes: 1000)
    #expect(P.failure(disk, freeBytes: 400) == .needsSpace(bytes: 600))
    #expect(P.failure(disk, freeBytes: 1000) == .enoughSpaceNow)
    #expect(P.failure(DeliveryFailure(reason: .sourceUnreachable), freeBytes: 0) == .noInternet)
    #expect(
      P.failure(DeliveryFailure(reason: .integrityMismatch), freeBytes: 0) == .connectionLost)
    #expect(
      P.install(
        whisper: .error("x"), failure: disk, removing: false, savedPercent: 10, freeBytes: 400)
        == .failed(.needsSpace(bytes: 600), saved: 10), "Whisper hid a full disk")
  }

  // MARK: - EnviousMeet's card

  private func meeting(
    _ selected: SpeechModelID, _ installs: [SpeechModelID: SpeechModelChoice.Install],
    dictation: SpeechModelID = .parakeet, language: String? = nil, languageName: String = "",
    held: SpeechModelID? = nil, last: SpeechModelID? = nil
  ) -> P.Facts {
    var f = facts(
      selected: selected, installs, language: language, languageName: languageName, held: held,
      last: last)
    f.place = .meetings
    f.meetingModel = selected
    f.dictationModel = dictation
    return f
  }

  @Test("with no model a meeting's card asks for one and never speaks of dictation")
  func meetingNoModel() {
    let f = meeting(.cohereLarge, [.cohereLarge: .downloading(percent: 5)], held: .cohereLarge)
    let card = P.card(f)
    #expect(card.title == "No model in use" && card.button == "Choose")
    #expect(card.line == "Choose a model to get transcripts." && card.lineTone == .warning)
    #expect(P.nextLine(f)?.text == "Cohere Large is downloading, 5%.")
    let top = P.listTop(meeting(.whisper, [:]), mode: .choose)
    #expect(top.subtitle == "No model in use. Choose one." && top.subtitleTone == .warning)
  }

  @Test("a meeting's next line says which model writes the transcripts meanwhile")
  func meetingNextLines() {
    #expect(
      P.nextLine(
        meeting(
          .parakeet, [.parakeet: .ready, .cohereLarge: .downloading(percent: 42)],
          held: .cohereLarge))?.text
        == "Cohere Large is downloading, 42%. Parakeet Ultra stays in use until then.")
    let hindi = P.nextLine(
      meeting(
        .parakeet, [.parakeet: .ready, .cohereLarge: .downloading(percent: 42)], language: "hi",
        languageName: "Hindi", held: .cohereLarge))
    #expect(
      hindi?.text
        == "Cohere Large is downloading, 42%. It does not know Hindi, so Parakeet Ultra stays in use."
    )
  }

  @Test("the two-models note names dictation's model, Large against Small too, and hides when equal")
  func twoModelsNote() {
    let f = meeting(.cohereSmall, [.cohereSmall: .ready], dictation: .cohereLarge)
    #expect(
      P.twoModelsNote(dictation: .cohereLarge, f)
        == "Dictation uses Cohere Large. If you dictate during a meeting, both models load and your Mac can slow down."
    )
    #expect(P.twoModelsNote(dictation: nil, f) == nil)
    #expect(
      P.twoModelsNote(dictation: .parakeet, meeting(.cohereSmall, [:])) == nil,
      "no model in use: nothing loads twice")
  }

  @Test("a meeting's Time column is for one hour, and Remove mode says who uses each model")
  func meetingRows() throws {
    let f = meeting(
      .cohereSmall, [.parakeet: .ready, .cohereSmall: .ready], dictation: .parakeet)
    let choose = P.items(f, mode: .choose)
    #expect(P.time(f) == .meeting && P.time(facts()) == .wait(languageSet: false))
    // A one-hour meeting on the M6: 8.9 s, 45.7 s, 19.6 s, 74.2 s.
    #expect(choose.map { $0.cells[.time]?.text } == ["9 s", "46 s", "20 s", "1 min"])
    #expect(choose.allSatisfy { $0.usedBy == nil })
    let used = Dictionary(
      uniqueKeysWithValues: P.items(f, mode: .remove).map { ($0.id, $0.usedBy) })
    #expect(used[.parakeet] == "Dictation")
    #expect(used[.cohereSmall] == "EnviousMeet")
    #expect(used[.whisper] == .some(nil), "not on this Mac: nobody uses it")
    let both = P.usedBy(.parakeet, meeting(.parakeet, [.parakeet: .ready]))
    #expect(both == ListFormatter.localizedString(byJoining: ["Dictation", "EnviousMeet"]))
    #expect(P.usedBy(.parakeet, facts()) == nil, "dictation's own list keeps In use")
  }

  @Test("a meeting's language box: the words, and the second button by what is on this Mac")
  func meetingLanguageDialog() {
    func box(_ f: P.Facts, _ model: SpeechModelID) -> P.LanguageDialog {
      P.languageDialog(model, f)
    }
    let keep = box(
      meeting(
        .whisper, [.whisper: .ready, .parakeet: .ready], language: "hi", languageName: "Hindi"),
      .parakeet)
    #expect(keep.title == "Parakeet Ultra does not know Hindi")
    #expect(
      keep.message
        == "If your meetings are in Hindi, the transcripts will be wrong. Transcript language changes to Automatic."
    )
    #expect(keep.accept == "Use anyway" && keep.keep == "Keep Whisper" && keep.keepUses == nil)
    let other = box(
      meeting(
        .parakeet, [.whisper: .ready, .parakeet: .ready], language: "hi", languageName: "Hindi"),
      .cohereLarge)
    #expect(other.accept == "Download & use anyway")
    #expect(other.keep == "Use Whisper" && other.keepUses == .whisper)
    let none = box(
      meeting(.parakeet, [.parakeet: .ready], language: "hi", languageName: "Hindi"), .cohereLarge)
    #expect(none.keep == "Cancel" && none.keepUses == nil)
  }

  @Test("a meeting's Remove box says who uses the model and what new meetings get")
  func meetingRemoveDialog() {
    func message(_ f: P.Facts) -> String { P.removeDialog(.parakeet, f).message }
    let both = message(meeting(.parakeet, [.parakeet: .ready, .whisper: .ready]))
    #expect(both.hasPrefix("This frees "))
    #expect(
      both.hasSuffix(
        "Dictation uses it. Dictation won't work until you choose another model. EnviousMeet uses it. New meetings then use another model on this Mac."
      ))
    #expect(
      message(meeting(.parakeet, [.parakeet: .ready], dictation: .whisper)).hasSuffix(
        "EnviousMeet uses it. New meetings then get no transcript."))
    let unused = message(
      meeting(.whisper, [.parakeet: .ready, .whisper: .ready], dictation: .whisper))
    #expect(!unused.contains("uses it"))
  }

  /// 2.6.3's Parakeet "Speech model couldn't load." with Try again (#3546 row T): the model on
  /// this Mac stopped loading after its tries. Try Again grants a new round and loads now; it
  /// downloads nothing and changes no pick.
  @Test("a Parakeet that stopped loading says so, and Try Again loads it again")
  func parakeetCouldNotLoad() {
    func install(_ installed: Bool?, retry: Bool, removing: Bool = false) -> P.Install {
      P.install(
        parakeetInstalled: installed, olderRejected: false, needsRetry: retry, removing: removing,
        delivery: .admitted, savedPercent: nil, freeBytes: nil)
    }
    #expect(install(true, retry: true) == .failed(.couldNotLoad, saved: nil))
    #expect(install(true, retry: false) == .ready)
    #expect(install(false, retry: true) == .notDownloaded, "nothing here: Download & use")
    #expect(install(nil, retry: true) == .notDownloaded)
    #expect(install(true, retry: true, removing: true) == .notDownloaded)

    var f = facts(selected: .parakeet, [.parakeet: .failed(.couldNotLoad, saved: nil)])
    #expect(P.press(.tryAgain, on: .parakeet, f) == .retryLoad(.parakeet))
    #expect(f.inUse == nil, "dictation stopped: the card says no model is in use")
    #expect(P.canRemove(f), "its files are on this Mac")
    // A blocked Ultra upgrade while v3 serves: still in use, Try Again still offered.
    f.stillServes = [.parakeet]
    #expect(f.inUse == .parakeet)
    let row = P.items(f, mode: .choose).first { $0.id == .parakeet }
    #expect(row?.install == .failed(.couldNotLoad, saved: nil))
    #expect(P.press(.tryAgain, on: .parakeet, f) == .retryLoad(.parakeet))
    // An ordinary failed download still downloads.
    let failed = facts([.parakeet: .ready, .whisper: .failed(.noInternet, saved: nil)])
    #expect(P.press(.tryAgain, on: .whisper, failed) == .download(.whisper, anyway: nil))
  }

  /// 2.6.3's "Remove leftover files" (#4578), for every model.
  @Test("leftover files show only in Remove a model, and open it when nothing else is here")
  func leftoverFiles() {
    var f = facts(selected: .parakeet, [:])
    #expect(P.canRemove(f) == false, "control: nothing to remove")
    #expect(P.items(f, mode: .remove).allSatisfy { !$0.leftovers }, "none: nothing shows")
    f.leftovers = [.whisper, .cohereSmall]
    #expect(P.canRemove(f))
    #expect(P.footer(f).offersRemove)
    let remove = P.items(f, mode: .remove).filter(\.leftovers).map(\.id)
    #expect(remove == [.cohereSmall, .whisper])
    #expect(P.items(f, mode: .choose).allSatisfy { !$0.leftovers }, "choosing shows none")
    #expect(P.press(.removeLeftovers, on: .whisper, f) == .removeLeftovers(.whisper))
  }

  /// Design review: opening from Change scrolled the card's top to the window's top a moment
  /// later, so the heading left the view and the rows slid under the pointer.
  @Test("Change opens the list in place; a choice, Close or Escape brings the section back")
  func pageScroll() {
    for mode in [SpeechModelChoice.Mode.choose, .remove] {
      #expect(P.pageScroll(to: .open(mode), fromCard: true) == .stay, "\(mode)")
      #expect(P.pageScroll(to: .open(mode), fromCard: false) == .revealHeading, "\(mode)")
    }
    for fromCard in [true, false] {
      #expect(P.pageScroll(to: .closed, fromCard: fromCard) == .revealSection)
    }
  }

  @Test("#5508: the Cohere limit is its own line on every choose branch, never on Remove, Meetings or a set language")
  func listTopCoverage() {
    let sentence = "Cohere supports 14 languages. Others may be transcribed incorrectly."
    #expect(P.listTop(facts(), mode: .choose).coverage == sentence)
    // A pending or failed download changes the subtitle, never the coverage line.
    let loading = P.listTop(
      facts([.parakeet: .ready, .whisper: .downloading(percent: 3)], held: .whisper), mode: .choose)
    #expect(loading.coverage == sentence && loading.subtitle != "All models run on your Mac.")
    let failed = P.listTop(
      facts([.parakeet: .ready, .cohereSmall: .failed(.couldNotLoad, saved: nil)], last: .cohereSmall),
      mode: .choose)
    #expect(failed.coverage == sentence)
    #expect(P.listTop(facts(selected: .whisper, [:]), mode: .choose).coverage == sentence)
    #expect(P.listTop(facts(), mode: .remove).coverage == nil)
    #expect(P.listTop(facts(language: "de", languageName: "German"), mode: .choose).coverage == nil)
    #expect(P.listTop(meeting(.whisper, [:]), mode: .choose).coverage == nil)
  }
}
