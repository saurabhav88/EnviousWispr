import SwiftUI

/// #1480: canonical copy for the Bluetooth cold-start education. The three tip
/// strings are IDENTICAL across the overlay popover and the Microphone-settings
/// guide (plan §3c — same wording, reviewed together), so both surfaces read
/// them from here and can never drift. Council-corrected wording (plan §3B/§14):
/// "after your mic has been idle" not "first dictation"; "keeps follow-up
/// dictations ready" not "instant"; "usually avoid this startup delay" not
/// "more reliable". No em/en dashes (brand rule).
enum BluetoothTipsCopy {
  // Overlay popover
  static let cardTitle = String(
    localized: "Bluetooth mic detected",
    comment: "Title of the tip card shown when a Bluetooth microphone is the input.")
  static let cardIntro = String(
    localized: "Bluetooth microphones can take a moment on a cold start.",
    comment: "First line of the Bluetooth tip card.")
  static let cardFootnote = String(
    localized: "Shown once per launch when Bluetooth is your mic",
    comment: "Small print at the bottom of the Bluetooth tip card.")
  static let gotItButton = String(
    localized: "Got it",
    comment: "Button that closes the Bluetooth tip card.")
  static let adjustSettingsButton = String(
    localized: "Adjust settings",
    comment: "Button on the Bluetooth tip card that opens the Microphone settings.")
  static let closeAccessibilityLabel = String(
    localized: "Dismiss Bluetooth tips",
    comment: "VoiceOver label for the close (x) button of the Bluetooth tip card.")

  // #5416: the card and the guide explain the same per-device choice.
  static let fastModeResource = LocalizedStringResource(
    "Fast Bluetooth Mode",
    comment: "Microphone settings: switch for one supported Bluetooth headset.")
  static var fastMode: String { String(localized: fastModeResource) }
  static let enable = String(
    localized: "Enable Fast Bluetooth Mode",
    comment: "Bluetooth microphone card: turn on this mode only for the named headset.")
  static let undo = String(localized: "Undo")
  static let notNow = String(
    localized: "Not now",
    comment: "Bluetooth microphone card: dismiss without enabling Fast Bluetooth Mode.")
  static func offerIntro(_ name: String) -> String {
    String(
      localized: "Fast Bluetooth Mode can shorten the wait to start dictating with \(name).",
      comment: "Bluetooth microphone card: the placeholder is the user's headset name.")
  }
  static let preparation = String(
    localized:
      "EnviousWispr prepares the connection without recording and closes the mic after each dictation.",
    comment:
      "Bluetooth mode prepares the connection only. The microphone closes between dictations.")
  static let tradeoff = String(
    localized:
      "While the connection is ready, music may sound less clear and the battery may drain faster.",
    comment: "Disclose the tradeoffs of preparing the Bluetooth connection in advance.")
  static let ordinaryTradeoff = String(
    localized: "When you play something, normal sound comes back. The battery may drain faster.",
    comment:
      "Microphone settings: Fast Bluetooth Mode on a headset whose microphone connection makes music sound worse."
  )
  static let media = String(
    localized: "Your choice for Media during dictation still applies.",
    comment: "Refer to the existing setting by its translated title, Media during dictation.")
  static func enabled(_ name: String) -> String {
    String(
      localized: "Fast Bluetooth Mode is on for \(name).",
      comment: "Microphone settings: the placeholder is the name of the enrolled headset.")
  }
  static let prepared = String(
    localized: "The Bluetooth connection is ready.",
    comment: "Current status for an enrolled headset. The connection is prepared, not recording.")
  static let waiting = String(
    localized: "Waiting for a compatible Bluetooth connection and an idle microphone.",
    comment: "Current status while the Bluetooth connection is not prepared.")
  static let ordinaryWaiting = String(
    localized: "The connection gets ready after each dictation, while nothing plays.",
    comment:
      "Current status for an enrolled headset whose Bluetooth connection opens only after a dictation."
  )
  static let blocked = String(
    localized:
      "macOS is blocking this mode now. A connected Bluetooth keyboard, mouse or game controller can cause this.",
    comment: "Current status while macOS does not allow Fast Bluetooth Mode on the headset.")

  // Shared tips (identical on both surfaces)
  static let tipTiming = String(
    localized: "After your mic has been idle, wait 1 to 2 seconds before speaking.",
    comment: "Bluetooth tip, shown on the tip card and in Microphone settings.")
  static let tipReadiness = String(
    localized:
      "Microphone readiness keeps follow-up dictations ready for up to 30 seconds (on by default).",
    comment:
      "Bluetooth tip, shown on the tip card and in Microphone settings. 'Microphone readiness' is the name of a setting."
  )
  static let tipHeadphones = String(
    localized: "Built-in or wired mics usually avoid this startup delay.",
    comment: "Bluetooth tip, shown on the tip card and in Microphone settings.")

  // SF Symbols for the three tips (same icons on both surfaces).
  static let iconTiming = "clock"
  static let iconReadiness = "timer"
  static let iconHeadphones = "headphones"

  // Microphone-settings guide
  static let settingsHeaderResource = LocalizedStringResource(
    "Using a Bluetooth microphone?",
    comment: "Heading of the Bluetooth guide in Microphone settings.")
  static var settingsHeader: String { String(localized: settingsHeaderResource) }
  static let settingsIntro = String(
    localized:
      "Bluetooth mics may take 1 to 2 seconds to wake after being idle. Keeping your mic ready reduces the delay.",
    comment: "First paragraph of the Bluetooth guide in Microphone settings.")
  static let micOrder = String(
    localized: "Preferred mic order: Built-in or wired > USB > Bluetooth",
    comment: "Microphone settings: the recommended input types, best first. Keep the > signs.")
  static let settingsPS = String(
    localized: "Built-in, wired, and USB mics do not have this Bluetooth startup delay.",
    comment: "Last line of the Bluetooth guide in Microphone settings.")
  static let showTipsToggleResource = LocalizedStringResource(
    "Show Bluetooth tips",
    comment: "Microphone settings: switch that turns the Bluetooth tip card on or off.")
  static var showTipsToggle: String { String(localized: showTipsToggleResource) }
}

// MARK: - BluetoothAwarenessCardView

/// #1480: the once-per-launch Bluetooth cold-start education popover, rendered in
/// the top-middle overlay slot by `RecordingOverlayPanel`. Theme-aware — every
/// colour is a dynamic `st*` token (DESIGN.md, generated into `DesignTokens.generated.swift`), so it resolves
/// per `NSApp.appearance` and swaps with the appearance ticker exactly like the
/// rest of the app.
///
/// The view owns NO dismissal state and NO timer: its three buttons forward the
/// user's tap to `BluetoothAwarenessPresenter` via the injected closures, and the
/// presenter alone decides teardown + telemetry. Any fade is view-local and
/// becomes harmless the moment the hosting panel closes (plan §3D supersession
/// contract — no completion-owned teardown).
struct BluetoothAwarenessCardView: View {
  let deviceName: String?
  let confirmed: Bool
  let press: (PillAction) -> Void

  private var intro: String {
    guard let deviceName else { return BluetoothTipsCopy.cardIntro }
    return confirmed
      ? BluetoothTipsCopy.enabled(deviceName) : BluetoothTipsCopy.offerIntro(deviceName)
  }

  private var offering: Bool { deviceName != nil && !confirmed }

  private static let cardWidth: CGFloat = 320

  var body: some View {
    VStack(spacing: 0) {
      VStack(spacing: 14) {
        // Title + intro (centered).
        VStack(spacing: 6) {
          Text(confirmed ? BluetoothTipsCopy.fastMode : BluetoothTipsCopy.cardTitle)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.stTextPrimary)
            .multilineTextAlignment(.center)
          Text(intro)
            .font(.system(size: 13))
            .foregroundStyle(.stTextSecondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }

        // Tips (left-aligned rows — icon and sentence on the same line).
        if !confirmed {
          VStack(alignment: .leading, spacing: 12) {
            if deviceName != nil {
              tipRow(icon: "mic.slash", text: BluetoothTipsCopy.preparation)
              tipRow(icon: "battery.50percent", text: BluetoothTipsCopy.tradeoff)
              tipRow(icon: BluetoothTipsCopy.iconHeadphones, text: BluetoothTipsCopy.media)
            } else {
              tipRow(icon: BluetoothTipsCopy.iconTiming, text: BluetoothTipsCopy.tipTiming)
              tipRow(icon: BluetoothTipsCopy.iconReadiness, text: BluetoothTipsCopy.tipReadiness)
              tipRow(icon: BluetoothTipsCopy.iconHeadphones, text: BluetoothTipsCopy.tipHeadphones)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)

          // Footnote (centered).
          Text(BluetoothTipsCopy.cardFootnote)
            .font(.system(size: 12))
            .foregroundStyle(.stTextTertiary)
            .multilineTextAlignment(.center)

        }

        VStack(spacing: 10) {
          Button {
            press(
              confirmed
                ? .undoFastBluetooth
                : (offering ? .enableFastBluetooth : .acknowledgeBluetoothAwareness))
          } label: {
            Text(
              confirmed
                ? BluetoothTipsCopy.undo
                : (offering ? BluetoothTipsCopy.enable : BluetoothTipsCopy.gotItButton)
            )
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 28)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
            .background(Capsule().fill(Color.stAccentSolid))
          }
          .buttonStyle(.plain)

          Button {
            press(offering ? .deferFastBluetooth : .openBluetoothSettings)
          } label: {
            Text(offering ? BluetoothTipsCopy.notNow : BluetoothTipsCopy.adjustSettingsButton)
              .font(.system(size: 13, weight: .medium))
              .foregroundStyle(.stAccent)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 20)
      .padding(.top, 20)
      .padding(.bottom, 15)

      // Brand rainbow bottom line.
      rainbowLine
    }
    .frame(width: Self.cardWidth)
    // #5452: floats over other apps, so the opaque Sunlit page picture (dark keeps stSectionBg).
    .sunlitBackground(.page, base: .stSectionBg)
    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 18, style: .continuous)
        .strokeBorder(Color.stAccent.opacity(0.18), lineWidth: 1)
    )
    .overlay(alignment: .topTrailing) {
      Button {
        press(.closeBluetoothAwareness)
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.stTextTertiary)
          .frame(width: 25, height: 25)
          .contentShape(Rectangle())
          .background(Color.stAccentLight, in: RoundedRectangle(cornerRadius: 8))
      }
      .buttonStyle(.plain)
      .accessibilityLabel(BluetoothTipsCopy.closeAccessibilityLabel)
      .padding(11)
    }
    .shadow(color: .black.opacity(0.28), radius: 22, y: 12)
  }

  private func tipRow(icon: String, text: String) -> some View {
    HStack(alignment: .center, spacing: 11) {
      Image(systemName: icon)
        .font(.system(size: 15, weight: .medium))
        .foregroundStyle(.stAccent)
        .frame(width: 34, height: 34)
        .background(Color.stAccentLight, in: Circle())
        .overlay(Circle().strokeBorder(Color.stAccent.opacity(0.22), lineWidth: 1))
        .accessibilityHidden(true)
      Text(text)
        .font(.system(size: 13))
        .foregroundStyle(.stTextBody)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
    }
  }

  private var rainbowLine: some View {
    LinearGradient(
      colors: [
        Color(red: 1.0, green: 0.165, blue: 0.251),  // red
        Color(red: 1.0, green: 0.549, blue: 0.0),  // orange
        Color(red: 1.0, green: 0.843, blue: 0.0),  // yellow
        Color(red: 0.678, green: 1.0, blue: 0.184),  // yellow-green
        Color(red: 0.0, green: 0.98, blue: 0.604),  // mint
        Color(red: 0.0, green: 1.0, blue: 1.0),  // cyan
        Color(red: 0.118, green: 0.565, blue: 1.0),  // dodger blue
        Color(red: 0.255, green: 0.412, blue: 0.882),  // royal blue
        Color(red: 0.541, green: 0.169, blue: 0.886),  // purple
      ],
      startPoint: .leading,
      endPoint: .trailing
    )
    .frame(height: 2)
    .opacity(0.92)
    .accessibilityHidden(true)
  }
}
