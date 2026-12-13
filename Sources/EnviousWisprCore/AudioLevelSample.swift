import Foundation

/// #5354: one voice-level reading and when it was taken. Capture produces it
/// (`AudioCaptureManager.ingestSamples`) and the recording pill reads it; it
/// lives in Core because the overlay does not import the audio module.
///
/// `capturedAt` is the system uptime (`ProcessInfo.systemUptime`, monotonic) at
/// which the buffer that produced `level` was ingested. It advances once per
/// buffer, never per read. The pill's lips move only when it advances, so a
/// level that stays stored after the buffers stop (a pause, a gap) is not
/// mistaken for new speech and the lips settle. `.none` means no reading:
/// level 0, time 0.
public struct AudioLevelSample: Sendable, Equatable {
  public let level: Float
  public let capturedAt: TimeInterval

  public init(level: Float, capturedAt: TimeInterval) {
    self.level = level
    self.capturedAt = capturedAt
  }

  public static let none = AudioLevelSample(level: 0, capturedAt: 0)
}
