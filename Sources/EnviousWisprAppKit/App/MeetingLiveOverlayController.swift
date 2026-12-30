import AppKit
import EnviousWisprCore
import EnviousWisprServices
import Observation
import SwiftUI

/// The three founder-approved live recording visibility modes (#5746).
public enum MeetingLiveOverlayMode: String, CaseIterable, Identifiable, Sendable {
  /// Default: animated menu bar icon only; timer and controls live in the menu bar dropdown.
  case maxStealth
  /// Compact draggable pill with live timer, Notes, Stop, and Hide.
  case floatingPill
  /// Draggable floating notes card reusing `MeetingNotesBlockEditor`.
  case notesOverlay

  public var id: String { rawValue }

  public static func parse(_ raw: String) -> MeetingLiveOverlayMode {
    MeetingLiveOverlayMode(rawValue: raw) ?? .maxStealth
  }
}

/// Pure geometry helpers for persisting and clamping the floating overlay origin (#5746).
enum MeetingLiveOverlayGeometry {
  static let pillSize = CGSize(width: 280, height: 48)
  static let notesSize = CGSize(width: 380, height: 340)
  static let defaultMargin: CGFloat = 20

  static func encodeOrigin(_ origin: CGPoint) -> String {
    guard origin.x.isFinite, origin.y.isFinite else { return "" }
    return "\(Int(origin.x.rounded())),\(Int(origin.y.rounded()))"
  }

  static func decodeOrigin(_ raw: String) -> CGPoint? {
    let parts = raw.split(separator: ",", maxSplits: 1)
    guard parts.count == 2,
      let x = Double(parts[0].trimmingCharacters(in: .whitespaces)),
      let y = Double(parts[1].trimmingCharacters(in: .whitespaces)),
      x.isFinite, y.isFinite
    else { return nil }
    return CGPoint(x: x, y: y)
  }

  /// Places `size` at `preferred` if given, clamped inside the closest visible screen frame;
  /// otherwise anchors top-right of the primary screen's visible frame.
  static func clampedOrigin(
    preferred: CGPoint?, size: CGSize, visibleFrames: [CGRect]
  ) -> CGPoint {
    guard let fallback = visibleFrames.first else {
      return preferred ?? CGPoint(x: 40, y: 40)
    }
    let anchor =
      preferred
      ?? CGPoint(
        x: fallback.maxX - size.width - defaultMargin,
        y: fallback.maxY - size.height - defaultMargin)
    let center = CGPoint(x: anchor.x + size.width / 2, y: anchor.y + size.height / 2)
    let screen =
      visibleFrames.first(where: { $0.contains(center) })
      ?? visibleFrames.min(by: { a, b in
        distanceSquared(center, CGPoint(x: a.midX, y: a.midY))
          < distanceSquared(center, CGPoint(x: b.midX, y: b.midY))
      })
      ?? fallback
    let minX = screen.minX
    let maxX = max(minX, screen.maxX - size.width)
    let minY = screen.minY
    let maxY = max(minY, screen.maxY - size.height)
    return CGPoint(
      x: min(max(anchor.x, minX), maxX),
      y: min(max(anchor.y, minY), maxY))
  }

  private static func distanceSquared(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
    let dx = a.x - b.x
    let dy = a.y - b.y
    return dx * dx + dy * dy
  }
}

/// Owns presentation of the retained Floating Pill and Notes Overlay panels during active meeting
/// recordings (#5746). Does not own notes loading, flushing, or Stop/Quit persistence:
/// `MeetingNotesBlockEditor` owns load/retry/readiness and `MeetingCoordinator` owns Stop/Quit.
@MainActor
@Observable
final class MeetingLiveOverlayController {
  enum ShownSurface: Equatable {
    case hidden
    case pill(meetingID: UUID, startedAt: Date)
    case notes(meetingID: UUID, startedAt: Date)
  }

  struct Dependencies {
    var settings: SettingsManager
    var meetingPhase: @MainActor () -> MeetingCoordinator.Phase
    var notes: any MeetingNotesAccessing
    var stopMeeting: @MainActor () async -> Void
    var openMeeting: @MainActor (UUID) -> Void
    var makePillPanel: @MainActor () -> any OverlayPanelDriving
    var makeNotesPanel: @MainActor () -> any OverlayPanelDriving
    var visibleFrames: @MainActor () -> [CGRect] = { NSScreen.screens.map(\.visibleFrame) }
    var elapsedMs: @MainActor (Date) -> Int = { startedAt in
      max(0, Int(Date().timeIntervalSince(startedAt) * 1000))
    }
  }

  private enum SessionChoice {
    case hidden
    case pill
    case notes
  }

  private(set) var surface: ShownSurface = .hidden
  private var sessionOverride: (meetingID: UUID, mode: MeetingLiveOverlayMode, choice: SessionChoice)?
  private var lastMode: MeetingLiveOverlayMode?
  private var observing = false
  private var suppressingMoveSave = false

  @ObservationIgnored private var pillPanel: (any OverlayPanelDriving)?
  @ObservationIgnored private var notesPanel: (any OverlayPanelDriving)?
  @ObservationIgnored private var pillHosting: NSHostingView<MeetingLivePillView?>?
  @ObservationIgnored private var notesHosting: NSHostingView<MeetingLiveNotesOverlayView?>?
  @ObservationIgnored private let deps: Dependencies

  init(dependencies: Dependencies) {
    self.deps = dependencies
  }

  func startObserving() {
    guard !observing else { return }
    observing = true
    reconcileAndTrack()
  }

  func stopObserving() {
    observing = false
    hideAll()
  }

  /// Exposed for deterministic unit tests and immediate updates after phase/mode changes.
  func reconcile() {
    let phase = deps.meetingPhase()
    let mode = MeetingLiveOverlayMode.parse(deps.settings.meetingLiveOverlayMode)
    apply(phase: phase, mode: mode)
  }

  private func apply(phase: MeetingCoordinator.Phase, mode: MeetingLiveOverlayMode) {
    if lastMode != mode {
      sessionOverride = nil
      lastMode = mode
    }
    guard case .recording(let meetingID, let startedAt) = phase else {
      sessionOverride = nil
      hideAll()
      return
    }
    if sessionOverride?.meetingID != meetingID || sessionOverride?.mode != mode {
      sessionOverride = nil
    }
    guard mode != .maxStealth else {
      hideAll()
      return
    }
    let effectiveChoice: SessionChoice =
      sessionOverride?.choice ?? (mode == .notesOverlay ? .notes : .pill)
    switch effectiveChoice {
    case .hidden:
      hideAll()
    case .pill:
      guard surface != .pill(meetingID: meetingID, startedAt: startedAt) else { return }
      presentPill(meetingID: meetingID, startedAt: startedAt)
    case .notes:
      guard surface != .notes(meetingID: meetingID, startedAt: startedAt) else { return }
      presentNotes(meetingID: meetingID, startedAt: startedAt)
    }
  }

  func expandToNotes() {
    setOverride(.notes)
  }

  func collapseToPill() {
    setOverride(.pill)
  }

  /// Hides only the current recording's overlay without stopping the recording.
  func hideForCurrentMeeting() {
    setOverride(.hidden)
  }

  private func setOverride(_ choice: SessionChoice) {
    guard case .recording(let meetingID, _) = deps.meetingPhase() else { return }
    let mode = MeetingLiveOverlayMode.parse(deps.settings.meetingLiveOverlayMode)
    lastMode = mode
    sessionOverride = (meetingID: meetingID, mode: mode, choice: choice)
    reconcile()
  }

  func stopRecording() {
    Task { await deps.stopMeeting() }
  }

  func openInHistory() {
    guard case .recording(let meetingID, _) = deps.meetingPhase() else { return }
    deps.openMeeting(meetingID)
  }

  // MARK: - Observation

  private func reconcileAndTrack() {
    guard observing else { return }
    let state = withObservationTracking {
      (
        phase: deps.meetingPhase(),
        mode: MeetingLiveOverlayMode.parse(deps.settings.meetingLiveOverlayMode)
      )
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        self?.reconcileAndTrack()
      }
    }
    apply(phase: state.phase, mode: state.mode)
  }

  // MARK: - Panel lifecycle (retained, orderOut only, zero .close())

  private func hideAll() {
    pillHosting?.rootView = nil
    notesHosting?.rootView = nil
    pillPanel?.orderOut()
    notesPanel?.orderOut()
    surface = .hidden
  }

  private func presentPill(meetingID: UUID, startedAt: Date) {
    notesHosting?.rootView = nil
    notesPanel?.orderOut()
    let panel = pillPanel ?? makeConfiguredPanel(notes: false)
    pillPanel = panel
    let view = MeetingLivePillView(
      startedAt: startedAt,
      onNotes: { [weak self] in self?.expandToNotes() },
      onStop: { [weak self] in self?.stopRecording() },
      onHide: { [weak self] in self?.hideForCurrentMeeting() })
    if let hosting = pillHosting {
      hosting.rootView = view
    } else {
      let hosting = NSHostingView<MeetingLivePillView?>(rootView: view)
      let container = NSView(
        frame: CGRect(origin: .zero, size: MeetingLiveOverlayGeometry.pillSize))
      hosting.frame = container.bounds
      hosting.autoresizingMask = [.width, .height]
      container.addSubview(hosting)
      panel.contentView = container
      pillHosting = hosting
    }
    placeAndShow(panel, size: MeetingLiveOverlayGeometry.pillSize)
    surface = .pill(meetingID: meetingID, startedAt: startedAt)
  }

  private func presentNotes(meetingID: UUID, startedAt: Date) {
    pillHosting?.rootView = nil
    pillPanel?.orderOut()
    let panel = notesPanel ?? makeConfiguredPanel(notes: true)
    notesPanel = panel
    let view = MeetingLiveNotesOverlayView(
      meetingID: meetingID,
      startedAt: startedAt,
      notes: deps.notes,
      currentMs: { [deps] in deps.elapsedMs(startedAt) },
      onCollapse: { [weak self] in self?.collapseToPill() },
      onOpenInHistory: { [weak self] in self?.openInHistory() },
      onStop: { [weak self] in self?.stopRecording() },
      onHide: { [weak self] in self?.hideForCurrentMeeting() })
    if let hosting = notesHosting {
      hosting.rootView = view
    } else {
      let hosting = NSHostingView<MeetingLiveNotesOverlayView?>(rootView: view)
      let container = NSView(
        frame: CGRect(origin: .zero, size: MeetingLiveOverlayGeometry.notesSize))
      hosting.frame = container.bounds
      hosting.autoresizingMask = [.width, .height]
      container.addSubview(hosting)
      panel.contentView = container
      notesHosting = hosting
    }
    placeAndShow(panel, size: MeetingLiveOverlayGeometry.notesSize)
    surface = .notes(meetingID: meetingID, startedAt: startedAt)
  }

  private func makeConfiguredPanel(notes: Bool) -> any OverlayPanelDriving {
    let panel = notes ? deps.makeNotesPanel() : deps.makePillPanel()
    panel.level = .floating
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.isMovableByWindowBackground = true
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    // Best effort only (Apple: not guaranteed on full-display shares; disclosed in Settings).
    panel.sharingType = .none
    panel.setAccessibilityIdentifier(
      notes ? "meetings.liveOverlay.notes" : "meetings.liveOverlay.pill")
    panel.onMove = { [weak self, weak panel] frame in
      guard let self, !self.suppressingMoveSave, panel?.isVisible == true else { return }
      let encoded = MeetingLiveOverlayGeometry.encodeOrigin(frame.origin)
      if !encoded.isEmpty, self.deps.settings.meetingLiveOverlayOrigin != encoded {
        self.deps.settings.meetingLiveOverlayOrigin = encoded
      }
    }
    return panel
  }

  private func placeAndShow(_ panel: any OverlayPanelDriving, size: CGSize) {
    let preferred = MeetingLiveOverlayGeometry.decodeOrigin(deps.settings.meetingLiveOverlayOrigin)
    let origin = MeetingLiveOverlayGeometry.clampedOrigin(
      preferred: preferred, size: size, visibleFrames: deps.visibleFrames())
    suppressingMoveSave = true
    panel.setFrame(CGRect(origin: origin, size: size), display: true)
    suppressingMoveSave = false
    panel.orderFrontRegardless()
  }
}
