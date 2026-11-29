import Foundation
import Testing

@testable import EnviousWisprCore
@testable import EnviousWisprPostProcessing

/// Verifies subtitle timing sidecar validation, EnviousMeet composition timing spans, CJK/width
/// wrapping, same-track Parakeet pause clamping, Whisper sub-segment spacing, simultaneous
/// speaker overlap pagination, cleaned-mode WordDiff projection, and SRT/WebVTT serialization
/// invariants (#5044).
@Suite("SubtitleExporter", .tags(.productOutcome, .localParallel))
struct SubtitleExporterTests {

  private func span(
    _ range: Range<Int>, _ startMs: Int, _ endMs: Int,
    provenance: TranscriptTimingSidecar.Provenance = .word, trackID: UInt8? = 0,
    endEstimatedFromNextOnset: Bool? = nil
  ) -> TranscriptTimingSidecar.Span {
    TranscriptTimingSidecar.Span(
      utf16Start: range.lowerBound, utf16End: range.upperBound,
      startMs: startMs, endMs: endMs, provenance: provenance, trackID: trackID,
      endEstimatedFromNextOnset: endEstimatedFromNextOnset)
  }

  private func makeSidecar(
    _ text: String, attemptID: UUID? = nil, endMs: Int?,
    _ spans: [TranscriptTimingSidecar.Span]
  ) -> TranscriptTimingSidecar {
    TranscriptTimingSidecar(
      attemptID: attemptID, textSHA256: MeetingDocumentHash.sha256(text),
      mediaEndMs: endMs, spans: spans)
  }

  private func assertHardInvariants(
    _ result: SubtitleExportResult,
    maxEndMs: Int? = nil,
    requireVTT: Bool = false
  ) {
    #expect(!result.cues.isEmpty)
    #expect(result.data.prefix(3) != Data([0xEF, 0xBB, 0xBF]))
    #expect(!result.text.contains("\r"))
    if requireVTT {
      #expect(result.text.hasPrefix("WEBVTT\n\n"))
    }
    var previousEnd = 0
    for cue in result.cues {
      #expect(cue.startMs >= 0)
      #expect(cue.startMs < cue.endMs)
      #expect(cue.startMs >= previousEnd)
      if let maxEndMs { #expect(cue.endMs <= maxEndMs) }
      previousEnd = cue.endMs
      #expect(!cue.lines.isEmpty)
      #expect(cue.lines.count <= SubtitleExporter.maxLinesPerCue)
      for line in cue.lines {
        #expect(!line.isEmpty)
      }
    }
    for line in result.text.split(separator: "\n", omittingEmptySubsequences: false)
    where !line.contains(" --> ") {
      #expect(!line.contains("-->"))
    }
  }

  private func wordOccurrences(_ word: String, in result: SubtitleExportResult) -> [SubtitleCue] {
    result.cues.filter { cue in
      cue.lines.joined(separator: " ").split(whereSeparator: { !$0.isLetter }).map(String.init)
        .contains(word)
    }
  }

  private func makeMixedTimingGapFixture() throws -> (
    composed: MeetingComposition, attemptID: UUID,
    sidecar: TranscriptTimingSidecar
  ) {
    let timedPiece = MeetingTrackPiece(
      text: "First timed phrase.", startMs: 0, endMs: 2_000, words: [],
      segments: [
        ASRSegmentTiming(range: 0..<"First timed phrase.".utf16.count, startMs: 100, endMs: 1_800)
      ],
      isSegmentLevel: true)
    let gapPiece = MeetingTrackPiece(
      text: "[Could not transcribe 0:02 to 0:08]", startMs: 2_000, endMs: 8_900, words: [],
      isSegmentLevel: true, isSpeech: false)
    let untimedPiece = MeetingTrackPiece(
      text: "Trailing untimed phrase.", startMs: 8_900, endMs: 10_000, words: [],
      segments: [
        ASRSegmentTiming(
          range: 0..<"Trailing untimed phrase.".utf16.count, startMs: nil, endMs: nil)
      ],
      isSegmentLevel: true)
    let tailTimedPiece = MeetingTrackPiece(
      text: "Final timed word.", startMs: 10_500, endMs: 12_000, words: [],
      segments: [
        ASRSegmentTiming(range: 0..<"Final timed word.".utf16.count, startMs: 10_500, endMs: 11_800)
      ],
      isSegmentLevel: true)
    let composed = MeetingTranscriptComposer.compose(
      tracks: [
        MeetingTrackInput(
          kind: .callSound, pieces: [timedPiece, gapPiece, untimedPiece, tailTimedPiece],
          speakerSegments: [])
      ],
      hidesEcho: false)
    let sidecar = try #require(composed.timingSidecar)
    let attemptID = UUID()
    return (composed, attemptID, sidecar.withAttemptID(attemptID))
  }

  @Test("defaultFileStem strips known media and transcript extensions")
  func defaultFileStemStripping() {
    #expect(
      SubtitleExporter.defaultFileStem(for: "normal-speech.wav", fallback: "T") == "normal-speech")
    #expect(
      SubtitleExporter.defaultFileStem(for: "Podcast_Ep14.mp4.txt", fallback: "T")
        == "Podcast_Ep14")
    #expect(
      SubtitleExporter.defaultFileStem(for: "Q3.2026 Review", fallback: "T") == "Q3.2026 Review")
    #expect(SubtitleExporter.defaultFileStem(for: "   ", fallback: "Fallback") == "Fallback")
  }

  @Test("sidecar rejects wrong version, attempt mismatch, SHA mismatch, and out-of-media spans")
  func sidecarValidationGates() {
    let raw = "Hello world."
    let attemptA = UUID()
    let attemptB = UUID()
    let transcript = Transcript(
      text: raw, importedFileName: "clip.wav", processedText: raw, importAttemptID: attemptA)
    let validSpan = span(0..<5, 100, 500)
    let sha = MeetingDocumentHash.sha256(raw)

    let good = TranscriptTimingSidecar(
      attemptID: attemptA, textSHA256: sha, mediaEndMs: 1000, spans: [validSpan])
    #expect(good.validated(for: transcript) == good)

    let wrongVersion = TranscriptTimingSidecar(
      version: 2, attemptID: attemptA, textSHA256: sha, mediaEndMs: 1000, spans: [validSpan])
    #expect(wrongVersion.validated(for: transcript) == nil)

    let wrongAttempt = TranscriptTimingSidecar(
      attemptID: attemptB, textSHA256: sha, mediaEndMs: 1000, spans: [validSpan])
    #expect(wrongAttempt.validated(for: transcript) == nil)

    let untaggedSidecar = TranscriptTimingSidecar(
      attemptID: nil, textSHA256: sha, mediaEndMs: 1000, spans: [validSpan])
    #expect(untaggedSidecar.validated(for: transcript) == nil)

    let wrongSHA = TranscriptTimingSidecar(
      attemptID: attemptA, textSHA256: "deadbeef", mediaEndMs: 1000, spans: [validSpan])
    #expect(wrongSHA.validated(for: transcript) == nil)

    let beyondMedia = TranscriptTimingSidecar(
      attemptID: attemptA, textSHA256: sha, mediaEndMs: 400, spans: [validSpan])
    #expect(beyondMedia.validated(for: transcript) == nil)

    let dictation = Transcript(text: raw)
    #expect(good.validated(for: dictation) == nil)

    let escapePending = Transcript(
      text: raw, escapeRecoveredAt: Date(), importedFileName: "clip.wav", importAttemptID: attemptA)
    #expect(good.validated(for: escapePending) == nil)
  }

  @Test(
    "Parakeet same-track pause clamping shortens stretched trailing words without crossing tracks")
  func parakeetPauseClampingRespectsTrackBoundary() throws {
    let raw = "Hello there."
    let attempt = UUID()
    let words = [
      ASRWordTiming(
        word: "Hello", range: 0..<5, startMs: 1_000, endMs: 4_500, endEstimatedFromNextOnset: true),
      ASRWordTiming(word: "there.", range: 6..<12, startMs: 4_550, endMs: 5_000),
    ]
    let asr = ASRResult(
      text: raw, language: "en", duration: 6.0, processingTime: 0.1, backendType: .parakeet,
      wordTimings: words)
    let sidecar = try #require(
      TranscriptTimingSidecar.build(from: asr, attemptID: attempt, mediaEndMs: 6_000))
    let transcript = Transcript(
      text: raw, language: "en", importedFileName: "clip.wav", processedText: raw,
      importAttemptID: attempt)

    let res = try SubtitleExporter.exportImport(
      transcript, sidecar: sidecar, mode: .original, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(res, maxEndMs: 6_000)
    #expect(res.cues.count == 2)
    #expect(res.cues[0].startMs == 1_000)
    #expect(res.cues[0].endMs == 2_000)
    #expect(res.cues[1].startMs == 4_550)
    #expect(res.cues[1].endMs == 5_550)
  }

  @Test(
    "Parakeet pause clamps against following same-track word even when that turn is hidden as echo (#5044)"
  )
  func parakeetPauseClampsBeforeHiddenEchoTurn() throws {
    let raw = "Okay.\necho words"
    let echoStart = "Okay.\n".utf16.count
    let attempt = UUID()
    let turns = [
      Turn(id: "vis", speakerId: "mic:you", startMs: 1_000, endMs: 6_000, originalTextRange: 0..<5),
      Turn(
        id: "echo", speakerId: "mic:you", startMs: 6_000, endMs: 6_500,
        originalTextRange: echoStart..<raw.utf16.count),
    ]
    let spans = [
      TranscriptTimingSidecar.Span(
        utf16Start: 0, utf16End: 5, startMs: 1_000, endMs: 6_000, provenance: .word, trackID: 0,
        endEstimatedFromNextOnset: true, estimatedEndAnchorStartMs: 1_000),
      span(echoStart..<raw.utf16.count, 6_000, 6_500, trackID: 0),
    ]
    let transcript = Transcript(
      text: raw, speakerNames: ["mic:you": "You"], turns: turns,
      meetingID: UUID(), meetingTranscriptAttemptID: attempt)
    let sidecar = makeSidecar(raw, attemptID: attempt, endMs: 7_000, spans)
    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["vis"]), sidecar: sidecar, format: .srt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(res, maxEndMs: 7_000)
    #expect(res.text.contains("echo") == false)
    try #require(res.cues.count == 1)
    #expect(res.cues[0].startMs == 1_000)
    #expect(res.cues[0].endMs == 2_000)
  }

  @Test("Legacy meeting preserves speech adjacent to clock-rounded gap markers (#5044)")
  func legacyRoundedGapPreservesSpeechWindow() throws {
    let pre = MeetingTrackPiece(
      text: "Quick check.", startMs: 2_100, endMs: 2_750, words: [])
    let gap = MeetingTrackPiece(
      text: "[Could not transcribe 0:02 to 0:04]", startMs: 2_850, endMs: 4_500, words: [],
      isSpeech: false)
    let post = MeetingTrackPiece(
      text: "Back now.", startMs: 4_550, endMs: 5_600, words: [])
    let comp = MeetingTranscriptComposer.compose(
      tracks: [
        MeetingTrackInput(kind: .microphone, pieces: [pre, gap, post], speakerSegments: [])
      ],
      hidesEcho: false)
    let transcript = Transcript(
      text: comp.text, speakerNames: comp.speakerNames, turns: comp.turns,
      meetingID: UUID(), meetingTranscriptAttemptID: UUID())
    let visible = Set(comp.turns.map(\.id))
    let caps = SubtitleExporter.meetingCapabilities(
      transcript, visibleTurnIDs: visible, sidecar: nil)
    #expect(caps.canExport)
    for format in [SubtitleFormat.srt, .vtt] {
      let exported = try SubtitleExporter.exportMeeting(
        transcript, visibleTurnIDs: visible, sidecar: nil, format: format,
        includeSpeakerNames: false, mediaEndMs: 6_000
      ).get()
      assertHardInvariants(exported, maxEndMs: 6_000, requireVTT: format == .vtt)
      try #require(exported.cues.count == 2)
      #expect(exported.cues[0].lines.joined().contains("Quick check."))
      #expect(exported.cues[0].startMs >= 2_100 && exported.cues[0].endMs <= 2_999)
      #expect(exported.cues[1].lines.joined().contains("Back now."))
      #expect(exported.cues[1].startMs >= 4_000)
    }
  }

  @Test("Marker-only gap turn blocks short preceding cue from extending into gap (#5044)")
  func markerOnlyGapTurnStopsShortPrecedingCueExtension() throws {
    let preText = "Yes."
    let gapText = "[Could not transcribe 0:02 to 0:05]"
    let postText = "Back."
    let raw = "\(preText)\n\n\(gapText)\n\n\(postText)"
    let gapLower = "\(preText)\n\n".utf16.count
    let gapUpper = gapLower + gapText.utf16.count
    let postLower = gapUpper + 2
    let turns = [
      Turn(id: "m0", speakerId: "mic:you", startMs: 1_600, endMs: 1_900, originalTextRange: 0..<4),
      Turn(
        id: "m1", speakerId: "mic:you", startMs: 2_000, endMs: 5_000,
        originalTextRange: gapLower..<gapUpper),
      Turn(
        id: "m2", speakerId: "mic:you", startMs: 5_100, endMs: 6_200,
        originalTextRange: postLower..<raw.utf16.count),
    ]
    let attempt = UUID()
    let sidecar = TranscriptTimingSidecar(
      attemptID: attempt, textSHA256: MeetingDocumentHash.sha256(raw), mediaEndMs: 6_500,
      spans: [span(0..<4, 1_600, 1_900), span(postLower..<raw.utf16.count, 5_100, 6_200)],
      gaps: [
        TranscriptTimingSidecar.Gap(
          utf16Start: gapLower, utf16End: gapUpper, startMs: 2_000, endMs: 5_000)
      ])
    let transcript = Transcript(
      text: raw, speakerNames: ["mic:you": "You"], turns: turns,
      meetingID: UUID(), meetingTranscriptAttemptID: attempt)
    let visible = Set(["m0", "m1", "m2"])
    for activeSidecar in [sidecar as TranscriptTimingSidecar?, nil] {
      let exported = try SubtitleExporter.exportMeeting(
        transcript, visibleTurnIDs: visible, sidecar: activeSidecar, format: .srt,
        includeSpeakerNames: false, mediaEndMs: 6_500
      ).get()
      assertHardInvariants(exported, maxEndMs: 6_500)
      try #require(exported.cues.count == 2)
      #expect(exported.cues[0].endMs <= 2_000)
      #expect(exported.cues[1].startMs >= 5_000)
    }
  }

  @Test(
    "Whisper sub-segment spacing distributes separate sentences sequentially inside one segment")
  func whisperSubSegmentDistribution() throws {
    let raw = "First clause here. Second sentence follows."
    let attempt = UUID()
    let segment = ASRSegmentTiming(range: 0..<raw.utf16.count, startMs: 0, endMs: 8_000)
    let asr = ASRResult(
      text: raw, language: "en", duration: 8.0, processingTime: 0.1, backendType: .whisper,
      segmentTimings: [segment])
    let sidecar = try #require(
      TranscriptTimingSidecar.build(from: asr, attemptID: attempt, mediaEndMs: 8_000))
    let transcript = Transcript(
      text: raw, language: "en", importedFileName: "whisper.wav", processedText: raw,
      importAttemptID: attempt)

    let res = try SubtitleExporter.exportImport(
      transcript, sidecar: sidecar, mode: .original, format: .vtt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(res, maxEndMs: 8_000, requireVTT: true)
    #expect(res.cues.count >= 2)
    #expect(res.cues[0].lines.joined(separator: " ").contains("First clause here."))
    #expect(res.cues[1].lines.joined(separator: " ").contains("Second sentence follows."))
    #expect(res.cues[1].startMs > res.cues[0].startMs)
  }

  @Test(
    "Simultaneous speakers emit combined cue first then continuing speaker without losing attribution"
  )
  func simultaneousSpeakersSplitAndPaginate() throws {
    let raw = "Hello from A continuing after B. Hi A."
    // Turn 0 (B/call): "Hi A." at 1000..2500; Turn 1 (A/mic): long sentence across 1000..5000.
    let turnARange = 0..<32
    let turnBRange = 33..<raw.utf16.count
    let spans = [
      span(0..<5, 1_000, 1_400),
      span(6..<10, 1_400, 1_700),
      span(11..<12, 1_700, 2_400),
      span(13..<23, 2_600, 3_300),
      span(24..<29, 3_350, 4_100),
      span(30..<32, 4_150, 5_000),
      span(33..<35, 1_000, 1_800, trackID: 1),
      span(36..<38, 1_800, 2_500, trackID: 1),
    ]
    let meetingID = UUID()
    let attemptID = UUID()
    let turns = [
      Turn(
        id: "m0", speakerId: "mic:you", startMs: 1_000, endMs: 5_000,
        originalTextRange: turnARange, processedText: "Hello from A continuing after B.",
        wasPolished: true),
      Turn(
        id: "m1", speakerId: "sys:call", startMs: 1_000, endMs: 2_500,
        originalTextRange: turnBRange, processedText: "Hi A.", wasPolished: true),
    ]
    let transcript = Transcript(
      text: raw, language: "en",
      speakerNames: ["mic:you": "You", "sys:call": "Sam"],
      turns: turns, meetingID: meetingID, meetingTranscriptAttemptID: attemptID)
    let sidecar = makeSidecar(raw, attemptID: attemptID, endMs: 5_500, spans)

    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["m0", "m1"]), sidecar: sidecar, format: .srt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(res, maxEndMs: 5_500)
    #expect(res.includesSpeakerNames == true)
    #expect(res.hasMultipleSpeakers == true)
    let firstText = res.cues[0].lines.joined(separator: "\n")
    #expect(firstText.contains("Sam: Hi A."))
    #expect(firstText.contains("You: Hello from A"))
    let trailingText = res.cues.dropFirst().flatMap(\.lines).joined(separator: " ")
    #expect(trailingText.contains("continuing after B."))
  }

  @Test("EnviousMeet filters out echo turns and strips legacy gap markers")
  func meetingExcludesEchoAndStripsMarkers() throws {
    let partA = "Welcome everyone."
    let echoPart = "Welcome everyone repeated echo."
    let markerTurn = "[Could not transcribe 1:00 to 1:30]"
    let mixedTurn = "[Could not transcribe from 2:00] Thanks for joining."
    let raw = [partA, echoPart, markerTurn, mixedTurn].joined(separator: "\n\n")
    let r0 = 0..<partA.utf16.count
    let r1Start = r0.upperBound + 2
    let r1 = r1Start..<(r1Start + echoPart.utf16.count)
    let r2Start = r1.upperBound + 2
    let r2 = r2Start..<(r2Start + markerTurn.utf16.count)
    let r3Start = r2.upperBound + 2
    let r3 = r3Start..<(r3Start + mixedTurn.utf16.count)

    let attempt = UUID()
    let turns = [
      Turn(id: "t0", speakerId: "sys:call", startMs: 500, endMs: 2_000, originalTextRange: r0),
      Turn(id: "echo1", speakerId: "mic:you", startMs: 600, endMs: 2_100, originalTextRange: r1),
      Turn(
        id: "gapOnly", speakerId: "sys:call", startMs: 3_000, endMs: 4_000, originalTextRange: r2),
      Turn(id: "mixed", speakerId: "mic:you", startMs: 5_000, endMs: 7_500, originalTextRange: r3),
    ]
    let transcript = Transcript(
      text: raw, speakerNames: ["sys:call": "Alex", "mic:you": "You"], turns: turns,
      meetingID: UUID(), meetingTranscriptAttemptID: attempt)

    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["t0", "gapOnly", "mixed"]), sidecar: nil, format: .srt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(res)
    #expect(!res.text.contains("repeated echo"))
    #expect(!res.text.contains("[Could not transcribe"))
    #expect(res.text.contains("Alex: Welcome everyone."))
    #expect(res.text.contains("You: Thanks for joining."))
  }

  @Test("Cleaned mode uses WordDiff projection and refuses low-coverage flat docs or untimed tails")
  func cleanedProjectionAndIntraPassageRefusals() throws {
    let raw = "Hello world from EnviousWispr today."
    let attempt = UUID()
    let spans = [
      span(0..<5, 100, 400),
      span(6..<11, 400, 800),
      span(12..<16, 800, 1_100),
      span(17..<29, 1_100, 1_800),
      span(30..<36, 1_800, 2_300),
    ]
    let sidecar = makeSidecar(raw, attemptID: attempt, endMs: 3_000, spans)

    // Cleaned text edits one word -> high genuine coverage succeeds.
    let editedTranscript = Transcript(
      text: raw, polishedText: "Hello everyone from EnviousWispr today.",
      language: "en", importedFileName: "demo.wav",
      processedText: "Hello everyone from EnviousWispr today.", importAttemptID: attempt)
    let okRes = try SubtitleExporter.exportImport(
      editedTranscript, sidecar: sidecar, mode: .cleaned, format: .srt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(okRes, maxEndMs: 3_000)
    #expect(okRes.text.contains("everyone"))

    // Flat doc whose AI cleanup rewrites almost everything (< 30% genuine anchors) refuses cleanly.
    let rewrittenTranscript = Transcript(
      text: raw, polishedText: "Greetings planet Earth via software now!",
      language: "en", importedFileName: "demo.wav",
      processedText: "Greetings planet Earth via software now!", importAttemptID: attempt)
    let lowCoverageRes = SubtitleExporter.exportImport(
      rewrittenTranscript, sidecar: sidecar, mode: .cleaned, format: .srt,
      includeSpeakerNames: false)
    let expectedCleanedUnavailable: Result<SubtitleExportResult, SubtitleUnavailableReason> =
      .failure(.cleanedTimingUnavailable)
    #expect(lowCoverageRes == expectedCleanedUnavailable)

    // Estimated spans alone cannot pass the >= 30% genuine-anchor gate in a changed flat doc.
    let estimatedSidecar = makeSidecar(
      raw, attemptID: attempt, endMs: 3_000,
      spans.map {
        span($0.utf16Start..<$0.utf16End, $0.startMs, $0.endMs, provenance: .estimated)
      })
    let estRes = SubtitleExporter.exportImport(
      editedTranscript, sidecar: estimatedSidecar, mode: .cleaned, format: .srt,
      includeSpeakerNames: false)
    #expect(estRes == expectedCleanedUnavailable)

    // Timed opening word followed by untimed trailing sentence in turns == nil must refuse!
    let partialRaw = "Hello. Untimed trailing speech sits here."
    let partialTranscript = Transcript(
      text: partialRaw, importedFileName: "partial.wav", importAttemptID: attempt)
    let partialSidecar = makeSidecar(
      partialRaw, attemptID: attempt, endMs: 5_000,
      [
        span(0..<5, 100, 500)
      ])
    #expect(
      SubtitleExporter.importCapabilities(
        partialTranscript, sidecar: partialSidecar, mode: .original
      )
      .canExport == false)
    #expect(
      SubtitleExporter.exportImport(
        partialTranscript, sidecar: partialSidecar, mode: .original, format: .srt,
        includeSpeakerNames: false) == .failure(.missingOrInvalidTiming))
  }

  @Test("CJK lines wrap at <= 20 graphemes and WebVTT escapes markup safely")
  func cjkWidthAndWebVTTEscaping() throws {
    let raw = "今日はとても良い天気ですね明日も晴れるといいな & <tag>"
    let attempt = UUID()
    let turns = [
      Turn(
        id: "t0", speakerId: SingleSpeakerParagraphs.speakerID, startMs: 0, endMs: 4_000,
        originalTextRange: 0..<raw.utf16.count)
    ]
    let transcript = Transcript(
      text: raw, language: "ja", importedFileName: "ja.wav", speakerAnalysis: .single,
      turns: turns, importAttemptID: attempt)
    let res = try SubtitleExporter.exportImport(
      transcript, sidecar: nil, mode: .original, format: .vtt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(res, requireVTT: true)
    for cue in res.cues {
      for line in cue.lines {
        #expect(line.count <= SubtitleExporter.maxCJKLineGraphemes)
      }
    }
    #expect(res.text.contains("&amp;"))
    #expect(res.text.contains("&lt;tag&gt;"))
    #expect(!res.text.contains("single:"))
  }

  @Test("MeetingTranscriptComposer preserves speech spans across tracks and excludes markers")
  func composerBuildsTrackTaggedSidecar() throws {
    let micPiece = MeetingTrackPiece(
      text: "Hello there", startMs: 100, endMs: 900,
      words: [
        ASRWordTiming(word: "Hello", range: 0..<5, startMs: 100, endMs: 450),
        ASRWordTiming(word: "there", range: 6..<11, startMs: nil, endMs: nil),
      ])
    let gapPiece = MeetingTrackPiece(
      text: "[Could not transcribe 0:02 to 0:05]", startMs: 2_000, endMs: 5_000, words: [],
      isSpeech: false)
    let callPiece = MeetingTrackPiece(
      text: "Hi back", startMs: 1_000, endMs: 1_800,
      words: [], segments: [ASRSegmentTiming(range: 0..<7, startMs: 1_000, endMs: 1_800)],
      isSegmentLevel: true)
    let composition = MeetingTranscriptComposer.compose(
      tracks: [
        MeetingTrackInput(kind: .microphone, pieces: [micPiece, gapPiece], speakerSegments: []),
        MeetingTrackInput(kind: .callSound, pieces: [callPiece], speakerSegments: []),
      ],
      hidesEcho: false)

    let sidecar = try #require(composition.timingSidecar)
    let attempt = UUID()
    let boundSidecar = sidecar.withAttemptID(attempt)
    let transcript = Transcript(
      text: composition.text, speakerNames: composition.speakerNames, turns: composition.turns,
      meetingID: UUID(), meetingTranscriptAttemptID: attempt)
    #expect(boundSidecar.validated(for: transcript) == boundSidecar)
    #expect(boundSidecar.spans.contains { $0.provenance == .word && $0.trackID == 0 })
    #expect(boundSidecar.spans.contains { $0.provenance == .estimated && $0.trackID == 0 })
    #expect(boundSidecar.spans.contains { $0.provenance == .segment && $0.trackID == 1 })
    #expect(
      !boundSidecar.spans.contains { span in
        let utf16 = Array(composition.text.utf16)
        let slice = String(decoding: utf16[span.utf16Start..<span.utf16End], as: UTF16.self)
        return slice.contains("Could not transcribe")
      })
  }

  @Test("Space-free CJK runs preserve multi-span timing without collapsing or inserting spaces")
  func cjkUnspacedMultiSpanPreservesTiming() throws {
    let raw = "一二三四五六七八九十"
    let attempt = UUID()
    let spans = [
      span(0..<2, 1_000, 2_000),
      span(2..<4, 4_000, 5_000),
      span(4..<6, 6_800, 7_500),
      span(6..<8, 9_000, 10_000),
      span(8..<10, 12_000, 14_000),
    ]
    let transcript = Transcript(
      text: raw, language: "ja", importedFileName: "ja-unspaced.wav", processedText: raw,
      importAttemptID: attempt)
    let sidecar = makeSidecar(raw, attemptID: attempt, endMs: 15_000, spans)

    let res = try SubtitleExporter.exportImport(
      transcript, sidecar: sidecar, mode: .original, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(res, maxEndMs: 15_000)
    #expect(res.cues.count == 5)
    #expect(res.cues[0].startMs == 1_000 && res.cues[0].endMs == 2_000)
    #expect(res.cues[2].startMs == 6_800 && res.cues[2].endMs == 7_800)
    #expect(res.cues[4].startMs == 12_000 && res.cues[4].endMs == 14_000)
    #expect(res.cues.flatMap(\.lines).joined() == raw)
  }

  @Test("Solo turn ends at last spoken word rather than stretching across silence to next speaker")
  func soloTurnDoesNotStretchIntoNextSpeakerSilence() throws {
    let raw = "Hi. Hello back."
    let attempt = UUID()
    let turns = [
      Turn(id: "t0", speakerId: "mic:you", startMs: 0, endMs: 400, originalTextRange: 0..<3),
      Turn(
        id: "t1", speakerId: "sys:guest", startMs: 1_450, endMs: 2_500,
        originalTextRange: 4..<raw.utf16.count),
    ]
    let spans = [
      span(0..<3, 0, 400),
      span(4..<9, 1_450, 1_900, trackID: 1),
      span(10..<15, 1_950, 2_500, trackID: 1),
    ]
    let transcript = Transcript(
      text: raw, speakerNames: ["mic:you": "You", "sys:guest": "Sam"], turns: turns,
      meetingID: UUID(), meetingTranscriptAttemptID: attempt)
    let sidecar = makeSidecar(raw, attemptID: attempt, endMs: 3_000, spans)

    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["t0", "t1"]), sidecar: sidecar, format: .srt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(res, maxEndMs: 3_000)
    #expect(res.cues.count == 2)
    #expect(res.cues[0].endMs == 1_000)
    #expect(res.cues[0].endMs < res.cues[1].startMs)
    #expect(res.cues[1].startMs == 1_450)
  }

  @Test(
    "Two distinct speaker IDs sharing a display name stay separate in capabilities and overlap cues"
  )
  func sameDisplayNameDistinctSpeakerIDsStaySeparate() throws {
    let raw = "One. Two."
    let attempt = UUID()
    let turns = [
      Turn(id: "t0", speakerId: "mic:you", startMs: 100, endMs: 1_000, originalTextRange: 0..<4),
      Turn(
        id: "t1", speakerId: "sys:1", startMs: 100, endMs: 1_000,
        originalTextRange: 5..<raw.utf16.count),
    ]
    let transcript = Transcript(
      text: raw, speakerNames: ["mic:you": "Alex", "sys:1": "Alex"], turns: turns,
      meetingID: UUID(), meetingTranscriptAttemptID: attempt)

    let caps = SubtitleExporter.meetingCapabilities(
      transcript, visibleTurnIDs: Set(["t0", "t1"]), sidecar: nil)
    #expect(caps.canExport)
    #expect(caps.hasMultipleSpeakers)

    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["t0", "t1"]), sidecar: nil, format: .srt,
      includeSpeakerNames: true
    ).get()
    #expect(res.hasMultipleSpeakers)
    #expect(res.includesSpeakerNames)
    #expect(res.cues.count == 1)
    #expect(res.cues[0].lines == ["Alex 2: Two.", "Alex 1: One."])
  }

  @Test("Cleaned Whisper segment preserves reading order and abutting pure insertions")
  func whisperCleanedPreservesWordOrderAndAbuttingInsertion() throws {
    let raw = "We updated quarterly should send revenue."
    let cleaned = "We revised also quarterly should send revenue."
    let attempt = UUID()
    let seg = ASRSegmentTiming(range: 0..<raw.utf16.count, startMs: 0, endMs: 6_500)
    let asr = ASRResult(
      text: raw, language: "en", duration: 6.5, processingTime: 0.1, backendType: .whisper,
      segmentTimings: [seg])
    let sidecar = try #require(
      TranscriptTimingSidecar.build(from: asr, attemptID: attempt, mediaEndMs: 6_500))
    let transcript = Transcript(
      text: raw, polishedText: cleaned, language: "en", importedFileName: "whisper.wav",
      processedText: cleaned, importAttemptID: attempt)

    let res = try SubtitleExporter.exportImport(
      transcript, sidecar: sidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(res, maxEndMs: 6_500)
    #expect(res.cues.flatMap(\.lines).joined(separator: " ") == cleaned)

    // Also verify abutting Parakeet words with a pure cleaned insertion between them succeed.
    let pRaw = "We agreed"
    let pClean = "We also agreed"
    let pAttempt = UUID()
    let pTranscript = Transcript(
      text: pRaw, polishedText: pClean, language: "en", importedFileName: "abut.wav",
      processedText: pClean, importAttemptID: pAttempt)
    let pSidecar = makeSidecar(
      pRaw, attemptID: pAttempt, endMs: 2_500,
      [
        span(0..<2, 1_000, 1_500),
        span(3..<9, 1_500, 2_000),
      ])
    let pRes = try SubtitleExporter.exportImport(
      pTranscript, sidecar: pSidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(pRes, maxEndMs: 2_500)
    #expect(pRes.cues.flatMap(\.lines).joined(separator: " ") == pClean)
  }

  @Test(
    "Interrupting second track keeps its recorded timestamp instead of sliding past crossing word")
  func interruptionAppearsAtRecordedTime() throws {
    let raw = "Hello waiting\nYes"
    let attempt = UUID()
    let turns = [
      Turn(id: "t0", speakerId: "mic:you", startMs: 0, endMs: 1_800, originalTextRange: 0..<13),
      Turn(
        id: "t1", speakerId: "sys:guest", startMs: 1_350, endMs: 1_650,
        originalTextRange: 14..<raw.utf16.count),
    ]
    let spans = [
      span(0..<5, 0, 800),
      span(6..<13, 800, 1_800),
      span(14..<17, 1_350, 1_650, trackID: 1),
    ]
    let transcript = Transcript(
      text: raw, speakerNames: ["mic:you": "You", "sys:guest": "Sam"], turns: turns,
      meetingID: UUID(), meetingTranscriptAttemptID: attempt)
    let sidecar = makeSidecar(raw, attemptID: attempt, endMs: 1_800, spans)

    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["t0", "t1"]), sidecar: sidecar, format: .srt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(res, maxEndMs: 1_800)
    let guestCue = try #require(
      res.cues.first { $0.lines.joined(separator: " ").contains("Sam: Yes") })
    #expect(guestCue.startMs == 1_350)
    #expect(guestCue.endMs == 1_650)
  }

  @Test("Ordinary English words start a new cue instead of splitting mid-word")
  func ordinaryWordsBreakCueInsteadOfMidWordSplit() throws {
    let raw =
      "We discussed scalable distributed software engineering architecture across teams today."
    let attempt = UUID()
    let words = raw.split(separator: " ")
    var offset = 0
    var spans: [TranscriptTimingSidecar.Span] = []
    for (i, w) in words.enumerated() {
      let s = String(w)
      let len = s.utf16.count
      spans.append(
        span(offset..<offset + len, i * 350, i * 350 + 300))
      offset += len + 1
    }
    let transcript = Transcript(
      text: raw, language: "en", importedFileName: "eng.wav", processedText: raw,
      importAttemptID: attempt)
    let sidecar = makeSidecar(raw, attemptID: attempt, endMs: 5_000, spans)

    let res = try SubtitleExporter.exportImport(
      transcript, sidecar: sidecar, mode: .original, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(res, maxEndMs: 5_000)
    let allJoined = res.cues.flatMap(\.lines).joined(separator: " ")
    for word in words {
      #expect(allJoined.contains(word))
    }
    #expect(
      res.cues.allSatisfy { cue in
        cue.lines.allSatisfy {
          !$0.hasSuffix("-") && !$0.contains("enginee") || $0.contains("engineering")
        }
      })
  }

  private func makeSyntheticTwoHourMeeting() -> (
    transcript: Transcript, sidecar: TranscriptTimingSidecar, visibleIDs: Set<String>
  ) {
    let attempt = UUID()
    var longText = ""
    var longTurns: [Turn] = []
    var longSpans: [TranscriptTimingSidecar.Span] = []
    longText.reserveCapacity(140_000)
    for t in 0..<1_500 {
      let turnStartUTF16 = longText.utf16.count
      let tStartMs = t * 4_800
      for w in 0..<12 {
        if w > 0 { longText += " " }
        let wStart = longText.utf16.count
        longText += "word\(w)"
        let wEnd = longText.utf16.count
        longSpans.append(
          span(wStart..<wEnd, tStartMs + w * 350, tStartMs + w * 350 + 300, trackID: UInt8(t % 2)))
      }
      let turnEndUTF16 = longText.utf16.count
      longTurns.append(
        Turn(
          id: "m\(t)", speakerId: t % 2 == 0 ? "mic:you" : "sys:guest",
          startMs: tStartMs, endMs: tStartMs + 4_500,
          originalTextRange: turnStartUTF16..<turnEndUTF16))
      if t < 1_499 { longText += "\n" }
    }
    let longTranscript = Transcript(
      text: longText, speakerNames: ["mic:you": "You", "sys:guest": "Sam"], turns: longTurns,
      meetingID: UUID(), meetingTranscriptAttemptID: attempt)
    let longSidecar = makeSidecar(longText, attemptID: attempt, endMs: 7_200_000, longSpans)
    return (longTranscript, longSidecar, Set(longTurns.map(\.id)))
  }

  @Test(
    "Two-hour meeting subtitle eligibility completes under 200 ms on this Mac",
    .tags(.realBoundary), .realBoundaryRun)
  func twoHourMeetingCapabilitiesLatency() {
    let fixture = makeSyntheticTwoHourMeeting()
    let clock = ContinuousClock()
    let capStart = clock.now
    let caps = SubtitleExporter.meetingCapabilities(
      fixture.transcript, visibleTurnIDs: fixture.visibleIDs, sidecar: fixture.sidecar)
    let capElapsed = capStart.duration(to: clock.now)
    #expect(caps.canExport && caps.hasMultipleSpeakers)
    #expect(capElapsed < .milliseconds(200))
  }

  @Test("Overlapping long turns preserve spoken start timestamps and active speaker continuity")
  func overlappingStartsAndTwoHourScaling() throws {
    let raw = "Hello. Long reply spanning ahead."
    let attempt = UUID()
    let turns = [
      Turn(id: "t0", speakerId: "mic:you", startMs: 1_000, endMs: 2_000, originalTextRange: 0..<6),
      Turn(
        id: "t1", speakerId: "sys:guest", startMs: 1_250, endMs: 19_000,
        originalTextRange: 7..<raw.utf16.count),
    ]
    let transcript = Transcript(
      text: raw, speakerNames: ["mic:you": "You", "sys:guest": "Sam"], turns: turns,
      meetingID: UUID(), meetingTranscriptAttemptID: attempt)
    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["t0", "t1"]), sidecar: nil, format: .srt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(res, maxEndMs: 19_000)
    #expect(res.cues.first?.startMs == 1_000)
    #expect(res.cues.contains { $0.startMs == 1_250 })

    // Synthetic 2-hour functional export & capability check in parallel lane (no wall-clock bound).
    let longFixture = makeSyntheticTwoHourMeeting()
    let caps = SubtitleExporter.meetingCapabilities(
      longFixture.transcript, visibleTurnIDs: longFixture.visibleIDs, sidecar: longFixture.sidecar)
    #expect(caps.canExport && caps.hasMultipleSpeakers)

    let expRes = try SubtitleExporter.exportMeeting(
      longFixture.transcript, visibleTurnIDs: longFixture.visibleIDs, sidecar: longFixture.sidecar,
      format: .vtt, includeSpeakerNames: true
    ).get()
    #expect(!expRes.cues.isEmpty)

    // Brief 10 ms lead before second speaker overlaps must keep first speaker visible throughout
    // their spoken interval (including the overlap) rather than truncating to 10 ms.
    let briefRaw = "Absolutely\nYeah"
    let briefAttempt = UUID()
    let briefTurns = [
      Turn(id: "b0", speakerId: "mic:you", startMs: 1_000, endMs: 1_850, originalTextRange: 0..<10),
      Turn(
        id: "b1", speakerId: "sys:guest", startMs: 1_010, endMs: 1_500,
        originalTextRange: 11..<briefRaw.utf16.count),
    ]
    let briefSpans = [
      span(0..<10, 1_000, 1_850),
      span(11..<15, 1_010, 1_500, trackID: 1),
    ]
    let briefTranscript = Transcript(
      text: briefRaw, speakerNames: ["mic:you": "You", "sys:guest": "Sam"], turns: briefTurns,
      meetingID: UUID(), meetingTranscriptAttemptID: briefAttempt)
    let briefSidecar = makeSidecar(briefRaw, attemptID: briefAttempt, endMs: 2_000, briefSpans)
    let briefRes = try SubtitleExporter.exportMeeting(
      briefTranscript, visibleTurnIDs: Set(["b0", "b1"]), sidecar: briefSidecar, format: .srt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(briefRes, maxEndMs: 2_000)
    let overlapCue = try #require(
      briefRes.cues.first { cue in
        let joined = cue.lines.joined(separator: "\n")
        return joined.contains("You: Absolutely") && joined.contains("Sam: Yeah")
      })
    #expect(overlapCue.startMs == 1_010)
    #expect(overlapCue.endMs == 1_500)
    let totalAbsolutelyMs = briefRes.cues.filter { $0.lines.joined().contains("Absolutely") }
      .reduce(0) { $0 + ($1.endMs - $1.startMs) }
    #expect(totalAbsolutelyMs == 1_000)

    // Pauses inside overlapping turns must split into independent active speech bursts so
    // words at 8s and 9s keep their own timestamps rather than being pulled back to 1s.
    let pausedRaw = "Hi\nLater\nHey\nAfter"
    let pausedAttempt = UUID()
    let pausedTurns = [
      Turn(id: "t0", speakerId: "mic:you", startMs: 0, endMs: 10_000, originalTextRange: 0..<8),
      Turn(
        id: "t1", speakerId: "sys:guest", startMs: 1_000, endMs: 12_000,
        originalTextRange: 9..<pausedRaw.utf16.count),
    ]
    let pausedSpans = [
      span(0..<2, 0, 500),
      span(3..<8, 8_000, 8_500),
      span(9..<12, 1_000, 1_500, trackID: 1),
      span(13..<18, 9_000, 9_500, trackID: 1),
    ]
    let pausedTranscript = Transcript(
      text: pausedRaw, speakerNames: ["mic:you": "You", "sys:guest": "Sam"], turns: pausedTurns,
      meetingID: UUID(), meetingTranscriptAttemptID: pausedAttempt)
    let pausedSidecar = makeSidecar(pausedRaw, attemptID: pausedAttempt, endMs: 12_000, pausedSpans)
    let pausedRes = try SubtitleExporter.exportMeeting(
      pausedTranscript, visibleTurnIDs: Set(["t0", "t1"]), sidecar: pausedSidecar, format: .srt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(pausedRes, maxEndMs: 12_000)
    let cueAt8 = try #require(pausedRes.cues.first { $0.lines.joined().contains("Later") })
    let cueAt9 = try #require(pausedRes.cues.first { $0.lines.joined().contains("After") })
    #expect(cueAt8.startMs == 8_000)
    #expect(cueAt9.startMs == 9_000)

    // Two space-free Chinese sentences where only the first has a single timed span (no turns)
    // must still split at the span boundary and refuse export rather than squeezing both sentences
    // into the first cue.
    let partialCjkRaw = "你好世界。第二句话。"
    let partialCjkAttempt = UUID()
    let partialFirstLen = "你好世界。".utf16.count
    let partialCjkTranscript = Transcript(
      text: partialCjkRaw, importedFileName: "cjk.wav", processedText: partialCjkRaw,
      importAttemptID: partialCjkAttempt)
    #expect(partialCjkTranscript.isImported)
    let partialCjkSidecar = makeSidecar(
      partialCjkRaw, attemptID: partialCjkAttempt, endMs: 2_000,
      [
        span(0..<partialFirstLen, 0, 900)
      ])
    #expect(
      SubtitleExporter.importCapabilities(
        partialCjkTranscript, sidecar: partialCjkSidecar, mode: .original
      ).canExport == false)
    let partialCjkExport = SubtitleExporter.exportImport(
      partialCjkTranscript, sidecar: partialCjkSidecar, mode: .original, format: .srt,
      includeSpeakerNames: false, mediaEndMs: 2_000)
    guard case .failure(.missingOrInvalidTiming) = partialCjkExport else {
      Issue.record("Expected missingOrInvalidTiming for space-free CJK with single partial span")
      return
    }
  }

  @Test("Continuous 6s speaker overlap aligns cues with live speech timestamps (#5044)")
  func continuousOverlapAlignment() throws {
    let overlapRaw =
      "Start zero now. Mid two here. End four fine.\nReply zero too. More two now. Done four yes."
    let overlapAttempt = UUID()
    let aSpecs: [(String, Int, Int)] = [
      ("Start", 0, 500), ("zero", 500, 1_000), ("now.", 1_000, 1_500),
      ("Mid", 2_000, 2_500), ("two", 2_500, 3_000), ("here.", 3_000, 3_500),
      ("End", 4_000, 4_500), ("four", 4_500, 5_000), ("fine.", 5_000, 5_800),
    ]
    let bSpecs: [(String, Int, Int)] = [
      ("Reply", 0, 500), ("zero", 500, 1_000), ("too.", 1_000, 1_500),
      ("More", 2_000, 2_500), ("two", 2_500, 3_000), ("now.", 3_000, 3_500),
      ("Done", 4_000, 4_500), ("four", 4_500, 5_000), ("yes.", 5_000, 5_800),
    ]
    var spans: [TranscriptTimingSidecar.Span] = []
    var cursor = 0
    for (i, spec) in aSpecs.enumerated() {
      if i > 0 { cursor += 1 }
      let len = spec.0.utf16.count
      spans.append(
        span(cursor..<cursor + len, spec.1, spec.2))
      cursor += len
    }
    let aEnd = cursor
    cursor += 1  // '\n'
    let bStart = cursor
    for (i, spec) in bSpecs.enumerated() {
      if i > 0 { cursor += 1 }
      let len = spec.0.utf16.count
      spans.append(
        span(cursor..<cursor + len, spec.1, spec.2, trackID: 1))
      cursor += len
    }
    let overlapTurns = [
      Turn(id: "o0", speakerId: "mic:you", startMs: 0, endMs: 5_800, originalTextRange: 0..<aEnd),
      Turn(
        id: "o1", speakerId: "sys:guest", startMs: 0, endMs: 5_800,
        originalTextRange: bStart..<overlapRaw.utf16.count),
    ]
    let overlapTranscript = Transcript(
      text: overlapRaw, speakerNames: ["mic:you": "You", "sys:guest": "Sam"], turns: overlapTurns,
      meetingID: UUID(), meetingTranscriptAttemptID: overlapAttempt)
    let overlapSidecar = makeSidecar(overlapRaw, attemptID: overlapAttempt, endMs: 6_000, spans)
    let overlapRes = try SubtitleExporter.exportMeeting(
      overlapTranscript, visibleTurnIDs: Set(["o0", "o1"]), sidecar: overlapSidecar, format: .vtt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(overlapRes, maxEndMs: 6_000, requireVTT: true)
    let earlyCueText = overlapRes.cues.filter { $0.startMs < 2_000 }.flatMap(\.lines).joined()
    #expect(!earlyCueText.contains("Mid two"))
    #expect(!earlyCueText.contains("End four"))
    #expect(
      overlapRes.cues.contains { $0.startMs >= 2_000 && $0.lines.joined().contains("Mid two") })
    #expect(
      overlapRes.cues.contains { $0.startMs >= 4_000 && $0.lines.joined().contains("End four") })
  }

  @Test("Unspaced Japanese Whisper segment splits sentences at punctuation (#5044)")
  func unspacedJapaneseWhisperSentenceSplit() throws {
    let jpRaw = "第一文です。第二文です。"
    let jpAttempt = UUID()
    let jpSeg = ASRSegmentTiming(range: 0..<jpRaw.utf16.count, startMs: 0, endMs: 5_000)
    let jpAsr = ASRResult(
      text: jpRaw, language: "ja", duration: 5.0, processingTime: 0.1, backendType: .whisper,
      segmentTimings: [jpSeg])
    let jpSidecar = try #require(
      TranscriptTimingSidecar.build(from: jpAsr, attemptID: jpAttempt, mediaEndMs: 5_000))
    let jpTranscript = Transcript(
      text: jpRaw, language: "ja", importedFileName: "jp.wav", processedText: jpRaw,
      importAttemptID: jpAttempt)
    let jpRes = try SubtitleExporter.exportImport(
      jpTranscript, sidecar: jpSidecar, mode: .original, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(jpRes, maxEndMs: 5_000)
    #expect(jpRes.cues.count == 2)
    #expect(jpRes.cues[0].lines.joined() == "第一文です。")
    #expect(jpRes.cues[1].lines.joined() == "第二文です。")
    #expect(jpRes.cues[1].startMs >= jpRes.cues[0].endMs)
  }

  @Test("Partial-span Japanese rewrite refuses cleanly in cleaned mode (#5044)")
  func partialSpanJapaneseCleanedRefusal() throws {
    let jpPartialRaw = "最初の部分。残りの部分。"
    let jpPartialClean = "別の書き方。残りの部分。"
    let jpPartialAttempt = UUID()
    let jpPartialTranscript = Transcript(
      text: jpPartialRaw, polishedText: jpPartialClean, language: "ja",
      importedFileName: "jp-partial.wav", processedText: jpPartialClean,
      importAttemptID: jpPartialAttempt)
    let jpPartialSidecar = makeSidecar(
      jpPartialRaw, attemptID: jpPartialAttempt, endMs: 2_000,
      [
        span(0..<"最初の".utf16.count, 0, 500, provenance: .segment)
      ])
    guard
      case .failure(.cleanedTimingUnavailable) = SubtitleExporter.exportImport(
        jpPartialTranscript, sidecar: jpPartialSidecar, mode: .cleaned, format: .srt,
        includeSpeakerNames: false, mediaEndMs: 2_000)
    else {
      Issue.record("Expected cleanedTimingUnavailable for partial-span Japanese rewrite")
      return
    }
  }

  @Test("Parakeet pause clamping keeps closing punctuation attached to preceding cue (#5044)")
  func parakeetClampingKeepsClosingPunctuation() throws {
    let punctRaw = "はい。次です。"
    let punctAttempt = UUID()
    let haiLen = "はい".utf16.count
    let maruEnd = haiLen + "。".utf16.count
    let punctTranscript = Transcript(
      text: punctRaw, language: "ja", importedFileName: "punct.wav", processedText: punctRaw,
      importAttemptID: punctAttempt)
    let punctSidecar = makeSidecar(
      punctRaw, attemptID: punctAttempt, endMs: 5_000,
      [
        span(0..<haiLen, 0, 3_200, endEstimatedFromNextOnset: true),
        span(haiLen..<maruEnd, 3_200, 3_300),
        span(maruEnd..<punctRaw.utf16.count, 3_300, 4_000),
      ])
    let punctRes = try SubtitleExporter.exportImport(
      punctTranscript, sidecar: punctSidecar, mode: .original, format: .srt,
      includeSpeakerNames: false, mediaEndMs: 5_000
    ).get()
    assertHardInvariants(punctRes, maxEndMs: 5_000)
    #expect(punctRes.cues.count == 2)
    #expect(punctRes.cues[0].lines.joined() == "はい。")
    #expect(punctRes.cues[1].lines.joined() == "次です。")
  }

  @Test(
    "Legacy untimed meeting turn bounds speech outside gap marker and refuses impossible windows (#5044)"
  )
  func legacyUntimedMeetingGapBounds() throws {
    let legacyBothRaw = "Intro here. [Could not transcribe 0:01 to 0:11] Speech resumes."
    let legacyBothTurn = Turn(
      id: "g0", speakerId: "sys:guest", startMs: 0, endMs: 15_000,
      originalTextRange: 0..<legacyBothRaw.utf16.count)
    let legacyBothTranscript = Transcript(
      text: legacyBothRaw, speakerNames: ["sys:guest": "Sam"], turns: [legacyBothTurn],
      meetingID: UUID(), meetingTranscriptAttemptID: UUID())
    let legacyBothRes = try SubtitleExporter.exportMeeting(
      legacyBothTranscript, visibleTurnIDs: Set(["g0"]), sidecar: nil, format: .srt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(legacyBothRes, maxEndMs: 15_000)
    #expect(legacyBothRes.cues.count == 2)
    #expect(legacyBothRes.cues[0].endMs <= 1_000)
    #expect(legacyBothRes.cues[1].startMs >= 11_000)
    #expect(legacyBothRes.cues[1].lines.joined().contains("Speech resumes."))

    let shortAfterGapRaw = "[Could not transcribe 0:00 to 0:02] Yes"
    let shortAfterGapTurn = Turn(
      id: "g_short", speakerId: "sys:guest", startMs: 0, endMs: 2_800,
      originalTextRange: 0..<shortAfterGapRaw.utf16.count)
    let shortAfterGapTranscript = Transcript(
      text: shortAfterGapRaw, speakerNames: ["sys:guest": "Sam"], turns: [shortAfterGapTurn],
      meetingID: UUID(), meetingTranscriptAttemptID: UUID())
    let shortAfterGapRes = try SubtitleExporter.exportMeeting(
      shortAfterGapTranscript, visibleTurnIDs: Set(["g_short"]), sidecar: nil, format: .srt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(shortAfterGapRes, maxEndMs: 2_800)
    #expect(shortAfterGapRes.cues.count == 1)
    #expect(shortAfterGapRes.cues[0].startMs >= 2_000)
    #expect(shortAfterGapRes.cues[0].endMs <= 2_800)
    #expect(shortAfterGapRes.cues[0].lines.joined().contains("Yes"))

    let gapRaw = "[Could not transcribe 0:01 to 0:12] Speech resumes."
    let impossibleGapTurn = Turn(
      id: "g1", speakerId: "sys:guest", startMs: 0, endMs: 11_500,
      originalTextRange: 0..<gapRaw.utf16.count)
    let impossibleGapTranscript = Transcript(
      text: gapRaw, speakerNames: ["sys:guest": "Sam"], turns: [impossibleGapTurn],
      meetingID: UUID(), meetingTranscriptAttemptID: UUID())
    #expect(
      SubtitleExporter.meetingCapabilities(
        impossibleGapTranscript, visibleTurnIDs: Set(["g1"]), sidecar: nil
      ) == .unavailable)
  }

  @Test("Korean spaced words preserve inter-word spaces across cues (#5044)")
  func koreanSpacedWordsPreserveSpaces() throws {
    let koRaw = "오늘 날씨가 정말 좋아요."
    let koAttempt = UUID()
    let koWords = koRaw.split(separator: " ")
    var koOffset = 0
    var koSpans: [TranscriptTimingSidecar.Span] = []
    for (i, w) in koWords.enumerated() {
      let s = String(w)
      let len = s.utf16.count
      koSpans.append(
        span(koOffset..<koOffset + len, i * 400, i * 400 + 350))
      koOffset += len + 1
    }
    let koTranscript = Transcript(
      text: koRaw, language: "ko", importedFileName: "ko.wav", processedText: koRaw,
      importAttemptID: koAttempt)
    let koSidecar = makeSidecar(koRaw, attemptID: koAttempt, endMs: 2_000, koSpans)
    let koRes = try SubtitleExporter.exportImport(
      koTranscript, sidecar: koSidecar, mode: .original, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(koRes, maxEndMs: 2_000)
    #expect(koRes.cues.flatMap(\.lines).joined(separator: " ") == koRaw)
  }

  @Test("Large 2,050-word flat cleaned transcript exports via bounded shingle chunking (#5044)")
  func largeFlatTranscriptBoundedChunking() throws {
    var longFlatWords: [String] = []
    var longFlatSpans: [TranscriptTimingSidecar.Span] = []
    var longFlatOffset = 0
    for i in 0..<2_050 {
      let word = "w\(i)"
      if i > 0 { longFlatOffset += 1 }
      let len = word.utf16.count
      longFlatSpans.append(
        span(longFlatOffset..<longFlatOffset + len, i * 200, i * 200 + 180))
      longFlatOffset += len
      longFlatWords.append(word)
    }
    let longFlatRaw = longFlatWords.joined(separator: " ")
    longFlatWords[1] = "w1."
    let longFlatClean = longFlatWords.joined(separator: " ")
    let longFlatAttempt = UUID()
    let longFlatTranscript = Transcript(
      text: longFlatRaw, polishedText: longFlatClean, language: "en",
      importedFileName: "long.wav", processedText: longFlatClean, importAttemptID: longFlatAttempt)
    let longFlatSidecar = makeSidecar(
      longFlatRaw, attemptID: longFlatAttempt, endMs: 420_000, longFlatSpans)
    let longFlatRes = try SubtitleExporter.exportImport(
      longFlatTranscript, sidecar: longFlatSidecar, mode: .cleaned, format: .vtt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(longFlatRes, maxEndMs: 420_000, requireVTT: true)
    #expect(longFlatRes.text.contains("w1."))
    #expect(longFlatRes.text.contains("w2049"))
  }

  @Test("SRT serializer escapes markup delimiters with zero-width space (#5044)")
  func srtSerializerEscapesMarkup() throws {
    let srtTagRaw = "Use <i> and {\\i1} here"
    let srtTagAttempt = UUID()
    let srtTagTranscript = Transcript(
      text: srtTagRaw, importedFileName: "tags.wav", processedText: srtTagRaw,
      importAttemptID: srtTagAttempt)
    let srtTagSidecar = makeSidecar(
      srtTagRaw, attemptID: srtTagAttempt, endMs: 2_000,
      [
        span(0..<srtTagRaw.utf16.count, 0, 1_800, provenance: .segment)
      ])
    let srtTagRes = try SubtitleExporter.exportImport(
      srtTagTranscript, sidecar: srtTagSidecar, mode: .original, format: .srt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(srtTagRes, maxEndMs: 2_000)
    #expect(!srtTagRes.text.contains("<i>"))
    #expect(!srtTagRes.text.contains("{\\i1}"))
    #expect(srtTagRes.text.contains("<\u{200B}i>"))
    #expect(srtTagRes.text.contains("{\u{200B}\\i1}"))
  }

  @Test("Parakeet pause followed by punctuation/casing edits keeps post-pause start time (#5044)")
  func parakeetPauseCleanedPreservesStartTime() throws {
    let pCleanRaw = "hello there"
    let pCleanPolished = "Hello. There."
    let pCleanAttempt = UUID()
    let pCleanTranscript = Transcript(
      text: pCleanRaw, polishedText: pCleanPolished, language: "en",
      importedFileName: "pause-clean.wav", processedText: pCleanPolished,
      importAttemptID: pCleanAttempt)
    let pCleanSidecar = makeSidecar(
      pCleanRaw, attemptID: pCleanAttempt, endMs: 5_000,
      [
        span(0..<5, 0, 3_900, endEstimatedFromNextOnset: true),
        span(6..<11, 4_000, 4_500),
      ])
    let pCleanRes = try SubtitleExporter.exportImport(
      pCleanTranscript, sidecar: pCleanSidecar, mode: .cleaned, format: .srt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(pCleanRes, maxEndMs: 5_000)
    #expect(pCleanRes.cues.count == 2)
    #expect(pCleanRes.cues[0].lines.joined() == "Hello.")
    #expect(pCleanRes.cues[0].endMs == 1_000)
    #expect(pCleanRes.cues[1].lines.joined() == "There.")
    #expect(pCleanRes.cues[1].startMs >= 4_000)
  }

  @Test("Partially-timed meeting turn respects millisecond gap bounds across rounding (#5044)")
  func mixedTimingGapMillisecondBounds() throws {
    let (composed, gapSplitAttempt, boundGapSplitSidecar) = try makeMixedTimingGapFixture()
    let gapSplitTranscript = Transcript(
      text: composed.text, language: "en", speakerNames: composed.speakerNames,
      turns: composed.turns, meetingID: UUID(), meetingTranscriptAttemptID: gapSplitAttempt)
    let gapSplitRes = try SubtitleExporter.exportMeeting(
      gapSplitTranscript, visibleTurnIDs: Set(composed.turns.map(\.id)),
      sidecar: boundGapSplitSidecar, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(gapSplitRes, maxEndMs: 12_000)
    #expect(!gapSplitRes.text.contains("[Could not transcribe"))
    let trailingCue = try #require(
      gapSplitRes.cues.first { $0.lines.joined(separator: " ").contains("Trailing") })
    #expect(trailingCue.startMs >= 8_900)
  }

  @Test("Mixed-timing gap turn with removed marker fails closed in cleaned mode (#5044)")
  func mixedTimingGapRemovedMarkerFailsClosed() throws {
    let (composed, gapSplitAttempt, boundGapSplitSidecar) = try makeMixedTimingGapFixture()
    let strippedGapTurns = composed.turns.map { turn in
      Turn(
        id: turn.id, speakerId: turn.speakerId, startMs: turn.startMs, endMs: turn.endMs,
        originalTextRange: turn.originalTextRange,
        processedText: "First timed phrase. Trailing untimed phrase. Final timed word.",
        wasPolished: true)
    }
    let strippedGapTranscript = Transcript(
      text: composed.text,
      polishedText: "First timed phrase. Trailing untimed phrase. Final timed word.",
      language: "en", speakerNames: composed.speakerNames, turns: strippedGapTurns,
      meetingID: UUID(), meetingTranscriptAttemptID: gapSplitAttempt)
    let strippedGapRes = SubtitleExporter.exportMeeting(
      strippedGapTranscript, visibleTurnIDs: Set(strippedGapTurns.map(\.id)),
      sidecar: boundGapSplitSidecar, format: .srt, includeSpeakerNames: false)
    if case .success = strippedGapRes {
      Issue.record("Expected mixed-timing gap turn with removed marker to fail closed")
    }
  }

  @Test(
    "Gap-split meeting turn clips padded word timings to speech window while keeping other tracks (#5044)"
  )
  func gapSplitClipsPaddedWordsWithoutClippingOtherTrack() throws {
    let gapMarker = "[Could not transcribe 0:01 to 0:02]"
    let micRaw = "Before gap. \(gapMarker) After gap."
    let otherRaw = "Other track."
    let raw = "\(micRaw)\n\(otherRaw)"
    let gapRange = (micRaw as NSString).range(of: gapMarker)
    let afterStart = (micRaw as NSString).range(of: "After").location
    let otherOffset = micRaw.utf16.count + 1
    let attemptID = UUID()
    let sidecar = TranscriptTimingSidecar(
      attemptID: attemptID,
      textSHA256: MeetingDocumentHash.sha256(raw),
      mediaEndMs: 3_500,
      spans: [
        span(0..<6, 100, 550),
        span(7..<11, 550, 1_200),
        span(afterStart..<afterStart + 5, 1_900, 2_300),
        span(afterStart + 6..<afterStart + 10, 2_300, 2_800),
        span(otherOffset..<otherOffset + 5, 1_100, 1_450, trackID: 1),
        span(otherOffset + 6..<otherOffset + 12, 1_450, 1_800, trackID: 1),
      ],
      gaps: [
        TranscriptTimingSidecar.Gap(
          utf16Start: gapRange.location, utf16End: gapRange.location + gapRange.length,
          startMs: 1_000, endMs: 2_000)
      ])
    let turns = [
      Turn(
        id: "t-mic", speakerId: "mic:you", startMs: 100, endMs: 2_800,
        originalTextRange: 0..<micRaw.utf16.count),
      Turn(
        id: "t-call", speakerId: "sys:guest", startMs: 1_100, endMs: 1_800,
        originalTextRange: otherOffset..<raw.utf16.count),
    ]
    let transcript = Transcript(
      text: raw, language: "en",
      speakerNames: ["mic:you": "You", "sys:guest": "Guest"],
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: attemptID)

    let vtt = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(turns.map(\.id)), sidecar: sidecar,
      format: .vtt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(vtt, maxEndMs: 3_500, requireVTT: true)
    let beforeCue = try #require(
      vtt.cues.first { $0.lines.joined(separator: " ").contains("Before gap") })
    let otherCue = try #require(
      vtt.cues.first { $0.lines.joined(separator: " ").contains("Other track") })
    let afterCue = try #require(
      vtt.cues.first { $0.lines.joined(separator: " ").contains("After gap") })
    #expect(beforeCue.endMs <= 1_000)
    #expect(otherCue.startMs == 1_100)
    #expect(otherCue.endMs == 2_000)
    #expect(afterCue.startMs >= 2_000)
  }

  @Test(
    "Full-rewrite flat document disables cleaned capabilities while keeping original enabled (#5044)"
  )
  func fullRewriteDisablesCleanedCapabilities() throws {
    let flatRewrittenRaw = "Alpha beta gamma delta."
    let flatRewrittenPolished = "Completely unrelated rewritten copy."
    let flatRewrittenAttempt = UUID()
    let flatRewrittenTranscript = Transcript(
      text: flatRewrittenRaw, polishedText: flatRewrittenPolished, language: "en",
      importedFileName: "rewrite.wav", processedText: flatRewrittenPolished,
      importAttemptID: flatRewrittenAttempt)
    let flatRewrittenSidecar = makeSidecar(
      flatRewrittenRaw, attemptID: flatRewrittenAttempt, endMs: 2_000,
      [
        span(0..<flatRewrittenRaw.utf16.count, 0, 1_800)
      ])
    #expect(
      SubtitleExporter.importCapabilities(
        flatRewrittenTranscript, sidecar: flatRewrittenSidecar, mode: .original
      ).canExport)
    #expect(
      SubtitleExporter.importCapabilities(
        flatRewrittenTranscript, sidecar: flatRewrittenSidecar, mode: .cleaned
      ) == .unavailable)
  }

  @Test("Turkish casing alignment preserves I-dotless/dotted cleaned timing (#5044)")
  func turkishCasingAlignmentPreserved() throws {
    let trRaw = "IŞIK BURADA."
    let trClean = "ışık burada."
    let trAttempt = UUID()
    let trTranscript = Transcript(
      text: trRaw, polishedText: trClean, language: "tr", importedFileName: "tr.wav",
      processedText: trClean, importAttemptID: trAttempt)
    let trSpans = [
      span(0..<"IŞIK".utf16.count, 100, 500),
      span("IŞIK ".utf16.count..<trRaw.utf16.count, 550, 1_100),
    ]
    let trSidecar = makeSidecar(trRaw, attemptID: trAttempt, endMs: 1_500, trSpans)
    #expect(
      SubtitleExporter.importCapabilities(
        trTranscript, sidecar: trSidecar, mode: .cleaned
      ).canExport)
    let trExport = try SubtitleExporter.exportImport(
      trTranscript, sidecar: trSidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(trExport, maxEndMs: 1_500)
    #expect(trExport.text.contains("ışık burada."))
  }

  @Test("Cleaned insertions after a pause stay anchored beside following speech (#5044)")
  func cleanedInsertionsAfterPauseStayAnchored() throws {
    let pauseInsertRaw = "Intro done. Second sentence."
    let pauseInsertPolished = "Intro done. Next step: Second sentence."
    let pauseInsertAttempt = UUID()
    let pauseInsertTranscript = Transcript(
      text: pauseInsertRaw, polishedText: pauseInsertPolished, language: "en",
      importedFileName: "pause-insert.wav", processedText: pauseInsertPolished,
      importAttemptID: pauseInsertAttempt)
    let pauseInsertSpans = [
      span(0..<"Intro".utf16.count, 0, 500),
      span(
        "Intro ".utf16.count..<"Intro done.".utf16.count, 550, 1_000,
        endEstimatedFromNextOnset: true),
      span("Intro done. ".utf16.count..<"Intro done. Second".utf16.count, 11_000, 11_700),
      span("Intro done. Second ".utf16.count..<pauseInsertRaw.utf16.count, 11_750, 12_500),
    ]
    let pauseInsertSidecar = makeSidecar(
      pauseInsertRaw, attemptID: pauseInsertAttempt, endMs: 13_000, pauseInsertSpans)
    let pauseInsertRes = try SubtitleExporter.exportImport(
      pauseInsertTranscript, sidecar: pauseInsertSidecar, mode: .cleaned, format: .srt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(pauseInsertRes, maxEndMs: 13_000)
    #expect(pauseInsertRes.cues.count >= 2)
    #expect(pauseInsertRes.cues[0].endMs <= 1_000)
    let nextCue = try #require(
      pauseInsertRes.cues.first { $0.lines.joined(separator: " ").contains("Next step:") })
    #expect(nextCue.startMs >= 9_500)
  }

  @Test("WebVTT escapes literal --> and SRT neutralizes arrows (#5044)")
  func webvttAndSrtArrowEscaping() throws {
    let arrowRaw = "Run A --> B now."
    let arrowAttempt = UUID()
    let arrowTranscript = Transcript(
      text: arrowRaw, language: "en", importedFileName: "arrow.wav", processedText: arrowRaw,
      importAttemptID: arrowAttempt)
    let arrowSidecar = makeSidecar(
      arrowRaw, attemptID: arrowAttempt, endMs: 2_000,
      [
        span(0..<arrowRaw.utf16.count, 0, 1_500)
      ])
    let vttArrowRes = try SubtitleExporter.exportImport(
      arrowTranscript, sidecar: arrowSidecar, mode: .original, format: .vtt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(vttArrowRes, maxEndMs: 2_000, requireVTT: true)
    #expect(vttArrowRes.text.contains("Run A --&gt; B now."))
    #expect(!vttArrowRes.text.contains("- ->"))

    let srtArrowRes = try SubtitleExporter.exportImport(
      arrowTranscript, sidecar: arrowSidecar, mode: .original, format: .srt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(srtArrowRes, maxEndMs: 2_000)
    #expect(srtArrowRes.text.contains("- ->"))
  }

  @Test(
    "Overlapping measured word bounds preserve spoken times when another speaker starts (#5044)")
  func overlappingMeasuredWordsPreserveTimingOnSpeakerChange() throws {
    let spkARaw = "Wait quick"
    let spkBRaw = "Interrupt"
    let raw = "\(spkARaw)\n\(spkBRaw)"
    let attemptID = UUID()
    let turns = [
      Turn(id: "t-a", speakerId: "mic:alice", startMs: 0, endMs: 1_500, originalTextRange: 0..<10),
      Turn(
        id: "t-b", speakerId: "sys:bob", startMs: 1_000, endMs: 1_400,
        originalTextRange: 11..<raw.utf16.count),
    ]
    let sidecar = makeSidecar(
      raw, attemptID: attemptID, endMs: 1_600,
      [
        span(0..<4, 0, 1_500, trackID: 0),
        span(5..<10, 950, 985, trackID: 0),
        span(11..<raw.utf16.count, 1_000, 1_400, trackID: 1),
      ])
    let transcript = Transcript(
      text: raw, language: "en",
      speakerNames: ["mic:alice": "Alice", "sys:bob": "Bob"],
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: attemptID)

    let vtt = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["t-a", "t-b"]), sidecar: sidecar,
      format: .vtt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(vtt, maxEndMs: 1_600, requireVTT: true)
    let quickCues = wordOccurrences("quick", in: vtt)
    #expect(quickCues.isEmpty == false)
    for cue in quickCues {
      #expect(cue.startMs <= 985)
      #expect(cue.endMs <= 1_000)
    }
  }

  @Test(
    "Moved gap marker in cleaned turn aligns across full spans or fails closed when untimed (#5044)"
  )
  func movedGapMarkerPreservesTrueTiming() throws {
    let p0 = MeetingTrackPiece(
      text: "Alpha.", startMs: 0, endMs: 2_000, words: [],
      segments: [ASRSegmentTiming(range: 0..<6, startMs: 0, endMs: 2_000)],
      isSegmentLevel: true)
    let gapPiece = MeetingTrackPiece(
      text: "[Could not transcribe 0:02 to 1:00]", startMs: 2_000, endMs: 60_000, words: [],
      isSegmentLevel: true, isSpeech: false)
    let p1 = MeetingTrackPiece(
      text: "Omega.", startMs: 60_000, endMs: 62_000, words: [],
      segments: [ASRSegmentTiming(range: 0..<6, startMs: 60_000, endMs: 62_000)],
      isSegmentLevel: true)
    let composed = MeetingTranscriptComposer.compose(
      tracks: [
        MeetingTrackInput(kind: .callSound, pieces: [p0, gapPiece, p1], speakerSegments: [])
      ],
      hidesEcho: false)
    let movedCleaned = "Alpha. Omega. [Could not transcribe 0:02 to 1:00]"
    let attemptA = UUID()
    let sidecarSpanned = try #require(composed.timingSidecar).withAttemptID(attemptA)
    let turnsA = composed.turns.map {
      Turn(
        id: $0.id, speakerId: $0.speakerId, startMs: $0.startMs, endMs: $0.endMs,
        originalTextRange: $0.originalTextRange, processedText: movedCleaned, wasPolished: true)
    }
    let transcriptA = Transcript(
      text: composed.text, polishedText: movedCleaned, language: "en",
      speakerNames: composed.speakerNames, turns: turnsA, meetingID: UUID(),
      meetingTranscriptAttemptID: attemptA)
    let res = try SubtitleExporter.exportMeeting(
      transcriptA, visibleTurnIDs: Set(turnsA.map(\.id)), sidecar: sidecarSpanned,
      format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(res, maxEndMs: 62_000)
    let alphaCues = wordOccurrences("Alpha", in: res)
    let omegaCues = wordOccurrences("Omega", in: res)
    #expect(alphaCues.isEmpty == false)
    #expect(omegaCues.isEmpty == false)
    for cue in alphaCues { #expect(cue.endMs <= 2_000) }
    for cue in omegaCues { #expect(cue.startMs >= 60_000) }

    // Without span coverage on each piece, moved gap marker must fail closed instead of mapping Omega to 0:00.
    let attemptB = UUID()
    let untimedSidecar = TranscriptTimingSidecar(
      attemptID: attemptB, textSHA256: sidecarSpanned.textSHA256, mediaEndMs: 62_000,
      spans: [], gaps: sidecarSpanned.gaps)
    let transcriptB = Transcript(
      text: composed.text, polishedText: movedCleaned, language: "en",
      speakerNames: composed.speakerNames, turns: turnsA, meetingID: UUID(),
      meetingTranscriptAttemptID: attemptB)
    if case .success = SubtitleExporter.exportMeeting(
      transcriptB, visibleTurnIDs: Set(turnsA.map(\.id)), sidecar: untimedSidecar,
      format: .srt, includeSpeakerNames: false)
    {
      Issue.record("Expected moved gap marker without per-piece spans to refuse export")
    }

    // Even when both sides of a kept marker stay non-empty, migrating a word across the gap must
    // preserve its true sidecar timestamp (>= 60_000 ms) rather than binding to the 0:00 slot.
    let p1Two = MeetingTrackPiece(
      text: "Beta Gamma.", startMs: 60_000, endMs: 62_000,
      words: [
        ASRWordTiming(word: "Beta", range: 0..<4, startMs: 60_000, endMs: 61_000),
        ASRWordTiming(word: "Gamma.", range: 5..<11, startMs: 61_000, endMs: 62_000),
      ],
      isSegmentLevel: false)
    let twoComposed = MeetingTranscriptComposer.compose(
      tracks: [
        MeetingTrackInput(kind: .callSound, pieces: [p0, gapPiece, p1Two], speakerSegments: [])
      ],
      hidesEcho: false)
    let twoCleaned = "Alpha. Beta [Could not transcribe 0:02 to 1:00] Gamma."
    let attemptC = UUID()
    let twoSidecar = try #require(twoComposed.timingSidecar).withAttemptID(attemptC)
    let twoTurns = twoComposed.turns.map {
      Turn(
        id: $0.id, speakerId: $0.speakerId, startMs: $0.startMs, endMs: $0.endMs,
        originalTextRange: $0.originalTextRange, processedText: twoCleaned, wasPolished: true)
    }
    let twoTranscript = Transcript(
      text: twoComposed.text, polishedText: twoCleaned, language: "en",
      speakerNames: twoComposed.speakerNames, turns: twoTurns, meetingID: UUID(),
      meetingTranscriptAttemptID: attemptC)
    let twoRes = try SubtitleExporter.exportMeeting(
      twoTranscript, visibleTurnIDs: Set(twoTurns.map(\.id)), sidecar: twoSidecar,
      format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(twoRes, maxEndMs: 62_000)
    for cue in wordOccurrences("Beta", in: twoRes) { #expect(cue.startMs >= 60_000) }
  }

  @Test("Speaker prefix stays uniform across English and CJK cues for the same speaker (#5044)")
  func speakerPrefixConsistentAcrossCjkAndLatin() throws {
    let enText = "Hello everyone"
    let jaText = "会議を始めましょうか"
    let otherText = "Sounds good"
    let raw = "\(enText)\n\(jaText)\n\(otherText)"
    let attemptID = UUID()
    let jaStart = enText.utf16.count + 1
    let otherStart = jaStart + jaText.utf16.count + 1
    let turns = [
      Turn(
        id: "t0", speakerId: "mic:you", startMs: 0, endMs: 1_000,
        originalTextRange: 0..<enText.utf16.count),
      Turn(
        id: "t1", speakerId: "mic:you", startMs: 1_100, endMs: 2_500,
        originalTextRange: jaStart..<(jaStart + jaText.utf16.count)),
      Turn(
        id: "t2", speakerId: "call:other", startMs: 2_600, endMs: 3_500,
        originalTextRange: otherStart..<raw.utf16.count),
    ]
    let sidecar = makeSidecar(
      raw, attemptID: attemptID, endMs: 3_600,
      [
        span(0..<enText.utf16.count, 0, 1_000, provenance: .segment),
        span(jaStart..<(jaStart + jaText.utf16.count), 1_100, 2_500, provenance: .segment),
        span(otherStart..<raw.utf16.count, 2_600, 3_500, provenance: .segment, trackID: 1),
      ])
    let transcript = Transcript(
      text: raw, language: "ja",
      speakerNames: ["mic:you": "Speaker 1", "call:other": "Speaker 2"],
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: attemptID)
    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["t0", "t1", "t2"]), sidecar: sidecar,
      format: .vtt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(res, maxEndMs: 3_600, requireVTT: true)
    let helloCue = try #require(res.cues.first { $0.lines.contains { $0.contains("Hello") } })
    let jaCue = try #require(res.cues.first { $0.lines.contains { $0.contains("会議") } })
    let enPrefix = helloCue.lines.first.flatMap { line in
      line.firstIndex(of: ":").map { String(line[...$0]) }
    }
    let jaPrefix = jaCue.lines.first.flatMap { line in
      line.firstIndex(of: ":").map { String(line[...$0]) }
    }
    #expect(enPrefix != nil)
    #expect(enPrefix == jaPrefix)
    #expect(enPrefix == "Speak… 1:")
  }

  @Test(
    "Speaker word order stays strictly reading-order when an overlap boundary cuts near a late word (#5044)"
  )
  func overlapBoundaryPreservesSpeakerWordOrder() throws {
    let raw = "First second third.\nInterrupt"
    let attemptID = UUID()
    let turns = [
      Turn(id: "t-a", speakerId: "mic:a", startMs: 0, endMs: 1_500, originalTextRange: 0..<19),
      Turn(
        id: "t-b", speakerId: "sys:b", startMs: 1_000, endMs: 1_400,
        originalTextRange: 20..<raw.utf16.count),
    ]
    let sidecar = makeSidecar(
      raw, attemptID: attemptID, endMs: 1_600,
      [
        span(0..<5, 0, 400, trackID: 0),
        span(6..<12, 950, 1_400, trackID: 0),
        span(13..<19, 960, 990, trackID: 0),
        span(20..<raw.utf16.count, 1_000, 1_400, trackID: 1),
      ])
    let transcript = Transcript(
      text: raw, language: "en",
      speakerNames: ["mic:a": "Alice", "sys:b": "Bob"],
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: attemptID)
    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["t-a", "t-b"]), sidecar: sidecar,
      format: .vtt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(res, maxEndMs: 1_600, requireVTT: true)
    let aliceLines = res.cues.flatMap(\.lines).filter {
      $0.contains("Alice:") || $0.contains("First") || $0.contains("second") || $0.contains("third")
    }
    let joinedAlice = aliceLines.joined(separator: " ")
    #expect(joinedAlice.contains("First third.") == false)
    let firstIdx = try #require(joinedAlice.range(of: "First")?.lowerBound)
    let secondIdx = try #require(joinedAlice.range(of: "second")?.lowerBound)
    let thirdIdx = try #require(joinedAlice.range(of: "third.")?.lowerBound)
    #expect(firstIdx < secondIdx)
    #expect(secondIdx < thirdIdx)
  }

  @Test(
    "Gap-removed eligibility sweep handles 2,000+ ordered and multi-word spans and rejects an uncovered word (#5044)"
  )
  func gapRemovedEligibilityHandlesLargeAndNestedSpans() throws {
    let words = (0..<2_000).map { "w\($0)" }
    let joined = words.joined(separator: " ")
    let p0 = MeetingTrackPiece(
      text: joined, startMs: 0, endMs: 20_000, words: [],
      segments: [ASRSegmentTiming(range: 0..<joined.utf16.count, startMs: 0, endMs: 20_000)],
      isSegmentLevel: true)
    let gapPiece = MeetingTrackPiece(
      text: "[Could not transcribe 0:20 to 0:30]", startMs: 20_000, endMs: 30_000, words: [],
      isSegmentLevel: true, isSpeech: false)
    let p1 = MeetingTrackPiece(
      text: "Tail", startMs: 30_000, endMs: 31_000, words: [],
      segments: [ASRSegmentTiming(range: 0..<4, startMs: 30_000, endMs: 31_000)],
      isSegmentLevel: true)
    let composed = MeetingTranscriptComposer.compose(
      tracks: [
        MeetingTrackInput(kind: .callSound, pieces: [p0, gapPiece, p1], speakerSegments: [])
      ],
      hidesEcho: false)
    let prefix3End = "w0 w1 w2".utf16.count
    var wordSpans: [TranscriptTimingSidecar.Span] = [
      span(0..<prefix3End, 0, 30, provenance: .segment, trackID: 1)
    ]
    var offset = prefix3End + 1
    for i in 3..<words.count {
      let end = offset + words[i].utf16.count
      wordSpans.append(span(offset..<end, i * 10, i * 10 + 9, trackID: 1))
      offset = end + 1
    }
    let tailStart = (composed.text as NSString).range(of: "Tail").location
    wordSpans.append(span(tailStart..<(tailStart + 4), 30_000, 31_000, trackID: 1))
    let attemptID = UUID()
    let sidecar = TranscriptTimingSidecar(
      attemptID: attemptID, textSHA256: try #require(composed.timingSidecar).textSHA256,
      mediaEndMs: 31_000, spans: wordSpans, gaps: composed.timingSidecar?.gaps)
    let stripped = "\(joined) Tail"
    let turns = composed.turns.map {
      Turn(
        id: $0.id, speakerId: $0.speakerId, startMs: $0.startMs, endMs: $0.endMs,
        originalTextRange: $0.originalTextRange, processedText: stripped, wasPolished: true)
    }
    let transcript = Transcript(
      text: composed.text, polishedText: stripped, language: "en",
      speakerNames: composed.speakerNames, turns: turns, meetingID: UUID(),
      meetingTranscriptAttemptID: attemptID)
    #expect(
      SubtitleExporter.meetingCapabilities(
        transcript, visibleTurnIDs: Set(turns.map(\.id)), sidecar: sidecar
      ) != .unavailable)
    let incompleteSidecar = TranscriptTimingSidecar(
      attemptID: attemptID, textSHA256: sidecar.textSHA256,
      mediaEndMs: 31_000, spans: Array(wordSpans.dropLast()), gaps: sidecar.gaps)
    #expect(
      SubtitleExporter.meetingCapabilities(
        transcript, visibleTurnIDs: Set(turns.map(\.id)), sidecar: incompleteSidecar
      ) == .unavailable)
  }

  @Test("Measured long word preserves its real endMs without Parakeet pause truncation (#5044)")
  func measuredLongWordPreservesEndTimeWithoutTruncation() throws {
    let raw = "Unconstitutional today."
    let attempt = UUID()
    let transcript = Transcript(
      text: raw, language: "en", importedFileName: "measured.wav", processedText: raw,
      importAttemptID: attempt)
    let sidecar = makeSidecar(
      raw, attemptID: attempt, endMs: 2_500,
      [
        span(0..<16, 0, 1_500),
        span(17..<raw.utf16.count, 1_500, 2_000),
      ])
    let res = try SubtitleExporter.exportImport(
      transcript, sidecar: sidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(res, maxEndMs: 2_500)
    let longCue = try #require(wordOccurrences("Unconstitutional", in: res).first)
    #expect(longCue.endMs >= 1_500)

    let pRaw = "Extraordinary today."
    let pAttempt = UUID()
    let pResult = ASRResult(
      text: pRaw, language: "en", duration: 2.0, processingTime: 0.1, backendType: .parakeet,
      wordTimings: [
        ASRWordTiming(word: "Extraordinary", range: 0..<13, startMs: 0, endMs: 1_100),
        ASRWordTiming(word: "today.", range: 14..<20, startMs: 1_150, endMs: 1_600),
      ])
    let pSidecar = try #require(TranscriptTimingSidecar.build(from: pResult, attemptID: pAttempt))
    #expect(pSidecar.spans.first?.endEstimatedFromNextOnset == nil)
    let pTranscript = Transcript(
      text: pRaw, language: "en", importedFileName: "measured-parakeet.wav",
      importAttemptID: pAttempt)
    let pRes = try SubtitleExporter.exportImport(
      pTranscript, sidecar: pSidecar, mode: .original, format: .srt, includeSpeakerNames: false
    ).get()
    let measuredCue = try #require(wordOccurrences("Extraordinary", in: pRes).first)
    #expect(measuredCue.endMs >= 1_100)

    // Multi-subword word whose final subword was estimated from next onset clamps from 900 -> 1200 ms.
    let subwordRaw = "Internationalization today."
    let subwordAttempt = UUID()
    let subwordResult = ASRResult(
      text: subwordRaw, language: "en", duration: 3.5, processingTime: 0.1, backendType: .parakeet,
      wordTimings: [
        ASRWordTiming(
          word: "Internationalization", range: 0..<20, startMs: 0, endMs: 2_800,
          endEstimatedFromNextOnset: true, estimatedEndAnchorStartMs: 900),
        ASRWordTiming(word: "today.", range: 21..<27, startMs: 2_800, endMs: 3_200),
      ])
    let subwordSidecar = try #require(
      TranscriptTimingSidecar.build(
        from: subwordResult, attemptID: subwordAttempt, mediaEndMs: 3_500))
    let subwordTranscript = Transcript(
      text: subwordRaw, language: "en", importedFileName: "multi-subword.wav",
      processedText: subwordRaw, importAttemptID: subwordAttempt)
    for mode in [SubtitleTextMode.original, .cleaned] {
      let exported = try SubtitleExporter.exportImport(
        subwordTranscript, sidecar: subwordSidecar, mode: mode, format: .srt,
        includeSpeakerNames: false
      ).get()
      assertHardInvariants(exported, maxEndMs: 3_500)
      let firstCue = try #require(wordOccurrences("Internationalization", in: exported).first)
      #expect(firstCue.startMs == 0)
      #expect(firstCue.endMs == 1_200)
      #expect(exported.cues.count == 2)
    }
  }

  @Test(
    "Short isolated captions extend toward 1s without crossing next cue, gap, or media end (#5044)")
  func shortIsolatedCuesExtendIntoAvailableSilenceSafely() throws {
    func exportWord(
      _ endMs: Int, secondStartMs: Int? = nil, gap: TranscriptTimingSidecar.Gap? = nil,
      mediaEndMs: Int
    ) throws -> SubtitleExportResult {
      let attempt = UUID()
      let raw =
        secondStartMs != nil
        ? "Yes. Next." : (gap != nil ? "Yes. [Could not transcribe 0:01 to 0:02] Later." : "Yes.")
      var spans = [span(0..<4, 1_000, endMs)]
      var turns: [Turn]? = nil
      if secondStartMs != nil, let s = secondStartMs {
        spans.append(span(5..<10, s, s + 1_000))
      }
      if let gap {
        let laterStart = raw.utf16.count - 6
        spans.append(span(laterStart..<raw.utf16.count, gap.endMs! + 100, gap.endMs! + 1_100))
        turns = [
          Turn(
            id: "m0", speakerId: "mic:you", startMs: 1_000, endMs: gap.endMs! + 1_100,
            originalTextRange: 0..<raw.utf16.count)
        ]
      }
      let sidecar = TranscriptTimingSidecar(
        attemptID: attempt, textSHA256: MeetingDocumentHash.sha256(raw),
        mediaEndMs: mediaEndMs, spans: spans, gaps: gap.map { [$0] })
      let res: SubtitleExportResult
      if let turns {
        let transcript = Transcript(
          text: raw, language: "en", speakerNames: ["mic:you": "You"], turns: turns,
          meetingID: UUID(), meetingTranscriptAttemptID: attempt)
        res = try SubtitleExporter.exportMeeting(
          transcript, visibleTurnIDs: Set(["m0"]), sidecar: sidecar, format: .srt,
          includeSpeakerNames: false
        ).get()
      } else {
        let transcript = Transcript(
          text: raw, language: "en", importedFileName: "short.wav",
          processedText: raw, importAttemptID: attempt)
        res = try SubtitleExporter.exportImport(
          transcript, sidecar: sidecar, mode: .original, format: .srt,
          includeSpeakerNames: false
        ).get()
      }
      assertHardInvariants(res, maxEndMs: mediaEndMs)
      return res
    }

    let isolated = try exportWord(1_080, mediaEndMs: 5_000)
    try #require(isolated.cues.count == 1)
    #expect(isolated.cues[0].startMs == 1_000 && isolated.cues[0].endMs == 2_000)

    let cappedByNext = try exportWord(1_080, secondStartMs: 1_750, mediaEndMs: 5_000)
    try #require(cappedByNext.cues.count == 2)
    #expect(cappedByNext.cues[0].endMs == 1_750)
    #expect(cappedByNext.cues[1].startMs == 1_750)

    let gapRange = "Yes. ".utf16.count..<"Yes. [Could not transcribe 0:01 to 0:02]".utf16.count
    let cappedByGap = try exportWord(
      1_080,
      gap: TranscriptTimingSidecar.Gap(
        utf16Start: gapRange.lowerBound, utf16End: gapRange.upperBound, startMs: 1_500, endMs: 2_200
      ),
      mediaEndMs: 5_000)
    try #require(cappedByGap.cues.isEmpty == false)
    #expect(cappedByGap.cues[0].endMs == 1_500)

    let cappedByMedia = try exportWord(1_080, mediaEndMs: 1_500)
    try #require(cappedByMedia.cues.count == 1)
    #expect(cappedByMedia.cues[0].endMs == 1_500)
  }

  @Test(
    "Cleaned meeting turn with stripped gap marker refuses words inserted into gap while allowing safe edits (#5044)"
  )
  func strippedGapMarkerGapInsertionCheck() throws {
    let gSec0 = MeetingTrackPiece(
      text: "Hello world.", startMs: 0, endMs: 1_000, words: [],
      segments: [
        ASRSegmentTiming(range: 0..<"Hello world.".utf16.count, startMs: 0, endMs: 1_000)
      ],
      isSegmentLevel: true)
    let gMissing = MeetingTrackPiece(
      text: "[Could not transcribe 0:01 to 0:09]", startMs: 1_000, endMs: 9_000, words: [],
      isSegmentLevel: true, isSpeech: false)
    let gSec1 = MeetingTrackPiece(
      text: "Back now.", startMs: 9_000, endMs: 10_000, words: [],
      segments: [
        ASRSegmentTiming(range: 0..<"Back now.".utf16.count, startMs: 9_000, endMs: 10_000)
      ],
      isSegmentLevel: true)
    let gapComposed = MeetingTranscriptComposer.compose(
      tracks: [
        MeetingTrackInput(
          kind: .callSound, pieces: [gSec0, gMissing, gSec1], speakerSegments: [])
      ],
      hidesEcho: false)
    let gapAttempt = UUID()
    let gapSidecar = try #require(gapComposed.timingSidecar).withAttemptID(gapAttempt)
    let insertedInGapTurns = gapComposed.turns.map { turn in
      Turn(
        id: turn.id, speakerId: turn.speakerId, startMs: turn.startMs, endMs: turn.endMs,
        originalTextRange: turn.originalTextRange,
        processedText: "Hello world. Added inside gap! Back now.", wasPolished: true)
    }
    let insertedInGapTranscript = Transcript(
      text: gapComposed.text, polishedText: "Hello world. Added inside gap! Back now.",
      language: "en", speakerNames: gapComposed.speakerNames, turns: insertedInGapTurns,
      meetingID: UUID(), meetingTranscriptAttemptID: gapAttempt)
    #expect(
      SubtitleExporter.meetingCapabilities(
        insertedInGapTranscript, visibleTurnIDs: Set(insertedInGapTurns.map(\.id)),
        sidecar: gapSidecar
      ) == .unavailable)
    if case .success = SubtitleExporter.exportMeeting(
      insertedInGapTranscript, visibleTurnIDs: Set(insertedInGapTurns.map(\.id)),
      sidecar: gapSidecar, format: .srt, includeSpeakerNames: false)
    {
      Issue.record("Expected cleaned words added inside a failed transcription gap to fail closed")
    }

    let safeCleanedTurns = gapComposed.turns.map { turn in
      Turn(
        id: turn.id, speakerId: turn.speakerId, startMs: turn.startMs, endMs: turn.endMs,
        originalTextRange: turn.originalTextRange,
        processedText: "Hello, world! Back now.", wasPolished: true)
    }
    let safeCleanedTranscript = Transcript(
      text: gapComposed.text, polishedText: "Hello, world! Back now.",
      language: "en", speakerNames: gapComposed.speakerNames, turns: safeCleanedTurns,
      meetingID: UUID(), meetingTranscriptAttemptID: gapAttempt)
    let safeCleanedRes = try SubtitleExporter.exportMeeting(
      safeCleanedTranscript, visibleTurnIDs: Set(safeCleanedTurns.map(\.id)),
      sidecar: gapSidecar, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(safeCleanedRes, maxEndMs: 10_000)
    #expect(!safeCleanedRes.cues.contains { $0.startMs < 9_000 && $0.endMs > 1_000 })
  }

  @Test("Short sub-600ms gap forces mandatory break even when cleaned text strips marker (#5044)")
  func shortGapMandatoryCaptionBreak() throws {
    let sgSec0 = MeetingTrackPiece(
      text: "Hello.", startMs: 0, endMs: 1_000, words: [],
      segments: [ASRSegmentTiming(range: 0..<6, startMs: 0, endMs: 1_000)],
      isSegmentLevel: true)
    let sgGap = MeetingTrackPiece(
      text: "[Could not transcribe 0:01 to 0:01]", startMs: 1_000, endMs: 1_300, words: [],
      isSegmentLevel: true, isSpeech: false)
    let sgSec1 = MeetingTrackPiece(
      text: "Back.", startMs: 1_300, endMs: 2_000, words: [],
      segments: [ASRSegmentTiming(range: 0..<5, startMs: 1_300, endMs: 2_000)],
      isSegmentLevel: true)
    let shortGapComposed = MeetingTranscriptComposer.compose(
      tracks: [
        MeetingTrackInput(kind: .callSound, pieces: [sgSec0, sgGap, sgSec1], speakerSegments: [])
      ],
      hidesEcho: false)
    let sgAttempt = UUID()
    let sgSidecar = try #require(shortGapComposed.timingSidecar).withAttemptID(sgAttempt)
    let sgTurns = shortGapComposed.turns.map { turn in
      Turn(
        id: turn.id, speakerId: turn.speakerId, startMs: turn.startMs, endMs: turn.endMs,
        originalTextRange: turn.originalTextRange, processedText: "Hello. Back.", wasPolished: true)
    }
    let sgTranscript = Transcript(
      text: shortGapComposed.text, polishedText: "Hello. Back.", language: "en",
      speakerNames: shortGapComposed.speakerNames, turns: sgTurns, meetingID: UUID(),
      meetingTranscriptAttemptID: sgAttempt)
    let sgRes = try SubtitleExporter.exportMeeting(
      sgTranscript, visibleTurnIDs: Set(sgTurns.map(\.id)), sidecar: sgSidecar, format: .srt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(sgRes, maxEndMs: 2_000)
    #expect(sgRes.cues.count == 2)
    #expect(sgRes.cues[0].endMs <= 1_000)
    #expect(sgRes.cues[1].startMs >= 1_300)
  }

  @Test("Brief interjection inside multi-word overlap never pulls or drops later words (#5044)")
  func briefInterjectionPreservesWordOrder() throws {
    let probeARaw = "Alpha Bravo Charlie\nYeah"
    let probeAAttempt = UUID()
    let probeATurns = [
      Turn(id: "pa0", speakerId: "mic:you", startMs: 0, endMs: 900, originalTextRange: 0..<19),
      Turn(
        id: "pa1", speakerId: "sys:guest", startMs: 0, endMs: 650,
        originalTextRange: 20..<probeARaw.utf16.count),
    ]
    let probeASpans = [
      span(0..<5, 0, 300),
      span(6..<11, 300, 600),
      span(12..<19, 600, 900),
      span(20..<24, 0, 650, trackID: 1),
    ]
    let probeATranscript = Transcript(
      text: probeARaw, speakerNames: ["mic:you": "You", "sys:guest": "Sam"], turns: probeATurns,
      meetingID: UUID(), meetingTranscriptAttemptID: probeAAttempt)
    let probeASidecar = makeSidecar(probeARaw, attemptID: probeAAttempt, endMs: 1_000, probeASpans)
    let probeARes = try SubtitleExporter.exportMeeting(
      probeATranscript, visibleTurnIDs: Set(["pa0", "pa1"]), sidecar: probeASidecar, format: .srt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(probeARes, maxEndMs: 1_000)
    let charlieCuesA = wordOccurrences("Charlie", in: probeARes)
    #expect(charlieCuesA.count == 1)
    #expect((charlieCuesA.first?.startMs ?? -1) >= 600)
    #expect(wordOccurrences("Alpha", in: probeARes).count == 1)
    #expect(wordOccurrences("Bravo", in: probeARes).count == 1)

    // Probe B: "Alpha Bravo Charlie" [0..900) overlapped by "Yeah" [0..200) and "Ok" [650..900)
    // inside `emitTimeAlignedOverlapBucket` (multiple phrases inside one overlap bucket).
    let probeBRaw = "Alpha Bravo Charlie\nYeah\nOk"
    let probeBAttempt = UUID()
    let probeBTurns = [
      Turn(id: "pb0", speakerId: "mic:you", startMs: 0, endMs: 900, originalTextRange: 0..<19),
      Turn(id: "pb1", speakerId: "sys:guest", startMs: 0, endMs: 200, originalTextRange: 20..<24),
      Turn(id: "pb2", speakerId: "sys:guest", startMs: 650, endMs: 900, originalTextRange: 25..<27),
    ]
    let probeBSpans = [
      span(0..<5, 0, 300),
      span(6..<11, 300, 600),
      span(12..<19, 600, 900),
      span(20..<24, 0, 200, trackID: 1),
      span(25..<27, 650, 900, trackID: 1),
    ]
    let probeBTranscript = Transcript(
      text: probeBRaw, speakerNames: ["mic:you": "You", "sys:guest": "Sam"], turns: probeBTurns,
      meetingID: UUID(), meetingTranscriptAttemptID: probeBAttempt)
    let probeBSidecar = makeSidecar(probeBRaw, attemptID: probeBAttempt, endMs: 1_000, probeBSpans)
    let probeBRes = try SubtitleExporter.exportMeeting(
      probeBTranscript, visibleTurnIDs: Set(["pb0", "pb1", "pb2"]), sidecar: probeBSidecar,
      format: .srt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(probeBRes, maxEndMs: 1_000)
    let charlieCuesB = wordOccurrences("Charlie", in: probeBRes)
    #expect(charlieCuesB.count == 1)
    #expect((charlieCuesB.first?.startMs ?? -1) >= 600)
    let alphaCuesB = wordOccurrences("Alpha", in: probeBRes)
    #expect(alphaCuesB.first?.startMs == 0)
    #expect(alphaCuesB.last?.endMs == 300)
    #expect(alphaCuesB.reduce(0) { $0 + ($1.endMs - $1.startMs) } == 300)
    let bravoCuesB = wordOccurrences("Bravo", in: probeBRes)
    #expect(bravoCuesB.count == 1)
    #expect((bravoCuesB.first?.startMs ?? -1) >= 300)
  }

  @Test(
    "Unspaced Japanese fragments across 800ms pause keep independent timestamps during overlap (#5044)"
  )
  func unspacedJapaneseOverlapPausePreserved() throws {
    let jpPauseRaw = "最初です。次です。\n了解"
    let jpPauseAttempt = UUID()
    let jpFrag1 = "最初です。".utf16.count
    let jpFrag2 = "次です。".utf16.count
    let jpTurn1End = jpFrag1 + jpFrag2
    let jpPauseTurns = [
      Turn(
        id: "jp0", speakerId: "mic:you", startMs: 0, endMs: 1_800, originalTextRange: 0..<jpTurn1End
      ),
      Turn(
        id: "jp1", speakerId: "sys:guest", startMs: 500, endMs: 1_000,
        originalTextRange: (jpTurn1End + 1)..<jpPauseRaw.utf16.count),
    ]
    let jpPauseSpans = [
      span(0..<jpFrag1, 0, 400, provenance: .segment),
      span(jpFrag1..<jpTurn1End, 1_200, 1_800, provenance: .segment),
      span(jpTurn1End + 1..<jpPauseRaw.utf16.count, 500, 1_000, provenance: .segment, trackID: 1),
    ]
    let jpPauseTranscript = Transcript(
      text: jpPauseRaw, language: "ja",
      speakerNames: ["mic:you": "You", "sys:guest": "Sam"],
      turns: jpPauseTurns, meetingID: UUID(), meetingTranscriptAttemptID: jpPauseAttempt)
    let jpPauseSidecar = makeSidecar(
      jpPauseRaw, attemptID: jpPauseAttempt, endMs: 2_000, jpPauseSpans)
    let jpPauseRes = try SubtitleExporter.exportMeeting(
      jpPauseTranscript, visibleTurnIDs: Set(["jp0", "jp1"]), sidecar: jpPauseSidecar,
      format: .srt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(jpPauseRes, maxEndMs: 2_000)
    let secondFragCues = jpPauseRes.cues.filter { $0.lines.joined().contains("次です。") }
    #expect(secondFragCues.count == 1)
    #expect((secondFragCues.first?.startMs ?? -1) >= 1_200)
    #expect(
      !jpPauseRes.cues.contains { $0.lines.joined().contains("最初です。次です。") && $0.startMs < 500 })

    // Overlapping second speaker during the first Japanese fragment must still keep the second
    // Japanese fragment after the 800 ms pause at its own >= 1200 ms timestamp.
    let jpOverlapRaw = "最初です。次です。\n了解"
    let jpOverlapAttempt = UUID()
    let jpOverlapTurns = [
      Turn(
        id: "jo0", speakerId: "mic:you", startMs: 0, endMs: 1_800, originalTextRange: 0..<jpTurn1End
      ),
      Turn(
        id: "jo1", speakerId: "sys:guest", startMs: 200, endMs: 1_000,
        originalTextRange: (jpTurn1End + 1)..<jpOverlapRaw.utf16.count),
    ]
    let jpOverlapSpans = [
      span(0..<jpFrag1, 0, 400, provenance: .segment),
      span(jpFrag1..<jpTurn1End, 1_200, 1_800, provenance: .segment),
      span(jpTurn1End + 1..<jpOverlapRaw.utf16.count, 200, 1_000, provenance: .segment, trackID: 1),
    ]
    let jpOverlapTranscript = Transcript(
      text: jpOverlapRaw, language: "ja",
      speakerNames: ["mic:you": "You", "sys:guest": "Sam"],
      turns: jpOverlapTurns, meetingID: UUID(), meetingTranscriptAttemptID: jpOverlapAttempt)
    let jpOverlapSidecar = makeSidecar(
      jpOverlapRaw, attemptID: jpOverlapAttempt, endMs: 2_000, jpOverlapSpans)
    let jpOverlapRes = try SubtitleExporter.exportMeeting(
      jpOverlapTranscript, visibleTurnIDs: Set(["jo0", "jo1"]), sidecar: jpOverlapSidecar,
      format: .srt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(jpOverlapRes, maxEndMs: 2_000)
    let secondOverlapCues = jpOverlapRes.cues.filter { $0.lines.joined().contains("次です。") }
    #expect(secondOverlapCues.count == 1)
    #expect((secondOverlapCues.first?.startMs ?? -1) >= 1_200)
  }

  @Test(
    "Both speaker marker requires two other labeled speakers before enabling attribution (#5044)")
  func bothSpeakerLabelQualification() throws {
    let onePlusBothRaw = "Solo speech here.\nShared overlap line."
    let onePlusBothAttempt = UUID()
    let bothRangeStart = "Solo speech here.\n".utf16.count
    let onePlusBothTurns = [
      Turn(
        id: "ob0", speakerId: "speaker_0", startMs: 0, endMs: 1_200,
        originalTextRange: 0..<("Solo speech here.".utf16.count)),
      Turn(
        id: "ob1", speakerId: TurnAssembler.bothSpeakersID, startMs: 1_500, endMs: 3_000,
        originalTextRange: bothRangeStart..<onePlusBothRaw.utf16.count),
    ]
    let onePlusBothTranscript = Transcript(
      text: onePlusBothRaw, importedFileName: "both-test.wav",
      speakerNames: ["speaker_0": "Alex"], turns: onePlusBothTurns,
      importAttemptID: onePlusBothAttempt)
    let onePlusBothCaps = SubtitleExporter.importCapabilities(
      onePlusBothTranscript, sidecar: nil, mode: .original)
    #expect(onePlusBothCaps.canExport)
    #expect(onePlusBothCaps.hasMultipleSpeakers == false)
    let onePlusBothRes = try SubtitleExporter.exportImport(
      onePlusBothTranscript, sidecar: nil, mode: .original, format: .srt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(onePlusBothRes, maxEndMs: 3_000)
    #expect(onePlusBothRes.hasMultipleSpeakers == false)
    #expect(onePlusBothRes.includesSpeakerNames == false)
    #expect(!onePlusBothRes.text.contains("Alex:"))
    #expect(!onePlusBothRes.text.contains("Both:"))

    let twoPlusBothRaw = "One line.\nTwo line.\nShared line."
    let twoPlusBothAttempt = UUID()
    let t2Start = "One line.\n".utf16.count
    let t3Start = "One line.\nTwo line.\n".utf16.count
    let twoPlusBothTurns = [
      Turn(id: "tb0", speakerId: "speaker_0", startMs: 0, endMs: 1_000, originalTextRange: 0..<9),
      Turn(
        id: "tb1", speakerId: "speaker_1", startMs: 1_200, endMs: 2_200,
        originalTextRange: t2Start..<(t3Start - 1)),
      Turn(
        id: "tb2", speakerId: TurnAssembler.bothSpeakersID, startMs: 2_500, endMs: 4_000,
        originalTextRange: t3Start..<twoPlusBothRaw.utf16.count),
    ]
    let twoPlusBothTranscript = Transcript(
      text: twoPlusBothRaw, importedFileName: "both-two.wav",
      speakerNames: ["speaker_0": "Alex", "speaker_1": "Sam"], turns: twoPlusBothTurns,
      importAttemptID: twoPlusBothAttempt)
    let twoPlusBothCaps = SubtitleExporter.importCapabilities(
      twoPlusBothTranscript, sidecar: nil, mode: .original)
    #expect(twoPlusBothCaps.canExport && twoPlusBothCaps.hasMultipleSpeakers)
    let twoPlusBothRes = try SubtitleExporter.exportImport(
      twoPlusBothTranscript, sidecar: nil, mode: .original, format: .srt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(twoPlusBothRes, maxEndMs: 4_000)
    #expect(twoPlusBothRes.text.contains("Alex:"))
    #expect(twoPlusBothRes.text.contains("Sam:"))
    #expect(twoPlusBothRes.text.contains("Both:"))
  }

  @Test(
    "Sustained crossing words remain visible past brief interruption for word and segment timings (#5044)"
  )
  func sustainedCrossingWordRemainsVisible() throws {
    let briefInterruptRaw = "First Second\nUh"
    let biAEnd = "First Second".utf16.count
    let biFirstEnd = "First".utf16.count
    let biSecondStart = "First ".utf16.count

    // Case 21a: `.word` timing without Parakeet pause clamping (`endGap = 250ms > 200ms`).
    let biWordAttempt = UUID()
    let biWordTurns = [
      Turn(
        id: "biw0", speakerId: "mic:you", startMs: 0, endMs: 1_600, originalTextRange: 0..<biAEnd),
      Turn(
        id: "biw1", speakerId: "sys:guest", startMs: 0, endMs: 500,
        originalTextRange: (biAEnd + 1)..<briefInterruptRaw.utf16.count),
    ]
    let biWordSpans = [
      span(0..<biFirstEnd, 0, 1_050),
      span(biSecondStart..<biAEnd, 1_300, 1_600),
      span(biAEnd + 1..<briefInterruptRaw.utf16.count, 0, 500, trackID: 1),
    ]
    let biWordTranscript = Transcript(
      text: briefInterruptRaw,
      speakerNames: ["mic:you": "Alex", "sys:guest": "Sam"],
      turns: biWordTurns, meetingID: UUID(), meetingTranscriptAttemptID: biWordAttempt)
    let biWordSidecar = makeSidecar(
      briefInterruptRaw, attemptID: biWordAttempt, endMs: 1_700, biWordSpans)
    let biWordRes = try SubtitleExporter.exportMeeting(
      biWordTranscript, visibleTurnIDs: Set(["biw0", "biw1"]), sidecar: biWordSidecar, format: .vtt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(biWordRes, maxEndMs: 1_700)
    let firstWordCues = biWordRes.cues.filter { $0.lines.contains(where: { $0.contains("First") }) }
    #expect(!firstWordCues.isEmpty)
    #expect(firstWordCues.first?.startMs == 0)
    #expect(firstWordCues.last?.endMs == 1_050)
    #expect(firstWordCues.reduce(0) { $0 + ($1.endMs - $1.startMs) } == 1_050)
    let secondWordCues = biWordRes.cues.filter {
      $0.lines.contains(where: { $0.contains("Second") })
    }
    #expect(secondWordCues.count == 1)
    #expect(secondWordCues.first?.startMs == 1_300)
    #expect(secondWordCues.first?.endMs == 1_700)

    // Case 21b: `.segment` provenance (`[0, 1050)` + `[1200, 1500)` overlapped by `[0, 500)`).
    let briefInterruptAttempt = UUID()
    let biTurns = [
      Turn(
        id: "bi0", speakerId: "mic:you", startMs: 0, endMs: 1_500, originalTextRange: 0..<biAEnd),
      Turn(
        id: "bi1", speakerId: "sys:guest", startMs: 0, endMs: 500,
        originalTextRange: (biAEnd + 1)..<briefInterruptRaw.utf16.count),
    ]
    let biSpans = [
      span(0..<biFirstEnd, 0, 1_050, provenance: .segment),
      span(biSecondStart..<biAEnd, 1_200, 1_500, provenance: .segment),
      span(biAEnd + 1..<briefInterruptRaw.utf16.count, 0, 500, provenance: .segment, trackID: 1),
    ]
    let biTranscript = Transcript(
      text: briefInterruptRaw,
      speakerNames: ["mic:you": "Alex", "sys:guest": "Sam"],
      turns: biTurns, meetingID: UUID(), meetingTranscriptAttemptID: briefInterruptAttempt)
    let biSidecar = makeSidecar(
      briefInterruptRaw, attemptID: briefInterruptAttempt, endMs: 1_600, biSpans)
    let biRes = try SubtitleExporter.exportMeeting(
      biTranscript, visibleTurnIDs: Set(["bi0", "bi1"]), sidecar: biSidecar, format: .vtt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(biRes, maxEndMs: 1_600)
    let firstCues = biRes.cues.filter { $0.lines.contains(where: { $0.contains("First") }) }
    #expect(!firstCues.isEmpty)
    #expect(firstCues.first?.startMs == 0)
    #expect(firstCues.last?.endMs == 1_050)
    let firstTotalMs = firstCues.reduce(0) { $0 + ($1.endMs - $1.startMs) }
    #expect(firstTotalMs == 1_050)
    let secondCues = biRes.cues.filter { $0.lines.contains(where: { $0.contains("Second") }) }
    #expect(secondCues.count == 1)
    #expect(secondCues.first?.startMs == 1_200)
    #expect(secondCues.first?.endMs == 1_600)
  }

  @Test("Held word remains visible continuously across multi-phrase overlap cues (#5044)")
  func heldWordContinuityAcrossOverlapPhrases() throws {
    let heldWordsAlice = "Yeeeees"
    let heldBobWords = [
      "This", "reply", "definitely", "wraps", "across", "several", "subtitle", "cues",
      "while", "Alice", "holds", "her", "long", "word", "continuously.",
    ]
    let heldBobText = heldBobWords.joined(separator: " ")
    let heldRaw = "\(heldWordsAlice)\n\(heldBobText)"
    let heldAttempt = UUID()
    let heldAliceEnd = heldWordsAlice.utf16.count
    let heldTurns = [
      Turn(
        id: "ha0", speakerId: "sys:alice", startMs: 0, endMs: 2_500,
        originalTextRange: 0..<heldAliceEnd),
      Turn(
        id: "hb0", speakerId: "mic:bob", startMs: 0, endMs: 3_000,
        originalTextRange: (heldAliceEnd + 1)..<heldRaw.utf16.count),
    ]
    var heldSpans = [
      span(0..<heldAliceEnd, 0, 2_500, provenance: .segment, trackID: 1)
    ]
    var bobCursor = heldAliceEnd + 1
    let bobStep = 3_000 / heldBobWords.count
    for (idx, word) in heldBobWords.enumerated() {
      let startU16 = bobCursor
      let endU16 = startU16 + word.utf16.count
      heldSpans.append(
        span(
          startU16..<endU16, idx * bobStep,
          (idx == heldBobWords.count - 1) ? 3_000 : (idx + 1) * bobStep))
      bobCursor = endU16 + 1
    }
    let heldTranscript = Transcript(
      text: heldRaw,
      speakerNames: ["sys:alice": "Alice", "mic:bob": "Bob"],
      turns: heldTurns, meetingID: UUID(), meetingTranscriptAttemptID: heldAttempt)
    let heldSidecar = makeSidecar(heldRaw, attemptID: heldAttempt, endMs: 3_100, heldSpans)
    let heldRes = try SubtitleExporter.exportMeeting(
      heldTranscript, visibleTurnIDs: Set(["ha0", "hb0"]), sidecar: heldSidecar, format: .vtt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(heldRes, maxEndMs: 3_100)
    let aliceHeldCues = heldRes.cues.filter { $0.lines.joined().contains("Yeeeees") }
    #expect(aliceHeldCues.count >= 2)
    #expect(aliceHeldCues.first?.startMs == 0)
    #expect(aliceHeldCues.last?.endMs == 2_500)
    #expect(aliceHeldCues.reduce(0) { $0 + ($1.endMs - $1.startMs) } == 2_500)
    for k in 1..<aliceHeldCues.count {
      #expect(aliceHeldCues[k].startMs == aliceHeldCues[k - 1].endMs)
    }
    let bobHeldCues = heldRes.cues.filter { $0.lines.joined().contains("Bob:") }
    #expect(bobHeldCues.count >= 3)

    // Multi-word held word case ("Oh [0, 100) yeeeees [100, 2500)" vs Bob wrapping across [0, 2500)):
    let mwAliceText = "Oh yeeeees"
    let mwBobWords = [
      "Another", "detailed", "response", "definitely", "splitting", "across", "several",
      "sequential", "subtitle", "cues", "while", "Alice", "holds", "hers.",
    ]
    let mwBobText = mwBobWords.joined(separator: " ")
    let mwRaw = "\(mwAliceText)\n\(mwBobText)"
    let mwAttempt = UUID()
    let mwAliceEnd = mwAliceText.utf16.count
    let mwTurns = [
      Turn(
        id: "mwa0", speakerId: "sys:alice", startMs: 0, endMs: 2_500,
        originalTextRange: 0..<mwAliceEnd),
      Turn(
        id: "mwb0", speakerId: "mic:bob", startMs: 0, endMs: 2_500,
        originalTextRange: (mwAliceEnd + 1)..<mwRaw.utf16.count),
    ]
    var mwSpans = [
      span(0..<2, 0, 100, trackID: 1),
      span(3..<mwAliceEnd, 100, 2_500, provenance: .segment, trackID: 1),
    ]
    var mwCursor = mwAliceEnd + 1
    let mwStep = 2_500 / mwBobWords.count
    for (idx, word) in mwBobWords.enumerated() {
      let startU16 = mwCursor
      let endU16 = startU16 + word.utf16.count
      mwSpans.append(
        span(
          startU16..<endU16, idx * mwStep,
          (idx == mwBobWords.count - 1) ? 2_500 : (idx + 1) * mwStep))
      mwCursor = endU16 + 1
    }
    let mwTranscript = Transcript(
      text: mwRaw, speakerNames: ["sys:alice": "Alice", "mic:bob": "Bob"], turns: mwTurns,
      meetingID: UUID(), meetingTranscriptAttemptID: mwAttempt)
    let mwSidecar = makeSidecar(mwRaw, attemptID: mwAttempt, endMs: 2_600, mwSpans)
    let mwRes = try SubtitleExporter.exportMeeting(
      mwTranscript, visibleTurnIDs: Set(["mwa0", "mwb0"]), sidecar: mwSidecar, format: .vtt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(mwRes, maxEndMs: 2_600)
    let mwYeeCues = mwRes.cues.filter { $0.lines.joined().contains("yeeeees") }
    #expect(mwYeeCues.count >= 2)
    #expect(mwYeeCues.last?.endMs == 2_500)
    let mwOhCues = wordOccurrences("Oh", in: mwRes)
    #expect(mwOhCues.allSatisfy { $0.endMs <= 1_050 })
  }

  @Test(
    "Punctuation edits inside unspaced Japanese segments keep cleaned timing while full rewrites refuse (#5044)"
  )
  func unspacedJapanesePunctuationRefinement() throws {
    let jpPunctRaw = "最初です。次です。"
    let jpPunctCleaned = "最初です！次です。"
    let jpPunctAttempt = UUID()
    let jpSingleSegSidecar = makeSidecar(
      jpPunctRaw, attemptID: jpPunctAttempt, endMs: 2_000,
      [
        span(0..<jpPunctRaw.utf16.count, 0, 2_000, provenance: .segment)
      ])
    let jpPunctTranscript = Transcript(
      text: jpPunctRaw, polishedText: jpPunctCleaned, language: "ja",
      importedFileName: "jp-punct.wav", processedText: jpPunctCleaned,
      importAttemptID: jpPunctAttempt)
    let jpPunctCaps = SubtitleExporter.importCapabilities(
      jpPunctTranscript, sidecar: jpSingleSegSidecar, mode: .cleaned)
    #expect(jpPunctCaps.canExport)
    let jpPunctRes = try SubtitleExporter.exportImport(
      jpPunctTranscript, sidecar: jpSingleSegSidecar, mode: .cleaned, format: .vtt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(jpPunctRes, maxEndMs: 2_000)
    let jpPunctJoined = jpPunctRes.cues.flatMap(\.lines).joined()
    #expect(jpPunctJoined.contains("最初です！"))
    #expect(jpPunctJoined.contains("次です。"))

    let jpSplitPos = "最初です。".utf16.count
    let jpTwoSegSidecar = makeSidecar(
      jpPunctRaw, attemptID: jpPunctAttempt, endMs: 4_000,
      [
        span(0..<jpSplitPos, 0, 1_000, provenance: .segment),
        span(jpSplitPos..<jpPunctRaw.utf16.count, 1_000, 4_000, provenance: .segment),
      ])
    let jpTwoSegRes = try SubtitleExporter.exportImport(
      jpPunctTranscript, sidecar: jpTwoSegSidecar, mode: .cleaned, format: .vtt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(jpTwoSegRes, maxEndMs: 4_000)
    let jpSeg1Cue = try #require(
      jpTwoSegRes.cues.first { $0.lines.joined().contains("最初です！") })
    let jpSeg2Cue = try #require(
      jpTwoSegRes.cues.first { $0.lines.joined().contains("次です。") })
    #expect(jpSeg1Cue.endMs <= 1_000)
    #expect(jpSeg2Cue.startMs >= 1_000)
    #expect(jpSeg2Cue.endMs == 4_000)

    let jpRewrittenTranscript = Transcript(
      text: jpPunctRaw, polishedText: "全く関係のない別の文章に書き換えました。", language: "ja",
      importedFileName: "jp-rewrite.wav", processedText: "全く関係のない別の文章に書き換えました。",
      importAttemptID: jpPunctAttempt)
    #expect(
      !SubtitleExporter.importCapabilities(
        jpRewrittenTranscript, sidecar: jpSingleSegSidecar, mode: .cleaned
      ).canExport)
  }

  @Test("Long Latin and CJK speaker names compact cleanly so label and words fit on line 1 (#5044)")
  func longSpeakerNameCompaction() throws {
    let longName = "Dr. Bartholomew Cornelius Alexander Montgomery-Fitzwilliam Third"
    let longRaw = "Hello\nHi"
    let longAttempt = UUID()
    let longTurns = [
      Turn(id: "ln0", speakerId: "mic:you", startMs: 0, endMs: 1_000, originalTextRange: 0..<5),
      Turn(
        id: "ln1", speakerId: "sys:guest", startMs: 1_200, endMs: 2_000, originalTextRange: 6..<8),
    ]
    let longSpans = [
      span(0..<5, 0, 1_000),
      span(6..<8, 1_200, 2_000, trackID: 1),
    ]
    let longTranscript = Transcript(
      text: longRaw,
      speakerNames: ["mic:you": longName, "sys:guest": "Sam"],
      turns: longTurns, meetingID: UUID(), meetingTranscriptAttemptID: longAttempt)
    let longSidecar = makeSidecar(longRaw, attemptID: longAttempt, endMs: 2_000, longSpans)
    let longRes = try SubtitleExporter.exportMeeting(
      longTranscript, visibleTurnIDs: Set(["ln0", "ln1"]), sidecar: longSidecar, format: .vtt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(longRes, maxEndMs: 2_000)
    let helloCues = longRes.cues.filter { $0.lines.joined().contains("Hello") }
    #expect(helloCues.count == 1)
    let helloCue = try #require(helloCues.first)
    #expect(helloCue.startMs == 0)
    #expect(helloCue.endMs == 1_000)
    #expect(helloCue.lines.first?.contains("…: ") == true)
    #expect(helloCue.lines.first?.contains("Hello") == true)

    let cjkLongName = String(repeating: "あ", count: 30)
    let cjkLongRaw = "こんにちは世界\nはい"
    let cjkLongTurn1End = "こんにちは世界".utf16.count
    let cjkLongTurns = [
      Turn(
        id: "cln0", speakerId: "mic:you", startMs: 0, endMs: 1_500,
        originalTextRange: 0..<cjkLongTurn1End),
      Turn(
        id: "cln1", speakerId: "sys:guest", startMs: 1_600, endMs: 2_000,
        originalTextRange: (cjkLongTurn1End + 1)..<cjkLongRaw.utf16.count),
    ]
    let cjkLongSpans = [
      span(0..<cjkLongTurn1End, 0, 1_500, provenance: .segment),
      span(
        cjkLongTurn1End + 1..<cjkLongRaw.utf16.count, 1_600, 2_000, provenance: .segment, trackID: 1
      ),
    ]
    let cjkLongTranscript = Transcript(
      text: cjkLongRaw, language: "ja",
      speakerNames: ["mic:you": cjkLongName, "sys:guest": "Ken"],
      turns: cjkLongTurns, meetingID: UUID(), meetingTranscriptAttemptID: longAttempt)
    let cjkLongSidecar = makeSidecar(cjkLongRaw, attemptID: longAttempt, endMs: 2_000, cjkLongSpans)
    let cjkLongRes = try SubtitleExporter.exportMeeting(
      cjkLongTranscript, visibleTurnIDs: Set(["cln0", "cln1"]), sidecar: cjkLongSidecar,
      format: .vtt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(cjkLongRes, maxEndMs: 2_000)
    let cjkHelloCue = try #require(
      cjkLongRes.cues.first { $0.lines.joined().contains("こんにちは世界") })
    #expect(cjkHelloCue.startMs == 0)
    #expect(cjkHelloCue.endMs == 1_500)
    #expect(cjkHelloCue.lines.first?.contains("…: ") == true)
  }

  @Test(
    "Whitespace-count diffs and multi-byte case expansions preserve neighboring word offsets (#5044)"
  )
  func whitespaceAndCaseExpansionAlignment() throws {
    let wsAttempt = UUID()
    let wsRaw = "HELLO   WORLD"
    let wsCleaned = "Hello World"
    let wsSidecar = makeSidecar(
      wsRaw, attemptID: wsAttempt, endMs: 6_500,
      [
        span(0..<5, 0, 1_000),
        span(8..<13, 5_000, 6_000),
      ])
    let wsTranscript = Transcript(
      text: wsRaw, polishedText: wsCleaned, language: "en",
      importedFileName: "ws-diff.wav", processedText: wsCleaned, importAttemptID: wsAttempt)
    let wsRes = try SubtitleExporter.exportImport(
      wsTranscript, sidecar: wsSidecar, mode: .cleaned, format: .vtt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(wsRes, maxEndMs: 6_500)
    let wsHelloCue = try #require(wsRes.cues.first { $0.lines.joined().contains("Hello") })
    let wsWorldCue = try #require(wsRes.cues.first { $0.lines.joined().contains("World") })
    #expect(wsHelloCue.startMs == 0)
    #expect(wsHelloCue.endMs == 1_000)
    #expect(wsWorldCue.startMs == 5_000)
    #expect(wsWorldCue.endMs == 6_000)

    let caseAttempt = UUID()
    let caseRaw = "STRASSE   HAUS"
    let caseCleaned = "straße Haus"
    let caseSidecar = makeSidecar(
      caseRaw, attemptID: caseAttempt, endMs: 6_500,
      [
        span(0..<7, 0, 1_000),
        span(10..<14, 5_000, 6_000),
      ])
    let caseTranscript = Transcript(
      text: caseRaw, polishedText: caseCleaned, language: "de",
      importedFileName: "case-diff.wav", processedText: caseCleaned, importAttemptID: caseAttempt)
    let caseRes = try SubtitleExporter.exportImport(
      caseTranscript, sidecar: caseSidecar, mode: .cleaned, format: .vtt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(caseRes, maxEndMs: 6_500)
    let strasseCue = try #require(caseRes.cues.first { $0.lines.joined().contains("straße") })
    let hausCue = try #require(caseRes.cues.first { $0.lines.joined().contains("Haus") })
    #expect(strasseCue.startMs == 0)
    #expect(strasseCue.endMs <= 1_000)
    #expect(hausCue.startMs == 5_000)
    #expect(hausCue.endMs == 6_000)
  }

  @Test(
    "Large ~8,805 UTF-16-unit unspaced Japanese transcript keeps cleaned export enabled (#5044)")
  func largeUnspacedJapaneseCleanedAlignment() throws {
    let jpUnitSentence = "今日はとても良い天気です。"  // 13 UTF-16 units
    let jpEditedUnit = "今日はとても良い天気です！"
    var jpLargeRawParts: [String] = []
    var jpLargeSingleParts: [String] = []
    var jpLargeScatteredParts: [String] = []
    var jpLargeSpans: [TranscriptTimingSidecar.Span] = []
    var jpLargeCursor = 0
    let jpLargeSentenceCount = 677  // 677 * 13 = 8,801; + 2 + 2 = 8,805
    for idx in 0..<jpLargeSentenceCount {
      let sStart = jpLargeCursor
      jpLargeRawParts.append(jpUnitSentence)
      jpLargeSingleParts.append(idx == 10 ? jpEditedUnit : jpUnitSentence)
      jpLargeScatteredParts.append(
        (idx == 5 || idx == 350 || idx == jpLargeSentenceCount - 6)
          ? jpEditedUnit : jpUnitSentence)
      let sEnd = sStart + jpUnitSentence.utf16.count
      jpLargeSpans.append(
        span(sStart..<sEnd, idx * 1_000, idx * 1_000 + 800, provenance: .segment))
      jpLargeCursor = sEnd
      if idx == 200 || idx == 450 {
        jpLargeRawParts.append("  ")
        jpLargeSingleParts.append("  ")
        jpLargeScatteredParts.append("  ")
        jpLargeCursor += 2
      }
    }
    let jpLargeRaw = jpLargeRawParts.joined()
    let jpLargeSingleClean = jpLargeSingleParts.joined()
    let jpLargeScatteredClean = jpLargeScatteredParts.joined()
    #expect(jpLargeRaw.utf16.count == 8_805)
    let jpLargeAttempt = UUID()
    let jpLargeMediaEnd = jpLargeSentenceCount * 1_000
    let jpLargeSidecar = makeSidecar(
      jpLargeRaw, attemptID: jpLargeAttempt, endMs: jpLargeMediaEnd, jpLargeSpans)

    let jpLargeSingleTranscript = Transcript(
      text: jpLargeRaw, polishedText: jpLargeSingleClean, language: "ja",
      importedFileName: "jp-large-single.wav", processedText: jpLargeSingleClean,
      importAttemptID: jpLargeAttempt)
    #expect(
      SubtitleExporter.importCapabilities(
        jpLargeSingleTranscript, sidecar: jpLargeSidecar, mode: .cleaned
      ).canExport)
    let jpLargeSingleRes = try SubtitleExporter.exportImport(
      jpLargeSingleTranscript, sidecar: jpLargeSidecar, mode: .cleaned, format: .vtt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(jpLargeSingleRes, maxEndMs: jpLargeMediaEnd)
    #expect(jpLargeSingleRes.cues.flatMap(\.lines).joined().contains(jpEditedUnit))

    let jpLargeScatteredTranscript = Transcript(
      text: jpLargeRaw, polishedText: jpLargeScatteredClean, language: "ja",
      importedFileName: "jp-large-scattered.wav", processedText: jpLargeScatteredClean,
      importAttemptID: jpLargeAttempt)
    #expect(
      SubtitleExporter.importCapabilities(
        jpLargeScatteredTranscript, sidecar: jpLargeSidecar, mode: .cleaned
      ).canExport)
    let jpLargeScatteredRes = try SubtitleExporter.exportImport(
      jpLargeScatteredTranscript, sidecar: jpLargeSidecar, mode: .cleaned, format: .vtt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(jpLargeScatteredRes, maxEndMs: jpLargeMediaEnd)
    let editedScatteredCues = jpLargeScatteredRes.cues.filter {
      $0.lines.joined().contains(jpEditedUnit)
    }
    #expect(editedScatteredCues.count == 3)
  }

  @Test(
    "Tight final spans fit without truncating speech, impossible spans fail closed, and capability errors report typed reasons (#5044)"
  )
  func tightFinalSpanAndTypedCapabilityReasons() throws {
    let longURLRaw = "https://example.com/" + String(repeating: "segment/", count: 16) + "final"
    let tightFitAttempt = UUID()
    let tightFitSidecar = makeSidecar(
      longURLRaw, attemptID: tightFitAttempt, endMs: 1_000,
      [
        span(0..<longURLRaw.utf16.count, 990, 1_000)
      ])
    let tightFitTranscript = Transcript(
      text: longURLRaw, polishedText: longURLRaw, language: "en",
      importedFileName: "tight-url.wav", processedText: longURLRaw, importAttemptID: tightFitAttempt
    )
    let tightFitRes = try SubtitleExporter.exportImport(
      tightFitTranscript, sidecar: tightFitSidecar, mode: .original, format: .vtt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(tightFitRes, maxEndMs: 1_000)
    #expect(tightFitRes.cues.flatMap(\.lines).joined().contains("final"))

    let impossibleFitAttempt = UUID()
    let impossibleFitSidecar = makeSidecar(
      longURLRaw, attemptID: impossibleFitAttempt, endMs: 1_000,
      [
        span(0..<longURLRaw.utf16.count, 999, 1_000)
      ])
    let impossibleFitTranscript = Transcript(
      text: longURLRaw, polishedText: longURLRaw, language: "en",
      importedFileName: "impossible-url.wav", processedText: longURLRaw,
      importAttemptID: impossibleFitAttempt)
    let impossibleFitResult = SubtitleExporter.exportImport(
      impossibleFitTranscript, sidecar: impossibleFitSidecar, mode: .original, format: .vtt,
      includeSpeakerNames: false)
    #expect(impossibleFitResult == .failure(.missingOrInvalidTiming))

    let dictationRow = Transcript(text: "Dictation")
    #expect(
      SubtitleExporter.importCapabilitiesResult(dictationRow, sidecar: nil, mode: .original)
        == .failure(.ineligibleTranscript))
    #expect(
      SubtitleExporter.importCapabilitiesResult(
        tightFitTranscript, sidecar: nil, mode: .original) == .failure(.missingOrInvalidTiming))
    let rewriteAttempt = UUID()
    let rewriteTranscript = Transcript(
      text: "Hello world.", polishedText: "Completely unrelated rewrite.", language: "en",
      importedFileName: "rewrite.wav", processedText: "Completely unrelated rewrite.",
      importAttemptID: rewriteAttempt)
    let rewriteSidecar = makeSidecar(
      "Hello world.", attemptID: rewriteAttempt, endMs: 1_000,
      [
        span(0..<12, 0, 1_000)
      ])
    #expect(
      SubtitleExporter.importCapabilitiesResult(
        rewriteTranscript, sidecar: rewriteSidecar, mode: .cleaned)
        == .failure(.cleanedTimingUnavailable))
    let untimedMeeting = Transcript(
      text: "Turn one",
      turns: [
        Turn(
          id: "u1", speakerId: "mic:you", startMs: nil, endMs: nil,
          originalTextRange: 0..<8)
      ],
      meetingID: UUID(), meetingTranscriptAttemptID: UUID())
    #expect(
      SubtitleExporter.meetingCapabilitiesResult(
        untimedMeeting, visibleTurnIDs: ["u1"], sidecar: nil)
        == .failure(.missingOrInvalidTiming))
  }

  @Test("MeetingGapMarker rejects overflowing and out-of-range clocks without trapping (#5044)")
  func outOfRangeGapClocksRejectedSafely() {
    let weirdRaw = """
      Valid speech before.
      [Could not transcribe 999999999999999999:00 to 999999999999999999:59]
      [Could not transcribe 153722867280912:59 to 153722867280913:59]
      [Could not transcribe 9223372036854775:00 to 9223372036854775:10]
      [Could not transcribe 0:99 to 1:05]
      [Could not transcribe from 256204778801521:00]
      [Could not transcribe 0:05 to 0:12]
      Valid speech after.
      """
    let parsed = MeetingGapMarker.parseMarkers(in: weirdRaw)
    #expect(parsed.count == 1)
    if let only = parsed.first, case .bounded(let startMs, let endMs, _) = only {
      #expect(startMs == 5_000)
      #expect(endMs == 12_000)
    } else {
      Issue.record("Expected only the valid 0:05..0:12 marker to parse")
    }

    let cleanedStart = weirdRaw.utf16.count - "Valid speech after.".utf16.count
    let attempt = UUID()
    let row = Transcript(
      text: weirdRaw,
      turns: [
        Turn(
          id: "t1", speakerId: "mic:you", startMs: 0, endMs: 15_000,
          originalTextRange: 0..<weirdRaw.utf16.count)
      ],
      meetingID: UUID(),
      meetingTranscriptAttemptID: attempt)
    let sidecar = makeSidecar(
      weirdRaw, attemptID: attempt, endMs: 16_000,
      [
        span(0..<"Valid speech before.".utf16.count, 0, 4_500),
        span(cleanedStart..<weirdRaw.utf16.count, 12_500, 15_000, trackID: 1),
      ])
    #expect(
      SubtitleExporter.meetingCapabilitiesResult(row, visibleTurnIDs: ["t1"], sidecar: sidecar)
        == .success(SubtitleCapabilities(canExport: true, hasMultipleSpeakers: false)))
    let exported = SubtitleExporter.exportMeeting(
      row, visibleTurnIDs: ["t1"], sidecar: sidecar, format: .srt, includeSpeakerNames: false)
    guard case .success(let result) = exported else {
      Issue.record("Expected exportMeeting to succeed despite untrusted out-of-range gap strings")
      return
    }
    assertHardInvariants(result, maxEndMs: 16_000)
  }

  @Test(
    "Overlapping cue splits keep every speaker label paired with speech and re-prefix continuations (#5044)"
  )
  func overlapSplitPreservesSpeakerLabels() throws {
    let attempt = UUID()
    let t0 = "Yes"
    let t1 = "Supercalifragilisticexpialidociousword"
    let raw = "\(t0) \(t1)"
    let row = Transcript(
      text: raw,
      speakerNames: ["call:alex": "Alex", "mic:you": "Elizabeth Alexandra Lee"],
      turns: [
        Turn(
          id: "u0", speakerId: "call:alex", startMs: 100, endMs: 1_800,
          originalTextRange: 0..<t0.utf16.count),
        Turn(
          id: "u1", speakerId: "mic:you", startMs: 100, endMs: 1_800,
          originalTextRange: (t0.utf16.count + 1)..<raw.utf16.count),
      ],
      meetingID: UUID(),
      meetingTranscriptAttemptID: attempt)
    let sidecar = makeSidecar(
      raw, attemptID: attempt, endMs: 3_000,
      [
        span(0..<t0.utf16.count, 100, 1_800, trackID: 1),
        span(t0.utf16.count + 1..<raw.utf16.count, 100, 1_800),
      ])

    let exported = SubtitleExporter.exportMeeting(
      row, visibleTurnIDs: ["u0", "u1"], sidecar: sidecar, format: .srt,
      includeSpeakerNames: true)
    guard case .success(let result) = exported else {
      Issue.record("Expected overlap export to succeed, got \(exported)")
      return
    }
    assertHardInvariants(result, maxEndMs: 3_000)
    #expect(result.cues.count == 2)
    #expect(result.cues[0].lines == ["Alex: Yes"])
    #expect(result.cues[1].lines.count == 2)
    #expect(result.cues[1].lines[0].hasPrefix("Elizabeth Alexandra Lee: "))
    #expect(!result.cues[1].lines[0].hasSuffix(":"))
    #expect(result.cues[1].lines.joined().contains("Supercalifragilisticexpialidociousword"))

    // Multi-cue overlap continuation for a 3+ line segment preserves attribution on every cue.
    let overflowingToken = String(repeating: "Longword", count: 12)
    let longRaw = "\(t0) \(overflowingToken)"
    let longRow = Transcript(
      text: longRaw,
      speakerNames: ["mic:you": "Alex", "call:other": "Elizabeth"],
      turns: [
        Turn(
          id: "m0", speakerId: "mic:you", startMs: 100, endMs: 4_000,
          originalTextRange: 0..<t0.utf16.count),
        Turn(
          id: "m1", speakerId: "call:other", startMs: 100, endMs: 4_000,
          originalTextRange: (t0.utf16.count + 1)..<longRaw.utf16.count),
      ],
      meetingID: UUID(),
      meetingTranscriptAttemptID: attempt)
    let longSidecar = makeSidecar(
      longRaw, attemptID: attempt, endMs: 5_000,
      [
        span(0..<t0.utf16.count, 100, 4_000, provenance: .segment),
        span(
          t0.utf16.count + 1..<longRaw.utf16.count, 100, 4_000, provenance: .segment, trackID: 1),
      ])
    let longExport = SubtitleExporter.exportMeeting(
      longRow, visibleTurnIDs: ["m0", "m1"], sidecar: longSidecar, format: .srt,
      includeSpeakerNames: true)
    guard case .success(let longResult) = longExport else {
      Issue.record("Expected multi-cue overlap export to succeed, got \(longExport)")
      return
    }
    assertHardInvariants(longResult, maxEndMs: 5_000)
    #expect(longResult.cues.count >= 2)
    #expect(longResult.cues.contains { $0.lines.contains("Alex: Yes") })
    #expect(longResult.cues.filter { $0.lines.contains { $0.hasPrefix("Elizabeth: ") } }.count >= 2)
    for cue in longResult.cues {
      for line in cue.lines {
        #expect(!line.hasSuffix(":"))
      }
      let firstLineAttributed =
        cue.lines[0].hasPrefix("Alex: ") || cue.lines[0].hasPrefix("Elizabeth: ")
      #expect(firstLineAttributed)
      if cue.lines.count == 2 {
        let secondLineAttributed =
          cue.lines[1].hasPrefix("Alex: ") || cue.lines[1].hasPrefix("Elizabeth: ")
          || cue.lines[0].hasPrefix("Elizabeth: ")
        #expect(secondLineAttributed)
      }
    }
  }

  @Test(
    "Bounded alignment keeps unspaced Chinese tail punctuation edits after a 3.8s pause separated from 2,100+ pre-pause words (#5044)"
  )
  func boundedAlignmentPreservesPauseBeforeChineseTailPunctuationEdit() throws {
    let prePauseWords = (0..<2_120).map { "word\($0)" }
    let prePauseText = prePauseWords.joined(separator: " ")
    let chineseA = "今天天气真好"
    let chineseB = "我们现在去散步吧"
    let raw = "\(prePauseText) \(chineseA)\(chineseB)"
    let cleaned = "\(prePauseText). \(chineseA)，\(chineseB)！"

    var wordTimings: [ASRWordTiming] = []
    var cursorUTF16 = 0
    for (idx, word) in prePauseWords.enumerated() {
      let startMs = 100 + idx * 100
      let endMs = startMs + 80
      let endUTF16 = cursorUTF16 + word.utf16.count
      wordTimings.append(
        ASRWordTiming(word: word, range: cursorUTF16..<endUTF16, startMs: startMs, endMs: endMs))
      cursorUTF16 = endUTF16 + 1
    }
    let prePauseEndMs = 100 + (prePauseWords.count - 1) * 100 + 80
    let postPauseStartMs = prePauseEndMs + 3_800
    let chineseAEnd = cursorUTF16 + chineseA.utf16.count
    let chineseBEnd = chineseAEnd + chineseB.utf16.count
    wordTimings.append(
      ASRWordTiming(
        word: chineseA, range: cursorUTF16..<chineseAEnd,
        startMs: postPauseStartMs, endMs: postPauseStartMs + 1_200))
    wordTimings.append(
      ASRWordTiming(
        word: chineseB, range: chineseAEnd..<chineseBEnd,
        startMs: postPauseStartMs + 1_300, endMs: postPauseStartMs + 2_600))

    let attempt = UUID()
    let mediaEndMs = postPauseStartMs + 3_000
    let asr = ASRResult(
      text: raw, language: "zh", duration: Double(mediaEndMs) / 1000.0, processingTime: 0.1,
      backendType: .parakeet, wordTimings: wordTimings)
    let sidecar = try #require(
      TranscriptTimingSidecar.build(from: asr, attemptID: attempt, mediaEndMs: mediaEndMs))
    let transcript = Transcript(
      text: raw, language: "zh", importedFileName: "long-bilingual.wav",
      processedText: cleaned, importAttemptID: attempt)

    let result = try SubtitleExporter.exportImport(
      transcript, sidecar: sidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(result, maxEndMs: mediaEndMs)

    let preTailCue = try #require(
      result.cues.last { $0.lines.joined(separator: " ").contains("word2119") })
    let chineseCue = try #require(
      result.cues.first { $0.lines.joined(separator: " ").contains("散步") })
    #expect(preTailCue.endMs <= prePauseEndMs + 1_000)
    #expect(chineseCue.startMs >= postPauseStartMs - 100)
    #expect(chineseCue.startMs - preTailCue.endMs >= 2_700)
    #expect(!preTailCue.lines.joined(separator: " ").contains("今天"))
    #expect(!chineseCue.lines.joined(separator: " ").contains("word2119"))
  }

  @Test(
    "Crossing word in overlap interval starts on its spoken interval before the overlap ends (#5044)"
  )
  func crossingWordAppearsImmediatelyInStartInterval() throws {
    let t0 = "First crossing"
    let t1 = "Overlap"
    let raw = "\(t0)\n\(t1)"
    let attempt = UUID()
    let turns = [
      Turn(
        id: "c0", speakerId: "mic:you", startMs: 0, endMs: 1_500,
        originalTextRange: 0..<t0.utf16.count),
      Turn(
        id: "c1", speakerId: "call:other", startMs: 0, endMs: 800,
        originalTextRange: (t0.utf16.count + 1)..<raw.utf16.count),
    ]
    let spans = [
      span(0..<5, 0, 350),
      span(6..<14, 400, 1_500),
      span(t0.utf16.count + 1..<raw.utf16.count, 0, 800, trackID: 1),
    ]
    let transcript = Transcript(
      text: raw, speakerNames: ["mic:you": "Alex", "call:other": "Sam"], turns: turns,
      meetingID: UUID(), meetingTranscriptAttemptID: attempt)
    let sidecar = makeSidecar(raw, attemptID: attempt, endMs: 2_000, spans)

    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["c0", "c1"]), sidecar: sidecar, format: .srt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(res, maxEndMs: 2_000)

    let crossingCues = wordOccurrences("crossing", in: res)
    #expect(!crossingCues.isEmpty)
    #expect((crossingCues.first?.startMs ?? 2_000) < 800)
    #expect((crossingCues.last?.endMs ?? 0) >= 1_450)
  }

  @Test(
    "Truncated speaker prefixes stay distinguishable in Japanese CJK captions for numbered defaults and colliding names (#5044)"
  )
  func cjkTruncatedSpeakerLabelsStayDistinguishable() throws {
    let jp0 = "はい会議です"
    let jp1 = "すぐ準備します"
    let rawDefault = "\(jp0)\n\(jp1)"
    let attemptA = UUID()
    let turnsDefault = [
      Turn(
        id: "d0", speakerId: "mic:you", startMs: 0, endMs: 3_000,
        originalTextRange: 0..<jp0.utf16.count),
      Turn(
        id: "d1", speakerId: "call:other", startMs: 500, endMs: 3_500,
        originalTextRange: (jp0.utf16.count + 1)..<rawDefault.utf16.count),
    ]
    let spansDefault = [
      span(0..<jp0.utf16.count, 0, 3_000, provenance: .segment),
      span(
        jp0.utf16.count + 1..<rawDefault.utf16.count, 500, 3_500, provenance: .segment, trackID: 1),
    ]
    let transcriptDefault = Transcript(
      text: rawDefault, language: "ja",
      speakerNames: ["mic:you": "Speaker 1", "call:other": "Speaker 2"],
      turns: turnsDefault, meetingID: UUID(), meetingTranscriptAttemptID: attemptA)
    let sidecarDefault = makeSidecar(rawDefault, attemptID: attemptA, endMs: 4_000, spansDefault)

    let resDefault = try SubtitleExporter.exportMeeting(
      transcriptDefault, visibleTurnIDs: Set(["d0", "d1"]), sidecar: sidecarDefault,
      format: .srt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(resDefault, maxEndMs: 4_000)

    let overlapCue = try #require(
      resDefault.cues.first { cue in
        cue.lines.contains { $0.contains("会議") } && cue.lines.contains { $0.contains("準備") }
      })
    let overlapPrefixes = Set(
      overlapCue.lines.compactMap { line -> String? in
        guard let colon = line.firstIndex(of: ":") else { return nil }
        return String(line[...colon])
      })
    #expect(overlapPrefixes.count == 2)
    #expect(overlapCue.lines.allSatisfy { $0.count <= SubtitleExporter.maxCJKLineGraphemes })

    // Also verify two long names sharing an identical prefix collide-disambiguate cleanly.
    let attemptB = UUID()
    let transcriptLong = Transcript(
      text: rawDefault, language: "ja",
      speakerNames: ["mic:you": "Christopher Anderson", "call:other": "Christopher Ramirez"],
      turns: turnsDefault, meetingID: UUID(), meetingTranscriptAttemptID: attemptB)
    let sidecarLong = makeSidecar(rawDefault, attemptID: attemptB, endMs: 4_000, spansDefault)
    let resLong = try SubtitleExporter.exportMeeting(
      transcriptLong, visibleTurnIDs: Set(["d0", "d1"]), sidecar: sidecarLong,
      format: .srt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(resLong, maxEndMs: 4_000)
    let allLongPrefixes = Set(
      resLong.cues.flatMap(\.lines).compactMap { line -> String? in
        guard let colon = line.firstIndex(of: ":") else { return nil }
        return String(line[...colon])
      })
    #expect(allLongPrefixes.count == 2)
  }

  @Test(
    "Mixed CJK and English overlap cue never exceeds 20-grapheme CJK limit on combined cues (#5044)"
  )
  func overlapCombinedCJKAndEnglishCueRespectsLineLimits() throws {
    let zh = "今天天气很好我们等下一起去公园"
    let en = "That sounds good to me"
    let raw = "\(zh)\n\(en)"
    let attempt = UUID()
    let turns = [
      Turn(
        id: "m0", speakerId: "mic:you", startMs: 0, endMs: 3_000,
        originalTextRange: 0..<zh.utf16.count),
      Turn(
        id: "m1", speakerId: "call:other", startMs: 0, endMs: 3_000,
        originalTextRange: (zh.utf16.count + 1)..<raw.utf16.count),
    ]
    let spans = [
      span(0..<zh.utf16.count, 0, 3_000, provenance: .segment),
      span(zh.utf16.count + 1..<raw.utf16.count, 0, 3_000, provenance: .segment, trackID: 1),
    ]
    let transcript = Transcript(
      text: raw, language: "zh", speakerNames: ["mic:you": "Lin", "call:other": "Alex"],
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: attempt)
    let sidecar = makeSidecar(raw, attemptID: attempt, endMs: 3_500, spans)

    for includeSpeakers in [false, true] {
      let exported = try SubtitleExporter.exportMeeting(
        transcript, visibleTurnIDs: Set(["m0", "m1"]), sidecar: sidecar, format: .srt,
        includeSpeakerNames: includeSpeakers
      ).get()
      assertHardInvariants(exported, maxEndMs: 3_500)
      for cue in exported.cues {
        let joined = cue.lines.joined(separator: "\n")
        var cjkCount = 0
        var nonWSCount = 0
        for scalar in joined.unicodeScalars
        where !CharacterSet.whitespacesAndNewlines.contains(scalar) {
          nonWSCount += 1
          let v = scalar.value
          if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v)
            || (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v)
            || (0xAC00...0xD7AF).contains(v)
          {
            cjkCount += 1
          }
        }
        let limit =
          (nonWSCount > 0 && cjkCount * 2 >= nonWSCount)
          ? SubtitleExporter.maxCJKLineGraphemes : SubtitleExporter.maxLineGraphemes
        for line in cue.lines {
          #expect(line.count <= limit)
        }
      }
    }
  }

  @Test(
    "Short continuous overlap groups into readable WebVTT cues without cascading word splits (#5044)"
  )
  func cascadingCrossingWordBoundariesPreserveSustainedOverlapInWebVTT() throws {
    let aliceText = "First phrase"
    let bobText = "overlapping reply"
    let raw = "\(aliceText)\n\(bobText)"
    let bobBase = aliceText.utf16.count + 1
    let attempt = UUID()
    let turns = [
      Turn(
        id: "a0", speakerId: "mic:you", startMs: 0, endMs: 1_400,
        originalTextRange: 0..<aliceText.utf16.count),
      Turn(
        id: "b0", speakerId: "call:other", startMs: 450, endMs: 1_400,
        originalTextRange: bobBase..<raw.utf16.count),
    ]
    let spans = [
      span(0..<5, 0, 700),
      span(6..<12, 700, 1_400),
      span(bobBase..<bobBase + 11, 450, 1_000, trackID: 1),
      span(bobBase + 12..<bobBase + 17, 1_040, 1_400, trackID: 1),
    ]
    let transcript = Transcript(
      text: raw, language: "en",
      speakerNames: ["mic:you": "Alice", "call:other": "Bob"],
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: attempt)
    let sidecar = makeSidecar(raw, attemptID: attempt, endMs: 1_500, spans)

    let vtt = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["a0", "b0"]), sidecar: sidecar,
      format: .vtt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(vtt, maxEndMs: 1_500)
    #expect(vtt.text.hasPrefix("WEBVTT"))
    #expect(vtt.cues.count <= 3)
    for cue in vtt.cues {
      #expect(cue.endMs - cue.startMs >= 400)
    }

    let overlapCues = vtt.cues.filter {
      $0.startMs < 1_400 && $0.endMs > 450 && $0.lines.count == 2
    }
    #expect(overlapCues.isEmpty == false)
    let overlapText = overlapCues.flatMap(\.lines).joined(separator: " ")
    #expect(overlapText.contains("overlapping"))
    #expect(overlapText.contains("phrase"))
    #expect(overlapText.contains("reply"))
    #expect(overlapText.contains("Alice:"))
    #expect(overlapText.contains("Bob:"))
  }

  @Test(
    "Sustained word stays visible across interval before speaker's delayed primary restart (#5044)"
  )
  func sustainedWordStaysVisibleBeforeDelayedPrimaryRestart() throws {
    let aliceText = "First phrase"
    let bobText = "overlapping reply"
    let raw = "\(aliceText)\n\(bobText)"
    let bobBase = aliceText.utf16.count + 1
    let attempt = UUID()
    let turns = [
      Turn(
        id: "a0", speakerId: "mic:you", startMs: 0, endMs: 1_400,
        originalTextRange: 0..<aliceText.utf16.count),
      Turn(
        id: "b0", speakerId: "call:other", startMs: 450, endMs: 1_400,
        originalTextRange: bobBase..<raw.utf16.count),
    ]
    let spans = [
      span(0..<5, 0, 700),
      span(6..<12, 700, 1_400),
      span(bobBase..<bobBase + 11, 450, 1_200, trackID: 1),
      span(bobBase + 12..<bobBase + 17, 1_100, 1_400, trackID: 1),
    ]
    let transcript = Transcript(
      text: raw, language: "en",
      speakerNames: ["mic:you": "Alice", "call:other": "Bob"],
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: attempt)
    let sidecar = makeSidecar(raw, attemptID: attempt, endMs: 1_500, spans)

    let vtt = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["a0", "b0"]), sidecar: sidecar,
      format: .vtt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(vtt, maxEndMs: 1_500)

    let earlyOverlapCues = vtt.cues.filter { $0.startMs < 1_100 && $0.endMs > 700 }
    #expect(!earlyOverlapCues.isEmpty)
    #expect(earlyOverlapCues.flatMap(\.lines).joined(separator: " ").contains("overlapping"))
  }

  private func measureLongContinuousOverlapWebVTT() throws -> (
    result: SubtitleExportResult, maxEndMs: Int, elapsed: Duration
  ) {
    let wordCountPerSpeaker = 2_400
    var aliceText = ""
    var bobText = ""
    aliceText.reserveCapacity(wordCountPerSpeaker * 8)
    bobText.reserveCapacity(wordCountPerSpeaker * 8)
    var aliceSpans: [TranscriptTimingSidecar.Span] = []
    var bobSpansDraft: [(localStart: Int, localEnd: Int, startMs: Int, endMs: Int)] = []
    aliceSpans.reserveCapacity(wordCountPerSpeaker)
    bobSpansDraft.reserveCapacity(wordCountPerSpeaker)

    var aliceUtf16 = 0
    var bobUtf16 = 0
    for i in 0..<wordCountPerSpeaker {
      if i > 0 {
        aliceText.append(" ")
        aliceUtf16 += 1
        bobText.append(" ")
        bobUtf16 += 1
      }
      let aw = "a\(i)"
      let aLen = aw.utf16.count
      aliceText.append(aw)
      aliceSpans.append(
        span(aliceUtf16..<aliceUtf16 + aLen, i * 1_000, (i + 1) * 1_000))
      aliceUtf16 += aLen

      let bw = "b\(i)"
      let bLen = bw.utf16.count
      bobText.append(bw)
      bobSpansDraft.append((bobUtf16, bobUtf16 + bLen, i * 1_000 + 450, (i + 1) * 1_000 + 450))
      bobUtf16 += bLen
    }

    let raw = "\(aliceText)\n\(bobText)"
    let bobBase = aliceUtf16 + 1
    let bobSpans = bobSpansDraft.map {
      span(bobBase + $0.localStart..<bobBase + $0.localEnd, $0.startMs, $0.endMs, trackID: 1)
    }
    let attempt = UUID()
    let turns = [
      Turn(
        id: "a0", speakerId: "mic:you", startMs: 0, endMs: wordCountPerSpeaker * 1_000,
        originalTextRange: 0..<aliceUtf16),
      Turn(
        id: "b0", speakerId: "call:other", startMs: 450,
        endMs: wordCountPerSpeaker * 1_000 + 450, originalTextRange: bobBase..<raw.utf16.count),
    ]
    let transcript = Transcript(
      text: raw, language: "en",
      speakerNames: ["mic:you": "Alice", "call:other": "Bob"],
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: attempt)
    let maxEndMs = wordCountPerSpeaker * 1_000 + 1_000
    let sidecar = makeSidecar(raw, attemptID: attempt, endMs: maxEndMs, aliceSpans + bobSpans)

    var exportedResult: SubtitleExportResult?
    let elapsed = try ContinuousClock().measure {
      exportedResult = try SubtitleExporter.exportMeeting(
        transcript, visibleTurnIDs: Set(["a0", "b0"]), sidecar: sidecar,
        format: .vtt, includeSpeakerNames: true
      ).get()
    }
    return (try #require(exportedResult), maxEndMs, elapsed)
  }

  @Test(
    "Long 40-minute continuous overlapping speech preserves WebVTT invariants (#5044)"
  )
  func longContinuousOverlapExportsValidWebVTT() throws {
    let run = try measureLongContinuousOverlapWebVTT()
    assertHardInvariants(run.result, maxEndMs: run.maxEndMs)
    #expect(run.result.cues.isEmpty == false)
  }

  @Test(
    "Long 40-minute continuous overlapping speech exports in linear-log time in WebVTT (#5044)",
    .tags(.realBoundary), .realBoundaryRun
  )
  func longContinuousOverlapScalesLinearlyInWebVTT() throws {
    let run = try measureLongContinuousOverlapWebVTT()
    assertHardInvariants(run.result, maxEndMs: run.maxEndMs)
    #expect(run.result.cues.isEmpty == false)
    #expect(run.elapsed < .seconds(5))
  }

  @Test(
    "Untimed leading or trailing edge words preserve distant anchored word timestamps in Original export (#5044)"
  )
  func untimedEdgeWordPreservesLaterWordTimestampsAcrossSilence() throws {
    // 1. Leading untimed word when turn starts at first timed anchor.
    let leadingRaw = "Well hello world"
    let leadingAttempt = UUID()
    let leadingRow = Transcript(
      text: leadingRaw, language: "en",
      importedFileName: "leading-edge.wav", processedText: leadingRaw,
      turns: [
        Turn(
          id: "t0", speakerId: "", startMs: 1_000, endMs: 12_800,
          originalTextRange: 0..<leadingRaw.utf16.count)
      ],
      importAttemptID: leadingAttempt)
    let leadingSidecar = makeSidecar(
      leadingRaw, attemptID: leadingAttempt, endMs: 13_000,
      [
        span(5..<10, 1_000, 1_500),
        span(11..<16, 12_300, 12_800),
      ])

    for format in [SubtitleFormat.srt, .vtt] {
      let exported = try SubtitleExporter.exportImport(
        leadingRow, sidecar: leadingSidecar, mode: .original, format: format,
        includeSpeakerNames: false
      ).get()
      assertHardInvariants(exported, maxEndMs: 13_000)
      let worldCue = try #require(
        exported.cues.first { $0.lines.joined(separator: " ").contains("world") })
      #expect(worldCue.startMs >= 12_200)
      #expect(worldCue.endMs == 13_000)
    }

    // 2. Trailing untimed word when turn ends at last timed anchor.
    let trailingRaw = "hello world bye"
    let trailingAttempt = UUID()
    let trailingRow = Transcript(
      text: trailingRaw, language: "en",
      importedFileName: "trailing-edge.wav", processedText: trailingRaw,
      turns: [
        Turn(
          id: "t0", speakerId: "", startMs: 1_000, endMs: 12_800,
          originalTextRange: 0..<trailingRaw.utf16.count)
      ],
      importAttemptID: trailingAttempt)
    let trailingSidecar = makeSidecar(
      trailingRaw, attemptID: trailingAttempt, endMs: 13_000,
      [
        span(0..<5, 1_000, 1_500),
        span(6..<11, 12_300, 12_800),
      ])

    let exportedTrailing = try SubtitleExporter.exportImport(
      trailingRow, sidecar: trailingSidecar, mode: .original, format: .srt,
      includeSpeakerNames: false
    ).get()
    assertHardInvariants(exportedTrailing, maxEndMs: 13_000)
    let helloCue = try #require(
      exportedTrailing.cues.first { $0.lines.joined(separator: " ").contains("hello") })
    #expect(helloCue.startMs == 1_000)
    #expect(helloCue.endMs == 2_000)
  }

  @Test(
    "Cleaned mode falls back to turn bounds when edits expand beyond tight adjacent word anchors (#5044)"
  )
  func cleanedExpansionInsideTightAnchorsFallsBackToTurnBounds() throws {
    let raw = "Hi there"
    let cleaned = "Hello wonderful generous amazing friend right there"
    let attempt = UUID()
    let row = Transcript(
      text: raw, polishedText: cleaned, language: "en",
      importedFileName: "tight-anchors.wav", processedText: cleaned,
      turns: [
        Turn(
          id: "t0", speakerId: "", startMs: 0, endMs: 3_000,
          originalTextRange: 0..<raw.utf16.count, processedText: cleaned, wasPolished: true)
      ],
      importAttemptID: attempt)
    let sidecar = makeSidecar(
      raw, attemptID: attempt, endMs: 3_000,
      [
        span(0..<2, 100, 101),
        span(3..<8, 101, 102),
      ])

    let caps = try SubtitleExporter.importCapabilitiesResult(row, sidecar: sidecar, mode: .cleaned)
      .get()
    #expect(caps.canExport)

    let exported = try SubtitleExporter.exportImport(
      row, sidecar: sidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(exported, maxEndMs: 3_000)
    #expect(exported.text.contains("wonderful"))
  }

  @Test(
    "Meeting capabilities and export bound cue end times by timeline end while preserving post-gap speech beyond audio sample sum (#5044)"
  )
  func meetingExportAndCapabilitiesRespectSavedTranscriptDurationBound() throws {
    // 1. Timeline `mediaEndMs` (sidecar or explicit) clamps an overshooting final timestamp.
    let raw = "Recorded meeting sentence runs long."
    let attempt = UUID()
    let row = Transcript(
      text: raw, language: "en", duration: 5.0,
      turns: [
        Turn(
          id: "m0", speakerId: "mic:you", startMs: 4_000, endMs: 5_110,
          originalTextRange: 0..<raw.utf16.count)
      ],
      meetingID: UUID(), meetingTranscriptAttemptID: attempt)
    let nilBoundSidecar = makeSidecar(
      raw, attemptID: attempt, endMs: nil,
      [
        span(0..<raw.utf16.count, 4_000, 5_110)
      ])
    let boundedSidecar = nilBoundSidecar.clamped(toMediaEndMs: 5_000)
    #expect(boundedSidecar.validated(for: row) != nil)
    #expect(boundedSidecar.mediaEndMs == 5_000)

    for (sidecarCase, explicitBound) in [
      (boundedSidecar, nil as Int?), (nilBoundSidecar, 5_000 as Int?),
    ] {
      let caps = try SubtitleExporter.meetingCapabilitiesResult(
        row, visibleTurnIDs: Set(["m0"]), sidecar: sidecarCase, mediaEndMs: explicitBound
      ).get()
      #expect(caps.canExport)

      for format in [SubtitleFormat.vtt, .srt] {
        let exported = try SubtitleExporter.exportMeeting(
          row, visibleTurnIDs: Set(["m0"]), sidecar: sidecarCase, format: format,
          includeSpeakerNames: false, mediaEndMs: explicitBound
        ).get()
        assertHardInvariants(exported, maxEndMs: 5_000)
        let maxEnd = exported.cues.map(\.endMs).max() ?? 0
        #expect(maxEnd <= 5_000)
        #expect(maxEnd > 4_000)
      }
    }

    // 2. Mic-only meeting with missing middle gap: sample-sum `duration` (120s) is earlier than
    //    timeline end (124s); speech after the gap must still export cleanly without clipping.
    let postGapText = "Closing turn after audio gap."
    let gappedAttempt = UUID()
    let gappedRow = Transcript(
      text: postGapText, language: "en", duration: 120.0,
      turns: [
        Turn(
          id: "m0", speakerId: "mic:you", startMs: 121_000, endMs: 124_000,
          originalTextRange: 0..<postGapText.utf16.count)
      ],
      meetingID: UUID(), meetingTranscriptAttemptID: gappedAttempt)
    let gappedSidecar = makeSidecar(
      postGapText, attemptID: gappedAttempt, endMs: nil,
      [
        span(0..<postGapText.utf16.count, 121_000, 124_000)
      ])

    for sidecarCase in [nil as TranscriptTimingSidecar?, gappedSidecar] {
      let caps = try SubtitleExporter.meetingCapabilitiesResult(
        gappedRow, visibleTurnIDs: Set(["m0"]), sidecar: sidecarCase
      ).get()
      #expect(caps.canExport)
      let exported = try SubtitleExporter.exportMeeting(
        gappedRow, visibleTurnIDs: Set(["m0"]), sidecar: sidecarCase, format: .vtt,
        includeSpeakerNames: false
      ).get()
      assertHardInvariants(exported, maxEndMs: 124_000)
      let lastEnd = exported.cues.map(\.endMs).max() ?? 0
      #expect(lastEnd == 124_000)
    }
  }

  @Test(
    "Long single-word cues from legacy 20s turns stay capped at 7 seconds maximum duration (#5044)"
  )
  func singleLongWordCueRespectsSevenSecondCap() throws {
    let raw = "Thanks everyone."
    let attempt = UUID()
    let row = Transcript(
      text: raw, language: "en",
      turns: [
        Turn(
          id: "m0", speakerId: "mic:you", startMs: 0, endMs: 20_000,
          originalTextRange: 0..<raw.utf16.count)
      ],
      meetingID: UUID(), meetingTranscriptAttemptID: attempt)

    for format in [SubtitleFormat.srt, .vtt] {
      let exported = try SubtitleExporter.exportMeeting(
        row, visibleTurnIDs: Set(["m0"]), sidecar: nil, format: format,
        includeSpeakerNames: false
      ).get()
      assertHardInvariants(exported, maxEndMs: 20_000)
      #expect(!exported.cues.isEmpty)
      for cue in exported.cues {
        #expect(cue.endMs - cue.startMs <= SubtitleExporter.preferredMaxCueDurationMs)
      }
    }
  }

  @Test("Out-of-range near-Int.max or negative timestamps refuse or fallback without crashing")
  func outOfRangeNearIntMaxTimestampsRefuseOrFallbackWithoutCrashing() throws {
    let raw = "Boundary timestamp check."
    let nearMaxEnd = Int.max
    let nearMaxStart = nearMaxEnd - 2_000

    let overflowingTurn = Turn(
      id: "m0", speakerId: "mic:you", startMs: nearMaxStart, endMs: nearMaxEnd,
      originalTextRange: 0..<raw.utf16.count, processedText: raw, wasPolished: false)
    let overflowingMeeting = Transcript(
      text: raw, language: "en", speakerNames: ["mic:you": "Host"], turns: [overflowingTurn],
      meetingID: UUID())
    let negativeTurn = Turn(
      id: "m0", speakerId: "mic:you", startMs: -500, endMs: 1_500,
      originalTextRange: 0..<raw.utf16.count, processedText: raw, wasPolished: false)
    let negativeMeeting = Transcript(
      text: raw, language: "en", speakerNames: ["mic:you": "Host"], turns: [negativeTurn],
      meetingID: UUID())

    let overflowingSidecar = makeSidecar(
      raw, attemptID: nil, endMs: nearMaxEnd,
      [
        span(0..<raw.utf16.count, nearMaxStart, nearMaxEnd)
      ])
    let imported = Transcript(
      text: raw, language: "en", duration: 2.0, importedFileName: "long.wav", processedText: raw)
    #expect(overflowingSidecar.validated(for: imported) == nil)
    #expect(overflowingSidecar.validated(for: overflowingMeeting) == nil)

    for format in [SubtitleFormat.srt, .vtt] {
      let overflowResult = SubtitleExporter.exportMeeting(
        overflowingMeeting, visibleTurnIDs: Set(["m0"]), sidecar: nil, format: format,
        includeSpeakerNames: false)
      #expect((try? overflowResult.get()) == nil)

      let negativeResult = SubtitleExporter.exportMeeting(
        negativeMeeting, visibleTurnIDs: Set(["m0"]), sidecar: nil, format: format,
        includeSpeakerNames: false)
      #expect((try? negativeResult.get()) == nil)

      let importedResult = SubtitleExporter.exportImport(
        imported, sidecar: overflowingSidecar, mode: .cleaned, format: format,
        includeSpeakerNames: false)
      #expect((try? importedResult.get()) == nil)
    }

    let ceilingEnd = TranscriptTimingSidecar.maxSupportedTimestampMs
    let ceilingTurn = Turn(
      id: "m0", speakerId: "mic:you", startMs: ceilingEnd - 2_000, endMs: ceilingEnd,
      originalTextRange: 0..<raw.utf16.count, processedText: raw, wasPolished: false)
    let ceilingMeeting = Transcript(
      text: raw, language: "en", speakerNames: ["mic:you": "Host"], turns: [ceilingTurn],
      meetingID: UUID())
    let ceilingExport = try SubtitleExporter.exportMeeting(
      ceilingMeeting, visibleTurnIDs: Set(["m0"]), sidecar: nil, format: .srt,
      includeSpeakerNames: false
    ).get()
    #expect(ceilingExport.cues.isEmpty == false)
    #expect(ceilingExport.text.contains("99:59:59,999"))
  }

  @Test("Unattributed two-line cues balance lines instead of filling line 1 greedily (#5044)")
  func unattributedTwoLineCueBalancesLinesInsteadOfGreedyWrapping() throws {
    let raw = "Hello world this is a balanced subtitle caption"
    let attemptID = UUID()
    let row = Transcript(
      text: raw, language: "en", duration: 5.0, importedFileName: "balanced.wav",
      processedText: raw,
      importAttemptID: attemptID)
    let sidecar = makeSidecar(
      raw, attemptID: attemptID, endMs: 5_000,
      [
        span(0..<raw.utf16.count, 0, 5_000, provenance: .segment)
      ])
    let result = try SubtitleExporter.exportImport(
      row, sidecar: sidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false
    ).get()
    #expect(result.cues.count == 1)
    let cue = try #require(result.cues.first)
    #expect(cue.lines.count == 2)
    #expect(cue.lines[0].count <= 42)
    #expect(cue.lines[1].count <= 42)
    #expect(abs(cue.lines[0].count - cue.lines[1].count) <= 10)
  }

  @Test("Impossible-fit subtitle layouts disable capabilities before opening Save (#5044)")
  func impossibleFitLayoutDisablesCapabilitiesBeforeSave() {
    let urlToken = "https://example.com/" + String(repeating: "a", count: 80)
    let attemptID = UUID()
    let row = Transcript(
      text: urlToken, language: "en", duration: 5.0, importedFileName: "url.wav",
      processedText: urlToken, importAttemptID: attemptID)
    let sidecar = makeSidecar(
      urlToken, attemptID: attemptID, endMs: 5_000,
      [
        span(0..<urlToken.utf16.count, 4_999, 5_000)
      ])

    let capResult = SubtitleExporter.importCapabilitiesResult(row, sidecar: sidecar, mode: .cleaned)
    let caps = SubtitleExporter.importCapabilities(row, sidecar: sidecar, mode: .cleaned)
    #expect((try? capResult.get()) == nil)
    #expect(caps.canExport == false)
    let exportResult = SubtitleExporter.exportImport(
      row, sidecar: sidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false)
    #expect((try? exportResult.get()) == nil)
  }

  @Test(
    "Turn-bounded impossible-fit subtitle layouts fail closed during export (#5044)"
  )
  func turnBoundedImpossibleFitFailsExport() {
    let urlToken = "https://example.com/" + String(repeating: "a", count: 80)
    let attemptID = UUID()
    let importRow = Transcript(
      text: urlToken, language: "en", duration: 5.0, importedFileName: "turn-url.wav",
      processedText: urlToken,
      speakerNames: ["s0": "Alex"],
      turns: [
        Turn(
          id: "t0", speakerId: "s0", startMs: 4_999, endMs: 5_000,
          originalTextRange: 0..<urlToken.utf16.count)
      ],
      importAttemptID: attemptID)
    let sidecar = makeSidecar(
      urlToken, attemptID: attemptID, endMs: 5_000,
      [
        span(0..<urlToken.utf16.count, 4_999, 5_000)
      ])

    let importResult = SubtitleExporter.exportImport(
      importRow, sidecar: sidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false)
    #expect((try? importResult.get()) == nil)

    let meetingRow = Transcript(
      text: urlToken, language: "en", processedText: urlToken,
      speakerNames: ["mic:you": "You"],
      turns: [
        Turn(
          id: "m0", speakerId: "mic:you", startMs: 4_999, endMs: 5_000,
          originalTextRange: 0..<urlToken.utf16.count)
      ],
      meetingID: UUID(), meetingTranscriptAttemptID: attemptID)
    let meetingResult = SubtitleExporter.exportMeeting(
      meetingRow, visibleTurnIDs: ["m0"], sidecar: sidecar, format: .srt,
      includeSpeakerNames: false, mediaEndMs: 5_000)
    #expect((try? meetingResult.get()) == nil)
  }

  @Test(
    "Original export falls back to valid turn bounds when genuine word spans leave zero room for untimed words (#5044)"
  )
  func originalExportFallsBackToTurnBoundsOnCrowdedPartialWords() throws {
    let raw = "we must go"
    let attemptID = UUID()
    let row = Transcript(
      text: raw, language: "en", duration: 3.0, importedFileName: "partial-turn.wav",
      speakerNames: ["s0": "Alex"],
      turns: [
        Turn(id: "t0", speakerId: "s0", startMs: 0, endMs: 3_000, originalTextRange: 0..<10)
      ],
      importAttemptID: attemptID)
    // "we" [0,1] and "go" [1,2] leave 0ms for "must" inside an otherwise valid 3-second turn.
    let sidecar = makeSidecar(
      raw, attemptID: attemptID, endMs: 3_000,
      [
        span(0..<2, 0, 1),
        span(8..<10, 1, 2),
      ])

    let result = try SubtitleExporter.exportImport(
      row, sidecar: sidecar, mode: .original, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(result, maxEndMs: 3_000)
    let rendered = result.cues.flatMap(\.lines).joined(separator: " ")
    #expect(rendered.contains("we"))
    #expect(rendered.contains("must"))
    #expect(rendered.contains("go"))
  }

  @Test("prepareImport plus render matches exportImport across speaker toggles (#5044)")
  func prepareImportRenderMatchesDirectExport() throws {
    let raw = "Hello Alex. Welcome Sam."
    let attemptID = UUID()
    let row = Transcript(
      text: raw, language: "en", duration: 4.0, importedFileName: "prepared.wav",
      processedText: raw,
      speakerNames: ["s0": "Alex", "s1": "Sam"],
      turns: [
        Turn(id: "t0", speakerId: "s0", startMs: 0, endMs: 2_000, originalTextRange: 0..<11),
        Turn(id: "t1", speakerId: "s1", startMs: 2_000, endMs: 4_000, originalTextRange: 12..<24),
      ],
      importAttemptID: attemptID)

    let prepared = try SubtitleExporter.prepareImport(row, sidecar: nil, mode: .cleaned).get()
    #expect(prepared.capabilities.canExport)
    #expect(prepared.capabilities.hasMultipleSpeakers)

    for includeSpeakers in [true, false] {
      let viaPrepared = try SubtitleExporter.render(
        prepared, format: .vtt, includeSpeakerNames: includeSpeakers
      ).get()
      let direct = try SubtitleExporter.exportImport(
        row, sidecar: nil, mode: .cleaned, format: .vtt, includeSpeakerNames: includeSpeakers
      ).get()
      #expect(viaPrepared == direct)
    }
  }

  @Test(
    "Cleaned export aligns >30,000 UTF-16 unspaced Japanese transcripts with edits at both ends (#5044)"
  )
  func longUnspacedJapaneseCleanedExportAlignsPastWordDiffBounds() throws {
    let sentence = "今日はとても良い天気ですね明日も散歩しましょう。"
    let sentenceCount = 1_300  // ~31,200 UTF-16 units with zero ASCII whitespace
    let raw = String(repeating: sentence, count: sentenceCount)
    #expect(raw.utf16.count > SubtitleExporter.wordDiffMaxUTF16Units)

    var cleanedChars = Array(raw)
    // Edit punctuation near both the beginning and the end so prefix/suffix trim leaves >30k middle.
    cleanedChars[23] = "！"
    cleanedChars[cleanedChars.count - 1] = "！"
    let cleaned = String(cleanedChars)

    let attemptID = UUID()
    var spans: [TranscriptTimingSidecar.Span] = []
    spans.reserveCapacity(sentenceCount)
    let sentenceUTF16Count = sentence.utf16.count
    for i in 0..<sentenceCount {
      let lo = i * sentenceUTF16Count
      let hi = lo + sentenceUTF16Count
      let startMs = i * 3_000
      let endMs = startMs + 2_700
      spans.append(
        span(lo..<hi, startMs, endMs, provenance: .segment))
    }
    let totalDurationMs = sentenceCount * 3_000
    let sidecar = makeSidecar(raw, attemptID: attemptID, endMs: totalDurationMs, spans)
    let row = Transcript(
      text: raw, language: "ja", duration: Double(totalDurationMs) / 1_000.0,
      importedFileName: "long-ja.wav", processedText: cleaned, importAttemptID: attemptID)

    let caps = SubtitleExporter.importCapabilities(row, sidecar: sidecar, mode: .cleaned)
    #expect(caps.canExport)
    let exported = try SubtitleExporter.exportImport(
      row, sidecar: sidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(exported, maxEndMs: totalDurationMs)
    #expect(exported.cues.isEmpty == false)
    let joinedText = exported.cues.flatMap(\.lines).joined()
    #expect(joinedText.contains("今日はとても良い天気ですね明日も散歩しましょう！"))
  }

  @Test(
    "Tight overlap surfaces speakerNamesPreventFit when speaker names overflow while unnamed succeeds (#5044)"
  )
  func speakerNamesPreventFitSurfacesActionableReasonWhileUnnamedSucceeds() throws {
    let firstLine = "First speaker words sit right here."  // 35 graphemes: 1 line unnamed, 2 lines with "Alexandria: "
    let secondLine = "Second speaker words sit right here."  // 36 graphemes: 1 line unnamed, 2 lines with "Bartholomew: "
    let twoLongRaw = "\(firstLine)\n\(secondLine)"
    let secondStart = firstLine.utf16.count + 1
    let twoLongTurns = [
      Turn(
        id: "a", speakerId: "mic:you", startMs: 999, endMs: 1_000,
        originalTextRange: 0..<firstLine.utf16.count),
      Turn(
        id: "b", speakerId: "sys:guest", startMs: 999, endMs: 1_000,
        originalTextRange: secondStart..<twoLongRaw.utf16.count),
    ]
    let attemptID = UUID()
    let row = Transcript(
      text: twoLongRaw, language: "en", processedText: twoLongRaw,
      speakerNames: [
        "mic:you": "Alexandria",
        "sys:guest": "Bartholomew",
      ],
      turns: twoLongTurns,
      meetingID: UUID(), meetingTranscriptAttemptID: attemptID)

    let namedResult = SubtitleExporter.exportMeeting(
      row, visibleTurnIDs: ["a", "b"], sidecar: nil, format: .srt, includeSpeakerNames: true)
    #expect(namedResult == .failure(.speakerNamesPreventFit))
    #expect(
      SubtitleUnavailableReason.speakerNamesPreventFit.userFacingMessage.contains(
        "Include speaker names"))

    let unnamedResult = try SubtitleExporter.exportMeeting(
      row, visibleTurnIDs: ["a", "b"], sidecar: nil, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(unnamedResult, maxEndMs: 1_000)
  }

  @Test("importCapabilitiesResult exits cooperatively when host task is cancelled (#5044)")
  func importCapabilitiesResultRespectsTaskCancellation() async {
    let raw = "Hello world. Cancellation stops work promptly."
    let attemptID = UUID()
    let row = Transcript(
      text: raw, language: "en", duration: 4.0, importedFileName: "cancel.wav",
      processedText: raw, importAttemptID: attemptID)
    let sidecar = makeSidecar(
      raw, attemptID: attemptID, endMs: 4_000,
      [
        span(0..<raw.utf16.count, 0, 3_500)
      ])

    let task = Task {
      SubtitleExporter.importCapabilitiesResult(row, sidecar: sidecar, mode: .cleaned)
    }
    task.cancel()
    let result = await task.value
    #expect(result == .failure(.emptyTranscript))
  }

  @Test(
    "Three meeting turns with a 1 ms overlap disable meeting and import capabilities before export (#5044)"
  )
  func threeTurnsOneMillisecondOverlapDisablesCapabilitiesBeforeExport() {
    let raw = "First speaker here\nSecond speaker here\nThird speaker here"
    let t0End = "First speaker here".utf16.count
    let t1Start = t0End + 1
    let t1End = t1Start + "Second speaker here".utf16.count
    let t2Start = t1End + 1
    let turns = [
      Turn(
        id: "t0", speakerId: "mic:you", startMs: 1_000, endMs: 1_001, originalTextRange: 0..<t0End),
      Turn(
        id: "t1", speakerId: "sys:guest", startMs: 1_000, endMs: 1_001,
        originalTextRange: t1Start..<t1End),
      Turn(
        id: "t2", speakerId: "sys:s2", startMs: 1_000, endMs: 1_001,
        originalTextRange: t2Start..<raw.utf16.count),
    ]
    let meeting = Transcript(
      text: raw, language: "en", processedText: raw,
      speakerNames: ["mic:you": "You", "sys:guest": "Sam", "sys:s2": "Lee"],
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: UUID())
    let capResult = SubtitleExporter.meetingCapabilitiesResult(
      meeting, visibleTurnIDs: ["t0", "t1", "t2"], sidecar: nil)
    #expect(capResult == .failure(.overlapPaginationExhausted))
    let caps = SubtitleExporter.meetingCapabilities(
      meeting, visibleTurnIDs: ["t0", "t1", "t2"], sidecar: nil)
    #expect(caps.canExport == false)

    let imported = Transcript(
      text: raw, language: "en", duration: 2.0, importedFileName: "three-overlap.wav",
      processedText: raw,
      speakerNames: ["mic:you": "You", "sys:guest": "Sam", "sys:s2": "Lee"],
      turns: turns, importAttemptID: UUID())
    #expect(
      SubtitleExporter.importCapabilities(imported, sidecar: nil, mode: .cleaned).canExport == false
    )

    // Same 1 ms overlap embedded inside a >50-turn meeting is also caught by cluster feasibility.
    var manyTurns = turns
    var fullRaw = raw
    for i in 3..<60 {
      let start = fullRaw.utf16.count + 1
      let line = "Normal turn \(i) with plenty of time"
      fullRaw += "\n" + line
      let sMs = i * 4_000
      manyTurns.append(
        Turn(
          id: "t\(i)", speakerId: "mic:you", startMs: sMs, endMs: sMs + 3_500,
          originalTextRange: start..<fullRaw.utf16.count))
    }
    let longMeeting = Transcript(
      text: fullRaw, language: "en", processedText: fullRaw,
      speakerNames: ["mic:you": "You", "sys:guest": "Sam", "sys:s2": "Lee"],
      turns: manyTurns, meetingID: UUID(), meetingTranscriptAttemptID: UUID())
    #expect(
      SubtitleExporter.meetingCapabilitiesResult(
        longMeeting, visibleTurnIDs: Set(manyTurns.map(\.id)), sidecar: nil)
        == .failure(.overlapPaginationExhausted))
  }

  @Test(
    "41-turn meeting with a 120-character 1 ms span inside a 5-second turn disables export (#5044)"
  )
  func wideTurnWithOneMillisecondHundredTwentyCharSpanDisablesLargeMeetingCapabilities() {
    let tightSentence = String(repeating: "Abcdefghij ", count: 11) + "EndOfSpan"  // ~120 chars
    var fullRaw = ""
    var turns: [Turn] = []
    var spans: [TranscriptTimingSidecar.Span] = []

    for i in 0..<41 {
      let start = fullRaw.isEmpty ? 0 : fullRaw.utf16.count + 1
      let line = i == 20 ? tightSentence : "Normal turn \(i) with clear speech"
      if !fullRaw.isEmpty { fullRaw += "\n" }
      let lineStart = fullRaw.utf16.count
      fullRaw += line
      let turnEnd = fullRaw.utf16.count
      let tStartMs = i * 6_000
      let tEndMs = tStartMs + 5_000
      turns.append(
        Turn(
          id: "t\(i)", speakerId: "mic:you", startMs: tStartMs, endMs: tEndMs,
          originalTextRange: lineStart..<turnEnd))
      if i == 20 {
        // Place one 120-char span into 1 ms inside a 5-second turn (`missingOrInvalidTiming`).
        spans.append(
          span(lineStart..<turnEnd, tStartMs + 100, tStartMs + 101))
      } else {
        spans.append(
          span(lineStart..<turnEnd, tStartMs, tEndMs))
      }
      _ = start
    }

    let attemptID = UUID()
    let sidecar = makeSidecar(fullRaw, attemptID: attemptID, endMs: 250_000, spans)
    let row = Transcript(
      text: fullRaw, language: "en", processedText: fullRaw,
      speakerNames: ["mic:you": "You"], turns: turns,
      meetingID: UUID(), meetingTranscriptAttemptID: attemptID)

    let visible = Set(turns.map(\.id))
    let caps = SubtitleExporter.meetingCapabilities(row, visibleTurnIDs: visible, sidecar: sidecar)
    #expect(caps.canExport == false)
    let res = SubtitleExporter.exportMeeting(
      row, visibleTurnIDs: visible, sidecar: sidecar, format: .srt, includeSpeakerNames: false)
    if case .failure = res {
    } else {
      Issue.record("Expected tight 1 ms 120-char span inside 5s turn to fail rendering")
    }
  }

  @Test("Space-free CJK speech wraps onto two 20-grapheme lines during cue fit check (#5044)")
  func spaceFreeChineseUsesBothLinesDuringFitCheck() throws {
    // 4 segments of unspaced Chinese speech over 4 seconds (36 graphemes total <= 2 * 20 limit).
    let segments = [
      "今天我们一起来",
      "演示一下最新的",
      "自动字幕生成功能",
      "效果非常清晰流畅",
    ]
    let full = segments.joined()
    var spans: [TranscriptTimingSidecar.Span] = []
    var cursor = 0
    for (idx, seg) in segments.enumerated() {
      let start = cursor
      cursor += seg.utf16.count
      spans.append(
        span(start..<cursor, idx * 1_000, (idx + 1) * 1_000, provenance: .segment))
    }
    let attemptID = UUID()
    let sidecar = makeSidecar(full, attemptID: attemptID, endMs: 4_000, spans)
    let row = Transcript(
      text: full, language: "zh", importedFileName: "cjk-fit.m4a", processedText: full,
      turns: [
        Turn(
          id: "t0", speakerId: SingleSpeakerParagraphs.speakerID, startMs: 0, endMs: 4_000,
          originalTextRange: 0..<full.utf16.count)
      ],
      importAttemptID: attemptID)

    let res = try SubtitleExporter.exportImport(
      row, sidecar: sidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(res, maxEndMs: 4_000)
    // Should combine into a single 2-line cue spanning ~4s instead of splitting into <1s 1-line cues.
    #expect(res.cues.count == 1)
    #expect(res.cues[0].lines.count == 2)
    #expect(res.cues[0].endMs - res.cues[0].startMs >= 3_500)
    #expect(res.cues[0].lines.allSatisfy { $0.count <= SubtitleExporter.maxCJKLineGraphemes })

    // No closing punctuation should start line 2 when punctuation breaks cleanly at line 1 end.
    let punctuated = "今天我们演示字幕功能，看看第二行是不是不会以逗号开头。"
    let pAttempt = UUID()
    let pSidecar = makeSidecar(
      punctuated, attemptID: pAttempt, endMs: 3_000,
      [
        span(0..<punctuated.utf16.count, 0, 3_000, provenance: .segment)
      ])
    let pRow = Transcript(
      text: punctuated, language: "zh", importedFileName: "cjk-punct.m4a",
      processedText: punctuated,
      turns: [
        Turn(
          id: "p0", speakerId: SingleSpeakerParagraphs.speakerID, startMs: 0, endMs: 3_000,
          originalTextRange: 0..<punctuated.utf16.count)
      ],
      importAttemptID: pAttempt)
    let pRes = try SubtitleExporter.exportImport(
      pRow, sidecar: pSidecar, mode: .cleaned, format: .vtt, includeSpeakerNames: false
    ).get()
    assertHardInvariants(pRes, maxEndMs: 3_000, requireVTT: true)
    #expect(pRes.cues[0].lines.count == 2)
    let line2First = pRes.cues[0].lines[1].first
    #expect(line2First != "，")
    #expect(line2First != "。")

    // Spaced Latin words still never break mid-word inside a cue.
    let engText = "Supercalifragilisticexpialidocious extraordinary demonstration"
    let engAttempt = UUID()
    let engSpans = [
      span(0..<34, 0, 1_500),
      span(35..<48, 1_550, 2_500),
      span(49..<engText.utf16.count, 2_550, 3_500),
    ]
    let engSidecar = makeSidecar(engText, attemptID: engAttempt, endMs: 3_500, engSpans)
    let engRow = Transcript(
      text: engText, language: "en", importedFileName: "eng-wrap.wav", processedText: engText,
      turns: [
        Turn(
          id: "e0", speakerId: SingleSpeakerParagraphs.speakerID, startMs: 0, endMs: 3_500,
          originalTextRange: 0..<engText.utf16.count)
      ],
      importAttemptID: engAttempt)
    let engRes = try SubtitleExporter.exportImport(
      engRow, sidecar: engSidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false
    ).get()
    let rejoinedWords = engRes.cues.flatMap { $0.lines }.joined(separator: " ")
    #expect(rejoinedWords.contains("Supercalifragilisticexpialidocious"))
    #expect(rejoinedWords.contains("extraordinary"))
  }

  @Test(
    "Overlapping and sequential speakers with identical display names receive distinct prefixes (#5044)"
  )
  func identicalDisplayNamesAreDisambiguatedBySpeakerID() throws {
    let part0 = "First hello"
    let part1 = "Second reply"
    let part2 = "Third note"
    let raw = "\(part0)\n\(part1)\n\(part2)"
    let s1Start = part0.utf16.count + 1
    let s1End = s1Start + part1.utf16.count
    let s2Start = s1End + 1
    let turns = [
      Turn(
        id: "t0", speakerId: "mic:you", startMs: 0, endMs: 2_500,
        originalTextRange: 0..<part0.utf16.count),
      Turn(
        id: "t1", speakerId: "sys:guest1", startMs: 500, endMs: 2_000,
        originalTextRange: s1Start..<s1End),
      Turn(
        id: "t2", speakerId: "sys:guest2", startMs: 3_000, endMs: 4_500,
        originalTextRange: s2Start..<raw.utf16.count),
    ]
    let attemptID = UUID()
    let spans = [
      span(0..<part0.utf16.count, 0, 2_500, provenance: .segment),
      span(s1Start..<s1End, 500, 2_000, provenance: .segment, trackID: 1),
      span(s2Start..<raw.utf16.count, 3_000, 4_500, provenance: .segment, trackID: 1),
    ]
    let sidecar = makeSidecar(raw, attemptID: attemptID, endMs: 4_500, spans)
    let row = Transcript(
      text: raw, language: "en", processedText: raw,
      speakerNames: [
        "mic:you": "Jordan",
        "sys:guest1": "Jordan",
        "sys:guest2": "Jordan 1",
      ],
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: attemptID)

    let visible = Set(["t0", "t1", "t2"])
    let caps = SubtitleExporter.meetingCapabilities(row, visibleTurnIDs: visible, sidecar: sidecar)
    #expect(caps.canExport)
    #expect(caps.hasMultipleSpeakers)

    let res = try SubtitleExporter.exportMeeting(
      row, visibleTurnIDs: visible, sidecar: sidecar, format: .srt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(res, maxEndMs: 4_500)

    let overlapCue = try #require(res.cues.first { $0.lines.count == 2 })
    let line0Prefix = overlapCue.lines[0].split(separator: ":").first.map(String.init)
    let line1Prefix = overlapCue.lines[1].split(separator: ":").first.map(String.init)
    #expect(line0Prefix != nil)
    #expect(line1Prefix != nil)
    #expect(line0Prefix != line1Prefix)
    // "Jordan 1" is already claimed by `sys:guest2`, so `mic:you` and `sys:guest1` must avoid colliding with it.
    #expect(res.text.contains("Jordan 1: Third note"))
    #expect(line0Prefix != "Jordan 1")
    #expect(line1Prefix != "Jordan 1")
  }

  @Test(
    "Multiple shortened speaker collision groups receive deterministic first-appearance labels (#5044)"
  )
  func shortenedCollisionGroupsKeepDeterministicOrder() throws {
    // At limit 42 (`maxNameChars == 23`), Group 1 compacts to `"BartholomeusMagnificOn…"` and
    // Group 2 compacts to `"BartholomeusMagnificTw…"` — two distinct `byShort` groups whose ordinal
    // fallbacks share the same 20-char head `"BartholomeusMagnific"`. Visiting `byShort` in
    // first-appearance order keeps numbering deterministic (`… 1`, `… 2`, then `… 3`, `… 4`).
    let speakers: [(String, String)] = [
      ("s1", "BartholomeusMagnificOneA"),
      ("s2", "BartholomeusMagnificOneA"),
      ("s3", "BartholomeusMagnificTwoB"),
      ("s4", "BartholomeusMagnificTwoB"),
    ]
    let linesText = [
      "First speaker line.",
      "Second speaker line.",
      "Third speaker line.",
      "Fourth speaker line.",
    ]
    var cursor = 0
    var turns: [Turn] = []
    var spans: [TranscriptTimingSidecar.Span] = []
    for (idx, text) in linesText.enumerated() {
      let start = cursor
      cursor += text.utf16.count
      turns.append(
        Turn(
          id: "t\(idx)", speakerId: speakers[idx].0,
          startMs: idx * 2_000, endMs: idx * 2_000 + 1_500,
          originalTextRange: start..<cursor))
      spans.append(
        span(
          start..<cursor, idx * 2_000, idx * 2_000 + 1_500, provenance: .segment,
          trackID: UInt8(idx % 2)))
      cursor += 1
    }
    let full = linesText.joined(separator: "\n")
    let attempt = UUID()
    let sidecar = makeSidecar(full, attemptID: attempt, endMs: 8_000, spans)
    let row = Transcript(
      text: full, language: "en", processedText: full,
      speakerNames: Dictionary(uniqueKeysWithValues: speakers),
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: attempt)
    let visible = Set(turns.map(\.id))

    let first = try SubtitleExporter.exportMeeting(
      row, visibleTurnIDs: visible, sidecar: sidecar, format: .srt, includeSpeakerNames: true
    ).get()
    for _ in 0..<5 {
      let repeated = try SubtitleExporter.exportMeeting(
        row, visibleTurnIDs: visible, sidecar: sidecar, format: .srt, includeSpeakerNames: true
      ).get()
      #expect(repeated.cues == first.cues)
    }
    #expect(
      first.cues[0].lines.joined(separator: " ").contains(
        "BartholomeusMagnific… 1: First speaker line."))
    #expect(
      first.cues[1].lines.joined(separator: " ").contains(
        "BartholomeusMagnific… 2: Second speaker line."))
    #expect(
      first.cues[2].lines.joined(separator: " ").contains(
        "BartholomeusMagnific… 3: Third speaker line."))
    #expect(
      first.cues[3].lines.joined(separator: " ").contains(
        "BartholomeusMagnific… 4: Fourth speaker line."))
  }

  @Test(
    "Ordinary continuous overlapping speech groups into readable cues without micro-slivers (#5044)"
  )
  func ordinaryOverlappingSpeechProducesReadableCuesWithoutMicroSlivers() throws {
    let aWords = [
      "amber", "brisk", "cedar", "drift", "ember", "flint", "glade", "haven", "ivory", "jolly",
      "knoll", "latch", "maple", "noble", "olive", "plume", "quilt", "ridge", "slate", "trove",
    ]
    let bWords = [
      "acorn", "birch", "coral", "dunes", "egret", "fjord", "grove", "heron", "inlet", "jazzy",
      "kelps", "lotus", "marsh", "newts", "otter", "peony", "quail", "reeds", "shoal", "tulip",
    ]
    let aText = aWords.joined(separator: " ")
    let bText = bWords.joined(separator: " ")
    let full = "\(aText)\n\(bText)"
    var spans: [TranscriptTimingSidecar.Span] = []
    var cursor = 0
    for (idx, word) in aWords.enumerated() {
      if idx > 0 { cursor += 1 }
      let len = word.utf16.count
      let sMs = idx * 325
      let eMs = sMs + 325
      spans.append(span(cursor..<(cursor + len), sMs, eMs, trackID: 0))
      cursor += len
    }
    let aEnd = cursor
    cursor += 1  // '\n'
    let bStart = cursor
    for (idx, word) in bWords.enumerated() {
      if idx > 0 { cursor += 1 }
      let len = word.utf16.count
      let sMs = 200 + idx * 325
      let eMs = sMs + 325
      spans.append(span(cursor..<(cursor + len), sMs, eMs, trackID: 1))
      cursor += len
    }
    let turns = [
      Turn(id: "ovA", speakerId: "mic:you", startMs: 0, endMs: 6_500, originalTextRange: 0..<aEnd),
      Turn(
        id: "ovB", speakerId: "sys:guest", startMs: 200, endMs: 6_700,
        originalTextRange: bStart..<full.utf16.count),
    ]
    let attemptID = UUID()
    let sidecar = makeSidecar(full, attemptID: attemptID, endMs: 6_700, spans)
    let transcript = Transcript(
      text: full, speakerNames: ["mic:you": "You", "sys:guest": "Sam"],
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: attemptID)

    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["ovA", "ovB"]), sidecar: sidecar, format: .srt,
      includeSpeakerNames: true
    ).get()
    assertHardInvariants(res, maxEndMs: 6_700)
    #expect(res.cues.count <= 8)
    for cue in res.cues {
      #expect(cue.endMs - cue.startMs >= 200)
      if cue.lines.count == 2 {
        #expect(cue.endMs - cue.startMs >= 450)
      }
    }
    let overlapCues = res.cues.filter { $0.lines.count == 2 }
    for word in aWords + bWords {
      let allOccurrences = wordOccurrences(word, in: res)
      #expect(allOccurrences.isEmpty == false)
      let overlapOccurrences = overlapCues.filter { cue in
        cue.lines.joined(separator: " ").split(whereSeparator: { !$0.isLetter }).map(String.init)
          .contains(word)
      }
      #expect(overlapOccurrences.count <= 1)
    }
  }

  @Test(
    "Pause-heavy burst transcripts export in linearithmic time without quadratic boundary scans (#5044)"
  )
  func pauseHeavyBurstsExportWithoutQuadraticBoundaryScan() throws {
    var parts: [String] = []
    var turns: [Turn] = []
    var spans: [TranscriptTimingSidecar.Span] = []
    var utf16Cursor = 0
    for i in 0..<4_000 {
      if i > 0 { utf16Cursor += 1 }
      let word = "Word"
      let startU16 = utf16Cursor
      let endU16 = startU16 + word.utf16.count
      let sMs = i * 2_000
      let eMs = sMs + 300
      parts.append(word)
      turns.append(
        Turn(
          id: "p\(i)", speakerId: "mic:you", startMs: sMs, endMs: eMs,
          originalTextRange: startU16..<endU16))
      spans.append(span(startU16..<endU16, sMs, eMs, trackID: 0))
      utf16Cursor = endU16
    }
    let full = parts.joined(separator: "\n")
    let attemptID = UUID()
    let endMs = 3_999 * 2_000 + 300
    let transcript = Transcript(
      text: full, speakerNames: ["mic:you": "You"], turns: turns,
      meetingID: UUID(), meetingTranscriptAttemptID: attemptID)
    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(turns.map(\.id)),
      sidecar: makeSidecar(full, attemptID: attemptID, endMs: endMs, spans),
      format: .srt, includeSpeakerNames: false
    ).get()
    #expect(res.cues.count == 4_000)
    #expect(res.cues.last?.endMs == endMs)
  }

  @Test("Recovered Parakeet pause caps short-cue extension before the next spoken cue (#5044)")
  func recoveredParakeetPauseCapsShortCueExtensionBeforeNextCue() throws {
    let full = "Hi there."
    let attemptID = UUID()
    let spans = [
      TranscriptTimingSidecar.Span(
        utf16Start: 0, utf16End: 2, startMs: 0, endMs: 960, provenance: .word, trackID: 0,
        endEstimatedFromNextOnset: true, estimatedEndAnchorStartMs: 0),
      span(3..<9, 960, 1_400, trackID: 0),
    ]
    let transcript = Transcript(
      text: full, importedFileName: "hi-there.wav", importAttemptID: attemptID)
    let res = try SubtitleExporter.exportImport(
      transcript,
      sidecar: makeSidecar(full, attemptID: attemptID, endMs: 2_000, spans),
      mode: .original, format: .srt, includeSpeakerNames: false
    ).get()
    #expect(res.cues.count == 2)
    #expect(res.cues[0].startMs == 0)
    #expect(res.cues[0].endMs <= 360)
    #expect(res.cues[1].startMs - res.cues[0].endMs >= 600)
  }

  @Test(
    "Cleaned closing quote stays with its preceding sentence instead of splitting into a solo cue (#5044)"
  )
  func cleanedClosingQuoteStaysInPrecedingSentenceCue() throws {
    let raw = "She said hello. Next sentence here."
    let cleaned = "She said “hello.” Next sentence here."
    let attemptID = UUID()
    let spans = [
      span(0..<3, 0, 350, trackID: 0),
      span(4..<8, 380, 750, trackID: 0),
      span(9..<15, 780, 1_300, trackID: 0),
      span(16..<20, 1_320, 1_700, trackID: 0),
      span(21..<29, 1_720, 2_200, trackID: 0),
      span(30..<35, 2_220, 2_600, trackID: 0),
    ]
    let transcript = Transcript(
      text: raw, polishedText: cleaned, importedFileName: "quote.wav", importAttemptID: attemptID)
    let res = try SubtitleExporter.exportImport(
      transcript,
      sidecar: makeSidecar(raw, attemptID: attemptID, endMs: 2_800, spans),
      mode: .cleaned, format: .srt, includeSpeakerNames: false
    ).get()
    #expect(res.cues.count == 2)
    #expect(
      res.cues.allSatisfy { $0.lines.joined(separator: " ").contains(where: { $0.isLetter }) })
    #expect(res.cues[0].lines.joined(separator: " ").hasSuffix("“hello.”"))
    #expect(res.cues[1].lines.joined(separator: " ").hasPrefix("Next"))
  }

  @Test(
    "Short word cut in by another speaker stays visible in the shared cue while still spoken (#5044)"
  )
  func shortCutInWordRemainsVisibleInSharedOverlapCue() throws {
    let raw = "Thanks.\nRight."
    let attemptID = UUID()
    let turns = [
      Turn(id: "ta", speakerId: "mic:alice", startMs: 0, endMs: 220, originalTextRange: 0..<7),
      Turn(
        id: "tb", speakerId: "sys:bob", startMs: 40, endMs: 600,
        originalTextRange: 8..<raw.utf16.count),
    ]
    let spans = [
      span(0..<7, 0, 220, trackID: 0),
      span(8..<raw.utf16.count, 40, 600, trackID: 1),
    ]
    let transcript = Transcript(
      text: raw, speakerNames: ["mic:alice": "Alice", "sys:bob": "Bob"],
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: attemptID)
    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["ta", "tb"]),
      sidecar: makeSidecar(raw, attemptID: attemptID, endMs: 700, spans),
      format: .vtt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(res, maxEndMs: 700, requireVTT: true)
    let thanksCues = res.cues.filter { $0.lines.joined(separator: " ").contains("Thanks.") }
    #expect(thanksCues.isEmpty == false)
    #expect(thanksCues.map(\.endMs).max() ?? 0 >= 220)
    #expect(
      res.cues.contains {
        $0.lines.count == 2
          && $0.lines.joined(separator: "\n").contains("Thanks.")
          && $0.lines.joined(separator: "\n").contains("Right.")
      })
  }

  @Test(
    "Crowded overlap splits on speech boundaries before paginating so late words stay aligned (#5044)"
  )
  func crowdedOverlapPaginationAlignsWithSpeechBoundaries() throws {
    let aWords = ["One", "really", "long", "overflowing", "sentence", "here."]
    let bWords = ["Sure", "wait", "final"]
    let aText = aWords.joined(separator: " ")
    let bText = bWords.joined(separator: " ")
    let raw = "\(aText)\n\(bText)"
    var spans: [TranscriptTimingSidecar.Span] = []
    var cursor = 0
    for (idx, word) in aWords.enumerated() {
      if idx > 0 { cursor += 1 }
      let endU16 = cursor + word.utf16.count
      spans.append(span(cursor..<endU16, idx * 230, (idx + 1) * 230, trackID: 0))
      cursor = endU16
    }
    let aEnd = cursor
    cursor += 1
    let bStart = cursor
    let bRanges: [(Int, Int)] = [(0, 400), (410, 900), (910, 1_410)]
    for (idx, word) in bWords.enumerated() {
      if idx > 0 { cursor += 1 }
      let endU16 = cursor + word.utf16.count
      spans.append(span(cursor..<endU16, bRanges[idx].0, bRanges[idx].1, trackID: 1))
      cursor = endU16
    }
    let turns = [
      Turn(id: "ta", speakerId: "mic:alice", startMs: 0, endMs: 1_380, originalTextRange: 0..<aEnd),
      Turn(
        id: "tb", speakerId: "sys:bob", startMs: 0, endMs: 1_410,
        originalTextRange: bStart..<raw.utf16.count),
    ]
    let attemptID = UUID()
    let transcript = Transcript(
      text: raw, speakerNames: ["mic:alice": "Alice", "sys:bob": "Bob"],
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: attemptID)
    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["ta", "tb"]),
      sidecar: makeSidecar(raw, attemptID: attemptID, endMs: 1_500, spans),
      format: .vtt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(res, maxEndMs: 1_500, requireVTT: true)
    let finalCues = wordOccurrences("final", in: res)
    #expect(finalCues.isEmpty == false)
    #expect(finalCues.contains { $0.endMs > 910 })
    #expect(finalCues.allSatisfy { $0.endMs > 910 })
  }

  @Test("Crowded overlap splits carry still-active shorter words across the split boundary (#5044)")
  func crowdedOverlapSplitCarriesStillSpokenActiveWord() throws {
    let aWords = ["electroencephalography", "internationalization", "works."]
    let bWords = ["Absolutely", "agreed."]
    let aText = aWords.joined(separator: " ")
    let bText = bWords.joined(separator: " ")
    let raw = "\(aText)\n\(bText)"
    var spans: [TranscriptTimingSidecar.Span] = []
    var cursor = 0
    let aRanges: [(Int, Int)] = [(0, 250), (250, 480), (480, 800)]
    for (idx, word) in aWords.enumerated() {
      if idx > 0 { cursor += 1 }
      let endU16 = cursor + word.utf16.count
      spans.append(span(cursor..<endU16, aRanges[idx].0, aRanges[idx].1, trackID: 0))
      cursor = endU16
    }
    let aEnd = cursor
    cursor += 1
    let bStart = cursor
    let bRanges: [(Int, Int)] = [(0, 400), (400, 800)]
    for (idx, word) in bWords.enumerated() {
      if idx > 0 { cursor += 1 }
      let endU16 = cursor + word.utf16.count
      spans.append(span(cursor..<endU16, bRanges[idx].0, bRanges[idx].1, trackID: 1))
      cursor = endU16
    }
    let turns = [
      Turn(id: "ta", speakerId: "mic:alice", startMs: 0, endMs: 800, originalTextRange: 0..<aEnd),
      Turn(
        id: "tb", speakerId: "sys:bob", startMs: 0, endMs: 800,
        originalTextRange: bStart..<raw.utf16.count),
    ]
    let attemptID = UUID()
    let transcript = Transcript(
      text: raw, speakerNames: ["mic:alice": "Alice", "sys:bob": "Bob"],
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: attemptID)
    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["ta", "tb"]),
      sidecar: makeSidecar(raw, attemptID: attemptID, endMs: 900, spans),
      format: .vtt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(res, maxEndMs: 900, requireVTT: true)
    let absolutelyCues = wordOccurrences("Absolutely", in: res)
    #expect(absolutelyCues.isEmpty == false)
    #expect(absolutelyCues.first?.startMs == 0)
    #expect(absolutelyCues.last?.endMs ?? 0 >= 400)
    for k in 1..<absolutelyCues.count {
      #expect(absolutelyCues[k].startMs == absolutelyCues[k - 1].endMs)
    }
    #expect(wordOccurrences("internationalization", in: res).contains { $0.endMs > 250 })
    #expect(wordOccurrences("works", in: res).contains { $0.endMs > 480 })
    #expect(wordOccurrences("agreed", in: res).contains { $0.endMs > 400 })
  }

  @Test("Long overlapping word isolates short interjections to their exact spoken windows (#5044)")
  func longOverlappingWordIsolatesShortInterjectionsToSpokenWindows() throws {
    let raw = "Donaudampfschifffahrtsgesellschaftskapitän\nRight. Exactly. Agreed."
    let aliceEnd = "Donaudampfschifffahrtsgesellschaftskapitän".utf16.count
    let bobStart = aliceEnd + 1
    let rightEnd = bobStart + "Right.".utf16.count
    let exactlyStart = rightEnd + 1
    let exactlyEnd = exactlyStart + "Exactly.".utf16.count
    let agreedStart = exactlyEnd + 1
    let spans = [
      span(0..<aliceEnd, 0, 900, trackID: 0),
      span(bobStart..<rightEnd, 0, 120, trackID: 1),
      span(exactlyStart..<exactlyEnd, 160, 240, trackID: 1),
      span(agreedStart..<raw.utf16.count, 400, 900, trackID: 1),
    ]
    let turns = [
      Turn(
        id: "ta", speakerId: "mic:alice", startMs: 0, endMs: 900, originalTextRange: 0..<aliceEnd),
      Turn(
        id: "tb", speakerId: "sys:bob", startMs: 0, endMs: 900,
        originalTextRange: bobStart..<raw.utf16.count),
    ]
    let attemptID = UUID()
    let transcript = Transcript(
      text: raw, speakerNames: ["mic:alice": "Alice", "sys:bob": "Bob"],
      turns: turns, meetingID: UUID(), meetingTranscriptAttemptID: attemptID)
    let res = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(["ta", "tb"]),
      sidecar: makeSidecar(raw, attemptID: attemptID, endMs: 950, spans),
      format: .vtt, includeSpeakerNames: true
    ).get()
    assertHardInvariants(res, maxEndMs: 950, requireVTT: true)
    let rightCues = wordOccurrences("Right", in: res)
    #expect(rightCues.isEmpty == false)
    #expect(rightCues.allSatisfy { $0.startMs < 120 && $0.endMs <= 120 })
    let exactlyCues = wordOccurrences("Exactly", in: res)
    #expect(exactlyCues.isEmpty == false)
    #expect(exactlyCues.allSatisfy { $0.startMs >= 160 && $0.endMs <= 240 })
    let agreedCues = wordOccurrences("Agreed", in: res)
    #expect(agreedCues.isEmpty == false)
    #expect(agreedCues.allSatisfy { $0.startMs >= 400 && $0.startMs < 900 && $0.endMs <= 950 })
  }
}
