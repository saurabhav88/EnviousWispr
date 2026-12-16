import AVFoundation
import Darwin
import EnviousWisprAppKitTestSupport
import Foundation
import Testing
import os

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprCore
@testable import EnviousWisprLivePreview
@testable import EnviousWisprWhisperPreviewAdapter

/// #4248 P4 input and oracle, shared by the final-pass cases (`MeetingProcessingRealBoundaryTests`)
/// and the live-words cases below.
///
/// Speech: `Tests/Fixtures/speaker-diarization/two-voice-30s.wav`, four sentences read by macOS
/// voices (`generate-fixture.sh` holds the literal text). Layout: 2 s of exact zeros, the first
/// part of the speech, 3.05 s of exact zeros starting off a 100 ms feed boundary (so it crosses
/// feed chunks), the rest of the speech, 2 s of exact zeros. Every case goes through the real
/// microphone `MeetingTrackWriter` with its 3 s silence hold; the all-zero case is the whole
/// speech silenced by the hold's own intervals.
enum MuteSilenceP4 {
  static let fixture = WhisperProductionWiringRealBoundaryTests.repoRoot
    .appending(path: "Tests/Fixtures/speaker-diarization/two-voice-30s.wav")

  static let sentences = [
    "Thanks for jumping on the call today. I wanted to walk through the numbers from last quarter before we finalize the roadmap.",
    "Sure, happy to dive in. I looked at the report this morning and a couple of the regional figures caught my attention.",
    "Which regions are you thinking of? The west coast numbers came in a bit higher than we forecasted.",
    "Exactly, the west coast and also the southern market grew faster than expected, so we might need to adjust the staffing plan.",
  ]

  static func words(_ text: String) -> [String] {
    text.lowercased().split { !($0.isLetter || $0 == "'") }.map(String.init)
  }

  /// The literal script's words in spoken order: the oracle for every route.
  static let script = sentences.flatMap(words)

  static let chunk = 1_600

  struct Layout: Sendable {
    let samples: [Float]
    /// Exact-zero spans inserted around the speech, in samples.
    let zeroSpans: [Range<Int>]
  }

  static func speech() throws -> [Float] {
    let file = try AVAudioFile(forReading: fixture)
    let buffer = try #require(
      AVAudioPCMBuffer(
        pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
    try file.read(into: buffer)
    #expect(file.processingFormat.sampleRate == 16_000)
    let channel = try #require(buffer.floatChannelData?[0])
    return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
  }

  /// Splits the speech at its quietest 100 ms between 40% and 60% (a pause between turns).
  static func layout(_ speech: [Float]) -> Layout {
    let window = 1_600
    var best = speech.count / 2
    var bestEnergy = Float.infinity
    var at = speech.count * 2 / 5
    while at + window < speech.count * 3 / 5 {
      let energy = speech[at..<(at + window)].reduce(0) { $0 + $1 * $1 }
      if energy < bestEnergy {
        bestEnergy = energy
        best = at + window / 2
      }
      at += window / 4
    }
    let head = 32_000
    let middle = 48_800
    let tail = 32_000
    var samples = [Float](repeating: 0, count: head)
    samples += speech[0..<best]
    let middleStart = samples.count
    samples += [Float](repeating: 0, count: middle)
    samples += speech[best...]
    let tailStart = samples.count
    samples += [Float](repeating: 0, count: tail)
    return Layout(
      samples: samples,
      zeroSpans: [0..<head, middleStart..<(middleStart + middle), tailStart..<(tailStart + tail)])
  }

  /// Writes `samples` through a real held microphone writer in 100 ms appends; `silenceAll`
  /// silences the whole recording with the hold's own interval. Returns the finished segments.
  static func throughGate(_ samples: [Float], silenceAll: Bool, into dir: URL) async throws
    -> MeetingTrackAudio
  {
    let anchor = mach_absolute_time()
    let id = UUID()
    let writer = MeetingTrackWriter(
      configuration: .init(
        meetingID: id, track: .microphone, folder: dir, anchorHostTime: anchor,
        // Appended far faster than real time: the handoff must hold the whole recording.
        bufferCapacity: samples.count + chunk, maxPendingChunks: samples.count / chunk + 8,
        silenceHoldSeconds: 3.0),
      onSegmentFinalized: { _ in }, onFailure: { _ in })
    if silenceAll {
      writer.setSilencedIntervals([
        MeetingSilenceInterval(
          start: MeetingAcquisitionTime(recording: id, hostTicks: anchor, provenance: .estimated),
          end: nil)
      ])
    }
    var offset = 0
    while offset < samples.count {
      let n = min(chunk, samples.count - offset)
      samples[offset..<(offset + n)].withUnsafeBufferPointer {
        writer.append($0, hostTime: anchor &+ MeetingMicrophoneSilence.ticks(forSamples: offset))
      }
      offset += n
    }
    #expect(await writer.finish() == .finalized)
    let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
      .compactMap { name in MeetingSegmentNaming.parse(name).map { (name, $0) } }
      .filter { $0.1.track == .microphone && !$0.0.hasSuffix(".partial") }
      .sorted { $0.1.index < $1.1.index }
    let audio = MeetingTrackAudio(
      files: names.map { (dir.appendingPathComponent($0.0), $0.1.startMs) })
    print(
      "P4 gate wrote=\(samples.count) files=\(names.map(\.0)) segments=\(audio.segments.map { "\($0.startSample)+\($0.frameCount)" }) problems=\(audio.problems) health=\(writer.currentHealth)"
    )
    return audio
  }

  /// Every decoded sample of the segments.
  static func decoded(_ audio: MeetingTrackAudio) throws -> [Float] {
    var all: [Float] = []
    for url in audio.segments.map(\.url) {
      let file = try AVAudioFile(forReading: url)
      let buffer = try #require(
        AVAudioPCMBuffer(
          pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
      try file.read(into: buffer)
      let channel = try #require(buffer.floatChannelData?[0])
      all += UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
    }
    return all
  }

  /// `text` walked against the script in order: script words found, other words before the last
  /// script word, and every word after it.
  static func match(_ text: String) -> (found: Int, between: [String], after: [String]) {
    var found = 0
    var between: [String] = []
    var after: [String] = []
    for word in words(text) {
      if found == script.count {
        after.append(word)
      } else if word == script[found] {
        found += 1
      } else {
        between.append(word)
      }
    }
    return (found, between, after)
  }

  /// The P4 verdict for one route, against the literal script, never against engine output:
  /// exact zeros give no words; the laid-out speech gives every script word in order exactly
  /// once, so the protected speech on both sides of each zero span is checked; the unmodified
  /// speech gives every script word in order too. `misheard`: how many extra words that control
  /// may hold BETWEEN script words (an engine's slip, reason at the caller); a word after the
  /// last script word always fails, because only silence follows it. The layout gets no such
  /// allowance: next to its zero spans a slip and a word invented from silence look the same.
  static func judge(
    route: String, control: String, layout: String, silent: String, misheard: Int = 0
  ) {
    #expect(words(silent) == [], "\(route): exact zeros give no words")
    #expect(words(layout) == script, "\(route): every script word around the zero spans, in order")
    let got = match(control)
    #expect(
      got.found == script.count,
      "\(route): the control gives every script word in order (\(got.found)): \(control)")
    #expect(got.between.count <= misheard, "\(route): the control adds words: \(got.between)")
    #expect(got.after == [], "\(route): no word follows the speech: \(got.after)")
  }

  static func receipt(_ route: String, _ label: String, _ text: String, extra: String = "") {
    print("P4 route=\(route) case=\(label) words=\(words(text).count) \(extra) text=\(text)")
  }
}

/// #4248 P4 on the meeting's two live-words engines: when these fail, the live card shows words
/// the user never said while EnviousMeet was silencing their muted microphone.
@Suite("Meeting mute silence on real live-words engines", .serialized, .tags(.productOutcome))
@MainActor
struct MeetingMuteSilenceRealBoundaryTests {

  private func folder(_ label: String) throws -> URL {
    let url = TestTemporaryDirectory.url
      .appendingPathComponent("MuteSilenceP4-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// The finalized text one transcript session delivers for `samples`, fed in 100 ms chunks;
  /// returns once `end()` has delivered the session's `.ended`.
  /// `requireDetection`: the session's meeting speech detection must have run, undegraded,
  /// before `end()`.
  /// `settlingAt`: keep feeding exact zeros after `samples` until this many script words are
  /// final, as a meeting goes on after its last sentence (0 ends with the last sample).
  private func transcribe(
    _ samples: [Float], on engine: any LivePreviewEngine, requireDetection: Bool,
    settlingAt wordCount: Int = 0
  ) async throws -> String {
    let finalized = OSAllocatedUnfairLock(initialState: "")
    let ended = OSAllocatedUnfairLock<LiveWordsEnd?>(initialState: nil)
    let updates = OSAllocatedUnfairLock(initialState: 0)
    let session = try await engine.openTranscriptSession(
      vocabulary: LivePreviewVocabulary(
        lookups: nil, contextualPhrases: [], dictionaryEnabled: false),
      onEvent: { event in
        switch event {
        // Each update carries only the newly finalized words (a delta), in order.
        case .update(let pieces, _):
          let done = MeetingTimedPiece.text(of: pieces)
          updates.withLock { $0 += 1 }
          if !done.isEmpty { finalized.withLock { $0 += ($0.isEmpty ? "" : " ") + done } }
        case .ended(let reason): ended.withLock { $0 = reason }
        case .discontinuity: break
        }
      })
    // Real-time playback, as capture delivers it: the live engines are built for 100 ms every
    // 100 ms and do not keep up with audio handed over faster.
    let clock = ContinuousClock()
    let start = clock.now
    var offset = 0
    var index = 0
    while offset < samples.count {
      let n = min(MuteSilenceP4.chunk, samples.count - offset)
      await session.feed(Array(samples[offset..<(offset + n)]))
      offset += n
      index += 1
      // settle: real-time playback; chunk i is due at start + i x 100 ms.
      try await Task.sleep(until: start + .milliseconds(100 * index), clock: clock)
    }
    // Words must become final while the audio plays, not only once it stops. Half is a loose
    // floor: the lowest count seen at the end of the control is 62 of 84 (#4366).
    let finalCount = { MuteSilenceP4.match(finalized.withLock { $0 }).found }
    let atAudioEnd = finalCount()
    #expect(
      atAudioEnd * 2 >= wordCount, "final when the audio ended: \(atAudioEnd) of \(wordCount) words")
    if wordCount > 0 {
      // The 15 s cap only stops a session that never settles. Once settled, 2 s more of zeros
      // give a word invented after the speech time to become final and fail the verdict.
      let audioEnd = index
      var settledAt: Int?
      while index < (settledAt.map { $0 + 20 } ?? audioEnd + 150) {
        await session.feed([Float](repeating: 0, count: MuteSilenceP4.chunk))
        index += 1
        // settle: real-time playback; chunk i is due at start + i x 100 ms.
        try await Task.sleep(until: start + .milliseconds(100 * index), clock: clock)
        if settledAt == nil, finalCount() >= wordCount { settledAt = index }
      }
      let settleTime = settledAt.map { "\(($0 - audioEnd) * 100) ms" } ?? "never (15 s cap)"
      print("P4 settle words_at_audio_end=\(atAudioEnd) settled_after=\(settleTime)")
      #expect(settledAt != nil, "only \(finalCount()) of \(wordCount) words final at the 15 s cap")
    }
    if requireDetection {
      #if DEBUG
        let report = await session.detectionReport()
        #expect(report != nil, "the session has meeting speech detection")
        #expect(report?.degraded == false, "detection never turned off: \(String(describing: report))")
        #expect((report?.classified ?? 0) > 0, "detection classified audio: \(String(describing: report))")
      #else
        Issue.record("detection reports exist only in DEBUG builds")
      #endif
    }
    // end() delivers every accepted final, then exactly one .ended, before it returns.
    await session.end()
    let end = ended.withLock { $0 }
    print("P4 session end=\(String(describing: end)) updates=\(updates.withLock { $0 })")
    #expect(end == .requested, "the session ended because it was asked to")
    return finalized.withLock { $0 }
  }

  /// Control, layout and all-zero cases on one engine, with the P4 verdict. `settlingAt`
  /// applies to the two cases with speech.
  private func runCases(
    route: String, engine: any LivePreviewEngine, requireDetection: Bool, settlingAt: Int = 0,
    misheard: Int = 0
  ) async throws {
    let speech = try MuteSilenceP4.speech()
    let layout = MuteSilenceP4.layout(speech)
    let dir = try folder(route)
    defer { try? FileManager.default.removeItem(at: dir) }

    let controlAudio = try await MuteSilenceP4.throughGate(
      speech, silenceAll: false,
      into: dir.appendingPathComponent("control", isDirectory: true).created())
    let layoutAudio = try await MuteSilenceP4.throughGate(
      layout.samples, silenceAll: false,
      into: dir.appendingPathComponent("layout", isDirectory: true).created())
    let zeroAudio = try await MuteSilenceP4.throughGate(
      speech, silenceAll: true,
      into: dir.appendingPathComponent("zero", isDirectory: true).created())
    let zero = try MuteSilenceP4.decoded(zeroAudio)
    #expect(zero.count == speech.count && zero.allSatisfy { $0 == 0 }, "the hold wrote exact zeros")
    let laidOut = try MuteSilenceP4.decoded(layoutAudio)
    #expect(laidOut.count == layout.samples.count)
    for span in layout.zeroSpans where span.upperBound <= laidOut.count {
      #expect(laidOut[span].allSatisfy { $0 == 0 })
    }

    let control = try await transcribe(
      try MuteSilenceP4.decoded(controlAudio), on: engine, requireDetection: requireDetection,
      settlingAt: settlingAt)
    let spliced = try await transcribe(
      laidOut, on: engine, requireDetection: requireDetection, settlingAt: settlingAt)
    let silent = try await transcribe(zero, on: engine, requireDetection: requireDetection)
    let spans = layout.zeroSpans.map { "\($0.lowerBound)..<\($0.upperBound)" }.joined(
      separator: ",")
    MuteSilenceP4.receipt(route, "control", control)
    MuteSilenceP4.receipt(
      route, "layout", spliced, extra: "zero_spans=\(spans) feed=\(MuteSilenceP4.chunk)")
    MuteSilenceP4.receipt(route, "all_zero", silent)

    MuteSilenceP4.judge(
      route: route, control: control, layout: spliced, silent: silent, misheard: misheard)
  }

  @Test(
    "P4: Apple's meeting live words invent nothing from exact zeros and keep the speech",
    .tags(.realBoundary), .realBoundaryRun, .timeLimit(.minutes(6)))
  func appleLiveWords() async throws {
    let resolution = await ApplePreviewEngineResolver.resolveMeeting(languageTag: "en-US")
    guard case .ready(let candidate) = resolution else {
      Issue.record("Apple meeting module not ready on this Mac: \(resolution)")
      return
    }
    let engine = candidate.makeEngine()
    try await engine.prepare()
    try await runCases(route: "apple-live", engine: engine, requireDetection: false)
  }

  @Test(
    "P4: Universal live words invent nothing from exact zeros and keep the speech",
    .enabled(if: WhisperProductionWiringRealBoundaryTests.modelIsPresent && PinnedVADModel.isCheckedIn),
    .tags(.realBoundary), .realBoundaryRun, .timeLimit(.minutes(10)))
  func universalLiveWords() async throws {
    // The meeting recognizer and transcript session production builds, with the pinned speech
    // detector the app bundle supplies (#4254); the test process's main bundle has no model.
    let bundlePath = try PinnedVADModel.bundlePath()
    let runtime = TranscribeCppPreviewRuntime(
      modelPath: WhisperProductionWiringRealBoundaryTests.evaluationModel.path,
      isAdmitted: { true })
    let recognizer = WhisperPreviewRecognizer(
      runtime: runtime, language: "en",
      liveSpeechDetector: { MeetingSpeechDetector(modelBundle: Bundle(path: bundlePath) ?? .main) })
    try await recognizer.prepare()
    do {
      // Universal makes words final only after two decodes agree, and `end()` cancels without a
      // last decode, so a session ended at a fixed time loses a tail that depends on decode
      // timing (#4366: 62 to 78 of 84 words; 63 once even with 2 s of trailing zeros).
      // One extra word: 3 of 24 runs gave "Exactly. Lastly, the West Coast" for "Exactly. The
      // West Coast", in the middle of the speech, not from zeros.
      try await runCases(
        route: "universal-live", engine: recognizer, requireDetection: true,
        settlingAt: MuteSilenceP4.script.count, misheard: 1)
    } catch {
      await runtime.releaseAndDrain()
      throw error
    }
    await runtime.releaseAndDrain()
  }


  /// #4355 Phase 0a Universal measurement: on a labelled two-track meeting (`call.wav` and
  /// `lines.json` in the folder named by `EW_4355_TURNS`), how many of Universal's finalized
  /// pieces are untimed, and how many timed pieces cross a speaker turn (overlap reference lines
  /// of more than one speaker). Sizes unresolved coverage; asserts only that the path ran.
  @Test(
    "Universal timed pieces on a labelled meeting: untimed share and speaker-turn crossings (4355 measurement)",
    .enabled(
      if: WhisperProductionWiringRealBoundaryTests.modelIsPresent && PinnedVADModel.isCheckedIn
        && ProcessInfo.processInfo.environment["EW_4355_TURNS"] != nil),
    .tags(.realBoundary), .realBoundaryRun, .timeLimit(.minutes(10)))
  func universalCrossingMeasurement() async throws {
    let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["EW_4355_TURNS"]))
    let file = try AVAudioFile(forReading: folder.appendingPathComponent("call.wav"))
    let buffer = try #require(
      AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
    try file.read(into: buffer)
    let seconds = 300
    let all = UnsafeBufferPointer(start: try #require(buffer.floatChannelData?[0]), count: Int(buffer.frameLength))
    let audio = Array(all.prefix(seconds * 16_000))
    struct Lines: Decodable {
      struct Line: Decodable { let speaker: String; let track: String; let start: Double; let end: Double }
      let lines: [Line]
    }
    let lines = try JSONDecoder().decode(
      Lines.self, from: Data(contentsOf: folder.appendingPathComponent("lines.json"))
    ).lines.filter { $0.track == "call" }
    let bundlePath = try PinnedVADModel.bundlePath()
    let runtime = TranscribeCppPreviewRuntime(
      modelPath: WhisperProductionWiringRealBoundaryTests.evaluationModel.path, isAdmitted: { true })
    let recognizer = WhisperPreviewRecognizer(
      runtime: runtime, language: "en",
      liveSpeechDetector: { MeetingSpeechDetector(modelBundle: Bundle(path: bundlePath) ?? .main) })
    try await recognizer.prepare()
    let recording = UUID()
    let finals = OSAllocatedUnfairLock<[MeetingTimedPiece]>(initialState: [])
    let session = try await recognizer.openTranscriptSession(
      vocabulary: LivePreviewVocabulary(lookups: nil, contextualPhrases: [], dictionaryEnabled: false),
      onEvent: { event in
        if case .update(let pieces, _) = event { finals.withLock { $0 += pieces } }
      })
    let clock = ContinuousClock()
    let start = clock.now
    var offset = 0
    var index = 0
    while offset < audio.count {
      let n = min(MuteSilenceP4.chunk, audio.count - offset)
      let span = try #require(
        MeetingAudioSpan(
          recording: recording, track: .callSound, run: 0, startSample: offset, sampleCount: n))
      await session.feed(
        MeetingLiveAudioChunk(
          samples: Array(audio[offset..<(offset + n)]),
          slices: [MeetingLiveAudioSlice(offset: 0, span: span)]))
      offset += n
      index += 1
      // settle: real-time playback; chunk i is due at start + i x 100 ms.
      try await Task.sleep(until: start + .milliseconds(100 * index), clock: clock)
    }
    await session.end()
    await runtime.releaseAndDrain()
    let spoken = finals.withLock { $0 }.filter { !$0.text.allSatisfy(\.isWhitespace) }
    let timed = spoken.compactMap(\.span)
    let crossing = timed.filter { span in
      let a = Double(span.startSample) / 16_000
      let b = Double(span.endSample) / 16_000
      let speakers = Set(lines.filter { $0.start < b && $0.end > a }.map(\.speaker))
      return speakers.count > 1
    }
    MuteSilenceP4.receipt(
      "universal-measure", "crossing",
      "seconds=\(seconds) pieces=\(spoken.count) timed=\(timed.count) untimed=\(spoken.count - timed.count) crossing=\(crossing.count)")
    #expect(spoken.count > 0, "the real path finalized words")
    #expect(timed.allSatisfy { $0.recording == recording }, "spans come from this recording")
  }

  @Test(
    "Apple's real meeting module gives timed runs that reach written positions through the production feed (4355)",
    .tags(.realBoundary), .realBoundaryRun, .timeLimit(.minutes(4)))
  func appleTimedRunsReachWrittenPositions() async throws {
    let resolution = await ApplePreviewEngineResolver.resolveMeeting(languageTag: "en-US")
    guard case .ready(let candidate) = resolution else {
      Issue.record("Apple meeting module not ready on this Mac: \(resolution)")
      return
    }
    let engine = candidate.makeEngine()
    try await engine.prepare()
    let speech = try MuteSilenceP4.speech()
    let recording = UUID()
    // Written from sample 48,000 (3 s into the recording) on, so input time and written time differ.
    let base = 48_000
    let finals = OSAllocatedUnfairLock<[[MeetingTimedPiece]]>(initialState: [])
    let session = try await engine.openTranscriptSession(
      vocabulary: LivePreviewVocabulary(lookups: nil, contextualPhrases: [], dictionaryEnabled: false),
      onEvent: { event in
        if case .update(let pieces, _) = event, !pieces.isEmpty {
          finals.withLock { $0.append(pieces) }
        }
      })
    let clock = ContinuousClock()
    let start = clock.now
    var offset = 0
    var index = 0
    while offset < speech.count {
      let n = min(MuteSilenceP4.chunk, speech.count - offset)
      let span = try #require(
        MeetingAudioSpan(
          recording: recording, track: .callSound, run: 0, startSample: base + offset,
          sampleCount: n))
      await session.feed(
        MeetingLiveAudioChunk(
          samples: Array(speech[offset..<(offset + n)]),
          slices: [MeetingLiveAudioSlice(offset: 0, span: span)]))
      offset += n
      index += 1
      // settle: real-time playback; chunk i is due at start + i x 100 ms.
      try await Task.sleep(until: start + .milliseconds(100 * index), clock: clock)
    }
    await session.end()
    let all = finals.withLock { $0 }.flatMap { $0 }
    let spoken = all.filter { !$0.text.allSatisfy(\.isWhitespace) }
    let timed = spoken.compactMap(\.span)
    MuteSilenceP4.receipt(
      "apple-timed", "runs",
      "pieces=\(spoken.count) timed=\(timed.count)")
    #expect(spoken.count > 10, "the real module finalized words")
    #expect(Double(timed.count) >= 0.9 * Double(spoken.count), "native run times reached written positions")
    #expect(timed.allSatisfy { $0.recording == recording && $0.track == .callSound })
    #expect(
      timed.allSatisfy { $0.startSample >= base && $0.endSample <= base + speech.count },
      "every span lies inside the written audio that was fed")
    #expect(
      zip(timed, timed.dropFirst()).allSatisfy { $0.startSample <= $1.startSample },
      "spans run forward in time")
    #expect(MuteSilenceP4.words(all.map(\.text).joined()) == MuteSilenceP4.script, "every word kept, in order")
  }
}

extension URL {
  /// Creates this directory and returns it.
  fileprivate func created() throws -> URL {
    try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true)
    return self
  }
}
