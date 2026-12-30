import EnviousWisprCore
import SwiftUI

/// Compact draggable live recording pill (#5746).
struct MeetingLivePillView: View {
  let startedAt: Date
  let onNotes: @MainActor () -> Void
  let onStop: @MainActor () -> Void
  let onHide: @MainActor () -> Void

  var body: some View {
    HStack(spacing: DesignSpacing.md) {
      MeetingLiveTimerLabel(startedAt: startedAt)
      Spacer(minLength: DesignSpacing.xs)
      Button(action: onNotes) {
        Label(
          String(
            localized: "Notes", comment: "Meeting live overlay pill: opens the Notes Overlay."),
          systemImage: "note.text"
        )
        .labelStyle(.iconOnly)
        .frame(width: 26, height: 26)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(
        String(
          localized: "Open notes overlay",
          comment: "Meeting live overlay pill: tooltip for Notes button.")
      )
      .accessibilityIdentifier("meetings.liveOverlay.openNotes")

      Button(action: onStop) {
        Image(systemName: "stop.fill")
          .foregroundStyle(.stError)
          .frame(width: 26, height: 26)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(
        String(
          localized: "Stop recording",
          comment: "Meeting live overlay: stops the active meeting recording.")
      )
      .accessibilityLabel(
        Text("Stop recording", comment: "Meeting live overlay: stops the active meeting recording.")
      )
      .accessibilityIdentifier("meetings.liveOverlay.stop")

      Button(action: onHide) {
        EnviousCloseGlyph()
          .frame(width: 24, height: 24)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(
        String(
          localized: "Hide overlay",
          comment: "Meeting live overlay: hides the overlay without stopping recording.")
      )
      .accessibilityLabel(
        Text(
          "Hide overlay",
          comment: "Meeting live overlay: hides the overlay without stopping recording.")
      )
      .accessibilityIdentifier("meetings.liveOverlay.hide")
    }
    .padding(.horizontal, DesignSpacing.lg)
    .frame(
      width: MeetingLiveOverlayGeometry.pillSize.width,
      height: MeetingLiveOverlayGeometry.pillSize.height
    )
    .background(.regularMaterial, in: Capsule())
    .overlay(Capsule().strokeBorder(Color.stInputBorder, lineWidth: 1))
  }
}

/// Draggable floating notes card reusing `MeetingNotesBlockEditor` (#5746).
struct MeetingLiveNotesOverlayView: View {
  let meetingID: UUID
  let startedAt: Date
  let notes: any MeetingNotesAccessing
  let currentMs: @MainActor () -> Int?
  let onCollapse: @MainActor () -> Void
  let onOpenInHistory: @MainActor () -> Void
  let onStop: @MainActor () -> Void
  let onHide: @MainActor () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.sm) {
      HStack(spacing: DesignSpacing.sm) {
        MeetingLiveTimerLabel(startedAt: startedAt)
        Spacer(minLength: DesignSpacing.xs)
        Button(action: onCollapse) {
          Image(systemName: "rectangle.compress.vertical")
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(
          String(
            localized: "Collapse to pill",
            comment: "Meeting Notes Overlay: collapses back to the compact pill.")
        )
        .accessibilityLabel(
          Text(
            "Collapse to pill",
            comment: "Meeting Notes Overlay: collapses back to the compact pill.")
        )
        .accessibilityIdentifier("meetings.liveOverlay.collapse")

        Button(action: onOpenInHistory) {
          Image(systemName: "arrow.up.left.and.arrow.down.right")
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(
          String(
            localized: "Open in History",
            comment: "Meeting Notes Overlay: opens this meeting in the main window.")
        )
        .accessibilityLabel(
          Text(
            "Open in History",
            comment: "Meeting Notes Overlay: opens this meeting in the main window.")
        )
        .accessibilityIdentifier("meetings.liveOverlay.openHistory")

        Button(action: onStop) {
          Image(systemName: "stop.fill")
            .foregroundStyle(.stError)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(
          String(
            localized: "Stop recording",
            comment: "Meeting live overlay: stops the active meeting recording.")
        )
        .accessibilityLabel(
          Text(
            "Stop recording", comment: "Meeting live overlay: stops the active meeting recording.")
        )
        .accessibilityIdentifier("meetings.liveOverlay.stop")

        Button(action: onHide) {
          EnviousCloseGlyph()
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(
          String(
            localized: "Hide overlay",
            comment: "Meeting live overlay: hides the overlay without stopping recording.")
        )
        .accessibilityLabel(
          Text(
            "Hide overlay",
            comment: "Meeting live overlay: hides the overlay without stopping recording.")
        )
        .accessibilityIdentifier("meetings.liveOverlay.hide")
      }
      .padding(.horizontal, DesignSpacing.xs)

      MeetingNotesBlockEditor(meetingID: meetingID, notes: notes, currentMs: currentMs)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .padding(DesignSpacing.md)
    .frame(
      width: MeetingLiveOverlayGeometry.notesSize.width,
      height: MeetingLiveOverlayGeometry.notesSize.height
    )
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DesignRadius.xl))
    .overlay(
      RoundedRectangle(cornerRadius: DesignRadius.xl).strokeBorder(
        Color.stInputBorder, lineWidth: 1))
  }
}

private struct MeetingLiveTimerLabel: View {
  let startedAt: Date

  var body: some View {
    TimelineView(.periodic(from: startedAt, by: 1)) { context in
      let seconds = max(0, Int(context.date.timeIntervalSince(startedAt)))
      HStack(spacing: DesignSpacing.sm) {
        Circle()
          .fill(Color.stError)
          .frame(width: 8, height: 8)
          .accessibilityHidden(true)
        Text(verbatim: Self.format(seconds: seconds))
          .font(.stBody.monospacedDigit())
          .foregroundStyle(.stTextPrimary)
      }
    }
  }

  static func format(seconds: Int) -> String {
    let clamped = max(0, seconds)
    let hours = clamped / 3600
    let minutes = (clamped % 3600) / 60
    let secs = clamped % 60
    if hours > 0 {
      return String(format: "%d:%02d:%02d", hours, minutes, secs)
    }
    return String(format: "%02d:%02d", minutes, secs)
  }
}
