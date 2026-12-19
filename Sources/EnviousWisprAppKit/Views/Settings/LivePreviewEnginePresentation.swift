import EnviousWisprCore
import EnviousWisprModelDelivery
import Foundation

/// #2123: what each engine card says, in every state the Mac can be in.
///
/// A TYPE rather than logic inside the view, for the reason
/// `LivePreviewPackPresentation` records: a view-local `if` chain can only be
/// checked by reading it, and the state space here is the whole point of the
/// chunk — engine × OS support × admission × download progress. This is the part
/// where "it says something sensible in every cell" is a claim that can be
/// tested, and where a missing cell is a user staring at a card with no next step.
///
/// **The boundary, stated exactly:** these tests protect WHAT EACH STATE SAYS and
/// WHICH ACTION IT OFFERS. They do NOT protect the SwiftUI wiring — if the view
/// stopped calling this, or drew the action button without hooking it up, the
/// tests would still pass. That half is a Live UAT item, declared in the plan.
enum LivePreviewEnginePresentation {

  /// The single action a card offers, or none.
  ///
  /// Closed on purpose: every action here has to be something the app can
  /// actually do. A build defect deliberately has NO action, because inventing
  /// one would point the user at a button that cannot help them.
  enum Action: Equatable {
    case download
    case cancelDownload
    case resumeDownload
    case retryDownload
    case remove
  }

  /// One rendered card.
  struct Card: Equatable {
    let title: String
    /// What this engine IS, in the user's terms. Present in EVERY state, because
    /// the Help article is routed to its own issue and a user meeting these two
    /// names for the first time has nothing else to go on.
    let description: String
    /// Why it cannot run right now, or nil when it can.
    let unavailability: String?
    let action: Action?
    /// Live progress, guaranteed finite and within `0...1`, or nil.
    ///
    /// Normalized rather than forwarded: manifest validation permits zero or
    /// non-positive sizes, so the delivery layer can produce a NaN or an
    /// out-of-range fraction, and a progress bar fed either draws nonsense. A
    /// value that cannot be rendered honestly becomes no bar at all.
    let progress: Double?
    let isSelected: Bool
  }

  /// The same three facts, in the same order, on both engines. Use the size
  /// pinned to the delivery manifest, as the meeting live words picker does.
  static func specs(for choice: LivePreviewEngineChoice) -> [(label: String, value: String)] {
    let engine = EngineChoicePresentation.self
    let apple = choice == .apple
    return [
      (String(localized: "Requires", comment: "Preview engine: minimum operating system."),
       apple ? "macOS 26+" : "macOS 14+"),
      (String(localized: engine.modelLabel),
       apple ? String(localized: "Built-in", comment: "Preview engine: provided by macOS.")
         : String(localized: engine.downloadSize(bytes: engine.whisperPreviewDownloadBytes))),
      (String(localized: engine.languagesLabel),
       apple ? String(localized: "Apple packs", comment: "Preview languages supplied by macOS.")
         : String(localized: "Included", comment: "Universal includes its supported languages.")),
    ]
  }

  /// These badges describe availability on disk. Whether Live Preview can run in the
  /// current language still belongs to LivePreviewStatusMapping beside the switch.
  static func availability(for choice: LivePreviewEngineChoice, card: Card) -> ProviderStatus? {
    switch choice {
    case .apple:
      guard card.unavailability == nil else { return nil }
      return ProviderStatus(
        label: String(localized: "Available", comment: "Apple speech is available on this Mac."),
        tone: .ready)
    case .universal:
      switch card.action {
      case .remove:
        return ProviderStatus(
          label: String(localized: "Installed", comment: "The Universal model is installed."),
          tone: .ready)
      case .download:
        return ProviderStatus(
          label: String(localized: "Not installed", comment: "Universal needs its model download."),
          tone: .needsSetup)
      case .cancelDownload, .resumeDownload, .retryDownload, nil:
        // Progress, queue, pause and failure already have a reason and a specific remedy.
        return nil
      }
    }
  }

  /// Apple's card. No delivery state: its languages are the OS's business and the
  /// pack list below the picker owns them.
  static func appleCard(isSelected: Bool, isSupported: Bool) -> Card {
    Card(
      title: LivePreviewEngineCopy.appleTitle,
      description: LivePreviewEngineCopy.appleDescription,
      unavailability: isSupported ? nil : LivePreviewEngineCopy.appleNeedsNewerMacOS,
      // Apple's engine is never downloaded or removed by us: macOS owns it, and
      // its per-language packs have their own controls on this page already.
      action: nil,
      progress: nil,
      isSelected: isSelected)
  }

  /// The universal engine's card.
  ///
  /// `routeExists` is false only when the app was built without the engine's
  /// manifest or tokenizer. It is checked FIRST because in that state the
  /// delivery state is meaningless — there is nothing registered to download.
  static func universalCard(
    isSelected: Bool,
    routeExists: Bool,
    state: DeliveryState,
    queued: Bool = false,
    appleCanStandIn: Bool = false,
    previewPaused: Bool = false
  ) -> Card {
    guard routeExists else {
      return Card(
        title: LivePreviewEngineCopy.universalTitle,
        description: LivePreviewEngineCopy.universalDescription,
        unavailability: LivePreviewEngineCopy.unavailableInThisBuild,
        // No action ON PURPOSE. Nothing shipped for this engine, so no button
        // could supply it; the remedy is a release-build resource check, ours,
        // not the user's.
        action: nil,
        progress: nil,
        isSelected: isSelected)
    }

    let title = LivePreviewEngineCopy.universalTitle
    let description = LivePreviewEngineCopy.universalDescription
    // #4325: what Live Preview does while Universal is not ready, on the chosen engine only.
    // Nothing is promised while the preview would not run anyway: paused for Faster
    // Transcription (the resolver refuses before it asks about the model; Codex chunk 5) or
    // Live Preview switched off (the status says off; Codex whole-diff review). The caller
    // passes both as `previewPaused`.
    let meanwhile: String? =
      isSelected && !previewPaused
      ? (appleCanStandIn
        ? LivePreviewEngineCopy.appleMeanwhile : LivePreviewEngineCopy.startsWhenDownloaded)
      : nil

    // #4325: a request made during a meeting waits; Cancel clears it.
    if queued, state != .admitted {
      return Card(
        title: title, description: description,
        unavailability: LivePreviewEngineCopy.waitingForMeeting,
        action: .cancelDownload, progress: nil, isSelected: isSelected)
    }

    switch state {
    case .admitted:
      return Card(
        title: title, description: description, unavailability: nil,
        action: .remove, progress: nil, isSelected: isSelected)

    case .downloading(let fraction, _, _):
      return Card(
        title: title, description: description, unavailability: meanwhile,
        action: .cancelDownload, progress: Self.renderableProgress(fraction),
        isSelected: isSelected)

    // Preparing and verifying are both "work is happening, no fraction yet".
    // Separate cases rather than a shared one so the compiler asks again if
    // either ever needs its own sentence.
    case .preparing:
      return Card(
        title: title, description: description, unavailability: meanwhile,
        action: .cancelDownload, progress: nil, isSelected: isSelected)
    case .verifying:
      return Card(
        title: title, description: description, unavailability: meanwhile,
        action: .cancelDownload, progress: nil, isSelected: isSelected)

    case .failed:
      return Card(
        title: title, description: description,
        unavailability: LivePreviewEngineCopy.downloadFailed,
        action: .retryDownload, progress: nil, isSelected: isSelected)

    // **`resumable` decides the VERB and nothing more.**
    //
    // It reports whether STAGED PARTIALS exist, not whether the next attempt
    // starts from zero: the controller can still retain verified in-place
    // components and skip them on the next fetch. So "Resume" is honest when it
    // is true, and the false case must NOT promise a fresh start — an earlier
    // draft of this copy said "it will start again from the beginning", which
    // sounds careful and is wrong. It says the download stopped, and offers to
    // download, which is all we actually know.
    case .cancelled(let resumable):
      return Card(
        title: title, description: description,
        unavailability: resumable
          ? LivePreviewEngineCopy.downloadCancelled
          : LivePreviewEngineCopy.downloadStopped,
        action: resumable ? .resumeDownload : .download,
        progress: nil, isSelected: isSelected)

    case .notReady:
      return Card(
        title: title, description: description,
        unavailability: isSelected
          ? LivePreviewEngineCopy.notDownloadedYet : LivePreviewEngineCopy.pickingStartsDownload,
        action: .download, progress: nil, isSelected: isSelected)
    }
  }

  /// A fraction the UI can draw, or nil.
  ///
  /// NaN and infinity are dropped rather than clamped: they mean the size was
  /// unknown, and inventing 0% would show a bar that never moves. A merely
  /// out-of-range finite value is clamped, since it is a real measurement that
  /// overshot.
  static func renderableProgress(_ fraction: Double) -> Double? {
    guard fraction.isFinite else { return nil }
    return min(max(fraction, 0), 1)
  }

  /// Should the page offer Apple's downloadable language packs?
  ///
  /// Both conditions, and the second one was missing (founder, 2026-08-17). The
  /// packs are APPLE's languages: the universal engine carries its own and has
  /// none to manage, so showing the manager beside it asks the user to configure
  /// something that cannot affect what they are about to see.
  ///
  /// Pulled out of the view body deliberately. It lived there as a two-term `if`
  /// whose own comment already said "still Apple's question" while the condition
  /// checked only the OS — the reasoning was written down and never implemented,
  /// and nothing but a human eye would have caught it. A comment cannot fail; a
  /// function can.
  ///
  /// `isAppleSupported` alone still governs whether the packs EXIST to manage —
  /// below macOS 26 there are none — so it stays as the first term rather than
  /// being folded into the engine check.
  static func showsApplePacks(isAppleSupported: Bool, isUsingApple: Bool) -> Bool {
    isAppleSupported && isUsingApple
  }
}

/// Copy for the engine picker, kept beside the presentation that uses it.
///
/// Separate from `LivePreviewCopy` (which the recording pill uses) because these
/// sentences are read while DECIDING, not while dictating, and the two audiences
/// want different lengths.
enum LivePreviewEngineCopy {
  static let sectionHeaderResource = LocalizedStringResource("Preview engine",
    comment: "Live Preview settings, preview engine: section header.")
  static var sectionHeader: String { String(localized: sectionHeaderResource) }

  /// #2154. The two engines differ in OS floor, language coverage and download
  /// size; a card cannot carry that comparison without becoming the article.
  /// This is the first link from a settings page to the Help Centre, so the
  /// destination has to exist before the link ships — it does, added in the same
  /// change (#2134).
  /// #3385: "Compare engines", the founder design's name for the same link.
  static let learnMoreLabelResource = LocalizedStringResource("Compare engines",
    comment: "Live Preview settings, preview engine: learn more label.")
  static var learnMoreLabel: String { String(localized: learnMoreLabelResource) }
  static let learnMoreURL = "https://enviouswispr.com/help/live-preview-words-on-screen/"

  /// Apple's brand name, deliberately not localized.
  static let appleTitle = "Apple"
  static let appleDescriptionResource =
    LocalizedStringResource(
      "Uses Apple's speech recognition. No separate preview-model download; some languages may need an Apple language download. Needs macOS 26.",
      comment: "Live Preview settings, preview engine: apple description.")
  static var appleDescription: String { String(localized: appleDescriptionResource) }
  static let appleNeedsNewerMacOS = String(
    localized: "Needs macOS 26 or later.",
    comment: "Live Preview settings, preview engine: apple needs newer mac os.")

  static let universalTitleResource = LocalizedStringResource("Universal",
    comment:
      "Live Preview settings, preview engine: universal title. Universal is the name of the preview engine that works on any macOS 14+ Mac."
  )
  static var universalTitle: String { String(localized: universalTitleResource) }
  static let universalDescriptionResource =
    LocalizedStringResource(
      "Works on macOS 14 and later, in more languages. Needs one optional 270 MB download.",
      comment:
        "Live Preview settings, preview engine: universal description. 270 MB is a download size.")
  static var universalDescription: String { String(localized: universalDescriptionResource) }
  static let notDownloadedYet = String(
    localized: "Not downloaded yet.",
    comment: "Live Preview settings, preview engine: not downloaded yet.")
  /// #4325: on a card the user has not picked yet. Picking it starts the shared download.
  static let pickingStartsDownload = String(
    localized: "Not downloaded yet. Picking it starts the download.",
    comment: "Live Preview settings, Universal engine card: the model is not downloaded, and choosing this engine starts its download.")
  /// #4325: a Universal request made during a meeting waits for the meeting to end.
  static let waitingForMeeting = String(
    localized: "Waiting for the meeting to end. The download starts by itself when it stops.",
    comment: "Live Preview settings, Universal engine: the download was asked for during an EnviousMeet meeting and starts automatically when the meeting ends.")
  /// #4325: while Universal downloads and Apple's preview works on this Mac.
  /// Names the language too (plan 3.8): Universal detects the language itself, while Apple
  /// stands in with the Live Preview language setting.
  static let appleMeanwhile = String(
    localized: "Apple shows Live Preview in your Live Preview language until Universal is ready.",
    comment: "Live Preview settings, Universal engine downloading: Apple's speech recognition shows the live words, in the language chosen for Live Preview, until the Universal download finishes. Apple and Universal are engine names.")
  /// #4325: while Universal downloads on a Mac where Apple's preview cannot run.
  static let startsWhenDownloaded = String(
    localized: "Live Preview starts when the download finishes.",
    comment: "Live Preview settings, Universal engine downloading on a Mac without Apple's preview: live words begin once the download is done.")
  /// #4325: beside Try again after a failed Universal download.
  static let useAppleInstead = String(
    localized: "Use Apple instead",
    comment: "Live Preview settings, Universal engine: button after a failed download that switches Live Preview to the Apple engine.")
  static let downloadFailed = String(
    localized: "The download did not finish.",
    comment: "Live Preview settings, preview engine: download failed.")
  static let downloadCancelled = String(
    localized: "Download paused. It will pick up where it stopped.",
    comment: "Live Preview settings, preview engine: download cancelled.")
  /// The other half of a cancel: nothing usable was kept, so the honest verb is
  /// "download" rather than "resume".
  /// Deliberately claims NOTHING about what was kept. `resumable: false` means no
  /// staged partials, not "nothing on disk" — verified components can survive and
  /// be skipped next time, so any promise about starting over would be false.
  static let downloadStopped = String(
    localized: "Download stopped.",
    comment: "Live Preview settings, preview engine: download stopped.")
  /// No remedy offered: a build shipped without the engine's files is ours to fix.
  static let unavailableInThisBuild =
    String(
      localized: "This version of EnviousWispr cannot run that preview engine.",
      comment: "Live Preview settings, preview engine: unavailable in this build.")
}
