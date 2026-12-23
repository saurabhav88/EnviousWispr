import Foundation
import SwiftUI

/// The one colour table for the Marked up view (#2817 finding 5), read by BOTH renderers: the
/// wizard's whole-document `TranscribeFileExport.markedUpText` and the per-turn
/// `MarkedUpPassageText` in `TurnDocumentView`. Two readers, one table, so the two views can
/// never disagree about what a removed word looks like.
///
/// Founder (2026-09-12, again 2026-09-13 on the turn view): "strike outs should be red,
/// highlighted words should be yellow or green". Red out, green in: the diff reading everyone
/// already knows. Strikethrough and weight keep carrying the meaning without colour (#2773
/// criterion 4).
///
/// Founder (2026-12-23, #5613), on body-coloured words with a green tint behind them: "the marked
/// up is not easy to read". A new word's TEXT is green now, so it stands out before its ground does.
enum MarkUpPalette {
  /// A word the cleanup dropped or replaced: red, and struck through.
  static let removed = Color.stError
  /// A word the cleanup put in: green on a green ground, bold.
  static let addedText = Color.stSuccess
  /// The brighter green, not `stSuccess` again: in light that one is deep enough to read as text, so
  /// a ground of it takes the word on it under 4.5:1. In dark the two are the same colour. At 22% the
  /// word keeps 4.5:1 in both modes, also in the turn being played.
  static let addedBackground = Color.obSuccess.opacity(0.22)
  /// Bold by INTENT, never by font: a run carrying its own `Font` replaces the size its
  /// container set (the wizard reads at 14 pt through `.stBody`, History at the system body
  /// size), so only the edited words changed size and rewrapped the line (cloud review of PR
  /// #2897). `.stronglyEmphasized` keeps the inherited face and size and adds the weight.
  static let addedIntent: InlinePresentationIntent = .stronglyEmphasized
}
