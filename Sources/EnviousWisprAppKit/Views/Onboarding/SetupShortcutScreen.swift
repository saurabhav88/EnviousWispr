import AppKit
import EnviousWisprServices
import SwiftUI

/// D5's standalone Setup screen. The caller reads and commits the existing record shortcut.
struct SetupShortcutScreen: View {
  let binding: ShortcutBinding
  let downloadsComplete: Bool
  let changeShortcut: (ShortcutBinding) -> ShortcutRefusal?
  let onContinue: () -> Void
  let onBack: () -> Void
  var monitor: (any SetupShortcutMonitoring)? = nil
  var suspendHotkeys: () -> Void = {}
  var resumeHotkeys: () -> Void = {}

  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  @Environment(\.overlayReduceMotionOverride) private var inheritedReduceMotion
  @State private var input = SetupShortcutInput.WindowInput()
  @State private var rehearsal = SetupShortcutRehearsal()
  @State private var isCapturing = false
  @State private var refusal: ShortcutRefusal?
  @State private var burst = 0

  private var headline: LocalizedStringKey {
    downloadsComplete ? "Ready to dictate!" : "Meet your dictation key"
  }

  private var captureHint: LocalizedStringKey {
    isCapturing ? "Press any key or shortcut. Esc cancels." : "Or pick one of these keys"
  }

  private var reduceMotion: Bool {
    inheritedReduceMotion ?? systemReduceMotion
  }

  private var keyCode: UInt16? { Self.keyCode(binding) }
  private var display: String { Self.display(binding) }
  private var demoLabel: String { Self.cap(binding) }

  private static func keyCode(_ binding: ShortcutBinding) -> UInt16? {
    switch binding {
    case .keyboard(let keyCode, _): keyCode
    case .unbound: nil
    }
  }

  /// The shortcut as words and symbols ("Right ⌥"); the film's key line reads it too.
  static func display(_ binding: ShortcutBinding) -> String {
    guard let code = keyCode(binding) else { return "" }
    return KeySymbols.format(keyCode: code, modifiers: binding.requiredModifiers)
  }

  /// The key's name in words ("Right Option") when the binding is one of the named keys on the
  /// key row, held alone; nil for any other shortcut, whose keycap already spells it out.
  static func keyName(_ binding: ShortcutBinding) -> LocalizedStringKey? {
    guard binding.isBareModifier, let code = keyCode(binding) else { return nil }
    // "fn" is already its own name on the keycap.
    guard let key = SetupShortcutKey.allCases.first(where: { $0.code == code }), key != .function
    else { return nil }
    return key.name
  }

  /// The shortcut as it appears on a keycap ("⌥", "fn"); the film's keycap reads it too.
  static func cap(_ binding: ShortcutBinding) -> String {
    guard let code = keyCode(binding) else { return "" }
    if binding.isBareModifier, let flag = ModifierKeyCodes.flag(for: code) {
      if code == ModifierKeyCodes.globe { return "fn" }
      return KeySymbols.symbolsForModifiers(flag)
    }
    return display(binding)
  }

  var body: some View {
    VStack(spacing: 0) {
      RainbowLipsView(
        animationState: rehearsal.isDown ? .equalizer : .ready, size: SetupMetrics.heroLips,
        burst: burst
      )
      .accessibilityHidden(true)
      .padding(.bottom, DesignSpacing.lg)
      Text(headline)
        .font(.firstRunDisplay)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)  // a long German title wraps, never truncates
        .foregroundStyle(Color.obTextPrimary)
        .accessibilityAddTraits(.isHeader)
      Text("Tap the key to change it.\nHold it or double-press it to try it now.")
        .font(.firstRunBody)
        .foregroundStyle(Color.obTextSecondary)
        .multilineTextAlignment(.center)
        .padding(.top, DesignSpacing.md)
        .padding(.bottom, ShortcutLayout.cardInset)
      shortcutCard
      Spacer(minLength: 0)
      SetupFooter(title: "Try your first dictation", action: { leave(onContinue) }) {
        // A visible way back (founder 2026-11-13: Escape alone traps mouse-only people).
        SetupLinkButton(title: "Back", quiet: true) { leave(onBack) }
          .keyboardShortcut(.cancelAction)
          .disabled(isCapturing)
        Text("You can change the key any time in Settings.")
          .font(.firstRunCaption)
          .foregroundStyle(Color.obTextSecondary)
      }
    }
    .background {
      SetupShortcutInput(
        windowInput: input, monitor: monitor, suspend: suspendHotkeys, resume: resumeHotkeys,
        onInterrupted: interrupt, onEvent: rehearse
      )
      .frame(width: 0, height: 0)
      .accessibilityHidden(true)
    }
    .onChange(of: binding) {
      rehearsal = SetupShortcutRehearsal()
      refusal = nil
      bounce()  // mockup: the lips bounce when a new key is set
    }
    // Mockup: a happy bounce on arrival and on each first successful hold or double-press.
    .onAppear { bounce() }
    .onChange(of: rehearsal.triedHold) { _, tried in if tried { bounce() } }
    .onChange(of: rehearsal.triedDoublePress) { _, tried in if tried { bounce() } }
  }

  private func bounce() {
    if !reduceMotion { burst += 1 }
  }

  private var shortcutCard: some View {
    VStack(spacing: DesignSpacing.xl) {
      mainKey
      Text(captureHint)
        .font(.firstRunCaption)
        .foregroundStyle(Color.obTextSecondary)
        .multilineTextAlignment(.center)
      if let refusal {
        Text(verbatim: HotkeyRecorderView.message(for: refusal))
          .font(.firstRunCaption)
          .foregroundStyle(Color.firstRunErrorText)
          .multilineTextAlignment(.center)
      }
      keyboardRow
      Rectangle().fill(Color.firstRunRule).frame(height: 1).accessibilityHidden(true)
      SetupShortcutDemos(label: demoLabel, rehearsal: rehearsal, reduceMotion: reduceMotion)
    }
    .padding(ShortcutLayout.cardInset)
    .frame(maxWidth: ShortcutLayout.cardWidth)
    .background(
      RoundedRectangle(cornerRadius: DesignRadius.xxl, style: .continuous).fill(.sunlitCard(.obCardBg))
    )
    .overlay {
      RoundedRectangle(cornerRadius: DesignRadius.xxl, style: .continuous)
        .strokeBorder(Color.firstRunRule, lineWidth: 1)
        .allowsHitTesting(false)
    }
  }

  private var mainKey: some View {
    Button(action: toggleCapture) {
      SetupShortcutKeycap(
        display: display, name: Self.keyName(binding), isCapturing: isCapturing,
        isDown: rehearsal.isDown, reduceMotion: reduceMotion)
    }
    .buttonStyle(.plain)
    .padding(.top, DesignSpacing.xs)
    // Mockup: a held key sinks 2 points and shrinks to 98% over 0.12 s.
    .offset(y: rehearsal.isDown && !reduceMotion ? DesignSpacing.xxs : 0)
    .scaleEffect(rehearsal.isDown && !reduceMotion ? 0.98 : 1)
    .animation(reduceMotion ? nil : SetupMotion.rise(0.12), value: rehearsal.isDown)
    .accessibilityLabel("Change dictation key")
    .accessibilityValue(
      isCapturing
        ? String(localized: "Press any key or shortcut. Esc cancels.")
        : keyCode.map {
          KeySymbols.accessibilityDescription(keyCode: $0, modifiers: binding.requiredModifiers)
        } ?? ""
    )
    .background {
      KeyCaptureView(isRecording: isCapturing, onKeyEvent: capture)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
  }

  private var keyboardRow: some View {
    HStack(spacing: DesignSpacing.xs) {
      ForEach(SetupShortcutKey.allCases, id: \.self) { key in
        if let code = key.code {
          let candidate = ShortcutBinding.keyboard(keyCode: code, modifiers: [])
          Button {
            accept(candidate)
          } label: {
            key.face(selected: binding == candidate)
          }
          .buttonStyle(.plain)
          .accessibilityLabel(key.name)
          .accessibilityAddTraits(binding == candidate ? .isSelected : [])
        } else {
          key.face(selected: false).accessibilityHidden(true)
        }
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Popular dictation keys")
  }

  private func rehearse(_ event: NSEvent) -> Bool {
    guard !isCapturing else { return false }
    return rehearsal.handle(event, binding: binding)
  }

  private func toggleCapture() {
    rehearsal.interrupt()
    refusal = nil
    isCapturing.toggle()
  }

  private func interrupt() {
    rehearsal.interrupt()
    isCapturing = false
  }

  private func leave(_ action: () -> Void) {
    input.finish()
    action()
  }

  private func capture(_ event: NSEvent) {
    guard isCapturing else { return }
    if HotkeyCapture.isCancel(event) {
      isCapturing = false
    } else {
      let candidate = HotkeyCapture.binding(for: event)
      accept(.keyboard(keyCode: candidate.keyCode, modifiers: candidate.modifiers))
    }
  }

  private func accept(_ candidate: ShortcutBinding) {
    isCapturing = false
    rehearsal.interrupt()
    refusal = changeShortcut(candidate)
  }
}
