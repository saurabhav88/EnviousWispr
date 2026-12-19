import AppKit
import EnviousWisprServices
import SwiftUI

/// Contacts tab of the Dictionary page (#5007; the Contacts half of the former
/// Learn from... tab): import names from Contacts (Phase 6 #636), with today's
/// preview, Re-scan and progress, and "Keep in sync on launch". That switch is
/// not a peer of the import; it is a setting BELONGING to it, so it sits inside
/// the same card under a divider, which is what the approved mockup's
/// `.sync-row` is. The import's work and state stay with
/// `ContactsImportCoordinator`; this view only starts and reads it, so a scan
/// keeps running while another tab is shown.
struct ContactsSection: View {
  @Environment(ContactsImportCoordinator.self) private var contactsImport
  @Environment(SettingsManager.self) private var settings
  /// One value per open request, so the Remove imported names confirmation is presented by
  /// item (swiftui-sheet-item) and reads the launch-sync switch at the click.
  @State private var removeRequest: ContactsRemoveImportedRequest?

  var body: some View {
    @Bindable var settings = settings

    contactsCard(settings: $settings)
      .sheet(item: previewSheetBinding) { preview in
        ContactsImportConfirm(
          preview: preview,
          onConfirm: { Task { await contactsImport.confirmImport() } },
          onCancel: { contactsImport.cancelImport() })
      }
      .sheet(item: $removeRequest) { request in
        ContactsRemoveImportedConfirm(
          syncOnLaunchIsOn: request.syncOnLaunchIsOn,
          onConfirm: {
            removeRequest = nil
            Task { await contactsImport.bulkRemoveImported() }
          },
          onCancel: { removeRequest = nil })
      }
  }

  /// Contacts import, plus the one setting that belongs to it.
  private func contactsCard(settings: Bindable<SettingsManager>) -> some View {
    SelfLearningSection.learnCard {
      VStack(alignment: .leading, spacing: 10) {
        // ViewThatFits: at the app's 750pt minimum window this card is narrow
        // enough that the imported-count pill and button cannot share a line
        // with the title (cloud review, PR #2499).
        ViewThatFits(in: .horizontal) {
          HStack(alignment: .center, spacing: 10) {
            contactsRowLabel
            Spacer(minLength: 8)
            importControl
          }
          VStack(alignment: .leading, spacing: 10) {
            contactsRowLabel
            importControl
          }
        }

        contactsStatus

        Divider().overlay(Color.stDivider)

        HStack(alignment: .center, spacing: 10) {
          VStack(alignment: .leading, spacing: 2) {
            Text(SettingsItemCopy.Dictionary.syncOnLaunch).settingsRowLabel()
            Text(SettingsItemCopy.Dictionary.syncOnLaunchShort)
              .settingsReadingCopy()
              .fixedSize(horizontal: false, vertical: true)
          }
          Spacer(minLength: 8)
          Toggle("", isOn: settings.contactsSyncOnLaunchEnabled)
            .toggleStyle(BrandedToggleStyle())
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel(Text(SettingsItemCopy.Dictionary.syncOnLaunch))
        }
        .settingsMapRegistration(.contactsSyncOnLaunch)

        // Named and last: removing is its own deliberate step, never a glyph inside the
        // imported count. It asks first (`ContactsRemoveImportedConfirm`).
        if contactsImport.importedCount > 0 {
          Divider().overlay(Color.stDivider)
          removeImportedRow(settings: settings)
        }
      }
    }
  }

  private func removeImportedRow(settings: Bindable<SettingsManager>) -> some View {
    HStack(alignment: .center, spacing: 10) {
      Spacer(minLength: 8)
      Button(role: .destructive) {
        removeRequest = ContactsRemoveImportedRequest(
          syncOnLaunchIsOn: settings.wrappedValue.contactsSyncOnLaunchEnabled)
      } label: {
        EnviousButtonLabel("Remove imported names…")
      }
      .settingsButton(isEnabled: contactsImport.phase != .importing)
    }
  }

  /// The import's own feedback, in one place rather than four sibling `if`s in
  /// the middle of the card's layout.
  @ViewBuilder private var contactsStatus: some View {
    if case .imported(let count) = contactsImport.phase {
      Label(Self.addedFeedback(count), systemImage: "checkmark.circle.fill")
        .font(.stHelper)
        .foregroundStyle(.stSuccess)
    }
    if let progress = contactsImport.enrichmentProgress {
      Label(
        "Finding spoken variants… \(progress.done) of \(progress.total)",
        systemImage: "sparkles"
      )
      .font(.stHelper)
      .foregroundStyle(.stTextSecondary)
    }
    if case .failed(let message) = contactsImport.phase {
      Text(message)
        .font(.stHelper)
        .foregroundStyle(.stError)
        .fixedSize(horizontal: false, vertical: true)
    }
    if contactsImport.phase == .denied {
      Text("Contacts access is off. Turn it on in System Settings, then try again.")
        .font(.stHelper)
        .foregroundStyle(.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var contactsRowLabel: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(SettingsItemCopy.Dictionary.importContacts)
        .settingsRowLabel()
      Text(SettingsItemCopy.Dictionary.importContactsShort)
      .settingsReadingCopy()
      .fixedSize(horizontal: false, vertical: true)
    }
    .settingsMapRegistration(.importContacts)
  }

  /// Right-side control: spinner while working, Open Settings if denied, the
  /// "N imported" pill plus an Import/Re-scan button otherwise.
  @ViewBuilder private var importControl: some View {
    HStack(spacing: 8) {
      if contactsImport.importedCount > 0 {
        importedPill
      }
      actionButton
    }
  }

  @ViewBuilder private var actionButton: some View {
    switch contactsImport.phase {
    case .requesting, .importing:
      ProgressView()
        .controlSize(.small)
    case .denied:
      Button {
        openContactsSettings()
      } label: {
        EnviousButtonLabel("Open Settings")
      }
      .settingsButton(.filled, isEnabled: true)
      .settingsArrivalWithoutInheritedPlace()
      .settingsArrivalFocusControl(place: .importContacts)
    default:
      Button {
        Task { await contactsImport.prepareImport() }
      } label: {
        EnviousButtonLabel(contactsImport.importedCount > 0 ? "Re-scan" : "Import")
      }
      .settingsButton(isEnabled: true)
      .settingsArrivalWithoutInheritedPlace()
      .settingsArrivalFocusControl(place: .importContacts)
    }
  }

  /// The count of imported contacts, as plain status. It is a count of contacts, not of the
  /// entries in Your Words, so nothing here offers or implies a removal.
  private var importedPill: some View {
    Text("\(contactsImport.importedCount) imported")
      .font(.stHelper)
      .padding(.horizontal, 8)
      .padding(.vertical, 4)
      .background(Capsule().fill(Color.secondary.opacity(0.15)))
  }

  /// The coordinator owns the preview; the sheet only shows it. A dismissal
  /// the sheet makes itself (Escape) cancels through the coordinator.
  private var previewSheetBinding: Binding<ContactsImportCoordinator.ImportPreview?> {
    Binding(
      get: { contactsImport.pendingPreview },
      set: { preview in
        if preview == nil { contactsImport.cancelImport() }
      })
  }

  static func addedFeedback(_ count: Int) -> String {
    count == 1
      ? String(
        localized: "Added 1 name",
        comment: "Your Words, import from Contacts: result after adding names: one name added.")
      : String(
        localized: "Added \(String(count)) names",
        comment:
          "Your Words, import from Contacts: result after adding names: %@ is the number of names, never 1."
      )
  }

  private func openContactsSettings() {
    if let url = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts")
    {
      NSWorkspace.shared.open(url)
    }
  }
}
