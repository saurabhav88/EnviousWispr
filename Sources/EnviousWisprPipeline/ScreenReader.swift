@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import EnviousWisprCore
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation
import os

/// The one owner of "may the app look at this screen now, and what did it see?" (#5556).
///
/// One take at a time. `begin` runs after the recording has started, refuses before any request when
/// the target is off limits, and otherwise reads on its own background lane. Delivery asks once and
/// never waits: an answer that is not there yet is an answer that is not used.
///
/// What it keeps is the text box, whether it is the message of an email, and the file names, code
/// names and other names in the window, all of them only until the take ends. A page address and the
/// other words of the window are looked at inside the read and dropped there. Nothing from here is
/// logged, saved or sent anywhere.
@MainActor
package final class ScreenReader {
  /// How a take's read ended. The raw value is the `screen_read` telemetry value.
  package enum Outcome: String, CaseIterable, Sendable {
    /// The user turned the setting off.
    case off
    /// A skipped app, a password app, a password box, a remote desktop, or our own app.
    case skipped
    case noAccess = "no_access"
    /// The app gave no text box to look at.
    case unreadable
    /// No answer by delivery.
    case late
    case ready
  }

  /// The take's target and the settings frozen for it.
  package struct Target: Sendable {
    package let pid: pid_t
    package let bundleID: String?
    /// A remote desktop or virtual machine: its screen belongs to another computer.
    package let isRemoteDesktop: Bool

    package init(pid: pid_t, bundleID: String?, isRemoteDesktop: Bool) {
      self.pid = pid
      self.bundleID = bundleID
      self.isRemoteDesktop = isRemoteDesktop
    }
  }

  /// The system questions, so a test can count them.
  package struct System: Sendable {
    package var isTrusted: @Sendable () -> Bool
    package var isSecureInputOn: @Sendable () -> Bool
    package var focusedElement: @Sendable (_ pid: pid_t, _ timeout: Float) -> AXUIElement?
    package var attribute:
      @Sendable (_ element: AXUIElement, _ name: String, _ timeout: Float) -> (AXError, CFTypeRef?)
    package var isSettable:
      @Sendable (_ element: AXUIElement, _ name: String, _ timeout: Float) -> Bool
    /// The one question put at delivery. It is bounded, and "no answer" means no layout.
    package var lineEdges: @Sendable (_ element: AXUIElement) -> LineEdges?
    package var wait: @Sendable (_ seconds: Double) -> Void
    /// Several answers of one element in one request, nil for each one it does not have.
    package var values:
      @Sendable (_ element: AXUIElement, _ names: [String], _ timeout: Float) -> [CFTypeRef?]
    /// One part of a list of elements.
    package var list:
      @Sendable (_ element: AXUIElement, _ name: String, _ part: Range<Int>, _ timeout: Float) ->
        [AXUIElement]
    /// Some of the text of a text box.
    package var text:
      @Sendable (_ element: AXUIElement, _ range: CFRange, _ timeout: Float) -> String?
    /// What is known about English words, asked once per take. Nil: only file names are used.
    package var words: @Sendable () -> ScreenNames.WordKnowledge?

    package init(
      isTrusted: @escaping @Sendable () -> Bool,
      isSecureInputOn: @escaping @Sendable () -> Bool,
      focusedElement: @escaping @Sendable (pid_t, Float) -> AXUIElement?,
      attribute: @escaping @Sendable (AXUIElement, String, Float) -> (AXError, CFTypeRef?),
      isSettable: @escaping @Sendable (AXUIElement, String, Float) -> Bool,
      lineEdges: @escaping @Sendable (AXUIElement) -> LineEdges?,
      wait: @escaping @Sendable (Double) -> Void,
      values: @escaping @Sendable (AXUIElement, [String], Float) -> [CFTypeRef?] = {
        _, names, _ in names.map { _ in nil }
      },
      list: @escaping @Sendable (AXUIElement, String, Range<Int>, Float) -> [AXUIElement] = {
        _, _, _, _ in []
      },
      text: @escaping @Sendable (AXUIElement, CFRange, Float) -> String? = { _, _, _ in nil },
      words: @escaping @Sendable () -> ScreenNames.WordKnowledge? = { nil }
    ) {
      self.isTrusted = isTrusted
      self.isSecureInputOn = isSecureInputOn
      self.focusedElement = focusedElement
      self.attribute = attribute
      self.isSettable = isSettable
      self.lineEdges = lineEdges
      self.wait = wait
      self.values = values
      self.list = list
      self.text = text
      self.words = words
    }
  }

  /// Crosses from the lane to the main actor. The element is only compared there, never messaged.
  private struct Reading: @unchecked Sendable {
    let outcome: Outcome
    /// The text box that was read. Nil when the read ended before one was accepted.
    var box: AXUIElement?
    var isMailBody = false
    /// Comes after the rest of the answer, and again with more names while the window is still being read.
    /// Nil until then, and when the window has none.
    var fileNames: ScreenFileNames?
    /// The same for names in code. Only read in a `CodeNameApp`, and when their check is there.
    var codeNames: ScreenCodeNames?
    /// The other names, from the same looks at the window. A little later: each word asks the dictionary.
    var spelling: ScreenSpelling?
  }

  /// Seconds from the start of a take.
  struct Pace: Sendable {
    /// What is not read by then is left out.
    var limit = 2.0
    /// When a window that is still being read gives the names it has so far.
    var handOuts = [0.4, 1.0]
  }

  private let system: System
  private let pace: Pace
  private let lane = DispatchQueue(label: "com.enviouswispr.screen-reader", qos: .utility)
  /// Not on `lane`: a dictionary that hangs may cost the names, never the next take's text box.
  private let wordLane = DispatchQueue(label: "com.enviouswispr.screen-words", qos: .utility)
  /// The current take. A read for an older one stops at its next request and its answer is dropped.
  private let generation = OSAllocatedUnfairLock<UInt64>(initialState: 0)
  private var target: Target?
  private var reading: Reading?

  package convenience init(system: System = .live) {
    self.init(system: system, pace: Pace())
  }

  init(system: System, pace: Pace) {
    self.system = system
    self.pace = pace
  }

  /// Whether `config`'s take may end in English, the only text that names are written into. A take that is
  /// sure to end in another language needs none. With the language on auto nobody knows yet: such a take
  /// reads the names and loads the check, and delivery leaves a text that is not English as it is.
  static func canUseNames(_ config: DictationSessionConfig) -> Bool {
    let spoken = LanguageNormalizer.baseCode(config.lockedLanguageCode)
    let written = LanguageNormalizer.baseCode(config.translationTarget?.rawValue)
    return spoken == nil || spoken == "en" || written == "en"
  }

  /// Starts this take's read. Call after the recording has started. The task ends when the read does;
  /// it is for tests, and nil when nothing was read. Delivery never waits for it.
  ///
  /// The names in the window come as further answers, after the text box. A slow window gives the names near
  /// the text box first, so that a short dictation has them too.
  ///
  /// - Parameters:
  ///   - namesWanted: false when this take can use no name. Then only the text box is looked at.
  ///   - willReadNames: called once when the app is about to look at the window, so never for a target or
  ///     a text box that is off limits.
  ///   - didSeeCodeNames: called at each look that shows a code name. Nil: this take writes no code name,
  ///     so none is read.
  @discardableResult
  package func begin(
    _ target: Target?, enabled: Bool, skippedApps: [String], namesWanted: Bool = true,
    willReadNames: (@MainActor () -> Void)? = nil,
    didSeeCodeNames: (@MainActor () -> Void)? = nil
  ) -> Task<Void, Never>? {
    let take = advance()
    self.target = target
    if let refusal = refusal(target, enabled: enabled, skippedApps: skippedApps) {
      reading = Reading(outcome: refusal)
      return nil
    }
    guard let target, let bundleID = target.bundleID else { return nil }
    reading = nil
    // From here on, not from the moment the lane is free: a busy lane takes from the same time.
    let clock = ContinuousClock()
    let start = clock.now
    let read = Read(
      pid: target.pid, bundleID: bundleID,
      hasCodeNames: didSeeCodeNames != nil && CodeNameApp.contains(bundleID), system: system,
      pace: pace,
      isCurrent: { [generation] in generation.withLock { $0 } == take },
      secondsUsed: { (clock.now - start) / .seconds(1) })
    return Task { [weak self, lane, wordLane] in
      let first = await lane.answer { read.box() }
      guard self?.finish(first, take: take) == true, first.box != nil, namesWanted else { return }
      let boxDone = clock.now
      willReadNames?()
      let looks = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { looks in
        lane.async {
          read.window(around: first) { looks.yield($0) }
          looks.finish()
        }
      }
      // A look is used at once for the file names and the code names. The dictionary gets the newest
      // one when it is free.
      let (toSpell, spell) = AsyncStream.makeStream(
        of: [ScreenItem].self, bufferingPolicy: .bufferingNewest(1))
      let spelling = Task {
        var firstNames: ContinuousClock.Instant?
        for await items in toSpell {
          let names = await wordLane.answer { read.spelling(of: items) }
          guard self?.finish(names, take: take) == true else { break }
          firstNames = firstNames ?? clock.now
        }
        return firstNames
      }
      var hasNames = false
      for await look in looks {
        guard self?.finish(look.reading, take: take) == true else { break }
        hasNames = look.reading.fileNames != nil || look.reading.codeNames != nil
        if look.reading.codeNames != nil { didSeeCodeNames?() }
        spell.yield(look.items)
      }
      spell.finish()
      let firstNames = await spelling.value
      // Times only: what was read is never logged. A dictionary that hangs costs the line.
      await AppLogger.shared.log(
        "SCREEN_READ box_ms=\(Int((boxDone - start) / .milliseconds(1))) "
          + "first_names_ms=\(Int(((firstNames ?? clock.now) - start) / .milliseconds(1))) "
          + "names_ms=\(Int((clock.now - start) / .milliseconds(1))) "
          + "has_names=\(hasNames || self?.reading?.spelling != nil)",
        level: .info, category: "ScreenReader")
    }
  }

  /// The user turned the setting off or skipped an app. Only ever takes evidence away.
  package func settingsChanged(enabled: Bool, skippedApps: [String]) {
    guard let target else { return }
    if !enabled {
      drop(.off)
    } else if Self.isSkipped(target.bundleID, skippedApps) {
      drop(.skipped)
    }
  }

  /// The take is over, however it ended.
  package func end() {
    _ = advance()
    target = nil
    reading = nil
  }

  /// What this take's read came to, asked once at delivery.
  package var outcome: Outcome { reading?.outcome ?? .late }

  /// Whether `element` is the message of an email, as far as this take's read knows.
  package func isMailBody(_ element: AXUIElement) -> Bool {
    reading?.isMailBody == true && isBox(element)
  }

  /// Whether `element` is the text box this take's read started from, and the user still allows it.
  package func isBox(_ element: AXUIElement) -> Bool {
    reading?.box.map { CFEqual($0, element) } ?? false
  }

  /// The file names in the window, or nil when there are none or they came too late.
  package var fileNames: ScreenFileNames? { reading?.fileNames }

  /// The code names in the window, or nil when there are none, they came too late or the app shows no code.
  package var codeNames: ScreenCodeNames? { reading?.codeNames }

  /// The other names in the window, or nil when there are none or they came too late.
  package var spelling: ScreenSpelling? { reading?.spelling }

  /// Where the cursor is in `element`'s line, or nil when the app does not say.
  package func lineEdges(of element: AXUIElement) -> LineEdges? { system.lineEdges(element) }

  /// False when the take is over or the user no longer allows it. The answer is dropped then.
  private func finish(_ result: Reading, take: UInt64) -> Bool {
    guard isAllowed(take) else { return false }
    // The names of the look before stay until the dictionary has answered for this one.
    let known = reading?.spelling
    reading = result
    reading?.spelling = known
    return true
  }

  /// The same for the other names. Nil when the look had none.
  private func finish(_ names: ScreenSpelling?, take: UInt64) -> Bool {
    guard isAllowed(take) else { return false }
    if let names { reading?.spelling = names }
    return true
  }

  private func isAllowed(_ take: UInt64) -> Bool {
    generation.withLock { $0 } == take && target != nil
  }

  private func drop(_ outcome: Outcome) {
    _ = advance()
    reading = Reading(outcome: outcome)
  }

  private func advance() -> UInt64 {
    generation.withLock {
      $0 += 1
      return $0
    }
  }

  // MARK: - Before any request

  private func refusal(
    _ target: Target?, enabled: Bool, skippedApps: [String]
  ) -> Outcome? {
    guard enabled else { return .off }
    guard system.isTrusted() else { return .noAccess }
    guard let target, let bundleID = target.bundleID else { return .unreadable }
    guard !AppBundleIdentity.isOurs(bundleID), !Self.isSkipped(bundleID, skippedApps),
      !PasswordApp.contains(bundleID), !target.isRemoteDesktop, !system.isSecureInputOn()
    else { return .skipped }
    return nil
  }

  private static func isSkipped(_ bundleID: String?, _ skippedApps: [String]) -> Bool {
    guard let bundleID else { return false }
    return skippedApps.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
  }

  // MARK: - On the lane

  /// What one look at the window came to: the answer with the file and code names, and the words for
  /// `spelling`.
  private struct Look: Sendable {
    let reading: Reading
    let items: [ScreenItem]
  }

  /// One take's questions. Each one checks first that the take still runs and has time left.
  private struct Read: Sendable {
    /// One request may take this long. Measured 2026-12-21: a whole walk to the page takes 0.5 to
    /// 22 ms.
    private static let requestTimeout: Float = 0.25
    /// Measured depths were 8 to 31 (#5556, M2).
    private static let maxDepth = 80

    let pid: pid_t
    let bundleID: String
    let hasCodeNames: Bool
    let system: System
    let pace: Pace
    /// False when the take is over or another one began.
    let isCurrent: @Sendable () -> Bool
    let secondsUsed: @Sendable () -> Double

    /// The time the next request may take, or nil when there must be no next request.
    private func timeout() -> Float? {
      guard isCurrent() else { return nil }
      let left = pace.limit - secondsUsed()
      return left > 0 ? min(Self.requestTimeout, Float(left)) : nil
    }

    func box() -> Reading {
      // Chromium and Electron apps can take a moment to build their accessibility tree.
      var focused: AXUIElement?
      for attempt in 0..<3 where focused == nil {
        if attempt > 0 { system.wait(0.3) }
        guard let timeout = timeout() else { return Reading(outcome: .late) }
        focused = system.focusedElement(pid, timeout)
      }
      guard let focused else { return Reading(outcome: .unreadable) }

      guard let timeout = timeout() else { return Reading(outcome: .late) }
      let (error, value) = system.attribute(focused, kAXSubroleAttribute, timeout)
      guard
        !SelectionReader.isSecureField(SelectionReader.resolveSubrole(error: error, value: value))
      else { return Reading(outcome: .skipped) }

      guard let timeout = self.timeout() else { return Reading(outcome: .late) }
      guard let role = string(system.attribute(focused, kAXRoleAttribute, timeout)) else {
        return Reading(outcome: .unreadable)
      }
      let settable =
        role == "AXWebArea"
        && self.timeout().map { system.isSettable(focused, kAXValueAttribute, $0) } == true
      guard MailDestination.isMessageBox(.init(role: role, isValueSettable: settable)) else {
        return Reading(outcome: .ready, box: focused)
      }
      if MailDestination.isAppListed(bundleID) {
        return Reading(outcome: .ready, box: focused, isMailBody: true)
      }

      var pages: [URL] = []
      var element = focused
      for _ in 0..<Self.maxDepth {
        guard let timeout = self.timeout() else { return Reading(outcome: .late) }
        let role = string(system.attribute(element, kAXRoleAttribute, timeout))
        if role == kAXApplicationRole { break }
        if role == "AXWebArea" {
          guard let timeout = self.timeout() else { return Reading(outcome: .late) }
          if let page = url(system.attribute(element, kAXURLAttribute, timeout)) {
            pages.append(page)
          }
        }
        guard let timeout = self.timeout() else { return Reading(outcome: .late) }
        let (error, parent) = system.attribute(element, kAXParentAttribute, timeout)
        guard error == .success, let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else {
          break
        }
        element = unsafeDowncast(parent, to: AXUIElement.self)
      }
      return Reading(
        outcome: .ready, box: focused, isMailBody: MailDestination.isWebMail(pages: pages))
    }

    /// Reads the window. `look` gets what is there at each hand-out and at the end.
    func window(around first: Reading, look: @escaping (Look) -> Void) {
      guard let box = first.box, isCurrent() else { return }
      func handOut(_ items: [ScreenItem]) {
        let names = ScreenFileNames(texts: items.map(\.text))
        var reading = first
        reading.fileNames = names.isEmpty ? nil : names
        if hasCodeNames {
          let codeNames = ScreenCodeNames(items: items)
          reading.codeNames = codeNames.isEmpty ? nil : codeNames
        }
        look(Look(reading: reading, items: items))
      }
      var marks = pace.handOuts[...]
      var window = ScreenWindow(
        system: system, bundleID: bundleID,
        isMail: first.isMailBody || MailDestination.isAppListed(bundleID), timeout: timeout,
        isHandOut: {
          guard let mark = marks.first, secondsUsed() >= mark else { return false }
          marks.removeFirst()
          return true
        }, handOut: handOut)
      handOut(window.items(around: box))
    }

    /// The other names, or nil when there are none. The other words of the window end with this function.
    /// It has no time limit: a window that was read to the last moment still gives its names.
    func spelling(of items: [ScreenItem]) -> ScreenSpelling? {
      guard !items.isEmpty, isCurrent(), let words = system.words() else { return nil }
      let names = ScreenSpelling(
        items: items, codingApp: CodingApp.contains(bundleID), words: words)
      return names.isEmpty ? nil : names
    }
  }

  private nonisolated static func string(_ answer: (AXError, CFTypeRef?)) -> String? {
    answer.0 == .success ? answer.1 as? String : nil
  }

  private nonisolated static func url(_ answer: (AXError, CFTypeRef?)) -> URL? {
    guard answer.0 == .success, let value = answer.1 else { return nil }
    return value as? URL ?? (value as? String).flatMap(URL.init(string:))
  }
}

extension DispatchQueue {
  fileprivate func answer<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
      self.async { continuation.resume(returning: work()) }
    }
  }
}

extension ScreenReader.System {
  /// Fresh handles only: a timeout set here must never reach a handle the paste path holds.
  package static let live = ScreenReader.System(
    isTrusted: { AXIsProcessTrusted() },
    isSecureInputOn: { IsSecureEventInputEnabled() },
    focusedElement: { pid, timeout in
      // Chrome shows no text box until it is asked for its role. The question asked when the app
      // came to the front goes unanswered while Chrome is still opening, so each read asks again.
      _ = AccessibilityWake.requestRole(ofAppWithPID: pid, messagingTimeout: Double(timeout))
      let app = AXUIElementCreateApplication(pid)
      AXUIElementSetMessagingTimeout(app, timeout)
      var value: CFTypeRef?
      guard
        AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value)
          == .success,
        let value, CFGetTypeID(value) == AXUIElementGetTypeID()
      else { return nil }
      return unsafeDowncast(value, to: AXUIElement.self)
    },
    attribute: { element, name, timeout in
      AXUIElementSetMessagingTimeout(element, timeout)
      var value: CFTypeRef?
      let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
      return (error, value)
    },
    isSettable: { element, name, timeout in
      AXUIElementSetMessagingTimeout(element, timeout)
      var settable: DarwinBoolean = false
      return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success
        && settable.boolValue
    },
    lineEdges: { LineEdges.read(from: $0) },
    wait: { Thread.sleep(forTimeInterval: $0) },
    values: { element, names, timeout in
      AXUIElementSetMessagingTimeout(element, timeout)
      var answers: CFArray?
      // Options 0: an answer the element does not have never stops the others.
      guard
        AXUIElementCopyMultipleAttributeValues(
          element, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &answers)
          == .success,
        let answers = answers as [AnyObject]?, answers.count == names.count
      else { return names.map { _ in nil } }
      return answers
    },
    list: { element, name, part, timeout in
      AXUIElementSetMessagingTimeout(element, timeout)
      var found: CFArray?
      guard
        AXUIElementCopyAttributeValues(
          element, name as CFString, part.lowerBound, part.count, &found) == .success
      else { return [] }
      return found as? [AXUIElement] ?? []
    },
    text: { element, range, timeout in
      AXUIElementSetMessagingTimeout(element, timeout)
      var range = range
      guard let part = AXValueCreate(.cfRange, &range) else { return nil }
      var text: CFTypeRef?
      let error = AXUIElementCopyParameterizedAttributeValue(
        element, kAXStringForRangeParameterizedAttribute as CFString, part, &text)
      return error == .success ? text as? String : nil
    },
    words: { ScreenWordKnowledge.english() })
}
