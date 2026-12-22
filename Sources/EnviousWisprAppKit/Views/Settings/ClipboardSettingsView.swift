import AppKit
import EnviousWisprCore
import EnviousWisprServices
import SwiftUI
import UniformTypeIdentifiers

/// Clipboard behavior settings.
///
/// #3385 (Clipboard tab): every switch is a shared row (title, short line, "?"),
/// in two headed sections. The first three settings are snapshotted per
/// recording, so the Clipboard heading carries the next-recording note; Quick
/// Add is read on its next press and sits under its own heading, outside that note.
struct ClipboardSettingsView: View {
  @Environment(SettingsManager.self) private var settings

  private typealias Copy = DictationSettingsCopy.Clipboard

  /// The line a locked switch shows in place of its description; nil while it can be changed.
  static func lockedLine(_ reason: LocalizedStringResource, locked: Bool) -> String? {
    locked ? String(localized: reason) : nil
  }

  var body: some View {
    @Bindable var settings = settings

    SettingsContentView {
      VStack(alignment: .leading, spacing: SettingsPR1Layout.headingGap) {
      SettingsSectionHeading(
        map: .id(.sectionClipboard)) {
        Text(DictationSettingsCopy.Engine.nextRecordingNote)
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }

      BrandedSection {
        BrandedRow {
          SettingsRow(
            map: .id(.automaticDictationPaste),
            icon: "clipboard",
            help: Copy.automaticPasteShort
          ) {
            Toggle("", isOn: $settings.automaticDictationPasteEnabled)
              .labelsHidden()
              .toggleStyle(BrandedToggleStyle())
              .fixedSize()
              .accessibilityLabel(Text(Copy.automaticPasteTitle))
          }
        }
        BrandedRow {
          SettingsRow(
            map: .id(.autoCopyToClipboard),
            icon: "doc.on.clipboard",
            help: Copy.autoCopyHelp
          ) {
            Toggle(
              "",
              isOn: settings.automaticDictationPasteEnabled ? $settings.autoCopyToClipboard : .constant(true)
            )
              .labelsHidden()
              .toggleStyle(BrandedToggleStyle())
              .fixedSize()
              .disabled(!settings.automaticDictationPasteEnabled)
              .accessibilityLabel(Text(Copy.autoCopyTitle))
          }
          // One state-specific line: the reason replaces the description while locked.
          .stateShortLine(Self.lockedLine(Copy.autoCopyLocked, locked: !settings.automaticDictationPasteEnabled))
        }
        BrandedRow {
          SettingsRow(
            map: .id(.restoreClipboard),
            icon: "arrow.uturn.backward",
            help: Copy.restoreHelp
          ) {
            Toggle("", isOn: $settings.restoreClipboardAfterPaste)
              .labelsHidden()
              .toggleStyle(BrandedToggleStyle())
              .fixedSize()
              .accessibilityLabel(Text(Copy.restoreTitle))
          }
        }
        BrandedRow {
          SettingsRow(
            map: .id(.keepOutOfClipboardHistory),
            icon: "eye.slash",
            help: Copy.keepOutOfHistoryHelp
          ) {
            Toggle("", isOn: $settings.keepDictationsOutOfClipboardHistory)
              .labelsHidden()
              .toggleStyle(BrandedToggleStyle())
              .fixedSize()
              .disabled(!settings.restoreClipboardAfterPaste)
              .accessibilityLabel(Text(Copy.keepOutOfHistoryTitle))
          }
          .stateShortLine(Self.lockedLine(Copy.keepOutOfHistoryLocked, locked: !settings.restoreClipboardAfterPaste))
        }
        BrandedRow {
          SettingsRow(
            map: .id(.remoteDesktopPaste),
            icon: "display",
            help: Copy.remoteDesktopPasteHelp
          ) {
            SettingsMenuPicker(
              title: String(localized: Copy.remoteDesktopPasteTitle),
              selection: $settings.remoteDesktopPasteMode,
              valueLabel: Copy.remoteDesktopPasteLabel(settings.remoteDesktopPasteMode)
            ) {
              ForEach(RemoteDesktopPasteMode.allCases, id: \.self) { mode in
                Text(Copy.remoteDesktopPasteLabel(mode)).tag(mode)
              }
            }
            .settingsArrivalFocusControl()
            .accessibilityLabel(Text(Copy.remoteDesktopPasteTitle))
          }
        }
        BrandedRow {
          SettingsRow(
            map: .id(.smartInsertion),
            icon: "text.cursor",
            help: Copy.smartInsertionHelp
          ) {
            Toggle("", isOn: $settings.smartInsertion)
              .labelsHidden()
              .toggleStyle(BrandedToggleStyle())
              .fixedSize()
              .accessibilityLabel(Text(Copy.smartInsertionTitle))
          }
        }
        BrandedRow(showDivider: false) {
          VStack(alignment: .leading, spacing: 10) {
            SettingsRow(
              map: .id(.screenAwareness),
              icon: "envelope",
              help: Copy.screenAwarenessHelp
            ) {
              Toggle("", isOn: $settings.screenAwareness)
                .labelsHidden()
                .toggleStyle(BrandedToggleStyle())
                .fixedSize()
                .accessibilityLabel(Text(Copy.screenAwarenessTitle))
            }
            if settings.screenAwareness {
              SkippedAppsList(apps: $settings.screenAwarenessSkippedApps)
            }
          }
        }
      }

      }

      // **Its own section, not a fourth row above.** The Clipboard section carries the
      // frozen-per-recording footnote, and this setting has nothing to do with a recording: it
      // governs a shortcut, and a change to it applies to the very next press. Filing it under a
      // footnote saying otherwise would be a false claim about the one row a user is most likely to
      // read carefully, since it is the row that says we touch their clipboard.
      // #3385: the frozen-per-recording footnote is now the Clipboard heading's
      // "Changes apply to the next recording" note (tracker B4). This section keeps
      // its own heading and no note, so the note still covers only the three rows
      // above, and Quick Add still applies on the next press.
      VStack(alignment: .leading, spacing: SettingsPR1Layout.headingGap) {
      SettingsSectionHeading(
        map: .id(.sectionQuickAddClipboard))

      BrandedSection {
        BrandedRow(showDivider: false) {
          SettingsRow(
            map: .id(.quickAddClipboardFallback),
            icon: "text.viewfinder",
            help: Copy.quickAddHelp
          ) {
            Toggle("", isOn: $settings.quickAddClipboardFallback)
              .labelsHidden()
              .toggleStyle(BrandedToggleStyle())
              .fixedSize()
              .accessibilityLabel(Text(Copy.quickAddTitle))
          }
        }
      }
      }
    }
    .environment(\.settingsPR1Density, true)
  }
}

/// The apps "Use what's on screen" never looks at (#5556), under its switch.
private struct SkippedAppsList: View {
  @Binding var apps: [String]

  private typealias Copy = DictationSettingsCopy.Clipboard
  private static let tileSize: CGFloat = 30

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 1) {
          Text(Copy.skippedAppsTitle)
            .font(.stRowLabel)
            .foregroundStyle(.stTextPrimary)
          Text(Copy.skippedAppsLine)
            .font(.stRowHelper)
            .foregroundStyle(.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 8)
        Button {
          Task {
            guard let app = await Self.chooseApp() else { return }
            apps = SkippedApps.adding(app, to: apps)
          }
        } label: {
          EnviousButtonLabel(Copy.skippedAppsAdd, systemImage: "plus")
        }
        .fixedSize()
        .settingsButton(.outlined, isEnabled: true)
        .accessibilityIdentifier("clipboard.skippedApps.add")
      }
      .padding(.vertical, 9)
      ForEach(apps, id: \.self) { app in
        Rectangle().fill(Color.stDivider).frame(height: 1)
        row(app)
      }
    }
  }

  private func row(_ app: String) -> some View {
    let name = SkippedApps.name(of: app)
    return HStack(spacing: 12) {
      Group {
        if let icon = CallAppIcon.icon(bundleID: app) {
          Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit)
        } else {
          Image(systemName: "app.dashed").foregroundStyle(.stTextSecondary)
        }
      }
      .frame(width: Self.tileSize, height: Self.tileSize)
      .accessibilityHidden(true)
      Text(verbatim: name)
        .font(.stRowLabel)
        .foregroundStyle(.stTextPrimary)
      Spacer(minLength: 8)
      Button {
        apps.removeAll { $0 == app }
      } label: {
        EnviousButtonLabel(Copy.skippedAppsRemove)
      }
      .fixedSize()
      .settingsButton(.quiet, isEnabled: true)
      .accessibilityLabel(Text(verbatim: Copy.skippedAppsRemoveLabel(name)))
    }
    .padding(.vertical, 6)
    .accessibilityIdentifier("clipboard.skippedApps.\(app)")
  }

  /// The bundle id of the app the user picks, or nil.
  private static func chooseApp() async -> String? {
    await MainRunLoopModal.runPanel {
      let panel = NSOpenPanel()
      panel.title = String(localized: Copy.skippedAppsPanel)
      panel.message = String(localized: Copy.skippedAppsPanel)
      panel.prompt = String(localized: Copy.skippedAppsAdd)
      panel.directoryURL = URL(filePath: "/Applications", directoryHint: .isDirectory)
      panel.allowedContentTypes = [.application]
      panel.allowsMultipleSelection = false
      panel.canChooseDirectories = false
      return (
        panel,
        { response in
          response == .OK ? panel.url.flatMap { Bundle(url: $0)?.bundleIdentifier } : nil
        }
      )
    }
  }
}

/// The list's own rules, apart from the view.
enum SkippedApps {
  /// Bundle ids differ in case between an app's own file and what macOS reports.
  static func adding(_ app: String, to apps: [String]) -> [String] {
    apps.contains { $0.caseInsensitiveCompare(app) == .orderedSame } ? apps : apps + [app]
  }

  /// The installed app's name, or its id when it is no longer on this Mac.
  @MainActor static func name(of app: String) -> String {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) else {
      return app
    }
    let name = FileManager.default.displayName(atPath: url.path)
    return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
  }
}
