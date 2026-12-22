import AppKit
import EnviousWisprCore
import EnviousWisprServices
import EnviousWisprStorage

/// Decides when the star card (#5582) shows and handles its answer. The card shows at most one
/// time on a Mac.
///
/// The other card presenters spend their allowance AFTER the overlay reports `.presented`. This one
/// saves "shown" in the overlay's last question BEFORE the draw, because a crash between the two
/// must cost the showing and never repeat it.
@MainActor
final class StarPartyPresenter {
  struct Inputs {
    var isSetupComplete: @MainActor () -> Bool
    var isMeetingActive: @MainActor () -> Bool
    /// No dictation is running or starting.
    var isDictationIdle: @MainActor () -> Bool
    /// Words in the dictations History holds now; nil when History cannot be read.
    var savedWords: @MainActor () async -> Int?
    var reducesMotion: @MainActor () -> Bool
    var openStarPage: @MainActor () -> Void
    var startConfetti: @MainActor () -> Void
    var stopConfetti: @MainActor () -> Void
    var now: @MainActor () -> Date = { Date() }
    var wait: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
  }

  /// A warning about the dictation takes the pill 0.4 s after it completes. The card asks later, so
  /// the warning is on screen first and wins.
  static let settleTime = Duration.milliseconds(1200)
  /// A notice about the same dictation ("Copied", for example) can hold the pill's place, for each
  /// dictation of a person who only copies. The longest one leaves by itself after 8 s.
  static let retryTime = Duration.milliseconds(500)
  private static let tries = 20
  /// How long "Thank you!" stays before the browser comes forward.
  static let thanksTime = Duration.milliseconds(950)

  private let overlay: any OverlayPresenting
  private let ledger: StarPartyLedger
  private let inputs: Inputs

  private(set) var attempt: Task<Void, Never>?
  private(set) var opening: Task<Void, Never>?
  private var receipt: PillReceipt?
  private var recordingStartedAt: Date?

  init(overlay: any OverlayPresenting, ledger: StarPartyLedger, inputs: Inputs) {
    self.overlay = overlay
    self.ledger = ledger
    self.inputs = inputs
    ledger.beginIfNeeded(isSetupComplete: inputs.isSetupComplete())
  }

  /// One delivered dictation. Setup's practice does not count.
  func dictationCompleted(text: String) {
    guard !ledger.hasShown, inputs.isSetupComplete() else { return }
    let now = inputs.now()
    guard
      ledger.noteDictation(
        words: StarPartyWords.count(in: text), startedAt: recordingStartedAt ?? now,
        completedAt: now)
    else { return }
    attempt?.cancel()
    attempt = Task { [weak self] in await self?.offer() }
  }

  /// A new recording ends everything the card still wanted to do. The recording pill replaces the
  /// card itself; a browser that opens now would take the place the words must go to.
  func recordingStarted() {
    recordingStartedAt = inputs.now()
    stop()
  }

  /// Also the app's teardown.
  func stop() {
    attempt?.cancel()
    opening?.cancel()
    attempt = nil
    opening = nil
    receipt = nil
    inputs.stopConfetti()
  }

  private func offer() async {
    await inputs.wait(Self.settleTime)
    guard !Task.isCancelled, !inputs.isMeetingActive() else { return }
    let saved = await inputs.savedWords() ?? 0
    guard !Task.isCancelled else { return }
    let words = max(saved, ledger.progress?.words ?? 0)
    for _ in 0..<Self.tries {
      if present(words: words) { return }
      await inputs.wait(Self.retryTime)
      guard !Task.isCancelled else { return }
    }
  }

  /// False when something else holds the pill's place.
  private func present(words: Int) -> Bool {
    let animates = !inputs.reducesMotion()
    let admitted = overlay.present(
      .starParty(
        model: StarPartyCardModel(words: words, animates: animates),
        isStillWanted: { [weak self] in self?.spendShowing() ?? false },
        onStar: { [weak self] in self?.star() },
        onNoThanks: { [weak self] in self?.noThanks() }),
      onResult: { [weak self] result in
        guard let self, case .presented(let receipt) = result else { return }
        self.receipt = receipt
        if animates { self.inputs.startConfetti() }
      })
    return admitted != nil
  }

  private func spendShowing() -> Bool {
    guard !ledger.hasShown, inputs.isSetupComplete(), !inputs.isMeetingActive() else {
      return false
    }
    ledger.record(.shown)
    return true
  }

  private func star() {
    guard let receipt, overlay.isCurrent(receipt), opening == nil else { return }
    ledger.record(.star)
    let animates = !inputs.reducesMotion()
    opening = Task { [weak self] in
      if animates { await self?.inputs.wait(Self.thanksTime) }
      guard !Task.isCancelled, let self, self.overlay.isCurrent(receipt) else { return }
      self.close(receipt)
      // A dictation can be starting while the card still holds the slot. A browser that comes
      // forward then would take the place its words must go to.
      if self.inputs.isDictationIdle() { self.inputs.openStarPage() }
    }
  }

  private func noThanks() {
    guard let receipt, overlay.isCurrent(receipt), opening == nil else { return }
    ledger.record(.noThanks)
    close(receipt)
  }

  private func close(_ receipt: PillReceipt) {
    self.receipt = nil
    inputs.stopConfetti()
    overlay.dismissIfCurrent(receipt)
  }
}

extension StarPartyPresenter {
  static let starPage = URL(string: "https://github.com/saurabhav88/EnviousWispr")

  static func live(
    overlay: OverlayDirector, makePanel: @escaping @MainActor () -> any OverlayPanelDriving,
    settings: SettingsManager, transcriptStore: TranscriptStore,
    isMeetingActive: @escaping @MainActor () -> Bool,
    isDictationIdle: @escaping @MainActor () -> Bool
  ) -> StarPartyPresenter {
    let confetti = StarPartyConfetti(makePanel: makePanel)
    return StarPartyPresenter(
      overlay: overlay, ledger: StarPartyLedger(),
      inputs: Inputs(
        isSetupComplete: { [weak settings] in settings?.onboardingState == .completed },
        isMeetingActive: isMeetingActive, isDictationIdle: isDictationIdle,
        savedWords: {
          guard let history = try? await transcriptStore.loadAll() else { return nil }
          return await Task.detached(priority: .utility) {
            StarPartyWords.total(in: history)
          }.value
        },
        reducesMotion: { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
        openStarPage: { if let starPage { NSWorkspace.shared.open(starPage) } },
        startConfetti: { [weak overlay] in
          if let card = overlay?.placedFrame { confetti.start(around: card) }
        },
        stopConfetti: { confetti.stop() }))
  }
}

/// The number on the star card: words the person spoke into the app.
enum StarPartyWords {
  /// The system's word rules, so languages without spaces count correctly.
  static func count(in text: String) -> Int {
    var words = 0
    text.enumerateSubstrings(
      in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]
    ) { _, _, _, _ in words += 1 }
    return words
  }

  /// Dictations only: an imported file or a meeting is not something the person dictated.
  static func total(in history: [Transcript]) -> Int {
    history
      .filter { !$0.isImported && !$0.isMeeting }
      .reduce(0) { $0 + count(in: $1.displayText) }
  }
}
