import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprServices
import SwiftUI

/// The input picker, media, readiness and silent-mic warning share a card.
/// The two segmented controls match widths (founder mockup, 2026-09-16).
/// #3385 added short descriptions and moved the next-recording note to the
/// heading. #5416 gives Bluetooth its own section below Input & Behavior.
/// Learn more is for explanation only.
struct AudioSettingsView: View {
  @Environment(SettingsManager.self) private var settings
  @Environment(AudioDeviceList.self) private var audioDeviceList

  /// `SettingsRowIcon`'s fixed width (26) plus the row's own leading spacing
  /// (11), so helper text under a row's icon+label aligns under the LABEL
  /// rather than under the icon.
  private static let rowIndent: CGFloat = 37

  /// The width shared by the Media-during-dictation and Microphone-readiness
  /// segmented controls, measured live via `SegmentedControlWidthKey` (founder,
  /// 2026-09-16: those two rows should read as the same length). `nil` until
  /// the first layout pass reports both widths.
  @State private var matchedSegmentedWidth: CGFloat?

  var body: some View {
    let settingsManager = settings
    @Bindable var settings = settings
    // #4528 D6a: the picker's caller logic (the described device, the guarded
    // selection, multi-input eligibility, transport tokens and the card's text)
    // lives in `MicrophonePickerModel`, shared with Setup's Practice screen, so
    // both screens describe and save a microphone the same way. Built once per body.
    let microphone = MicrophonePickerModel(
      settingsManager: settingsManager, facts: audioDeviceList.microphoneFacts,
      choices: audioDeviceList.choices)

    let fastMode = FastBluetoothMode(settings: settingsManager, devices: audioDeviceList)
    let fastEnabled = fastMode.closesSelectedMic

    SettingsContentView {
      // The frozen-per-recording rule covers every control on this page, so it
      // lives once here rather than inside each card. #3385: it is the
      // heading's note now, as on the Engine tab, instead of a tip line at the
      // bottom (which replaced a boxed banner at the top, mockup 2026-09-16).
      SettingsSectionHeading(map: .id(.sectionMicrophone), icon: "mic") {
        Text(DictationSettingsCopy.Engine.nextRecordingNote)
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
      }

      BrandedSection {
        BrandedRow {
          VStack(alignment: .leading, spacing: 8) {
            // #2030: this promised Auto "follows the input device currently selected in
            // macOS", which #2022 made false for the diverted cohort: when that device is
            // proven not to be a microphone and a real one is available, the ladder refuses
            // it and binds the physical device instead. The status pill beside this copy
            // already names the device actually opened, so leaving the promise unqualified
            // made the card contradict itself on exactly the machines the divert exists for.
            // (#3385: the dropdown card now carries that name, with "Auto" beside it.)
            SettingsRow(
              map: .id(.inputDevice),
              icon: "waveform",
              help: DictationSettingsCopy.Microphone.inputDeviceHelp
            ) {
              MicrophoneDevicePicker(model: microphone)
            }
            .rowStatus {
              MicrophoneInUseStatus(displayedUID: microphone.presentation.deviceUID)
            }

            if let device = microphone.multiInputDevice {
              let socketSelection = Binding<Int>(
                get: {
                  InputChannelSettings.selection(
                    for: device.uid, inputChannelCount: device.inputChannelCount,
                    in: settingsManager.inputChannelByDeviceUID)
                },
                set: { newValue in
                  InputChannelSettings.choose(newValue, for: device.uid, in: settingsManager)
                }
              )
              SettingsRow(
                map: .id(.inputSocket),
                icon: "cable.connector",
                resolvedHelp: String(localized: DictationSettingsCopy.Microphone.socketHelp)
              ) {
                if device.inputChannelCount <= 6 {
                  BrandedSegmentedPicker(
                    options: (0..<device.inputChannelCount).map { index in
                      (
                        label: SettingsMapRef.dynamic(.inputSocketInput, .inputSocket(index: index))
                          .title, systemImage: nil,
                        value: index
                      )
                    },
                    selection: socketSelection
                  )
                  // Content-sized: the picker's segments stretch to fill whatever
                  // width they are given, and here they are given only their own.
                  .fixedSize(horizontal: true, vertical: false)
                } else {
                  SettingsMenuPicker(
                    title: SettingsMapRef.id(.inputSocket).title,
                    selection: socketSelection,
                    valueLabel: SettingsMapRef.dynamic(
                      .inputSocketInput, .inputSocket(index: socketSelection.wrappedValue)
                    ).title
                  ) {
                    ForEach(0..<device.inputChannelCount, id: \.self) { index in
                      Text(
                        SettingsMapRef.dynamic(.inputSocketInput, .inputSocket(index: index)).title
                      ).tag(index)
                    }
                  }
                  .settingsArrivalFocusControl()
                  .accessibilityLabel(Text(verbatim: SettingsMapRef.id(.inputSocket).title))
                }
              }

              Text(InputSocketCopy.helper(deviceName: device.name))
                .settingsHelperCopy()
                .padding(.leading, Self.rowIndent)
            }
          }
        }

        // #1413: above Readiness (founder, 2026-09-16): the take's other audio
        // belongs with the microphone, not with the start/stop sounds.
        BrandedRow {
          OtherAudioSettingsPanel(rowIndent: Self.rowIndent, matchedWidth: matchedSegmentedWidth)
        }

        BrandedRow {
          VStack(alignment: .leading, spacing: 8) {
            SettingsRow(
              map: .id(.micReadiness),
              icon: "timer",
              help: fastEnabled
                ? DictationSettingsCopy.Microphone.fastBluetoothReadiness
                : DictationSettingsCopy.Microphone.readinessHelp
            ) {
              BrandedSegmentedPicker(
                options: SettingsChoicePresentation.micReadiness.map(\.pickerOption),
                selection: $settings.warmEnginePolicy,
                comfortable: true,
                // #5416: this choice does nothing for a mic in Fast Bluetooth
                // Mode, so it is dimmed and keeps its value (founder,
                // 2026-12-22). It works again when another mic is selected.
                isDisabled: { _ in fastEnabled }
              )
              .matchingSegmentedWidth(matchedSegmentedWidth)
            }
            .rowStatus {
              Text(
                fastEnabled
                  ? DictationSettingsCopy.Microphone.fastBluetoothReadiness
                  : DictationSettingsCopy.Microphone.readinessBenefit)
                .font(.stRowHelper)
                .foregroundStyle(.stTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            if !fastEnabled && settings.warmEnginePolicy == .always {
              InsetNotice(
                text:
                  "Always keeps the microphone engine active. The macOS microphone indicator may stay visible and power use may increase.",
                systemImage: "exclamationmark.triangle",
                tint: .stWarning
              )
              .padding(.leading, Self.rowIndent)
            }
          }
        }

        // #4841: the silent-mic notice switch, after Microphone readiness and
        // before Bluetooth (founder 2026-11-22).
        BrandedRow(showDivider: false) {
          SettingsRow(
            map: .id(.silentMicWarning),
            icon: "mic.slash",
            help: DictationSettingsCopy.Microphone.silentMicHelp
          ) {
            Toggle("", isOn: $settings.silentMicWarnings)
              .labelsHidden()
              .toggleStyle(BrandedToggleStyle())
              .fixedSize()
              .accessibilityLabel(Text(DictationSettingsCopy.Microphone.silentMicTitle))
          }
          .rowStatus {
            Text(DictationSettingsCopy.Microphone.silentMicNoStop)
              .font(.stRowHelper)
              .foregroundStyle(.stTextSecondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      .onPreferenceChange(SegmentedControlWidthKey.self) { width in
        matchedSegmentedWidth = width > 0 ? width : nil
      }

      BluetoothSettingsSection(mode: fastMode, showTips: $settings.showBluetoothTips)
    }
  }
}

/// One search destination for Fast Bluetooth Mode. Saved headsets are
/// individually removable here, including while they are disconnected.
struct BluetoothSettingsSection: View {
  let mode: FastBluetoothMode
  @Binding var showTips: Bool
  @State private var showGuide = false

  var body: some View {
    let supported = mode.isShown

    SettingsSectionHeading(map: .id(.sectionBluetooth), icon: "dot.radiowaves.left.and.right")
    BrandedSection {
      if supported {
        let main = mode.mainChoice
        BrandedRow {
          fastModeRow(main)
        }
        ForEach(mode.choices.filter { $0 != main }) { device in
          BrandedRow {
            Toggle(isOn: binding(for: device)) {
              Text(verbatim: device.name)
                .font(.stRowHelper)
                .foregroundStyle(.stTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(BrandedToggleStyle(arrivalFocusEnabled: false))
            .accessibilityLabel(label(for: device))
          }
        }
      }
      BrandedRow(showDivider: false) {
        SettingsRow(
          map: .id(.showBluetoothTips), icon: "bell.badge",
          help: DictationSettingsCopy.Microphone.bluetoothTipsHelp
        ) {
          Toggle("", isOn: $showTips)
            .labelsHidden()
            .toggleStyle(BrandedToggleStyle())
            .fixedSize()
            .accessibilityLabel(Text(BluetoothTipsCopy.showTipsToggle))
        }
      }
    } footer: {
      Button {
        showGuide = true
      } label: {
        EnviousButtonLabel(
          SettingsItemCopy.Microphone.bluetoothLearnMore, size: .medium,
          trailingSystemImage: "chevron.right")
      }
      .settingsButton(.quiet, shape: .roundedRect, size: .medium, isEnabled: true)
      .help(String(localized: DictationSettingsCopy.Microphone.bluetoothShort))
      .settingsMapRegistration(.bluetoothGuideLearnMore)
      .popover(isPresented: $showGuide, arrowEdge: .bottom) {
        BluetoothGuidePopoverContent(
          supported: supported, tradeoff: tradeoff, closesSelectedMic: mode.closesSelectedMic
        )
        .sunlitPopoverBackground()
      }
    }
    .settingsMapRegistration(.bluetoothGuide)
  }

  private var tradeoff: String {
    mode.isOrdinary ? BluetoothTipsCopy.ordinaryTradeoff : BluetoothTipsCopy.tradeoff
  }

  private func fastModeRow(_ device: FastBluetoothDevice?) -> some View {
    let blocked = mode.blockedInput
    let hint =
      blocked == nil
      ? String(localized: DictationSettingsCopy.Microphone.bluetoothChooseHeadset)
      : BluetoothTipsCopy.blocked
    return SettingsRow(
      map: .id(.fastBluetoothMode), icon: "bolt",
      runtimeShort: device?.name ?? hint,
      resolvedHelp: [BluetoothTipsCopy.preparation, tradeoff].joined(separator: "\n\n")
    ) {
      Toggle("", isOn: device.map(binding(for:)) ?? .constant(false))
        .labelsHidden()
        .toggleStyle(BrandedToggleStyle(arrivalFocusEnabled: device != nil))
        .fixedSize()
        .disabled(device == nil)
        .accessibilityLabel(device.map(label(for:)) ?? Text(BluetoothTipsCopy.fastMode))
    }
    .rowStatus {
      if let device, mode.settings.fastBluetoothByDeviceUID[device.id] != nil {
        let current = mode.current == device
        let ready = current && mode.devices.fastBluetoothPrepared
        let waiting =
          current && mode.isOrdinary ? BluetoothTipsCopy.ordinaryWaiting : BluetoothTipsCopy.waiting
        Text(
          blocked?.uid == device.id
            ? BluetoothTipsCopy.blocked
            : ready ? BluetoothTipsCopy.prepared : waiting
        )
          .font(.stRowHelper)
          .foregroundStyle(ready ? Color.stSuccess : Color.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func binding(for device: FastBluetoothDevice) -> Binding<Bool> {
    Binding(
      get: { mode.settings.fastBluetoothByDeviceUID[device.id] != nil },
      set: { mode.set($0, for: device) })
  }

  private func label(for device: FastBluetoothDevice) -> Text {
    Text(verbatim: "\(BluetoothTipsCopy.fastMode), \(device.name)")
  }
}

/// Shared tip wording stays with the Bluetooth card. The switches live only
/// on the Microphone page so the guide can never hide a setting.
private struct BluetoothGuidePopoverContent: View {
  let supported: Bool
  let tradeoff: String
  let closesSelectedMic: Bool

  var body: some View {
    ViewThatFits(in: .vertical) {
      guide.fixedSize(horizontal: false, vertical: true)
      ScrollView { guide }
    }
    .frame(width: 340, alignment: .leading)
    .frame(maxHeight: 490)
    .padding(16)
  }

  private var guide: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(BluetoothTipsCopy.settingsHeader)
        .font(.stSectionHeader)
        .foregroundStyle(.stTextPrimary)

      if supported {
        Text(BluetoothTipsCopy.preparation).settingsReadingCopy()
        Text(tradeoff).settingsReadingCopy()
        Text(BluetoothTipsCopy.media).settingsReadingCopy()
      }

      if !closesSelectedMic {
        if supported { Divider().overlay(Color.stDivider) }
        regularTips
      }
    }
  }

  @ViewBuilder private var regularTips: some View {
    Text(BluetoothTipsCopy.settingsIntro).settingsReadingCopy()

    VStack(alignment: .leading, spacing: 12) {
      tipRow(icon: BluetoothTipsCopy.iconTiming, text: BluetoothTipsCopy.tipTiming)
      tipRow(icon: BluetoothTipsCopy.iconReadiness, text: BluetoothTipsCopy.tipReadiness)
      tipRow(icon: BluetoothTipsCopy.iconHeadphones, text: BluetoothTipsCopy.tipHeadphones)
    }

    InsetNotice(
      verbatim: BluetoothTipsCopy.micOrder,
      systemImage: "list.bullet",
      tint: .stAccent
    )

    Text(BluetoothTipsCopy.settingsPS)
      .font(.stHelper)
      .foregroundStyle(.stTextSecondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  /// One tip row: accent icon badge + sentence, matching the overlay
  /// popover's rows (same icons, same copy via `BluetoothTipsCopy`).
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
        .font(.stBody)
        .foregroundStyle(.stTextBody)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
    }
  }
}
