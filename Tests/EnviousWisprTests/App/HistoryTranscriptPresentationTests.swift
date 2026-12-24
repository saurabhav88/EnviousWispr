import AppKit
import CoreTransferable
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import Foundation
import SwiftUI
import Testing
import UniformTypeIdentifiers

@testable import EnviousWisprAppKit
@testable import EnviousWisprStorage

/// #3147 PR3 lane B: what an imported transcript's card, full view and dock say and hand over.
/// What fails when these fail is a card that hides a status the old row showed, a promise that a
/// missing file plays (or a claim that a file was verified), a Share or Save that delivers text
/// for a row that changed or was deleted, or time buttons that keep driving a stopped player.
@MainActor
@Suite("History transcript card and full view (#3147 PR3)", .tags(.productOutcome))
struct HistoryTranscriptPresentationTests {
  typealias P = HistoryTranscriptPresentation

  private static func turn(_ id: String, _ speaker: String, _ range: Range<Int>, startMs: Int?)
    -> Turn
  {
    Turn(
      id: id, speakerId: speaker, startMs: startMs, endMs: nil, originalTextRange: range,
      processedText: nil, wasPolished: true)
  }

  // MARK: - Card inventory

  @Test("the card footer keeps every status the legacy row showed, in the Dictations footer order")
  func chipInventory() {
    let row = Transcript(
      text: "hello there", polishedText: "Hello there.", backendType: .parakeet,
      llmModel: "gpt-x", isRecovered: true, inputDeviceWasRemoved: true,
      importedFileName: "call.m4a", speakerNames: ["s2": "Zach", "s1": "Ariana"])
    #expect(
      P.chips(for: row) == [
        .recovered, .interrupted, .backend(ASRBackendType.parakeet.displayName),
        .polish(model: "gpt-x"), .speakers("2 speakers"),
      ])
    // #4611: one voice reads "1 speaker", as the page's facts line does.
    let single = Transcript(text: "x", importedFileName: "a.wav", speakerAnalysis: .single)
    #expect(P.chips(for: single).contains(.speakers("1 speaker")))
    // No polish, no speakers, no flags: only the engine. The file name is the card's title, so
    // the footer never repeats it (#4611).
    let plain = Transcript(text: "x", backendType: .whisper, importedFileName: "a.wav")
    #expect(P.chips(for: plain) == [.backend(ASRBackendType.whisper.displayName)])
    // A recorded model without polished text is not polish provenance.
    let unpolished = Transcript(text: "x", llmModel: "gpt-x", importedFileName: "a.wav")
    #expect(P.chips(for: unpolished).contains(.polish(model: "gpt-x")) == false)
  }

  @Test("a transcript's card, its catalog summary and its page say the same number of speakers")
  func speakerCountAgrees() {
    let names = ["s1": "Ariana", "s2": "Zach"]
    let cases: [(TranscriptSpeakerAnalysis?, [String: String]?, Int?)] = [
      (nil, nil, nil), (.unanalyzed, nil, nil), (.failed(.timedOut), nil, nil),
      (.single, nil, 1), (.labeled(count: 0), nil, nil), (.labeled(count: 3), nil, 3),
      // An older import with names but no usable analysis counts its names.
      (nil, names, 2), (.failed(.timedOut), names, 2), (.labeled(count: 0), names, 2),
      // The analysis wins over the names.
      (.single, names, 1), (.labeled(count: 3), names, 3),
    ]
    for (analysis, speakerNames, expected) in cases {
      let row = Transcript(
        text: "x", importedFileName: "a.wav", speakerAnalysis: analysis,
        speakerNames: speakerNames)
      #expect(P.speakerNumber(analysis, names: speakerNames?.count) == expected)
      // The card drawn from the catalog reads only the stored analysis.
      let stored = P.catalogSpeakerAnalysis(row)
      #expect(
        P.speakerCount(stored, names: nil)
          == P.speakerCount(analysis, names: speakerNames?.count))
    }
  }

  @Test("the card's title is the file name and its footer length is the source duration")
  func titleAndLength() {
    let row = Transcript(text: "x", duration: 724, importedFileName: "talk.mp4")
    #expect(P.title(for: row) == "talk.mp4")
    #expect(P.footerClock(seconds: row.duration) == "12:04")
    #expect(P.footerClock(seconds: 0) == nil)
  }

  // MARK: - Original file copy

  @Test("each source state maps to one honest line; only a missing original offers Locate")
  func sourceLines() throws {
    let url = URL(fileURLWithPath: "/tmp/a.m4a")
    let resolved = ResolvedImportedSource(
      rowID: UUID(), reference: ImportedSourceReference(bookmark: nil, fingerprint: "v1:1:1:aa"),
      url: url, identity: ImportedSourceIdentity(byteCount: 1, durationMs: 1, digest: "aa"))
    #expect(P.sourceLine(state: nil, playable: false) == .checking)
    #expect(P.sourceLine(state: .available(resolved), playable: true) == .plays)
    #expect(P.sourceLine(state: .available(resolved), playable: false) == .unavailable(.cannotPlay))
    #expect(P.sourceLine(state: .missing, playable: false) == .unavailable(.missing))
    #expect(P.sourceLine(state: .changed, playable: false) == .unavailable(.changed))
    #expect(P.sourceLine(state: .unreadable, playable: false) == .unavailable(.unreadable))
    #expect(P.sourceLine(state: .unverifiable(url), playable: false) == .unavailable(.unproven))
    #expect(P.sourceLine(state: .unverifiable(url), playable: true) == .plays)
    #expect(
      P.sourceLine(state: .unsupportedIdentity, playable: false) == .unavailable(.unsupported))
    #expect(P.sourceLine(state: .removed, playable: false) == .removed)

    #expect(P.offersLocate(.plays) == false)
    #expect(P.offersLocate(.checking) == false)
    #expect(P.offersLocate(.removed) == false)
    #expect(P.offersLocate(.unavailable(.missing)))
  }

  @Test("no line claims a moved file or a verified one")
  func noUnprovenClaims() {
    let reasons: [P.UnavailableReason] = [
      .missing, .changed, .unreadable, .unproven, .unsupported, .cannotPlay,
    ]
    let lines =
      reasons.map(P.unavailableLine)
      + [ImportedRelocationOutcome.linked, .wrongFile, .stale, .removed].compactMap(
        P.relocationLine)
    for line in lines {
      let lower = line.lowercased()
      #expect(lower.contains("moved") == false, "\(line)")
      #expect(lower.contains("verif") == false, "\(line)")
      #expect(lower.contains("renamed") == false, "\(line)")
    }
    #expect(P.unavailableLine(.missing).contains("unavailable"))
  }

  @Test("Locate original asks first only for a row with no stored identity")
  func locateConfirmation() {
    let legacy = Transcript(text: "x", importedFileName: "a.wav")
    let known = Transcript(text: "x", importedFileName: "a.wav", sourceFingerprint: "v1:1:1:aa")
    #expect(P.locateNeedsConfirmation(legacy))
    #expect(P.locateNeedsConfirmation(known) == false)
    #expect(P.relocationLine(.confirmationRequired) == nil, "the confirmation is asked instead")
  }

  // MARK: - Header and fallback

  @Test("the header names the model and AI Polished only from real polish provenance")
  func provenance() {
    let polished = Transcript(text: "a", polishedText: "A.", llmModel: "m", importedFileName: "f")
    #expect(P.provenance(for: polished).polishModel == "m")
    #expect(P.provenance(for: polished).aiPolished)
    let processed = Transcript(text: "a", llmModel: "m", importedFileName: "f", processedText: "A")
    #expect(P.provenance(for: processed).polishModel == nil)
    #expect(P.provenance(for: processed).aiPolished == false)
  }

  @Test("#5407 the header and the card read a clean model name, and an Ollama name exactly")
  func modelNames() {
    for (provider, id, name) in [
      ("openAI", "gpt-6-luna", "GPT-6 Luna"), ("s1Mini", "s1-mini", "S1-mini"),
      ("egOne", "eg-1", "EG-1"), ("ollama", "gemini-3-flash", "gemini-3-flash"),
    ] {
      let row = Transcript(
        text: "a", polishedText: "A.", llmProvider: provider, llmModel: id, importedFileName: "f")
      #expect(P.provenance(for: row).polishModel == name)
      #expect(P.chips(for: row).contains(.polish(model: name)))
    }
  }

  @Test("nil and empty turns have nothing turn-shaped to render")
  func plainFallback() {
    let raw = Transcript(text: "raw words", importedFileName: "f")
    #expect(P.hasRenderableTurns(raw) == false)
    let empty = Transcript(text: "raw", importedFileName: "f", turns: [])
    #expect(P.hasRenderableTurns(empty) == false)
    let turned = Transcript(
      text: "hi", importedFileName: "f", turns: [Self.turn("t1", "s1", 0..<2, startMs: 0)])
    #expect(P.hasRenderableTurns(turned))
  }

  @Test("rename and diff state is keyed by the row and its import attempt")
  func documentKey() {
    let id = UUID()
    let first = Transcript(id: id, text: "a", importedFileName: "f", importAttemptID: UUID())
    let replaced = first.withImportAttempt(UUID())
    #expect(P.DocumentKey(first) != P.DocumentKey(replaced))
    #expect(
      P.DocumentKey(first) == P.DocumentKey(first.withSource(bookmark: Data(), fingerprint: nil)))
  }

  // MARK: - Dock

  @Test("back and forward 15 seconds stay inside the recording")
  func skips() {
    #expect(P.skip(from: 10_000, by: -P.skipMs, durationMs: 60_000) == 0)
    #expect(P.skip(from: 20_000, by: -P.skipMs, durationMs: 60_000) == 5_000)
    #expect(P.skip(from: 50_000, by: P.skipMs, durationMs: 60_000) == 60_000)
    #expect(P.skip(from: 0, by: P.skipMs, durationMs: 60_000) == 15_000)
  }

  @Test("the speed menu shows the shared five speeds, and the main button follows the player")
  func dockLabels() {
    #expect(MeetingPlaybackController.playbackRates.map(P.rateLabel).count == 5)
    #expect(P.rateLabel(1).hasPrefix("1") && P.rateLabel(1).hasSuffix("×"))
    #expect(P.rateLabel(1.25).contains("25"))
    #expect(P.playAction(for: .playing) == .pause)
    #expect(P.playAction(for: .finished) == .replay)
    #expect(P.playAction(for: .paused) == .play)
    #expect(P.playAction(for: .idle) == .play)
  }

  @Test(
    "a video that stands still shows what a press on it does, a running one shows only its picture",
    arguments: [
      (MeetingPlaybackController.State.idle, "play.fill"), (.paused, "play.fill"),
      (.finished, "arrow.counterclockwise"), (.starting, nil), (.playing, nil), (.unavailable, nil),
    ] as [(MeetingPlaybackController.State, String?)])
  func stillPicture(state: MeetingPlaybackController.State, symbol: String?) {
    #expect(P.stillPictureSymbol(for: state) == symbol)
  }

  @Test("a new player replaces a stopped one or another file's, and keeps a working one")
  func playerReplacement() {
    let a = ResolvedImportedSource(
      rowID: UUID(), reference: ImportedSourceReference(bookmark: nil, fingerprint: nil),
      url: URL(fileURLWithPath: "/tmp/a.m4a"),
      identity: ImportedSourceIdentity(byteCount: 1, durationMs: 1, digest: "a"))
    let b = ResolvedImportedSource(
      rowID: a.rowID, reference: a.reference, url: URL(fileURLWithPath: "/tmp/b.m4a"),
      identity: ImportedSourceIdentity(byteCount: 2, durationMs: 2, digest: "b"))
    let player = MeetingPlaybackController(
      media: .transcript(Tone()), durationMs: 1_000,
      output: MeetingPlaybackControllerTests.FakeOutput())
    #expect(P.needsNewPlayer(current: nil, currentSource: nil, resolved: a))
    #expect(P.needsNewPlayer(current: player, currentSource: a, resolved: a) == false)
    #expect(P.needsNewPlayer(current: player, currentSource: a, resolved: b))
    player.stopForDeletion()
    #expect(P.needsNewPlayer(current: player, currentSource: a, resolved: a))
  }

  @Test("#4808: the same original found at a new place keeps the player's place and play state")
  func movedOriginalKeepsPlace() {
    let rowID = UUID()
    let identity = ImportedSourceIdentity(byteCount: 1, durationMs: 60_000, digest: "a")
    let reference = ImportedSourceReference(bookmark: nil, fingerprint: nil)
    let before = ResolvedImportedSource(
      rowID: rowID, reference: reference, url: URL(fileURLWithPath: "/tmp/Desktop/a.m4a"),
      identity: identity)
    let moved = ResolvedImportedSource(
      rowID: rowID, reference: reference, url: URL(fileURLWithPath: "/tmp/Study/a.m4a"),
      identity: identity)
    func player() -> (MeetingPlaybackController, MeetingPlaybackControllerTests.FakeOutput) {
      let output = MeetingPlaybackControllerTests.FakeOutput()
      return (
        MeetingPlaybackController(media: .transcript(Tone()), durationMs: 60_000, output: output),
        output
      )
    }

    // Paused part-way: the new player is at the same place and does not play.
    let (paused, _) = player()
    paused.seek(toMs: 11_500)
    let pausedCarry = P.carryOver(
      live: P.place(of: paused, source: before), retained: nil, to: moved)
    #expect(pausedCarry == P.PlaybackCarryOver(positionMs: 11_500, resume: false))
    let (next, nextOutput) = player()
    P.apply(pausedCarry, to: next)
    #expect(next.positionMs == 11_500)
    #expect(next.hasPosition)
    #expect(next.state == .idle)
    #expect(nextOutput.starts == 0, "a paused place never starts the output")

    // Playing: the new player plays on from the same place.
    let (playing, _) = player()
    playing.seek(toMs: 3_000)
    playing.play()
    #expect(playing.state == .playing)
    let playingCarry = P.carryOver(
      live: P.place(of: playing, source: before), retained: nil, to: moved)
    #expect(playingCarry == P.PlaybackCarryOver(positionMs: 3_000, resume: true))
    let (resumed, resumedOutput) = player()
    P.apply(playingCarry, to: resumed)
    #expect(resumed.state == .playing)
    #expect(resumed.positionMs == 3_000)
    #expect(resumedOutput.starts == 1)

    // A gap with no player (the original read missing, then came back): the retained place is
    // used, and never resumes, even when it says playing. A live place wins over a retained one.
    let retained = P.PlaybackPlace(rowID: rowID, identity: identity, positionMs: 8_000, playing: true)
    #expect(
      P.carryOver(live: nil, retained: retained, to: moved)
        == P.PlaybackCarryOver(positionMs: 8_000, resume: false))
    #expect(
      P.carryOver(live: P.place(of: paused, source: before), retained: retained, to: moved)?
        .positionMs == 11_500)

    // A player never played or moved has no place, so the new one starts at 0.
    let (untouched, _) = player()
    #expect(P.place(of: untouched, source: before) == nil)
    #expect(P.carryOver(live: nil, retained: nil, to: moved) == nil)
    let (fresh, _) = player()
    P.apply(nil, to: fresh)
    #expect(fresh.positionMs == 0)
    #expect(fresh.state == .idle)

    // Another file (fingerprint differs) or another row never inherits the place.
    let otherFile = ResolvedImportedSource(
      rowID: rowID, reference: reference, url: moved.url,
      identity: ImportedSourceIdentity(byteCount: 2, durationMs: 60_000, digest: "b"))
    let otherRow = ResolvedImportedSource(
      rowID: UUID(), reference: reference, url: moved.url, identity: identity)
    #expect(P.carryOver(live: P.place(of: paused, source: before), retained: nil, to: otherFile) == nil)
    #expect(P.carryOver(live: P.place(of: paused, source: before), retained: nil, to: otherRow) == nil)

    // A player that stopped for good (read failure) keeps its place but does not resume.
    let (failed, _) = player()
    failed.seek(toMs: 4_000)
    failed.stopForDeletion()
    #expect(failed.state == .unavailable)
    #expect(
      P.carryOver(live: P.place(of: failed, source: before), retained: nil, to: moved)
        == P.PlaybackCarryOver(positionMs: 4_000, resume: false))
  }

  // MARK: - Turn time buttons

  @Test("an original that becomes playable, or a new player, redraws the turn document")
  func playerIdentityInInputs() {
    let turns = [Self.turn("t1", "s1", 0..<2, startMs: 1_000)]
    func inputs(_ identity: ObjectIdentifier?) -> TranscriptTurnsDocument.Inputs {
      TranscriptTurnsDocument.Inputs(
        rowID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, text: "hi",
        turns: turns, speakerNames: [:], language: nil, isMeeting: false, mode: .cleaned,
        timesOn: true, documentFinished: true, playerIdentity: identity)
    }
    let first = MeetingPlaybackController(
      media: .transcript(Tone()), durationMs: 1_000,
      output: MeetingPlaybackControllerTests.FakeOutput())
    let second = MeetingPlaybackController(
      media: .transcript(Tone()), durationMs: 1_000,
      output: MeetingPlaybackControllerTests.FakeOutput())
    #expect(inputs(nil) == inputs(nil))
    #expect(inputs(nil) != inputs(ObjectIdentifier(first)))
    #expect(inputs(ObjectIdentifier(first)) == inputs(ObjectIdentifier(first)))
    #expect(inputs(ObjectIdentifier(first)) != inputs(ObjectIdentifier(second)))
    // The wizard and the legacy detail never set a player: no play control by default.
    let legacy = TranscriptTurnsDocument.Inputs(
      rowID: UUID(), text: "hi", turns: turns, speakerNames: [:], language: nil, isMeeting: false,
      mode: .cleaned, timesOn: true, documentFinished: true)
    #expect(legacy.playerIdentity == nil)
  }

  // MARK: - Transcribe again with

  private static func running(
    _ model: SpeechModelID, title: String, fraction: Double?, startedAt: Double = 100
  ) -> ImportedRetranscriptionProgress {
    .init(
      model: model, modelTitle: title, startedAt: Date(timeIntervalSince1970: startedAt),
      fraction: fraction)
  }

  @Test("Transcribe again with progress and every outcome have their own line")
  func retranscriptionLines() {
    #expect(P.retranscriptionLine(.idle) == nil)
    func running(_ fraction: Double?) -> ImportedRetranscriptionState {
      .running(
        .init(model: .whisper, modelTitle: "Whisper", startedAt: Date(), fraction: fraction))
    }
    #expect(P.retranscriptionLine(running(nil)) != nil)
    #expect(P.retranscriptionLine(running(0.42))?.contains("42") == true)
    #expect(P.retranscriptionLine(.cancelling) != nil)
    let outcomes: [ImportedRetranscriptionOutcome] = [
      .replaced, .busy, .sourceUnavailable, .stale, .cancelled, .failed,
    ]
    #expect(Set(outcomes.map(P.outcomeLine)).count == outcomes.count)
    #expect(P.isBusy(running(nil)) && P.isBusy(.cancelling))
    #expect(P.isBusy(.finished(.failed)) == false)
    #expect(P.isFailure(.finished(.failed)) && P.isFailure(.finished(.stale)))
    #expect(P.isFailure(.finished(.replaced)) == false)
    #expect(P.isFailure(.finished(.cancelled)) == false)
  }

  @Test("a model that reports progress shows a percentage, 0% before its first report")
  func percentageForm() {
    let now = Date(timeIntervalSince1970: 500)
    #expect(
      P.runningLine(Self.running(.whisper, title: "Whisper", fraction: nil), now: now)
        == "Transcribing again with Whisper… 0%")
    #expect(
      P.runningLine(Self.running(.parakeet, title: "Parakeet", fraction: 0.426), now: now)
        == "Transcribing again with Parakeet… 42%")
    #expect(
      P.runningLine(Self.running(.whisper, title: "Whisper", fraction: 7), now: now)
        == "Transcribing again with Whisper… 100%")
  }

  @Test("a model that reports none shows the time so far, never a percentage")
  func timeForm() {
    let small = Self.running(.cohereSmall, title: "Cohere Small", fraction: nil)
    let at44 = P.runningLine(small, now: Date(timeIntervalSince1970: 144))
    #expect(at44.hasPrefix("Transcribing again with Cohere Small… ") && at44.contains("44"))
    #expect(at44.contains("%") == false)
    let at63 = P.runningLine(small, now: Date(timeIntervalSince1970: 163))
    #expect(at63 != at44 && at63.contains("1") && at63.contains("3"))
    // A fraction a Cohere run somehow carries is never shown.
    let odd = Self.running(.cohereLarge, title: "Cohere Large", fraction: 0.5)
    #expect(P.runningLine(odd, now: Date(timeIntervalSince1970: 105)).contains("50") == false)
    // A clock that went backwards reads zero, not a negative time.
    #expect(
      P.runningLine(small, now: Date(timeIntervalSince1970: 50))
        == P.runningLine(small, now: Date(timeIntervalSince1970: 100)))
  }

  @Test("the text below is still from the stored model, else from the engine's family")
  func stillFrom() {
    let stored = Transcript(
      text: "x", backendType: .cohere, importedFileName: "a.m4a",
      speechModelRaw: SpeechModelID.cohereLarge.rawValue)
    #expect(P.stillFromLine(stored) == "The text below is still from Cohere Large.")
    let older = Transcript(text: "x", backendType: .whisper, importedFileName: "a.m4a")
    #expect(
      P.stillFromLine(older)
        == "The text below is still from \(ASRBackendType.whisper.displayName).")
  }

  @Test("the mismatch box names the model and language; Use appears only when a model is ready")
  func mismatchBoxTexts() {
    let ask = SpeechLanguageQuestion(model: .parakeet, languageCode: "ja", other: .whisper)
    let with = P.mismatchBox(
      ask, modelTitle: "Parakeet Ultra", otherTitle: "Whisper Large v3 Turbo")
    #expect(with.title == "Parakeet Ultra does not know Japanese")
    #expect(
      with.message
        == "This file is in Japanese. The new text would be wrong, so nothing was changed.")
    #expect(with.useOtherTitle == "Use Whisper Large v3 Turbo" && with.other == .whisper)
    let without = P.mismatchBox(
      SpeechLanguageQuestion(model: .parakeet, languageCode: "ja", other: nil),
      modelTitle: "Parakeet Ultra", otherTitle: nil)
    #expect(without.title == with.title && without.message == with.message)
    #expect(without.useOtherTitle == nil && without.other == nil, "no use-anyway either")
    #expect(P.notDownloadedTitle("Cohere Large") == "Cohere Large (not downloaded)")
  }

  // MARK: - Delivery

  @available(macOS 15.2, *)
  @Test(
    "Share reads the export when the receiver asks: a later edit is delivered, a deletion refused")
  func deferredShare() async throws {
    try await withCoordinator { coordinator in
      let attempt = UUID()
      let row = Transcript(
        text: "hello world", importedFileName: "call.m4a", speakerAnalysis: .labeled(count: 1),
        speakerNames: ["s1": "Ariana"],
        turns: [Self.turn("t1", "s1", 0..<11, startMs: 0)], importAttemptID: attempt)
      try await coordinator.saveAndShow(row)
      let item = DeliverableText {
        HistoryTranscriptExport.text(
          rowID: row.id, coordinator: coordinator, mode: .cleaned, timesOn: false)
      }
      // A rename lands after the Share item exists (rename is the shared command).
      let failure = await coordinator.renameSpeaker(
        id: row.id, speakerId: "s1", name: "Zach", isMeeting: false)
      #expect(failure == nil)
      let shared = String(decoding: try await Self.exportInBackground(item), as: UTF8.self)
      #expect(shared.contains("Zach"))
      #expect(shared.contains("Ariana") == false)

      _ = await coordinator.deleteHistoryItem(id: .transcript(row.id), kind: .textAndRecordings)
      await #expect(throws: (any Error).self) { try await Self.exportInBackground(item) }
    }
  }

  @Test(
    "Save's text, read after the panel, is nil once the row is gone; Paste never takes the view mode"
  )
  func saveAndPasteReads() async throws {
    try await withCoordinator { coordinator in
      let row = Transcript(
        text: "hello world", importedFileName: "call.m4a", speakerNames: ["s1": "Ariana"],
        turns: [Self.turn("t1", "s1", 0..<11, startMs: 0)])
      try await coordinator.saveAndShow(row)
      let original = HistoryTranscriptExport.text(
        rowID: row.id, coordinator: coordinator, mode: .original, timesOn: true)
      #expect(original?.contains("Ariana") == true, "the export keeps turn labels")
      let paste = HistoryTranscriptExport.pasteText(rowID: row.id, coordinator: coordinator)
      #expect(paste == "hello world", "Paste is the plain delivery text, not the labelled export")
      _ = await coordinator.deleteHistoryItem(id: .transcript(row.id), kind: .textAndRecordings)
      #expect(
        HistoryTranscriptExport.text(
          rowID: row.id, coordinator: coordinator, mode: .cleaned, timesOn: true) == nil)
      #expect(HistoryTranscriptExport.pasteText(rowID: row.id, coordinator: coordinator) == nil)
    }
  }

  // MARK: - Card lookup

  @Test("a transcript without saved turns exports its selected version")
  func flatVersionExport() async throws {
    try await withCoordinator { coordinator in
      let row = Transcript(
        text: "raw words", polishedText: "Polished words.", importedFileName: "file.m4a")
      try await coordinator.saveAndShow(row)
      #expect(
        HistoryTranscriptExport.text(
          rowID: row.id, coordinator: coordinator, mode: .original, timesOn: true) == row.text)
      #expect(
        HistoryTranscriptExport.text(
          rowID: row.id, coordinator: coordinator, mode: .markedUp, timesOn: true)
          == row.displayText)
    }
  }

  @Test("Show in Finder is offered only while the original plays, on card, page and window (#4799)")
  func showInFinderOffering() throws {
    let sources = FakeSources()
    let id = UUID()
    // The card's line is verified availability; the page's needs an opened player. Both reach
    // this rule through `sourceLine(state:playable:)`.
    let file = URL(filePath: "/tmp/call.m4a")
    let available = ImportedSourceState.available(
      ResolvedImportedSource(
        rowID: id, reference: ImportedSourceReference(bookmark: Data(), fingerprint: nil),
        url: file, identity: ImportedSourceIdentity(byteCount: 1, durationMs: 1, digest: "a")))
    let plays = P.sourceLine(state: available, playable: true)
    let item = try #require(P.showInFinderItem(rowID: id, line: plays, sources: sources))
    #expect(item.id == "show-in-finder")
    #expect(item.systemImage == "folder")
    #expect(item.title == P.showInFinderLabel)
    // A page whose player did not open does not offer it.
    #expect(
      P.showInFinderItem(
        rowID: id, line: P.sourceLine(state: available, playable: false), sources: sources)
        == nil)
    for state: ImportedSourceState in [
      .missing, .changed, .unreadable, .unverifiable(file), .unsupportedIdentity, .removed,
    ] {
      #expect(
        P.showInFinderItem(
          rowID: id, line: P.sourceLine(state: state, playable: false), sources: sources)
          == nil)
    }
    #expect(P.showInFinderItem(rowID: id, line: .checking, sources: sources) == nil)
  }

  @Test("Show in Finder reveals nothing and says nothing when the fresh look finds no original (#4799)")
  func showInFinderMissing() async {
    let sources = FakeSources()
    sources.answer = .missing
    var revealed: [URL] = []
    let shown = await P.showOriginalInFinder(
      rowID: UUID(), sources: sources, reveal: { revealed.append($0) })
    #expect(shown == false)
    #expect(revealed.isEmpty)
    #expect(sources.freshLookups == 1)
    #expect(sources.lookups == 0, "never the cached answer")
  }

  @Test("the card looks up the original when it appears and again when the owner bumps the row")
  func cardLookup() async throws {
    try await withCoordinator { coordinator in
      let row = Transcript(text: "hello", importedFileName: "call.m4a")
      try await coordinator.saveAndShow(row)
      let sources = FakeSources()
      sources.answer = .missing
      let panels = RecordingDesktopPresentationEffects()
      let host = NSHostingView(
        rootView: HistoryTranscriptCard(
          rowID: row.id, sources: sources, onOpen: {}, onLocate: {}
        )
        .environment(coordinator)
        // The card's "···" menu reads the shared presenter, as in the app (AppHomesEnvironment).
        .environment(HistoryMenuPresenter(panels: panels))
        .frame(width: 600))
      host.frame = CGRect(x: 0, y: 0, width: 600, height: 300)
      let window = NSWindow(
        contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
      window.contentView = host
      defer { window.contentView = nil }
      host.layoutSubtreeIfNeeded()
      await MeetingCoordinatorTests.eventually("first lookup") { sources.lookups >= 1 }
      let before = sources.lookups
      sources.bump(row.id)
      host.layoutSubtreeIfNeeded()
      await MeetingCoordinatorTests.eventually("lookup after the revision bump") {
        sources.lookups > before
      }
      #expect(sources.playbackRequests == 0, "the card never opens a player")
    }
  }

  // MARK: - Fixtures

  final class Tone: PlaybackWindowAudio, @unchecked Sendable {
    func window(startMs: Int, count: Int) throws -> [Float] {
      [Float](repeating: 0, count: count * 16)
    }
  }

  /// The source owner as the card and view consume it; never a production implementation.
  @MainActor @Observable
  final class FakeSources: ImportedSourceAccessing {
    var answer: ImportedSourceState = .missing
    private(set) var lookups = 0
    private(set) var playbackRequests = 0
    private var revisions: [UUID: Int] = [:]

    func bump(_ rowID: UUID) { revisions[rowID, default: 0] += 1 }
    func revision(for rowID: UUID) -> Int { revisions[rowID, default: 0] }
    func state(for rowID: UUID) async -> ImportedSourceState {
      lookups += 1
      return answer
    }
    private(set) var freshLookups = 0
    func freshState(for rowID: UUID) async -> ImportedSourceState {
      freshLookups += 1
      return answer
    }
    func playbackSource(for rowID: UUID) async throws -> ImportedPlaybackSource? {
      playbackRequests += 1
      return nil
    }
    func relocate(rowID: UUID, to url: URL, userConfirmed: Bool) async throws
      -> ImportedRelocationOutcome
    { .stale }
  }

  @available(macOS 15.2, *)
  @concurrent
  private static func exportInBackground(_ item: DeliverableText) async throws -> Data {
    try await item.exported(as: .plainText)
  }

  private func withCoordinator(
    _ operation: @MainActor (TranscriptCoordinator) async throws -> Void
  ) async throws {
    let directory = TestTemporaryDirectory.url
      .appendingPathComponent("ew-3147-lane-b-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let coordinator = TranscriptCoordinator(store: TranscriptStore(directory: directory))
    try await operation(coordinator)
  }
}
