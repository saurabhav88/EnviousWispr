import EnviousWisprCore
import EnviousWisprNoteApps
import SwiftUI

extension EnvironmentValues {
  /// The requests to Apple Notes that may make macOS ask the user. Only the setup window uses it.
  @Entry var appleNotesSetupEvents: (any AppleNotesEvents)? = nil
}

/// Sets up Apple Notes, and changes or turns off the setup (#5652). It is the only place where
/// macOS asks whether EnviousWispr may use Notes.
struct AppleNotesSetupSheet: View {
  @Bindable var model: AppleNotesSetupModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL

  var body: some View {
    NoteAppSetupLayout(
      app: .appleNotes, title: NoteAppsCopy.setUpAppleNotes,
      turnOnTitle: AppleNotesSetupCopy.turnOn,
      isChange: model.isChange, parts: $model.parts, sample: model.sample, problem: model.problem,
      canSave: model.canSave, isWorking: model.isWorking,
      turnOff: { if model.turnOff() { dismiss() } },
      save: { Task { if await model.save() { dismiss() } } },
      place: { folderSection },
      more: { EmptyView() }
    )
    .task { await model.load() }
    .onDisappear { model.close() }
  }

  private var folderSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      NoteAppSetupHeading(AppleNotesSetupCopy.putNotesIn)
      switch model.answer {
      case .looking:
        NoteAppFolderField(name: AppleNotesSetupCopy.looking, path: "") {
          ProgressView().controlSize(.small).accessibilityHidden(true)
        }
      case .found(let accounts):
        folderRow { changeMenu(accounts) }
      case .refused:
        folderRow { EmptyView() }
        notice(
          MeetingSendCopy.placeWords(
            .permissionRefused, AppleNotesSetupModel.about(place: ""), making: false)
        ) {
          Button(action: openPrivacySettings) {
            EnviousButtonLabel(AppleNotesSetupCopy.openSystemSettings)
          }
          .settingsButton(isEnabled: true)
          tryAgain
        }
      case .noAnswer:
        folderRow { EmptyView() }
        notice(AppleNotesSetupCopy.noAnswer) { tryAgain }
      }
    }
  }

  /// The chosen folder and what there is to say about it. Nothing before there is one.
  @ViewBuilder
  private func folderRow<Trailing: View>(@ViewBuilder trailing: () -> Trailing) -> some View {
    if let folder = model.folder {
      NoteAppFolderField(
        name: folder.name, path: AppleNotesSetupCopy.accountLine(folder), trailing: trailing)
      if model.folderIsGone {
        NoteAppSetupLine(
          text: MeetingSendCopy.placeWords(
            .folderMissing, AppleNotesSetupModel.about(place: folder.name), making: false))
      } else if model.isInICloud {
        NoteAppSetupLine(text: AppleNotesSetupCopy.iCloud)
      }
    }
  }

  private func changeMenu(_ accounts: [AppleNotesAccount]) -> some View {
    SettingsMenuPicker(
      title: String(localized: AppleNotesSetupCopy.putNotesIn),
      selection: Binding(
        get: { model.folder },
        set: { if let folder = $0 { model.select(folder) } }),
      valueLabel: MeetingSendCopy.change, isEnabled: !model.isWorking
    ) {
      ForEach(accounts, id: \.id) { account in
        if accounts.count > 1 {
          Section(account.name) { choices(in: account) }
        } else {
          choices(in: account)
        }
      }
    }
    .accessibilityLabel(Text(AppleNotesSetupCopy.changeFolder))
  }

  private func choices(in account: AppleNotesAccount) -> some View {
    ForEach(model.choices(in: account), id: \.self) { folder in
      Text(verbatim: AppleNotesSetupCopy.menuName(folder))
        .tag(AppleNotesSetupModel.Folder?.some(folder))
    }
  }

  private func notice<Buttons: View>(
    _ text: String, @ViewBuilder buttons: () -> Buttons
  ) -> some View {
    let buttons = buttons()
    return InsetNotice(verbatim: text, systemImage: "exclamationmark.triangle", tint: .stWarning) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 8) { buttons }
        VStack(alignment: .leading, spacing: 8) { buttons }
      }
    }
  }

  private var tryAgain: some View {
    Button {
      Task { await model.load() }
    } label: {
      EnviousButtonLabel(AppleNotesSetupCopy.tryAgain)
    }
    .settingsButton(isEnabled: true)
  }

  /// The pane that allows Notes, the same one that a meeting's send line opens.
  private func openPrivacySettings() {
    guard
      let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
    else { return }
    openURL(url)
  }
}

/// The Apple Notes setup window's words.
enum AppleNotesSetupCopy {
  static let turnOn = LocalizedStringResource(
    "Turn on Apple Notes",
    comment: "Apple Notes setup window: the button that turns Apple Notes on.")
  static let putNotesIn = LocalizedStringResource(
    "Put meeting notes in",
    comment: "Apple Notes setup window: heading above the Notes folder that gets the notes.")
  static let changeFolder = LocalizedStringResource(
    "Change folder",
    comment: "VoiceOver: the menu that changes which Apple Notes folder gets the notes.")
  static let openSystemSettings = LocalizedStringResource(
    "Open System Settings",
    comment: "Apple Notes setup window: button that opens the macOS setting that allows Notes.")
  static let tryAgain = LocalizedStringResource(
    "Try again",
    comment: "Apple Notes setup window: button that asks the Notes app for its folders again.")

  static var looking: String {
    String(
      localized: "Looking for your folders…",
      comment: "Apple Notes setup window: the folder row while the Notes app is asked.")
  }

  static var noAnswer: String {
    String(
      localized: "Notes did not answer.",
      comment: "Apple Notes setup window: the Notes app gave no list of folders.")
  }

  static var iCloud: String {
    String(
      localized: "Notes in iCloud also go to your other devices.",
      comment: "Apple Notes setup window: under a folder of the iCloud account.")
  }

  /// The second line of the folder row. Empty when the account's name is not known.
  static func accountLine(_ folder: AppleNotesSetupModel.Folder) -> String {
    guard let account = folder.account else { return "" }
    if folder.id == nil {
      return String(
        localized: "\(account) account, new folder",
        comment:
          "Apple Notes setup window: under a folder that will be made at Turn on. %@ is the account's name, such as iCloud."
      )
    }
    return String(
      localized: "\(account) account",
      comment:
        "Apple Notes setup window: under the chosen folder. %@ is the account's name, such as iCloud."
    )
  }

  static func menuName(_ folder: AppleNotesSetupModel.Folder) -> String {
    guard folder.id == nil else { return folder.name }
    return String(
      localized: "\(folder.name), new folder",
      comment:
        "Apple Notes setup window, Change menu: a folder that will be made at Turn on. %@ is its name."
    )
  }
}
