import CoreGraphics
import EnviousWisprCore
import Foundation
import SwiftUI

/// The bridge the retained hosting view reads (#2292 C4b, #2377 Phase 5 C1).
///
/// **It publishes exactly one value and holds no decisions.** `PillRenderState`
/// owns what a frame is; this owns when one is published. The director decides.
///
/// The recording providers are STAGED privately and folded into the snapshot at
/// publication, so there is no window in which the root can read a new
/// presentation beside an old provider set.
@MainActor
final class OverlayRenderModel: ObservableObject {

  /// The one frame. Nothing else is published, and nothing else is readable.
  @Published private(set) var state: PillRenderState = .empty

  // MARK: - Staged recording inputs

  /// What `setRecordingProviders` last installed.
  ///
  /// **Private, and the root cannot reach it.** A reader that could see staged
  /// inputs alongside a published presentation could assemble a frame from two
  /// different moments, which is the defect this whole chunk removes wearing a
  /// different name.
  ///
  /// Defaults mirror what `clearRecordingProviders` restores: a recording
  /// published with nothing staged draws a silent meter, no clock, no words and
  /// reports no growth.
  private var staged = StagedRecordingInputs()

  private struct StagedRecordingInputs {
    var levelSampleProvider: () -> AudioLevelSample = { .none }
    var recordingElapsedProvider: () -> TimeInterval? = { nil }
    var livePreviewProvider: () -> LivePreviewDisplay = { .off }
    var onContentHeightChange: (CGFloat) -> Void = { _ in }
    var position: OverlayPillPosition = .top
  }

  /// Install the providers for one fresh recording. **Stages only — it publishes
  /// nothing.** The director publishes once, after it has decided the whole
  /// plan.
  func setRecordingProviders(
    levelSample: @escaping () -> AudioLevelSample,
    recordingElapsed: @escaping () -> TimeInterval?,
    livePreview: @escaping () -> LivePreviewDisplay,
    design: RecordingPillDesign,
    position: OverlayPillPosition,
    onContentHeightChange: @escaping (CGFloat) -> Void
  ) {
    staged.levelSampleProvider = levelSample
    staged.recordingElapsedProvider = recordingElapsed
    // **Gated off the DESIGN, exactly as the shipped site gates it.** A pill that
    // cannot hold words is handed `{ .off }` rather than the live provider, so a
    // pill showing no preview cannot be reading one. The gate used to key off a
    // geometry bundle's preview flag, which is how one authority came to
    // disagree with another about what was on screen.
    staged.livePreviewProvider = design.canHoldWords ? livePreview : { .off }
    staged.position = position
    // #4841: every design grows with its content (a notice bubble or strip),
    // so the height callback is staged for all of them. The live-preview gate
    // above stays: a pill that holds no words still never reads a preview.
    staged.onContentHeightChange = onContentHeightChange
  }

  /// Drop the providers, so a stale closure cannot outlive the dictation it was
  /// reading. Staging only; the publication that follows carries the result.
  func clearRecordingProviders() {
    staged = StagedRecordingInputs()
  }

  // MARK: - Publication

  /// Publish one frame. **The only writer of `state`, apart from the dwell.**
  ///
  /// The recording half is assembled HERE rather than by the root, which is what
  /// makes the lock, the notice copy and the providers arrive in the same
  /// transaction as the presentation that owns them.
  ///
  /// A dwell survives only when the incoming and current presentation IDs both
  /// exist and match. Same-ID recording morphs leave expiry unchanged, so their
  /// active clock continues. Replacement or dismissal clears it so another
  /// occupant cannot inherit the countdown.
  func publish(_ presentation: PillDefinition?) {
    let carriedDwell: OverlayDwellWindow?
    if let id = presentation?.id, state.presentation?.id == id {
      carriedDwell = state.dwell
    } else {
      carriedDwell = nil
    }
    state = PillRenderState(
      presentation: presentation, dwell: carriedDwell,
      recording: recordingFrame(for: presentation))
  }

  /// Republish the same frame with its dwell filled in.
  ///
  /// **A dwell starts when the pill is VISIBLE, not when the plan is applied**,
  /// so it genuinely arrives after the presentation and cannot be folded into
  /// `publish`. Arming early spends part of a transient pill's dwell before
  /// anything is on screen, and Escape Recovery draws a countdown rail from the
  /// same dwell — a clock that starts early finishes early and the rail
  /// disagrees with the pill it is drawn on.
  ///
  /// **Matched to the current presentation here, not in the view.** A window
  /// naming a pill that is no longer current is dropped rather than published
  /// and filtered downstream.
  func markDwellStarted(_ window: OverlayDwellWindow?) {
    guard let window else {
      state = state.replacingDwell(nil)
      return
    }
    guard window.id == state.presentation?.id else { return }
    state = state.replacingDwell(window)
  }

  private func recordingFrame(for presentation: PillDefinition?) -> RecordingFrame? {
    guard case .recording(_, let isLocked, let notice, let design)? = presentation?.content
    else { return nil }
    return RecordingFrame(
      design: design,
      position: staged.position,
      isLocked: isLocked,
      // Resolved at publication so the root carries no copy. `DictationNarrator`
      // is the one authority for this sentence and always has been; what moved
      // is only WHERE it is asked.
      notice: notice.map {
        RecordingNoticeDisplay(reason: $0.reason, text: DictationNarrator.copy(for: $0.reason))
      },
      levelSampleProvider: staged.levelSampleProvider,
      recordingElapsedProvider: staged.recordingElapsedProvider,
      livePreviewProvider: staged.livePreviewProvider,
      onContentHeightChange: staged.onContentHeightChange)
  }
}
