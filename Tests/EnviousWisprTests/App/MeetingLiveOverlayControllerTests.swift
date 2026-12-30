import AppKit
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprLivePreview

@Suite("Meeting live overlay controller and narrow strip (#5746)", .tags(.productOutcome))
@MainActor
struct MeetingLiveOverlayControllerTests {
  init() { _ = NSApplication.shared }

  private final class FakePanel: OverlayPanelDriving {
    var frame: CGRect = .zero
    var isVisible = false
    var windowNumber = 1
    var backgroundColor: NSColor?
    var collectionBehavior: NSWindow.CollectionBehavior = []
    var contentView: NSView?
    var hasShadow = false
    var ignoresMouseEvents = false
    var isMovableByWindowBackground = false
    var isOpaque = true
    var isReleasedWhenClosed = true
    var level: NSWindow.Level = .normal
    var sharingType: NSWindow.SharingType = .readOnly
    var onMove: (@MainActor (CGRect) -> Void)?
    var accessibilityID: String?
    var orderOutCount = 0
    var orderFrontCount = 0

    func orderFrontRegardless() {
      isVisible = true
      orderFrontCount += 1
    }
    func orderOut() {
      isVisible = false
      orderOutCount += 1
    }
    func setAccessibilityIdentifier(_ identifier: String?) { accessibilityID = identifier }
    func setFrame(_ frame: CGRect, display: Bool) { self.frame = frame }
    func setFrame(_ frame: CGRect, display: Bool, animate: Bool) { self.frame = frame }
  }

  private final class StubNotes: MeetingNotesAccessing {
    func snapshot(for meetingID: UUID) -> MeetingNotesSnapshot {
      MeetingNotesSnapshot(
        document: MeetingNotesDocument(blocks: []), revision: 0, canEdit: true, saveState: .saved)
    }
    func apply(
      _ edit: MeetingNotesEdit, to meetingID: UUID, expectedRevision: Int, atMs: Int?
    ) -> Bool { true }
    func flush(_ meetingID: UUID) async -> Bool { true }
  }

  private func freshSettings() throws -> SettingsManager {
    let suite = try #require(TestDefaults.suite("ew.tests.5746.overlay.\(UUID().uuidString)"))
    return SettingsManager(defaults: suite)
  }

  @Test(
    "Max Stealth shows nothing; Floating Pill and Notes Overlay reuse one retained panel each with sharingType .none"
  )
  func modeTransitionsAndReuse() throws {
    let settings = try freshSettings()
    var phase: MeetingCoordinator.Phase = .idle
    var pillBuilds = 0
    var notesBuilds = 0
    let pillPanel = FakePanel()
    let notesPanel = FakePanel()
    var stopCalls = 0
    let id1 = UUID()
    let id2 = UUID()
    let start = Date(timeIntervalSince1970: 1_700_000_000)

    let controller = MeetingLiveOverlayController(
      dependencies: .init(
        settings: settings,
        meetingPhase: { phase },
        notes: StubNotes(),
        stopMeeting: { stopCalls += 1 },
        openMeeting: { _ in },
        makePillPanel: {
          pillBuilds += 1
          return pillPanel
        },
        makeNotesPanel: {
          notesBuilds += 1
          return notesPanel
        },
        visibleFrames: { [CGRect(x: 0, y: 0, width: 1440, height: 900)] }))

    // Default Max Stealth shows nothing.
    phase = .recording(meetingID: id1, startedAt: start)
    controller.reconcile()
    #expect(controller.surface == .hidden)
    #expect(pillBuilds == 0 && notesBuilds == 0)

    // Floating Pill opens one retained panel with best-effort sharingType = .none.
    settings.meetingLiveOverlayMode = MeetingLiveOverlayMode.floatingPill.rawValue
    controller.reconcile()
    #expect(controller.surface == .pill(meetingID: id1, startedAt: start))
    #expect(pillPanel.isVisible && pillPanel.sharingType == .none)
    #expect(pillBuilds == 1 && notesBuilds == 0)

    // Expand to Notes Overlay hides Pill and creates one retained Notes panel.
    controller.expandToNotes()
    #expect(controller.surface == .notes(meetingID: id1, startedAt: start))
    #expect(!pillPanel.isVisible && notesPanel.isVisible && notesPanel.sharingType == .none)
    #expect(notesBuilds == 1)

    // Collapse back to Pill reuses Pill panel.
    controller.collapseToPill()
    #expect(controller.surface == .pill(meetingID: id1, startedAt: start))
    #expect(pillPanel.isVisible && !notesPanel.isVisible)
    #expect(pillBuilds == 1 && notesBuilds == 1)

    // Hide hides only the active recording without stopping it.
    controller.hideForCurrentMeeting()
    #expect(controller.surface == .hidden && !pillPanel.isVisible && !notesPanel.isVisible)
    #expect(stopCalls == 0)
    controller.reconcile()
    #expect(controller.surface == .hidden, "stays hidden for the same recording")

    // Stopping resets hidden state so the next recording shows the overlay again.
    phase = .idle
    controller.reconcile()
    phase = .recording(meetingID: id2, startedAt: start)
    controller.reconcile()
    #expect(controller.surface == .pill(meetingID: id2, startedAt: start))
    #expect(pillBuilds == 1, "reuses the retained panel")
  }

  @Test("Saved overlay origin clamps inside visible screen bounds")
  func originClamping() {
    let screen = CGRect(x: 0, y: 0, width: 1280, height: 800)
    let clamped = MeetingLiveOverlayGeometry.clampedOrigin(
      preferred: CGPoint(x: 5000, y: -500),
      size: MeetingLiveOverlayGeometry.pillSize,
      visibleFrames: [screen])
    #expect(clamped.x == screen.maxX - MeetingLiveOverlayGeometry.pillSize.width)
    #expect(clamped.y == screen.minY)
    #expect(MeetingLiveOverlayGeometry.decodeOrigin("120,340") == CGPoint(x: 120, y: 340))
    #expect(MeetingLiveOverlayGeometry.encodeOrigin(CGPoint(x: 120.4, y: 340.6)) == "120,341")
  }

  @Test(
    "Narrow-window live transcript strip hides when preview is off or stopped and shows empty or latest active line"
  )
  func narrowStripGating() {
    let meetingID = UUID()
    let otherID = UUID()
    #expect(
      HistoryMeetingAfterView.narrowLiveStripText(
        for: nil, recordingMeetingID: meetingID) == nil)

    let off = MeetingLiveWords.Transcript(
      meetingID: meetingID,
      lines: [
        LiveWordsAssembler.Line(
          id: "1", track: .microphone, kind: .confirmed, startMs: 0, endMs: 1000,
          text: "stale line", pieces: [])
      ],
      tracks: [.microphone: .init(status: .off(.notSetUp))])
    #expect(
      HistoryMeetingAfterView.narrowLiveStripText(
        for: off, recordingMeetingID: meetingID) == nil)

    let wrongMeeting = MeetingLiveWords.Transcript(
      meetingID: otherID, lines: [], tracks: [.microphone: .init(status: .running)])
    #expect(
      HistoryMeetingAfterView.narrowLiveStripText(
        for: wrongMeeting, recordingMeetingID: meetingID) == nil)

    let emptyActive = MeetingLiveWords.Transcript(
      meetingID: meetingID, lines: [], tracks: [.microphone: .init(status: .starting)])
    #expect(
      HistoryMeetingAfterView.narrowLiveStripText(
        for: emptyActive, recordingMeetingID: meetingID)
        == MeetingsPresentation.emptyLiveWords(emptyActive))

    let active = MeetingLiveWords.Transcript(
      meetingID: meetingID,
      lines: [
        LiveWordsAssembler.Line(
          id: "1", track: .microphone, kind: .confirmed, startMs: 0, endMs: 1000,
          text: "First line", pieces: []),
        LiveWordsAssembler.Line(
          id: "2", track: .callSound, kind: .provisional, startMs: 1000, endMs: 2000,
          text: "  Latest words here  ", pieces: []),
      ],
      tracks: [.callSound: .init(status: .running)])
    #expect(
      HistoryMeetingAfterView.narrowLiveStripText(
        for: active, recordingMeetingID: meetingID)
        == "Latest words here")
  }

  @Test("NotesTextView claims first click and does not drag the Notes Overlay panel")
  func notesTextViewFocusOverrides() {
    let view = NotesTextView()
    #expect(view.mouseDownCanMoveWindow == false)
    #expect(view.acceptsFirstMouse(for: nil) == true)
  }

  @Test("Changing the overlay mode clears session collapse, expand, and hide overrides")
  func modeChangeClearsSessionOverride() {
    let meetingID = UUID()
    let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
    let suite = UserDefaults(suiteName: "ew.tests.5746.override.\(UUID().uuidString)")!
    let settings = SettingsManager(defaults: suite)
    settings.meetingLiveOverlayMode = MeetingLiveOverlayMode.notesOverlay.rawValue
    var phase: MeetingCoordinator.Phase = .recording(meetingID: meetingID, startedAt: startedAt)
    let controller = MeetingLiveOverlayController(
      dependencies: .init(
        settings: settings,
        meetingPhase: { phase },
        notes: StubNotes(),
        stopMeeting: { phase = .idle },
        openMeeting: { _ in },
        makePillPanel: { FakePanel() },
        makeNotesPanel: { FakePanel() },
        visibleFrames: { [CGRect(x: 0, y: 0, width: 1440, height: 900)] }))

    controller.reconcile()
    #expect(controller.surface == .notes(meetingID: meetingID, startedAt: startedAt))

    // Collapse -> Max Stealth -> Notes Overlay must restore Notes Overlay, not stale pill.
    controller.collapseToPill()
    #expect(controller.surface == .pill(meetingID: meetingID, startedAt: startedAt))
    settings.meetingLiveOverlayMode = MeetingLiveOverlayMode.maxStealth.rawValue
    controller.reconcile()
    #expect(controller.surface == .hidden)
    settings.meetingLiveOverlayMode = MeetingLiveOverlayMode.notesOverlay.rawValue
    controller.reconcile()
    #expect(controller.surface == .notes(meetingID: meetingID, startedAt: startedAt))

    // Hide -> switch mode must show the newly selected mode.
    controller.hideForCurrentMeeting()
    #expect(controller.surface == .hidden)
    settings.meetingLiveOverlayMode = MeetingLiveOverlayMode.floatingPill.rawValue
    controller.reconcile()
    #expect(controller.surface == .pill(meetingID: meetingID, startedAt: startedAt))
  }
}
