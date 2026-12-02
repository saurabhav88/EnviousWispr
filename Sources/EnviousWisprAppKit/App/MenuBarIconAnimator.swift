import AppKit
import CoreGraphics

/// Cancellation handle for a scheduled menu bar animation timer (#5031).
@MainActor
protocol MenuBarAnimationTimerHandle: AnyObject {
  func invalidate()
}

@MainActor
private final class RunLoopTimerHandle: MenuBarAnimationTimerHandle {
  private var timer: Timer?

  init(
    interval: TimeInterval,
    tolerance: TimeInterval,
    repeats: Bool,
    handler: @escaping @MainActor () -> Void
  ) {
    let created = Timer(timeInterval: interval, repeats: repeats) { _ in
      MainActor.assumeIsolated {
        handler()
      }
    }
    created.tolerance = tolerance
    RunLoop.main.add(created, forMode: .default)
    self.timer = created
  }

  func invalidate() {
    timer?.invalidate()
    timer = nil
  }
}

/// Manages animated menu bar icon states using Core Graphics rendering.
///
/// Five states: idle (static grey lips), recording (static rainbow lips),
/// processing (rotating rainbow spectrum wheel), error (static red lips),
/// updatePending (soft-gold lips with a periodic gold wave travelling outward — the
/// "update waiting" cue, #1019/#5031), meeting (#4116: grey lips with a rainbow wave moving
/// left to right; one still half-coloured frame under Reduce Motion). Recording is
/// static, not audio-reactive — the on-screen recording overlay already shows a legible
/// audio-reactive meter; at menu-bar-icon size that reactivity only read as the icon
/// randomly looking smaller.
@MainActor
final class MenuBarIconAnimator {

  enum IconState: Equatable {
    case idle
    case recording
    case processing
    case error
    /// #1019: an update is downloaded/available and waiting to install. An
    /// idle-with-update display variant — the controller selects it only inside
    /// the idle branch of its icon-state mapping, so it never overrides
    /// recording / processing / error / warning.
    case updatePending
    /// #3972: a meeting is recording. The only always-visible sign of it: grey lips with a
    /// rainbow wave (#4116, founder 2026-10-26; replaced R47's monochrome halo), no pill or window.
    case meeting
  }

  typealias TimerScheduler = @MainActor (
    _ interval: TimeInterval,
    _ tolerance: TimeInterval,
    _ repeats: Bool,
    _ handler: @escaping @MainActor () -> Void
  ) -> any MenuBarAnimationTimerHandle

  // #5031: Option B update-pending cadence — 13 sweep frames at 10 fps (1.3s) over a soft-gold
  // floor, then a 2.7s rest on the still frame (4.0s nominal cycle: 13 sweep callbacks + 1 rest-end
  // callback).
  static let updateSweepFrameCount = 13
  static let updateSweepFrameInterval: TimeInterval = 0.1
  static let updateSweepFrameTolerance: TimeInterval = 0.02
  static let updateRestInterval: TimeInterval = 2.7
  static let updateRestTolerance: TimeInterval = 0.3
  static let updateRestFloorTint: CGFloat = 0.32
  static let updateStaticReduceMotionTint: CGFloat = 0.6

  static let screenLockedNotification = Notification.Name("com.apple.screenIsLocked")
  static let screenUnlockedNotification = Notification.Name("com.apple.screenIsUnlocked")

  private let workspaceNotificationCenter: NotificationCenter
  private let distributedNotificationCenter: NotificationCenter
  private let shouldReduceMotion: @MainActor () -> Bool
  private let isDisplayAsleepProvider: @MainActor () -> Bool?
  private let isScreenLockedProvider: @MainActor () -> Bool?
  private let timerScheduler: TimerScheduler

  private weak var button: NSStatusBarButton?
  private var idleImage: NSImage?
  private var recordingImage: NSImage?
  private var errorImage: NSImage?
  private var timerHandle: (any MenuBarAnimationTimerHandle)?
  private var timerGeneration: UInt64 = 0
  private(set) var currentState: IconState = .idle

  // Processing rotation angle (degrees)
  private var rotationAngle: Double = 0

  // #5031: update-pending cached sRGB raster frames and sweep state.
  private var updateSweepFrameIndex = 0
  private var updatePendingSweepFrames: [NSImage]?
  private var updatePendingRestImage: NSImage?
  private var updatePendingStaticImage: NSImage?

  // #4116: meeting wave phase (0…1 per sweep).
  private var meetingPhase: Double = 0

  // #5172: timed `.processing` (120 slots of 3°) and `.meeting` (40 slots) frames reuse lazily
  // built 1x/2x bitmaps. Entry, reset and Reduce Motion images stay on the legacy renderers.
  static let meetingFrameCount = 40
  /// Last meeting tick certified pixel-identical to the legacy accumulated phase (3 h at 20 fps);
  /// later ticks render the legacy frame.
  static let meetingCertifiedTicks = 216_000
  private var meetingTickOrdinal = 0
  private var processingFrames: [Int: NSImage] = [:]
  private var meetingFrames: [Int: NSImage] = [:]
  /// Test seam: timed-frame rasterization fails, so the legacy frame is shown instead.
  var timedRasterFailsForTesting = false

  // #5031: independent visibility flags and observer tokens, cleaned up in `isolated deinit`.
  private var isSystemAsleep = false
  private var isDisplayAsleep = false
  private var isScreenLocked = false
  /// The Reduce Motion value most recently applied to `.updatePending` (`nil` outside that state).
  /// Deduplicating against the APPLIED value (not merely the last observer sample) prevents a
  /// timer tick that observes a live Reduce Motion flip ahead of the notification from stranding
  /// the icon if Reduce Motion flips back before the notification arrives.
  private var appliedUpdateReduceMotion: Bool?
  private var workspaceObservers: [NSObjectProtocol] = []
  private var distributedObservers: [NSObjectProtocol] = []

  private var isDisplayPaused: Bool {
    isSystemAsleep || isDisplayAsleep || isScreenLocked
  }

  /// #ffd700 — the "pending" semantic gold.
  private static let goldColor = (r: CGFloat(1.0), g: CGFloat(0.843), b: CGFloat(0.0))
  /// Mid-grey base the gold washes through.
  private static let greyColor = (r: CGFloat(0.5), g: CGFloat(0.5), b: CGFloat(0.5))
  private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)

  init(
    workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
    distributedNotificationCenter: NotificationCenter = DistributedNotificationCenter.default(),
    shouldReduceMotion: @escaping @MainActor () -> Bool = {
      NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    },
    isDisplayAsleepProvider: @escaping @MainActor () -> Bool? = {
      MenuBarIconAnimator.readAllDisplaysAsleep()
    },
    isScreenLockedProvider: @escaping @MainActor () -> Bool? = {
      MenuBarIconAnimator.readCurrentScreenLocked()
    },
    timerScheduler: @escaping TimerScheduler = { interval, tolerance, repeats, handler in
      RunLoopTimerHandle(
        interval: interval, tolerance: tolerance, repeats: repeats, handler: handler)
    }
  ) {
    self.workspaceNotificationCenter = workspaceNotificationCenter
    self.distributedNotificationCenter = distributedNotificationCenter
    self.shouldReduceMotion = shouldReduceMotion
    self.isDisplayAsleepProvider = isDisplayAsleepProvider
    self.isScreenLockedProvider = isScreenLockedProvider
    self.timerScheduler = timerScheduler
  }

  isolated deinit {
    stopTimer()
    removeObservers()
  }

  // MARK: - Configuration

  /// Call once from setupStatusItem() after creating the button.
  func configure(button: NSStatusBarButton) {
    removeObservers()
    self.button = button
    self.idleImage = Self.renderIdleLips()
    self.recordingImage = renderRecordingLips()
    self.errorImage = renderErrorLips()
    setButtonImage(self.idleImage)

    self.appliedUpdateReduceMotion = nil
    self.isSystemAsleep = false
    self.isDisplayAsleep = isDisplayAsleepProvider() ?? false
    self.isScreenLocked = isScreenLockedProvider() ?? false

    installObservers()
  }

  private func installObservers() {
    // #1019/#5031: re-render on live Reduce Motion changes; deduplicate against the Reduce Motion
    // state currently applied to `.updatePending` so unrelated accessibility notifications do not
    // interrupt active sweeps or rests.
    workspaceObservers.append(
      workspaceNotificationCenter.addObserver(
        forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          let reduceMotionNow = self.shouldReduceMotion()
          switch self.currentState {
          case .updatePending:
            guard self.appliedUpdateReduceMotion != reduceMotionNow else { return }
            self.restartUpdatePendingForReduceMotionChange()
          case .meeting:
            self.stopTimer()
            self.meetingPhase = 0
            self.meetingTickOrdinal = 0
            self.startMeetingWave()
          case .idle, .recording, .processing, .error:
            return
          }
        }
      })

    // #5031: track system sleep, display sleep, and screen lock independently across all states;
    // apply pause/resume side effects only while `.updatePending` is active.
    workspaceObservers.append(
      workspaceNotificationCenter.addObserver(
        forName: NSWorkspace.willSleepNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.updateVisibilityState { $0.isSystemAsleep = true }
        }
      })

    workspaceObservers.append(
      workspaceNotificationCenter.addObserver(
        forName: NSWorkspace.didWakeNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.updateVisibilityState { animator in
            animator.isSystemAsleep = false
            // Refresh actual display sleep without assuming the display woke; retain last known
            // display state if the snapshot is unknown so the next display event updates it.
            if let displaysAsleep = animator.isDisplayAsleepProvider() {
              animator.isDisplayAsleep = displaysAsleep
            }
          }
        }
      })

    workspaceObservers.append(
      workspaceNotificationCenter.addObserver(
        forName: NSWorkspace.screensDidSleepNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.updateVisibilityState { $0.isDisplayAsleep = true }
        }
      })

    workspaceObservers.append(
      workspaceNotificationCenter.addObserver(
        forName: NSWorkspace.screensDidWakeNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.updateVisibilityState { $0.isDisplayAsleep = false }
        }
      })

    distributedObservers.append(
      distributedNotificationCenter.addObserver(
        forName: Self.screenLockedNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.updateVisibilityState { $0.isScreenLocked = true }
        }
      })

    distributedObservers.append(
      distributedNotificationCenter.addObserver(
        forName: Self.screenUnlockedNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.updateVisibilityState { $0.isScreenLocked = false }
        }
      })
  }

  private func removeObservers() {
    for observer in workspaceObservers {
      workspaceNotificationCenter.removeObserver(observer)
    }
    workspaceObservers.removeAll()
    for observer in distributedObservers {
      distributedNotificationCenter.removeObserver(observer)
    }
    distributedObservers.removeAll()
  }

  private func updateVisibilityState(_ mutate: (MenuBarIconAnimator) -> Void) {
    let wasPaused = isDisplayPaused
    mutate(self)
    let isNowPaused = isDisplayPaused
    guard isNowPaused != wasPaused, currentState == .updatePending else { return }
    // If Reduce Motion 0.6 still is already applied and still enabled, nothing changes.
    if appliedUpdateReduceMotion == true && shouldReduceMotion() { return }
    startUpdatePendingAnimation()
  }

  private func setButtonImage(_ image: NSImage?) {
    guard let button else { return }
    if button.image !== image {
      button.image = image
    }
  }

  // MARK: - State Transitions

  /// Transition to a new icon state. Guards against redundant transitions.
  func transition(to newState: IconState) {
    guard newState != currentState else { return }
    stopTimer()
    if currentState == .updatePending {
      appliedUpdateReduceMotion = nil
    }
    currentState = newState

    switch newState {
    case .idle:
      setButtonImage(idleImage)
    case .recording:
      setButtonImage(recordingImage)
    case .processing:
      rotationAngle = 0
      startProcessingAnimation()
    case .error:
      setButtonImage(errorImage)
    case .updatePending:
      updateSweepFrameIndex = 0
      startUpdatePendingAnimation()
    case .meeting:
      meetingPhase = 0
      meetingTickOrdinal = 0
      startMeetingWave()
    }
  }

  /// Re-apply the update-pending cue when reduce-motion toggles while it is the
  /// current state (the new transition guard would otherwise no-op a same-state
  /// re-entry).
  private func restartUpdatePendingForReduceMotionChange() {
    stopTimer()
    updateSweepFrameIndex = 0
    startUpdatePendingAnimation()
  }

  // MARK: - Timer Management

  private func stopTimer() {
    timerGeneration &+= 1
    timerHandle?.invalidate()
    timerHandle = nil
  }

  // MARK: - Processing Animation (spectrum wheel, rotating, ~15fps)

  private func startProcessingAnimation() {
    setButtonImage(Self.renderProcessingWheel(angle: rotationAngle))

    startFrameTimer(interval: 1.0 / 15.0, state: .processing) { animator in
      animator.rotationAngle += 3.0  // 360° / 8s / 15fps = 3° per frame
      if animator.rotationAngle >= 360 { animator.rotationAngle -= 360 }
      animator.setButtonImage(animator.processingFrame())
    }
  }

  /// #5172: arms a repeating zero-tolerance frame timer. A callback from a superseded generation
  /// does nothing; one that outlives its button or state stops its own timer.
  private func startFrameTimer(
    interval: TimeInterval, state: IconState,
    tick: @escaping @MainActor (MenuBarIconAnimator) -> Void
  ) {
    let expectedGeneration = timerGeneration
    timerHandle = timerScheduler(interval, 0, true) { [weak self] in
      guard let self, self.timerGeneration == expectedGeneration else { return }
      guard self.button != nil, self.currentState == state else {
        self.stopTimer()
        return
      }
      tick(self)
    }
  }

  /// The cached bitmap for the current angle (exact multiples of 3°), else the legacy frame.
  private func processingFrame() -> NSImage {
    let slot = Int(rotationAngle / 3)
    if let cached = processingFrames[slot] { return cached }
    let angle = rotationAngle
    guard
      let image = timedRaster(
        flipped: false,
        draw: {
          Self.drawProcessingWheel(in: $0, width: $1, angle: angle)
        })
    else { return Self.renderProcessingWheel(angle: angle) }
    processingFrames[slot] = image
    return image
  }

  /// The cached bitmap for the current tick's slot inside the certified window, else the legacy
  /// frame at the accumulated phase.
  private func meetingFrame() -> NSImage {
    let slot = meetingTickOrdinal % Self.meetingFrameCount
    if meetingTickOrdinal <= Self.meetingCertifiedTicks {
      if let cached = meetingFrames[slot] { return cached }
      let intensities = (0..<9).map {
        Self.meetingWaveIntensity(column: $0, phase: Double(slot) / Double(Self.meetingFrameCount))
      }
      if let image = timedRaster(
        flipped: true,
        draw: {
          Self.drawRainbowLips(in: $0, width: $1, intensities: intensities, alpha: 0.95)
        })
      {
        meetingFrames[slot] = image
        return image
      }
    }
    return Self.meetingWaveFrame(phase: meetingPhase, reduceMotion: false)
  }

  private func timedRaster(flipped: Bool, draw: (CGContext, CGFloat) -> Void) -> NSImage? {
    timedRasterFailsForTesting ? nil : Self.renderRasterFrame(flipped: flipped, draw: draw)
  }

  // MARK: - Update-pending Animation (#1019/#5031, Option B: 10fps sweep + 2.7s rest)

  /// #1019/#5031: soft-gold lips with a periodic gold wave sweeping outward from
  /// the center column (1.3s sweep at 10fps, then 2.7s rest with zero ticks).
  /// Reads `shouldReduceMotion()` once per transition (single snapshot) and records
  /// `appliedUpdateReduceMotion` alongside the matching icon/timer state. Reduce Motion
  /// takes precedence (0.6 static gold still, zero timers), followed by display/system
  /// sleep or screen lock (0.32 soft-gold still, zero timers).
  private func startUpdatePendingAnimation() {
    stopTimer()
    guard button != nil, currentState == .updatePending else { return }

    let reduceMotion = shouldReduceMotion()
    if reduceMotion {
      appliedUpdateReduceMotion = true
      applyUpdatePendingImage(resolvedUpdatePendingStaticImage())
      return
    }

    appliedUpdateReduceMotion = false
    if isDisplayPaused {
      applyUpdatePendingImage(resolvedUpdatePendingRestImage())
      return
    }

    guard let frames = resolvedUpdatePendingSweepFrames(), !frames.isEmpty else {
      applyUpdatePendingImage(resolvedUpdatePendingRestImage())
      return
    }

    startUpdatePendingSweep(frames: frames)
  }

  private func startUpdatePendingSweep(frames: [NSImage]) {
    stopTimer()
    updateSweepFrameIndex = 0
    setButtonImage(frames[0])

    let expectedGeneration = timerGeneration
    timerHandle = timerScheduler(
      Self.updateSweepFrameInterval, Self.updateSweepFrameTolerance, true
    ) { [weak self] in
      guard let self else { return }
      guard self.timerGeneration == expectedGeneration,
        self.button != nil,
        self.currentState == .updatePending
      else {
        if self.timerGeneration == expectedGeneration {
          self.stopTimer()
        }
        return
      }
      if self.isDisplayPaused || self.shouldReduceMotion() {
        self.startUpdatePendingAnimation()
        return
      }

      self.updateSweepFrameIndex += 1
      if self.updateSweepFrameIndex < frames.count {
        self.setButtonImage(frames[self.updateSweepFrameIndex])
      } else {
        self.enterUpdatePendingRest()
      }
    }
  }

  private func enterUpdatePendingRest() {
    stopTimer()
    guard button != nil, currentState == .updatePending else { return }
    guard let restImage = resolvedUpdatePendingRestImage() else {
      applyUpdatePendingImage(nil)
      return
    }
    setButtonImage(restImage)

    let expectedGeneration = timerGeneration
    timerHandle = timerScheduler(
      Self.updateRestInterval, Self.updateRestTolerance, false
    ) { [weak self] in
      guard let self else { return }
      guard self.timerGeneration == expectedGeneration,
        self.button != nil,
        self.currentState == .updatePending
      else {
        if self.timerGeneration == expectedGeneration {
          self.stopTimer()
        }
        return
      }
      self.startUpdatePendingAnimation()
    }
  }

  private func applyUpdatePendingImage(_ image: NSImage?) {
    if let image {
      setButtonImage(image)
      return
    }
    // Required still failed to render: retain the last valid update cue if already displayed,
    // otherwise fall back to the cached idle image and leave animation stopped.
    if let current = button?.image, isCachedUpdatePendingImage(current) {
      return
    }
    if let idleImage {
      setButtonImage(idleImage)
    }
  }

  private func isCachedUpdatePendingImage(_ image: NSImage) -> Bool {
    if let rest = updatePendingRestImage, rest === image { return true }
    if let still = updatePendingStaticImage, still === image { return true }
    if let frames = updatePendingSweepFrames, frames.contains(where: { $0 === image }) {
      return true
    }
    return false
  }

  // MARK: - Meeting wave (#4116, ~20fps, one sweep every 2 s)

  /// Per-column rainbow colours, shared by the recording lips and the meeting wave. They match
  /// RainbowLipsIcon in `App/Brand/RainbowLipsIcon.swift`.
  private static let upperLipRainbow: [(r: CGFloat, g: CGFloat, b: CGFloat)] = [
    (1.0, 0.165, 0.251), (1.0, 0.549, 0.0), (1.0, 0.843, 0.0),
    (0.678, 1.0, 0.184), (0.0, 0.98, 0.604), (0.0, 1.0, 1.0),
    (0.118, 0.565, 1.0), (0.255, 0.412, 0.882), (0.541, 0.169, 0.886),
  ]
  private static let lowerLipRainbow: [(r: CGFloat, g: CGFloat, b: CGFloat)] = [
    (0.255, 0.412, 0.882), (0.118, 0.565, 1.0), (0.0, 1.0, 1.0),
    (0.0, 0.98, 0.604), (0.678, 1.0, 0.184), (1.0, 0.843, 0.0),
    (1.0, 0.549, 0.0), (1.0, 0.165, 0.251), (0.541, 0.169, 0.886),
  ]

  /// Reduce Motion: every bar half way between grey and its rainbow colour.
  static let meetingStillIntensity: CGFloat = 0.5

  /// How far column `column` (0…8) has moved from grey toward its rainbow colour at `phase`
  /// (0…1 per sweep). Squared so the lit band is narrow and the wave reads as moving right.
  static func meetingWaveIntensity(column: Int, phase: Double) -> CGFloat {
    let value = 0.5 + 0.5 * sin(2 * .pi * (Double(column) / 9 - phase))
    return CGFloat(value * value)
  }

  /// One meeting frame; the live wave and its Reduce Motion still frame both come from here.
  static func meetingWaveFrame(phase: Double, reduceMotion: Bool) -> NSImage {
    let intensities = (0..<9).map {
      reduceMotion ? meetingStillIntensity : meetingWaveIntensity(column: $0, phase: phase)
    }
    return renderMeetingWave(intensities: intensities)
  }

  private func startMeetingWave() {
    let reduceMotion = shouldReduceMotion()
    setButtonImage(Self.meetingWaveFrame(phase: meetingPhase, reduceMotion: reduceMotion))
    guard !reduceMotion else { return }

    startFrameTimer(interval: 1.0 / 20.0, state: .meeting) { animator in
      // 2 s sweep at 20fps → 40 frames per sweep.
      animator.meetingTickOrdinal += 1
      animator.meetingPhase += 1.0 / 40.0
      if animator.meetingPhase >= 1.0 { animator.meetingPhase -= 1.0 }
      animator.setButtonImage(animator.meetingFrame())
    }
  }

  /// The meeting wave: grey lips, each bar blended toward its rainbow colour by its intensity.
  /// Not a template: the update cue's mid-grey is what keeps it readable on light and dark bars.
  static func renderMeetingWave(intensities: [CGFloat]) -> NSImage {
    renderRainbowLips(intensities: intensities, alpha: 0.95)
  }

  // MARK: - Core Graphics Rendering

  /// Render rainbow lip bars at full height (static — see class doc for why
  /// this isn't audio-reactive). Bar geometry and colors match RainbowLipsIcon
  /// in `App/Brand/RainbowLipsIcon.swift`.
  private func renderRecordingLips() -> NSImage {
    Self.renderRainbowLips(intensities: Array(repeating: 1, count: 9), alpha: 1)
  }

  /// Shared rainbow renderer: column `i`'s upper and lower bar are filled with the mid-grey
  /// blended toward their rainbow colours by `intensities[i]` (1 = the full rainbow).
  private static func renderRainbowLips(intensities: [CGFloat], alpha: CGFloat) -> NSImage {
    precondition(intensities.count == 9)
    return NSImage(size: NSSize(width: 22, height: 22), flipped: true) { rect in
      guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
      drawRainbowLips(in: ctx, width: rect.width, intensities: intensities, alpha: alpha)
      return true
    }
  }

  private static func drawRainbowLips(
    in ctx: CGContext, width: CGFloat, intensities: [CGFloat], alpha: CGFloat
  ) {
    let scale = width / 64.0
    let barWidth: CGFloat = 4.5 * scale
    let cornerRadius: CGFloat = 1.5 * scale
    ctx.translateBy(x: 0, y: Self.lipsVerticalCenteringOffset * scale)

    for (bars, colours) in [
      (Self.upperLipBars, Self.upperLipRainbow), (Self.lowerLipBars, Self.lowerLipRainbow),
    ] {
      for (i, bar) in bars.enumerated() {
        let colour = colours[i]
        let t = intensities[i]
        ctx.setFillColor(
          CGColor(
            red: Self.greyColor.r + (colour.r - Self.greyColor.r) * t,
            green: Self.greyColor.g + (colour.g - Self.greyColor.g) * t,
            blue: Self.greyColor.b + (colour.b - Self.greyColor.b) * t,
            alpha: alpha))
        let barRect = CGRect(
          x: bar.x * scale, y: bar.y * scale, width: barWidth, height: bar.h * scale)
        ctx.addPath(
          CGPath(
            roundedRect: barRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius,
            transform: nil))
        ctx.fillPath()
      }
    }
  }

  /// Render idle lips — same 9+9 bar geometry as recording/error lips, but monochrome.
  /// Uses black at 0.65 alpha so macOS template rendering inverts correctly for dark/light mode.
  /// Static so the Setup film can draw the same icon (#4528).
  static func renderIdleLips() -> NSImage {
    let size = NSSize(width: 22, height: 22)
    let image = NSImage(size: size, flipped: true) { rect in
      guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

      let scale = rect.width / 64.0
      let barWidth: CGFloat = 4.5 * scale
      let cornerRadius: CGFloat = 1.5 * scale
      let fill = CGColor(red: 0, green: 0, blue: 0, alpha: 0.65)
      ctx.translateBy(x: 0, y: Self.lipsVerticalCenteringOffset * scale)

      let upperBars: [(x: CGFloat, y: CGFloat, h: CGFloat)] = [
        (4, 22.25, 5), (10, 17.6375, 8), (16, 12.04, 12),
        (22, 16.96, 9), (28, 21.5575, 6), (34, 16.96, 9),
        (40, 12.04, 12), (46, 17.6375, 8), (52, 22.25, 5),
      ]

      let lowerBars: [(x: CGFloat, y: CGFloat, h: CGFloat)] = [
        (4, 30.25, 5), (10, 28.6375, 9), (16, 27.04, 12),
        (22, 28.96, 15), (28, 30.5575, 17), (34, 28.96, 15),
        (40, 27.04, 12), (46, 28.6375, 9), (52, 30.25, 5),
      ]

      ctx.setFillColor(fill)

      for bar in upperBars {
        let barRect = CGRect(
          x: bar.x * scale, y: bar.y * scale, width: barWidth, height: bar.h * scale)
        let path = CGPath(
          roundedRect: barRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius,
          transform: nil)
        ctx.addPath(path)
        ctx.fillPath()
      }

      for bar in lowerBars {
        let barRect = CGRect(
          x: bar.x * scale, y: bar.y * scale, width: barWidth, height: bar.h * scale)
        let path = CGPath(
          roundedRect: barRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius,
          transform: nil)
        ctx.addPath(path)
        ctx.fillPath()
      }

      return true
    }
    image.isTemplate = true
    return image
  }

  /// Render error lips — same geometry as recording but all bars in red.
  private func renderErrorLips() -> NSImage {
    let size = NSSize(width: 22, height: 22)
    return NSImage(size: size, flipped: true) { rect in
      guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

      let scale = rect.width / 64.0
      let barWidth: CGFloat = 4.5 * scale
      let cornerRadius: CGFloat = 1.5 * scale
      let red = CGColor(red: 1.0, green: 0.165, blue: 0.251, alpha: 0.9)  // #ff2a40 at 0.9 opacity
      ctx.translateBy(x: 0, y: Self.lipsVerticalCenteringOffset * scale)

      let upperBars: [(x: CGFloat, y: CGFloat, h: CGFloat)] = [
        (4, 22.25, 5), (10, 17.6375, 8), (16, 12.04, 12),
        (22, 16.96, 9), (28, 21.5575, 6), (34, 16.96, 9),
        (40, 12.04, 12), (46, 17.6375, 8), (52, 22.25, 5),
      ]

      let lowerBars: [(x: CGFloat, y: CGFloat, h: CGFloat)] = [
        (4, 30.25, 5), (10, 28.6375, 9), (16, 27.04, 12),
        (22, 28.96, 15), (28, 30.5575, 17), (34, 28.96, 15),
        (40, 27.04, 12), (46, 28.6375, 9), (52, 30.25, 5),
      ]

      ctx.setFillColor(red)

      for bar in upperBars {
        let barRect = CGRect(
          x: bar.x * scale, y: bar.y * scale, width: barWidth, height: bar.h * scale)
        let path = CGPath(
          roundedRect: barRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius,
          transform: nil)
        ctx.addPath(path)
        ctx.fillPath()
      }

      for bar in lowerBars {
        let barRect = CGRect(
          x: bar.x * scale, y: bar.y * scale, width: barWidth, height: bar.h * scale)
        let path = CGPath(
          roundedRect: barRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius,
          transform: nil)
        ctx.addPath(path)
        ctx.fillPath()
      }

      return true
    }
  }

  /// Render the processing spectrum wheel rotated by `angle` degrees.
  /// Bar geometry and colors match SpectrumWheelIcon in `App/Brand/SpectrumWheelIcon.swift`.
  static func renderProcessingWheel(angle: Double) -> NSImage {
    let size = NSSize(width: 22, height: 22)
    return NSImage(size: size, flipped: false) { rect in
      guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
      drawProcessingWheel(in: ctx, width: rect.width, angle: angle)
      return true
    }
  }

  private static func drawProcessingWheel(in ctx: CGContext, width: CGFloat, angle: Double) {
    let scale = width / 64.0
    let barWidth: CGFloat = 4 * scale
    let cornerRadius: CGFloat = 2 * scale
    let center = width / 2.0

    // 12 radial bars — from SpectrumWheelIcon.bars
    let bars:
      [(deg: Double, yOffset: CGFloat, height: CGFloat, r: CGFloat, g: CGFloat, b: CGFloat)] = [
        (0, 4, 14, 1.0, 0.176, 0.333),
        (30, 7, 10, 1.0, 0.624, 0.039),
        (60, 5, 12, 1.0, 0.839, 0.039),
        (90, 8, 9, 0.188, 0.82, 0.345),
        (120, 4, 14, 0.204, 0.78, 0.349),
        (150, 6, 11, 0.196, 0.847, 0.745),
        (180, 5, 13, 0.392, 0.824, 1.0),
        (210, 8, 9, 0.039, 0.518, 1.0),
        (240, 4, 14, 0.369, 0.361, 0.902),
        (270, 6, 12, 0.749, 0.353, 0.949),
        (300, 7, 10, 1.0, 0.176, 0.333),
        (330, 5, 13, 1.0, 0.624, 0.039),
      ]

    let rotationRad = angle * .pi / 180.0

    for bar in bars {
      ctx.saveGState()

      // Translate to center, apply rotation, then bar's own angle
      ctx.translateBy(x: center, y: center)
      ctx.rotate(by: CGFloat(rotationRad + bar.deg * .pi / 180.0))

      // Bar extends upward from center: offset from center by yOffset, height is bar.height
      let barH = bar.height * scale
      let barY = bar.yOffset * scale
      let barRect = CGRect(x: -barWidth / 2, y: -(center - barY), width: barWidth, height: barH)

      ctx.setFillColor(CGColor(red: bar.r, green: bar.g, blue: bar.b, alpha: 1))
      let path = CGPath(
        roundedRect: barRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius,
        transform: nil)
      ctx.addPath(path)
      ctx.fillPath()

      ctx.restoreGState()
    }
  }

  /// #5172: 1x (22×22 px) and 2x (44×44 px) sRGB bitmaps of a 22-pt drawing, with the same
  /// point-space transform `NSImage(size:flipped:)` applies, so pixels match the legacy image.
  private static func renderRasterFrame(
    flipped: Bool, draw: (CGContext, CGFloat) -> Void
  ) -> NSImage? {
    guard let colorSpace = sRGBColorSpace else { return nil }
    let pointSize = NSSize(width: 22, height: 22)
    let image = NSImage(size: pointSize)
    for pixelSize in [22, 44] {
      guard
        let ctx = CGContext(
          data: nil, width: pixelSize, height: pixelSize, bitsPerComponent: 8, bytesPerRow: 0,
          space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return nil }
      ctx.scaleBy(x: CGFloat(pixelSize) / 22, y: CGFloat(pixelSize) / 22)
      if flipped {
        ctx.translateBy(x: 0, y: 22)
        ctx.scaleBy(x: 1, y: -1)
      }
      draw(ctx, 22)
      guard let cgImage = ctx.makeImage() else { return nil }
      let rep = NSBitmapImageRep(cgImage: cgImage)
      rep.size = pointSize
      image.addRepresentation(rep)
    }
    return image
  }

  // Shared 9+9 lip geometry (viewBox 0 0 64 64), column index 0…8.
  private static let upperLipBars: [(x: CGFloat, y: CGFloat, h: CGFloat)] = [
    (4, 22.25, 5), (10, 17.6375, 8), (16, 12.04, 12),
    (22, 16.96, 9), (28, 21.5575, 6), (34, 16.96, 9),
    (40, 12.04, 12), (46, 17.6375, 8), (52, 22.25, 5),
  ]
  private static let lowerLipBars: [(x: CGFloat, y: CGFloat, h: CGFloat)] = [
    (4, 30.25, 5), (10, 28.6375, 9), (16, 27.04, 12),
    (22, 28.96, 15), (28, 30.5575, 17), (34, 28.96, 15),
    (40, 27.04, 12), (46, 28.6375, 9), (52, 30.25, 5),
  ]

  /// The 9+9 bar geometry's own ink (y 12.04…47.5575 of the 0…64 viewBox) sits
  /// above the viewBox's vertical center (32), so the drawn icon reads as
  /// sitting slightly high in its menu-bar cell. Shift every draw down by this
  /// much (in viewBox units) to recenter the ink, not the geometry itself —
  /// the overlay's own lip geometry (RecordingOverlayPanel) stays unchanged.
  private static let lipsVerticalCenteringOffset: CGFloat = 2.2

  /// Gold intensity (0…1) for a bar at column index `i` of `count` columns,
  /// given the wave front position. Distance is normalized (0 center, 1 edge);
  /// a narrow band → "near-together" wave; the front overshoots to 1.25 so
  /// there is a brief rest at the baseline before the next sweep.
  private static func waveIntensity(columnIndex i: Int, of count: Int, phase: Double) -> CGFloat {
    let center = CGFloat(count - 1) / 2.0  // 4.0 for 9 columns
    let distance = abs(CGFloat(i) - center) / center
    let front = CGFloat(phase) * 1.25
    let band: CGFloat = 0.22
    return max(0, 1 - abs(distance - front) / band)
  }

  /// Lazily rasterize and cache the 13 Option B sweep frames. Returns nil without
  /// caching if any frame fails to render. Any frame whose clamped bar intensities
  /// equal the uniform rest floor reuses `resolvedUpdatePendingRestImage()` so
  /// entering rest skips a redundant `button.image` assignment (#5031).
  private func resolvedUpdatePendingSweepFrames() -> [NSImage]? {
    if let cached = updatePendingSweepFrames { return cached }
    guard let restImage = resolvedUpdatePendingRestImage() else { return nil }
    var rendered: [NSImage] = []
    rendered.reserveCapacity(Self.updateSweepFrameCount)
    for frameIndex in 0..<Self.updateSweepFrameCount {
      let phase = Double(frameIndex) / Double(Self.updateSweepFrameCount)
      let upper = Self.upperLipBars.indices.map {
        max(
          Self.updateRestFloorTint,
          Self.waveIntensity(columnIndex: $0, of: Self.upperLipBars.count, phase: phase))
      }
      let lower = Self.lowerLipBars.indices.map {
        max(
          Self.updateRestFloorTint,
          Self.waveIntensity(columnIndex: $0, of: Self.lowerLipBars.count, phase: phase))
      }
      if upper.allSatisfy({ $0 == Self.updateRestFloorTint })
        && lower.allSatisfy({ $0 == Self.updateRestFloorTint })
      {
        rendered.append(restImage)
        continue
      }
      guard let image = Self.renderRasterLips(upperIntensities: upper, lowerIntensities: lower)
      else {
        return nil
      }
      rendered.append(image)
    }
    updatePendingSweepFrames = rendered
    return rendered
  }

  /// Lazily rasterize and cache the soft-gold resting still (0.32 uniform blend).
  private func resolvedUpdatePendingRestImage() -> NSImage? {
    if let cached = updatePendingRestImage { return cached }
    let upper = Self.upperLipBars.map { _ in Self.updateRestFloorTint }
    let lower = Self.lowerLipBars.map { _ in Self.updateRestFloorTint }
    guard let image = Self.renderRasterLips(upperIntensities: upper, lowerIntensities: lower) else {
      return nil
    }
    updatePendingRestImage = image
    return image
  }

  /// Reduce-motion fallback: static, clearly-gold lips (0.6 uniform blend) so
  /// the "update waiting" meaning still reads without any animation.
  private func resolvedUpdatePendingStaticImage() -> NSImage? {
    if let cached = updatePendingStaticImage { return cached }
    let upper = Self.upperLipBars.map { _ in Self.updateStaticReduceMotionTint }
    let lower = Self.lowerLipBars.map { _ in Self.updateStaticReduceMotionTint }
    guard let image = Self.renderRasterLips(upperIntensities: upper, lowerIntensities: lower) else {
      return nil
    }
    updatePendingStaticImage = image
    return image
  }

  private static func sRGBGoldOverGrey(_ t: CGFloat, colorSpace: CGColorSpace) -> CGColor? {
    let r = greyColor.r + (goldColor.r - greyColor.r) * t
    let g = greyColor.g + (goldColor.g - greyColor.g) * t
    let b = greyColor.b + (goldColor.b - greyColor.b) * t
    return CGColor(colorSpace: colorSpace, components: [r, g, b, 0.95])
  }

  /// Pre-render the 9+9 update-pending lips into a transparent, premultiplied sRGB
  /// `NSImage` carrying 1x (22×22 px) and 2x (44×44 px) `NSBitmapImageRep`s (#5031/#5032).
  /// Removes lazy `NSCustomImageRep` drawing closures from menu bar repaints.
  private static func renderRasterLips(
    upperIntensities: [CGFloat],
    lowerIntensities: [CGFloat]
  ) -> NSImage? {
    guard let colorSpace = sRGBColorSpace else { return nil }
    let pointSize = NSSize(width: 22, height: 22)
    let image = NSImage(size: pointSize)
    image.isTemplate = false

    for pixelSize in [22, 44] {
      guard
        let ctx = CGContext(
          data: nil,
          width: pixelSize,
          height: pixelSize,
          bitsPerComponent: 8,
          bytesPerRow: 0,
          space: colorSpace,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
      else {
        return nil
      }

      // Match `NSImage(size:flipped:true)` top-down geometry.
      ctx.translateBy(x: 0, y: CGFloat(pixelSize))
      ctx.scaleBy(x: 1, y: -1)

      let scale = CGFloat(pixelSize) / 64.0
      let barWidth: CGFloat = 4.5 * scale
      let cornerRadius: CGFloat = 1.5 * scale
      ctx.translateBy(x: 0, y: lipsVerticalCenteringOffset * scale)

      for (bars, intensities) in [
        (upperLipBars, upperIntensities), (lowerLipBars, lowerIntensities),
      ] {
        for (i, bar) in bars.enumerated() {
          guard let fill = sRGBGoldOverGrey(intensities[i], colorSpace: colorSpace) else {
            return nil
          }
          ctx.setFillColor(fill)
          let barRect = CGRect(
            x: bar.x * scale, y: bar.y * scale, width: barWidth, height: bar.h * scale)
          ctx.addPath(
            CGPath(
              roundedRect: barRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius,
              transform: nil))
          ctx.fillPath()
        }
      }

      guard let cgImage = ctx.makeImage() else { return nil }
      let rep = NSBitmapImageRep(cgImage: cgImage)
      rep.size = pointSize
      image.addRepresentation(rep)
    }

    return image
  }

  // MARK: - Display & Session Visibility Snapshots (#5031)

  /// Queries online displays (including sleeping ones). Returns `true` only when
  /// at least one display is reported and every online display is asleep; returns
  /// `nil` on error or empty list so callers can distinguish unknown from awake.
  private static func readAllDisplaysAsleep() -> Bool? {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
      return nil
    }
    var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &displays, &count) == .success, count > 0 else {
      return nil
    }
    return displays.prefix(Int(count)).allSatisfy { CGDisplayIsAsleep($0) != 0 }
  }

  /// Bridges the Core Graphics session dictionary before reading the undocumented
  /// lock key. Returns `nil` if the session snapshot is unavailable; absent key
  /// on a valid dictionary indicates unlocked (`false`).
  private static func readCurrentScreenLocked() -> Bool? {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
      return nil
    }
    return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
  }
}
