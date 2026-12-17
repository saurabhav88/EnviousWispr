import SwiftUI

/// Where Done's scroll opens in a short window (#5414 live review).
///
/// A short window scrolls the header with the transcript, and the header alone can fill it. So
/// the scroll opens on the transcript, but only when nothing above it needs to be seen: a
/// notice ("not saved", "deleted from History", a stopped or failed run) keeps the top in view,
/// and a notice that arrives later brings the top back, unless the person has already moved
/// the scroll. The scroll is never moved again for any other reason: a resize across the height
/// threshold or a change of view does not jump it.
///
/// Pure, so `TranscribeFileDoneScrollTests` pins every row by value.
enum DoneOpenScroll {
  enum Phase: Equatable {
    /// Nothing decided yet: the region has not been laid out.
    case undecided
    /// We opened on the transcript and the person has not moved the scroll away from it.
    case openedOnTranscript
    /// Decided. The scroll is never moved by us again.
    case settled
  }

  enum Action: Equatable {
    case none
    case scrollToTranscript
    case scrollToTop
  }

  /// The first layout. `isShort` is "the header scrolls with the document".
  static func onLayout(phase: Phase, isShort: Bool, hasNotice: Bool) -> (Phase, Action) {
    guard phase == .undecided else { return (phase, .none) }
    if isShort && !hasNotice { return (.openedOnTranscript, .scrollToTranscript) }
    return (.settled, .none)
  }

  /// A notice appeared or went away. Only a new notice matters, and only while the scroll still
  /// sits where we put it: if the person has scrolled, they keep their place.
  static func onNoticeChange(
    phase: Phase, hasNotice: Bool, scrollIsOnTranscript: Bool
  ) -> (Phase, Action) {
    guard hasNotice else { return (phase, .none) }
    switch phase {
    case .openedOnTranscript:
      return (.settled, scrollIsOnTranscript ? .scrollToTop : .none)
    case .undecided, .settled:
      return (phase, .none)
    }
  }
}

/// Done's one scrolling area: the document, with the header above it in a short window and
/// whatever `tail` holds after it. Owns the scroll's open position (`DoneOpenScroll`), and its
/// state is fresh each time Done appears.
struct DoneScrollRegion<Top: View, Document: View, Tail: View>: View {
  /// The header scrolls with the document (a short window).
  let headerInScroll: Bool
  let hasNotice: Bool
  @ViewBuilder let top: Top
  @ViewBuilder let document: Document
  @ViewBuilder let tail: Tail

  static var topID: String { "doneTop" }
  static var documentID: String { "doneDocument" }

  @State private var phase: DoneOpenScroll.Phase = .undecided
  @State private var position: String?

  var body: some View {
    ScrollViewReader { scroller in
      ScrollView {
        VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
          if headerInScroll {
            VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) { top }
              .id(Self.topID)
          }
          document.id(Self.documentID)
          tail
        }
        .scrollTargetLayout()
      }
      // Read only: which section is at the top, so a late notice can tell whether the person
      // has moved the scroll. Moves are made through `scroller`, which is reliable at first
      // layout where a position binding is not.
      .scrollPosition(id: $position, anchor: .top)
      .onChange(of: headerInScroll, initial: true) { _, short in
        let (next, action) = DoneOpenScroll.onLayout(
          phase: phase, isShort: short, hasNotice: hasNotice)
        phase = next
        run(action, scroller)
      }
      .onChange(of: hasNotice) { _, now in
        let (next, action) = DoneOpenScroll.onNoticeChange(
          phase: phase, hasNotice: now, scrollIsOnTranscript: position == Self.documentID)
        phase = next
        run(action, scroller)
      }
    }
  }

  private func run(_ action: DoneOpenScroll.Action, _ scroller: ScrollViewProxy) {
    let target: String
    switch action {
    case .none: return
    case .scrollToTranscript: target = Self.documentID
    case .scrollToTop: target = Self.topID
    }
    Task { @MainActor in
      await Task.yield()
      scroller.scrollTo(target, anchor: .top)
    }
  }
}
