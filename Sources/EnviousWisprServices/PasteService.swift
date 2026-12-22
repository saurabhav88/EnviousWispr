import AppKit
import ApplicationServices
import Carbon.HIToolbox
import EnviousWisprCore
import UniformTypeIdentifiers
import os

/// Receipt returned by pasteboard copy/publish operations so callers can verify both write
/// completion and resulting `changeCount` ownership without synchronous content readbacks (#2705).
public struct ClipboardWriteReceipt: Equatable, Sendable {
  public let wrote: Bool
  public let changeCount: Int
  /// True when another writer interleaved before `publish` finished (`after != clearCount`), so
  /// a newer foreign copy may already be on the board and callers must treat ownership as lost
  /// rather than rolling back or falling back to Tier 3.
  public let lostOwnership: Bool

  public init(wrote: Bool, changeCount: Int, lostOwnership: Bool = false) {
    self.wrote = wrote
    self.changeCount = changeCount
    self.lostOwnership = lostOwnership
  }

  /// True when the write succeeded, did not lose ownership mid-publish, advanced `changeCount`
  /// past `previousCount`, and still owns the current pasteboard generation.
  public func ownsBoard(on pasteboard: NSPasteboard, previousCount: Int) -> Bool {
    wrote && !lostOwnership && changeCount != previousCount && pasteboard.changeCount == changeCount
  }
}

/// Immutable snapshot of all pasteboard contents at a point in time.
public struct ClipboardSnapshot: Sendable {
  /// Raw data keyed by pasteboard type, preserving every representation.
  public let items: [[NSPasteboard.PasteboardType: Data]]
  /// `NSPasteboard.changeCount` at the moment the snapshot was taken.
  public let changeCount: Int

  public init(items: [[NSPasteboard.PasteboardType: Data]], changeCount: Int) {
    self.items = items
    self.changeCount = changeCount
  }
}

/// Which paste tier succeeded — logged for compatibility analytics.
public enum PasteTier: String, Sendable {
  case axDirect = "ax_direct"
  case cgEvent = "cgevent"
  case appleScript = "applescript"
  /// Language-agnostic Edit > Paste menu command driven via Accessibility
  /// (#729). Used for non-text container roles (Word/Excel/Numbers/OneNote)
  /// where Cmd+V can't be aimed at a writable element.
  case menuPaste = "menu_paste"
  case clipboardOnly = "clipboard_only"
}

/// #1070: raw Accessibility subrole outcome distinguishing confirmed absence (`.noValue` /
/// `.attributeUnsupported`) from a failed or malformed read. Used by UTM's canvas classifier so
/// an unreadable subrole never looks like a confirmed absent subrole.
public enum PasteSubroleRead: Equatable, Sendable {
  case present(String)
  case confirmedAbsent
  case unreadable
}

/// #1070: bounded Accessibility read of a captured element's window `AXIdentifier`.
public enum PasteFocusWindowIdentifier: Equatable, Sendable {
  case value(String)
  case absent
  case unreadable
}

public struct PasteElementDiagnostics: Equatable, Sendable {
  private static let maxAttributeLength = 128
  private static let allowedAttributeCharacters = CharacterSet.alphanumerics.union(
    CharacterSet(charactersIn: "._:-"))

  public let role: String?
  public let subrole: String?
  public let roleSource: String
  public let subroleStatus: String
  public let subroleRead: PasteSubroleRead

  public init(
    role: String?, subrole: String?, roleSource: String, subroleStatus: String,
    subroleRead: PasteSubroleRead? = nil
  ) {
    let sanitizedSubrole = Self.sanitizedAXAttribute(subrole)
    self.role = Self.sanitizedAXAttribute(role)
    self.subrole = sanitizedSubrole
    self.roleSource = roleSource
    self.subroleStatus = subroleStatus
    if let subroleRead {
      self.subroleRead = subroleRead
    } else if let sanitizedSubrole {
      self.subroleRead = .present(sanitizedSubrole)
    } else {
      self.subroleRead = .unreadable
    }
  }

  public static let missing = PasteElementDiagnostics(
    role: nil, subrole: nil, roleSource: "missing", subroleStatus: "missing",
    subroleRead: .unreadable)
  public static let unavailable = PasteElementDiagnostics(
    role: nil, subrole: nil, roleSource: "unavailable", subroleStatus: "unavailable",
    subroleRead: .unreadable)

  public static func classifySubroleRead(error: AXError, value: CFTypeRef?) -> PasteSubroleRead {
    switch error {
    case .noValue, .attributeUnsupported:
      return .confirmedAbsent
    case .success:
      guard let raw = value as? String, let sanitized = sanitizedAXAttribute(raw) else {
        return .unreadable
      }
      return .present(sanitized)
    default:
      return .unreadable
    }
  }

  public static func sanitizedAXAttribute(_ value: String?) -> String? {
    guard let value else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    let sanitizedScalars = trimmed.unicodeScalars.map { scalar in
      Self.allowedAttributeCharacters.contains(scalar) ? Character(scalar) : "_"
    }
    let sanitized = String(sanitizedScalars).prefix(Self.maxAttributeLength)
    return sanitized.isEmpty ? nil : String(sanitized)
  }
}

/// Handles copying text to clipboard and pasting into the active app.
public enum PasteService {

  /// AX roles that accept text insertion. `package`: the #3961 window gate in the Pipeline
  /// module admits a replacement field by this same set.
  package static let textRoles: Set<String> = [
    kAXTextFieldRole as String,
    kAXTextAreaRole as String,
    kAXComboBoxRole as String,
    "AXSearchField",
  ]

  /// One live Accessibility attribute read of `element`. The default copier of
  /// `capturedTargetFacts`, so tests can script and count the reads (#5312).
  package static func liveCopyAttribute(
    _ element: AXUIElement, _ attribute: CFString
  ) -> (AXError, CFTypeRef?) {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, attribute, &value)
    return (err, value)
  }

  /// Check if an AX element has a text input role (AXTextField, AXTextArea, etc.).
  public static func isTextFieldRole(_ element: AXUIElement) -> Bool {
    isTextRole(readRawRole(element, copyAttribute: liveCopyAttribute))
  }

  /// What the paste path reads from the captured element before it classifies focus: the
  /// text-role decision and the privacy-safe diagnostics. The one owner of that acquisition
  /// (#5312); `isTextFieldRole` and this share `readRawRole` and `isTextRole`.
  ///
  /// Ordinary apps: ONE role read decides and reports (#5312, Sentry ENVIOUSWISPR-CG: each extra
  /// read of a busy app's element can hold the main thread). The subrole is not read; it only
  /// changes routing inside `classifyPasteFocus`'s keystroke-forwarding branch.
  /// Keystroke-forwarding apps (remote desktop, Screen Sharing, VMs): today's reads in today's
  /// order. The second role read is load-bearing there: when read 1 fails and read 2 returns
  /// `AXSharedScreen`, the classifier can still choose `.remoteSession`.
  package static func capturedTargetFacts(
    _ element: AXUIElement,
    keystrokeForwarding: Bool,
    copyAttribute: (AXUIElement, CFString) -> (AXError, CFTypeRef?) =
      PasteService.liveCopyAttribute
  ) -> (roleIsTextField: Bool, diagnostics: PasteElementDiagnostics) {
    let decidingRole = readRawRole(element, copyAttribute: copyAttribute)
    let roleIsTextField = isTextRole(decidingRole)
    guard keystrokeForwarding else {
      return (roleIsTextField, ordinaryDiagnostics(decidingRole))
    }
    let diagnostics = capturedElementDiagnostics(element, copyAttribute: copyAttribute)
    return (roleIsTextField, diagnostics)
  }

  /// Ordinary-app report from the deciding role read. `not_read`: the subrole was skipped on
  /// purpose, distinct from `missing` (read, absent) and `unavailable` (read failed).
  private static func ordinaryDiagnostics(
    _ read: (error: AXError, value: CFTypeRef?)
  ) -> PasteElementDiagnostics {
    guard
      read.error == .success,
      let role = PasteElementDiagnostics.sanitizedAXAttribute(read.value as? String)
    else {
      return .unavailable
    }
    return PasteElementDiagnostics(
      role: role, subrole: nil, roleSource: "captured_target", subroleStatus: "not_read",
      subroleRead: .unreadable)
  }

  private static func readRawRole(
    _ element: AXUIElement, copyAttribute: (AXUIElement, CFString) -> (AXError, CFTypeRef?)
  ) -> (error: AXError, value: CFTypeRef?) {
    let (err, value) = copyAttribute(element, kAXRoleAttribute as CFString)
    return (err, value)
  }

  private static func isTextRole(_ read: (error: AXError, value: CFTypeRef?)) -> Bool {
    guard read.error == .success, let role = read.value as? String else { return false }
    return textRoles.contains(role)
  }

  /// Reads privacy-safe role metadata from the captured AX element handle.
  /// This is queried at paste time, not snapshotted at recording start.
  private static func capturedElementDiagnostics(
    _ element: AXUIElement, copyAttribute: (AXUIElement, CFString) -> (AXError, CFTypeRef?)
  ) -> PasteElementDiagnostics {
    let (roleErr, roleRef) = readRawRole(element, copyAttribute: copyAttribute)
    guard
      roleErr == .success,
      let role = PasteElementDiagnostics.sanitizedAXAttribute(roleRef as? String)
    else {
      return .unavailable
    }

    let (subroleErr, subroleRef) = copyAttribute(element, kAXSubroleAttribute as CFString)
    let subrole =
      subroleErr == .success
      ? PasteElementDiagnostics.sanitizedAXAttribute(subroleRef as? String)
      : nil
    let subroleStatus: String =
      subroleErr == .success
      ? (subrole == nil ? "missing" : "present")
      : "unavailable"
    let subroleRead = PasteElementDiagnostics.classifySubroleRead(
      error: subroleErr, value: subroleRef)

    return PasteElementDiagnostics(
      role: role,
      subrole: subrole,
      roleSource: "captured_target",
      subroleStatus: subroleStatus,
      subroleRead: subroleRead
    )
  }

  // MARK: - Clipboard
  //
  // Every entry point below takes the board as a DEFAULTED parameter rather than
  // reaching for `NSPasteboard.general` internally. Production passes nothing and
  // gets the user's clipboard, exactly as before; tests pass an isolated
  // `NSPasteboard.withUniqueName()` board so a test run can never write to the
  // developer's real clipboard (#2146).
  //
  // The parameter is the whole fix, so do not "simplify" it away: with the
  // singleton hard-coded here, seven tests wrote fixture text to the founder's
  // clipboard and the change-count guard below then DECLINED to put it back,
  // because a concurrently-running suite had advanced the count. The guard is
  // correct; the shared board was the defect.

  /// The intended clipboard lifetime and marking policy (#3528). Clipboard managers that
  /// follow the nspasteboard.org convention skip marked writes. Every caller names a kind.
  public enum WriteKind: Sendable {
    /// We will undo this write (paste then restore the user's clipboard). Carries the marker.
    case temporary
    /// The text is meant to stay on the clipboard (auto-copy, copy buttons, paste-miss fallback).
    case kept
    /// The user requested a kept copy and chose to hide it from clipboard history.
    case keptHidden
    /// #5556: text shaped by what is on screen, on the board only for one Cmd+V. Carries the marker,
    /// and Universal Clipboard does not offer it to the user's other devices.
    case thisMacOnly
  }

  /// The nspasteboard.org marker for "on the board only briefly, do not record in a history".
  public static let transientMarkerType = NSPasteboard.PasteboardType(
    "org.nspasteboard.TransientType")

  private static let maxTrackedOwnedBoards = 8
  // Lock-protected so `publish` and `restoreClipboard` preserve their nonisolated public signatures
  // while sharing write provenance safely with `@MainActor` bounded readers (#5478).
  private static let ownedBoardWrites = OSAllocatedUnfairLock<
    [(boardName: String, changeCount: Int)]
  >(initialState: [])

  private static func recordOwnedBoardWrite(on pasteboard: NSPasteboard, changeCount: Int) {
    let boardName = pasteboard.name.rawValue
    ownedBoardWrites.withLock { entries in
      entries.removeAll { $0.boardName == boardName }
      entries.append((boardName: boardName, changeCount: changeCount))
      if entries.count > maxTrackedOwnedBoards {
        entries.removeFirst(entries.count - maxTrackedOwnedBoards)
      }
    }
  }

  private static func clearOwnedBoardWrite(for pasteboard: NSPasteboard) {
    let boardName = pasteboard.name.rawValue
    ownedBoardWrites.withLock { entries in
      entries.removeAll { $0.boardName == boardName }
    }
  }

  private static func isOwnedBoardWrite(on pasteboard: NSPasteboard, changeCount: Int) -> Bool {
    let boardName = pasteboard.name.rawValue
    return ownedBoardWrites.withLock { entries in
      guard let index = entries.firstIndex(where: { $0.boardName == boardName }) else {
        return false
      }
      if entries[index].changeCount == changeCount {
        return true
      }
      entries.remove(at: index)
      return false
    }
  }

  /// The only place a `WriteKind` becomes bytes on the board (#3528).
  /// Marked writes publish text and marker as ONE item in ONE `writeObjects`, so no
  /// manager can see the text without its marker.
  @discardableResult
  private static func publish(_ text: String, to pasteboard: NSPasteboard, kind: WriteKind)
    -> ClipboardWriteReceipt
  {
    let before = pasteboard.changeCount
    let clearCount: Int
    let didSetOrWrite: Bool
    switch kind {
    case .kept:
      clearCount = pasteboard.clearContents()
      didSetOrWrite = pasteboard.setString(text, forType: .string)
    case .temporary, .keptHidden, .thisMacOnly:
      let item = NSPasteboardItem()
      item.setString(text, forType: .string)
      // A refused marker leaves the text unmarked, which is today's behaviour (#3528 plan Q7).
      _ = item.setData(Data(), forType: transientMarkerType)
      clearCount =
        kind == .thisMacOnly
        ? pasteboard.prepareForNewContents(with: .currentHostOnly) : pasteboard.clearContents()
      didSetOrWrite = pasteboard.writeObjects([item])
    }
    let after = pasteboard.changeCount
    let wrote = didSetOrWrite && clearCount != before && after == clearCount
    let lostOwnership = after != clearCount
    if wrote && !lostOwnership {
      recordOwnedBoardWrite(on: pasteboard, changeCount: after)
    } else {
      clearOwnedBoardWrite(for: pasteboard)
    }
    return ClipboardWriteReceipt(
      wrote: wrote,
      changeCount: lostOwnership ? (clearCount != before ? clearCount : before) : after,
      lostOwnership: lostOwnership)
  }

  /// Copy text to the supplied pasteboard.
  @discardableResult
  public static func copyToClipboard(
    _ text: String,
    to pasteboard: NSPasteboard = .general,
    kind: WriteKind
  ) -> ClipboardWriteReceipt {
    publish(text, to: pasteboard, kind: kind)
  }

  /// Copy text to the supplied pasteboard and return its write receipt (write status + change count).
  public static func copyToClipboardReturningChangeCount(
    _ text: String,
    to pasteboard: NSPasteboard = .general,
    kind: WriteKind
  ) -> ClipboardWriteReceipt {
    publish(text, to: pasteboard, kind: kind)
  }

  /// Whether `pasteboard`'s string equals `text` in UTF-16 code units.
  /// Retained for existing unit-test assertions and compatibility helpers.
  public static func boardHolds(_ text: String, _ pasteboard: NSPasteboard) -> Bool {
    pasteboard.string(forType: .string).map { $0.utf16.elementsEqual(text.utf16) } ?? false
  }

  /// Wall-clock time budget for off-main clipboard materialization and plain-text decoding (#4899).
  package static let clipboardSnapshotBudgetSeconds: Double = axMessagingTimeoutSeconds

  /// Shared off-main serial lane for pasteboard reads.
  package static let sharedClipboardReadLane = ClipboardReadLane()

  /// Separate off-main serial lane for decoding already-captured in-memory snapshots (`RTF`/text)
  /// so a wedged external pasteboard provider on `sharedClipboardReadLane` cannot starve held-text
  /// `{{clipboard}}` snippet expansion (#4899).
  package static let sharedSnapshotDecodeLane = ClipboardReadLane(
    label: "com.enviouswispr.clipboard.decode")

  /// Outcome of a bounded off-main pasteboard snapshot capture.
  package enum ClipboardSnapshotReadResult: Sendable {
    case captured(ClipboardSnapshot)
    case unreadable
    case changedDuringRead
    case exceededBytes
    case timedOut
    case busy
    case cancelled
  }

  /// Outcome of a bounded plain-text pasteboard read.
  package enum PlainTextReadResult: Sendable, Equatable {
    case text(String)
    case absent
    case unreadable
    case changedDuringRead
    case timedOut
    case busy
    case cancelled
  }

  package enum WorkerSnapshotOutcome: Sendable {
    case captured(items: [[NSPasteboard.PasteboardType: Data]])
    case exceededBytes
    case changedDuringRead
    case unreadable
    case timedOut
  }

  package enum WorkerPlainTextOutcome: Sendable {
    case text(String)
    case absent
    case changedDuringRead
    case unreadable
    case timedOut
  }

  package typealias SnapshotWorkerReader =
    @Sendable (
      _ boardName: String,
      _ maximumBytes: Int?,
      _ deadline: ContinuousClock.Instant,
      _ now: @escaping @Sendable () -> ContinuousClock.Instant
    ) -> WorkerSnapshotOutcome

  package typealias PlainTextWorkerReader =
    @Sendable (
      _ boardName: String,
      _ deadline: ContinuousClock.Instant,
      _ now: @escaping @Sendable () -> ContinuousClock.Instant
    ) -> WorkerPlainTextOutcome

  /// Capture the supplied pasteboard's contents for later restoration.
  ///
  /// Runs enumeration and materialization off `@MainActor` on `ClipboardReadLane` under
  /// `clipboardSnapshotBudgetSeconds`. Returns `nil` on timeout, busy lane, mid-read mutation,
  /// unreadable flavor, or task cancellation — NEVER collapses failures into an empty snapshot
  /// (`ClipboardSnapshot(items: [], ...)`), which `restoreClipboard` treats as "clear board".
  ///
  /// Writers that must refuse `.changedDuringRead` / `.cancelled` even if AppKit `changeCount`
  /// appears unchanged must call `boundedSaveClipboard` rather than this convenience wrapper.
  @MainActor
  public static func saveClipboard(
    from pasteboard: NSPasteboard = .general
  ) async -> ClipboardSnapshot? {
    guard case .captured(let snapshot) = await boundedSaveClipboard(from: pasteboard, maximumBytes: nil)
    else { return nil }
    return snapshot
  }

  /// Capture the supplied pasteboard's contents off `@MainActor`, bounding both cumulative time and
  /// total materialized bytes (#2465, #4899).
  @MainActor
  package static func boundedSaveClipboard(
    from pasteboard: NSPasteboard = .general,
    maximumBytes: Int?,
    timeoutSeconds: Double = clipboardSnapshotBudgetSeconds,
    deadline: ContinuousClock.Instant? = nil,
    expectedChangeCount: Int? = nil,
    lane: ClipboardReadLane = sharedClipboardReadLane,
    reader: SnapshotWorkerReader? = nil
  ) async -> ClipboardSnapshotReadResult {
    guard !Task.isCancelled else { return .cancelled }
    guard
      let effectiveDeadline = effectiveReadDeadline(
        timeoutSeconds: timeoutSeconds, deadline: deadline)
    else { return .timedOut }
    let initialChangeCount = pasteboard.changeCount
    if let expectedChangeCount, initialChangeCount != expectedChangeCount {
      return .changedDuringRead
    }
    let declaredTypesPerItem: [[String]]?
    if reader == nil {
      guard let pbItems = pasteboard.pasteboardItems else {
        return pasteboard.changeCount == initialChangeCount ? .unreadable : .changedDuringRead
      }
      declaredTypesPerItem = pbItems.map { $0.types.map(\.rawValue) }
    } else {
      declaredTypesPerItem = nil
    }
    if pasteboard.changeCount != initialChangeCount {
      return .changedDuringRead
    }
    let workerReader =
      reader ?? Self.makeDefaultSnapshotWorkerReader(declaredTypesPerItem: declaredTypesPerItem)
    let boardName = pasteboard.name.rawValue
    let bound = effectiveDeadline - ContinuousClock.now
    guard bound > .zero else { return .timedOut }

    let laneOutcome = await lane.bounded(bound: bound) { workerDeadline, clock in
      workerReader(boardName, maximumBytes, workerDeadline, clock)
    }

    guard !Task.isCancelled else { return .cancelled }
    let finalChangeCount = pasteboard.changeCount
    let boardMoved =
      finalChangeCount != initialChangeCount
      || (expectedChangeCount != nil && finalChangeCount != expectedChangeCount)

    switch laneOutcome {
    case .busy:
      return boardMoved ? .changedDuringRead : .busy
    case .timedOut:
      return boardMoved ? .changedDuringRead : .timedOut
    case .value(let outcome):
      switch outcome {
      case .changedDuringRead:
        return .changedDuringRead
      case .exceededBytes:
        return boardMoved ? .changedDuringRead : .exceededBytes
      case .timedOut:
        return boardMoved ? .changedDuringRead : .timedOut
      case .unreadable:
        guard !boardMoved else { return .changedDuringRead }
        if isOwnedBoardWrite(on: pasteboard, changeCount: initialChangeCount) {
          return readOwnedLocalSnapshot(
            from: pasteboard,
            expectedChangeCount: initialChangeCount,
            declaredTypesPerItem: declaredTypesPerItem,
            maximumBytes: maximumBytes,
            deadline: effectiveDeadline)
        }
        return .unreadable
      case .captured(let items):
        guard !boardMoved else { return .changedDuringRead }
        return .captured(ClipboardSnapshot(items: items, changeCount: initialChangeCount))
      }
    }
  }

  /// Read plain text from `board` off `@MainActor` under a monotonic time budget (#3018, #4899).
  ///
  /// Requires an explicit `board:` with no `.general` default (`ClipboardIsolationFreezeTests`).
  /// Reads only supported text candidates in priority order per item (stopping on the first
  /// decoded representation per item so an unrelated promised image cannot stall text reads),
  /// sharing the same conversion rules used for inherited `ClipboardSnapshot`s and strictly
  /// excluding the `NSAttributedString` HTML importer.
  @MainActor
  package static func boundedReadPlainText(
    from board: NSPasteboard,
    expectedChangeCount: Int? = nil,
    timeoutSeconds: Double = clipboardSnapshotBudgetSeconds,
    deadline: ContinuousClock.Instant? = nil,
    lane: ClipboardReadLane = sharedClipboardReadLane,
    reader: PlainTextWorkerReader? = nil
  ) async -> PlainTextReadResult {
    guard !Task.isCancelled else { return .cancelled }
    guard
      let effectiveDeadline = effectiveReadDeadline(
        timeoutSeconds: timeoutSeconds, deadline: deadline)
    else { return .timedOut }
    let initialChangeCount = board.changeCount
    if let expectedChangeCount, initialChangeCount != expectedChangeCount {
      return .changedDuringRead
    }
    let workerReader = reader ?? Self.defaultPlainTextWorkerReader
    let boardName = board.name.rawValue
    let bound = effectiveDeadline - ContinuousClock.now
    guard bound > .zero else { return .timedOut }

    let laneOutcome = await lane.bounded(bound: bound) { workerDeadline, clock in
      workerReader(boardName, workerDeadline, clock)
    }

    guard !Task.isCancelled else { return .cancelled }
    let finalChangeCount = board.changeCount
    let boardMoved =
      finalChangeCount != initialChangeCount
      || (expectedChangeCount != nil && finalChangeCount != expectedChangeCount)

    switch laneOutcome {
    case .busy:
      return boardMoved ? .changedDuringRead : .busy
    case .timedOut:
      return boardMoved ? .changedDuringRead : .timedOut
    case .value(let outcome):
      switch outcome {
      case .changedDuringRead:
        return .changedDuringRead
      case .timedOut:
        return boardMoved ? .changedDuringRead : .timedOut
      case .unreadable, .absent:
        guard !boardMoved else { return .changedDuringRead }
        if isOwnedBoardWrite(on: board, changeCount: initialChangeCount) {
          return await readOwnedLocalPlainText(
            from: board,
            expectedChangeCount: initialChangeCount,
            timeoutSeconds: timeoutSeconds,
            deadline: effectiveDeadline)
        }
        if case .absent = outcome { return .absent }
        return .unreadable
      case .text(let value):
        return boardMoved ? .changedDuringRead : .text(value)
      }
    }
  }

  private static func effectiveReadDeadline(
    timeoutSeconds: Double,
    deadline: ContinuousClock.Instant?
  ) -> ContinuousClock.Instant? {
    let entryNow = ContinuousClock.now
    let timeoutDeadline = entryNow + .seconds(timeoutSeconds)
    let effective = deadline.map { min($0, timeoutDeadline) } ?? timeoutDeadline
    return effective > entryNow ? effective : nil
  }

  private static func remainingReadDuration(
    timeoutSeconds: Double,
    deadline: ContinuousClock.Instant?
  ) -> Duration {
    let defaultBound = Duration.seconds(timeoutSeconds)
    guard let deadline else { return defaultBound }
    let remaining = deadline - ContinuousClock.now
    if remaining <= .zero { return .zero }
    return min(defaultBound, remaining)
  }

  /// Supported plain-text pasteboard flavor identifiers in AppKit extraction priority order.
  private static let plainTextCandidateFlavors: [String] = [
    UTType.utf8PlainText.identifier,
    UTType.utf16ExternalPlainText.identifier,
    UTType.utf16PlainText.identifier,
    "com.apple.traditional-mac-plain-text",
    UTType.rtf.identifier,
  ]

  /// Decode plain text from already-captured `ClipboardSnapshot` items off `@MainActor` under
  /// `ClipboardReadLane`'s monotonic deadline (#4899), so slow RTF parsing never freezes the UI.
  @MainActor
  package static func boundedPlainText(
    fromItems items: [[NSPasteboard.PasteboardType: Data]],
    timeoutSeconds: Double = clipboardSnapshotBudgetSeconds,
    deadline: ContinuousClock.Instant? = nil,
    lane: ClipboardReadLane = sharedSnapshotDecodeLane
  ) async -> PlainTextReadResult {
    guard !Task.isCancelled else { return .cancelled }
    let bound = remainingReadDuration(timeoutSeconds: timeoutSeconds, deadline: deadline)
    guard bound > .zero else { return .timedOut }
    let laneOutcome = await lane.bounded(bound: bound) { workerDeadline, clock in
      plainText(fromItems: items, deadline: workerDeadline, now: clock)
    }
    guard !Task.isCancelled else { return .cancelled }
    switch laneOutcome {
    case .busy:
      return .busy
    case .timedOut:
      return .timedOut
    case .value(let result):
      return result
    }
  }

  /// Shared plain-text extraction for both live HIServices reads and inherited `ClipboardSnapshot`s
  /// so both take identical precedence, multi-item newline-joining, and RTF-only decoding without
  /// ever invoking `NSAttributedString`'s HTML importer.
  package static func plainText(
    fromItems items: [[NSPasteboard.PasteboardType: Data]],
    deadline: ContinuousClock.Instant? = nil,
    now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
  ) -> PlainTextReadResult {
    var parts: [String] = []
    for item in items {
      if let deadline, now() >= deadline { return .timedOut }
      for flavor in plainTextCandidateFlavors {
        if let deadline, now() >= deadline { return .timedOut }
        guard let data = item[NSPasteboard.PasteboardType(rawValue: flavor)] else { continue }
        if let decoded = decodePlainText(flavor: flavor, data: data) {
          parts.append(decoded)
          break
        }
      }
    }
    guard !parts.isEmpty else { return .absent }
    return .text(parts.joined(separator: "\n"))
  }

  private static func decodePlainText(flavor: String, data: Data) -> String? {
    if flavor == UTType.utf8PlainText.identifier {
      return String(data: data, encoding: .utf8)
    }
    if flavor == UTType.utf16ExternalPlainText.identifier {
      return String(data: data, encoding: .utf16)
    }
    if flavor == UTType.utf16PlainText.identifier {
      return String(data: data, encoding: .utf16LittleEndian)
    }
    if flavor == "com.apple.traditional-mac-plain-text" {
      return String(data: data, encoding: .macOSRoman)
    }
    if flavor == UTType.rtf.identifier {
      // Pure synchronous RTF parser; NEVER HTML importer.
      return NSAttributedString(rtf: data, documentAttributes: nil)?.string
    }
    return nil
  }

  private static func makeDefaultSnapshotWorkerReader(
    declaredTypesPerItem: [[String]]?
  ) -> SnapshotWorkerReader {
    { boardName, maximumBytes, deadline, now in
      readSnapshotWithHIServices(
        boardName: boardName,
        maximumBytes: maximumBytes,
        deadline: deadline,
        now: now,
        declaredTypesPerItem: declaredTypesPerItem)
    }
  }

  package static func readSnapshotWithHIServices(
    boardName: String,
    maximumBytes: Int?,
    deadline: ContinuousClock.Instant,
    now: @escaping @Sendable () -> ContinuousClock.Instant,
    declaredTypesPerItem: [[String]]?
  ) -> WorkerSnapshotOutcome {
    guard now() < deadline else { return .timedOut }
    var pasteboardRef: Pasteboard?
    let createStatus = PasteboardCreate(boardName as CFString, &pasteboardRef)
    guard createStatus == noErr, let pasteboardRef else { return .unreadable }
    _ = PasteboardSynchronize(pasteboardRef)
    guard now() < deadline else { return .timedOut }

    var itemCount = 0
    let countStatus = PasteboardGetItemCount(pasteboardRef, &itemCount)
    if countStatus == OSStatus(badPasteboardSyncErr) { return .changedDuringRead }
    guard countStatus == noErr else { return .unreadable }

    if let declaredTypesPerItem, declaredTypesPerItem.count != itemCount {
      return .unreadable
    }

    if itemCount == 0 {
      guard now() < deadline else { return .timedOut }
      if PasteboardSynchronize(pasteboardRef).contains(.modified) { return .changedDuringRead }
      return .captured(items: [])
    }

    var items: [[NSPasteboard.PasteboardType: Data]] = []
    var totalBytes = 0
    for index in 1...itemCount {
      guard now() < deadline else { return .timedOut }
      var itemID: PasteboardItemID?
      let idStatus = PasteboardGetItemIdentifier(pasteboardRef, index, &itemID)
      if idStatus == OSStatus(badPasteboardSyncErr) { return .changedDuringRead }
      guard idStatus == noErr, let itemID else { return .unreadable }

      guard now() < deadline else { return .timedOut }
      var flavorsCF: CFArray?
      let flavorsStatus = PasteboardCopyItemFlavors(pasteboardRef, itemID, &flavorsCF)
      if flavorsStatus == OSStatus(badPasteboardSyncErr) { return .changedDuringRead }
      guard flavorsStatus == noErr, let flavors = flavorsCF as? [String] else { return .unreadable }

      let allowedFlavors = declaredTypesPerItem.map { Set($0[index - 1]) }
      var dict: [NSPasteboard.PasteboardType: Data] = [:]
      for flavor in flavors {
        guard now() < deadline else { return .timedOut }
        var flags: PasteboardFlavorFlags = []
        let flagsStatus = PasteboardGetItemFlavorFlags(
          pasteboardRef, itemID, flavor as CFString, &flags)
        if flagsStatus == OSStatus(badPasteboardSyncErr) { return .changedDuringRead }
        if flagsStatus == noErr, flags.contains(.systemTranslated) { continue }
        if let allowedFlavors, !allowedFlavors.contains(flavor) { continue }

        var dataCF: CFData?
        let dataStatus = PasteboardCopyItemFlavorData(pasteboardRef, itemID, flavor as CFString, &dataCF)
        if dataStatus == OSStatus(badPasteboardSyncErr) { return .changedDuringRead }
        guard dataStatus == noErr, let data = dataCF as Data? else {
          if PasteboardSynchronize(pasteboardRef).contains(.modified) { return .changedDuringRead }
          return .unreadable
        }
        if let maximumBytes {
          totalBytes += data.count
          // Checked AFTER adding this representation's own count, so the guard fires on the
          // representation that crossed the line rather than on the one after it (#2465).
          guard totalBytes <= maximumBytes else { return .exceededBytes }
        }
        dict[NSPasteboard.PasteboardType(rawValue: flavor)] = data
      }
      if !dict.isEmpty {
        items.append(dict)
      }
    }

    guard now() < deadline else { return .timedOut }
    if PasteboardSynchronize(pasteboardRef).contains(.modified) { return .changedDuringRead }
    return .captured(items: items)
  }

  /// Default live HIServices plain-text reader executed inside `ClipboardReadLane`'s serial worker.
  package static let defaultPlainTextWorkerReader: PlainTextWorkerReader = {
    boardName, deadline, now in
    guard now() < deadline else { return .timedOut }
    var pasteboardRef: Pasteboard?
    let createStatus = PasteboardCreate(boardName as CFString, &pasteboardRef)
    guard createStatus == noErr, let pasteboardRef else { return .unreadable }
    _ = PasteboardSynchronize(pasteboardRef)
    guard now() < deadline else { return .timedOut }

    var itemCount = 0
    let countStatus = PasteboardGetItemCount(pasteboardRef, &itemCount)
    if countStatus == OSStatus(badPasteboardSyncErr) { return .changedDuringRead }
    guard countStatus == noErr else { return .unreadable }

    if itemCount == 0 {
      guard now() < deadline else { return .timedOut }
      if PasteboardSynchronize(pasteboardRef).contains(.modified) { return .changedDuringRead }
      return .absent
    }

    var parts: [String] = []
    for index in 1...itemCount {
      guard now() < deadline else { return .timedOut }
      var itemID: PasteboardItemID?
      let idStatus = PasteboardGetItemIdentifier(pasteboardRef, index, &itemID)
      if idStatus == OSStatus(badPasteboardSyncErr) { return .changedDuringRead }
      guard idStatus == noErr, let itemID else { return .unreadable }

      guard now() < deadline else { return .timedOut }
      var flavorsCF: CFArray?
      let flavorsStatus = PasteboardCopyItemFlavors(pasteboardRef, itemID, &flavorsCF)
      if flavorsStatus == OSStatus(badPasteboardSyncErr) { return .changedDuringRead }
      guard flavorsStatus == noErr, let flavors = flavorsCF as? [String] else { return .unreadable }

      let flavorSet = Set(flavors)
      for candidate in plainTextCandidateFlavors {
        guard flavorSet.contains(candidate) else { continue }
        guard now() < deadline else { return .timedOut }
        var dataCF: CFData?
        let dataStatus = PasteboardCopyItemFlavorData(pasteboardRef, itemID, candidate as CFString, &dataCF)
        if dataStatus == OSStatus(badPasteboardSyncErr) { return .changedDuringRead }
        guard dataStatus == noErr, let data = dataCF as Data? else {
          if PasteboardSynchronize(pasteboardRef).contains(.modified) { return .changedDuringRead }
          return .unreadable
        }
        guard now() < deadline else { return .timedOut }
        if let decoded = decodePlainText(flavor: candidate, data: data) {
          parts.append(decoded)
          break
        }
      }
    }

    guard now() < deadline else { return .timedOut }
    if PasteboardSynchronize(pasteboardRef).contains(.modified) { return .changedDuringRead }
    guard !parts.isEmpty else { return .absent }
    return .text(parts.joined(separator: "\n"))
  }

  @MainActor
  private static func readOwnedLocalSnapshot(
    from pasteboard: NSPasteboard,
    expectedChangeCount: Int,
    declaredTypesPerItem: [[String]]?,
    maximumBytes: Int?,
    deadline: ContinuousClock.Instant
  ) -> ClipboardSnapshotReadResult {
    guard ContinuousClock.now < deadline else {
      return pasteboard.changeCount == expectedChangeCount ? .timedOut : .changedDuringRead
    }
    guard pasteboard.changeCount == expectedChangeCount else {
      return .changedDuringRead
    }
    guard let pbItems = pasteboard.pasteboardItems, !pbItems.isEmpty else {
      return pasteboard.changeCount == expectedChangeCount ? .unreadable : .changedDuringRead
    }
    if let declaredTypesPerItem, pbItems.count != declaredTypesPerItem.count {
      return pasteboard.changeCount == expectedChangeCount ? .unreadable : .changedDuringRead
    }

    var items: [[NSPasteboard.PasteboardType: Data]] = []
    var totalBytes = 0
    for (index, pbItem) in pbItems.enumerated() {
      guard ContinuousClock.now < deadline else {
        return pasteboard.changeCount == expectedChangeCount ? .timedOut : .changedDuringRead
      }
      let flavors = declaredTypesPerItem?[index] ?? pbItem.types.map(\.rawValue)
      var dict: [NSPasteboard.PasteboardType: Data] = [:]
      for flavor in flavors {
        guard ContinuousClock.now < deadline else {
          return pasteboard.changeCount == expectedChangeCount ? .timedOut : .changedDuringRead
        }
        let type = NSPasteboard.PasteboardType(rawValue: flavor)
        guard let data = pbItem.data(forType: type) else {
          return pasteboard.changeCount == expectedChangeCount ? .unreadable : .changedDuringRead
        }
        if let maximumBytes {
          totalBytes += data.count
          guard totalBytes <= maximumBytes else {
            return pasteboard.changeCount == expectedChangeCount ? .exceededBytes : .changedDuringRead
          }
        }
        dict[type] = data
      }
      if !dict.isEmpty {
        items.append(dict)
      }
    }

    guard pasteboard.changeCount == expectedChangeCount else {
      return .changedDuringRead
    }
    guard ContinuousClock.now < deadline else {
      return .timedOut
    }
    guard !items.isEmpty else {
      return .unreadable
    }
    return .captured(ClipboardSnapshot(items: items, changeCount: expectedChangeCount))
  }

  @MainActor
  private static func readOwnedLocalPlainText(
    from board: NSPasteboard,
    expectedChangeCount: Int,
    timeoutSeconds: Double,
    deadline: ContinuousClock.Instant
  ) async -> PlainTextReadResult {
    guard ContinuousClock.now < deadline else {
      return board.changeCount == expectedChangeCount ? .timedOut : .changedDuringRead
    }
    guard board.changeCount == expectedChangeCount else {
      return .changedDuringRead
    }
    guard let pbItems = board.pasteboardItems, !pbItems.isEmpty else {
      return board.changeCount == expectedChangeCount ? .unreadable : .changedDuringRead
    }

    var textItems: [[NSPasteboard.PasteboardType: Data]] = []
    for pbItem in pbItems {
      guard ContinuousClock.now < deadline else {
        return board.changeCount == expectedChangeCount ? .timedOut : .changedDuringRead
      }
      let advertisedTypes = Set(pbItem.types.map(\.rawValue))
      var itemDict: [NSPasteboard.PasteboardType: Data] = [:]
      for flavor in plainTextCandidateFlavors {
        guard advertisedTypes.contains(flavor) else { continue }
        guard ContinuousClock.now < deadline else {
          return board.changeCount == expectedChangeCount ? .timedOut : .changedDuringRead
        }
        let type = NSPasteboard.PasteboardType(rawValue: flavor)
        guard let data = pbItem.data(forType: type) else {
          return board.changeCount == expectedChangeCount ? .unreadable : .changedDuringRead
        }
        itemDict[type] = data
      }
      if !itemDict.isEmpty {
        textItems.append(itemDict)
      }
    }

    guard board.changeCount == expectedChangeCount else {
      return .changedDuringRead
    }
    guard ContinuousClock.now < deadline else {
      return .timedOut
    }
    guard !textItems.isEmpty else {
      return .absent
    }

    let decoded = await boundedPlainText(
      fromItems: textItems,
      timeoutSeconds: timeoutSeconds,
      deadline: deadline)
    guard !Task.isCancelled else { return .cancelled }
    guard board.changeCount == expectedChangeCount else { return .changedDuringRead }
    switch decoded {
    case .text, .absent:
      guard ContinuousClock.now < deadline else { return .timedOut }
      return decoded
    case .unreadable, .changedDuringRead, .timedOut, .busy, .cancelled:
      return decoded
    }
  }

  /// Restore a previously saved clipboard snapshot.
  ///
  /// - Parameters:
  ///   - snapshot: The snapshot to restore.
  ///   - changeCountAfterPaste: The `changeCount` observed immediately after
  ///     our own paste write. Pass this value so we can detect if a clipboard
  ///     manager has modified the board before the restore fires.
  ///   - pasteboard: Defaults to the user's clipboard. Tests pass an isolated board.
  /// - Returns: whether the board was actually written. `false` means the guard
  ///   declined because something else claimed the board first, which is a normal
  ///   outcome and not an error. Added for #2197: once the restore runs off the
  ///   awaited delivery path, "did it apply" stops being observable from the
  ///   caller's control flow, so the only way to log or test it is to return it.
  @discardableResult
  public static func restoreClipboard(
    _ snapshot: ClipboardSnapshot,
    changeCountAfterPaste: Int,
    markTransient: Bool,
    on pasteboard: NSPasteboard = .general
  ) -> Bool {
    // Read once, up front. The unstructured logging `Task` below then captures
    // an `Int` instead of the `NSPasteboard` reference, and the number it
    // reports is the one the guard actually decided on rather than whatever the
    // board holds by the time the task runs.
    let observedChangeCount = pasteboard.changeCount

    // If the change count has advanced beyond what we set, a third-party
    // tool wrote to the clipboard — don't clobber their change.
    guard observedChangeCount == changeCountAfterPaste else {
      Task {
        await AppLogger.shared.log(
          "Clipboard restore skipped: changeCount advanced "
            + "(expected \(changeCountAfterPaste), got \(observedChangeCount))",
          level: .verbose, category: "PasteService"
        )
      }
      return false
    }

    // Prior clipboard was empty — restore to empty by clearing our own paste
    // text off the board, rather than leaving it behind (#729 Codex diff review).
    guard !snapshot.items.isEmpty else {
      pasteboard.clearContents()
      clearOwnedBoardWrite(for: pasteboard)
      return true
    }

    let clearCount = pasteboard.clearContents()
    // `setData` can refuse an item, and `writeObjects` can refuse the write.
    // Both were previously ignored, which was harmless while the caller's own
    // control flow revealed the outcome — and stops being harmless now that the
    // only report of it is this function's return value (#2197).
    var itemsAccepted = true
    let pbItems: [NSPasteboardItem] = snapshot.items.map { itemDict in
      let pbItem = NSPasteboardItem()
      for (type, data) in itemDict where !pbItem.setData(data, forType: type) {
        itemsAccepted = false
      }
      // The user's own clipboard goes back marked, so a manager does not record it a second time
      // (#3528). The marker's result is not counted: a refusal must not turn a restore into
      // "declined".
      if markTransient && !pbItem.types.contains(transientMarkerType) {
        _ = pbItem.setData(Data(), forType: transientMarkerType)
      }
      return pbItem
    }
    let didWrite = pasteboard.writeObjects(pbItems)
    let after = pasteboard.changeCount
    let restored = didWrite && itemsAccepted
    if restored && clearCount != observedChangeCount && after == clearCount {
      recordOwnedBoardWrite(on: pasteboard, changeCount: after)
    } else {
      clearOwnedBoardWrite(for: pasteboard)
    }
    return restored
  }

  // MARK: - Recorded window (#3304)

  /// What recording the target app's focused window found, and why.
  package struct RecordedWindowCapture {
    /// The app's focused standard window, or nil when none was recorded.
    package let window: AXUIElement?
    /// `recorded`, or the refusal: `budget`, `focused_window_unreadable`, `not_standard_window`.
    package let reason: String
    package let elapsedMs: Int
  }

  /// The one cumulative bound for recording the window at record start.
  /// Healthy-host latency is measured in Live UAT; exhausted capture records nothing.
  package static let recordedWindowBudgetMs = 250

  /// Records `pid`'s focused window when the record-start field capture found nothing (#3304): a
  /// Chromium host whose accessibility sleeps hides its focused text box but still reports its
  /// focused window, so the paste can raise that window and refuse one that went elsewhere.
  ///
  /// Only an `AXStandardWindow` is recorded: a sheet or popup recorded now could be gone at paste
  /// time and read as a different window. Both reads share ONE budget; exhaustion during the last
  /// read records nothing. The window handle's messaging timeout is put back to 0 (the global
  /// default) so later reads install their own bounds.
  @MainActor
  package static func captureFocusedStandardWindow(
    pid: pid_t, ax: any PastedRegionAXOperations, scheduler: any PastedRegionScheduling
  ) -> RecordedWindowCapture {
    let budget = PasteLandingPrepareBudget(
      totalMs: recordedWindowBudgetMs, scheduler: scheduler, ax: ax)
    func result(_ window: AXUIElement?, _ reason: String) -> RecordedWindowCapture {
      RecordedWindowCapture(window: window, reason: reason, elapsedMs: budget.elapsedMs)
    }
    let application = ax.applicationElement(pid: pid)
    guard budget.admit(application) else { return result(nil, "budget") }
    guard case .window(let window) = ax.focusedWindow(of: application) else {
      return result(nil, "focused_window_unreadable")
    }
    defer { _ = ax.setMessagingTimeout(window, seconds: 0) }
    guard budget.admit(window) else { return result(nil, "budget") }
    let subrole = ax.subrole(of: window)
    guard !budget.completedPreparation().exhausted else { return result(nil, "budget") }
    guard subrole == .subrole(kAXStandardWindowSubrole as String) else {
      return result(nil, "not_standard_window")
    }
    return result(window, "recorded")
  }

  /// The live record-start capture: `captureFocusedStandardWindow` over the real Accessibility
  /// API, logged by reason and elapsed time only (never a title or text).
  @MainActor
  public static func captureFocusedStandardWindow(pid: pid_t) -> AXUIElement? {
    let capture = captureFocusedStandardWindow(
      pid: pid, ax: LivePastedRegionAXOperations(), scheduler: TaskPastedRegionScheduler())
    let what =
      capture.window != nil
      ? "recorded window (no field)" : "no recorded window reason=\(capture.reason)"
    let elapsed = capture.elapsedMs
    Task {
      await AppLogger.shared.log(
        "AXDiag capture: \(what) elapsed_ms=\(elapsed)", level: .info, category: "AXDiag")
    }
    return capture.window
  }

  /// #3961: the captured field's OWN window at record start, read once under the same cumulative
  /// bound as `captureFocusedStandardWindow`. An app that rebuilds its text box during the take
  /// (a chat composer re-created on a thread switch) leaves the captured handle dead at paste time,
  /// so its window can no longer be read then; this answer stands in for it. Any refused,
  /// unreadable or over-budget read records nothing. The FIELD handle's messaging timeout is put
  /// back to 0 (the global default) on every exit after it was touched, so the cascade's later
  /// reads of that handle install their own bounds, as they do today.
  @MainActor
  package static func captureFieldWindow(
    of field: AXUIElement, ax: any PastedRegionAXOperations, scheduler: any PastedRegionScheduling
  ) -> RecordedWindowCapture {
    let budget = PasteLandingPrepareBudget(
      totalMs: recordedWindowBudgetMs, scheduler: scheduler, ax: ax)
    func result(_ window: AXUIElement?, _ reason: String) -> RecordedWindowCapture {
      RecordedWindowCapture(window: window, reason: reason, elapsedMs: budget.elapsedMs)
    }
    defer { _ = ax.setMessagingTimeout(field, seconds: 0) }
    guard budget.admit(field) else { return result(nil, "budget") }
    guard case .window(let window) = ax.window(of: field) else {
      return result(nil, "field_window_unreadable")
    }
    guard !budget.completedPreparation().exhausted else { return result(nil, "budget") }
    return result(window, "recorded")
  }

  /// The live record-start capture of the captured field's window (#3961), logged by reason and
  /// elapsed time only (never a title or text).
  @MainActor
  public static func captureFieldWindow(of field: AXUIElement) -> AXUIElement? {
    let capture = captureFieldWindow(
      of: field, ax: LivePastedRegionAXOperations(), scheduler: TaskPastedRegionScheduler())
    let what =
      capture.window != nil
      ? "recorded field window" : "no field window reason=\(capture.reason)"
    let elapsed = capture.elapsedMs
    Task {
      await AppLogger.shared.log(
        "AXDiag capture: \(what) elapsed_ms=\(elapsed)", level: .info, category: "AXDiag")
    }
    return capture.window
  }

  /// Whether `element`'s own window is `window` (#3304), read once under the standard preparation
  /// bound. Any unreadable, absent, non-element or refused answer is false: a delivery-time retry
  /// may adopt a recovered field only when it is proven to sit in the window recorded at start.
  /// The field's timeout is left at the standard 0.5 s bound, never the unbounded system default:
  /// an adopted field's role and diagnostics are read later without installing another bound.
  @MainActor
  package static func element(
    _ element: AXUIElement, isInWindow window: AXUIElement, ax: any PastedRegionAXOperations,
    scheduler: any PastedRegionScheduling
  ) -> Bool {
    let budget = PasteLandingPrepareBudget(scheduler: scheduler, ax: ax)
    defer { _ = ax.setMessagingTimeout(element, seconds: axMessagingTimeoutSeconds) }
    guard budget.admit(element), case .window(let own) = ax.window(of: element) else {
      return false
    }
    return CFEqual(own, window)
  }

  // MARK: - Tier 1: AX Direct Insertion

  /// The Accessibility calls behind `readKeyboardFocus`, injected so every branch is testable with
  /// scripted answers (#3423). Production uses `.live`.
  package struct KeyboardFocusOperations {
    package var isTrusted: () -> Bool
    package var systemWide: () -> AXUIElement
    /// `AXUIElementSetMessagingTimeout` on the handle; on the system-wide handle this is the
    /// process-wide default, and `0` puts the system default back (`AXUIElement.h`).
    package var setMessagingTimeout: (AXUIElement, Double) -> Bool
    package var copyFocusedElement: (AXUIElement) -> (AXError, CFTypeRef?)
    package var ownerPID: (AXUIElement) -> pid_t?

    package init(
      isTrusted: @escaping () -> Bool, systemWide: @escaping () -> AXUIElement,
      setMessagingTimeout: @escaping (AXUIElement, Double) -> Bool,
      copyFocusedElement: @escaping (AXUIElement) -> (AXError, CFTypeRef?),
      ownerPID: @escaping (AXUIElement) -> pid_t?
    ) {
      self.isTrusted = isTrusted
      self.systemWide = systemWide
      self.setMessagingTimeout = setMessagingTimeout
      self.copyFocusedElement = copyFocusedElement
      self.ownerPID = ownerPID
    }

    package static var live: KeyboardFocusOperations {
      KeyboardFocusOperations(
        isTrusted: { AXIsProcessTrusted() },
        systemWide: { AXUIElementCreateSystemWide() },
        setMessagingTimeout: { AXUIElementSetMessagingTimeout($0, Float($1)) == .success },
        copyFocusedElement: { handle in
          var ref: CFTypeRef?
          let error = AXUIElementCopyAttributeValue(
            handle, kAXFocusedUIElementAttribute as CFString, &ref)
          return (error, ref)
        },
        ownerPID: { element in
          var pid: pid_t = 0
          return AXUIElementGetPid(element, &pid) == .success ? pid : nil
        })
    }
  }

  /// Whether a focus owner other than the front app may become the paste target (#3423): a running
  /// regular or accessory application. A prohibited-policy process (a helper, an XPC or service
  /// host) never does, nor a terminated one. Shared by the dictation owner path and Paste Last's
  /// chord (#3437), which is why it lives beside the focus reader.
  package nonisolated static func isEligibleFocusOwner(
    activationPolicy: NSApplication.ActivationPolicy, isTerminated: Bool
  ) -> Bool {
    !isTerminated && (activationPolicy == .regular || activationPolicy == .accessory)
  }

  /// The bound on one keyboard-focus read on the paste, landing and learning paths (#3423 plan
  /// section 2.5, "AX read cost": at most 0.25 s, less when the caller's budget has less left).
  package static let keyboardFocusReadCapSeconds: Double = 0.25

  /// One uncached system-wide `AXFocusedUIElement` read and the pid that owns the answer (#3423).
  /// The system-wide read follows the KEYBOARD focus, which a non-activating launcher panel takes
  /// without changing the front application; a per-application focused element cannot answer
  /// this, because it survives an app switch.
  ///
  /// **The bound is process-wide, so it is put back.** A messaging timeout on the system-wide
  /// handle sets the default for every Accessibility call this process makes (`AXUIElement.h`).
  /// Every exit after the trust check therefore resets the default with `0`. Nothing else in the
  /// app sets the system-wide timeout, so the default is what was there before.
  ///
  /// - Parameters:
  ///   - cap: the read's bound; nil reads unbounded (record start, which has always been).
  ///   - admit: asked with the system-wide handle and `cap`; it installs `min(cap, what its budget
  ///     has left)` and says whether the read may run. Nil installs `cap` itself.
  ///   - onFailure: told the call's error when the read answered no element or failed, after the
  ///     call (record start's diagnostic line).
  @MainActor
  package static func readKeyboardFocus(
    cap: Double?, admit: (@MainActor (AXUIElement, Double) -> Bool)?,
    onFailure: ((AXError) -> Void)? = nil,
    operations: KeyboardFocusOperations = .live
  ) -> KeyboardFocusRead {
    guard operations.isTrusted() else { return .unreadable }
    let systemWide = operations.systemWide()
    defer { _ = operations.setMessagingTimeout(systemWide, 0) }
    if let cap {
      let admitted =
        admit.map { $0(systemWide, cap) } ?? operations.setMessagingTimeout(systemWide, cap)
      guard admitted else { return .unreadable }
    }
    let (error, value) = operations.copyFocusedElement(systemWide)
    // The same mapping as `PasteService.focusedElement`: `.noValue` is the ordinary "nothing is
    // focused" answer, and a successful call with no value is an absence. A value that is not an
    // element confirms nothing, so it is unreadable, never "nothing focused".
    let element: AXUIElement
    if isUnfocusedResponse(error) || (error == .success && value == nil) {
      onFailure?(error)
      return .noElement
    } else if error == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() {
      element = value as! AXUIElement
    } else {
      onFailure?(error)
      return .unreadable
    }
    guard let owner = operations.ownerPID(element), owner > 0 else {
      return .ownerUnreadable(element: element)
    }
    return .focused(element: element, ownerPID: owner)
  }

  /// Capture the system-wide focused UI element (the specific text field, not just the app) at
  /// record start, typed (#3423): a failed query is `.unreadable`, "nothing focused" is
  /// `.noElement`, and an element whose owner cannot be read is kept. Unbounded, as it has always
  /// been (#2652 keeps V0 capture handles unbound; V4 bounds in Tier 1).
  @MainActor
  package static func captureKeyboardFocus() -> KeyboardFocusRead {
    guard AXIsProcessTrusted() else {
      Task {
        await AppLogger.shared.log(
          "AXDiag capture: not trusted",
          level: .info, category: "AXDiag"
        )
      }
      return .unreadable
    }
    let read = readKeyboardFocus(
      cap: nil, admit: nil,
      onFailure: { error in
        Task {
          await AppLogger.shared.log(
            "AXDiag capture: systemWide focus FAILED err=\(error.rawValue)",
            level: .info, category: "AXDiag"
          )
        }
      })
    let element: AXUIElement
    let owner: pid_t?
    switch read {
    case .focused(let focused, let ownerPID):
      element = focused
      owner = ownerPID
    case .ownerUnreadable(let focused):
      element = focused
      owner = nil
    case .noElement, .unreadable:
      return read
    }
    logElementDiagnostics(element, ownerPID: owner)
    return read
  }

  /// Log role, subrole, and key settability signals for the focused element.
  /// One line per paste; used to diagnose cascade fall-throughs in the wild
  /// (e.g., the Chromium lazy-AX case uncovered in #277).
  ///
  /// Runs off the caller's thread so the extra AX round-trips don't add
  /// latency to the PTT-to-recording start path.
  /// The `app=` label names the application that OWNS the focused element (#3423), which is not
  /// the front application when a non-activating panel holds the keyboard focus.
  private static func logElementDiagnostics(_ element: AXUIElement, ownerPID: pid_t?) {
    nonisolated(unsafe) let axElement = element
    let bundleId =
      ownerPID.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier } ?? "<nil>"
    Task.detached {
      var roleRef: CFTypeRef?
      _ = AXUIElementCopyAttributeValue(axElement, kAXRoleAttribute as CFString, &roleRef)
      let role = (roleRef as? String) ?? "<nil>"

      var subroleRef: CFTypeRef?
      _ = AXUIElementCopyAttributeValue(axElement, kAXSubroleAttribute as CFString, &subroleRef)
      let subrole = (subroleRef as? String) ?? "<nil>"

      // One reader for both answers (#1332). The third attribute keeps its own
      // local read because nothing decides on it; it is diagnostic only.
      let settability = readAXSettability(of: axElement)
      func settable(_ attr: String) -> Bool {
        var s: DarwinBoolean = false
        let err = AXUIElementIsAttributeSettable(axElement, attr as CFString, &s)
        return err == .success && s.boolValue
      }

      let msg =
        "AXDiag capture: app=\(bundleId) role=\(role) subrole=\(subrole) "
        + "valueSettable=\(settability.value.rawValue) "
        + "selTextSettable=\(settability.selectedText.rawValue) "
        + "selRangeSettable=\(settable("AXSelectedTextRange"))"
      await AppLogger.shared.log(msg, level: .info, category: "AXDiag")
    }
  }

  /// Whether a foreign app will accept a write to one of its attributes.
  ///
  /// THREE states, not a Bool, and that is the whole point. `AXUIElementIsAttributeSettable`
  /// can fail to answer, and collapsing "it said no" together with "it did not
  /// say" is what turns a defensive check into a self-inflicted regression:
  /// Tier 1 is 18x faster than the keyboard route, so treating an unanswered
  /// query as a refusal would drop apps onto the slow path for a transient AX
  /// hiccup (#1332).
  public enum AXSettableState: String, Equatable, Sendable {
    case settable
    case notSettable = "not_settable"
    case unreadable
  }

  /// Both settability answers, sampled together at one moment.
  ///
  /// Kept as a PAIR because the interesting fact is the DISAGREEMENT. Measured
  /// live on 2026-08-19: iTerm2 reports `AXValue` settable and `AXSelectedText`
  /// NOT settable, 60 of 60 samples, and Tier 1 has never once succeeded there
  /// in 944 pastes. WhatsApp and the loginwindow password field answer the same
  /// way. TextEdit and Chrome answer settable to both, and Tier 1 wins there.
  public struct AXSettability: Equatable, Sendable {
    public let value: AXSettableState
    public let selectedText: AXSettableState

    /// One closed token rather than two fields, so a telemetry consumer can
    /// group on the combination without joining.
    public var telemetryValue: String {
      "value_\(value.rawValue)__selected_text_\(selectedText.rawValue)"
    }
  }

  /// The single reader for both answers.
  ///
  /// `AXDiag` and the Tier 1 guard used to ask this question separately, with
  /// different attributes and different collapsing of a failed query. This is
  /// the consolidation site. Its result is NOT cached across the gap between
  /// capture and insertion: `AXDiag` samples at capture time and the write
  /// happens later, so a stored answer would be about a different moment.
  package static func readAXSettability(of element: AXUIElement) -> AXSettability {
    func read(_ attribute: CFString) -> AXSettableState {
      var answer: DarwinBoolean = false
      guard AXUIElementIsAttributeSettable(element, attribute, &answer) == .success else {
        return .unreadable
      }
      return answer.boolValue ? .settable : .notSettable
    }
    return AXSettability(
      value: read(kAXValueAttribute as CFString),
      selectedText: read(kAXSelectedTextAttribute as CFString)
    )
  }

  /// The reason that corresponds to a classified outcome, so the mapping lives
  /// in ONE place rather than at each construction site.
  package static func declineReason(for outcome: AXInsertOutcome) -> AXDeclineReason? {
    switch outcome {
    case .verified: return nil
    case .noMutation: return .noMutation
    case .unverifiable: return .unverifiable
    }
  }

  /// Whether a Tier 1 write must be skipped for this element.
  ///
  /// Pure, so the one decision this adds is testable without a live AX element —
  /// matching the precedent `classifyInsertOutcome`, `dispositionForAXDirect`
  /// and `classifyPasteFocus` already set in this file, where the AX round trips
  /// are live-only and the DECISION they feed is the part a test can hold.
  ///
  /// Only `.notSettable` refuses. `.unreadable` proceeds, because an unanswered
  /// query is not a refusal and treating it as one would cost the fast route on
  /// a transient AX failure.
  package static func tier1IsRefused(by settability: AXSettability) -> Bool {
    settability.selectedText == .notSettable
  }

  /// Why a Tier 1 accessibility write did not deliver.
  ///
  /// Tier 1 is 18x faster than the keyboard route (p50 15ms against 267ms) and
  /// loses 76% of the time even when the caret was read in a real text field —
  /// 7,295 declines a month, and until #1332 not one of them recorded a cause.
  /// This is that cause, as a closed set so it can be grouped on.
  ///
  /// The `notAttempted*` cases are decided by the CASCADE before this function
  /// is called, and they are the majority: a reason set covering only this
  /// function's own exits would be nil for most declines, which is the same
  /// silent gap it exists to close.
  public enum AXDeclineReason: String, Equatable, Sendable {
    case accessibilityDenied = "not_attempted_accessibility_denied"
    case focusMissing = "not_attempted_focus_missing"
    case focusNonText = "not_attempted_focus_non_text"
    /// #1070: a remote-desktop window; the field is inside the session, so only a key paste can
    /// reach it.
    case focusRemoteSession = "not_attempted_focus_remote_session"
    case roleUnreadable = "role_unreadable"
    case roleNotText = "role_not_text"
    case selectedTextNotSettable = "selected_text_not_settable"
    case countUnreadableOrInvalid = "count_unreadable_or_invalid"
    case rangeUnreadable = "range_unreadable"
    case rangeInvalid = "range_invalid"
    case beforeImageUnreadableOrIncomplete = "before_image_unreadable_or_incomplete"
    case focusUnconfirmed = "focus_unconfirmed"
    case setFailed = "set_failed"
    case noMutation = "no_mutation"
    case unverifiable
    /// A Chromium (Chrome/Brave/Edge) address bar specifically, decided by the
    /// CASCADE before Tier 1 is even attempted. #2297: a direct AX value write
    /// lands the text but never touches Chromium's own "did the user actually
    /// type this" tracker, so Enter has nothing to navigate to. Tier 2's
    /// CGEvent Cmd+V — the same mechanism a human uses to paste a URL and hit
    /// Enter — does set that tracker. Safari is unaffected (measured, #2297)
    /// and is deliberately not routed here: `addressBarFamily(of:)` returns
    /// `nil` for it.
    case chromiumOmniboxNavigationSeam = "not_attempted_chromium_omnibox_navigation_seam"
    /// A Gecko browser (Firefox and its forks), decided by the CASCADE before Tier 1 runs
    /// (#2652). There the direct write LANDS but the immediate read-back still reports no
    /// change, so the verification permits Tier 2 and the dictation arrives twice: measured
    /// 5/5 in a Firefox 156 page textarea on 2026-09-24, and 12 of 14 Zen / 7 of 13 Firefox
    /// deliveries in `paste.copies_observed`. With this decline, Tier 2's Cmd+V alone delivered
    /// once in every valid live trial (Firefox 5/5, Zen 5/5, Developer Edition 5/5, Nightly 6/6).
    case geckoDirectWriteUnconfirmable = "not_attempted_gecko_direct_write_unconfirmable"
    /// A terminal destination listed in `PasteDeliveryPolicy.directWriteSkips` (#3863), decided by
    /// the CASCADE before Tier 1 runs. cmux applies the write and the text reaches the prompt, but
    /// the write cannot be verified, so Tier 1 would stop unverified and show the Copied notice
    /// after a delivered dictation. Tier 2's Cmd+V delivers it instead.
    case terminalDirectWriteUnconfirmable = "not_attempted_terminal_direct_write_unconfirmable"
    /// A delivery protected by the window recorded at record start (#3304), decided by the CASCADE
    /// before Tier 1 runs. Such a session is key-paste only: Tier 1's unverifiable write can already
    /// have inserted and still end in the Copied notice, which that session must never show after a
    /// paste.
    case recordedWindowKeyPasteOnly = "not_attempted_recorded_window_key_paste_only"
    /// #5556: this delivery may put back a full stop, which only Cmd+V does (`FullStopJoin`). The direct
    /// write reports success in Chrome and Slack and changes nothing, and Messages refuses it.
    case fullStopJoinKeyPasteOnly = "not_attempted_full_stop_join_key_paste_only"
  }

  /// What a Tier 1 attempt produced, including the evidence behind it.
  ///
  /// Replaces a `(outcome, submitted)` tuple. The decision evidence used to be
  /// discarded at this return boundary, which is why nothing downstream could
  /// say why the fast route lost.
  /// Whether the AX write CALL was made, and with what text (#2652).
  ///
  /// `AXInsertOutcome` alone cannot answer this. `.noMutation` is returned both when we
  /// declined before touching the element and when the write ran and provably changed
  /// nothing — opposite facts, one value, because the cascade only ever needed to know
  /// whether a retry was safe. The V2 arm needs the other question: once the setter has
  /// RETURNED SUCCESS, no later writer may run, regardless of what verification says.
  ///
  /// The attempted text rides as an ASSOCIATED VALUE rather than a sibling field so
  /// "not attempted, but here is the text" and "succeeded, but no text" cannot be
  /// spelled. A first draft carried them as independent properties and the reviewer
  /// found the contradictory pair immediately; this shape deletes the states instead of
  /// documenting them.
  package enum AXWriteCall: Equatable, Sendable {
    /// The setter was never called. Nothing was mutated; fallback is safe.
    case notAttempted
    /// The setter was called and returned an error. The write MAY still have landed:
    /// Telegram returns `kAXErrorFailure` and applies it (#4664). What the field proves is
    /// `AXInsertResult.outcome`; this case only records what the setter answered.
    case failed(attemptedText: String)
    /// The setter returned success. The mutation MAY be in the document.
    case succeeded(attemptedText: String)

    /// The exact string handed to the setter, for the bake-off submission ledger.
    package var attemptedText: String? {
      switch self {
      case .notAttempted: return nil
      case .failed(let text), .succeeded(let text): return text
      }
    }
  }

  /// The field's size immediately BEFORE a Tier 1 write, for the copies observation (#2652).
  ///
  /// Taken from reads `insertViaAccessibility` ALREADY performs; no read exists for this type's
  /// sake. That is the whole constraint: the observation must add no synchronous accessibility
  /// traffic to the delivery path, and a destination whose AX round trip is slow is precisely the
  /// suspected population.
  package struct CopiesBeforeImage: Sendable, Equatable {
    package let count: Int
    package let selectionLength: Int
    package init(count: Int, selectionLength: Int) {
      self.count = count
      self.selectionLength = selectionLength
    }
  }

  package struct AXInsertResult: Sendable {
    package let outcome: AXInsertOutcome
    package let submitted: PastePayloadKind?
    package let writeCall: AXWriteCall
    package let declineReason: AXDeclineReason?
    package let settability: AXSettability?
    /// Non-nil on every return AFTER both before-image reads succeeded — not only the ones
    /// that reached the setter.
    ///
    /// Review finding, 2026-09-04: attaching it to the success path alone discarded it on the
    /// two paths where the observation is MOST useful. A Tier 1 write that returned an error
    /// (which, since #4664, may also have landed and be verified), and a decline after the
    /// reads, can both hand delivery to the fallback — and that fallback delivery is
    /// measurable, with a before-image already in hand. Reporting those as
    /// `no_before_image` would have excluded exactly the uncertain cases the instrument exists
    /// for. **Whether the SETTER ran is a separate question, answered by `writeCall`.**
    package var copiesBeforeImage: CopiesBeforeImage?

    package init(
      outcome: AXInsertOutcome,
      submitted: PastePayloadKind?,
      writeCall: AXWriteCall,
      declineReason: AXDeclineReason?,
      settability: AXSettability?
    ) {
      self.outcome = outcome
      self.submitted = submitted
      self.writeCall = writeCall
      self.declineReason = declineReason
      self.settability = settability
    }

    /// A decline before any write was attempted. `.noMutation` is the outcome
    /// in every case, because nothing was mutated — the reason is what tells
    /// the two dozen ways of getting here apart.
    static func declined(
      _ reason: AXDeclineReason, settability: AXSettability? = nil,
      beforeImage: CopiesBeforeImage? = nil
    ) -> AXInsertResult {
      var result = AXInsertResult(
        outcome: .noMutation, submitted: nil, writeCall: .notAttempted, declineReason: reason,
        settability: settability)
      result.copiesBeforeImage = beforeImage
      return result
    }
  }

  /// Outcome of a Tier 1 Accessibility insertion attempt.
  ///
  /// Three states, not two, because "we could not prove it worked" and "it
  /// definitely did not happen" demand opposite responses. Retrying an
  /// unproven write is what double-pastes.
  public enum AXInsertOutcome: Equatable, Sendable {
    /// The requested mutation is positively verified. Stop the cascade.
    case verified
    /// Continuing to Tier 2 is allowed: the write was declined before the setter ran,
    /// the whole field provably stayed untouched (whatever the setter answered), or the
    /// setter REFUSED the write (an error other than `.failure` / `.cannotComplete`) and
    /// the field could not prove either way, which keeps the pre-#4664 key paste for
    /// refusals (`finishAccessibilityWrite`).
    case noMutation
    /// The setter ran (success or error) but the result cannot be proven. The
    /// mutation MAY already be in the document, so the cascade must NOT paste again.
    case unverifiable
  }

  /// Everything read around a Tier 1 write, so the decision itself stays pure
  /// and testable. The live AX round-trips happen in `insertViaAccessibility`;
  /// this struct is what they produce.
  internal struct AXInsertProbe: Equatable, Sendable {
    /// UTF-16 length of the text we asked to insert. AX ranges are UTF-16.
    let insertedUTF16Length: Int
    /// UTF-16 length of the selection being replaced. Zero for a plain caret.
    let selectionLengthBefore: Int
    /// `AXNumberOfCharacters` before the write.
    let countBefore: Int
    /// `AXNumberOfCharacters` after the write; nil when unreadable.
    let countAfter: Int?
    /// Whether reading the inserted span back matched the text we sent.
    /// Nil when the span could not be read at all.
    let readBackMatched: Bool?
    /// True only when the COMPLETE field is identical before and after the
    /// write. A window around the original selection is not enough: the
    /// selection can move between AX calls, so an equal-length write elsewhere
    /// would leave both the count and the original window untouched. Since
    /// `.noMutation` is what authorises a second paste, it needs whole-field
    /// proof.
    let fieldUnchanged: Bool?
  }

  /// Decide whether a Tier 1 write is verified, provably absent, or unprovable.
  ///
  /// Pure so it can be tested without a live AX element, matching the existing
  /// `isPasteShortcut` precedent where AX traversal is live-only and the
  /// decision is unit-tested.
  ///
  /// BOTH directions demand positive evidence, because the two ways of being
  /// wrong are opposite and both are user-visible: claiming success wrongly
  /// discards the dictation, and claiming nothing-happened wrongly pastes it
  /// twice. Neither character count nor read-back alone settles it.
  internal static func classifyInsertOutcome(_ probe: AXInsertProbe) -> AXInsertOutcome {
    // Overflow-checked, because every number here came from a foreign process
    // and this file already treats them as hostile everywhere else. A malformed
    // app reporting a character count near `Int.max` would otherwise TRAP on
    // this addition and take the app down mid-paste (Codex review r4). An
    // unusable count cannot prove the write did nothing, so it is unverifiable
    // — the outcome that suppresses retries rather than inviting one.
    let base = probe.countBefore - probe.selectionLengthBefore
    let (expectedAfter, overflowed) = base.addingReportingOverflow(probe.insertedUTF16Length)
    guard !overflowed else { return .unverifiable }

    guard let after = probe.countAfter else {
      // The setter ran (success, or an error from an app that applies the write
      // anyway, #4664) and the result is entirely unreadable. It may already be in
      // the document, so retrying risks duplicating it.
      return .unverifiable
    }

    // Success needs the exact expected length AND our exact text at the
    // insertion span. Read-back alone is not proof: if the caret sits just
    // before text identical to the dictation and the app ignores the write,
    // read-back matches and we would silently drop the user's dictation.
    if after == expectedAfter, probe.readBackMatched == true {
      return .verified
    }

    // Retry is allowed only when the WHOLE field is proven byte-identical. An
    // unchanged character count is not proof, and neither is an unchanged
    // window around the original selection: the selection can move between AX
    // calls, so an equal-length write elsewhere leaves both intact. Electron
    // apps report a successful write and genuinely leave the field untouched;
    // they reach Tier 2 through here, and they must, or they lose automatic
    // paste entirely.
    if after == probe.countBefore, probe.fieldUnchanged == true {
      return .noMutation
    }

    return .unverifiable
  }

  /// Turn one Tier 1 setter call into its result, whatever the setter answered (#4664).
  ///
  /// The setter's return code is not evidence of what landed. Telegram returns
  /// `kAXErrorFailure` (-25200) from `AXSelectedText` and applies the write anyway (#4664),
  /// and Chrome acts on an `AXEnhancedUserInterface` set that returns `kAXErrorNotImplemented`
  /// (accessibility-macos.md, #3286). So the FIELD decides: every answer that leaves the
  /// element addressable reads it back and goes through the same two-sided evidence rule as
  /// a success (`classifyInsertOutcome`). The return code only breaks a tie, when the field
  /// cannot prove either way:
  ///
  /// - `.success` / `.failure` (the app's own generic "did not succeed", Telegram's answer):
  ///   an unprovable result stays `.unverifiable`, which never pastes again.
  /// - Any other refusal (`.attributeUnsupported`, `.notImplemented`, `.illegalArgument`,
  ///   `.apiDisabled`, ... and any value a future SDK adds): an unprovable result is
  ///   `.noMutation`, so the key paste and its window gate (#3961) decide, as before #4664.
  /// - Two answers skip the read entirely, and `readProbe` is a closure so they provably do:
  ///   `.cannotComplete` (the destination did not reply in time; more AX calls would hold the
  ///   main thread against the same stalled app, and a timed-out write may still land) is
  ///   `.unverifiable`; `.invalidUIElement` (the element was already gone, an app that rebuilt
  ///   its text box; the write had nowhere to land and the dead element cannot be read) is
  ///   `.noMutation`.
  ///
  /// Known limit, shared with the success path: dictating exactly the text that is already
  /// selected leaves the field byte-identical whether or not the write landed, so it reads
  /// `.verified` and the key paste does not run. The visible text is the dictated text either
  /// way; only the caret differs (the selection may stay). Telling the two apart needs an
  /// after-read of the selection range. Reopen if a report shows it.
  internal static func finishAccessibilityWrite(
    setterError: AXError,
    attemptedText: String,
    payloadKind: PastePayloadKind,
    settability: AXSettability?,
    beforeImage: CopiesBeforeImage,
    readProbe: () -> AXInsertProbe
  ) -> AXInsertResult {
    let setterSucceeded = setterError == .success
    let outcome: AXInsertOutcome
    switch setterError {
    case .cannotComplete:
      outcome = .unverifiable
    case .invalidUIElement:
      outcome = .noMutation
    case .success, .failure:
      outcome = classifyInsertOutcome(readProbe())
    default:
      // A refusal: the field still decides, and only an unprovable result falls back to
      // today's key paste.
      let proven = classifyInsertOutcome(readProbe())
      outcome = proven == .unverifiable ? .noMutation : proven
    }
    let writeCall: AXWriteCall =
      setterSucceeded
      ? .succeeded(attemptedText: attemptedText) : .failed(attemptedText: attemptedText)
    // `set_failed`: the setter answered an error and the cascade may paste: the field was
    // proven untouched, or a refusal left it unprovable, or the element was gone. A recovered
    // error (verified) carries no decline reason at all.
    let reason: AXDeclineReason? =
      !setterSucceeded && outcome == .noMutation ? .setFailed : declineReason(for: outcome)

    // The write was attempted with this payload, whatever the verification says
    // afterwards — including an outcome later classified `unverifiable`, where
    // the text may already be in the document.
    var result = AXInsertResult(
      outcome: outcome,
      submitted: payloadKind,
      writeCall: writeCall,
      declineReason: reason,
      settability: settability
    )
    result.copiesBeforeImage = beforeImage
    return result
  }

  // MARK: - Caret context (#1785)

  /// Which of the two payloads a route actually submitted.
  ///
  /// `legacy` is today's text and is always available; `repaired` is the
  /// contextual candidate and may only be submitted by a route that has just
  /// re-checked the field. Plan §6 is the sole authority on which route may
  /// commit which, and this type is how a route reports what it did.
  package enum PastePayloadKind: String, Equatable, Sendable {
    case legacy
    case repaired
    /// #5556: a `FullStopJoin`, which also re-types the word it replaced.
    case fullStopJoin = "full_stop_join"
  }

  /// Choose the payload for a destination write, at the route's LAST boundary
  /// before it writes.
  ///
  /// Fails closed on every uncertainty: no candidate, no evidence, no element,
  /// or a field that has moved since the candidate was computed all select
  /// today's payload. The only way to get the repaired text is positive proof
  /// that the field is still exactly as it was.
  /// Which payload a clipboard route may commit.
  ///
  /// **The re-read is now conditional, and that is the whole change.** It used
  /// to run for every candidate. Measured on the founder's machine on
  /// 2026-08-04: the app read the caret, correctly decided `lowercased_first`,
  /// and then the re-read failed and threw the correction away — on most
  /// terminal dictations. The trace showed the re-read stopping before it could
  /// resolve anything, in 1.7 ms, nowhere near any deadline.
  ///
  /// Removing it entirely is safe for every rule but one, and the reason is that
  /// a clipboard route cannot rewrite what is already on screen. It inserts at
  /// the caret, so a stale context can only make the text WE INSERT wrong. For
  /// casing and spacing that is one letter or one space — exactly the cost of
  /// refusing. Guarding a wrong capital with a check that produces a wrong
  /// capital is not a guard.
  ///
  /// `candidateDeletesDictatedText` is the exception. The duplicate-seam rule
  /// removes a word the user actually said, so a stale caret there loses
  /// content rather than trading one blemish for another. That asymmetry is
  /// what the re-read is worth paying for, and the only thing it is worth
  /// paying for.
  ///
  /// Nothing here decides WHERE the paste lands. The write goes to whatever is
  /// focused either way; this only chooses between two strings.
  ///
  /// `requireCaretUnchanged` is a SEPARATE trigger for the same re-check,
  /// independent of `candidateDeletesDictatedText`. That existing gate was
  /// calibrated for "the caret shifted slightly within the same field" (worst
  /// case: one wrong capital) and a trailing-space/seam-casing candidate never
  /// sets it — so without this parameter, a retry-sourced element (which
  /// carries only a same-APP guarantee, never same-window/tab) would commit
  /// with no live re-check at all. Default `false` is byte-identical to
  /// today's behavior for every existing caller.
  package static func payloadAtCommitBoundary(
    legacy: String,
    repaired: String?,
    context: CaretContext?,
    element: AXUIElement?,
    candidateDeletesDictatedText: Bool,
    requireCaretUnchanged: Bool = false,
    terminalBudget: TerminalResolutionBudget? = nil,
    // Injected seam, defaulting to the real check. Deleting-candidate cases
    // can force the "changed" direction deterministically with a real-but-
    // mismatched AX element; the "unchanged" direction this parameter adds
    // has no such trick from a test process, so it needs a seam to be
    // testable at all.
    caretUnchangedCheck: (AXUIElement, CaretContext, TerminalResolutionBudget?) -> Bool =
      caretUnchanged
  ) -> (text: String, kind: PastePayloadKind) {
    guard let repaired, let context, let element else { return (legacy, .legacy) }
    // A URL-bar candidate is ALSO forced through revalidation (#2258, cloud
    // review r3), even though it never deletes dictated text: activating the
    // target app can move focus (the comment at every call site of this
    // function already says so), and a space omitted for a URL bar that is no
    // longer the destination would silently reach an ordinary field missing
    // the separator it was dictated with. `legacy` is safe either way — it
    // is deliberately never URL-bar-aware (see `legacyPayload`'s own doc
    // comment) — so falling back to it here costs nothing extra to guard.
    guard candidateDeletesDictatedText || requireCaretUnchanged || context.isBrowserAddressBar
    else {
      return (repaired, .repaired)
    }
    guard caretUnchangedCheck(element, context, terminalBudget)
    else { return (legacy, .legacy) }
    return (repaired, .repaired)
  }

  /// Which payload the Tier 1 accessibility write may commit.
  ///
  /// Extracted so the rule can be tested. It was previously inline, where the
  /// only reachable test had to pass a nil element and therefore passed for the
  /// wrong reason — it proved "no element means legacy", not the rule itself.
  package static func accessibilityWritePayload(
    legacy: String,
    repaired: String?,
    context: CaretContext?,
    rangeBefore: CFRange,
    fieldBefore: String
  ) -> (text: String, kind: PastePayloadKind) {
    // Screen evidence can NEVER authorise this route. Tier 1's authorisation
    // rests on real selection offsets and matching surrounding windows read from
    // the field microseconds before it writes. A screen-derived context has
    // neither — its offsets are synthesised from the parsed line and its right
    // window is empty by construction — so every check below would compare
    // against something that was never read from the field. Tier 1 always
    // submits today's payload in a terminal.
    guard context?.isScreenDerived != true else { return (legacy, .legacy) }
    guard let repaired, let context,
      rangeBefore.location == context.selectionLocation,
      rangeBefore.length == context.selectionLength,
      contextWindowsStillMatch(context, inFieldBefore: fieldBefore)
    else { return (legacy, .legacy) }
    return (repaired, .repaired)
  }

  /// A bounded read of the text either side of the caret, taken at insertion
  /// time. Carries no `AXValue` state — only plain strings and UTF-16 offsets —
  /// so nothing about a foreign app's accessibility handles escapes Services.
  ///
  /// The selected text itself is EXCLUDED from both windows: the right window
  /// begins after the selection, because a replacement is about to consume it.
  package struct CaretContext: Equatable, Sendable {
    /// Text immediately before the selection, bounded by the window size.
    package let leftWindow: String
    /// Text immediately after the selection, bounded by the window size.
    package let rightWindow: String
    /// UTF-16 offset of the selection's start.
    package let selectionLocation: Int
    /// UTF-16 length of the selection. Zero for a plain caret.
    package let selectionLength: Int

    /// Non-nil when this context came from a terminal's rendered SCREEN rather
    /// than from a real caret, carrying the complete evidence all three gates
    /// agreed on.
    ///
    /// Typed provenance is load-bearing in three places: repair enforces
    /// terminal-only policy, screen evidence is barred from authorising the
    /// Tier 1 accessibility write, and commit revalidation is source-aware. The
    /// evidence participates in equality, so a screen that scrolled, a CLI that
    /// exited, or focus that moved all fail revalidation — a screen-derived
    /// context has no selection offsets to compare, so this IS its identity.
    package let terminalEvidence: TerminalEvidence?

    /// Whether `leftWindow` begins at the very start of what the user can edit,
    /// so its first token has no hidden prefix.
    ///
    /// STORED, not inferred. Pipeline used to derive it as
    /// `leftWindow.utf16.count == selectionLocation`, which is exact for a real
    /// caret and meaningless for a terminal: both values come from the same
    /// string there, so a screen-derived context ALWAYS claimed to reach the
    /// start — including when the row read was the tail of a wrapped line with
    /// text hidden above it. That claim lets `completeLeftToken` treat a wrap
    /// fragment as a complete word, which authorises the one repair rule that
    /// DELETES a dictated word.
    package let leftReachesDocumentStart: Bool

    /// Whether the focused element is a recognized browser's URL/address bar
    /// (#2258), per `BrowserAddressBarDetector`. Always `false` for a
    /// terminal-derived context — a terminal is never a browser.
    package let isBrowserAddressBar: Bool

    /// Whether this context was derived from a terminal screen.
    package var isScreenDerived: Bool { terminalEvidence != nil }

    package init(
      leftWindow: String, rightWindow: String, selectionLocation: Int, selectionLength: Int,
      leftReachesDocumentStart: Bool, terminalEvidence: TerminalEvidence? = nil,
      isBrowserAddressBar: Bool = false
    ) {
      self.leftWindow = leftWindow
      self.rightWindow = rightWindow
      self.selectionLocation = selectionLocation
      self.selectionLength = selectionLength
      self.leftReachesDocumentStart = leftReachesDocumentStart
      self.terminalEvidence = terminalEvidence
      self.isBrowserAddressBar = isBrowserAddressBar
    }
  }

  /// The accessibility messaging timeout applied to a destination before any
  /// read. A failure bound, not a latency target — single owner, so the terminal
  /// path can restore exactly this value after tightening it.
  package static let axMessagingTimeoutSeconds: Double = 0.5

  /// How many UTF-16 units to read either side. One character is provably not
  /// enough — `"home. "` and `"home, "` both end in a space and need opposite
  /// decisions — so the reader takes a window and the rule walks back within it.
  /// Single authority for the literal; no call site repeats it.
  package static let caretContextWindow = 20

  /// Plan the ranges and assemble the context, with no accessibility calls.
  ///
  /// All arithmetic is UTF-16, and every comparison is written to avoid
  /// overflow: `length <= characterCount - location` rather than
  /// `location + length <= characterCount`, because the latter can wrap on
  /// hostile input from a foreign process.
  ///
  /// `readRange` returns nil when that span cannot be read. A required non-empty
  /// span failing means the whole context fails open, because a partially-read
  /// context would silently produce a wrong repair.
  static func assembleCaretContext(
    characterCount: Int,
    selectionLocation: Int,
    selectionLength: Int,
    window: Int,
    readRange: (Int, Int) -> String?
  ) -> CaretContext? {
    guard window > 0 else { return nil }
    guard characterCount >= 0, selectionLocation >= 0, selectionLength >= 0 else { return nil }
    guard selectionLocation <= characterCount else { return nil }
    guard selectionLength <= characterCount - selectionLocation else { return nil }

    // Left: the window's worth of text ending at the selection start.
    let leftStart = selectionLocation >= window ? selectionLocation - window : 0
    let leftLength = selectionLocation - leftStart
    let leftWindow: String
    if leftLength == 0 {
      leftWindow = ""
    } else if let read = readRange(leftStart, leftLength), read.utf16.count == leftLength {
      leftWindow = read
    } else {
      // A read that returns the WRONG number of units is malformed, not usable.
      // The field may have changed between the count read and this one, so the
      // text no longer describes the geometry we planned against. Accepting it
      // would repair confidently against truncated or oversized context, and the
      // later selection revalidation cannot detect that because the offsets
      // still look consistent.
      return nil
    }

    // Right: begins AFTER the selection, since a replacement consumes it.
    let rightStart = selectionLocation + selectionLength
    let available = characterCount - rightStart
    let rightLength = min(window, available)
    let rightWindow: String
    if rightLength <= 0 {
      rightWindow = ""
    } else if let read = readRange(rightStart, rightLength), read.utf16.count == rightLength {
      rightWindow = read
    } else {
      return nil
    }

    // Whitespace exhaustion. If the bounded left window starts PAST offset zero
    // and holds nothing but spaces and tabs, the nearest real character lies
    // outside what we read — so we cannot tell a continuation from a line or
    // field start, and guessing would produce a wrong capital. Refuse. Reaching
    // offset zero, or finding a newline, makes the boundary positively known.
    if leftStart > 0, !leftWindow.isEmpty,
      leftWindow.allSatisfy({ $0 == " " || $0 == "\t" })
    {
      return nil
    }

    return CaretContext(
      leftWindow: leftWindow,
      rightWindow: rightWindow,
      selectionLocation: selectionLocation,
      selectionLength: selectionLength,
      // The window reached offset zero exactly when it is as long as the
      // caret's offset — the same test Pipeline used to make, moved to the one
      // place that actually knows the geometry.
      leftReachesDocumentStart: leftStart == 0)
  }

  /// The app-scoped `kAXFocusedUIElementAttribute` query shared by every
  /// caller that wants "what is focused in THIS process right now" — never a
  /// system-wide query, which can answer for a different app.
  ///
  /// Owns every defensive check around that one AX round-trip: process trust,
  /// a usable pid, the messaging timeout bound, CF type validation before the
  /// cast, and confirming the returned element actually belongs to the
  /// process that was asked, not one AX resolved to on its own.
  ///
  /// Module-internal rather than private since #2381: `SelectionReader` asks the same question of
  /// the frontmost app and a second implementation of it would be the parallel machine this repo's
  /// adopt-before-inventing rule exists to prevent. Every defensive check above is exactly what a
  /// second copy would have had to reproduce and would eventually have drifted on.
  /// What asking for the focused element produced.
  ///
  /// **Three outcomes, because nil was carrying two of them.** "The app has nothing focused" and
  /// "the provider failed or timed out" are different facts with different advice, and a caller
  /// holding only nil has to guess. That was tolerable while every read was unbounded and a timeout
  /// was rare; #2412's 0.25s menu cap makes the timeout branch the likely one, and the panel was
  /// telling users to click into the text when nothing they clicked could help. Cloud review,
  /// PR #2427.
  enum FocusedElement {
    /// A focused element belonging to the requested process.
    case element(AXUIElement)
    /// The query SUCCEEDED and there is nothing to read — no focus, or it belongs elsewhere.
    case none
    /// The query itself failed: not trusted, a bad pid, a wedged provider, or the timeout expiring.
    case queryFailed(AXError)
  }

  /// The nil-returning form, kept EXACTLY as it was so the paste path is untouched.
  static func focusedElementQuery(
    pid: pid_t,
    messagingTimeout: Double = axMessagingTimeoutSeconds
  ) -> AXUIElement? {
    if case .element(let focused) = focusedElement(pid: pid, messagingTimeout: messagingTimeout) {
      return focused
    }
    return nil
  }

  /// Whether a focused-element query error means "nothing is focused" rather than "the query
  /// failed".
  ///
  /// Pure and separate so the decision is reachable from a test — inside `focusedElement` it sits
  /// behind a live Accessibility call and nothing can assert it.
  static func isUnfocusedResponse(_ error: AXError) -> Bool { error == .noValue }

  static func focusedElement(
    pid: pid_t,
    messagingTimeout: Double = axMessagingTimeoutSeconds
  ) -> FocusedElement {
    guard AXIsProcessTrusted(), pid > 0 else { return .queryFailed(.cannotComplete) }

    let application = AXUIElementCreateApplication(pid)
    // Bound every subsequent read. A wedged destination must not hang the
    // dictation path; this is a failure bound, not a latency target.
    AXUIElementSetMessagingTimeout(application, Float(messagingTimeout))

    var focusedRef: CFTypeRef?
    // The ERROR is kept rather than compared away: a timeout and a genuinely unfocused app arrive
    // here as different codes and leave as different outcomes.
    let error = AXUIElementCopyAttributeValue(
      application, kAXFocusedUIElementAttribute as CFString, &focusedRef)
    // **`.noValue` IS the ordinary unfocused answer, not a failure.** Accessibility reports "this
    // attribute has no associated value" for an application with nothing focused, so treating every
    // non-success code as a failed query sends the commonest case to the generic read-failure
    // message and withholds the one instruction that would help — click into the text. Cloud
    // review, PR #2427, on the tri-state fix from the round before.
    //
    // `.attributeUnsupported` is deliberately NOT here: an app that does not implement the focused
    // attribute at all will not start doing so because the user clicked somewhere, so that stays a
    // failure and gets the honest "could not be read" copy.
    if isUnfocusedResponse(error) { return PasteService.FocusedElement.none }
    guard error == .success else { return .queryFailed(error) }
    guard let focusedValue = focusedRef, CFGetTypeID(focusedValue) == AXUIElementGetTypeID() else {
      // The call succeeded and produced nothing usable — that is an absence, not a failure.
      return PasteService.FocusedElement.none
    }
    // swift-format-ignore: NeverForceUnwrap — guarded by the CFGetTypeID check.
    let focused = focusedValue as! AXUIElement

    var focusedPID: pid_t = 0
    guard AXUIElementGetPid(focused, &focusedPID) == .success, focusedPID == pid else {
      // Someone else's element is nothing of OURS to read, not a broken provider.
      return PasteService.FocusedElement.none
    }
    return .element(focused)
  }

  /// Read the text either side of the caret in the app that owns `element`.
  ///
  /// Synchronous, non-throwing, and fail-open: ANY unavailable, malformed,
  /// stale, mismatched or unreadable state returns nil, and the caller keeps
  /// today's behaviour. Nothing here mutates the destination.
  ///
  /// The focused element is re-read from the owning application immediately
  /// before use and required to match the captured handle. A stale handle can
  /// name an element the user has since left, and repairing against the wrong
  /// field is worse than not repairing at all.
  /// Re-read the focused element of the app that owns `element` and return it
  /// only when it is still the SAME element.
  ///
  /// The single owner of "is the user still in the field we captured". Both the
  /// context read and the route-final revalidation go through it, so the two
  /// cannot come to disagree about what identity means.
  ///
  /// Returns nil for untrusted accessibility, a dead process, an unreadable
  /// focus, or a different element — every one of which means "do not repair".
  package static func freshFocusedElement(
    matching element: AXUIElement,
    messagingTimeout: Double = axMessagingTimeoutSeconds
  ) -> AXUIElement? {
    // Resolve the owning process from the captured element itself — never from
    // `NSWorkspace.frontmostApplication`, which is stale without a run loop,
    // and never from a system-wide element, which can answer for another app.
    var pid: pid_t = 0
    guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else { return nil }

    guard let fresh = focusedElementQuery(pid: pid, messagingTimeout: messagingTimeout) else {
      return nil
    }

    // The user may have moved on since capture. Repairing against a different
    // field would edit text they never dictated into.
    guard CFEqual(fresh, element) else { return nil }
    return fresh
  }

  /// The currently focused element of a KNOWN app process, used when there is
  /// no prior captured element to match against — e.g. the record-start
  /// capture failed and this is a delivery-time retry. `pid` scopes the query
  /// by construction, so this can never target an app the caller did not ask
  /// for.
  ///
  /// This proves same-APP only, never same-window/tab within that app —
  /// callers that need the stronger guarantee re-verify at commit time via
  /// `payloadAtCommitBoundary`'s `requireCaretUnchanged`.
  package static func focusedElement(
    inAppWithPID pid: pid_t,
    messagingTimeout: Double = axMessagingTimeoutSeconds
  ) -> AXUIElement? {
    focusedElementQuery(pid: pid, messagingTimeout: messagingTimeout)
  }

  /// Whether the field is still EXACTLY as it was when a contextual candidate
  /// was computed: same focused element, same selection, and the same text on
  /// either side of it.
  ///
  /// This is the last question asked before a route commits a repaired payload.
  /// It fails CLOSED — unreadable is treated as changed — because the cost of a
  /// wrong "unchanged" is text repaired against evidence that no longer holds,
  /// while the cost of a wrong "changed" is merely today's behaviour.
  ///
  /// The SURROUNDING TEXT is compared, not just the offsets (Codex review r2).
  /// An editor, a collaborator, or an autoformatter can rewrite nearby
  /// characters without moving the selection at all — turning a preceding `, `
  /// into `. ` leaves every offset identical while inverting whether the next
  /// word should be lowercased. Offsets alone would have called that unchanged
  /// and committed a repair computed from punctuation that is no longer there.
  package static func caretUnchanged(
    element: AXUIElement,
    since context: CaretContext,
    terminalBudget: TerminalResolutionBudget? = nil
  ) -> Bool {
    // The SAME budget as the initial read, so resolution plus every commit check
    // share one cumulative per-delivery bound rather than one bound each.
    //
    // Marked so the trace says WHICH phase spent the budget. This one runs after
    // the target app has been activated, which the initial read does not, and it
    // was invisible until now because `CURSOR_REPAIR` is logged before the paste.
    terminalBudget?.mark("recheck")
    guard let fresh = readCaretContext(element: element, terminalBudget: terminalBudget) else {
      return false
    }
    return fresh == context
  }

  /// Whether the text either side of the selection still matches the evidence a
  /// candidate was computed from, checked against a whole-field image rather
  /// than a fresh read.
  ///
  /// The Tier 1 write already holds the complete field, captured microseconds
  /// before it writes, so it can answer this without another accessibility call
  /// — and from an image closer to the write than any re-read could be.
  ///
  /// Fails CLOSED: a window that cannot be sliced, because the field shrank or
  /// an offset lands inside a surrogate pair, counts as changed.
  static func contextWindowsStillMatch(_ context: CaretContext, inFieldBefore field: String)
    -> Bool
  {
    let units = field.utf16.count
    let selectionEnd = context.selectionLocation + context.selectionLength
    guard context.selectionLocation >= 0, context.selectionLength >= 0,
      selectionEnd <= units
    else { return false }

    let leftStart = max(0, context.selectionLocation - context.leftWindow.utf16.count)
    guard let left = utf16Slice(of: field, from: leftStart, to: context.selectionLocation),
      left == context.leftWindow
    else { return false }

    let rightEnd = min(units, selectionEnd + context.rightWindow.utf16.count)
    guard let right = utf16Slice(of: field, from: selectionEnd, to: rightEnd),
      right == context.rightWindow
    else { return false }
    return true
  }

  /// A substring by UTF-16 offsets, or nil when the range is not addressable —
  /// out of bounds, inverted, or landing inside a surrogate pair.
  static func utf16Slice(of text: String, from start: Int, to end: Int) -> String? {
    guard start >= 0, end >= start, end <= text.utf16.count else { return nil }
    let utf16 = text.utf16
    guard
      let startIndex = utf16.index(utf16.startIndex, offsetBy: start, limitedBy: utf16.endIndex),
      let endIndex = utf16.index(utf16.startIndex, offsetBy: end, limitedBy: utf16.endIndex)
    else { return nil }
    return String(utf16[startIndex..<endIndex])
  }

  /// How much of a terminal's rendered screen Gate 2 may read.
  ///
  /// 6,000 UTF-16 units, MEASURED rather than chosen: 2,000 lost the opening
  /// boundary row on long Claude Code input, while 6,000 retained it at every
  /// length up to 4,800 typed characters. Never a whole-field `AXValue` read —
  /// on a terminal that is the ENTIRE scrollback.
  package static let terminalScreenTailUnits = 6000

  /// Read the bounded tail of a terminal's rendered screen.
  ///
  /// The returned length must EQUAL the requested length. A short or long
  /// result, a boundary landing inside a surrogate pair, or an app with no
  /// parameterized-range support all refuse — a partially-read screen would
  /// silently produce a wrong input line.
  static func terminalScreenTail(of element: AXUIElement) -> String? {
    var countRef: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(
        element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
      let characterCount = countRef as? Int, characterCount > 0
    else { return nil }

    let length = min(characterCount, terminalScreenTailUnits)
    let location = characterCount - length
    guard let tail = string(of: element, at: location, length: length),
      tail.utf16.count == length
    else { return nil }
    return tail
  }

  /// Resolve a terminal context for `element`, or nil.
  ///
  /// Gate 0 reads the bundle identifier from the element's OWN pid rather than
  /// from anything the caller measured earlier.
  static func terminalCaretContext(
    element: AXUIElement,
    budget: TerminalResolutionBudget,
    breaker: TerminalCircuitBreaker,
    onRefusal: ((TerminalContextRefusal) -> Void)? = nil
  ) -> CaretContext? {
    // REVALIDATE FOCUS FIRST — the captured element may be a tab the user has
    // since left.
    //
    // The caret path has always done this through `freshFocusedElement`, and the
    // terminal path was reading the captured handle directly. So when the user
    // switched tabs after recording started, the caret read correctly refused
    // the stale element and the screen read then went to that same stale
    // element anyway, describing a tab that is no longer in front of them.
    // Cloud review found it; the discipline already existed one function away.
    guard
      let fresh = budget.step(
        applying: nil, label: "focused", onTimeoutFailure: nil,
        {
          freshFocusedElement(matching: element, messagingTimeout: max(0.005, budget.remaining))
        })
    else { return nil }

    var pid: pid_t = 0
    guard AXUIElementGetPid(fresh, &pid) == .success else { return nil }

    let dependencies = TerminalContextResolver.Dependencies(
      bundleIdentifier: { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier },
      // The FILTERED sweep (#1943). Gate 1 only ever accepts a process holding a
      // controlling terminal, so reading every other process's argv/environment
      // blob was work whose result was always discarded — and it was the step
      // that blew the budget and latched terminal insertion off (#1941).
      scanProcesses: { TerminalProcessScanner.liveTerminalSnapshot() },
      readScreenTail: {
        budget.step(applying: fresh, label: "screen", onTimeoutFailure: nil) {
          terminalScreenTail(of: fresh)
        }
      })

    // The typed refusal is REPORTED, not discarded. §8 of the plan lists eight
    // distinct outcomes, and cloud review found every one of them collapsing
    // into "unreadable" at the caller — which is exactly the diagnosability gap
    // that cost three rounds of guessing during founder testing on 2026-07-26.
    let result = TerminalContextResolver.resolve(
      targetPID: pid, budget: budget, breaker: breaker, dependencies: dependencies)
    guard let evidence = result.evidence else {
      if case .refused(let reason) = result { onRefusal?(reason) }
      return nil
    }

    // The right window is EMPTY BY CONSTRUCTION. Under the founder's
    // end-of-line assumption there is no text after the cursor to read, and this
    // is what keeps the drop-our-full-stop rule inert in terminals.
    return CaretContext(
      leftWindow: evidence.located.inputLine,
      rightWindow: "",
      selectionLocation: evidence.located.inputLine.utf16.count,
      selectionLength: 0,
      // A wrapped line's tail has text hidden above it, so its first token may
      // be a fragment. The parser is the only thing that knows a row was
      // dropped, so it says so rather than leaving it to be inferred from
      // offsets that cannot express it.
      leftReachesDocumentStart: !evidence.located.leftWasCut,
      terminalEvidence: evidence)
  }

  package static func readCaretContext(
    element: AXUIElement,
    window: Int = caretContextWindow,
    terminalBudget: TerminalResolutionBudget? = nil,
    terminalBreaker: TerminalCircuitBreaker = .shared,
    onTerminalRefusal: ((TerminalContextRefusal) -> Void)? = nil
  ) -> CaretContext? {
    // CLASS, enumerated rather than patched — this is the THIRD review round to
    // find the same shape, so every path is accounted for here instead of the
    // one that was reported.
    //
    // THE RULE: on a delivery that could touch a terminal, EVERY accessibility
    // read is bounded by the remaining budget. There are exactly four paths out
    // of this function, and each one states its bound:
    //
    //   1. not a terminal       -> today's default, unchanged.
    //   2. breaker already open -> BOUNDED. Round 3 found this returning to the
    //                              0.5 s default, so a terminal known to be
    //                              wedged still cost half a second on every
    //                              later dictation — the exact cost the breaker
    //                              exists to stop paying.
    //   3. read overran         -> BOUNDED, charged, breaker armed.
    //   4. normal               -> BOUNDED, charged.
    //
    // Rounds one and two each fixed one path and left the others; the fix is a
    // single place that computes the bound, not another branch that remembers to.
    //
    // GATE 0 FIRST, and this ordering is load-bearing rather than tidy.
    //
    // Production supplies a budget on EVERY delivery, so gating the terminal
    // policy on "was a budget passed" applied it to every app in the product.
    // Cloud review caught both consequences: an ordinary app's caret read was
    // being squeezed from the 0.5 s failure bound down to 100 ms, so a slow but
    // perfectly honest field could start failing to read where it used to
    // succeed; and an ordinary app with the caret at the start of a non-empty
    // field matched the terminal signature, so Gate 0's refusal was reported as
    // terminal telemetry for something that is not a terminal.
    //
    // Asking "is this app a terminal" costs one bundle-id lookup and no
    // accessibility call, so it is asked BEFORE any policy is applied. A
    // non-terminal delivery then takes exactly today's path: default timeout, no
    // budget charged, no terminal outcome recorded.
    var targetPID: pid_t = 0
    let hasPID = AXUIElementGetPid(element, &targetPID) == .success
    let surface =
      hasPID
      ? NSRunningApplication(processIdentifier: targetPID)?.bundleIdentifier
        .flatMap(TerminalSurface.init(bundleIdentifier:))
      : nil

    guard let terminalBudget, surface != nil, hasPID else {
      // Path 1. Not a terminal delivery — byte-identical to today.
      return caretDerivedContext(element: element, window: window)
    }

    if terminalBreaker.isOpen(for: targetPID) {
      // Path 2. Still read the caret — every other app's behaviour depends on it
      // — but never at the default timeout, because this target is known wedged.
      onTerminalRefusal?(.breakerOpen)
      return caretDerivedContext(element: element, window: window, budget: terminalBudget)
    }

    // Each read inside charges the shared budget as it goes, so this checks a
    // total that is already accurate rather than timing the block from outside.
    var context = caretDerivedContext(
      element: element, window: window, budget: terminalBudget)

    // `nil` label and zero cost: every read inside `caretDerivedContext` already
    // recorded itself through `budget.step`, so this is an exhaustion CHECK and
    // not a cost. Labelling it would add a phantom zero-cost entry to the trace.
    if TerminalContextResolver.overspent(
      by: 0, label: nil, budget: terminalBudget, breaker: terminalBreaker, pid: targetPID)
    {
      // Path 3. Whatever came back arrived too late to spend more time on.
      onTerminalRefusal?(.deadline)
      return context
    }

    // Path 4. The terminal signature, and the exact condition the shipped repair
    // already refuses on: no usable left anchor with a non-empty right window. A
    // terminal reports a caret pinned at 0 while its character count grows, so
    // the "text after the caret" is really the TOP of the scrollback.
    //
    // Gate 0 inside the resolver is what stops this firing in an honest app
    // whose user simply put the cursor at the very start of a document.
    let looksLikeATerminal =
      context == nil
      || (context?.leftWindow.isEmpty == true && context?.rightWindow.isEmpty == false)
    guard looksLikeATerminal else { return context }

    context =
      terminalCaretContext(
        element: element, budget: terminalBudget, breaker: terminalBreaker,
        onRefusal: onTerminalRefusal) ?? context
    return context
  }

  /// Today's selected-range read, unchanged. Split out so the terminal path can
  /// reuse it without duplicating a single accessibility call.
  /// Today's selected-range read.
  ///
  /// When a `budget` is supplied, EVERY accessibility call inside is wrapped so
  /// the cap applies to all of them TOGETHER (founder 2026-07-28: "it has to be
  /// a 100 ms cap for all the questions"; the cumulative rule stands, the value
  /// is 200 ms since 2026-08-05 — `TerminalResolutionBudget.defaultTotal` owns
  /// why). Passing no budget is today's path
  /// exactly, at the standard failure timeout — which is what every non-terminal
  /// app takes.
  static func caretDerivedContext(
    element: AXUIElement,
    window: Int,
    budget: TerminalResolutionBudget? = nil
  ) -> CaretContext? {
    // One helper, so no read can be added later that forgets to be counted.
    // #2705: `receiver` is the object `body` actually messages — `fresh` for
    // everything after the initial lookup, `nil` for that lookup itself
    // (which self-bounds via `freshFocusedElement`'s own `messagingTimeout`).
    // NEVER the captured `element` — that stays the Tier 1 write target and
    // must not pick up a timeout from a caret-context read that runs before
    // it (see `TerminalResolutionBudget.step`'s doc comment).
    func bounded<T>(
      _ label: String, applying receiver: AXUIElement?, onTimeoutFailure: T, _ body: () -> T
    ) -> T {
      guard let budget else { return body() }
      return budget.step(
        applying: receiver, label: label, onTimeoutFailure: onTimeoutFailure, body)
    }

    guard
      let fresh = bounded(
        "focused", applying: nil, onTimeoutFailure: nil,
        {
          freshFocusedElement(
            matching: element,
            messagingTimeout: budget.map { max(0.005, $0.remaining) } ?? axMessagingTimeoutSeconds)
        })
    else { return nil }

    // Role is read from the FRESH element, never the captured handle.
    var roleRef: CFTypeRef?
    guard
      bounded(
        "role", applying: fresh, onTimeoutFailure: .cannotComplete,
        { AXUIElementCopyAttributeValue(fresh, kAXRoleAttribute as CFString, &roleRef) })
        == .success,
      let role = roleRef as? String, textRoles.contains(role)
    else { return nil }

    var countRef: CFTypeRef?
    guard
      bounded(
        "count", applying: fresh, onTimeoutFailure: .cannotComplete,
        {
          AXUIElementCopyAttributeValue(
            fresh, kAXNumberOfCharactersAttribute as CFString, &countRef)
        }) == .success,
      let characterCount = countRef as? Int
    else { return nil }

    guard
      let range = bounded(
        "range", applying: fresh, onTimeoutFailure: nil, { selectedRange(of: fresh) })
    else { return nil }

    guard
      let assembled = assembleCaretContext(
        characterCount: characterCount,
        selectionLocation: range.location,
        selectionLength: range.length,
        window: window,
        readRange: { location, length in
          bounded(
            "range_read", applying: fresh, onTimeoutFailure: nil,
            { string(of: fresh, at: location, length: length) })
        })
    else { return nil }

    let isBrowserAddressBar = bounded(
      "browser_address_bar", applying: fresh, onTimeoutFailure: false,
      { addressBarFamily(of: fresh) != nil })
    guard isBrowserAddressBar else { return assembled }
    return CaretContext(
      leftWindow: assembled.leftWindow, rightWindow: assembled.rightWindow,
      selectionLocation: assembled.selectionLocation, selectionLength: assembled.selectionLength,
      leftReachesDocumentStart: assembled.leftReachesDocumentStart,
      terminalEvidence: assembled.terminalEvidence, isBrowserAddressBar: true)
  }

  /// A PID→bundle-ID lookup on the SAME element already in hand (never a
  /// second focused-element round trip), THEN — only for a recognized
  /// browser — exactly one AX attribute read, the one that browser's own
  /// family actually exposes. #2258; signature owned by
  /// `BrowserAddressBarDetector`.
  ///
  /// The bundle-ID check costs no accessibility call at all, so it runs
  /// FIRST (Codex review r1): every AX attribute read here can carry up to
  /// the element's 0.5-second messaging timeout on failure, and this runs on
  /// every smart-insertion paste, in every app, not only in a browser — an
  /// unrecognized app must never pay for a read whose answer cannot matter.
  ///
  /// The signature ALONE is not enough (cloud review, PR #2272): `AXDOMClassList`
  /// mirrors the rendered page's own HTML `class` attribute for a DOM element, so
  /// an ordinary — or deliberately adversarial — web page could name one of its
  /// own fields `OmniboxViewViews` and pass the suffix check outright. Measured
  /// live 2026-08-21: a real page field's AX ancestor chain reaches `AXWebArea`
  /// (Google's search box, depth 7); the real omnibox's chain never does, because
  /// it is native browser chrome, never rendered page content — page HTML cannot
  /// remove a wrapper Chromium itself inserts around everything it renders. So a
  /// signature match is trusted only once the ancestor chain is POSITIVELY
  /// verified clean of `AXWebArea`.
  ///
  /// Practice targets are transient identifiers on an editor in this process only.
  /// Never perform the identifier read in a foreign app or expose its value to telemetry.
  package static func practiceEditorIdentifier(of element: AXUIElement) -> String? {
    var pid: pid_t = 0
    guard AXUIElementGetPid(element, &pid) == .success, pid == ProcessInfo.processInfo.processIdentifier
    else { return nil }
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &value) == .success,
      let identifier = value as? String, identifier.hasPrefix(practiceEditorIdentifierPrefix)
    else { return nil }
    return identifier
  }

  package static let practiceEditorIdentifierPrefix = "EnviousWispr.Setup.Practice."

  /// Returns the MATCHED family rather than a bare `Bool` (#2297): the paste
  /// cascade needs to tell Chromium apart from Safari, which is unaffected by
  /// the Enter-navigation defect this exists to route around.
  package static func addressBarFamily(
    of element: AXUIElement
  ) -> BrowserAddressBarDetector.Family? {
    var pid: pid_t = 0
    guard AXUIElementGetPid(element, &pid) == .success else { return nil }
    let bundleIdentifier = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    guard let family = BrowserAddressBarDetector.family(forBundleIdentifier: bundleIdentifier)
    else { return nil }

    let signatureMatches: Bool
    switch family {
    case .safari:
      var identifierRef: CFTypeRef?
      let axIdentifier: String? =
        AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &identifierRef)
          == .success
        ? identifierRef as? String : nil
      signatureMatches = BrowserAddressBarDetector.matches(
        bundleIdentifier: bundleIdentifier, axIdentifier: axIdentifier, axDOMClassList: nil)
    case .chromium:
      var domClassRef: CFTypeRef?
      let axDOMClassList: [String]? =
        AXUIElementCopyAttributeValue(element, "AXDOMClassList" as CFString, &domClassRef)
          == .success
        ? domClassRef as? [String] : nil
      signatureMatches = BrowserAddressBarDetector.matches(
        bundleIdentifier: bundleIdentifier, axIdentifier: nil, axDOMClassList: axDOMClassList)
    }
    guard signatureMatches else { return nil }
    // Exactly the projection the Boolean version computed: only a chain walked to a
    // verified native root yields a browser family. `containsWebArea` and
    // `unverifiable` both yield nil, as `false` did before.
    return ancestorChainVerifiedFreeOfWebArea(element) == .verifiedNative ? family : nil
  }

  /// Whether `element`'s AX ancestor chain can be POSITIVELY VERIFIED clean of
  /// any `AXWebArea` — the wrapper both Chromium and WebKit insert around every
  /// rendered page. Its presence means the element is PAGE CONTENT, never
  /// native browser chrome, whatever its own reported signature claims.
  ///
  /// FAILS CLOSED, deliberately positive-framed rather than the inverted
  /// `hasWebAreaAncestor` this replaced (cloud review r2, PR #2272): that
  /// version returned `false` on BOTH "found a web area" and "a read failed
  /// partway up the chain", and the caller NEGATED it — so an incomplete walk
  /// was silently TRUSTED, exactly backwards from the fail-closed design the
  /// comment claimed. This version returns `true` in exactly one case: every
  /// read up the chain succeeded, none was `AXWebArea`, and the chain reached
  /// a REAL, verified end. Every other outcome — a role read failing, a
  /// parent read failing for any reason other than "this object genuinely has
  /// no parent", or the bound running out before reaching a verified end — is
  /// UNVERIFIED and returns `false`, refusing the match.
  ///
  /// "Genuinely has no parent" is `.attributeUnsupported` specifically, not
  /// any failure — measured live 2026-08-21 walking the real omnibox's whole
  /// chain to `AXApplication`, where `AXParent` fails with exactly that code
  /// (`-25205`). Any OTHER error (a stale element, a timed-out IPC call) means
  /// the walk was cut short, not that it reached the top, and must not be
  /// read as verification — the existing `.attributeUnsupported`/`.noValue`
  /// idiom in `firstPasteItem` above draws the same distinction one type over.
  /// Three states, because two callers need different halves of the answer (#2652).
  ///
  /// `addressBarFamily(of:)` needs only "is this positively native chrome", which is
  /// what the Boolean said. The bake-off's V1 arm needs "is this positively PAGE
  /// CONTENT", and those are not each other's negation: a chain we could not read is
  /// neither. Collapsing the two into one Bool would route an unreadable chain as if it
  /// were a web area, which would change behaviour on a target the arm is not testing.
  ///
  /// The traversal below is byte-for-byte what the Boolean version did; only the return
  /// vocabulary widened. `.verifiedNative` is returned in exactly the one place the old
  /// code returned `true`, so the projection `== .verifiedNative` reproduces it exactly.
  package enum AXWebAreaAncestry: Equatable, Sendable {
    /// An `AXWebArea` was found in the chain. Positively page content.
    case containsWebArea
    /// The chain was walked to a verified `AXApplication` root with no web area.
    case verifiedNative
    /// The walk was cut short. Proof of nothing, in either direction.
    case unverifiable
  }

  /// Why a traversal stopped, and how far it got (#2652 diagnosis).
  ///
  /// The Boolean and the three-way enum both record what the walk CONCLUDED and neither
  /// records why. Measured on 2026-09-04: the V1 arm skipped Tier 1 in Brave 5/5 and in
  /// Chrome 1/4, and nothing in the logs distinguished "the web area is further than
  /// `maxDepth`" from "this focused element genuinely sits under no web area". Those two
  /// want opposite fixes, so the gate is instrumented rather than tuned.
  ///
  /// `depthExamined` counts ROLE READS ATTEMPTED, the starting element included and a
  /// failed read included. A web area found on read 11 is ten parent edges away.
  ///
  /// `resumeElement` is non-nil only on `.depthExhausted`, and exists so the remaining
  /// distance can be measured AFTER delivery. Continuing before the write would add
  /// synchronous accessibility traffic to a Chromium process inside the paste path and
  /// could warm the very cache whose staleness is the subject — an unchanged Boolean is
  /// not an unchanged experiment.
  package struct AXWebAreaAncestryTrace {
    package enum StopReason: String, Equatable, Sendable {
      case foundWebArea
      case reachedApplication
      case roleReadFailed
      case parentMissingNotApplication
      case parentReadFailed
      case depthExhausted
    }
    package let result: AXWebAreaAncestry
    package let depthExamined: Int
    package let stopReason: StopReason
    package let roles: [String]
    package let resumeElement: AXUIElement?
  }

  /// The traversal, with its stopping condition made observable.
  ///
  /// Every exit here reproduces an exit the Boolean version had, in the same order and
  /// after the same accessibility calls. Nothing was added to the decision path: no
  /// retry, no cycle exit, no timeout, no extra read.
  private static func walkAncestry(
    from start: AXUIElement, alreadyExamined: Int, roles seed: [String], maxExamined: Int
  ) -> AXWebAreaAncestryTrace {
    var current = start
    var examined = alreadyExamined
    var roles = seed
    while examined < maxExamined {
      var roleRef: CFTypeRef?
      guard
        AXUIElementCopyAttributeValue(current, kAXRoleAttribute as CFString, &roleRef) == .success,
        let role = roleRef as? String
      else {
        return AXWebAreaAncestryTrace(
          result: .unverifiable, depthExamined: examined + 1, stopReason: .roleReadFailed,
          roles: roles, resumeElement: nil)
      }
      examined += 1
      roles.append(role)
      if role == "AXWebArea" {
        return AXWebAreaAncestryTrace(
          result: .containsWebArea, depthExamined: examined, stopReason: .foundWebArea,
          roles: roles, resumeElement: nil)
      }

      var parentRef: CFTypeRef?
      let parentRead = AXUIElementCopyAttributeValue(
        current, kAXParentAttribute as CFString, &parentRef)
      if parentRead == .attributeUnsupported || parentRead == .noValue {
        // A missing parent is only proof of reaching the TOP when the current
        // element genuinely IS the application root (cloud review r3, PR
        // #2272): otherwise an intermediate element reporting the same two
        // codes — for whatever reason, including a page-content quirk — would
        // be read as "verified clean" without ever having been checked past
        // this point. `role` is already in hand from this same iteration.
        return role == "AXApplication"
          ? AXWebAreaAncestryTrace(
            result: .verifiedNative, depthExamined: examined, stopReason: .reachedApplication,
            roles: roles, resumeElement: nil)
          : AXWebAreaAncestryTrace(
            result: .unverifiable, depthExamined: examined,
            stopReason: .parentMissingNotApplication, roles: roles, resumeElement: nil)
      }
      guard parentRead == .success, let parentRef,
        CFGetTypeID(parentRef) == AXUIElementGetTypeID()
      else {
        return AXWebAreaAncestryTrace(
          result: .unverifiable, depthExamined: examined, stopReason: .parentReadFailed,
          roles: roles, resumeElement: nil)
      }
      // swift-format-ignore: NeverForceUnwrap — guarded by the CFGetTypeID check above.
      current = (parentRef as! AXUIElement)
    }
    return AXWebAreaAncestryTrace(
      result: .unverifiable, depthExamined: examined, stopReason: .depthExhausted,
      roles: roles, resumeElement: current)
  }

  /// How many characters the field holds, or nil when it will not say.
  ///
  /// The copies detector is built on this NUMBER and never on the text, which is what
  /// makes it shippable: a count crossing the network says nothing about what anybody
  /// dictated, and a count is also the only reading that survives the case a text
  /// comparison gets wrong — somebody deliberately dictating the same sentence twice
  /// produces two separate deliveries, each with its own delta of one copy.
  package static func characterCount(of element: AXUIElement) -> Int? {
    var ref: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(
        element, kAXNumberOfCharactersAttribute as CFString, &ref) == .success,
      let count = ref as? Int, count >= 0
    else { return nil }
    return count
  }

  /// How many copies of a delivery of `insertedLength` landed, judged by length alone.
  ///
  /// `expected` is what the field must hold if exactly one copy arrived. One further
  /// `insertedLength` beyond that is two copies. Anything else is `nil`: the user typing
  /// during the settle window, an app that rewrites the field, a count we could not read.
  /// Returning nil rather than guessing matters more here than usual, because this number
  /// is destined for a dashboard where a wrong verdict becomes a wrong headline.
  ///
  /// `selectionLengthBefore` matters because a dictation that REPLACES a selection shortens
  /// the field by that much before it lengthens it; ignoring it reads a replacement as a
  /// short delivery.
  package static func copiesDelivered(
    countAfter: Int?, countBefore: Int, selectionLengthBefore: Int, insertedLength: Int
  ) -> Int? {
    // Overflow-safe throughout: these numbers come from a foreign application's accessibility
    // implementation, so they are arbitrary Ints, not values this process produced.
    guard let countAfter, insertedLength > 0, countBefore >= 0, selectionLengthBefore >= 0,
      countAfter >= 0
    else { return nil }
    let (afterSelection, s1) = countBefore.subtractingReportingOverflow(selectionLengthBefore)
    guard !s1 else { return nil }
    let (expected, s2) = afterSelection.addingReportingOverflow(insertedLength)
    guard !s2 else { return nil }
    let (twoCopies, s3) = expected.addingReportingOverflow(insertedLength)
    guard !s3 else { return nil }

    // A DESTINATION MAY NOT STORE EXACTLY WHAT IT WAS GIVEN, so exact arithmetic
    // answers `unknown` for a delivery that plainly worked.
    //
    // Measured 2026-09-04 across 8 deliveries of the same sentence: Discord landed on
    // the exact expected count every time, and Slack was short by exactly one character
    // per copy — one copy short by 1, two copies short by 2. Whatever Slack normalises
    // away, it does so once per copy and reproducibly.
    //
    // The tolerance is bounded to a THIRD of one copy so the one-copy and two-copy
    // bands can never overlap, whatever the sentence length. That bound is what keeps a
    // widened window from turning a single delivery into a reported duplicate, which is
    // the one error this detector must never make.
    let tolerance = min(3, insertedLength / 3)
    func within(_ band: Int) -> Bool {
      let (delta, overflowed) = countAfter.subtractingReportingOverflow(band)
      return !overflowed && delta.magnitude <= UInt(tolerance)
    }
    if within(expected) { return 1 }
    if within(twoCopies) { return 2 }
    return nil
  }

  package static func ancestorChainTrace(
    _ element: AXUIElement, maxDepth: Int = 10
  ) -> AXWebAreaAncestryTrace {
    walkAncestry(from: element, alreadyExamined: 0, roles: [], maxExamined: maxDepth)
  }

  /// Pick the walk up where `maxDepth` stopped it, never at the focused element again.
  ///
  /// Restarting would re-read every element the first pass already read, which is the
  /// added traffic this design exists to avoid. Returns the prior trace unchanged when
  /// there is nothing to resume, so a caller cannot accidentally report a continuation
  /// that never ran.
  package static func resumeAncestorChainTrace(
    _ prior: AXWebAreaAncestryTrace, maxExamined: Int
  ) -> AXWebAreaAncestryTrace {
    guard let resume = prior.resumeElement else { return prior }
    return walkAncestry(
      from: resume, alreadyExamined: prior.depthExamined, roles: prior.roles,
      maxExamined: maxExamined)
  }

  package static func ancestorChainVerifiedFreeOfWebArea(
    _ element: AXUIElement, maxDepth: Int = 10
  ) -> AXWebAreaAncestry {
    ancestorChainTrace(element, maxDepth: maxDepth).result
  }

  /// Exact UTF-16 code-unit identity.
  ///
  /// Swift's `String ==` is canonical-equivalence-aware, so it reports two
  /// different combining-mark orderings as equal even though the stored code
  /// units differ — verified locally: `"a\u{0301}\u{0323}"` and
  /// `"a\u{0323}\u{0301}"` have equal UTF-16 counts, compare `==` true, and are
  /// NOT code-unit identical. A destination that reorders marks would therefore
  /// look untouched, and `.noMutation` would authorise a second paste over a
  /// write that landed. AX lengths and ranges are UTF-16, so compare in UTF-16.
  internal static func stringsHaveIdenticalUTF16(_ lhs: String, _ rhs: String) -> Bool {
    lhs.utf16.elementsEqual(rhs.utf16)
  }

  /// Read `AXSelectedTextRange` as a UTF-16 range. Nil when unreadable.
  /// Shared with `LivePastedRegionAXOperations` (#996 cursor-aware settling);
  /// the type checks below are the whole reason there is one reader.
  internal static func selectedRange(
    of element: AXUIElement,
    onError: ((AXError) -> Void)? = nil
  ) -> CFRange? {
    var rangeRef: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(
      element,
      kAXSelectedTextRangeAttribute as CFString,
      &rangeRef
    )
    guard err == .success, let value = rangeRef else {
      if err != .success { onError?(err) }
      return nil
    }
    // A successful read does NOT promise the value is an AXValue — this is a
    // foreign app's accessibility implementation. Check the CF type before
    // casting; the paste path must not be crashable by a misbehaving app.
    guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    // swift-format-ignore: NeverForceUnwrap — guarded by the CFGetTypeID check.
    let axValue = value as! AXValue
    guard AXValueGetType(axValue) == .cfRange else { return nil }
    var range = CFRange(location: 0, length: 0)
    guard AXValueGetValue(axValue, .cfRange, &range) else { return nil }
    return range
  }

  /// Read `length` UTF-16 units starting at `location`. Nil when unreadable.
  internal static func string(of element: AXUIElement, at location: Int, length: Int) -> String? {
    guard location >= 0, length >= 0 else { return nil }
    var range = CFRange(location: location, length: length)
    guard let rangeValue = AXValueCreate(.cfRange, &range) else { return nil }
    var resultRef: CFTypeRef?
    let err = AXUIElementCopyParameterizedAttributeValue(
      element,
      kAXStringForRangeParameterizedAttribute as CFString,
      rangeValue,
      &resultRef
    )
    guard err == .success else { return nil }
    return resultRef as? String
  }

  /// Whether a Tier 1 write may proceed given the focus-match requirement.
  ///
  /// Extracted as a pure function so this ONE new decision (#1980, whole-diff
  /// review P1) is testable without live AX state. `insertViaAccessibility`
  /// itself cannot be driven deterministically end to end — its role,
  /// settable, range, and field reads are all live AX calls — but the rule
  /// this guard adds can be, matching the existing precedent of
  /// `classifyInsertOutcome` / `dispositionForAXDirect` / `classifyPasteFocus`.
  package static func mayCommitAccessibilityWrite(
    requireFocusedElementMatch: Bool,
    isFocused: Bool
  ) -> Bool {
    !requireFocusedElementMatch || isFocused
  }

  /// Insert text directly into an AX element at the cursor position.
  /// Uses kAXSelectedTextAttribute which inserts at cursor / replaces selection.
  ///
  /// Returns a tri-state, not a Bool. `noMutation` is the only outcome the
  /// caller may retry: `unverifiable` means the write may already have landed,
  /// and pasting again would duplicate the user's text.
  ///
  /// Takes BOTH payloads rather than one chosen by the caller, and reports which
  /// it submitted. The choice belongs here because this function already reads
  /// the selected range in the same breath as the write (#1785, plan §6): a
  /// caller-side check would be check-then-write with an AX round trip in the
  /// gap. For a RECORD-START-captured handle, element identity needs no
  /// separate check — the write targets the very handle the candidate was
  /// computed against, and its content/selection re-check (`accessibilityWritePayload`)
  /// already catches any change.
  ///
  /// That is NOT sufficient for a retry-sourced handle (#1980, whole-diff
  /// review): the content/selection check proves the FIELD hasn't changed,
  /// never that the user is still FOCUSED on it. A background browser tab's
  /// field can report byte-identical content long after the user switched
  /// away, which is exactly how a retry-recovered element (same-APP, never
  /// same-window/tab) can end up stale. `requireFocusedElementMatch` closes
  /// that gap with a live focus re-check immediately before the write.
  package static func insertViaAccessibility(
    legacy: String,
    repaired: String? = nil,
    context: CaretContext? = nil,
    element: AXUIElement,
    requireFocusedElementMatch: Bool = false,
    boundMessagingTimeout: Bool = false
  ) -> AXInsertResult {
    // #2652 V4/V5: bound THIS element's own AX round trips.
    //
    // We already set a messaging timeout for app-scoped focused-element reads and menu
    // probing. What has never been bounded is the captured Tier 1 element across its
    // read/write/read sequence — the one place the stale-read hazard lives, and the one
    // difference between us and the three competitors that import this call.
    //
    // It bounds how long a single call may BLOCK. It cannot make a destination's state
    // settle sooner, and this arm exists to measure whether that distinction matters
    // here rather than to assume either way. Off in every shipped build.
    if boundMessagingTimeout {
      _ = AXUIElementSetMessagingTimeout(element, Float(axMessagingTimeoutSeconds))
    }

    // Verify the element is a text field or text area.
    var roleRef: CFTypeRef?
    let roleErr = AXUIElementCopyAttributeValue(
      element,
      kAXRoleAttribute as CFString,
      &roleRef
    )
    guard roleErr == .success, let role = roleRef as? String else {
      return .declined(.roleUnreadable)
    }
    guard textRoles.contains(role) else { return .declined(.roleNotText) }

    // Verify the element will accept the write we are about to make.
    //
    // The retired check asked about `kAXValueAttribute` while the write below
    // targets `kAXSelectedTextAttribute`. Those are different questions and real
    // apps answer them differently: iTerm2 says yes to the first and no to the
    // second, and then returns `.success` from a write that changes nothing —
    // measured 225 times out of 225 on 2026-08-19. Tier 1 has never once
    // succeeded there in 944 production pastes (#1332).
    //
    // Only a POSITIVE refusal skips. An unanswerable query proceeds exactly as
    // before, because collapsing "no" together with "did not say" would drop an
    // app onto the 18x-slower route for a transient AX failure.
    let settability = readAXSettability(of: element)
    if tier1IsRefused(by: settability) {
      return .declined(.selectedTextNotSettable, settability: settability)
    }

    // Everything needed to verify the result must be readable BEFORE we write.
    // The retired code wrote first and only then discovered it could not read
    // the field, leaving a possibly-landed write reported as failure — the same
    // double-paste defect in a second location. Bailing here is free: nothing
    // has been mutated, so Tier 2 is safe.
    var charCountBefore: CFTypeRef?
    AXUIElementCopyAttributeValue(
      element,
      kAXNumberOfCharactersAttribute as CFString,
      &charCountBefore
    )
    guard let countBefore = charCountBefore as? Int, countBefore >= 0 else {
      return .declined(.countUnreadableOrInvalid, settability: settability)
    }
    guard let rangeBefore = selectedRange(of: element) else {
      return .declined(.rangeUnreadable, settability: settability)
    }
    // A foreign app can report a range that does not fit its own field. Reject
    // rather than compute verification windows from impossible values.
    guard
      rangeBefore.location >= 0,
      rangeBefore.length >= 0,
      rangeBefore.location <= countBefore,
      rangeBefore.length <= countBefore - rangeBefore.location
    else { return .declined(.rangeInvalid, settability: settability) }

    // The payload choice, made from the range this function just read rather
    // than from anything the caller measured earlier. A contextual candidate is
    // committed ONLY when the selection is still exactly where it was when that
    // candidate was computed; anything else — no candidate, no evidence, or a
    // caret that moved — takes today's payload. Plan §6.
    let insertionStart = rangeBefore.location
    let selectionLength = rangeBefore.length

    // Whole-field before-image. Only this can later prove that NO mutation
    // landed, because the selection may move between AX calls and an
    // equal-length write elsewhere would leave a local window untouched.
    //
    // An empty field is short-circuited rather than read: a zero-length range
    // read succeeds in TextEdit but that is one app's behaviour, and an empty
    // text box is the most common dictation target of all. Deriving `""` from
    // the count makes the common case independent of per-app AX quirks.
    //
    // Cost, measured rather than assumed (`ax_read_cost_by_size.py`): the read
    // is NOT flat past ~10k characters, it is roughly linear at 0.07 ms per 10k.
    // A 200,000-character field costs 1.5 ms per read, so about 3 ms for the
    // before and after pair. Acceptable against a sub-second pipeline budget.
    //
    // The read must return EXACTLY `countBefore` units. A foreign app that
    // truncates the string yields a before-image that is not the field: if the
    // write then lands beyond the truncated span, an equally-truncated after-read
    // compares identical, `fieldUnchanged` says nothing happened, and Tier 2
    // pastes the dictation a SECOND time into a field that already has it. The
    // caret-context reader has always demanded this; the verification path had
    // not (Codex review r2).
    let fieldBefore: String
    if countBefore == 0 {
      fieldBefore = ""
    } else if let read = string(of: element, at: 0, length: countBefore),
      read.utf16.count == countBefore
    {
      fieldBefore = read
    } else {
      // Without a trustworthy before-image, a successful AX call could never be
      // proven harmless. Bail while nothing has been mutated; Tier 2 is safe.
      return .declined(
        .beforeImageUnreadableOrIncomplete, settability: settability,
        beforeImage: CopiesBeforeImage(count: countBefore, selectionLength: rangeBefore.length))
    }

    // The payload choice, made from the range AND the surrounding text this
    // function just read, rather than from anything the caller measured earlier.
    // A contextual candidate is committed ONLY when the field still looks
    // exactly as it did when that candidate was computed.
    //
    // The windows are sliced out of the before-image already in hand, so this
    // strictness costs no extra accessibility call. Offsets alone are not
    // enough (Codex review r2): rewriting a preceding `, ` as `. ` leaves every
    // offset identical while inverting whether the next word should be
    // lowercased.
    let payload = accessibilityWritePayload(
      legacy: legacy, repaired: repaired, context: context, rangeBefore: rangeBefore,
      fieldBefore: fieldBefore)
    let text = payload.text
    let insertedLength = text.utf16.count

    // #1980 whole-diff review (P1): the field-content re-check above cannot
    // prove the user is still FOCUSED on this element — only that its content
    // hasn't changed. For a retry-sourced handle that is not enough (see the
    // doc comment above), so require a live focus re-check immediately before
    // the write, narrowing the TOCTOU window to the smallest this function can
    // offer. Nothing has been mutated yet, so `.noMutation` is correct: Tier 2
    // remains free to try.
    //
    // #1980 whole-diff review round 2 (P2): `isFocused` MUST be computed only
    // when `requireFocusedElementMatch` is true. Function arguments are not
    // lazy in Swift, so passing `freshFocusedElement(matching:) != nil`
    // directly as an argument evaluates it unconditionally — an extra AX
    // round-trip (up to the full messaging timeout against a slow/wedged app)
    // on EVERY Tier 1 write, including the common, unaffected, non-retried
    // path this plan's own goals require to stay byte-identical. The `if`
    // below is what makes the skip real.
    if requireFocusedElementMatch {
      guard
        mayCommitAccessibilityWrite(
          requireFocusedElementMatch: true,
          isFocused: freshFocusedElement(matching: element) != nil)
      else {
        return .declined(
          .focusUnconfirmed, settability: settability,
          beforeImage: CopiesBeforeImage(count: countBefore, selectionLength: rangeBefore.length))
      }
    }

    // Insert at cursor via kAXSelectedTextAttribute.
    let err = AXUIElementSetAttributeValue(
      element,
      kAXSelectedTextAttribute as CFString,
      text as CFTypeRef
    )
    // #4664: the setter's answer does not say whether the text landed, so both answers
    // are classified from the field itself (`finishAccessibilityWrite`).
    return finishAccessibilityWrite(
      setterError: err,
      attemptedText: text,
      payloadKind: payload.kind,
      settability: settability,
      beforeImage: CopiesBeforeImage(count: countBefore, selectionLength: selectionLength)
    ) {
      // From here the write may have landed. An unprovable result is `unverifiable` for a
      // `.success` / `.failure` answer and `noMutation` for a refusal; the builder decides.
      let countAfter = characterCount(of: element)

      // Positive proof of success: our exact text sits at the insertion span. Skipped
      // when the count is unreadable, because the classifier already answers
      // `unverifiable` without it.
      let readBackMatched = countAfter.flatMap { _ in
        string(of: element, at: insertionStart, length: insertedLength)
          .map { stringsHaveIdenticalUTF16($0, text) }
      }

      // Positive proof of NO success: the complete field still has identical
      // UTF-16 code units.
      // The after-read is held to the same exact length as the before-image: a
      // truncated read that happens to match a truncated before-image is not proof
      // that nothing changed, and this value is what AUTHORISES a second paste.
      let fieldUnchanged = countAfter.flatMap { after -> Bool? in
        guard after == countBefore else { return false }
        if after == 0 { return fieldBefore.isEmpty }
        guard let read = string(of: element, at: 0, length: after),
          read.utf16.count == after
        else { return nil }
        return stringsHaveIdenticalUTF16(read, fieldBefore)
      }

      return AXInsertProbe(
        insertedUTF16Length: insertedLength,
        selectionLengthBefore: selectionLength,
        countBefore: countBefore,
        countAfter: countAfter,
        readBackMatched: readBackMatched,
        fieldUnchanged: fieldUnchanged
      )
    }
  }

  // MARK: - Tier 2: CGEvent Cmd+V

  /// Outcome of a Tier-2 CGEvent paste attempt. `dispatched` means the Cmd+V
  /// keystroke was successfully posted; `cgEventCreationFailed` means CGEvent
  /// construction failed (typically an Accessibility trust / permission issue).
  /// Both cases carry the pasteboard change count needed by `restoreClipboard`.
  /// Modifier key used to frame a synthetic paste chord (#1070).
  public enum PasteKeyModifier: Equatable, Sendable {
    case command
    case control

    /// Physical virtual keycode for the left modifier key.
    public var virtualKey: CGKeyCode {
      switch self {
      case .command: return CGKeyCode(kVK_Command)
      case .control: return CGKeyCode(kVK_Control)
      }
    }

    /// Event flags including the device-dependent left modifier bit required by Apple Screen
    /// Sharing and UTM (`NX_DEVICELCMDKEYMASK = 0x08`, `NX_DEVICELCTLKEYMASK = 0x01`).
    public var eventFlags: CGEventFlags {
      switch self {
      case .command: return CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x00000008)
      case .control: return CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x00000001)
      }
    }
  }

  /// Four pre-built events for one modifier-framed synthetic paste chord (#1070).
  public struct PasteChordEvents {
    public let modifierDown: CGEvent
    public let keyDown: CGEvent
    public let keyUp: CGEvent
    public let modifierUp: CGEvent
  }

  /// Outcome of posting one synthetic paste keystroke (#1070).
  /// Separates user-held modifier refusal from CGEvent creation failure.
  public enum PasteKeystrokeResult: Equatable, Sendable {
    case posted
    case modifiersHeld
    case eventCreationFailed
  }

  private static let userModifierMask: CGEventFlags = [
    .maskCommand, .maskControl, .maskAlternate, .maskShift,
  ]

  private static let stickyIgnoredFlagsProviderLock =
    OSAllocatedUnfairLock<@Sendable () -> CGEventFlags>(initialState: { [] })

  /// Install the live Sticky Keys record-modifier allowance provider (#5060). Wired only by
  /// `LiveApplication` via `WisprBootstrapper` so unit tests never mutate process-global paste
  /// state.
  package static func setStickyIgnoredModifierFlagsProvider(
    _ provider: @escaping @Sendable () -> CGEventFlags
  ) {
    stickyIgnoredFlagsProviderLock.withLock { $0 = provider }
  }

  /// Reset the Sticky Keys record-modifier allowance provider to empty on app termination (#5060).
  package static func clearStickyIgnoredModifierFlagsProvider() {
    stickyIgnoredFlagsProviderLock.withLock { $0 = { [] } }
  }

  /// Pure modifier gate (#5060): returns true when any user modifier (`Command`, `Control`,
  /// `Option`, `Shift`) outside `ignoring` (narrowed to `.maskAlternate` / `.maskControl`) is set
  /// in `held`.
  public static func userModifiersHeld(
    in held: CGEventFlags, ignoring: CGEventFlags = []
  ) -> Bool {
    let allowedIgnore = ignoring.intersection([.maskAlternate, .maskControl])
    let effectiveMask = userModifierMask.subtracting(allowedIgnore)
    return !held.intersection(effectiveMask).isEmpty
  }

  /// Evaluates the Sticky Keys ignored-flags provider FIRST, then samples modifier flags
  /// immediately after (#5060). Exposed `package` so unit tests can prove call ordering and
  /// mid-read invalidation without mutating process-global paste state.
  package static func evaluateUserModifiersHeld(
    ignoredFlagsProvider: () -> CGEventFlags,
    sampleFlags: () -> CGEventFlags
  ) -> Bool {
    let ignored = ignoredFlagsProvider()
    let held = sampleFlags()
    return userModifiersHeld(in: held, ignoring: ignored)
  }

  /// Whether any user modifier key (Command, Control, Option, Shift) is currently held on the
  /// physical keyboard, ignoring an active Sticky Keys latched/locked Option or Control record
  /// modifier revalidated against live Universal Access Sticky Keys status (#5060).
  ///
  /// Reads `hidSystemState`, not `combinedSessionState` (#5326): a session-level synthetic chord
  /// that carries a modifier flag without a matching release (an accessibility helper posting
  /// Control+Space) leaves that modifier set in the combined table for seconds, which turned every
  /// paste into clipboard-only. The physical table still reports a modifier a person is holding.
  public static func userModifiersHeld() -> Bool {
    let provider = stickyIgnoredFlagsProviderLock.withLock { $0 }
    return evaluateUserModifiersHeld(
      ignoredFlagsProvider: provider,
      sampleFlags: { CGEventSource.flagsState(.hidSystemState) })
  }

  public enum PasteDispatchResult: Sendable {
    case dispatched(changeCount: Int)
    case cgEventCreationFailed(accessibilityTrusted: Bool, changeCount: Int)
    /// #1070: a pre-post gate (Screen Sharing focus bounce / re-check, held user modifiers, or a
    /// newer clipboard write) aborted cleanly before posting any keystroke. Distinct from
    /// `.cgEventCreationFailed` so telemetry never reports an expected abort as a CGEvent failure.
    case beforeKeystrokeAborted(changeCount: Int, clipboardStillOurs: Bool)

    public var changeCount: Int {
      switch self {
      case .dispatched(let c): return c
      case .cgEventCreationFailed(_, let c): return c
      case .beforeKeystrokeAborted(let c, _): return c
      }
    }
  }

  /// Copy text to clipboard and simulate Cmd+V to paste into the frontmost app.
  /// - Returns: `PasteDispatchResult` telling the caller whether the keystroke
  ///   was posted and exposing the pasteboard change count for clipboard restore.
  @discardableResult
  /// Write `text` to `pasteboard` and post Cmd+V to the frontmost app.
  ///
  /// The board is a parameter for the same reason every other clipboard entry
  /// point here takes one (#2146): with `NSPasteboard.general` hard-coded, a test
  /// reaching this tier writes the developer's real clipboard, and #2170's
  /// injected seam on `PasteCascadeExecutor` could not cover it — cloud review
  /// found exactly that, and this was the only hard-coded board left in this file.
  ///
  /// **A NON-GENERAL BOARD MAKES THIS TIER INERT, AND THAT IS ENFORCED RATHER THAN
  /// ASSERTED.** Cmd+V is satisfied by the system from `NSPasteboard.general`, so
  /// text written anywhere else is not what would get pasted — and the dispatch is
  /// SKIPPED in that case, returning `.cgEventCreationFailed`. An earlier version
  /// of this comment claimed inertness while the dispatch still fired
  /// unconditionally, which was worse than the defect it replaced: it pasted
  /// whatever the real board held into the frontmost app. Production passes
  /// `.general`, where the skip is unreachable and behaviour is unchanged.
  ///
  /// `postKeystroke` posts the Cmd+V, and every caller names one (#3437). The front route passes
  /// `postPasteKeystrokeResult(keyCode:)`, which posts at the annotated session tap that the window
  /// server delivers to the FRONT application. A destination that owns the keyboard focus without
  /// being front (a non-activating launcher panel, #3423) never receives that post, so its caller
  /// passes a poster aimed at the destination's process instead.
  @MainActor
  public static func pasteToActiveApp(
    _ text: String,
    to pasteboard: NSPasteboard = .general,
    kind: WriteKind,
    postKeystroke: @MainActor () -> Bool
  ) -> PasteDispatchResult {
    let pasteStart = CFAbsoluteTimeGetCurrent()
    let accessibilityTrusted = AXIsProcessTrusted()

    let previousChangeCount = pasteboard.changeCount
    let write = publish(text, to: pasteboard, kind: kind)
    let changeCountAfterWrite = write.changeCount
    let clipboardWriteSuccess = write.wrote && changeCountAfterWrite != previousChangeCount

    // A BOARD OTHER THAN THE ONE Cmd+V READS MEANS THIS TIER CANNOT PASTE, so it
    // must not TRY. macOS satisfies Cmd+V from `NSPasteboard.general`; firing it
    // after writing somewhere else pastes whatever the real board happens to hold
    // into the frontmost app — stale content, into whatever the developer is
    // looking at. Cloud review r2 caught the doc comment above claiming this tier
    // was already inert with a non-general board: the hard-coded write had gone
    // and the dispatch had not, so "inert" was the property intended and
    // documented and never the one built.
    //
    // Production passes `.general`, where this branch is unreachable.
    guard pasteboard === NSPasteboard.general else {
      Task {
        await AppLogger.shared.log(
          "Paste attempt: skipped Cmd+V — text was written to a non-general "
            + "pasteboard, which the system paste cannot read",
          level: .info, category: "PasteService"
        )
      }
      return .cgEventCreationFailed(
        accessibilityTrusted: accessibilityTrusted,
        changeCount: changeCountAfterWrite
      )
    }

    guard postKeystroke() else {
      Task {
        await AppLogger.shared.log(
          "Paste attempt: accessibility=\(accessibilityTrusted), cgEventAttempted=false, clipboardWrite=\(clipboardWriteSuccess) — Failed to create CGEvent",
          level: .info, category: "PasteService"
        )
      }
      return .cgEventCreationFailed(
        accessibilityTrusted: accessibilityTrusted,
        changeCount: changeCountAfterWrite
      )
    }

    let pasteEnd = CFAbsoluteTimeGetCurrent()
    Task {
      await AppLogger.shared.log(
        "Paste attempt: accessibility=\(accessibilityTrusted), cgEventAttempted=true, "
          + "clipboardWrite=\(clipboardWriteSuccess), elapsed=\(String(format: "%.3f", pasteEnd - pasteStart))s",
        level: .info, category: "PasteService"
      )
    }

    return .dispatched(changeCount: changeCountAfterWrite)
  }

  /// Async `pasteToActiveApp` supporting an optional `beforeKeystroke` gate (such as Apple Screen
  /// Sharing's cooperative focus bounce and post-bounce re-verification) and typed
  /// `PasteKeystrokeResult` propagation so held-modifier refusals never report CGEvent creation
  /// failure (#1070).
  @MainActor
  public static func pasteToActiveApp(
    _ text: String,
    to pasteboard: NSPasteboard = .general,
    kind: WriteKind,
    beforeKeystroke: (@MainActor (_ writtenChangeCount: Int) async -> Bool)? = nil,
    postKeystroke: @MainActor () -> PasteKeystrokeResult
  ) async -> PasteDispatchResult {
    let pasteStart = CFAbsoluteTimeGetCurrent()
    let accessibilityTrusted = AXIsProcessTrusted()

    let previousChangeCount = pasteboard.changeCount
    let write = publish(text, to: pasteboard, kind: kind)
    let changeCountAfterWrite = write.changeCount
    let boardChanged = changeCountAfterWrite != previousChangeCount
    let clipboardWriteSuccess = write.ownsBoard(on: pasteboard, previousCount: previousChangeCount)

    guard pasteboard === NSPasteboard.general else {
      Task {
        await AppLogger.shared.log(
          "Paste attempt: skipped paste — text was written to a non-general "
            + "pasteboard, which the system paste cannot read",
          level: .info, category: "PasteService"
        )
      }
      return .cgEventCreationFailed(
        accessibilityTrusted: accessibilityTrusted,
        changeCount: changeCountAfterWrite
      )
    }

    if !clipboardWriteSuccess {
      // Distinguish a concurrent newer write arriving after `clearContents()` (even if `setString`
      // or `writeObjects` returned false because ownership changed) from a genuine write failure:
      // never let Tier 3 overwrite a newer copy.
      if write.lostOwnership || (boardChanged && pasteboard.changeCount != changeCountAfterWrite) {
        return .beforeKeystrokeAborted(
          changeCount: changeCountAfterWrite, clipboardStillOurs: false)
      }
      Task {
        await AppLogger.shared.log(
          "Paste attempt: accessibility=\(accessibilityTrusted), cgEventAttempted=false, "
            + "clipboardWrite=false — Clipboard write verification failed",
          level: .info, category: "PasteService"
        )
      }
      return .cgEventCreationFailed(
        accessibilityTrusted: accessibilityTrusted,
        changeCount: changeCountAfterWrite
      )
    }

    if let beforeKeystroke {
      let ready = await beforeKeystroke(changeCountAfterWrite)
      guard ready else {
        let stillOurs = pasteboard.changeCount == changeCountAfterWrite
        return .beforeKeystrokeAborted(
          changeCount: changeCountAfterWrite, clipboardStillOurs: stillOurs)
      }
    }

    // Unconditional clipboard ownership receipt immediately before posting, across every route
    // (native, third-party remote, and Apple Screen Sharing) (#1070).
    guard pasteboard.changeCount == changeCountAfterWrite else {
      return .beforeKeystrokeAborted(
        changeCount: changeCountAfterWrite, clipboardStillOurs: false)
    }

    switch postKeystroke() {
    case .posted:
      let pasteEnd = CFAbsoluteTimeGetCurrent()
      Task {
        await AppLogger.shared.log(
          "Paste attempt: accessibility=\(accessibilityTrusted), cgEventAttempted=true, "
            + "clipboardWrite=\(clipboardWriteSuccess), elapsed=\(String(format: "%.3f", pasteEnd - pasteStart))s",
          level: .info, category: "PasteService"
        )
      }
      return .dispatched(changeCount: changeCountAfterWrite)
    case .modifiersHeld:
      return .beforeKeystrokeAborted(
        changeCount: changeCountAfterWrite,
        clipboardStillOurs: pasteboard.changeCount == changeCountAfterWrite)
    case .eventCreationFailed:
      Task {
        await AppLogger.shared.log(
          "Paste attempt: accessibility=\(accessibilityTrusted), cgEventAttempted=false, clipboardWrite=\(clipboardWriteSuccess) — Failed to create CGEvent",
          level: .info, category: "PasteService"
        )
      }
      return .cgEventCreationFailed(
        accessibilityTrusted: accessibilityTrusted,
        changeCount: changeCountAfterWrite
      )
    }
  }

  // MARK: - Tier 2b: AppleScript Edit > Paste

  /// Outcome of Tier 2b AppleScript Edit > Paste (#2705 Finding 4).
  ///
  /// `.timedOut` (`errAETimeout`, `-1712`) is kept distinct from `.refused`: AppleScript's
  /// `with timeout` stops waiting on our reply, NOT System Events' in-flight action, so the paste
  /// may still land late.
  public enum AppleScriptPasteOutcome: Equatable, Sendable {
    case succeeded
    case timedOut
    case refused
  }

  /// Whole-second `with timeout` ceiling for `pasteViaAppleScript`. AppleScript strictly requires
  /// an integer; 1 second caps the reply wait below Apple's 120-second default.
  package static let appleScriptTimeoutSeconds: Int = 1

  private static let appleScriptCompileSentinel = -1

  @MainActor
  package static func defaultAppleScriptRunner(_ source: String) -> NSDictionary? {
    var error: NSDictionary?
    guard let appleScript = NSAppleScript(source: source) else {
      return [NSAppleScript.errorNumber: NSNumber(value: appleScriptCompileSentinel)]
    }
    _ = appleScript.executeAndReturnError(&error)
    return error
  }

  /// Paste via AppleScript by clicking the Edit > Paste menu item via process ID.
  /// Must run on the main thread (single-threaded `NSAppleScript` serialization matching
  /// `LiveMediaPlaybackEffects`) and wraps the block in `with timeout of ... seconds`.
  @MainActor
  public static func pasteViaAppleScript(pid: pid_t) -> AppleScriptPasteOutcome {
    pasteViaAppleScript(
      pid: pid, timeoutSeconds: appleScriptTimeoutSeconds, runner: defaultAppleScriptRunner)
  }

  /// Seam-testable core of `pasteViaAppleScript(pid:)`.
  @MainActor
  package static func pasteViaAppleScript(
    pid: pid_t,
    timeoutSeconds: Int = appleScriptTimeoutSeconds,
    runner: (String) -> NSDictionary?
  ) -> AppleScriptPasteOutcome {
    guard pid > 0, timeoutSeconds > 0 else { return .refused }
    let script = """
      with timeout of \(timeoutSeconds) seconds
          tell application "System Events"
              tell (first process whose unix id is \(pid))
                  click menu item "Paste" of menu "Edit" of menu bar 1
              end tell
          end tell
      end timeout
      """
    guard let error = runner(script) else { return .succeeded }
    if let code = (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue,
      code == Int(errAETimeout)
    {
      return .timedOut
    }
    return .refused
  }

  /// Post a modifier-framed paste chord (Cmd+V or Ctrl+V) to the frontmost app and return a typed
  /// outcome separating held-modifier refusal from CGEvent creation failure (#1070).
  ///
  /// Writes NOTHING to the clipboard: the caller has already put the text there inside its own
  /// clipboard transaction (`ClipboardCleanup.manualPaste`), which Paste Last Dictation and
  /// History's Paste (#3875) both use. `pasteToActiveApp` writes the board itself, so calling it
  /// there would write twice.
  ///
  /// `keyCode` is the key that means "v" on the active layout (#3437); Pipeline resolves it
  /// (`SyntheticCopyChord.commandVKeyCode()`), because the layout resolver lives there.
  @MainActor
  public static func postPasteKeystrokeResult(
    keyCode: CGKeyCode,
    modifier: PasteKeyModifier = .command,
    modifiersHeld: () -> Bool = userModifiersHeld
  ) -> PasteKeystrokeResult {
    dispatchPaste(keyCode: keyCode, modifier: modifier, modifiersHeld: modifiersHeld)
  }

  // MARK: - Tier 2c: Language-agnostic Edit > Paste via Accessibility menu (#729)

  /// True when an AX menu item's command-key equivalent is exactly ⌘V (no
  /// extra modifiers). Pure, language-agnostic predicate: it matches the
  /// keyboard shortcut, never the localized menu title.
  ///
  /// - `cmdChar` is `AXMenuItemCmdChar` (the shortcut character; "v" / "V").
  /// - `modifiers` is `AXMenuItemCmdModifiers`, where `0` ==
  ///   `kAXMenuItemModifierNone` (Command only). `1<<3` ==
  ///   `kAXMenuItemModifierNoCommand` denotes the ABSENCE of ⌘ and must not
  ///   match; Shift/Option/Control bits (`1<<0`/`1<<1`/`1<<2`) also exclude.
  ///   So a plain ⌘V item has `modifiers == 0`.
  public static func isPasteShortcut(cmdChar: String?, modifiers: Int) -> Bool {
    guard let cmdChar else { return false }
    return cmdChar.lowercased() == "v" && modifiers == 0
  }

  /// Outcome of walking an app's menu bar for the ⌘V-shortcut Paste item.
  /// Distinguishes "read fine, no matching item" from "couldn't read the menu
  /// bar at all" — collapsing both into one `nil` hid a real AX failure behind
  /// the same telemetry label as a genuine no-target refusal (#1435).
  /// Per-element cap on accessibility messaging while probing a foreign app's
  /// menu bar. One second, unchanged from what the retired `"AXTimeout"` write
  /// intended; the difference is that this one takes effect.
  /// Cumulative wall-clock budget shared by `findPasteMenuItem` and `isMenuItemEnabled` (#5015
  /// `ENVIOUSWISPR-B9`, #2705 Child G). Matches `PasteLandingPrepareBudget.defaultMs` (500 ms).
  package static let menuProbeTotalBudgetSeconds: Double = axMessagingTimeoutSeconds

  /// Maximum menu nodes inspected in one `findPasteMenuItem` walk (permits node 256, stops at 257).
  package static let menuProbeMaxVisitedNodes: Int = 256

  /// Explicit messaging timeout for `pressMenuItem` (runs after arrival capture & dispatch gate).
  public static let menuPressMessagingTimeoutSeconds: Double = axMessagingTimeoutSeconds

  /// Test seam for menu-bar probing (`findPasteMenuItem` and `isMenuItemEnabled`), matching
  /// `KeyboardFocusOperations`. Production uses `.live`.
  @MainActor
  package struct MenuProbeOperations {
    package var isTrusted: () -> Bool
    package var applicationElement: (pid_t) -> AXUIElement
    package var setMessagingTimeout: @MainActor @Sendable (AXUIElement, Double) -> Bool
    package var copyAttribute: (AXUIElement, CFString) -> (AXError, CFTypeRef?)
    package var nowMs: @MainActor @Sendable () -> Int

    package init(
      isTrusted: @escaping () -> Bool,
      applicationElement: @escaping (pid_t) -> AXUIElement,
      setMessagingTimeout: @escaping @MainActor @Sendable (AXUIElement, Double) -> Bool,
      copyAttribute: @escaping (AXUIElement, CFString) -> (AXError, CFTypeRef?),
      nowMs: @escaping @MainActor @Sendable () -> Int
    ) {
      self.isTrusted = isTrusted
      self.applicationElement = applicationElement
      self.setMessagingTimeout = setMessagingTimeout
      self.copyAttribute = copyAttribute
      self.nowMs = nowMs
    }

    private static let clockEpoch = ContinuousClock.now

    package static var live: MenuProbeOperations {
      MenuProbeOperations(
        isTrusted: { AXIsProcessTrusted() },
        applicationElement: { AXUIElementCreateApplication($0) },
        setMessagingTimeout: { AXUIElementSetMessagingTimeout($0, Float($1)) == .success },
        copyAttribute: { element, attribute in
          var ref: CFTypeRef?
          let error = AXUIElementCopyAttributeValue(element, attribute, &ref)
          return (error, ref)
        },
        nowMs: {
          let elapsed = ContinuousClock.now - clockEpoch
          return Int(elapsed.components.seconds) * 1000
            + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        })
    }
  }

  /// Outcome of `pressMenuItem` (`AXUIElementPerformAction(..., kAXPressAction)`).
  ///
  /// Apple's documentation notes `AXError.cannotComplete` may be returned even when the action
  /// actually took effect, so `.possiblyApplied` is kept distinct from `.refused`.
  public enum MenuPressOutcome: Equatable, Sendable {
    case succeeded
    case possiblyApplied
    case refused
  }

  public enum MenuItemProbeResult {
    case found(AXUIElement)
    case confirmedAbsent
    /// The bounded traversal reached its depth, time budget, or node limit with children
    /// unopened. Distinct from `.unreadable` (an AX read or timeout install FAILED) and from
    /// `.confirmedAbsent` (we looked everywhere and there is no ⌘V item), because this one is
    /// our own limit rather than the app's answer — and because keeping it separate is what makes
    /// the alert-suppression projection in #1332 measurable instead of assumed.
    case depthLimited
    case unreadable
  }

  /// Outcome of reading an AX menu item's enabled state.
  public enum MenuItemEnabledResult {
    case enabled
    case disabled
    case unreadable
  }

  /// Walk the app's menu bar to find the Edit > Paste item, identified by its ⌘V shortcut rather
  /// than its (localized) title, bounded by one cumulative `PasteLandingPrepareBudget` (500 ms) and
  /// `menuProbeMaxVisitedNodes` (256).
  @MainActor
  public static func findPasteMenuItem(pid: pid_t) -> MenuItemProbeResult {
    findPasteMenuItem(pid: pid, budget: nil, maxNodes: menuProbeMaxVisitedNodes, operations: .live)
  }

  @MainActor
  package static func makeMenuProbeBudget(
    totalSeconds: Double = menuProbeTotalBudgetSeconds,
    operations: MenuProbeOperations = .live
  ) -> PasteLandingPrepareBudget {
    PasteLandingPrepareBudget(
      totalMs: Int(totalSeconds * 1000),
      nowMs: operations.nowMs,
      setTimeout: operations.setMessagingTimeout)
  }

  @MainActor
  package static func findPasteMenuItem(
    pid: pid_t,
    budget: PasteLandingPrepareBudget?,
    maxNodes: Int = menuProbeMaxVisitedNodes,
    operations: MenuProbeOperations = .live
  ) -> MenuItemProbeResult {
    guard operations.isTrusted(), pid > 0, maxNodes > 0 else { return .unreadable }
    let activeBudget = budget ?? makeMenuProbeBudget(operations: operations)
    let app = operations.applicationElement(pid)
    guard activeBudget.admit(app) else {
      return activeBudget.refusal == .timeoutNotInstalled ? .unreadable : .depthLimited
    }
    let (menuBarError, menuBarRef) = operations.copyAttribute(app, kAXMenuBarAttribute as CFString)
    guard
      menuBarError == .success,
      let menuBarValue = menuBarRef,
      CFGetTypeID(menuBarValue) == AXUIElementGetTypeID()
    else { return .unreadable }
    // swift-format-ignore: NeverForceUnwrap — guarded by the CFGetTypeID check above.
    let menuBar = menuBarValue as! AXUIElement
    var visitedNodes = 0
    return firstPasteItem(
      in: menuBar, depth: 0, budget: activeBudget, visitedNodes: &visitedNodes, maxNodes: maxNodes,
      operations: operations)
  }

  /// Depth-, time-, and node-bounded search for the first ⌘V menu item under `element`.
  @MainActor
  private static func firstPasteItem(
    in element: AXUIElement,
    depth: Int,
    budget: PasteLandingPrepareBudget,
    visitedNodes: inout Int,
    maxNodes: Int,
    operations: MenuProbeOperations
  ) -> MenuItemProbeResult {
    guard budget.admit(element) else {
      return budget.refusal == .timeoutNotInstalled ? .unreadable : .depthLimited
    }

    let (childrenRead, childrenRef) = operations.copyAttribute(
      element, kAXChildrenAttribute as CFString)
    if childrenRead == .attributeUnsupported || childrenRead == .noValue {
      // At depth 0, `element` IS the menu bar itself -- a working app's menu bar always exposes
      // its top-level menus, so a read failure here means we couldn't traverse it at all (#1559).
      // Deeper levels stay `.confirmedAbsent`: a terminal menu item genuinely has no submenu.
      return depth == 0 ? .unreadable : .confirmedAbsent
    }
    guard
      childrenRead == .success,
      let rawArray = childrenRef as? [AnyObject],
      rawArray.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() })
    else {
      return .unreadable
    }
    // swift-format-ignore: NeverForceUnwrap — guarded by CFGetTypeID element check above.
    let children = rawArray.map { $0 as! AXUIElement }

    // Allow node 256, refuse entry to node 257 and mark `.depthLimited`.
    guard depth <= 4 else {
      return children.isEmpty ? .confirmedAbsent : .depthLimited
    }

    var encounteredUnreadableBranch = false
    var encounteredDepthLimit = false
    for child in children {
      guard visitedNodes < maxNodes else {
        encounteredDepthLimit = true
        break
      }
      visitedNodes += 1

      guard budget.admit(child) else {
        if budget.refusal == .timeoutNotInstalled {
          encounteredUnreadableBranch = true
          break
        }
        encounteredDepthLimit = true
        break
      }

      let (commandRead, cmdCharRef) = operations.copyAttribute(
        child, "AXMenuItemCmdChar" as CFString)
      switch commandRead {
      case .success:
        guard let command = cmdCharRef as? String else {
          encounteredUnreadableBranch = true
          break
        }
        if command.lowercased() == "v" {
          guard budget.admit(child) else {
            if budget.refusal == .timeoutNotInstalled {
              encounteredUnreadableBranch = true
            } else {
              encounteredDepthLimit = true
            }
            break
          }
          let (modifiersRead, modifiersRef) = operations.copyAttribute(
            child, "AXMenuItemCmdModifiers" as CFString)
          guard modifiersRead == .success, let modifiers = modifiersRef as? Int else {
            encounteredUnreadableBranch = true
            break
          }
          if isPasteShortcut(cmdChar: command, modifiers: modifiers) {
            return .found(child)
          }
        }
      case .attributeUnsupported, .noValue:
        break
      default:
        encounteredUnreadableBranch = true
      }

      switch firstPasteItem(
        in: child, depth: depth + 1, budget: budget, visitedNodes: &visitedNodes,
        maxNodes: maxNodes, operations: operations)
      {
      case .found(let item): return .found(item)
      case .confirmedAbsent: break
      case .depthLimited: encounteredDepthLimit = true
      case .unreadable: encounteredUnreadableBranch = true
      }
      if budget.isExhaustedOrRefused {
        if budget.refusal == .timeoutNotInstalled {
          encounteredUnreadableBranch = true
        } else {
          encounteredDepthLimit = true
        }
        break
      }
    }
    // A failed READ outranks a self-imposed limit: if any branch was unreadable the whole answer
    // is unknown for the stronger reason, and collapsing the two would lose that.
    if encounteredUnreadableBranch { return .unreadable }
    return encounteredDepthLimit ? .depthLimited : .confirmedAbsent
  }

  /// Whether an AX menu item is currently enabled, sharing a cumulative budget when provided or
  /// installing its own bounded `axMessagingTimeoutSeconds` cap when called standalone.
  @MainActor
  public static func isMenuItemEnabled(_ item: AXUIElement) -> MenuItemEnabledResult {
    isMenuItemEnabled(item, budget: nil, operations: .live)
  }

  @MainActor
  package static func isMenuItemEnabled(
    _ item: AXUIElement,
    budget: PasteLandingPrepareBudget?,
    operations: MenuProbeOperations = .live
  ) -> MenuItemEnabledResult {
    guard operations.isTrusted() else { return .unreadable }
    let activeBudget = budget ?? makeMenuProbeBudget(operations: operations)
    guard activeBudget.admit(item) else { return .unreadable }
    let (error, ref) = operations.copyAttribute(item, kAXEnabledAttribute as CFString)
    guard error == .success, let enabled = ref as? Bool else { return .unreadable }
    return enabled ? .enabled : .disabled
  }

  /// Trigger a menu item's default action (AXPress) under an explicit bounded timeout.
  @MainActor
  public static func pressMenuItem(
    _ item: AXUIElement,
    messagingTimeout: Double = menuPressMessagingTimeoutSeconds
  ) -> MenuPressOutcome {
    pressMenuItem(
      item,
      messagingTimeout: messagingTimeout,
      isTrusted: { AXIsProcessTrusted() },
      setMessagingTimeout: { AXUIElementSetMessagingTimeout($0, Float($1)) == .success },
      performAction: { AXUIElementPerformAction($0, kAXPressAction as CFString) })
  }

  @MainActor
  package static func pressMenuItem(
    _ item: AXUIElement,
    messagingTimeout: Double = menuPressMessagingTimeoutSeconds,
    isTrusted: () -> Bool,
    setMessagingTimeout: (AXUIElement, Double) -> Bool,
    performAction: (AXUIElement) -> AXError
  ) -> MenuPressOutcome {
    guard isTrusted(), messagingTimeout > 0, setMessagingTimeout(item, messagingTimeout) else {
      return .refused
    }
    switch performAction(item) {
    case .success: return .succeeded
    case .cannotComplete: return .possiblyApplied
    default: return .refused
    }
  }

  // MARK: - App Activation via Accessibility

  /// Force-activate an app by PID using the Accessibility API.
  /// Bypasses macOS 14+ restrictions on background processes stealing focus.
  /// Requires Accessibility permission (AXIsProcessTrusted).
  ///
  /// #2633: `axApp` is bounded before the write so an unresponsive target
  /// cannot block this call indefinitely. This handle is created fresh here
  /// on every call and is never the captured Tier 1 focused element, so
  /// bounding it cannot affect Tier 1's write/verify sequence (see
  /// docs/feature-requests/issue-2705-2026-09-07-paste-delivery-refactor.md).
  ///
  public static func forceActivateApp(pid: pid_t) -> Bool {
    forceActivateApp(pid: pid, messagingTimeout: axMessagingTimeoutSeconds)
  }

  /// `forceActivateApp(pid:)` with the one AX write bounded by `messagingTimeout` (#3121): the
  /// paste cascade's activation passes what remains of its own deadline, so that deadline
  /// includes this call. Zero or less skips the call, because a zero timeout would install the
  /// unbounded system default.
  package static func forceActivateApp(pid: pid_t, messagingTimeout: Double) -> Bool {
    guard AXIsProcessTrusted(), messagingTimeout > 0 else { return false }
    let axApp = AXUIElementCreateApplication(pid)
    guard
      AXUIElementSetMessagingTimeout(axApp, Float(messagingTimeout)) == .success
    else { return false }
    let result = AXUIElementSetAttributeValue(
      axApp,
      "AXFrontmost" as CFString,
      true as CFTypeRef
    )
    return result == .success
  }

  /// Bring one specific window of another app to the front of that app (#3121).
  ///
  /// Activating an app brings back ITS key window, which is the wrong one when the user moved to
  /// another window of the same app (two Chrome profiles are one process). `AXRaise` orders the
  /// window front and `AXMain` makes it the app's main window; measured on Chrome 153, the app's
  /// `AXFocusedWindow` becomes that window within about 60 ms.
  ///
  /// `admit` is asked before EACH call with the handle it messages and must install that call's
  /// bound, the same contract as `PasteLandingPrepareBudget.admit(_:)`; a refusal stops. Returns
  /// whether both calls ran and succeeded. Success is not proof the window came front: a caller
  /// that must know reads the app's focused window afterwards.
  @discardableResult
  public static func raiseWindow(_ window: AXUIElement, admit: (AXUIElement) -> Bool) -> Bool {
    guard AXIsProcessTrusted(), admit(window) else { return false }
    let raised = AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success
    guard admit(window) else { return false }
    let madeMain =
      AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
      == .success
    return raised && madeMain
  }

  // MARK: - Private

  /// Send a modifier-framed paste chord via CGEvent (#1070). Pre-builds all four events before
  /// checking user modifiers or posting any event, and releases the modifier before the 20 ms key
  /// hold (matching `SyntheticCopyChord.post`) so real user keypresses during the hold cannot
  /// become shortcuts.
  @MainActor
  private static func dispatchPaste(
    keyCode: CGKeyCode,
    modifier: PasteKeyModifier,
    modifiersHeld: () -> Bool
  ) -> PasteKeystrokeResult {
    guard let source = CGEventSource(stateID: .combinedSessionState),
      let events = pasteEvents(keyCode: keyCode, modifier: modifier, source: source)
    else { return .eventCreationFailed }
    guard !modifiersHeld() else { return .modifiersHeld }
    let modifierDown = events.modifierDown
    let keyDown = events.keyDown
    let modifierUp = events.modifierUp
    let keyUp = events.keyUp
    modifierDown.post(tap: .cgAnnotatedSessionEventTap)
    keyDown.post(tap: .cgAnnotatedSessionEventTap)
    modifierUp.post(tap: .cgAnnotatedSessionEventTap)
    SyntheticKeyHold.beforeRelease()
    keyUp.post(tap: .cgAnnotatedSessionEventTap)
    return .posted
  }

  /// Pre-builds all four events of a modifier-framed paste chord, marked as ours (#3544 P3) and
  /// carrying the left device-dependent modifier bit required by Apple Screen Sharing and UTM
  /// (#1070). Returns nil if any event cannot be constructed.
  public static func pasteEvents(
    keyCode: CGKeyCode,
    modifier: PasteKeyModifier = .command,
    source: CGEventSource
  ) -> PasteChordEvents? {
    guard
      let modifierDown = CGEvent(
        keyboardEventSource: source, virtualKey: modifier.virtualKey, keyDown: true),
      let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
      let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false),
      let modifierUp = CGEvent(
        keyboardEventSource: source, virtualKey: modifier.virtualKey, keyDown: false)
    else { return nil }
    modifierDown.type = .flagsChanged
    modifierDown.flags = modifier.eventFlags
    keyDown.flags = modifier.eventFlags
    // Modifier is released before key-up (matching `SyntheticCopyChord.swift:97`), so key-up
    // carries empty flags.
    keyUp.flags = []
    modifierUp.type = .flagsChanged
    modifierUp.flags = []
    for event in [modifierDown, keyDown, keyUp, modifierUp] {
      event.setIntegerValueField(.eventSourceUserData, value: SyntheticKeyboardEventMarker.userData)
    }
    return PasteChordEvents(
      modifierDown: modifierDown, keyDown: keyDown, keyUp: keyUp, modifierUp: modifierUp)
  }
}
