import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprServices
import SwiftUI

/// Audio input device selection and noise processing settings.
///
/// The three microphone controls (Input device, Media during dictation,
/// Microphone readiness) share ONE card as icon-labelled rows with a
/// trailing control, divided by hairlines (founder mockup, 2026-09-16). Each
/// row's explainer sentence lives behind its title's "?" instead of always
/// showing, so the row stays one line (founder, 2026-09-16). The Bluetooth
/// guide is a compact row below with its own "Learn more" popover, and the
/// frozen-per-recording rule is a plain tip line at the bottom. A third pass
/// (founder, 2026-09-16) gave the Auto picker, the "Using X" pill, the two
/// segmented controls, and "Learn more" roomier padding, and matched the two
/// segmented controls' widths so they read as the same length.
///
/// #3385 (Microphone tab): each row now shows a short line under its
/// title; the Auto picker and the "Using X" pill became one dropdown card that
/// names the device Auto would open; the Bluetooth guide is a row of the same
/// card; the frozen-per-recording rule is the heading's note instead of the
/// bottom tip line. The matched segmented widths are unchanged.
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
    let fastEnabled = fastMode.status == .enabled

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
                comfortable: true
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
        // before the Bluetooth row (founder 2026-11-22).
        BrandedRow {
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

        // #1480: compact Bluetooth guide row, matching the founder's mockup
        // (2026-09-16) — the full guide (tips, preferred mic order, the toggle
        // for the once-per-launch popover) now lives behind "Learn more"
        // instead of always occupying page space. #3385: it is a row of the
        // same card, in the shared row style.
        BrandedRow(showDivider: false) {
          BluetoothGuideRow(showBluetoothTips: $settings.showBluetoothTips, fastMode: fastMode)
        }
      }
      .onPreferenceChange(SegmentedControlWidthKey.self) { width in
        matchedSegmentedWidth = width > 0 ? width : nil
      }
    }
  }
}

/// The compact Bluetooth entry point (founder mockup, 2026-09-16): icon,
/// title, and a "Learn more" button that opens the full guide as a popover.
/// #3385: a shared `SettingsRow` now, so it has the page's short line and
/// "?" like every other row; it used to be a sibling with its own layout
/// because its sentence stayed visible. That sentence (`settingsIntro`) now
/// opens the guide itself, which both "?" and "Learn more" show in full.
private struct BluetoothGuideRow: View {
  @Binding var showBluetoothTips: Bool
  let fastMode: FastBluetoothMode
  @State private var showGuide = false

  var body: some View {
    SettingsRow(
      map: .id(.bluetoothGuide),
      icon: "dot.radiowaves.left.and.right"
    ) {
      BluetoothGuidePopoverContent(showBluetoothTips: $showBluetoothTips, fastMode: fastMode)
    } control: {
      Button {
        showGuide = true
      } label: {
        EnviousButtonLabel(
          SettingsItemCopy.Microphone.bluetoothLearnMore,
          size: .large,
          trailingSystemImage: "chevron.right")
      }
      .settingsButton(size: .large, isEnabled: true)
      .settingsMapRegistration(.bluetoothGuideLearnMore)
      .popover(isPresented: $showGuide, arrowEdge: .bottom) {
        BluetoothGuidePopoverContent(showBluetoothTips: $showBluetoothTips, fastMode: fastMode)
          .sunlitPopoverBackground()
      }
    }
    .rowStatus {
      if let status {
        Text(status)
          .font(.stRowHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var status: String? {
    if let device = fastMode.current {
      return fastMode.status == .enabled
        ? BluetoothTipsCopy.enabled(device.name) : BluetoothTipsCopy.available(device.name)
    }
    return fastMode.settings.fastBluetoothByDeviceUID.isEmpty ? nil : BluetoothTipsCopy.savedDevices
  }
}

/// The Bluetooth guide's full content, reached through `BluetoothGuideRow`'s
/// "Learn more" button. Same icons + tip wording as the once-per-launch
/// popover (`BluetoothTipsCopy` is the single copy home), plus the
/// preferred-mic-order line, the authoritative P.S., and the toggle that
/// turns that popover off (this guide always stays reachable here).
private struct BluetoothGuidePopoverContent: View {
  @Binding var showBluetoothTips: Bool
  let fastMode: FastBluetoothMode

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

      let choices = fastMode.choices
      if !choices.isEmpty {
        ForEach(choices) { device in
          fastBluetoothToggle(device)
        }
        if fastMode.status == .enabled {
          Text(fastMode.devices.fastBluetoothPrepared ? BluetoothTipsCopy.prepared : BluetoothTipsCopy.waiting)
            .font(.stHelper)
            .foregroundStyle(.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Text(BluetoothTipsCopy.preparation).settingsReadingCopy()
        Text(BluetoothTipsCopy.tradeoff).settingsReadingCopy()
        Text(BluetoothTipsCopy.media).settingsReadingCopy()
      }

      if fastMode.status != .enabled {
        regularTips
      }

      Divider().overlay(Color.stDivider)

      SettingsRow(
        notInSettingsMap: .sheetOrPopoverContent,
        icon: "bell.badge",
        resolvedTitle: BluetoothTipsCopy.showTipsToggle,
        resolvedShort: String(localized: DictationSettingsCopy.Microphone.bluetoothTipsShort),
        resolvedHelp: String(localized: DictationSettingsCopy.Microphone.bluetoothTipsHelp)
      ) {
        Toggle("", isOn: $showBluetoothTips)
          .labelsHidden()
          .toggleStyle(BrandedToggleStyle())
          .fixedSize()
          .accessibilityLabel(Text(BluetoothTipsCopy.showTipsToggle))
      }
    }
  }

  private func fastBluetoothToggle(_ device: FastBluetoothDevice) -> some View {
    let enabled = Binding(
      get: { fastMode.settings.fastBluetoothByDeviceUID[device.id] != nil },
      set: { fastMode.set($0, for: device) })
    return SettingsRow(
      notInSettingsMap: .sheetOrPopoverContent,
      icon: "bolt",
      resolvedTitle: BluetoothTipsCopy.fastMode,
      resolvedShort: device.name,
      resolvedHelp: BluetoothTipsCopy.offerIntro(device.name)
    ) {
      Toggle("", isOn: enabled)
        .labelsHidden()
        .toggleStyle(BrandedToggleStyle())
        .fixedSize()
        .accessibilityLabel(Text(verbatim: "\(BluetoothTipsCopy.fastMode), \(device.name)"))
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
