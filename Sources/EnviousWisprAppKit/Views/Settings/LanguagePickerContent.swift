import EnviousWisprCore
import EnviousWisprServices
import Foundation

/// #4320: what `LanguageLockSheet` shows and what each row does. The sheet renders only from this
/// value, so the same window serves dictation (`dictation(...)`, today's behaviour) and callers
/// that own a different setting (EnviousMeet's Live Preview and transcript languages), which
/// supply their own rows and actions.
struct LanguagePickerContent {
  var title: String
  /// One line of caller context under the title, or nil for none (#2436).
  var contextSubtitle: String?
  /// The Automatic row, or nil when the caller has no Auto choice in this window.
  var autoRow: LanguagePickerAutoRow?
  /// The Recent rows, already capped; empty hides the section.
  var recents: [LanguagePickerRow]
  /// The heading over the main list.
  var heading: String
  /// The text shown when the search matches nothing.
  var emptySearchText: String
  /// The main list, already filtered by the current search.
  var rows: [LanguagePickerRow]
  /// #5282: more choice lists under the main one (EnviousMeet's Apple languages that need a
  /// download), already filtered; an empty one hides.
  var extraSections: [LanguagePickerSection] = []
  /// #5282: languages listed to manage, not to choose (Apple's kept languages, with Remove).
  var managedSection: LanguagePickerManagedSection?
  /// #5282: a line and a button under the lists, offering another engine.
  var footerOffer: LanguagePickerOffer?
}

/// #5282: a heading over more choice rows.
struct LanguagePickerSection: Identifiable {
  let id: String
  let heading: String
  let rows: [LanguagePickerRow]
}

/// #5282: a folded list of languages, each with its own buttons beside its name (never inside a
/// row button). Opens by itself when `startsOpen`; the kept list always does, at the top (founder).
struct LanguagePickerManagedSection {
  let heading: String
  let startsOpen: Bool
  let items: [LanguagePickerManagedItem]
  /// A sentence under the list (why the last Remove did not finish), or nil.
  let note: String?
}

struct LanguagePickerManagedItem: Identifiable {
  let id: String
  let name: String
  let subtitle: String?
  let buttons: [LanguagePickerButton]
}

struct LanguagePickerButton: Identifiable {
  var id: String { title }
  let title: String
  /// VoiceOver and Voice Control name, naming the language.
  let accessibilityLabel: String
  let isEnabled: Bool
  let isDestructive: Bool
  let action: @MainActor () -> Void
}

/// #5282: "Need another language? ..." and its button.
struct LanguagePickerOffer {
  let text: String
  let button: LanguagePickerButton
}

/// One selectable language.
struct LanguagePickerRow: Identifiable {
  /// Stable row identity (the catalog row code for dictation, so the two English rows differ).
  let id: String
  /// The code a choice of this row writes (an exact tag such as `en-US` for Apple's engine).
  let code: String
  let nativeName: String
  let englishName: String
  /// The name in the interface language.
  let displayName: String
  let subtitle: String
  let isSelected: Bool
  let accessibilityLabel: String
  let action: @MainActor () -> Void
}

/// The Automatic row: whether Auto is the current choice, and what choosing it does.
struct LanguagePickerAutoRow {
  let isSelected: Bool
  /// #5282: the row's words when a caller's Auto means something else than dictation's
  /// (EnviousMeet's transcript Auto sets no language). nil keeps dictation's.
  var title: String? = nil
  var subtitle: String? = nil
  let action: @MainActor () -> Void

  init(
    isSelected: Bool, title: String? = nil, subtitle: String? = nil,
    action: @escaping @MainActor () -> Void
  ) {
    self.isSelected = isSelected
    self.title = title
    self.subtitle = subtitle
    self.action = action
  }
}

// MARK: - Dictation

extension LanguagePickerContent {
  /// LEFTOVER for `SpeechEngineSettingsView` only (#5414): its Hindi-only Whisper offer reads
  /// these until the Speech model page moves to the model-aware window
  /// (`dictation(models:...)`), whose NEEDS ANOTHER MODEL section replaces that offer. Delete
  /// both with the page's last use.
  static let hindiCode = "hi"
  static let hindiNeedsWhisper = String(
    localized: "Hindi needs the Whisper engine.",
    comment: "Dictation language picker and Settings notice: Hindi needs Whisper instead of Parakeet.")

  /// The dictation language window over a set of lockable codes, with no model knowledge (Live
  /// Preview's picker). `LanguageLockOptions.pickerRows` owns filtering and search. A choice uses
  /// `select` (nil is Auto).
  @MainActor
  static func dictation(
    mode: LanguageMode,
    stored: EnglishSpelling,
    lockableCodes: Set<String>?,
    contextSubtitle: String?,
    offersEnglishUK: Bool,
    query: String,
    recents: [LanguageCatalog.Entry],
    select: @escaping @MainActor (LanguageCatalog.Entry?) -> Void
  ) -> LanguagePickerContent {
    func row(_ entry: LanguageCatalog.Entry) -> LanguagePickerRow {
      dictationRow(
        entry,
        isSelected: LanguageLockOptions.isSelected(entry, mode: mode, stored: stored)
      ) { select(entry) }
    }
    // #2443: reserve "All languages" for an unfiltered list.
    let heading =
      lockableCodes == nil
      ? String(localized: "ALL LANGUAGES") : String(localized: "AVAILABLE ON THIS MAC")
    return LanguagePickerContent(
      // "Lock language" while the first row CLEARS the lock is the sheet
      // contradicting itself, the same defect r8 and r9 fixed on the page that
      // opens it. This title is true of both actions and of both presenters —
      // and it matches the Change button's copy, which already says out loud
      // that this sets the DICTATION language, not a preview-only one.
      title: String(localized: "Dictation language"),
      contextSubtitle: contextSubtitle,
      autoRow: LanguagePickerAutoRow(isSelected: isAuto(mode)) { select(nil) },
      recents: recents.map(row),
      heading: heading,
      emptySearchText: String(localized: "No language matches your search."),
      rows: LanguageLockOptions.pickerRows(
        lockableCodes: lockableCodes, query: query, offersEnglishUK: offersEnglishUK
      ).map(row))
  }

  /// #5414: the dictation language window for the model in use (approved "Dictation language"
  /// window). Automatic first, then Recent (languages the model knows), then WORKS WITH {MODEL}
  /// (ALL LANGUAGES for a model with no restriction), then NEEDS ANOTHER MODEL: languages only
  /// another OFFERED model knows. A row there never locks anything: it calls `askAnotherModel`,
  /// which opens the "needs another model" box (`LanguageNeedsModelPrompt`). Codes and "knows"
  /// come from `LanguageLockOptions` by `SpeechModelID`.
  @MainActor
  static func dictation(
    models: DictationLanguageModels,
    mode: LanguageMode,
    stored: EnglishSpelling,
    query: String,
    recents: [LanguageCatalog.Entry],
    select: @escaping @MainActor (LanguageCatalog.Entry?) -> Void,
    askAnotherModel: @escaping @MainActor (LanguageCatalog.Entry) -> Void
  ) -> LanguagePickerContent {
    let inUse = models.inUse
    let known = LanguageLockOptions.lockableCodes(forModel: inUse)
    func row(_ entry: LanguageCatalog.Entry) -> LanguagePickerRow {
      dictationRow(
        entry,
        isSelected: LanguageLockOptions.isSelected(entry, mode: mode, stored: stored)
      ) { select(entry) }
    }
    let works = LanguageLockOptions.pickerRows(
      lockableCodes: known, query: query, offersEnglishUK: true)
    // Every language some other offered model knows, minus those the model in use knows.
    let others = models.offered.filter { $0 != inUse }
    let needs = LanguageLockOptions.pickerRows(lockableCodes: nil, query: query, offersEnglishUK: true)
      .filter { entry in
        !LanguageLockOptions.isLockHonoured(entry.lockCode, in: known)
          && others.contains { LanguageLockOptions.knows($0, entry.lockCode) }
      }
      .map { entry in
        // A stored lock the model in use ignores is still marked as the stored choice.
        dictationRow(
          entry, isSelected: LanguageLockOptions.isSelected(entry, mode: mode, stored: stored)
        ) { askAnotherModel(entry) }
      }
    // A search that matches nothing at all says so under the plain heading.
    let heading =
      known == nil || (works.isEmpty && needs.isEmpty)
      ? String(localized: "ALL LANGUAGES")
      : String(
        localized: "WORKS WITH \(models.name(inUse).localizedUppercase)",
        comment:
          "Language list: heading over languages the model in use knows, in capitals. %@ is the model name, upper-cased by code.")
    var content = LanguagePickerContent(
      title: String(localized: "Dictation language"),
      contextSubtitle: nil,
      autoRow: LanguagePickerAutoRow(isSelected: isAuto(mode)) { select(nil) },
      recents: recents.filter { LanguageLockOptions.isLockHonoured($0.lockCode, in: known) }
        .map(row),
      heading: heading,
      emptySearchText: String(localized: "No language matches your search."),
      rows: works.map(row))
    content.extraSections = [
      LanguagePickerSection(
        id: "needsAnotherModel",
        heading: String(
          localized: "NEEDS ANOTHER MODEL",
          comment:
            "Language list: heading over languages the model in use does not know, in capitals."),
        rows: needs)
    ]
    return content
  }

  private static func isAuto(_ mode: LanguageMode) -> Bool {
    if case .auto = mode { return true }
    return false
  }

  /// A dictation row from a catalog entry.
  static func dictationRow(
    _ entry: LanguageCatalog.Entry, isSelected: Bool, requirement: String? = nil,
    action: @escaping @MainActor () -> Void
  ) -> LanguagePickerRow {
    let name = accessibilityLabel(for: entry)
    return LanguagePickerRow(
      id: entry.code, code: entry.lockCode, nativeName: entry.nativeName,
      englishName: entry.englishName, displayName: entry.displayName,
      subtitle: requirement ?? LanguageCatalog.pickerSubtitle(for: entry), isSelected: isSelected,
      accessibilityLabel: requirement.map { "\(name). \($0)" } ?? name, action: action)
  }

  /// #3124: the two English rows differ only by spelling, so VoiceOver says which.
  static func accessibilityLabel(for entry: LanguageCatalog.Entry) -> String {
    entry.spelling == nil
      ? accessibilityLabel(displayName: entry.displayName, nativeName: entry.nativeName)
      : String(
        localized: "language.picker.spellingAccessibility",
        defaultValue: "\(entry.displayName), \(LanguageCatalog.pickerSubtitle(for: entry))",
        comment:
          "Dictation language picker, VoiceOver: an English spelling row. The first %@ is the row's name, the second says which spelling it uses."
      )
  }

  /// A language row's VoiceOver and Voice Control name: its name in the interface language and the
  /// native name the row shows, so a spoken "click Deutsch" finds the row in either window.
  static func accessibilityLabel(displayName: String, nativeName: String) -> String {
    // "English (United States), native English (United States)" says nothing twice.
    guard nativeName != displayName else { return displayName }
    return String(
      localized: "\(displayName), native \(nativeName)",
      comment:
        "Language picker (dictation and EnviousMeet), VoiceOver: a language row. The first %@ is the language's name, the second its name in its own language."
    )
  }

  /// The Recent entries: `SessionLanguageMemory.usage24h` (written by the detector stack in W2),
  /// newest first, mapped to catalog rows. Silently drops unknown codes. nil or undecodable data
  /// gives none (the section hides; there is no empty state).
  static func dictationRecents(
    memoryData: Data?,
    now: Date,
    lockableCodes: Set<String>?,
    stored: EnglishSpelling,
    offersEnglishUK: Bool,
    maxRecents: Int = 5
  ) -> [LanguageCatalog.Entry] {
    guard let memoryData,
      let memory = try? JSONDecoder().decode(SessionLanguageMemory.self, from: memoryData)
    else { return [] }

    // Honor the 24-hour TTL on SessionLanguageMemory.usage24h here in the
    // UI layer too, so a user who opens Settings after a day without
    // dictating does not see stale "Recent" langs. The detector's own
    // pruneExpiredUsage only runs when the detector does; this keeps the
    // UI consistent with the cache's expiration contract.
    let ttl = SessionLanguageMemory.usageCacheTTL
    let sorted = memory.usage24h
      .filter { now.timeIntervalSince($0.value.lastSeen) <= ttl }
      .sorted { $0.value.lastSeen > $1.value.lastSeen }
      // #1678: the engine restriction applies BEFORE the recency cap, not after.
      // Recents are cross-engine — a user who dictated Japanese on the
      // multilingual engine and then switched engines would otherwise be offered
      // Japanese here, which the fast engine cannot honour. Filtering after
      // `prefix` would also silently shorten the list instead of showing the
      // next eligible language.
      .filter { LanguageLockOptions.isLockHonoured($0.key, in: lockableCodes) }
      .prefix(maxRecents)
      .compactMap { pair -> LanguageCatalog.Entry? in
        guard LanguageTypes.isSupported(pair.key) else { return nil }
        // #3124: a recent "en" is shown as the English the user has chosen, and only as a row
        // this sheet is allowed to offer.
        return LanguageLockOptions.recentRow(
          code: pair.key, stored: stored, offersEnglishUK: offersEnglishUK)
      }
    return Array(sorted)
  }

  /// One owner for the dictation write order and the telemetry decision
  /// (`LanguageLockOptions.apply`): the event is read before any mutation, and
  /// the spelling is written before the lock (#3124); then the event is reported,
  /// then the window closes. nil is Auto.
  @MainActor
  static func commitDictation(
    _ entry: LanguageCatalog.Entry?,
    to settings: SettingsManager,
    track: (_ fromLang: String, _ toLang: String, _ reason: String) -> Void = { from, to, reason in
      TelemetryService.shared.trackManualLockUsed(fromLang: from, toLang: to, reason: reason)
    },
    dismiss: () -> Void = {}
  ) {
    let event = LanguageLockOptions.apply(entry, to: settings)
    track(event.fromLang, event.toLang, event.reason)
    dismiss()
  }
}

// MARK: - Record and translate (#5005)

extension LanguagePickerContent {
  /// The languages the Record and translate key can translate into, in picker order. English (UK)
  /// is a spelling of English, not a language the cloud engine can be asked for, so it is not here
  /// (`lockCode == code` drops it).
  static var translationLanguageRows: [LanguageCatalog.Entry] {
    LanguageCatalog.sortedForDisplay.filter { $0.code == $0.lockCode }
  }

  /// #5005: the Record and translate key's language window. Every translation language, searched
  /// by `LanguageLockOptions.pickerRows` (the dictation window's own search), one row selected (the
  /// key's saved language, English by default), no Automatic and no Recent. A choice writes only
  /// the key's language (`select`, which persists `translateKeyTarget`), then closes the window.
  @MainActor
  static func translateKey(
    query: String, selected: DictationTranslationTarget,
    select: @escaping @MainActor (DictationTranslationTarget) -> Void
  ) -> LanguagePickerContent {
    let matching = Set(
      LanguageLockOptions.pickerRows(lockableCodes: nil, query: query, offersEnglishUK: false)
        .map(\.code))
    let rows = translationLanguageRows.filter { matching.contains($0.code) }.compactMap {
      entry -> LanguagePickerRow? in
      guard let target = DictationTranslationTarget(rawValue: entry.code) else { return nil }
      return dictationRow(entry, isSelected: target == selected) { select(target) }
    }
    return LanguagePickerContent(
      title: String(localized: KeybindsSettingsCopy.translateIntoLabel), contextSubtitle: nil,
      autoRow: nil, recents: [], heading: String(localized: "ALL LANGUAGES"),
      emptySearchText: String(localized: "No language matches your search."), rows: rows)
  }

  /// A Record and translate language choice: persist it, then close the window.
  @MainActor
  static func commitTranslateKey(
    _ target: DictationTranslationTarget, to settings: SettingsManager, dismiss: () -> Void = {}
  ) {
    settings.translateKeyTarget = target
    dismiss()
  }
}

// MARK: - EnviousMeet

extension LanguagePickerContent {
  /// #4320 / #5282: the EnviousMeet Live Preview language window. Rows are the window's engine's
  /// languages read now (`MeetingLiveWordsRowModel.languages(for:)`: Apple's exact runtime tags,
  /// such as `en-US` and `en-GB`, or Universal's catalogue codes), for the saved engine or, with
  /// none saved, the one the row model would use (`effectiveEngine`). No Automatic (live text needs
  /// one language) and no Recent. A choice writes only the meeting's live language, never
  /// dictation's, and reports nothing.
  ///
  /// Apple (#5282): languages on this Mac first, then those that need a download (a choice saves
  /// it and starts the download), then the kept list shared with dictation, with Remove, and an
  /// offer of Universal for any other language.
  @MainActor
  static func meetingLive(
    model: MeetingLiveWordsRowModel, query: String,
    dismiss: @escaping @MainActor () -> Void
  ) -> LanguagePickerContent {
    guard let engine = model.windowEngine else {
      return meetingLiveContent(rows: [], query: query)
    }
    func row(
      _ option: MeetingLiveWordsRowModel.LanguageOption, subtitle: String? = nil,
      action: @escaping @MainActor () -> Void
    ) -> LanguagePickerRow {
      let names = liveNames(engine: engine, option: option)
      let name = accessibilityLabel(displayName: option.name, nativeName: names.native)
      return LanguagePickerRow(
        id: option.code, code: option.code, nativeName: names.native, englishName: names.english,
        displayName: option.name, subtitle: subtitle ?? option.code,
        isSelected: model.selectedEngine == engine && option.code == model.selectedLanguage,
        accessibilityLabel: subtitle.map { "\(name). \($0)" } ?? name, action: action)
    }
    let options = model.languages(for: engine)
    // #5282 review: the pick that completes a Universal choice starts its download; say so first.
    let pickDownloads =
      engine == .universal && model.languagePickStartsUniversalDownload
      ? String(localized: MeetingTranscriptionCopy.downloadsUniversalWhenChosen) : nil
    // A meeting that started while the Apple window's Universal list was open: the pick waits
    // for it to end, says so, and the window stays open (#5282 review).
    let pickWaits = engine == .universal && model.browsingUniversal && !model.universalSwitchCanStart
    let choose: (MeetingLiveWordsRowModel.LanguageOption) -> LanguagePickerRow = { option in
      if pickWaits {
        return row(option, subtitle: MeetingDownloadAdmission.refusal) {}
      }
      return row(option, subtitle: pickDownloads) {
        Task { await model.selectLanguage(option.code, listedFor: engine) }
        dismiss()
      }
    }
    guard engine == .apple else {
      return meetingLiveContent(rows: options.map(choose), query: query)
    }
    let onMac = options.filter { model.appleInstalled($0.code) }.map(choose)
    let needsDownload = options.filter { !model.appleInstalled($0.code) }.map { option in
      let subtitle: LocalizedStringResource? =
        model.meetingActive
        ? MeetingTranscriptionCopy.downloadsAfterMeeting
        : model.appleKeepLimit == 0
          ? nil
          : model.appleKeptListBlocks(option.code)
          ? MeetingTranscriptionCopy.removeKeptFirst
          // One Apple download at a time: a second pick is saved, and its Download waits.
          : model.appleDownloadingTag != nil
            ? MeetingTranscriptionCopy.downloadsAfterCurrent
            : MeetingTranscriptionCopy.downloadsWhenChosen
      // macOS keeps no languages on this Mac right now: no Remove can help.
      let text = subtitle.map { String(localized: $0) } ?? LivePreviewSettingsCopy.keptZeroCapacity
      return row(option, subtitle: text) {
        model.selectAndDownloadApple(option.code)
        dismiss()
      }
    }
    var content = meetingLiveContent(rows: onMac, query: query)
    // #5282 review: "Select your language" only over rows to select; a search with no match at
    // all keeps the plain heading above "No language matches your search."
    if !content.rows.isEmpty {
      content.heading = String(localized: MeetingTranscriptionCopy.onThisMacHeading).localizedUppercase
    }
    content.extraSections = [
      LanguagePickerSection(
        id: "needsDownload",
        heading: String(localized: MeetingTranscriptionCopy.needsDownloadHeading).localizedUppercase,
        rows: needsDownload.filter { matches($0, query: query) })
    ]
    content.managedSection = keptSection(model: model, dismiss: dismiss)
    // A language Universal cannot keep (Cantonese) is cleared by the switch, which then starts
    // nothing: the window stays open on Universal's list to choose one (#5282 review).
    let keepsLanguage = model.selectedLanguage.map {
      MeetingLiveWordsChoice.universalLanguageCodes.contains(MeetingLiveWordsChoice.catalogueCode($0))
    } ?? false
    let universalTitle = String(
      localized: !keepsLanguage
        ? MeetingTranscriptionCopy.chooseUniversalLanguage
        : model.universalNeedsDownload
          ? MeetingTranscriptionCopy.useUniversalAndDownload : MeetingTranscriptionCopy.useUniversal)
    content.footerOffer = LanguagePickerOffer(
      text: MeetingTranscriptionCopy.universalOffer(MeetingLiveWordsChoice.universalLanguageCodes.count),
      button: LanguagePickerButton(
        title: universalTitle, accessibilityLabel: universalTitle,
        // A language Apple cannot listen for waits for the meeting to end (Apple cannot stand in).
        isEnabled: keepsLanguage || model.universalSwitchCanStart,
        isDestructive: false
      ) {
        if keepsLanguage {
          Task { await model.selectEngine(.universal) }
          dismiss()
        } else {
          model.chooseUniversalLanguage()
        }
      })
    return content
  }

  /// #5282: Apple's kept languages (shared with dictation) with Remove, which asks first, and
  /// Use and download on one kept for dictation that the meeting module offers but lacks.
  @MainActor
  static func keptSection(
    model: MeetingLiveWordsRowModel, dismiss: @escaping @MainActor () -> Void
  ) -> LanguagePickerManagedSection? {
    guard let limit = model.appleKeepLimit else { return nil }
    let note = model.appleRemoveNotice ?? (model.meetingActive ? MeetingDownloadAdmission.refusal : nil)
    guard !model.appleKept.isEmpty else {
      // The last Remove emptied the list but did not finish (or it was already gone): say why.
      return model.appleRemoveNotice.map {
        LanguagePickerManagedSection(
          heading: MeetingTranscriptionCopy.keptHeading(0, limit).localizedUppercase,
          startsOpen: true, items: [], note: $0)
      }
    }
    let items = model.appleKept.map { pack -> LanguagePickerManagedItem in
      let name = pack.localizedName
      let removeTitle = String(localized: MeetingTranscriptionCopy.remove)
      let idle = model.appleRemovingTag == nil && !model.meetingActive
      if model.appleRemoveConfirming == pack.tag {
        let cancel = String(localized: MeetingTranscriptionCopy.cancel)
        return LanguagePickerManagedItem(
          id: pack.tag, name: name,
          subtitle: String(localized: MeetingTranscriptionCopy.confirmRemove),
          buttons: [
            LanguagePickerButton(
              title: removeTitle, accessibilityLabel: MeetingTranscriptionCopy.removeName(name),
              isEnabled: idle, isDestructive: true
            ) { model.removeApplePack(pack.tag) },
            LanguagePickerButton(
              title: cancel, accessibilityLabel: cancel, isEnabled: true, isDestructive: false
            ) { model.cancelRemoveApplePack() },
          ])
      }
      let meetingOffers = model.appleMeetingSupported.contains(pack.tag)
      // macOS can delete a kept pack from both speech modules: say so, as the dictation
      // picker does, before "for dictation only".
      let subtitle: String =
        pack.isInstalled
        ? String(localized: MeetingTranscriptionCopy.readyForMeetings)
        : pack.keptStatus == .missing
          ? LivePreviewSettingsCopy.keptMissing
          : meetingOffers
            ? String(localized: MeetingTranscriptionCopy.keptNotForMeetings)
            : String(localized: MeetingTranscriptionCopy.keptMeetingsCannotUse)
      var buttons: [LanguagePickerButton] = []
      if !pack.isInstalled, meetingOffers {
        buttons.append(
          LanguagePickerButton(
            title: String(localized: MeetingTranscriptionCopy.downloadForMeetings),
            accessibilityLabel: MeetingTranscriptionCopy.downloadName(name),
            // One Apple download at a time: this one is offered again when the current one ends.
            isEnabled: idle && model.appleDownloadingTag == nil, isDestructive: false
          ) {
            model.selectAndDownloadApple(pack.tag)
            dismiss()
          })
      }
      let removing = model.appleRemovingTag == pack.tag
      buttons.append(
        LanguagePickerButton(
          title: removing ? String(localized: MeetingTranscriptionCopy.removing) : removeTitle,
          accessibilityLabel: MeetingTranscriptionCopy.removeName(name), isEnabled: idle,
          isDestructive: true
        ) { model.askToRemoveApplePack(pack.tag) })
      return LanguagePickerManagedItem(
        id: pack.tag, name: name, subtitle: subtitle, buttons: buttons)
    }
    return LanguagePickerManagedSection(
      heading: MeetingTranscriptionCopy.keptHeading(model.appleKept.count, limit).localizedUppercase,
      startsOpen: true, items: items, note: note)
  }

  private static func meetingLiveContent(rows: [LanguagePickerRow], query: String)
    -> LanguagePickerContent
  {
    LanguagePickerContent(
      title: String(localized: MeetingsCopy.liveLanguageTitle), contextSubtitle: nil,
      autoRow: nil, recents: [], heading: String(localized: MeetingsCopy.liveLanguageListHeading),
      emptySearchText: String(localized: "No language matches your search."),
      rows: rows.filter { matches($0, query: query) })
  }

  /// A live row's native and English names, for search. Universal codes are catalogue entries;
  /// Apple's exact tags (such as `en-GB`) are named by the locale itself, region included, so two
  /// regions of one language stay two rows.
  static func liveNames(
    engine: LivePreviewEngineChoice, option: MeetingLiveWordsRowModel.LanguageOption
  ) -> (native: String, english: String) {
    switch engine {
    case .universal:
      let entry = LanguageCatalog.entry(for: option.code)
      return (entry.nativeName, entry.englishName)
    case .apple:
      let native =
        Locale(identifier: option.code).localizedString(forIdentifier: option.code) ?? option.name
      let english =
        Locale(identifier: "en").localizedString(forIdentifier: option.code) ?? option.name
      return (native, english)
    }
  }

  /// #4320 / #5282: the EnviousMeet Transcript language window. Auto first (it sets no
  /// language), then the languages the transcription model can write; on Parakeet, Whisper's
  /// other languages follow under Needs Whisper, where a choice locks the language and switches
  /// the model to Whisper (`MeetingTranscriptEngineRowModel.lockOnWhisper`). No English (UK) and
  /// no Recent. A choice locks only the meeting transcript's language.
  @MainActor
  static func meetingTranscript(
    model: MeetingLiveWordsRowModel, engineModel: MeetingTranscriptEngineRowModel, query: String,
    dismiss: @escaping @MainActor () -> Void
  ) -> LanguagePickerContent {
    let engine = engineModel.selectedEngine
    let locked: String? = {
      if case .locked(let code) = model.transcriptLanguage { return code }
      return nil
    }()
    let all = LanguageLockOptions.pickerRows(
      lockableCodes: LanguageLockOptions.lockableCodes(for: MeetingEngineChoice.whisper.backendType),
      query: query, offersEnglishUK: false)
    let writes = all.filter { MeetingWiring.engineSupports(engine, $0.lockCode) }
    let rows = writes.map { entry in
      dictationRow(entry, isSelected: entry.lockCode == locked) {
        model.transcriptLanguage = .locked(entry.lockCode)
        dismiss()
      }
    }
    let needsWhisper = all.filter { !MeetingWiring.engineSupports(engine, $0.lockCode) }.map { entry in
      dictationRow(
        entry, isSelected: entry.lockCode == locked,
        // Whisper's setup cannot start during a meeting: the choice is saved, its download waits.
        requirement: String(
          localized: !engineModel.canSwitchToWhisper
            ? MeetingTranscriptionCopy.needsWhisperAfterMeeting
            : engineModel.whisperDownloadStartsOnSwitch
              ? MeetingTranscriptionCopy.needsWhisperRowDownloads
              : MeetingTranscriptionCopy.needsWhisperRow)
      ) {
        engineModel.lockOnWhisper(entry.lockCode)
        dismiss()
      }
    }
    var content = LanguagePickerContent(
      title: String(localized: MeetingsCopy.transcriptLanguageTitle), contextSubtitle: nil,
      autoRow: LanguagePickerAutoRow(
        isSelected: locked == nil, title: String(localized: MeetingTranscriptionCopy.autoTitle),
        subtitle: String(localized: MeetingTranscriptionCopy.autoSubtitle)
      ) {
        model.transcriptLanguage = .auto
        dismiss()
      },
      recents: [],
      heading: MeetingsCopy.transcriptLanguageListHeading(
        MeetingTranscriptEngineRowTitles.title(of: engine)
      ).uppercased(),
      emptySearchText: String(localized: "No language matches your search."), rows: rows)
    content.extraSections = [
      LanguagePickerSection(
        id: "needsWhisper",
        heading: String(localized: MeetingTranscriptionCopy.needsWhisperHeading).localizedUppercase,
        rows: needsWhisper)
    ]
    return content
  }

  /// Whether a caller-built row matches the search, by the fields `LanguageLockOptions.pickerRows`
  /// searches (shown, English and native names and the code), case-insensitive, ignoring
  /// surrounding whitespace. Apple's live tags are not catalogue entries, so they cannot go
  /// through `pickerRows` itself.
  static func matches(_ row: LanguagePickerRow, query: String) -> Bool {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !needle.isEmpty else { return true }
    return row.displayName.lowercased().contains(needle)
      || row.englishName.lowercased().contains(needle)
      || row.nativeName.lowercased().contains(needle)
      || row.code.lowercased().contains(needle)
  }
}
