import SwiftUI

/// Sets up Obsidian, and changes or turns off the setup (#5652).
struct NoteAppSetupSheet: View {
  @Bindable var model: NoteAppSetupModel
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NoteAppSetupLayout(
      app: .obsidian, title: NoteAppsCopy.setUpObsidian,
      turnOnTitle: LocalizedStringResource(
        "Turn on Obsidian", comment: "Note app setup: the button that turns Obsidian on."),
      isChange: model.isChange, parts: $model.parts, sample: model.sample,
      problem: model.saveFailed ? NoteAppsCopy.saveFailed : nil, canSave: model.canSave,
      turnOff: { if model.turnOff() { dismiss() } },
      save: { if model.save() { dismiss() } },
      place: { vaultSection })
  }

  @ViewBuilder
  private var vaultSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      NoteAppSetupHeading(
        LocalizedStringResource(
          "Your vault",
          comment:
            "Note app setup: heading above the Obsidian vault (a folder) that gets the notes."
        ))
      if let vault = model.vault {
        NoteAppFolderField(name: vault.name, path: Self.shownPath(vault.path)) {
          changeControl
        }
      } else {
        NoteAppFolderField(
          name: String(
            localized: "No vault chosen", comment: "Note app setup: no vault is chosen yet."),
          path: ""
        ) { changeControl }
      }
      if let note = vaultLine { NoteAppSetupLine(text: note) }
    }
  }

  private var vaultLine: String? {
    if let folder = model.rejectedFolder {
      return String(
        localized: "“\(folder)” is not an Obsidian vault.",
        comment:
          "Note app setup: the folder the user picked has no Obsidian settings. The value is the folder's name."
      )
    }
    if model.vault == nil {
      return String(
        localized: "We did not find a vault. Choose the folder of your Obsidian vault.",
        comment: "Note app setup: Obsidian's list has no vault.")
    }
    if model.vaultIsMissing {
      return MeetingSendCopy.words(
        .vaultMissing, .init(app: .obsidian, place: "", action: nil, canChoosePlace: false),
        vaultName: model.vault?.name)
    }
    guard model.vaultWasFound else { return nil }
    return String(
      localized: "We found this vault on your Mac.",
      comment: "Note app setup: the vault came from Obsidian's own list.")
  }

  private var changeTitle: LocalizedStringResource {
    model.vault == nil
      ? LocalizedStringResource(
        "Choose folder…", comment: "Note app setup: button that opens a folder panel.")
      : LocalizedStringResource(
        "Change…", comment: "Note app setup: button that changes the vault.")
  }

  @ViewBuilder
  private var changeControl: some View {
    if model.hasOtherVaults && model.vault != nil {
      SettingsMenuPicker(
        title: String(
          localized: "Your vault",
          comment:
            "Note app setup: heading above the Obsidian vault (a folder) that gets the notes."
        ),
        selection: vaultChoice, valueLabel: String(localized: changeTitle)
      ) {
        ForEach(model.menuVaults, id: \.self) { vault in
          Text(verbatim: vault.name).tag(vault.path)
        }
        Text(
          "Choose another folder…",
          comment: "Note app setup: the last choice in the vault menu; it opens a folder panel."
        )
        .tag("")
      }
      .accessibilityLabel(
        Text(
          "Change vault",
          comment: "VoiceOver: the menu that changes which Obsidian vault gets the notes."))
    } else {
      Button {
        Task { await model.chooseAnotherFolder() }
      } label: {
        EnviousButtonLabel(changeTitle)
      }
      .settingsButton(isEnabled: true)
    }
  }

  /// The empty tag is "Choose another folder".
  private var vaultChoice: Binding<String> {
    Binding(
      get: { model.vault?.path ?? "" },
      set: { path in
        if let vault = model.menuVaults.first(where: { $0.path == path }) {
          model.select(vault)
        } else {
          Task { await model.chooseAnotherFolder() }
        }
      })
  }

  /// "Documents/Work" for a folder in the home folder, else the whole path.
  static func shownPath(_ path: String) -> String {
    var home = URL.homeDirectory.path(percentEncoded: false)
    if !home.hasSuffix("/") { home += "/" }
    return path.hasPrefix(home) ? String(path.dropFirst(home.count)) : path
  }
}
