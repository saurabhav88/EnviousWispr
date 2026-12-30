import EnviousWisprCore
import EnviousWisprServices
import SwiftUI

/// Sheet for adding, editing, and deleting user-defined section-based AI summary templates (#5747).
struct MeetingSummaryTemplatesSheet: View {
  @Environment(SettingsManager.self) private var settings
  @Environment(\.dismiss) private var dismiss

  @State private var editingID: UUID?
  @State private var draftName = ""
  @State private var draftSections = ["Overview", "Key points", "Action items"]
  @State private var draftGuidance = ""
  @State private var validationMessage: String?

  private var templates: [MeetingSummaryCustomTemplate] { settings.meetingSummaryCustomTemplates }

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.lg) {
      HStack {
        Text(
          "Custom summary templates",
          comment: "Meeting summary templates sheet: title."
        )
        .font(.stRowTitle)
        .foregroundStyle(.stTextPrimary)
        Spacer()
        Button {
          dismiss()
        } label: {
          EnviousButtonLabel(
            LocalizedStringResource("Done", comment: "Meeting summary templates sheet: close."),
            size: .medium)
        }
        .settingsButton(.quiet, size: .medium, isEnabled: true)
        .accessibilityIdentifier("history.meeting.templatesSheet.done")
      }

      Text(
        "Templates shape the sections and focus of your summary. They never override grounding rules or change Auto summaries.",
        comment: "Meeting summary templates sheet: guardrails disclosure."
      )
      .font(.stHelper)
      .foregroundStyle(.stTextSecondary)
      .fixedSize(horizontal: false, vertical: true)

      HStack(alignment: .top, spacing: DesignSpacing.lg) {
        // Left: saved templates list
        VStack(alignment: .leading, spacing: DesignSpacing.sm) {
          HStack {
            Text(
              "Your templates",
              comment: "Meeting summary templates sheet: saved templates header."
            )
            .font(.stSectionHeader)
            .foregroundStyle(.stTextSecondary)
            Spacer()
            Button {
              startNew()
            } label: {
              EnviousButtonLabel(
                LocalizedStringResource(
                  "New", comment: "Meeting summary templates sheet: start a new template."),
                size: .medium, systemImage: "plus")
            }
            .settingsButton(.outlined, size: .medium, isEnabled: true)
            .accessibilityIdentifier("history.meeting.templatesSheet.new")
          }

          if templates.isEmpty {
            Text(
              "No custom templates yet. Create one to reuse your preferred sections.",
              comment: "Meeting summary templates sheet: empty state."
            )
            .font(.stHelper)
            .foregroundStyle(.stTextSecondary)
            .padding(.top, DesignSpacing.sm)
          } else {
            ScrollView {
              VStack(alignment: .leading, spacing: DesignSpacing.xs) {
                ForEach(templates) { template in
                  HStack(spacing: DesignSpacing.xs) {
                    Button {
                      select(template)
                    } label: {
                      VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: template.name)
                          .font(.stBody)
                          .foregroundStyle(.stTextPrimary)
                          .lineLimit(1)
                        Text(verbatim: template.sections.joined(separator: ", "))
                          .font(.stHelper)
                          .foregroundStyle(.stTextSecondary)
                          .lineLimit(1)
                      }
                      .frame(maxWidth: .infinity, alignment: .leading)
                      .padding(.vertical, DesignSpacing.xs)
                      .padding(.horizontal, DesignSpacing.sm)
                      .background(
                        RoundedRectangle(cornerRadius: DesignRadius.sm)
                          .fill(editingID == template.id ? Color.stAccent.opacity(0.14) : .clear)
                      )
                    }
                    .buttonStyle(.plain)
                    Button(role: .destructive) {
                      delete(template)
                    } label: {
                      Image(systemName: "trash")
                        .font(.stHelper)
                        .foregroundStyle(.stTextSecondary)
                    }
                    .buttonStyle(.plain)
                    .help(
                      Text(
                        "Delete template",
                        comment: "Meeting summary templates sheet: delete button tooltip.")
                    )
                    .accessibilityLabel(
                      Text(
                        "Delete \(template.name)",
                        comment: "Meeting summary templates sheet: delete button VoiceOver label.")
                    )
                  }
                }
              }
            }
          }
        }
        .frame(width: 210)

        Divider()

        // Right: editor
        VStack(alignment: .leading, spacing: DesignSpacing.md) {
          VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
            Text(
              "Template name",
              comment: "Meeting summary templates sheet: name field label."
            )
            .font(.stHelper)
            .foregroundStyle(.stTextSecondary)
            TextField(
              String(
                localized: "e.g. Board Update",
                comment: "Meeting summary templates sheet: name placeholder."),
              text: $draftName
            )
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier("history.meeting.templatesSheet.name")
          }

          VStack(alignment: .leading, spacing: DesignSpacing.xs) {
            HStack {
              Text(
                "Sections (up to 8)",
                comment: "Meeting summary templates sheet: sections label."
              )
              .font(.stHelper)
              .foregroundStyle(.stTextSecondary)
              Spacer()
              if draftSections.count < MeetingSummaryCustomTemplate.maxSections {
                Button {
                  draftSections.append("")
                } label: {
                  Label(
                    String(
                      localized: "Add section",
                      comment: "Meeting summary templates sheet: add a section heading."),
                    systemImage: "plus.circle"
                  )
                  .font(.stHelper)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.stAccent)
              }
            }

            ForEach(Array(draftSections.enumerated()), id: \.offset) { index, _ in
              HStack(spacing: DesignSpacing.xs) {
                TextField(
                  String(
                    localized: "Section heading",
                    comment: "Meeting summary templates sheet: section heading placeholder."),
                  text: Binding(
                    get: { index < draftSections.count ? draftSections[index] : "" },
                    set: { if index < draftSections.count { draftSections[index] = $0 } })
                )
                .textFieldStyle(.roundedBorder)
                if draftSections.count > 1 {
                  Button {
                    if draftSections.count > 1, index < draftSections.count {
                      draftSections.remove(at: index)
                    }
                  } label: {
                    Image(systemName: "minus.circle")
                      .foregroundStyle(.stTextSecondary)
                  }
                  .buttonStyle(.plain)
                  .accessibilityLabel(
                    Text(
                      "Remove section",
                      comment: "Meeting summary templates sheet: remove section VoiceOver label.")
                  )
                }
              }
            }
          }

          VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
            Text(
              "Optional focus guidance",
              comment: "Meeting summary templates sheet: guidance field label."
            )
            .font(.stHelper)
            .foregroundStyle(.stTextSecondary)
            TextEditor(text: $draftGuidance)
              .font(.stBody)
              .frame(height: 76)
              .overlay(
                RoundedRectangle(cornerRadius: DesignRadius.sm)
                  .stroke(Color.stTextSecondary.opacity(0.25), lineWidth: 1)
              )
              .accessibilityIdentifier("history.meeting.templatesSheet.guidance")
          }

          if let validationMessage {
            Text(verbatim: validationMessage)
              .font(.stHelper)
              .foregroundStyle(.stError)
          }

          HStack {
            Spacer()
            Button {
              saveDraft()
            } label: {
              EnviousButtonLabel(
                editingID == nil
                  ? LocalizedStringResource(
                    "Save template",
                    comment: "Meeting summary templates sheet: save new template.")
                  : LocalizedStringResource(
                    "Update template",
                    comment: "Meeting summary templates sheet: update existing template."),
                size: .medium)
            }
            .settingsButton(.filled, size: .medium, isEnabled: true)
            .accessibilityIdentifier("history.meeting.templatesSheet.save")
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(minHeight: 310)
    }
    .padding(DesignSpacing.xl)
    .frame(width: 620)
    .onAppear {
      if let first = templates.first { select(first) }
    }
  }

  private func startNew() {
    editingID = nil
    draftName = ""
    draftSections = ["Overview", "Key points", "Action items"]
    draftGuidance = ""
    validationMessage = nil
  }

  private func select(_ template: MeetingSummaryCustomTemplate) {
    editingID = template.id
    draftName = template.name
    draftSections = template.sections
    draftGuidance = template.guidance
    validationMessage = nil
  }

  private func saveDraft() {
    let candidate = MeetingSummaryCustomTemplate(
      id: editingID ?? UUID(),
      name: draftName,
      sections: draftSections,
      guidance: draftGuidance
    )
    guard let clean = candidate.sanitized() else {
      validationMessage = String(
        localized: "Enter a template name and at least one section heading.",
        comment: "Meeting summary templates sheet: validation error.")
      return
    }
    var updated = templates
    if let idx = updated.firstIndex(where: { $0.id == clean.id }) {
      updated[idx] = clean
    } else {
      updated.append(clean)
    }
    settings.meetingSummaryCustomTemplates = updated
    editingID = clean.id
    draftName = clean.name
    draftSections = clean.sections
    draftGuidance = clean.guidance
    validationMessage = nil
  }

  private func delete(_ template: MeetingSummaryCustomTemplate) {
    var updated = templates
    updated.removeAll { $0.id == template.id }
    settings.meetingSummaryCustomTemplates = updated
    if editingID == template.id {
      if let next = updated.first {
        select(next)
      } else {
        startNew()
      }
    }
  }
}
