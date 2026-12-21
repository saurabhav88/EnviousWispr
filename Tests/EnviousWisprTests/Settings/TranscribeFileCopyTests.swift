import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore

/// #3142: Transcribe a File sentences that used to splice an estimate phrase, ", under your own
/// key" or a number into a sentence are now whole sentences. Each oracle rebuilds the OLD
/// spliced English independently, so the English must match byte for byte, including numbers
/// of 1,000 and more (no thousands separator). Unit tests run outside the app bundle, so they
/// read English.
@Suite("Transcribe a File copy", .tags(.productOutcome))
struct TranscribeFileCopyTests {

  /// #3385 changes only the missing-engine route. Every other refusal keeps its
  /// existing sentence, so a Settings move cannot rewrite an unrelated outcome.
  @Test("File refusals keep their sentences and name the current engine route")
  @MainActor
  func refusalSentences() {
    let rows: [(FileImportCoordinator.FileImportRejection, String)] = [
      (.cannotRead, "That file couldn't be opened. Try a different one."),
      (.noAudio, "There's no sound in that file."),
      (.noSpeechFound, "No speech was found in that file."),
      (.engineBusy(.dictation), "A dictation is running. Try again when it finishes."),
      (.engineBusy(.crashRecovery), "Finishing an earlier take. Try again in a moment."),
      (.engineNotInstalled,
       "That transcription engine isn't downloaded yet. Get it under Settings > Dictation Settings > Engine."),
      (.engineNotReady, "The transcription engine didn't start. Try again."),
      (.engineRequiresExplicitRetry,
       "Parakeet couldn't load. Choose Try Again in Settings > Dictation Settings > Engine."),
      (.polisherNotReady,
       "The cleanup engine didn't start. Your words are here. Clean it again to retry."),
      (.engineBusy(.fileImport), "Another file is being transcribed right now."),
      (.engineBusy(.abandonedDecode),
       "The last dictation is still transcribing. Restart the app, then try again."),
      (.engineBusy(.meeting), "A meeting is being transcribed. Try again when it finishes."),
      (.failed("internal detail"), "The import didn't finish. Select the file again to retry."),
    ]
    for (reason, expected) in rows {
      #expect(TranscribeFileView.sentence(for: reason) == expected, "refusal: \(reason)")
    }
  }

  /// The old phrase: rounded minutes, "under a minute" below 30 s.
  private static func oldPhrase(_ seconds: Double) -> String {
    let minutes = Int((seconds / 60).rounded())
    switch minutes {
    case ..<1: return "under a minute"
    case 1: return "about a minute"
    default: return "about \(minutes) minutes"
    }
  }

  private static let estimateSeconds: [Double] = [0, 29, 30, 89, 90, 600, 1_234 * 60]

  @Test("every estimate sentence matches the old spliced frame")
  func estimateSentences() {
    for seconds in Self.estimateSeconds {
      let phrase = Self.oldPhrase(seconds)
      #expect(ImportEstimateWording.text(seconds: seconds) == phrase)
      #expect(ImportEstimateWording.readyIn(seconds: seconds) == "Ready in \(phrase)")
      #expect(ImportEstimateWording.left(seconds: seconds) == "\(phrase) left")
      #expect(
        ImportEstimateWording.dictationPauses(seconds: seconds)
          == "Dictation pauses while this runs. Your keybind will not record until the transcript is finished, in \(phrase)."
      )
    }
  }

  @Test("the privacy footer matches the old frame for every step, provider and location")
  func privacyFooter() {
    let providers: [LLMProvider] = [.openAI, .gemini, .claude, .ollama, .egOne, .none]
    for provider in providers {
      // #5394: OpenAI can also run on a ChatGPT plan, so the footer claims no key.
      let ownKeyProviders: Set<LLMProvider> = [.gemini, .claude]
      let underOwnKey = ownKeyProviders.contains(provider) ? ", under your own key" : ""
      let name = provider.displayName
      for isCloud in [true, false] {
        #expect(
          TranscribeFileView.footerDetail(
            step: .working, isCloudPolish: isCloud, provider: provider)
            == (isCloud
              ? "Your audio never leaves this Mac. The text is going to \(name)\(underOwnKey)."
              : "Your audio and text both stay on this Mac."))
        #expect(
          TranscribeFileView.footerDetail(step: .done, isCloudPolish: isCloud, provider: provider)
            == (isCloud
              ? "Your audio stayed on this Mac. Only the text went to \(name)\(underOwnKey)."
              : "Your untouched words are kept beside this one."))
        for step in [FileImportCoordinator.Step.upload, .transcription, .polish, .review] {
          #expect(
            TranscribeFileView.footerDetail(step: step, isCloudPolish: isCloud, provider: provider)
              == (isCloud
                ? "Your audio never leaves this Mac. Only the text goes to \(name)\(underOwnKey)."
                : "Your audio and text both stay on this Mac."))
        }
      }
    }
  }

  @Test("the word count chip keeps its old English, digits included")
  func wordCountChip() {
    for n in [0, 1, 2, 1_234, 25_000] {
      #expect(TranscribeFileView.wordCountChip(n) == "\(n) words")
    }
  }

  @Test("durations and channel counts read as before")
  func fileDetails() {
    #expect(FileImportCoordinator.durationText(48) == "48 sec")
    #expect(FileImportCoordinator.durationText(3 * 60) == "3 min")
    #expect(FileImportCoordinator.durationText(72 * 60) == "1 hr 12 min")
    #expect(FileImportCoordinator.channelsText(1) == "mono")
    #expect(FileImportCoordinator.channelsText(2) == "stereo")
    #expect(FileImportCoordinator.channelsText(6) == "6 channels")
    #expect(FileImportCoordinator.channelsText(1_000) == "1000 channels")
    #expect(FileImportCoordinator.durationText(1_000 * 3_600) == "1000 hr 0 min")
  }

  @Test("progress counts print large numbers without a separator")
  func progressCounts() {
    #expect(
      WorkingStepModel.transcribingTitle(fraction: 0.5, fileSeconds: 2_468 * 60)
        == "Transcribing 1234 of 2468 minutes")
    #expect(WorkingPageModel.minutesOf(1_234, 2_468) == "1234 of 2468 min")
    #expect(
      TranscribeFileWorkingCard.elapsedText(
        since: .init(timeIntervalSince1970: 0), now: .init(timeIntervalSince1970: 1_500))
        == "1500 s")
  }

  @Test("the marked-up text reads aloud as before")
  func markedUpAccessibility() {
    let segments: [WordDiff.Segment] = [
      .init(kind: .same, text: "we", trailing: " "),
      .init(kind: .removed, text: "um", trailing: " "),
      .init(kind: .changed, text: "shipped", trailing: " "),
      .init(kind: .added, text: "today", trailing: ""),
    ]
    #expect(
      TranscribeFileExport.markedUpAccessibilityText(segments)
        == "we Removed: um. Changed: shipped. Added: today. ")
  }

  @Test("the sections count prints large numbers without a separator")
  func sectionsCount() {
    let model = WorkingPageModel.make(
      fileName: "a.m4a", fileSeconds: 60, model: .parakeet, polisher: .none, polisherEGOneSize: nil, estimate: "",
      transcribingFraction: nil, transcriptLanded: false, speakersFound: nil,
      sectionsDone: 1_200, sectionsTotal: 1_500, words: nil)
    #expect(model.counts.first { $0.kind == .sections }?.value == "1200 of 1500")
  }

  @Test("an unnamed recording is saved as Transcript")
  @MainActor
  func defaultSaveName() {
    #expect(TranscribeFileExport.defaultName == "Transcript")
  }

  /// #5439: polish off reads "No AI polish" with the shared cleanup note and no location row;
  /// an engine keeps its own name, blurb and location row.
  @Test("the Review card names polish off and drops the engine's location row")
  @MainActor
  func reviewPolishCopyForOff() {
    let off = TranscribeFileView.reviewPolishCopy(.none, egOneSize: nil)
    #expect(off.title == "No AI polish")
    #expect(off.blurb == "Your regular cleanup settings still apply.")
    #expect(!off.showsLocation)
    let engine = TranscribeFileView.reviewPolishCopy(.egOne, egOneSize: .full)
    #expect(engine.blurb == "Cleans it into readable text.")
    #expect(engine.showsLocation)
  }

  /// #5442: the Review card is titled by the size the next run uses, and wears "Recommended" only
  /// when that size is the advised one.
  @Test("the Review card names the EG-1 size and recommends only the advised size")
  @MainActor
  func reviewNamesTheSize() {
    #expect(TranscribeFileView.reviewPolishCopy(.egOne, egOneSize: .mini).title == "EG-1 Mini")
    #expect(TranscribeFileView.reviewPolishCopy(.egOne, egOneSize: .full).title == "EG-1")
    #expect(TranscribeFileView.reviewPolishCopy(.claude, egOneSize: nil).title == "Claude")
    func badge(_ provider: LLMProvider, _ size: EGOneSize?) -> Bool {
      TranscribeFileView.reviewShowsRecommended(
        provider: provider, recommendedProvider: .egOne, egOneSize: size,
        recommendedEGOneSize: .mini)
    }
    #expect(badge(.egOne, .mini))
    #expect(!badge(.egOne, .micro))
    #expect(!badge(.claude, nil))
  }
}
