import Foundation

/// Built-in meeting summary templates (#5747). `auto` is the default and preserves the exact
/// existing adaptive prompt and `configurationSHA256` byte-for-byte.
public enum MeetingSummaryTemplateBuiltIn: String, CaseIterable, Codable, Sendable, Identifiable {
  case auto
  case oneOnOne
  case clientSales
  case teamSync
  case personalReflection

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .auto: return "Auto"
    case .oneOnOne: return "1:1"
    case .clientSales: return "Client / Sales"
    case .teamSync: return "Team Sync"
    case .personalReflection: return "Personal / Reflection"
    }
  }

  /// Nil for `.auto` so Auto keeps the exact existing summary prompt and fingerprint.
  public var spec: MeetingSummaryTemplateSpec? {
    switch self {
    case .auto:
      return nil
    case .oneOnOne:
      return MeetingSummaryTemplateSpec(
        key: rawValue,
        name: displayName,
        sections: [
          "Overview", "Priorities & Updates", "Feedback & Blockers", "Action items",
          "Open questions",
        ],
        actionSectionTitle: "Action items",
        guidance:
          "Focus on individual priorities, blockers, candid feedback, growth topics, and agreed next steps between the two participants."
      )
    case .clientSales:
      return MeetingSummaryTemplateSpec(
        key: rawValue,
        name: displayName,
        sections: [
          "Overview", "Customer Goals & Pain", "Requirements & Risks", "Decisions", "Action items",
          "Open questions",
        ],
        actionSectionTitle: "Action items",
        guidance:
          "Focus on buyer goals, pain points, budget or timeline signals, objections, exact numbers or commitments, and clear follow-ups."
      )
    case .teamSync:
      return MeetingSummaryTemplateSpec(
        key: rawValue,
        name: displayName,
        sections: [
          "Overview", "Progress & Status", "Decisions", "Blockers & Dependencies", "Action items",
        ],
        actionSectionTitle: "Action items",
        guidance:
          "Focus on concise status updates, settled decisions, cross-team blockers or dependencies, and concrete follow-up tasks with confirmed owners."
      )
    case .personalReflection:
      return MeetingSummaryTemplateSpec(
        key: rawValue,
        name: displayName,
        sections: ["Overview", "Themes & Takeaways", "Reflections", "Next steps"],
        actionSectionTitle: "Next steps",
        guidance:
          "Keep the tone warm, respectful, and matter-of-fact for a personal or reflective conversation. Skip corporate framing and omit empty sections."
      )
    }
  }
}

/// User-defined section-based summary template (#5747).
public struct MeetingSummaryCustomTemplate: Identifiable, Codable, Equatable, Sendable {
  public static let maxNameLength = 60
  public static let maxSections = 8
  public static let maxSectionLength = 48
  public static let maxGuidanceLength = 600

  public var id: UUID
  public var name: String
  public var sections: [String]
  public var guidance: String

  public init(id: UUID = UUID(), name: String, sections: [String], guidance: String = "") {
    self.id = id
    self.name = name
    self.sections = sections
    self.guidance = guidance
  }

  public var key: String {
    "custom:\(id.uuidString.lowercased())"
  }

  /// Trims whitespace, drops blank/duplicate sections, caps lengths, and enforces at least one
  /// valid section and a non-empty name. Returns nil if the template cannot be saved.
  public func sanitized() -> MeetingSummaryCustomTemplate? {
    let cleanName = String(
      name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxNameLength))
    guard !cleanName.isEmpty else { return nil }
    var seen = Set<String>()
    var cleanSections: [String] = []
    for raw in sections {
      let heading =
        raw
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "#", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let capped = String(heading.prefix(Self.maxSectionLength))
      let folded = capped.lowercased()
      guard !capped.isEmpty, seen.insert(folded).inserted else { continue }
      cleanSections.append(capped)
      if cleanSections.count >= Self.maxSections { break }
    }
    guard !cleanSections.isEmpty else { return nil }
    let cleanGuidance = String(
      guidance.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxGuidanceLength))
    return MeetingSummaryCustomTemplate(
      id: id, name: cleanName, sections: cleanSections, guidance: cleanGuidance)
  }

  public var spec: MeetingSummaryTemplateSpec {
    let actionHeading = sections.first(where: {
      let lower = $0.lowercased()
      return lower.contains("action") || lower.contains("next step") || lower.contains("todo")
        || lower.contains("to-do") || lower.contains("follow-up") || lower.contains("follow up")
        || lower.contains("task")
    })
    return MeetingSummaryTemplateSpec(
      key: key,
      name: name,
      sections: sections,
      actionSectionTitle: actionHeading,
      guidance: guidance)
  }
}

/// Stable identifier for either a built-in or user-defined summary template.
public enum MeetingSummaryTemplateID: Equatable, Hashable, Codable, Sendable {
  case builtIn(MeetingSummaryTemplateBuiltIn)
  case custom(UUID)

  public var key: String {
    switch self {
    case .builtIn(let b): return b.rawValue
    case .custom(let id): return "custom:\(id.uuidString.lowercased())"
    }
  }

  public static func parse(_ key: String) -> MeetingSummaryTemplateID {
    if let builtIn = MeetingSummaryTemplateBuiltIn(rawValue: key) {
      return .builtIn(builtIn)
    }
    if key.hasPrefix("custom:"), let id = UUID(uuidString: String(key.dropFirst("custom:".count))) {
      return .custom(id)
    }
    return .builtIn(.auto)
  }
}

/// Resolved non-Auto template instructions passed into LLM prompt builders (#5747).
public struct MeetingSummaryTemplateSpec: Equatable, Sendable {
  public let key: String
  public let name: String
  public let sections: [String]
  public let actionSectionTitle: String?
  public let guidance: String
  public let fingerprintSHA256: String

  public init(
    key: String, name: String, sections: [String], actionSectionTitle: String? = nil,
    guidance: String
  ) {
    self.key = key
    self.name = name
    self.sections = sections
    self.actionSectionTitle = actionSectionTitle
    self.guidance = guidance
    let payload = ([key, name] + sections + [actionSectionTitle ?? "", guidance]).joined(
      separator: "\u{1F}")
    self.fingerprintSHA256 = MeetingDocumentHash.sha256(payload)
  }

  /// Markdown heading lines (`## Section`) allowed by this template.
  public var markdownHeadings: [String] {
    sections.map { "## \($0)" }
  }

  /// Lowercased set of optional headings that can be dropped when empty (all except Overview).
  public var optionalLowercasedHeadings: Set<String> {
    Set(
      sections.compactMap { section in
        let h = "## \(section.lowercased())"
        return h == "## overview" ? nil : h
      })
  }
}

/// Authoritative per-meeting template summary cache stored in `summary-templates.json` (#5747).
///
/// Auto-only meetings never create this file. When a meeting first saves or switches to an
/// alternate template, this file is written atomically FIRST with `priorProjectedSHA256`, then
/// `summary.md`, `summary-references.json`, and `documents.json` are projected from the committed
/// active entry.
public struct MeetingSummaryTemplateCache: Codable, Equatable, Sendable {
  public static let currentVersion = 1

  public var version: Int
  public var activeTemplateKey: String
  /// SHA-256 of the `summary.md` text that was on disk immediately before the latest commit, used
  /// by `loadDocuments` to tell an interrupted projection from an external user edit.
  public var priorProjectedSHA256: String?
  public var entries: [String: CachedSummary]

  public init(
    version: Int = Self.currentVersion,
    activeTemplateKey: String = MeetingSummaryTemplateBuiltIn.auto.rawValue,
    priorProjectedSHA256: String? = nil,
    entries: [String: CachedSummary] = [:]
  ) {
    self.version = version
    self.activeTemplateKey = activeTemplateKey
    self.priorProjectedSHA256 = priorProjectedSHA256
    self.entries = entries
  }

  public var activeEntry: CachedSummary? {
    entries[activeTemplateKey]
  }

  public struct CachedSummary: Codable, Equatable, Sendable {
    public var templateKey: String
    public var templateName: String
    public var templateFingerprint: String?
    public var markdown: String
    public var origin: MeetingDocumentsManifest.Origin
    public var inputs: SummaryInputs?
    public var writtenInParts: Bool?
    public var writer: MeetingDocumentsManifest.Writer?
    public var checkboxesBaselineSHA256: String?
    public var references: MeetingSummaryDocument?
    /// #5769: optional 1-2 sentence takeaway for this cached template summary.
    public var subtitle: String?
    public var updatedAt: Date

    public init(
      templateKey: String,
      templateName: String,
      templateFingerprint: String? = nil,
      markdown: String,
      origin: MeetingDocumentsManifest.Origin,
      inputs: SummaryInputs?,
      writtenInParts: Bool? = nil,
      writer: MeetingDocumentsManifest.Writer? = nil,
      checkboxesBaselineSHA256: String? = nil,
      references: MeetingSummaryDocument? = nil,
      subtitle: String? = nil,
      updatedAt: Date = Date()
    ) {
      self.templateKey = templateKey
      self.templateName = templateName
      self.templateFingerprint = templateFingerprint
      self.markdown = markdown
      self.origin = origin
      self.inputs = inputs
      self.writtenInParts = writtenInParts
      self.writer = writer
      self.checkboxesBaselineSHA256 = checkboxesBaselineSHA256
      self.references = references
      self.subtitle = subtitle
      self.updatedAt = updatedAt
    }

    public var manifestSummary: MeetingDocumentsManifest.Summary {
      MeetingDocumentsManifest.Summary(
        sha256: MeetingDocumentHash.sha256(markdown),
        origin: origin,
        inputs: inputs,
        writtenInParts: inputs == nil ? nil : writtenInParts,
        writer: inputs == nil ? nil : writer,
        checkboxesBaselineSHA256: checkboxesBaselineSHA256,
        subtitle: subtitle)
    }
  }
}

/// Resolution helper for custom template JSON stored in `SettingsManager`.
public enum MeetingSummaryTemplatesCodec {
  public static func decode(_ raw: String) -> [MeetingSummaryCustomTemplate] {
    guard !raw.isEmpty, let data = raw.data(using: .utf8),
      let list = try? JSONDecoder().decode([MeetingSummaryCustomTemplate].self, from: data)
    else { return [] }
    return list.compactMap { $0.sanitized() }
  }

  public static func encode(_ templates: [MeetingSummaryCustomTemplate]) -> String {
    let cleaned = templates.compactMap { $0.sanitized() }
    guard !cleaned.isEmpty, let data = try? JSONEncoder().encode(cleaned),
      let text = String(data: data, encoding: .utf8)
    else { return "" }
    return text
  }

  /// Resolves a template key against built-ins and custom templates. Returns `(name, spec)` where
  /// `spec` is `nil` for `.auto`.
  public static func resolve(
    key: String, customTemplates: [MeetingSummaryCustomTemplate]
  ) -> (name: String, spec: MeetingSummaryTemplateSpec?)? {
    switch MeetingSummaryTemplateID.parse(key) {
    case .builtIn(let builtIn):
      return (builtIn.displayName, builtIn.spec)
    case .custom(let id):
      guard let custom = customTemplates.first(where: { $0.id == id }) else { return nil }
      return (custom.name, custom.spec)
    }
  }
}
