import EnviousWisprAppKitTestSupport
import Foundation
import Testing
import os

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprLLM
@testable import EnviousWisprStorage

@MainActor
@Suite("MeetingSummaryTemplates (#5747)", .tags(.productOutcome))
struct MeetingSummaryTemplatesTests {
  // MARK: - Helpers

  private func makeRig() throws -> (MeetingStore, MeetingDocumentsOwner, UUID) {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent(
        "MeetingSummaryTemplatesTests-\(UUID().uuidString)", isDirectory: true)
    let store = MeetingStore(root: root)
    try store.prepareRoot()
    let documents = MeetingDocumentsOwner(
      writer: MeetingFileWriter(store: store, writeRecord: { try $0.save($1) }),
      dependencies: .init(debounce: {}, log: { _ in }))
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try store.create(record)
    record.state = .ready
    try store.save(record)
    return (store, documents, record.id)
  }

  private func sampleInputs(
    providerID: String = "openAI",
    configHash: String = "cfg",
    templateKey: String? = nil,
    templateFingerprint: String? = nil
  ) -> SummaryInputs {
    SummaryInputs(
      transcriptSHA256: "tx",
      notesRevision: 0,
      speakerNamesSHA256: "sp",
      promptVersion: 2,
      providerID: providerID,
      configurationSHA256: configHash,
      transcriptAttemptID: nil,
      contextSHA256: "ctx",
      modelOverride: nil,
      templateKey: templateKey,
      templateFingerprint: templateFingerprint)
  }

  private func sampleDocument(markdown: String, inputs: SummaryInputs) -> MeetingSummaryDocument {
    MeetingSummaryDocument(
      inputs: inputs,
      renderedMarkdownSHA256: MeetingDocumentHash.sha256(markdown),
      sections: [
        MeetingSummarySection(
          id: UUID(), title: "Action items",
          items: [
            MeetingSummaryItem(
              id: UUID(), text: "Send pricing deck",
              citations: [
                MeetingSummaryCitation(
                  source: .turn(
                    id: "t1", textSHA256: MeetingDocumentHash.sha256("Send pricing deck")),
                  quote: "Send pricing deck", rangeUTF16: 0..<17)
              ])
          ])
      ])
  }

  private func makeOwner(
    documents: MeetingDocumentsOwner,
    customTemplates: @escaping @MainActor () -> [MeetingSummaryCustomTemplate],
    writeOverride: @escaping @Sendable (
      String, String, String, MeetingSummary.Window, Double,
      MeetingSummary.ReferenceRequest?, MeetingSummary.Admit, @escaping MeetingSummary.Complete
    ) async throws -> MeetingSummary.Written
  ) -> MeetingSummaryOwner {
    let lane = MeetingLocalModelLane()
    return MeetingSummaryOwner(
      dependencies: .init(
        isEnabled: { true },
        customTemplates: customTemplates,
        selection: { (.openAI, "gpt-4o-mini") },
        cloudModelList: { nil },
        prepare: { _, _, _ in
          .success(
            MeetingSummaryProviders.Prepared(
              execution: .hosted,
              window: MeetingSummary.Window(contextTokens: 128_000, outputReserveTokens: 1_500),
              complete: { _, _ in "unused" },
              finish: {}))
        },
        visibleTranscript: { _ in
          .init(text: "You: Send pricing deck", speakerNames: [:], transcriptAttemptID: nil)
        },
        hasNoWords: { _ in false },
        promptFacts: { _ in nil },
        isLocalTurn: { _ in false },
        wakes: nil,
        emitFinished: { _ in },
        log: { _ in },
        presentLimit: { _, _ in },
        assignTitle: { _, _ in },
        contentReady: { _ in },
        referenceSources: { _ in nil },
        writesReferences: { _, _ in false },
        saveReferences: { _, _ in true },
        write: writeOverride,
        artifactRevision: { _ in nil },
        isEGMWaitingForDownload: { false },
        physicalMemoryBytes: { 16 * (1 << 30) }),
      documents: documents, lane: lane)
  }

  // MARK: - Core & Codec

  @Test("Auto spec is nil and configurationFingerprint stays byte-identical")
  func autoRemainsByteIdentical() {
    #expect(MeetingSummaryTemplateBuiltIn.auto.spec == nil)

    let fpDefault = MeetingSummary.configurationFingerprint(
      provider: .openAI, model: "gpt-4o-mini", artifactRevision: nil)
    let fpExplicitNil = MeetingSummary.configurationFingerprint(
      provider: .openAI, model: "gpt-4o-mini", artifactRevision: nil, template: nil)
    #expect(fpDefault == fpExplicitNil)

    let sales = MeetingSummaryTemplateBuiltIn.clientSales.spec!
    let fpSales = MeetingSummary.configurationFingerprint(
      provider: .openAI, model: "gpt-4o-mini", artifactRevision: nil, template: sales)
    #expect(fpSales != fpDefault)

    let promptAuto = MeetingSummary.finalShapePrompt(for: nil)
    let promptSales = MeetingSummary.finalShapePrompt(for: sales)
    #expect(promptSales != promptAuto)
    #expect(promptSales.contains("## Customer Goals & Pain"))
    #expect(promptSales.contains("TEMPLATE FOCUS (Client / Sales,"))
  }

  @Test("v2.6.x SummaryInputs decodes without templateKey or templateFingerprint")
  func summaryInputsBackwardCompatDecode() throws {
    let legacyJSON = """
      {
        "transcriptSHA256": "tx",
        "notesRevision": 2,
        "speakerNamesSHA256": "sp",
        "promptVersion": 2,
        "providerID": "egM"
      }
      """
    let decoded = try JSONDecoder().decode(SummaryInputs.self, from: Data(legacyJSON.utf8))
    #expect(decoded.templateKey == nil)
    #expect(decoded.templateFingerprint == nil)
    #expect(decoded.providerID == "egM")
  }

  @Test(
    "Custom template sanitization strips #, drops blanks/duplicates, caps at 8, and detects action heading"
  )
  func customTemplateSanitizationAndCodec() {
    let raw = MeetingSummaryCustomTemplate(
      id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
      name: "  Board Update  ",
      sections: [
        "## Overview", "   ", "overview", "Risks", "Metrics", "Follow-up Tasks",
        "Budget", "Hiring", "Roadmap", "Extra 1", "Extra 2",
      ],
      guidance: "  Keep figures exact.  ")
    let clean = raw.sanitized()
    #expect(clean != nil)
    #expect(clean?.name == "Board Update")
    #expect(clean?.sections.count == MeetingSummaryCustomTemplate.maxSections)
    #expect(clean?.sections.first == "Overview")
    #expect(clean?.guidance == "Keep figures exact.")
    #expect(clean?.spec.actionSectionTitle == "Follow-up Tasks")

    let encoded = MeetingSummaryTemplatesCodec.encode([clean!])
    let decoded = MeetingSummaryTemplatesCodec.decode(encoded)
    #expect(decoded == [clean!])

    let invalid = MeetingSummaryCustomTemplate(name: "   ", sections: ["Overview"])
    #expect(invalid.sanitized() == nil)
  }

  // MARK: - EG-M Stage Adherence

  @Test(
    "EG-M system, one-pass, reduce, and scrubber honor non-Auto templates while Auto is unchanged")
  func egmTemplateStageAdherence() async throws {
    let spec = MeetingSummaryTemplateBuiltIn.personalReflection.spec!

    let sysAuto = EGMSummaryRecipe.buildV52mSystemPrompt(
      langCode: "en", hasNotes: true, template: nil)
    let sysPersonal = EGMSummaryRecipe.buildV52mSystemPrompt(
      langCode: "en", hasNotes: true, template: spec)
    #expect(sysAuto.contains("## Action items"))
    #expect(sysPersonal.contains("## Next steps"))
    #expect(sysPersonal.contains("## Themes & Takeaways"))
    #expect(sysPersonal.contains("TEMPLATE FOCUS (Personal / Reflection"))

    let onePass = EGMSummaryRecipe.buildV51OnePassPrompt(
      cleanTx: "[T1] You: Hi", factsBlock: "", taggedNotes: "[N1] Check budget.", langCode: "en",
      txToks: 1200, template: spec)
    #expect(onePass.contains("## Themes & Takeaways"))
    #expect(onePass.contains("## Next steps"))

    let reduce = EGMSummaryRecipe.buildV51ReducePrompt(
      joinedExtracts: "Chunk 1", factsBlock: "", taggedNotes: "[N1] Check budget.", langCode: "en",
      template: spec)
    #expect(reduce.contains("## Reflections"))
    #expect(reduce.contains("## Next steps"))

    let raw = """
      Title: Weekly check-in
      ## Overview
      - [ ] Plain overview note converted.
      ## Themes & Takeaways
      - Feeling calmer this week.
      ## Reflections
      None recorded.
      ## Next steps
      - [ ] Journal before next session.
      """
    let scrubbed = EGMSummaryRecipe.scrubEmptyPlaceholderSections(raw, template: spec)
    #expect(scrubbed.contains("## Overview"))
    #expect(!scrubbed.contains("- [ ] Plain overview note"))
    #expect(!scrubbed.contains("## Reflections"))
    #expect(scrubbed.contains("## Next steps"))
    #expect(scrubbed.contains("- [ ] Journal before next session."))
  }

  // MARK: - Atomic Cache & Recovery

  @Test(
    "Auto-only meetings never create summary-templates.json; first alternate save preserves Auto")
  func autoOnlyNoCacheFileAndFirstSwitchPreservesAuto() async throws {
    let (store, docs, id) = try makeRig()
    let autoText = "## Overview\nAuto summary."
    let autoInputs = sampleInputs()
    if case .saved = try store.saveGeneratedSummary(
      autoText, inputs: autoInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    {} else {
      Issue.record("Expected initial Auto summary save to succeed")
    }
    #expect(!FileManager.default.fileExists(atPath: store.summaryTemplatesURL(for: id).path))

    #expect(await docs.load(id))
    let salesSpec = MeetingSummaryTemplateBuiltIn.clientSales.spec!
    let salesInputs = sampleInputs(
      templateKey: salesSpec.key, templateFingerprint: salesSpec.fingerprintSHA256)
    let saved = await docs.saveTemplateSummary(
      id, templateKey: salesSpec.key, templateName: salesSpec.name,
      templateFingerprint: salesSpec.fingerprintSHA256,
      text: "## Overview\nSales summary.", inputs: salesInputs, writtenInParts: false,
      writer: .model, references: nil)
    if case .saved? = saved {} else { Issue.record("Expected .saved") }
    #expect(FileManager.default.fileExists(atPath: store.summaryTemplatesURL(for: id).path))

    let cache = try store.loadSummaryTemplateCache(meeting: id)
    #expect(cache?.activeTemplateKey == salesSpec.key)
    #expect(cache?.entries["auto"]?.markdown == autoText)
    #expect(cache?.entries[salesSpec.key]?.markdown == "## Overview\nSales summary.")
  }

  @Test(
    "Interrupted projection repairs summary.md while post-commit external edit back to old text is preserved (Audit Fix 1)"
  )
  func interruptedRepairVsPostCommitExternalEdit() throws {
    let (store, _, id) = try makeRig()
    let oldText = "## Overview\nOld Auto summary."
    let newText = "## Overview\nNew Team Sync summary."
    let oldHash = MeetingDocumentHash.sha256(oldText)

    // Case A: documents.json still has oldHash, summary.md still has oldText -> interrupted!
    let oldInputs = sampleInputs()
    _ = try store.saveGeneratedSummary(
      oldText, inputs: oldInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    let syncSpec = MeetingSummaryTemplateBuiltIn.teamSync.spec!
    let syncInputs = sampleInputs(
      templateKey: syncSpec.key, templateFingerprint: syncSpec.fingerprintSHA256)
    let cache = MeetingSummaryTemplateCache(
      activeTemplateKey: syncSpec.key,
      priorProjectedSHA256: oldHash,
      entries: [
        "auto": .init(
          templateKey: "auto", templateName: "Auto", markdown: oldText,
          origin: .generated, inputs: oldInputs, writtenInParts: false, writer: .model),
        syncSpec.key: .init(
          templateKey: syncSpec.key, templateName: syncSpec.name,
          templateFingerprint: syncSpec.fingerprintSHA256, markdown: newText,
          origin: .generated, inputs: syncInputs, writtenInParts: false, writer: .model),
      ])
    try JSONEncoder().encode(cache).write(to: store.summaryTemplatesURL(for: id), options: .atomic)

    let repaired = try store.loadDocuments(meeting: id)
    #expect(repaired.repaired)
    #expect(repaired.summary == newText)
    #expect(repaired.manifest.summary?.origin == .generated)

    // Case B: commit succeeded (documents.json has newHash), then user externally edits summary.md
    // back to EXACT oldText -> MUST be preserved as .userEdited with checkboxesBaselineSHA256 nil!
    try oldText.write(to: store.summaryURL(for: id), atomically: true, encoding: .utf8)
    let afterExternal = try store.loadDocuments(meeting: id)
    #expect(afterExternal.summary == oldText)
    #expect(afterExternal.manifest.summary?.origin == .userEdited)
    #expect(afterExternal.manifest.summary?.checkboxesBaselineSHA256 == nil)
    let updatedCache = try store.loadSummaryTemplateCache(meeting: id)
    #expect(updatedCache?.entries[syncSpec.key]?.markdown == oldText)
    #expect(updatedCache?.entries[syncSpec.key]?.origin == .userEdited)
  }

  @Test("Validated references survive template switch, relaunch, and checkbox toggle")
  func referencesSurviveSwitchAndCheckboxToggle() async throws {
    let (store, docs, id) = try makeRig()
    let autoText = "## Action items\n- [ ] Send pricing deck"
    let autoInputs = sampleInputs()
    let autoDoc = sampleDocument(markdown: autoText, inputs: autoInputs)

    if case .saved = try store.saveGeneratedSummary(
      autoText, inputs: autoInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    {} else {
      Issue.record("Expected initial Auto summary save to succeed")
    }
    try store.saveSummaryReferences(JSONEncoder().encode(autoDoc), meeting: id)
    #expect(await docs.load(id))

    let salesSpec = MeetingSummaryTemplateBuiltIn.clientSales.spec!
    let salesInputs = sampleInputs(
      templateKey: salesSpec.key, templateFingerprint: salesSpec.fingerprintSHA256)
    if case .saved? = await docs.saveTemplateSummary(
        id, templateKey: salesSpec.key, templateName: salesSpec.name,
        templateFingerprint: salesSpec.fingerprintSHA256,
        text: "## Overview\nCustomer wants fast rollout.", inputs: salesInputs,
        writtenInParts: false, writer: .model, references: nil)
    {} else { Issue.record("Expected .saved") }

    // Switch back to Auto -> references restored
    #expect(await docs.switchSummaryTemplate(id, to: "auto"))
    #expect(docs.summaryReferences(id) == autoDoc)

    // Toggle checkbox -> persists through cache and preserves validated reference doc on relaunch
    await docs.toggleSummaryCheckbox(id, lineIndex: 1)
    await docs.flushSummary(id)
    let reloaded = try store.loadDocuments(meeting: id)
    #expect(reloaded.summary == "## Action items\n- [x] Send pricing deck")
    #expect(
      reloaded.manifest.summary?.checkboxesBaselineSHA256 == MeetingDocumentHash.sha256(autoText))
    let cacheAfter = try store.loadSummaryTemplateCache(meeting: id)
    #expect(cacheAfter?.entries["auto"]?.references == autoDoc)
  }

  // MARK: - Owner: Highlights Rejection & Custom Lifecycle

  @Test("Alternate template rejects .excerpts fallback without replacing previous summary")
  func alternateTemplateRejectsExcerptsFallback() async throws {
    let (store, docs, id) = try makeRig()
    let autoText = "## Overview\nOriginal Auto summary."
    _ = try store.saveGeneratedSummary(
      autoText, inputs: sampleInputs(), writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    #expect(await docs.load(id))

    let owner = makeOwner(
      documents: docs, customTemplates: { [] },
      writeOverride: { _, _, _, window, _, _, _, _ in
        #expect(window.recovery == .none)
        #expect(window.template?.key == MeetingSummaryTemplateBuiltIn.oneOnOne.rawValue)
        return MeetingSummary.Written(
          text: "## Overview\nFallback excerpt.", inParts: false,
          document: nil, recoveryReason: .providerFailed)
      })

    #expect(await owner.selectOrGenerateTemplate(id, templateKey: "oneOnOne"))
    await MeetingSummaryOwnerTests.eventually("template failure surfaced") {
      owner.templateError[id] != nil && !owner.isWriting(id)
    }
    #expect(owner.activity[id] == nil)
    #expect(docs.summary(id) == autoText)
    #expect(docs.activeSummaryTemplateKey(id) == "auto")
  }

  @Test(
    "Custom template edit shows changed state, deleted custom keeps saved name, and user edit requires approval"
  )
  func customTemplateEditDeleteAndUserEditGuard() async throws {
    let (store, docs, id) = try makeRig()
    let customID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    var customs = [
      MeetingSummaryCustomTemplate(
        id: customID, name: "Weekly QBR", sections: ["Overview", "Metrics"],
        guidance: "List ARR.")
    ]
    let v1Spec = customs[0].spec
    let v1Inputs = sampleInputs(
      templateKey: v1Spec.key, templateFingerprint: v1Spec.fingerprintSHA256)
    let v1Text = "## Overview\nInitial QBR."

    _ = try store.saveGeneratedSummary(
      "## Overview\nAuto base.", inputs: sampleInputs(), writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    #expect(await docs.load(id))
    if case .saved? = await docs.saveTemplateSummary(
        id, templateKey: v1Spec.key, templateName: v1Spec.name,
        templateFingerprint: v1Spec.fingerprintSHA256, text: v1Text, inputs: v1Inputs,
        writtenInParts: false, writer: .model, references: nil)
    {} else { Issue.record("Expected .saved") }

    let owner = makeOwner(
      documents: docs, customTemplates: { customs },
      writeOverride: { _, _, _, window, _, _, _, _ in
        return MeetingSummary.Written(
          text: "Title: QBR\n## Overview\nUpdated QBR.", inParts: false,
          document: nil, recoveryReason: nil)
      })

    #expect(!owner.isTemplateDefinitionChanged(id))
    #expect(owner.activeTemplateName(id) == "Weekly QBR")

    // Edit template definition -> detects change
    customs[0].guidance = "List ARR and NRR."
    #expect(owner.isTemplateDefinitionChanged(id))

    // Edit summary text -> unapproved saveTemplateSummary must refuse overwrite
    docs.setSummary(id, "## Overview\nMy manual QBR edit.")
    #expect(await docs.flushSummary(id))
    let refused = await docs.saveTemplateSummary(
      id, templateKey: v1Spec.key, templateName: v1Spec.name,
      templateFingerprint: customs[0].spec.fingerprintSHA256,
      text: "## Overview\nShould not overwrite.", inputs: v1Inputs, writtenInParts: false,
      writer: .model, references: nil, approvedUserEdit: nil)
    #expect(refused == .userEditKept)
    #expect(docs.summary(id) == "## Overview\nMy manual QBR edit.")

    // Delete custom template -> saved name remains visible; regeneration refuses safely
    customs.removeAll()
    #expect(owner.activeTemplateName(id) == "Weekly QBR")
    #expect(!owner.isTemplateDefinitionChanged(id))
    owner.writeAgain(id, replacing: nil)
    #expect(owner.templateError[id] != nil)
    #expect(docs.summary(id) == "## Overview\nMy manual QBR edit.")
  }

  // MARK: - Codex R1 Regressions

  @Test("External edit to active summary.md survives switch away and switch back (P1 #1)")
  func externalEditSurvivesTemplateSwitchRoundTrip() async throws {
    let (store, docs, id) = try makeRig()
    let autoText = "## Overview\nOriginal Auto."
    let autoInputs = sampleInputs()
    if case .saved = try store.saveGeneratedSummary(
      autoText, inputs: autoInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    {} else {
      Issue.record("Expected Auto save")
    }
    #expect(await docs.load(id))

    let syncSpec = MeetingSummaryTemplateBuiltIn.teamSync.spec!
    let syncInputs = sampleInputs(
      templateKey: syncSpec.key, templateFingerprint: syncSpec.fingerprintSHA256)
    if case .saved? = await docs.saveTemplateSummary(
        id, templateKey: syncSpec.key, templateName: syncSpec.name,
        templateFingerprint: syncSpec.fingerprintSHA256,
        text: "## Overview\nTeam Sync text.", inputs: syncInputs,
        writtenInParts: false, writer: .model, references: nil)
    {} else { Issue.record("Expected .saved") }
    #expect(await docs.switchSummaryTemplate(id, to: "auto"))

    let editedAuto = "## Overview\nExternally edited Auto."
    try editedAuto.write(to: store.summaryURL(for: id), atomically: true, encoding: .utf8)

    #expect(await docs.switchSummaryTemplate(id, to: syncSpec.key))
    #expect(docs.summary(id) == "## Overview\nTeam Sync text.")
    #expect(await docs.switchSummaryTemplate(id, to: "auto"))
    #expect(docs.summary(id) == editedAuto)
    let onDisk = try String(contentsOf: store.summaryURL(for: id), encoding: .utf8)
    #expect(onDisk == editedAuto)
    #expect(docs.manifest(id)?.summary?.origin == .userEdited)
  }

  @Test("Keeping a preview for an active template cannot overwrite an inactive user-edited Auto entry (P1 #2)")
  func saveGeneratedSummaryProtectsInactiveUserEditedTemplate() async throws {
    let (store, docs, id) = try makeRig()
    let autoInputs = sampleInputs()
    if case .saved = try store.saveGeneratedSummary(
      "## Overview\nOriginal Auto.", inputs: autoInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    {} else {
      Issue.record("Expected Auto save")
    }
    #expect(await docs.load(id))
    let editedAuto = "## Overview\nMy handwritten Auto summary."
    docs.setSummary(id, editedAuto)
    #expect(await docs.flushSummary(id))

    let syncSpec = MeetingSummaryTemplateBuiltIn.teamSync.spec!
    let syncInputs = sampleInputs(
      templateKey: syncSpec.key, templateFingerprint: syncSpec.fingerprintSHA256)
    if case .saved? = await docs.saveTemplateSummary(
        id, templateKey: syncSpec.key, templateName: syncSpec.name,
        templateFingerprint: syncSpec.fingerprintSHA256,
        text: "## Overview\nTeam Sync version.", inputs: syncInputs,
        writtenInParts: false, writer: .model, references: nil)
    {} else { Issue.record("Expected .saved") }

    let activeSyncSummary = try store.loadDocuments(meeting: id).manifest.summary
    let outcome = try store.saveGeneratedSummary(
      "## Overview\nAttempted overwrite of Auto.", inputs: autoInputs, writtenInParts: false,
      writer: .model, approvedUserEdit: activeSyncSummary?.sha256, meeting: id,
      publication: .replacing(activeSyncSummary))
    if case .userEditKept = outcome {
      // expected
    } else {
      Issue.record("Expected .userEditKept when destination Auto entry is .userEdited, got \(outcome)")
    }
    let cache = try store.loadSummaryTemplateCache(meeting: id)
    #expect(cache?.activeTemplateKey == syncSpec.key)
    #expect(cache?.entries["auto"]?.markdown == editedAuto)
    #expect(cache?.entries["auto"]?.origin == .userEdited)
  }

  // MARK: - Independent Refuter Regressions (Round-3 Root-Cause Suite)

  @Test("Auto-only meeting + external edit preserves edit and disk refs on first alternate template save")
  func autoOnlyExternalEditAndRefsPreservedOnFirstTemplateSave() async throws {
    let (store, docs, id) = try makeRig()
    let autoText = "## Overview\nOriginal Auto."
    let autoInputs = sampleInputs()
    let autoDoc = sampleDocument(markdown: autoText, inputs: autoInputs)
    _ = try store.saveGeneratedSummary(
      autoText, inputs: autoInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    try store.saveSummaryReferences(JSONEncoder().encode(autoDoc), meeting: id)
    #expect(await docs.load(id))

    // Externally edit Auto's summary.md after docs.load
    let extEdit = "## Overview\nBudget approved at $12,000."
    try extEdit.write(to: store.summaryURL(for: id), atomically: true, encoding: .utf8)

    let salesSpec = MeetingSummaryTemplateBuiltIn.clientSales.spec!
    let salesInputs = sampleInputs(
      templateKey: salesSpec.key, templateFingerprint: salesSpec.fingerprintSHA256)
    let res = await docs.saveTemplateSummary(
      id, templateKey: salesSpec.key, templateName: salesSpec.name,
      templateFingerprint: salesSpec.fingerprintSHA256,
      text: "## Overview\nSales view.", inputs: salesInputs,
      writtenInParts: false, writer: .model, references: nil)
    if case .saved? = res {} else { Issue.record("Expected .saved") }

    let cache = try store.loadSummaryTemplateCache(meeting: id)
    #expect(cache?.entries["auto"]?.markdown == extEdit)
    #expect(cache?.entries["auto"]?.origin == .userEdited)
    #expect(cache?.entries["auto"]?.checkboxesBaselineSHA256 == nil)
    #expect(cache?.entries["auto"]?.references == nil)
  }

  @Test("Cached meeting + external edit refuses unapproved/stale regeneration via saveTemplateSummary")
  func cachedExternalEditRefusesStaleApproval() async throws {
    let (store, docs, id) = try makeRig()
    let autoText = "## Overview\nOriginal Auto."
    let staleSHA = MeetingDocumentHash.sha256(autoText)
    let autoInputs = sampleInputs()
    _ = try store.saveGeneratedSummary(
      autoText, inputs: autoInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    #expect(await docs.load(id))
    let salesSpec = MeetingSummaryTemplateBuiltIn.clientSales.spec!
    let salesInputs = sampleInputs(
      templateKey: salesSpec.key, templateFingerprint: salesSpec.fingerprintSHA256)
    if case .saved? = await docs.saveTemplateSummary(
      id, templateKey: salesSpec.key, templateName: salesSpec.name,
      templateFingerprint: salesSpec.fingerprintSHA256,
      text: "## Overview\nSales v1.", inputs: salesInputs,
      writtenInParts: false, writer: .model, references: nil)
    {} else { Issue.record("Expected .saved") }
    #expect(await docs.switchSummaryTemplate(id, to: "auto"))

    let extEdit = "## Overview\nUser external edit to Auto."
    try extEdit.write(to: store.summaryURL(for: id), atomically: true, encoding: .utf8)

    let r1 = await docs.saveTemplateSummary(
      id, templateKey: "auto", templateName: "Auto", templateFingerprint: nil,
      text: "## Overview\nOverwritten.", inputs: autoInputs,
      writtenInParts: false, writer: .model, references: nil, approvedUserEdit: staleSHA)
    #expect(r1 == .userEditKept)
    let r2 = await docs.saveTemplateSummary(
      id, templateKey: "auto", templateName: "Auto", templateFingerprint: nil,
      text: "## Overview\nOverwritten.", inputs: autoInputs,
      writtenInParts: false, writer: .model, references: nil, approvedUserEdit: nil)
    #expect(r2 == .userEditKept)
    #expect(try String(contentsOf: store.summaryURL(for: id), encoding: .utf8) == extEdit)
  }

  @Test("Interrupted projection repairs summary.md before saveDraftNotes and early notesChanged")
  func interruptedProjectionRepairedOnDraftNotesAndEarlyReturn() throws {
    let (store, _, id) = try makeRig()
    let oldText = "## Overview\nOld Auto."
    let newText = "## Overview\nCommitted Team Sync."
    let oldInputs = sampleInputs()
    _ = try store.saveGeneratedSummary(
      oldText, inputs: oldInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    let syncSpec = MeetingSummaryTemplateBuiltIn.teamSync.spec!
    let syncInputs = sampleInputs(
      templateKey: syncSpec.key, templateFingerprint: syncSpec.fingerprintSHA256)
    let cache = MeetingSummaryTemplateCache(
      activeTemplateKey: syncSpec.key,
      priorProjectedSHA256: MeetingDocumentHash.sha256(oldText),
      entries: [
        "auto": .init(
          templateKey: "auto", templateName: "Auto", markdown: oldText,
          origin: .generated, inputs: oldInputs, writtenInParts: false, writer: .model),
        syncSpec.key: .init(
          templateKey: syncSpec.key, templateName: syncSpec.name,
          templateFingerprint: syncSpec.fingerprintSHA256, markdown: newText,
          origin: .generated, inputs: syncInputs, writtenInParts: false, writer: .model),
      ])
    try JSONEncoder().encode(cache).write(to: store.summaryTemplatesURL(for: id), options: .atomic)

    // saveDraftNotes must repair summary.md BEFORE writing documents.json
    let noteDoc = MeetingNotesDocument(blocks: [MeetingNoteBlock(kind: .text, text: "New note")])
    let saved = try store.saveDraftNotes(noteDoc, edits: 1, meeting: id)
    #expect(saved.summary == newText)
    #expect(try String(contentsOf: store.summaryURL(for: id), encoding: .utf8) == newText)
    let reloaded = try store.loadDocuments(meeting: id)
    #expect(reloaded.summary == newText)
    #expect(reloaded.manifest.summary?.origin == .generated)
  }

  @Test("switchSummaryTemplate to already-active key preserves external edit")
  func switchToSameKeyPreservesExternalEdit() async throws {
    let (store, docs, id) = try makeRig()
    let autoInputs = sampleInputs()
    _ = try store.saveGeneratedSummary(
      "## Overview\nOriginal.", inputs: autoInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    #expect(await docs.load(id))
    let syncSpec = MeetingSummaryTemplateBuiltIn.teamSync.spec!
    let syncInputs = sampleInputs(
      templateKey: syncSpec.key, templateFingerprint: syncSpec.fingerprintSHA256)
    if case .saved? = await docs.saveTemplateSummary(
      id, templateKey: syncSpec.key, templateName: syncSpec.name,
      templateFingerprint: syncSpec.fingerprintSHA256,
      text: "## Overview\nTeam Sync.", inputs: syncInputs,
      writtenInParts: false, writer: .model, references: nil)
    {} else { Issue.record("Expected .saved") }

    let edited = "## Overview\nEdited Team Sync externally."
    try edited.write(to: store.summaryURL(for: id), atomically: true, encoding: .utf8)
    #expect(await docs.switchSummaryTemplate(id, to: syncSpec.key))
    #expect(docs.summary(id) == edited)
    #expect(try String(contentsOf: store.summaryURL(for: id), encoding: .utf8) == edited)
  }

  @Test("saveEditedTemplateSummary switches activeTemplateKey when disk differs and preserves other edit")
  func saveEditedTemplateSummaryActivatesEditedKey() throws {
    let (store, _, id) = try makeRig()
    let autoInputs = sampleInputs()
    let syncSpec = MeetingSummaryTemplateBuiltIn.teamSync.spec!
    let syncInputs = sampleInputs(
      templateKey: syncSpec.key, templateFingerprint: syncSpec.fingerprintSHA256)
    _ = try store.saveGeneratedSummary(
      "## Overview\nAuto.", inputs: autoInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    let syncEntry = MeetingSummaryTemplateCache.CachedSummary(
      templateKey: syncSpec.key, templateName: syncSpec.name,
      templateFingerprint: syncSpec.fingerprintSHA256, markdown: "## Overview\nSync.",
      origin: .generated, inputs: syncInputs, writtenInParts: false, writer: .model)
    guard case .saved = try store.saveTemplateSummaryEntry(syncEntry, approvedUserEdit: nil, meeting: id)
    else { Issue.record("Expected .saved"); return }

    // Externally edit Team Sync while Auto is edited from caller
    let extSync = "## Overview\nExternal Sync edit."
    try extSync.write(to: store.summaryURL(for: id), atomically: true, encoding: .utf8)
    let committed = try store.saveEditedTemplateSummary(
      "## Overview\nEdited Auto.", templateKey: "auto", checkboxesBaselineSHA256: nil, meeting: id)
    #expect(committed?.cache.activeTemplateKey == "auto")
    #expect(committed?.cache.entries["auto"]?.markdown == "## Overview\nEdited Auto.")
    #expect(committed?.cache.entries[syncSpec.key]?.markdown == extSync)
    #expect(committed?.cache.entries[syncSpec.key]?.origin == .userEdited)
  }

  @Test("saveSummaryReferences attaches doc to matching inactive entry and never clobbers active template")
  func saveSummaryReferencesTargetsMatchingEntry() throws {
    let (store, _, id) = try makeRig()
    let autoText = "## Action items\n- [ ] Send pricing deck"
    let autoInputs = sampleInputs()
    let autoDoc = sampleDocument(markdown: autoText, inputs: autoInputs)
    let syncSpec = MeetingSummaryTemplateBuiltIn.teamSync.spec!
    let syncText = "## Overview\nSync text."
    let syncInputs = sampleInputs(
      templateKey: syncSpec.key, templateFingerprint: syncSpec.fingerprintSHA256)
    let syncDoc = sampleDocument(markdown: syncText, inputs: syncInputs)
    _ = try store.saveGeneratedSummary(
      autoText, inputs: autoInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    let syncEntry = MeetingSummaryTemplateCache.CachedSummary(
      templateKey: syncSpec.key, templateName: syncSpec.name,
      templateFingerprint: syncSpec.fingerprintSHA256, markdown: syncText,
      origin: .generated, inputs: syncInputs, writtenInParts: false, writer: .model,
      references: syncDoc)
    guard case .saved = try store.saveTemplateSummaryEntry(syncEntry, approvedUserEdit: nil, meeting: id)
    else { Issue.record("Expected .saved"); return }

    // Late nil clear for Auto must NOT wipe Team Sync's references
    try store.saveSummaryReferences(
      nil, expectedSummarySHA256: MeetingDocumentHash.sha256(autoText), meeting: id)
    #expect(try store.loadSummaryTemplateCache(meeting: id)?.entries[syncSpec.key]?.references == syncDoc)

    // Late Auto doc attaches to Auto without switching active away from Team Sync
    try store.saveSummaryReferences(JSONEncoder().encode(autoDoc), meeting: id)
    let after = try store.loadSummaryTemplateCache(meeting: id)
    #expect(after?.activeTemplateKey == syncSpec.key)
    #expect(after?.entries[syncSpec.key]?.references == syncDoc)
    #expect(after?.entries["auto"]?.references == autoDoc)
  }

  @Test("selectOrGenerateTemplate auto on Auto-only meeting is a no-op and never creates cache file")
  func selectAutoOnAutoOnlyMeetingIsNoOp() async throws {
    let (store, docs, id) = try makeRig()
    let autoText = "## Overview\nAuto summary."
    _ = try store.saveGeneratedSummary(
      autoText, inputs: sampleInputs(), writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    #expect(await docs.load(id))

    let writeCount = OSAllocatedUnfairLock(initialState: 0)
    let owner = makeOwner(
      documents: docs, customTemplates: { [] },
      writeOverride: { _, _, _, _, _, _, _, _ in
        writeCount.withLock { $0 += 1 }
        return MeetingSummary.Written(text: "## Overview\nNew.", inParts: false)
      })
    #expect(await owner.selectOrGenerateTemplate(id, templateKey: "auto"))
    #expect(writeCount.withLock { $0 } == 0)
    #expect(!FileManager.default.fileExists(atPath: store.summaryTemplatesURL(for: id).path))
  }

  @Test("Typing during an in-flight template switch saves the draft to its original template")
  func typingDuringInFlightSwitchSavesToOriginalTemplate() async throws {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("MeetingSummaryTemplatesTests-\(UUID().uuidString)", isDirectory: true)
    let store = MeetingStore(root: root)
    try store.prepareRoot()
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try store.create(record)
    record.state = .ready
    try store.save(record)
    let id = record.id

    let gateEnabled = OSAllocatedUnfairLock(initialState: false)
    var parkedContinuation: CheckedContinuation<Void, Never>?
    var enteredContinuation: CheckedContinuation<Void, Never>?
    let docs = MeetingDocumentsOwner(
      writer: MeetingFileWriter(store: store, writeRecord: { try $0.save($1) }),
      dependencies: .init(
        debounce: {},
        log: { _ in },
        afterGeneratedWrite: { @MainActor in
          guard gateEnabled.withLock({ $0 }) else { return }
          gateEnabled.withLock { $0 = false }
          await withCheckedContinuation { cont in
            parkedContinuation = cont
            enteredContinuation?.resume()
            enteredContinuation = nil
          }
        }))

    let autoInputs = sampleInputs()
    _ = try store.saveGeneratedSummary(
      "## Overview\nOriginal Auto.", inputs: autoInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    #expect(await docs.load(id))

    let syncSpec = MeetingSummaryTemplateBuiltIn.teamSync.spec!
    let syncInputs = sampleInputs(
      templateKey: syncSpec.key, templateFingerprint: syncSpec.fingerprintSHA256)
    let syncText = "## Overview\nTeam Sync original."
    if case .saved? = await docs.saveTemplateSummary(
      id, templateKey: syncSpec.key, templateName: syncSpec.name,
      templateFingerprint: syncSpec.fingerprintSHA256,
      text: syncText, inputs: syncInputs,
      writtenInParts: false, writer: .model, references: nil)
    {} else { Issue.record("Expected .saved") }
    #expect(await docs.switchSummaryTemplate(id, to: "auto"))

    // Park switchSummaryTemplate AFTER disk commit and BEFORE MainActor adoption.
    gateEnabled.withLock { $0 = true }
    let entered = Task { @MainActor in
      await withCheckedContinuation { enteredContinuation = $0 }
    }
    let switchTask = Task { @MainActor in
      await docs.switchSummaryTemplate(id, to: syncSpec.key)
    }
    await entered.value

    let autoDraft = "## Overview\nMy in-flight Auto edit."
    docs.setSummary(id, autoDraft)
    parkedContinuation?.resume()
    parkedContinuation = nil
    _ = await switchTask.value

    #expect(docs.activeSummaryTemplateKey(id) == "auto")
    #expect(docs.summary(id) == autoDraft)
    #expect(await docs.flushSummary(id))
    let cache = try store.loadSummaryTemplateCache(meeting: id)
    #expect(cache?.entries["auto"]?.markdown == autoDraft)
    #expect(cache?.entries["auto"]?.origin == .userEdited)
    #expect(cache?.entries[syncSpec.key]?.markdown == syncText)
    #expect(cache?.entries[syncSpec.key]?.origin == .generated)
  }

  @Test("Typing during an in-flight saveTemplateSummary saves the draft to its original template")
  func typingDuringInFlightTemplateSaveSavesToOriginalTemplate() async throws {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("MeetingSummaryTemplatesTests-\(UUID().uuidString)", isDirectory: true)
    let store = MeetingStore(root: root)
    try store.prepareRoot()
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try store.create(record)
    record.state = .ready
    try store.save(record)
    let id = record.id

    let gateEnabled = OSAllocatedUnfairLock(initialState: false)
    var parkedContinuation: CheckedContinuation<Void, Never>?
    var enteredContinuation: CheckedContinuation<Void, Never>?
    let docs = MeetingDocumentsOwner(
      writer: MeetingFileWriter(store: store, writeRecord: { try $0.save($1) }),
      dependencies: .init(
        debounce: {},
        log: { _ in },
        afterGeneratedWrite: { @MainActor in
          guard gateEnabled.withLock({ $0 }) else { return }
          gateEnabled.withLock { $0 = false }
          await withCheckedContinuation { cont in
            parkedContinuation = cont
            enteredContinuation?.resume()
            enteredContinuation = nil
          }
        }))

    let autoInputs = sampleInputs()
    _ = try store.saveGeneratedSummary(
      "## Overview\nOriginal Auto.", inputs: autoInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    #expect(await docs.load(id))

    let syncSpec = MeetingSummaryTemplateBuiltIn.teamSync.spec!
    let syncInputs = sampleInputs(
      templateKey: syncSpec.key, templateFingerprint: syncSpec.fingerprintSHA256)
    let syncText = "## Overview\nTeam Sync generated."

    gateEnabled.withLock { $0 = true }
    let entered = Task { @MainActor in
      await withCheckedContinuation { enteredContinuation = $0 }
    }
    let saveTask = Task { @MainActor in
      await docs.saveTemplateSummary(
        id, templateKey: syncSpec.key, templateName: syncSpec.name,
        templateFingerprint: syncSpec.fingerprintSHA256,
        text: syncText, inputs: syncInputs,
        writtenInParts: false, writer: .model, references: nil)
    }
    await entered.value

    let autoDraft = "## Overview\nAuto draft during template save."
    docs.setSummary(id, autoDraft)
    parkedContinuation?.resume()
    parkedContinuation = nil
    if case .saved? = await saveTask.value {} else { Issue.record("Expected .saved") }

    #expect(docs.activeSummaryTemplateKey(id) == "auto")
    #expect(docs.summary(id) == autoDraft)
    #expect(await docs.flushSummary(id))
    let cache = try store.loadSummaryTemplateCache(meeting: id)
    #expect(cache?.entries["auto"]?.markdown == autoDraft)
    #expect(cache?.entries["auto"]?.origin == .userEdited)
    #expect(cache?.entries[syncSpec.key]?.markdown == syncText)
    #expect(cache?.entries[syncSpec.key]?.origin == .generated)
  }

  // MARK: - Cloud Codex P2 Regressions

  @Test("Successful template save clears summaryPending and summaryMissed")
  func templateSaveClearsMissedAndPending() async throws {
    let (store, docs, id) = try makeRig()
    _ = try store.setSummaryPending(true, missed: true, meeting: id)
    #expect(await docs.load(id))
    #expect(docs.manifest(id)?.summaryMissed == true)

    let spec = MeetingSummaryTemplateBuiltIn.clientSales.spec!
    let inputs = sampleInputs(templateKey: spec.key, templateFingerprint: spec.fingerprintSHA256)
    let res = await docs.saveTemplateSummary(
      id, templateKey: spec.key, templateName: spec.name,
      templateFingerprint: spec.fingerprintSHA256,
      text: "## Overview\nFresh sales summary.", inputs: inputs,
      writtenInParts: false, writer: .model, references: nil)
    if case .saved? = res {} else { Issue.record("Expected .saved") }
    #expect(docs.manifest(id)?.summaryPending == nil)
    #expect(docs.manifest(id)?.summaryMissed == nil)
    let onDisk = try store.loadDocuments(meeting: id).manifest
    #expect(onDisk.summaryPending == nil)
    #expect(onDisk.summaryMissed == nil)
  }

  @Test("Editing old summary during template regeneration preserves original provenance")
  func pendingDraftPreservesOriginalProvenance() async throws {
    let (store, docs, id) = try makeRig()
    let v1Inputs = sampleInputs(configHash: "cfg-v1")
    _ = try store.saveGeneratedSummary(
      "## Overview\nOriginal v1.", inputs: v1Inputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    #expect(await docs.load(id))

    let v2Inputs = sampleInputs(configHash: "cfg-v2")
    let v2Entry = MeetingSummaryTemplateCache.CachedSummary(
      templateKey: "auto", templateName: "Auto", markdown: "## Overview\nNew v2.",
      origin: .generated, inputs: v2Inputs, writtenInParts: true, writer: .excerpts)
    if case .saved = try store.saveTemplateSummaryEntry(v2Entry, approvedUserEdit: nil, meeting: id)
    {} else { Issue.record("Expected .saved") }

    // User edits the old v1 draft still displayed in memory and flushes it.
    let edited = "## Overview\nEdited v1 draft."
    docs.setSummary(id, edited)
    #expect(await docs.flushSummary(id))
    let cache = try store.loadSummaryTemplateCache(meeting: id)
    #expect(cache?.entries["auto"]?.markdown == edited)
    #expect(cache?.entries["auto"]?.origin == .userEdited)
    #expect(cache?.entries["auto"]?.inputs == v1Inputs)
    #expect(cache?.entries["auto"]?.writtenInParts == false)
    #expect(cache?.entries["auto"]?.writer == .model)
  }

  @Test("Checked template publication rejects stale base summary")
  func templateSaveReplacingRejectsChangedBase() async throws {
    let (store, docs, id) = try makeRig()
    let autoInputs = sampleInputs()
    _ = try store.saveGeneratedSummary(
      "## Overview\nAuto v1.", inputs: autoInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    let staleBase = try store.loadDocuments(meeting: id).manifest.summary
    _ = try store.saveGeneratedSummary(
      "## Overview\nAuto v2.", inputs: autoInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    #expect(await docs.load(id))

    let spec = MeetingSummaryTemplateBuiltIn.teamSync.spec!
    let syncInputs = sampleInputs(templateKey: spec.key, templateFingerprint: spec.fingerprintSHA256)
    let res = await docs.saveTemplateSummary(
      id, templateKey: spec.key, templateName: spec.name,
      templateFingerprint: spec.fingerprintSHA256,
      text: "## Overview\nSync.", inputs: syncInputs,
      writtenInParts: false, writer: .model, references: nil,
      publication: .replacing(staleBase))
    #expect(res == .baseChanged)
    #expect(!FileManager.default.fileExists(atPath: store.summaryTemplatesURL(for: id).path))
  }

  // MARK: - PR 2B Codex R1 Regressions

  @Test("Alternate template request while EG-M is downloading reports templateError instead of vanishing")
  func templateRequestWhileEGMDownloadingReportsError() async throws {
    let (store, docs, id) = try makeRig()
    let autoText = "## Overview\nSaved Auto."
    _ = try store.saveGeneratedSummary(
      autoText, inputs: sampleInputs(providerID: "egM"), writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    #expect(await docs.load(id))

    let lane = MeetingLocalModelLane()
    let owner = MeetingSummaryOwner(
      dependencies: .init(
        isEnabled: { true },
        customTemplates: { [] },
        selection: { (.egM, "eg-m") },
        cloudModelList: { nil },
        prepare: { _, _, _ in .failure(.notReady) },
        visibleTranscript: { _ in
          .init(text: "You: Hello", speakerNames: [:], transcriptAttemptID: nil)
        },
        hasNoWords: { _ in false },
        promptFacts: { _ in nil },
        isLocalTurn: { _ in false },
        wakes: nil,
        emitFinished: { _ in },
        log: { _ in },
        presentLimit: { _, _ in },
        assignTitle: { _, _ in },
        contentReady: { _ in },
        referenceSources: { _ in nil },
        writesReferences: { _, _ in false },
        saveReferences: { _, _ in true },
        artifactRevision: { _ in nil },
        isEGMWaitingForDownload: { true },
        physicalMemoryBytes: { 16 * (1 << 30) }),
      documents: docs, lane: lane)

    #expect(await owner.selectOrGenerateTemplate(id, templateKey: "clientSales"))
    await MeetingSummaryOwnerTests.eventually("templateError shown") {
      owner.templateError[id] != nil && !owner.isWriting(id)
    }
    #expect(owner.activity[id] == nil)
    #expect(docs.summary(id) == autoText)
  }

  @Test("Starting an alternate template write or cached switch clears settled failed preview")
  func templateSwitchAndStartClearSettledFailedPreview() async throws {
    let (store, docs, id) = try makeRig()
    let autoInputs = sampleInputs()
    _ = try store.saveGeneratedSummary(
      "## Overview\nAuto.", inputs: autoInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id)
    #expect(await docs.load(id))
    let syncSpec = MeetingSummaryTemplateBuiltIn.teamSync.spec!
    let syncInputs = sampleInputs(
      templateKey: syncSpec.key, templateFingerprint: syncSpec.fingerprintSHA256)
    if case .saved? = await docs.saveTemplateSummary(
      id, templateKey: syncSpec.key, templateName: syncSpec.name,
      templateFingerprint: syncSpec.fingerprintSHA256,
      text: "## Overview\nSync.", inputs: syncInputs,
      writtenInParts: false, writer: .model, references: nil)
    {} else { Issue.record("Expected .saved") }

    let owner = makeOwner(
      documents: docs, customTemplates: { [] },
      writeOverride: { _, _, _, _, _, _, _, _ in
        throw NSError(domain: "MeetingSummaryTemplatesTests", code: 1)
      })
    // Induce a settled .failed preview first
    owner.startPreview(id, with: HistoryPolishChoice(provider: .openAI, model: "gpt-4o-mini"))
    await MeetingSummaryOwnerTests.eventually("preview failed") {
      if case .failed? = owner.previews[id] { return true }
      return false
    }
    #expect(await owner.selectOrGenerateTemplate(id, templateKey: "auto"))
    #expect(owner.previews[id] == nil)
  }

  @Test("#5769: template switch round-trip projects each version's own subtitle across reload")
  func templateSwitchProjectsOwnSubtitle() async throws {
    let (store, docs, id) = try makeRig()
    let autoInputs = sampleInputs()
    _ = try store.saveGeneratedSummary(
      "## Overview\nAuto summary.", inputs: autoInputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: id, subtitle: "Auto unique alpha.")
    #expect(await docs.load(id))
    let salesSpec = MeetingSummaryTemplateBuiltIn.clientSales.spec!
    let salesInputs = sampleInputs(
      templateKey: salesSpec.key, templateFingerprint: salesSpec.fingerprintSHA256)
    if case .saved? = await docs.saveTemplateSummary(
      id, templateKey: salesSpec.key, templateName: salesSpec.name,
      templateFingerprint: salesSpec.fingerprintSHA256,
      text: "## Overview\nSales summary.", inputs: salesInputs,
      writtenInParts: false, writer: .model, references: nil, subtitle: "Sales unique beta.")
    {} else { Issue.record("Expected sales template save") }
    #expect(docs.manifest(id)?.summary?.subtitle == "Sales unique beta.")
    #expect(try store.loadDocuments(meeting: id).manifest.summary?.subtitle == "Sales unique beta.")

    #expect(await docs.switchSummaryTemplate(id, to: "auto"))
    #expect(docs.manifest(id)?.summary?.subtitle == "Auto unique alpha.")
    #expect(try store.loadDocuments(meeting: id).manifest.summary?.subtitle == "Auto unique alpha.")

    // Non-blank edit preserves subtitle; blank edit clears it.
    _ = try store.saveSummary(
      "## Overview\nEdited auto.", origin: .userEdited, inputs: autoInputs,
      writtenInParts: false, writer: .model, meeting: id)
    #expect(try store.loadDocuments(meeting: id).manifest.summary?.subtitle == "Auto unique alpha.")
    _ = try store.saveSummary(
      "   ", origin: .userEdited, inputs: autoInputs,
      writtenInParts: false, writer: .model, meeting: id)
    #expect(try store.loadDocuments(meeting: id).manifest.summary?.subtitle == nil)
  }
}
