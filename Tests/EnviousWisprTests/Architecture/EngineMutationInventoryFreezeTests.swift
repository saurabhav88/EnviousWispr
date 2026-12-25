import EnviousWisprAppKitTestSupport
import Foundation
import SwiftParser
import SwiftSyntax
import Testing

// MARK: - EngineMutationInventoryFreezeTests (#1741 Chunk 10)
//
// The permanent safety net promised by `EngineMutationScope.swift`'s own doc
// comment (Chunk 1): every sessionless/maintenance call that touches the ASR
// engine must be accounted for — either it acquires the shared
// `EngineMutationScope` (or is reached only from a call chain that already
// holds one), or it is reached only from a context recovery structurally
// cannot race (a live dictation session, or the older `isSwitching`/
// `isRecovering` mutual exclusion), or it is a test-only/dead/unrelated-domain
// call, OR it is a real, confirmed gap tracked by its own open GitHub issue
// (`knownGap` — never a bare comment asserting "fine for now"). A future
// engineer adding a new raw mutation call anywhere in the four scanned
// modules — without classifying it here — fails this build instead of
// silently reintroducing the exact "enforced by convention and reviewer
// memory" gap issue #1741 exists to close.
//
// This is a STRUCTURAL freeze, not a behavior test: it parses source, so it
// catches a new/moved call site no runtime test happens to exercise. Shares
// its fail-closed-count and call-vs-declaration philosophy with
// `EngineSwitchOwnershipFreezeTests` / `WhisperGatedLoadFreezeTests` /
// `EngineIdentityFreezeTests`, but those three use a hand-rolled
// comment-skipping text scanner; this one does not.
//
// History (kept because it explains the design, not as a tracker): the first
// version of this suite DID use a hand-rolled character scanner, matching
// its siblings. Hardening its comment/string handling took 5 consecutive
// Codex review rounds (block comments, ordinary strings, raw strings,
// same-line interpolation, multi-line interpolation) with no convergence in
// sight. A web-grounded council consult (GPT-5.6-sol + Gemini-3.1-pro,
// 2026-07-22) confirmed this is a known, named class of problem — SwiftLint's
// own multi-year regex-to-SwiftSyntax migration is the closest real-world
// precedent — and that a real parser is the right fix once a scanner needs
// this level of lexical precision. This suite now parses every scanned file
// with `SwiftParser` (the same front-end the Swift compiler itself uses) and
// walks the resulting syntax tree with a `SyntaxVisitor`, so comments and
// every string form are structurally excluded rather than pattern-matched
// around. `swift-syntax` is a test-target-only SPM dependency (`Package.swift`)
// — it never reaches the shipped app.
//
// A real parser fixed the comment/string axis completely, but a second,
// narrower axis then surfaced and cost THREE more redesigns before it was
// recognized as a CONTRACT problem, not an implementation gap: trying to
// prove, from syntax alone, that a `FunctionCallExprSyntax`'s callee is
// DEFINITELY one of the 13 vocabulary methods. Round 1 unwrapped 3 wrapper
// kinds (parens, force-unwrap, optional-chaining) one at a time; round 2's
// Codex review found a 4th (`as`-casts) and warned more existed, so the
// design was generalized (fold every operator sequence with `SwiftOperators`,
// unwrap a closed, exhaustively-enumerated set of ~12 identity-preserving
// node kinds); the NEXT review round then found a missed value-selecting
// construct (postfix `#if`) AND a condition-vs-value precision bug in the
// new "ambiguous branching value" detector that redesign had added. Three
// consecutive rounds finding "one more shape in the same area" is exactly
// this repo's own signal to stop patching and name the class — so the
// founder called it what it was: the test was asking an unnecessarily hard
// question ("is this DEFINITELY the function being called?") when a safety
// NET only needs a much simpler, provably complete one: "does this source
// contain any real code reference to a protected name at all?"
//
// A web-grounded council review (GPT-5.6-sol + Gemini-3.1-pro, 2026-07-22,
// unanimous, no disagreement) confirmed this reframing — real precedent:
// SwiftLint's own banned-API rules, Semgrep, and Android Lint all catch a
// forbidden name conservatively rather than trying to prove invocation, and
// let an explicit baseline/allowlist absorb the harmless matches. This suite
// now does the same: it inventories every real code reference (bare or
// member-access) whose terminal name matches the vocabulary, makes NO
// attempt to determine whether that reference is ultimately called, stored,
// passed, or merely mentioned, and classifies every match in the same
// inventory table this file has always used. This closes the wrapper axis,
// the operator-folding axis, and the branching-ambiguity axis all at once —
// none of them matter when the question is "is the name referenced" rather
// than "is this specifically a call." It also closes a boundary the PRIOR
// design had to accept: a stored method reference (`let f = adapter.warmUp`)
// is now caught at the point of reference, not lost to an untraceable alias.
// `SwiftOperators` (operator-sequence folding) was removed entirely — it
// existed only to resolve a call's callee, which this design no longer does.
//
// Classification is a REVIEW aid, not something a parser can derive alone —
// "is this call protected" requires reading control flow. The mechanical
// guarantee this suite enforces is narrower and load-bearing on its own: the
// exact MULTISET of live call sites (by file + matcher + normalized text)
// must match this frozen table. A site that appears, disappears, or is
// duplicated fails immediately; the classification labels are then verified
// by self-review and Codex against live source (never trusted as-is).
//
// Chunk 11 (2026-07-23): what this suite covers, and an honest statement of
// what it cannot. A grounded review of Chunk 10's original 13-name
// vocabulary found it omitted real engine-mutating methods. Grounding
// expanded the deliberately bounded surface from three protocols to ten:
// seven additional known protocols this file had not previously enumerated
// (`ASREngineLanguageIdentifying`, `ASREngineWarmupCancelling`,
// `WhisperBackendDriving`, `WhisperIncrementalSession`,
// `WhisperKitTranscribing` (deleted in #3735), `ASRServiceProtocol`,
// `ASREngineTelemetryProviding` — some read-only, frozen for drift even
// though they are not vocabulary candidates themselves; see
// `EngineProtocolSurfaceFreezeTests` for all ten's frozen signatures) plus
// two concrete-only method surfaces not declared by any of the ten frozen
// protocols (`WhisperEngineAdapter.unloadModel()`, renamed from
// `unloadForRemoval()` in #3849 and reached via a type-cast at one call site,
// as are #3849's `parkEngine()`/`unparkEngine()`; `ParakeetBackend.prepare(selection:progressCallback:)`,
// reached via a type-cast at one call site AND via direct, uncast
// construction/ownership at another — `ASRServiceHandler.swift` builds and
// holds a concrete `ParakeetBackend` natively, so "reached only via a cast"
// would be false for this one). Two consecutive grounded
// Codex reviews each found "one more engine-facing surface" the prior pass
// had missed — including, on the second pass, a structural hole in a
// proposed general downcast scanner (a real production call site takes a
// concrete engine type directly as a typed parameter, no cast at all). That
// pattern — repeated discovery with no sign of converging to zero — is this
// project's own signal that hand-enumerating "every possible way into the
// engine" cannot be proven exhaustive, and that trying to build a
// general-purpose detector for it was the wrong goal.
//
// So Chunk 11 does NOT claim, and no comment in this file should ever claim
// again, that this suite "detects all future engine-touching code," proves
// the vocabulary is complete, or makes an unsafe engine access structurally
// impossible. What it DOES do, concretely: freezes the reference inventory
// for every method name in `vocabulary` below (this file) and the exact
// signatures of the ten protocols named above plus the two known concrete
// escape hatches (`EngineProtocolSurfaceFreezeTests`) — so a NEW reference to
// an ALREADY-tracked name, or a change to an ALREADY-tracked protocol's
// signature, fails the build and demands classification. It does NOT, and
// structurally cannot, discover a brand-new protocol nobody has told it
// about, a brand-new concrete type, a new XPC route, a macro-generated call,
// or a concrete engine type accessed with no protocol and no cast at all —
// those require a human doing the same kind of grounding pass that found the
// ten protocols and two escape hatches here, not a bigger test. Real,
// already-known production races found along the way are tracked as
// `knownGap` entries pointing at their own issues (#1745, #1749) — this
// suite documents them; it does not fix them, and a test cannot substitute
// for the documentation, code review, and engineering judgment an actual
// fix or a future architecture change would need.
@Suite(.tags(.localParallel)) struct EngineMutationInventoryFreezeTests {

  // MARK: Classification

  enum Classification: Sendable {
    /// The call sits directly inside one of the 17 established
    /// `engineMutationScope.withClaim(site:)` closures (or, for the
    /// sessionless load-wedge guard, is armed/disarmed across exactly that
    /// claim's own lifetime — `KernelDictationDriver.ensureEngineWarm`'s
    /// `SessionlessLoadWedgeGuard`).
    case gated
    /// Reached only from within crash-recovery's own `recoveryEngineClaim`
    /// hold — currently unpopulated. `ActiveEngineOperation`'s `load` calls
    /// are reached by both `RecoverySpoolReplayer` (recovery) AND
    /// `BenchmarkSuite` (Diagnostics, under its own `engineMutationScope`
    /// claim), so they are NOT recovery-exclusive and are
    /// `transitivelyCoveredByCaller` instead. `ActiveEngineOperation`'s
    /// `hardCancel` calls ARE recovery-exclusive (Diagnostics never calls
    /// `hardCancel`) but are NOT reliably covered by the claim for their full
    /// duration (see `knownGap`, tracked at #1745) — recovery-exclusive is
    /// necessary but not sufficient for this case; the claim must also
    /// actually stay held throughout. Kept in the enum for the shape the
    /// founder's classification scheme specifies; a future recovery-only raw
    /// call that IS fully covered for its whole duration would take this case.
    case recoveryOwned
    /// Not itself gated, and not tied to one specific structural fact — its
    /// safety is entirely inherited from whichever caller reached it (a
    /// shared adapter/backend/XPC internal called via a chain rooted in a
    /// `gated` or `structurallySafe` entry point).
    case transitivelyCoveredByCaller
    /// Protected by a DIFFERENT, pre-#1741 mechanism, not by
    /// `EngineMutationScope`: either (a) reached only from within an active
    /// recording session, which structurally precludes a recovery claim from
    /// existing (recovery's atomic handshake requires `!isDictationActive()`
    /// — RULE: close-the-window-never-handle-it, documented not gated), (b)
    /// the older `EngineCoordinator.isSwitching` / `RecoveryCoordinator`
    /// bidirectional check that already gives full-duration mutual exclusion
    /// for an engine SWITCH specifically, or (c) a call that cannot conflict
    /// with recovery regardless of timing because the callee re-acquires its
    /// own claim internally on every invocation, or performs no actual engine
    /// mutation (a pure readiness read, or — #1654 — pure error classification
    /// on a throw path, which mutates nothing and only renames the error
    /// already in hand), or (d) — #2648 — reached only while `EngineLease` is
    /// held for the WORKLOAD's full duration, which is the same full-duration
    /// mutual exclusion (b) describes, applied to a whole file import rather
    /// than to one switch: recovery's own admission now takes that same claim
    /// (`RecoveryCoordinator`, the per-item handshake), so it cannot be granted
    /// while an import holds it.
    case structurallySafe
    /// Present in source, reachable in theory, but never exercised by current
    /// production configuration (a test-seam override that is always nil in
    /// production).
    case dormant
    /// Touches a different subsystem entirely (VAD, not the ASR engine) —
    /// matched only because the method name coincides with the vocabulary.
    case unrelatedDomain
    /// A REAL, CONFIRMED protection gap — not safe, not covered by any of the
    /// six categories above, and not being papered over as one. Codex's
    /// Chunk 10 round-1 review found and confirmed this itself: the recovery
    /// Discard path's engine reset is fire-and-forget (an unawaited,
    /// unstructured `Task { ... }` — NOT `Task.detached`, but the same
    /// unawaited-completion hazard in effect here), so the recovery claim can
    /// release before that reset actually finishes, letting another mutation
    /// start touching the same engine while the abandoned reset is still
    /// running underneath it. #1741 does NOT fix this — it is out of this
    /// issue's scope (a pre-existing bug, unrelated to the ten-consumer
    /// capability migration) and requires a production code change this
    /// test-only chunk is not authorized to make. Every use of this case
    /// names an issue number and reason (structurally required by this
    /// case's associated values) — Test 9 checks that structure and that no
    /// other entry is quietly relabeled into this case to dodge Test 1; it
    /// cannot itself verify the issue is real or still open on GitHub, which
    /// is a matter for self-review and Codex, not this suite.
    case knownGap(issue: Int, reason: String)
  }

  /// Stable identity: file + matcher + normalized (trimmed) source text +
  /// classification. Deliberately NOT line number — a reformat that keeps the
  /// same call unchanged must not spuriously fail. Two physically distinct
  /// call sites with identical trimmed text (e.g. `WhisperEngineAdapter`'s
  /// two `await backend.unload()` claim closures) are represented as two
  /// array entries, preserving multiplicity as its own signal.
  struct CallSite {
    let file: String
    let matcher: String
    let text: String
    let classification: Classification
  }

  /// The comparison key — classification excluded, since the live scanner
  /// (plain text matching) cannot derive it. Test 1 compares raw-key
  /// multisets; the classification riding on each `CallSite` is what a human
  /// or Codex reviews against live source, never what the scanner checks.
  struct SiteKey: Hashable {
    let file: String
    let matcher: String
    let text: String
  }

  struct RawHit {
    let file: String
    let matcher: String
    let text: String
    let line: Int
    var key: SiteKey { SiteKey(file: file, matcher: matcher, text: text) }
  }

  // MARK: Vocabulary — sessionless/maintenance mutation calls only

  /// Vocabulary as of the #1741 Chunk 11 bounded known-surface freeze
  /// (2026-07-23), superseding Chunk 10's original 13 names. Two grounded
  /// Codex plan reviews traced the full engine-facing surface across TEN
  /// protocols (`ASRBackend`, `ASRManagerInterface`, `ASREngineAdapter`,
  /// `ASREngineLanguageIdentifying`, `ASREngineWarmupCancelling`,
  /// `WhisperBackendDriving`, `WhisperIncrementalSession`,
  /// `WhisperExecutorDriving` (#3735), `ASRServiceProtocol`,
  /// `ASREngineTelemetryProviding` — see `EngineProtocolSurfaceFreezeTests`
  /// for their frozen signatures) plus two concrete-only method surfaces not
  /// declared by any of the ten frozen protocols
  /// (`WhisperEngineAdapter.unloadModel()`, then named `unloadForRemoval()`
  /// (#3849 rename), reached via a type-cast;
  /// `ParakeetBackend.prepare(selection:progressCallback:)`, reached via a
  /// type-cast at one call site and via direct, uncast construction/ownership
  /// in `ASRServiceHandler`; both are already caught here because their names
  /// match an existing/added entry below. Only their EXISTENCE and signature
  /// were invisible to the old name-only protocol check, which
  /// `EngineProtocolSurfaceFreezeTests` now pins explicitly).
  ///
  /// New in Chunk 11: `transcribe`, `feedAudio`, `finalizeStreaming`,
  /// `cancelStreaming` (Codex's original finding — real across ALL of
  /// `ASRBackend`/`ASRManagerInterface`/`ASRServiceProtocol`, matched once
  /// per name since bare-identifier matching does not distinguish layers),
  /// `beginSession`, `acceptAudio`, `finalize` (`ASREngineAdapter` /
  /// `WhisperIncrementalSession` — `finalize` also matches
  /// `TranscribeCppRollingSession.finalize(finalSamples:speechSegments:)`,
  /// a different type sharing the bare name; classified like every other
  /// entry, not specially unified), `observeLID`, `makeStreamingSession`
  /// (`WhisperBackendDriving`), `cancelSessionlessWarmup`
  /// (`ASREngineWarmupCancelling`), `unloadForRemoval` (then concrete-only,
  /// reached via `adapter as? WhisperEngineAdapter`; since #3849 that method is
  /// `unloadModel` and this name matches the Remove seam property), `transcribeSamples`,
  /// `feedAudioBuffer` (`ASRServiceProtocol` — its own `loadModel`/
  /// `unloadModel`/`startStreaming`/`finalizeStreaming`/`cancelStreaming`
  /// requirements share bare names already tracked, so only these two
  /// XPC-specific names are new).
  ///
  /// Deliberately excludes `applyUnloadPolicy(` — a container that arms a
  /// policy-scoped Task, not a raw mutation call itself (its own body's
  /// `backend.unload()` is what the `unload` matcher below catches) — and,
  /// for the same reason, `noteTranscriptionComplete`: both route to an
  /// already-tracked `unload`/`unloadModel` reference; the CORRECT reason to
  /// exclude them is that their target is independently caught, NOT (an
  /// earlier draft's wrong claim) that they "don't gate engine mutation" —
  /// `applyUnloadPolicy`'s `.immediately` case directly arms a real
  /// deferred `backend.unload()` call (`WhisperEngineAdapter.swift:1072`).
  ///
  /// Two names are deliberately excluded despite being real engine
  /// operations, for the SAME bare-name-collision reason, each documented
  /// with its real production call sites so the exclusion is never mistaken
  /// for an oversight:
  /// - `cancel` (`ASREngineAdapter`/`WhisperIncrementalSession`): ~134
  ///   raw text matches across the four scanned roots, almost all
  ///   `Task.cancel()`/`<x>Task?.cancel()` and other types' own unrelated
  ///   `cancel()` methods. The real engine-touching sites are
  ///   `KernelDictationDriver.swift:641`, `RecordingSessionKernel.swift:3852`
  ///   (`adapter.cancel()`), and `WhisperEngineAdapter.swift:988`
  ///   (`live.cancel()`, forwarding to the rolling session's `cancel()`).
  ///   NOT claimed safe merely because their owners hold
  ///   `EngineMutationScope` — `RecordingSessionKernel.swift:3852`'s call
  ///   specifically sits inside the #1749 race window (see the doc comment
  ///   above `expected` for how that race surfaces in this table instead,
  ///   through `transcribe`).
  /// - `start` (`WhisperIncrementalSession`): 25 raw text matches, almost
  ///   all `Timer`/`NWListener`/`NWConnection`/hotkey-service/watcher
  ///   `.start()` calls with no relation to the ASR engine. The real site
  ///   is `WhisperEngineAdapter.startStreamingSession`'s `session.start(audioSamplesProvider:)`.
  ///
  /// Both exclusions are permanent under THIS design, not temporary
  /// oversights — a future rename of either protocol requirement (e.g.
  /// `cancelEngine()`, `startIncrementalDecoding()`) would remove the
  /// bare-name collision and let either be tracked; that rename is out of
  /// scope for this chunk (no separate architecture issue tracks it — a
  /// test suite is a guardrail, not a substitute for the documentation,
  /// review, and engineering judgment an actual rename decision needs).
  ///
  /// #1741 Chunk 10, council-approved contract pivot, unchanged by Chunk 11:
  /// a "hit" is any real code reference (bare `DeclReferenceExprSyntax`, or
  /// the `.declName` of a `MemberAccessExprSyntax` — see `CallSiteVisitor`
  /// below) whose terminal identifier is one of these names — not a proof
  /// that the reference is ultimately called. `switchBackend` is matched
  /// uniformly like every other name; the founder's prior
  /// `.switchBackend(to:` argument-label distinction was deliberately
  /// dropped (Codex plan review: keeping any argument-shape special case
  /// reintroduces the exact "does this shape count" question the pivot
  /// exists to retire — the one production reference already carries `to:`
  /// in its recorded source text descriptively, so no information is lost).
  private static let vocabulary: Set<String> = [
    "warmUp", "warmUpFromCache", "unload", "unloadModel", "prepare", "loadModel", "loadModels",
    "switchBackend", "startStreaming", "cancelInFlightLoad", "recoverFromWedge",
    "recoverFromASRInterruption", "retryDecode",
    // Chunk 11 additions:
    "transcribe", "feedAudio", "finalizeStreaming", "cancelStreaming", "beginSession",
    "acceptAudio", "finalize", "observeLID", "makeStreamingSession", "cancelSessionlessWarmup",
    "unloadForRemoval", "transcribeSamples", "feedAudioBuffer",
    // #1908: `attemptWedgeRecoveryUnload` unloads the currently-published
    // backend (a real engine mutation, same class as `cancelInFlightLoad`
    // beside it above) — ported to `ASRManagerInterface` alongside the XPC
    // collapse. Its sole production call site is
    // `ParakeetEngineAdapter.recoverFromWedge()`.
    "attemptWedgeRecoveryUnload",
    // #5626: abandons a stuck load and unloads (Parakeet).
    "abandonStuckLoad",
    // #3849: the engine switch's Whisper park and unpark at every layer (bootstrapper,
    // driver, adapter, backend), and the driver's renamed unload.
    "park", "unpark", "parkEngine", "unparkEngine", "unloadEngine",
  ]

  /// A member-access reference (`adapter.warmUp`) or bare reference
  /// (`warmUp`) is a real `DeclReferenceExprSyntax` node; the matching
  /// DECLARATION (`func warmUp(`) is a completely different node kind
  /// (`FunctionDeclSyntax`, whose name is a plain `TokenSyntax`, never
  /// wrapped in an expression node) that this visitor never visits as a
  /// reference at all — the same call-vs-declaration precision
  /// `EngineSwitchOwnershipFreezeTests` / `EngineIdentityFreezeTests` rely on,
  /// guaranteed by the parser's own grammar.
  ///
  /// The prior design's one accepted, irreducible boundary — a method
  /// reference assigned to a variable and called later
  /// (`let f = adapter.warmUp; await f()`) — is CLOSED by this contract
  /// pivot, not merely documented: the assignment line itself contains a
  /// real reference to `warmUp` and is caught and classified there. Only a
  /// reference with NO source-level spelling of the name at all (macro-
  /// generated code, or a call constructed via string-based reflection, e.g.
  /// `NSSelectorFromString("warmUp")`) is outside this test's reach — grep-
  /// verified zero occurrences of either shape across the scanned
  /// directories today. If EnviousWispr ever adopts one of those mechanisms
  /// for ASR mutation, it needs its own explicit policy, not a bigger
  /// version of this inventory.
  ///
  /// #1908: `Sources/EnviousWisprASRService` was a fourth root here — deleted
  /// along with the directory when the last XPC helper collapsed in-process.
  private static let scannedRoots = [
    "Sources/EnviousWisprASR",
    "Sources/EnviousWisprPipeline",
    "Sources/EnviousWisprAppKit",
  ]

  // MARK: Frozen classified inventory, re-derived from source and cross-
  // checked against every `#1707 Phase 3 (§3.2, row N)` breadcrumb comment
  // still in the codebase; the underlying 27-row plan document is external
  // to this repo per the issue #1741 GitHub comment.
  //
  // Entry count history: 45 (round 6, the switch to a real parser found a
  // trailing-closure `unloadModel` call the old regex could never match) →
  // 54 (a bare-call widening found 9 more genuine call sites) → council-
  // approved contract pivot (this state): every real reference, not just
  // call sites, now requires classification — see the file-level doc
  // comment above for the full history. `switchBackendTo` was renamed to
  // `switchBackend` (the argument-label distinction was dropped, see the
  // vocabulary doc comment above).

  private static let expected: [CallSite] = [
    // #3972 EnviousMeet: `MeetingParakeetEngine` owns its OWN `ParakeetBackend` instance, built
    // and freed per meeting pass. It never reaches dictation's backend, `ASRManager`'s backend
    // or crash recovery's engine, so no recovery claim can conflict with these calls whatever
    // the timing (structurallySafe (c): the callee is a different engine instance). The job
    // lines are the injected-closure stores and their calls, which reach only that instance.
    // `MeetingSpeechBackend` conformance on `ParakeetBackend`: `prepare`/`transcribe` here run
    // on `self`, the backend instance the meeting engine constructed for itself (`makeBackend`
    // is `{ ParakeetBackend() }` and nothing else creates one for it).
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingParakeetEngine.swift", matcher: "prepare",
      text: "try await prepare(selection: selection, progressCallback: nil)",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingParakeetEngine.swift", matcher: "transcribe",
      text: "return try await transcribe(audioSamples: samples, options: options)",
      classification: .structurallySafe),
    // The engine's own unloads: the published instance (`unloadNow`) and a fresh instance whose
    // prepare failed (released before it is ever published). Neither is dictation's backend.
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingParakeetEngine.swift", matcher: "unload",
      text: "await retiring?.unload()", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingParakeetEngine.swift", matcher: "unload",
      text: "await fresh?.unload()", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprPipeline/MeetingTranscriptionJob.swift", matcher: "transcribe",
      text: "self.transcribe = transcribe", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprPipeline/MeetingTranscriptionJob.swift", matcher: "transcribe",
      text: "self.transcribe = transcribe", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprPipeline/MeetingTranscriptionJob.swift", matcher: "unloadEngine",
      text: "self.unloadEngine = unloadEngine", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprPipeline/MeetingTranscriptionJob.swift", matcher: "unloadEngine",
      text: "self.unloadEngine = unloadEngine", classification: .structurallySafe),
    // One unload site since #3973 C1: `releaseEngine`, reached at the end of every engine
    // operation and on cancel, pressure, a model change or R32. It unloads the meeting's own
    // engine (or gives back the shared one), never dictation's.
    CallSite(
      file: "Sources/EnviousWisprPipeline/MeetingTranscriptionJob.swift", matcher: "unloadEngine",
      text: "await unitIgnoringCancel { await self.dependencies.unloadEngine() }",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprPipeline/MeetingTranscriptionJob.swift", matcher: "transcribe",
      text: "let result = try await self.dependencies.transcribe(samples, language)",
      classification: .structurallySafe),
    // The checkpoint's SHA-256 digest (`CryptoKit`), not an engine finalize.
    CallSite(
      file: "Sources/EnviousWisprPipeline/MeetingTranscriptionJob.swift", matcher: "finalize",
      text: "let hex = hasher.finalize().map { String(format: \"%02x\", $0) }.joined()",
      classification: .structurallySafe),
    // #4052: the final pass's injected calls go through `MeetingParakeetRoute`. Its own-route
    // calls (dictation on Whisper) reach the pass's own `MeetingParakeetEngine`, built for that
    // one job. Never dictation's backend; never `EngineLease`.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingWiring.swift", matcher: "transcribe",
      text: "try await engine.transcribe(samples: samples, language: language)",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingWiring.swift", matcher: "unload",
      text: "ownUnload: { await engine.unload() },", classification: .structurallySafe),
    // Its shared-route decode (dictation on Parakeet) reaches dictation's backend only while
    // the route holds `EngineLease` as `.meeting` for the whole speech stage: case (d) of
    // `structurallySafe`, the same full-duration exclusion a file import has. The route's
    // `unloadEngine` releases that lease; it unloads no model.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingWiring.swift", matcher: "transcribe",
      text: "try await route.transcribe(samples, language: language)",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingWiring.swift", matcher: "unloadEngine",
      text: "unloadEngine: { await route.unloadEngine() },", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingWiring.swift", matcher: "transcribe",
      text: "transcribeShared: shared.transcribe,", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "transcribe",
      text: "return try await activeEngine.transcribe(samples, options, nil)",
      classification: .structurallySafe),
    // #3973 C3: `MeetingWhisperEngine` owns its OWN Turbo handle (an actor built once by the
    // bootstrapper, loaded per engine operation on the preview lane). Its load and unloads, and
    // its decode closure below, reach only that handle, never dictation's backend or recovery's engine
    // (structurallySafe (c): a different engine instance). The bootstrapper lines are the
    // route's injected closures over that one instance.
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingWhisperEngine.swift", matcher: "unload",
      text: "await driver.unload(loaded)", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingWhisperEngine.swift", matcher: "unload",
      text: "await driver.unload(loaded)", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingWhisperEngine.swift", matcher: "unload",
      text: "await driver.unload(handle)", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingWhisperEngine.swift", matcher: "unload",
      text: "await unload()", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "transcribe",
      text: "try await meetingWhisperEngine.transcribe(samples: samples, language: language)",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "unload",
      text: "ownUnload: { [meetingWhisperEngine] in await meetingWhisperEngine.unload() },",
      classification: .structurallySafe),
    // #5414: EnviousMeet's own Cohere copy, another `MeetingCohereEngine` instance built once by
    // the bootstrapper: the same reasoning.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "transcribe",
      text: "try await meetingCohereEngine.transcribe(samples: samples, language: language)",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "unload",
      text: "ownUnload: { [meetingCohereEngine] in await meetingCohereEngine.unload() },",
      classification: .structurallySafe),
    // `meetingDecode`: the meeting's Whisper decode, on the meeting's own handle or, when
    // dictation runs Whisper, on dictation's loaded handle at PREVIEW priority with no
    // `EngineLease`. The executor keeps the handle alive under it (an unload asks the run to
    // abort, drains it, then frees, and the job retries the `MeetingEngineYield` that run
    // throws), but nothing excludes recovery's engine claim for the decode's full duration,
    // so on the shared handle it carries dictation's own decode tag, never a stronger one.
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingWhisperEngine.swift", matcher: "transcribe",
      text: "run = try await driver.transcribe(",
      classification: .knownGap(
        issue: 1749,
        reason:
          "a meeting decode on dictation's shared Whisper handle holds no lease, so recovery can claim the engine while it runs"
      )),
    // #5414 `MeetingCohereEngine`: one Cohere size loaded for a file or a meeting, on this actor's own driver
    // handle, never dictation's `TranscribeCppCohereBackend` or recovery's engine
    // (structurallySafe (c): a different engine instance).
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingCohereEngine.swift", matcher: "unload",
      text: "if loaded != nil { await unload() }",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingCohereEngine.swift", matcher: "unload",
      text: "await driver.unload(handle)",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingCohereEngine.swift", matcher: "unload",
      text: "await driver.unload(handle)",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingCohereEngine.swift", matcher: "unload",
      text: "await driver.unload(held.handle)",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingCohereEngine.swift", matcher: "unload",
      text: "await unload()",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingCohereEngine.swift", matcher: "transcribe",
      text: "run = try await driver.transcribe(",
      classification: .structurallySafe),
    // Its `meetingDecode`, also run on dictation's loaded Cohere handle
    // (`TranscribeCppCohereBackend.transcribeForMeeting`): the same gap as Whisper's above.
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingCohereEngine.swift", matcher: "transcribe",
      text: "run = try await driver.transcribe(",
      classification: .knownGap(
        issue: 1749,
        reason:
          "a meeting decode on dictation's shared Cohere handle holds no lease, so recovery can claim the engine while it runs"
      )),
    // #5414 `transcribeFile`: a `MeetingParakeetEngine`'s own backend decoding one file.
    CallSite(
      file: "Sources/EnviousWisprASR/MeetingParakeetEngine.swift", matcher: "transcribe",
      text: "let result = try await transcribe(",
      classification: .structurallySafe),
    // #3972 C13a: the meeting SUMMARY provider set-up (keychain read, Ollama version check,
    // connector choice). An AI Polish text model, not the ASR engine; it holds no adapter and no
    // audio. Matched only by method-name coincidence.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingWiring.swift", matcher: "prepare",
      text: "return await MeetingSummaryProviders.prepare(",
      classification: .unrelatedDomain),
    // #4443: EG-M meeting-summary preparation (a cold summary attempt, no engine mutation).
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingWiring.swift", matcher: "prepare",
      text: "return egm?.prepare() ?? .failure(.notReady)",
      classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingSummaryOwner.swift", matcher: "prepare",
      text:
        "let preparation = await deps.prepare(selection.provider, selection.model, cloudModelList)",
      classification: .unrelatedDomain),
    // #3147 PR2: the History dictation card's text comparison (word alignment and marked-up runs)
    // prepared off the main actor. Pure text work; no engine, adapter or audio. Matched only by
    // method-name coincidence.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/HistoryDictationPresentation.swift", matcher: "prepare",
      text: "prepare(texts)",
      classification: .unrelatedDomain),
    // #3147 PR4B: meeting audio compaction prepares compressed copies of a meeting's recorder
    // files (encode and verify); no speech engine is loaded, switched or mutated.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingCoordinator.swift", matcher: "prepare",
      text:
        "let verified = try await compactor.prepare(ticket: ticket, record: record, folder: folder)",
      classification: .unrelatedDomain),
    // MARK: ActiveEngineOperation — the one door for crash-recovery + the
    // Diagnostics benchmark. Not itself gated. `load` is called from BOTH
    // `RecoverySpoolReplayer` (under `recoveryEngineClaim`) and
    // `BenchmarkSuite.ensureModelLoaded` (under its own
    // `engineMutationScope.withClaim`) — always reached with a claim already
    // held, so `transitivelyCoveredByCaller` rather than `recoveryOwned`.
    // #1749 (found during the Chunk 11 grounding pass): this `load` closure is
    // reached from BOTH `BenchmarkSuite` (safe, its own separate claim) and
    // `RecoverySpoolReplayer` (recovery) — but recovery's claim does not wait
    // for a just-ended ordinary session's unawaited termination cleanup to
    // finish before this call proceeds, so this single physical site carries
    // the less-safe caller's classification rather than a caller-averaged one.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "prepare",
      text: "try await whisperBackend.prepare()",
      classification: .knownGap(
        issue: 1749,
        reason:
          "recovery's claim does not wait for a just-ended ordinary session's unawaited termination cleanup to finish before this call proceeds"
      )),
    // #3546: the door's only Parakeet load, the load closure
    // `ParakeetUpgradeCoordinator.loadPrepared` calls for the load and every reload of the
    // failure plan (Chunk 12 second pass: the former direct `asrManager.loadModel()` for a
    // frozen reload now goes through it too). Same claim, same #1749 gap.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "loadModel",
      text: "load: { try await asrManager.loadModel() })",
      classification: .knownGap(
        issue: 1749,
        reason:
          "recovery's claim does not wait for a just-ended ordinary session's unawaited termination cleanup to finish before this call proceeds"
      )),
    // #2648 — Transcribe a File. All three sites are reached only while
    // `EngineLease` is held by `.fileImport` for the whole run, and recovery's
    // per-item handshake now takes that same claim, so a replay cannot begin
    // underneath one. Full-duration exclusion, which is what (d) means.
    // Routed through `ActiveEngineOperation` since Codex found the direct
    // `asrManager` call reached Parakeet and only Parakeet: with All Languages
    // picked on the Transcription step it threw `ASRManagerNotOwnedError`. The
    // claim covers this exactly as it covered the direct call.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "transcribe",
      // Reshaped to carry the engine's reported language alongside the words:
      // reducing the result to `.text` discarded the better half of the language
      // evidence. Same call, same claim covering it.
      // #2809: widened again to the full `ASRResult` (word timings/coverage for
      // the speaker step) and the intermediate `let result` binding dropped —
      // the closure now returns the call's value directly. Same call site.
      // #2918: bound to `let result` again so the progress observer installed for this
      // call is cleared before the value is returned (and on a throw). Same call site.
      // #3546: carries the run's inference observation as a third argument. Same call,
      // same claim covering it.
      // #5414: the file call, so Cohere returns word times. Same claim covering it.
      text: "let result = try await activeEngine.transcribe(",
      classification: .structurallySafe),
    // #2809: `transcribe` now hands back the full `ASRResult` (word timings and
    // coverage ride alongside the text) rather than a `(text, language)` tuple,
    // so this call site no longer destructures. Same call, same claim covering
    // it — only the local binding shape changed.
    // #2918: the call now hands the engine the run's progress sink as a trailing closure.
    // Same call, same claim covering it.
    // #3546: the sink and the run's inference observation are now both plain arguments.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/FileImportCoordinator.swift", matcher: "transcribe",
      text: "result = try await transcribe(",
      classification: .structurallySafe),
    // #5414: a file whose model is not dictation's runs on its own copy, loaded and unloaded
    // inside the claim this coordinator holds (`runOnCopy`); dictation's engine is never asked.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/FileImportCoordinator.swift", matcher: "transcribe",
      text: "result = try await copy.engines.transcribe(",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/FileImportCoordinator.swift", matcher: "unload",
      text: "await copy.engines.unload()",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/FileImportCoordinator.swift", matcher: "unload",
      text: "await copy.engines.unload()",
      classification: .structurallySafe),
    // Not a call at all: the initializer storing the injected closure. Matched
    // because the scanner reads NAMES, which is the right trade — a scanner that
    // tried to tell a call from an assignment would be the approximation
    // business this inventory's parser rewrite left behind.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/FileImportCoordinator.swift", matcher: "transcribe",
      text: "self.transcribe = transcribe",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/FileImportCoordinator.swift", matcher: "transcribe",
      text: "self.transcribe = transcribe",
      classification: .structurallySafe),
    // #1749: recovery's two concrete transcribe routes, reached only after
    // the `load` calls directly above.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "transcribe",
      text:
        "return try await whisperBackend.transcribe(",
      classification: .knownGap(
        issue: 1749,
        reason:
          "recovery's claim does not wait for a just-ended ordinary session's unawaited termination cleanup to finish before this call proceeds"
      )),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "transcribe",
      text: "return try await asrManager.transcribe(",
      classification: .knownGap(
        issue: 1749,
        reason:
          "recovery's claim does not wait for a just-ended ordinary session's unawaited termination cleanup to finish before this call proceeds"
      )),
    // #1749 — the original site this whole gap was found at: `RecoverySpoolReplayer`'s
    // own call into `activeEngine.transcribe`, one caller of the two
    // `ActiveEngineOperation` transcribe routes directly above.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/RecoverySpoolReplayer.swift", matcher: "transcribe",
      text: "result = try await activeEngine.transcribe(recovered.samples, options, nil)",
      classification: .knownGap(
        issue: 1749,
        reason:
          "recovery's claim does not wait for a just-ended ordinary session's unawaited termination cleanup to finish before this call proceeds"
      )),
    // `hardCancel` is DIFFERENT: its sole production caller
    // (`RecoveryCoordinator.discardActiveRecovery()` -> `resetEngine` closure,
    // `WisprBootstrapper.swift:669`) fires it inside an unawaited, unstructured
    // `Task { ... }` (NOT `Task.detached` — a plain `Task` closure, but the
    // same unawaited-completion hazard applies here). The recovery claim
    // releases via the scan loop's own `defer` as soon as
    // `replayer.replay(...)` returns, with no synchronization against that
    // Task actually finishing — so a Whisper `unload()` here can still be
    // running after the claim (and thus this exact protection) has already
    // been given up. Confirmed real by Codex (Chunk 10 round 1); tracked at
    // #1745, which #1741 does NOT fix (production change, out of this
    // test-only chunk's scope).
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "unload",
      text: "await whisperBackend.unload()",
      classification: .knownGap(
        issue: 1745,
        reason:
          "hardCancel fires in an unawaited Task the recovery claim's release does not wait for"
      )),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift",
      matcher: "cancelInFlightLoad", text: "asrManager.cancelInFlightLoad()",
      classification: .knownGap(
        issue: 1745,
        reason:
          "hardCancel fires in an unawaited Task the recovery claim's release does not wait for"
      )),

    // MARK: BenchmarkSuite — direct call inside its own "benchmarkSuiteStreaming" claim.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/BenchmarkSuite.swift", matcher: "startStreaming",
      text: "try await asrManager.startStreaming(",
      classification: .gated),

    // MARK: WisprBootstrapper — the sole `.switchBackend(to:)` call site
    // (frozen separately by `EngineSwitchOwnershipFreezeTests`). Protected by
    // the older, pre-#1741 `EngineCoordinator.isSwitching` /
    // `RecoveryCoordinator.isEngineSwitching()` bidirectional MainActor
    // check — a genuinely different, already-adequate mutual-exclusion
    // mechanism, never migrated onto `EngineMutationScope`.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "switchBackend",
      text: "await asrManager.switchBackend(to: backend)", classification: .structurallySafe),
    // #3849: the same `performSwitch` closure parks the leaving engine before that switch and unparks
    // it after (`switchEngine`), under the same `isSwitching` protection.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "parkEngine",
      text: "park: { await drivers.driver(for: $0).parkEngine() },",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "unparkEngine",
      text: "unpark: { await drivers.driver(for: $0).unparkEngine() },",
      classification: .structurallySafe),
    // #3546 A3: the `activateParakeetUpgrade` closure's unload of v3. Its only caller is
    // `EngineCoordinator.activateParakeetUpgrade()`, which runs it inside
    // `engineMutationScope.withClaim(site: "parakeetUpgradeActivation")` with
    // `isSwitching` held; `unloadModel()` also re-acquires "asrManagerUnload" itself.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "unloadModel",
      text: "await asrManager.unloadModel()", classification: .transitivelyCoveredByCaller),

    // MARK: ASRManager
    // `switchBackend(to:)`'s internal unload — same structural protection as
    // the call site above (its one and only caller).
    CallSite(
      file: "Sources/EnviousWisprASR/ASRManager.swift", matcher: "unload",
      text: "await activeBackend?.unload()", classification: .structurallySafe),
    // `loadModel()`'s Parakeet-prepare calls — reached via `adapter.warmUp()`,
    // itself reached via gated (`ensureEngineWarm`/`preWarm`) AND
    // structurally-safe (session-scoped `recoverFromASRInterruption`/
    // `retryDecode`/row-22 warmUp) callers alike.
    CallSite(
      file: "Sources/EnviousWisprASR/ASRManager.swift", matcher: "prepare",
      // #3546: the same call, now taking one load request.
      text: "try await parakeet.prepare(selection: selection, progressCallback: progress)",
      classification: .transitivelyCoveredByCaller),
    // #1908: this generic-protocol prepare call now runs against the
    // attempt-scoped `candidate` rather than the stored `self.parakeetBackend`
    // — the fresh-backend-per-attempt refactor renamed the receiver, not the
    // reachability. Same callers, same protection; the stale
    // `self.parakeetBackend.prepare(...)` text entry is removed, not kept
    // alongside this one.
    CallSite(
      file: "Sources/EnviousWisprASR/ASRManager.swift", matcher: "prepare",
      text: "try await candidate.prepare(progressCallback: progress)",
      classification: .transitivelyCoveredByCaller),
    // #1908: `performLoad`'s defer-path cleanup of an attempt that was NEVER
    // published to `self.parakeetBackend` — superseded, cancelled, or a
    // thrown error before publish. Structurally safe by construction: `candidate`
    // has no other referrer anywhere in the app (it is a plain local until
    // publish), so nothing else can be mid-call on it when this fires.
    // #3546: now awaited in place instead of detached, so a fallback load cannot start
    // while the failed candidate still holds a model; the referrer argument is unchanged.
    CallSite(
      file: "Sources/EnviousWisprASR/ASRManager.swift", matcher: "unload",
      text: "await candidate.unload()", classification: .structurallySafe),
    // #1908: `performLoad`'s retire-the-old-backend step, fired immediately
    // after `self.parakeetBackend` is reassigned to the new `candidate` —
    // by that point no NEW caller can reach `retiring` through the manager.
    // Same residual-risk profile this file already accepts for
    // `switchBackend`'s own retire-and-replace unload directly above
    // (`await activeBackend?.unload()`, `.structurallySafe`): an in-flight
    // caller that captured the OLD backend reference synchronously before
    // the swap could still be mid-await on it. Not a new risk introduced by
    // the fresh-backend-per-attempt design — the identical shape as the
    // existing accepted site.
    CallSite(
      file: "Sources/EnviousWisprASR/ASRManager.swift", matcher: "unload",
      text: "Task.detached(priority: .utility) { await retiring.unload() }",
      classification: .structurallySafe),
    // `startStreaming(options:)` — reached via BenchmarkSuite's gated claim
    // AND `ParakeetEngineAdapter.beginSession`'s structurally-safe
    // (session-start / minting-window) call; its own protection is inherited.
    CallSite(
      file: "Sources/EnviousWisprASR/ASRManager.swift", matcher: "startStreaming",
      text: "try await activeBackend.startStreaming(options: options)",
      classification: .transitivelyCoveredByCaller),
    // #1908 round 8: the identical call, same function, same reachability —
    // split into two branches so the Parakeet-concrete path can pass an
    // already-reserved backend generation (see `streamingStartBackendAttempt`'s
    // doc); the branch above stays as the non-Parakeet/test-backend fallback.
    // Same claim inheritance as the entry directly above.
    CallSite(
      file: "Sources/EnviousWisprASR/ASRManager.swift", matcher: "startStreaming",
      text: "try await parakeet.startStreaming(",
      classification: .transitivelyCoveredByCaller),
    // The real unload, directly inside "asrManagerUnload"'s claim closure.
    CallSite(
      file: "Sources/EnviousWisprASR/ASRManager.swift", matcher: "unload",
      text: "await activeBackend.unload()", classification: .gated),
    // #1908: `attemptWedgeRecoveryUnload()`'s deadline-bounded cleanup of the
    // currently-published backend. Its ONE caller,
    // `ParakeetEngineAdapter.recoverFromWedge()`, is itself
    // `.structurallySafe` (session-scoped load-wedge detector only, see the
    // `cancelInFlightLoad` entry for that same method below) — this call is
    // the very next line after that one in the same method, same reachability.
    CallSite(
      file: "Sources/EnviousWisprASR/ASRManager.swift", matcher: "unload",
      text: "await captured.unload()", classification: .transitivelyCoveredByCaller),
    // `enqueueIdleUnload()`: the one queued unload that both the idle Timer and
    // `noteTranscriptionComplete`'s immediate branch now use (#3546 A3, so
    // `cancelIdleTimer()` can stop a task already queued). Safe regardless of when it
    // fires: `unloadModel()`'s OWN body re-acquires "asrManagerUnload" internally on
    // every call, by construction — not because of anything about this call site.
    CallSite(
      file: "Sources/EnviousWisprASR/ASRManager.swift", matcher: "unloadModel",
      text: "await self.unloadModel()", classification: .structurallySafe),

    // MARK: ASRProtocol — the shared `ASRBackend` protocol extension's
    // default `prepare(progressCallback:)`, used by any conformer that does
    // not override it (ParakeetBackend does; TranscribeCppWhisperBackend does not).
    // Its bare, implicit-`self` forward to `prepare()` dispatches
    // polymorphically to whichever concrete backend is live — already
    // covered by that backend's own already-classified `prepare()` entry
    // (e.g. `whisperBackend.prepare()` at `ActiveEngineOperation.swift`,
    // `transitivelyCoveredByCaller`). This forward crosses no new claim
    // boundary of its own.
    CallSite(
      file: "Sources/EnviousWisprASR/ASRProtocol.swift", matcher: "prepare",
      text: "try await prepare()", classification: .transitivelyCoveredByCaller),

    // MARK: ParakeetBackend — FluidAudio's own manager, one layer below
    // ASRManager's `.prepare()`/`.startStreaming()`. Same inherited coverage.
    //
    // #2697: the two bare `prepare()` overloads USED to forward, implicit-`self`,
    // to this file's own `prepare(cacheOnly:modelDirectory:progressCallback:)`,
    // and both forwards were counted here as `transitivelyCoveredByCaller`. They
    // no longer forward: they throw `ParakeetModelDirectoryUnsetError`, because
    // forwarding meant resolving an install directory nobody had chosen. Two
    // rows removed rather than reclassified — the calls are gone, not
    // recategorised.
    CallSite(
      file: "Sources/EnviousWisprASR/ParakeetBackend.swift", matcher: "loadModels",
      text: "try await manager.loadModels(loadedModels)",
      classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprASR/ParakeetBackend.swift", matcher: "loadModels",
      text: "try await manager.loadModels(models)", classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprASR/ParakeetBackend.swift", matcher: "startStreaming",
      text: "try await manager.startStreaming(source: .microphone)",
      classification: .transitivelyCoveredByCaller),
    // #1908 round 8: `startStreaming(options:)`'s own body, now a thin
    // self-reserving forward to `startStreaming(options:generation:)` (added
    // so `ASRManager` can reserve the generation itself and hand it to
    // `cancelInFlightStreamingStart()` — same shape as the `ASRProtocol.swift`
    // `prepare()` forward above). Crosses no new claim boundary of its own.
    CallSite(
      file: "Sources/EnviousWisprASR/ParakeetBackend.swift", matcher: "startStreaming",
      text: "try await startStreaming(",
      classification: .transitivelyCoveredByCaller),

    // MARK: ParakeetBackend — #1654 streaming error identity. Both sites match
    // only because the word `finalize` appears in them; neither touches the
    // engine. The first is the `catch` that renames an already-thrown error
    // before rethrowing it, the second a `switch` arm inside the pure
    // classifier that decides whether a bare vendor error may be named on this
    // leg. Nothing is loaded, unloaded, started or cancelled by either — the
    // engine state at the throw is whatever the vendor left it as.
    CallSite(
      file: "Sources/EnviousWisprASR/ParakeetBackend.swift", matcher: "finalize",
      text: "throw Self.streamingThrowable(for: error, operation: .finalize)",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprASR/ParakeetBackend.swift", matcher: "finalize",
      text: "case .finalize: return error", classification: .structurallySafe),

    // MARK: WordCheckRuntime (#3242) — the learned-word check's Kev model (MLX), not the ASR
    // engine. `unload` releases that model; `warmUp` runs its first question. Matched only by
    // method-name coincidence.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WordCheckRuntime.swift", matcher: "warmUp",
      text: "try await model?.warmUp()", classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WordCheckRuntime.swift", matcher: "unload",
      text: "self.unload(reason: \"idle\")", classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WordCheckRuntime.swift", matcher: "unload",
      text: "if !wanted, activeSelections == 0 { unload(reason: \"not_wanted\") }",
      classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WordCheckRuntime.swift", matcher: "unload",
      text: "unload(reason: \"delivery_\\(state)\")", classification: .unrelatedDomain),

    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WordCheckRuntime.swift", matcher: "unload",
      text: "unload(reason: \"mlx_scoring_failed\")", classification: .unrelatedDomain),

    // MARK: TranscribeCppPreviewRuntime (#3735 chunk 9) — the Universal Live Preview's own
    // whisper-small model on the executor's PREVIEW lane, never the dictation engine: it holds
    // no adapter, never touches `VendorDecodeOccupancy` or the heart's model scope, and the
    // executor preempts it for any heart work. Recovery and Settings mutate the heart engine;
    // nothing here is part of that state, so these are classified, not claimed.
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppPreviewRuntime.swift", matcher: "loadModel",
      text: "self.loadModel = { path in", classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppPreviewRuntime.swift", matcher: "loadModel",
      text: "let load = loadModel", classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppPreviewRuntime.swift", matcher: "transcribe",
      text: "let run = try await driver.transcribe(", classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppPreviewRuntime.swift", matcher: "transcribe",
      // #4254: meeting live words decode one speech slice of the same preview model.
      text: "let result = try await model.transcribe(samples, from, to, language)",
      classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppPreviewRuntime.swift", matcher: "unload",
      text: "await driver.unload(handle)", classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppPreviewRuntime.swift", matcher: "unload",
      text: "Task { await loaded.unload() }", classification: .unrelatedDomain),
    // #3973: a meeting's explicit release frees the same preview model (never the heart's).
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppPreviewRuntime.swift", matcher: "unload",
      text: "await model?.unload()", classification: .unrelatedDomain),
    // #3973: a meeting's live words prepare their own Apple recognizer (one per track) or the
    // meeting's Universal preview runtime, never the dictation engine; one call each.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingLiveWords.swift", matcher: "prepare",
      text: "try await engine.prepare()", classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingLiveWords.swift", matcher: "prepare",
      text: "try await engine.prepare()", classification: .unrelatedDomain),

    // MARK: CaptureVADSignalSource — a different subsystem (voice-activity
    // detection), not the ASR engine. Matched only by method-name coincidence.
    CallSite(
      file: "Sources/EnviousWisprPipeline/CaptureVADSignalSource.swift", matcher: "prepare",
      text: "try await detector.prepare()", classification: .unrelatedDomain),

    // MARK: LLMPolishStep (#3195) — the key-up Apple Intelligence POLISH session, not
    // the ASR engine. `prepare` is the step's `AFMSessionPreparer` closure, which builds
    // and prewarms a FoundationModels session; it holds no adapter, audio or engine.
    // Matched only by name coincidence; classified rather than renamed, as above.
    CallSite(
      file: "Sources/EnviousWisprPipeline/LLMPolishStep.swift", matcher: "prepare",
      text: "let prepared = try? await prepare(expectedDetectedLanguage)",
      classification: .unrelatedDomain),

    // MARK: ScreenNameCheck and CodeNameCheck (#5556): the small word checks of names on screen, not the
    // ASR engine. They hold no adapter and no audio. Matched only by name coincidence; classified, as above.
    CallSite(
      file: "Sources/EnviousWisprPipeline/KernelDictationDriverFactory.swift", matcher: "prepare",
      text: "context.prepareScreenNameCheck = { screenChecks.names?.prepare() }",
      classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprPipeline/KernelDictationDriverFactory.swift", matcher: "prepare",
      text: "context.prepareCodeNameCheck = { screenChecks.codeNames?.prepare() }",
      classification: .unrelatedDomain),

    // MARK: LivePreviewCoordinator (#1988) — Apple's `SpeechAnalyzer`, used for
    // DISPLAY ONLY. Not an ASR engine and not on the transcription path: nothing
    // it produces reaches the clipboard, and it holds no `ASREngineAdapter`.
    // Matched only by method-name coincidence, the same shape as the VAD entry
    // above. Classified rather than renamed on purpose — renaming to sidestep a
    // name-based inventory would remove this code from the inventory's view, and
    // the next reader would have no record that the question was asked.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/LivePreview/LivePreviewCoordinator.swift",
      matcher: "prepare",
      text: "try await fresh.prepare()", classification: .unrelatedDomain),

    // MARK: OverlayDirector (#2377 Phase 5) — the overlay's DISMISSAL CLOCK, not
    // the ASR engine. `PillExpiryClock.prepare` applies an expiry command and
    // hands back the work that must wait for the pill to be on screen; it holds
    // a timer and a dwell window and touches no engine, no adapter and no audio.
    // Matched only by method-name coincidence, the same shape as the VAD and
    // Live Preview entries above.
    //
    // Classified rather than renamed, following the reasoning recorded at the
    // LivePreviewCoordinator entry: renaming to sidestep a name-based inventory
    // removes the code from the inventory's view and leaves no record that the
    // question was asked.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/Overlay/OverlayDirector.swift",
      matcher: "prepare",
      text: "armExpiry = expiryClock.prepare(plan.expiryCommand, onExpiry: onExpiry)",
      classification: .unrelatedDomain),
    // #4675: the Pending entry, applied only after the host accepted the Undo morph.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/Overlay/OverlayDirector.swift",
      matcher: "prepare",
      text: "self.expiryClock.prepare(",
      classification: .unrelatedDomain),

    // MARK: ObservedCorrectionWatcher (#996 chunk 5e) — learn-from-edits
    // CANDIDATE ORDERING, not the ASR engine. `CorrectionCandidateFilter.prepare`
    // is a pure static function over already-filtered edit runs: it orders them
    // (capitalised-first), caps at four and assigns judge request ids. It holds
    // no engine, no adapter and no audio, and runs after the paste has
    // completed. Matched only by method-name coincidence, the same shape as
    // the VAD, Live Preview and OverlayDirector entries above; classified
    // rather than renamed for the reason recorded at LivePreviewCoordinator.
    // Two sites since PR #3054 round 6: `windowGroups` orders the remaining
    // runs to find each window's anchor, and `judgeBurst` prepares each group
    // for its request. Both are the same candidate ordering, neither an engine.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ObservedCorrectionWatcher.swift",
      matcher: "prepare",
      text: "let ordered = CorrectionCandidateFilter.prepare(remaining)",
      classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ObservedCorrectionWatcher.swift",
      matcher: "prepare",
      text: "let prepared = CorrectionCandidateFilter.prepare(group)",
      classification: .unrelatedDomain),

    // MARK: PasteCascadeExecutor (#3106) — the paste ARRIVAL SESSION, not the ASR engine.
    // `PasteArrivalCapture.prepare` reads the destination field through accessibility and arms an
    // observer immediately before a key paste; it holds no engine, no adapter and no audio, and
    // runs after transcription has finished. Matched only by method-name coincidence, the same
    // shape as the VAD, Live Preview, OverlayDirector and candidate-ordering entries above;
    // classified rather than renamed for the reason recorded at LivePreviewCoordinator.
    CallSite(
      file: "Sources/EnviousWisprPipeline/PasteCascadeExecutor.swift",
      matcher: "prepare",
      text: "PasteArrivalCapture.prepare(",
      classification: .unrelatedDomain),

    // MARK: KernelDictationDriver
    // The SESSIONLESS load-wedge guard's fire path. `SessionlessLoadWedgeGuard`
    // is armed immediately before, and disarmed immediately after,
    // `ensureEngineWarm`'s own "ensureEngineWarm" claim — both transitions
    // are synchronous MainActor steps with no intervening `await`, so the
    // guard's live window never outlives the claim in any observable way.
    // (The Phase-3-era "row 2" breadcrumb at this claim's own comment block
    // confirms this exact site was accounted for in the original plan, not
    // an oversight.)
    CallSite(
      file: "Sources/EnviousWisprPipeline/KernelDictationDriver.swift", matcher: "recoverFromWedge",
      text: "await self.adapter.recoverFromWedge()", classification: .gated),
    // Direct call inside "ensureEngineWarm"'s own claim closure. #3546: passes its own
    // model receipt; same call.
    CallSite(
      file: "Sources/EnviousWisprPipeline/KernelDictationDriver.swift", matcher: "warmUp",
      text: "try await adapter.warmUp(modelReceipt: modelReceipt)", classification: .gated),

    // MARK: ParakeetEngineAdapter
    // `recoverFromASRInterruption()`'s own recursive warm-up — that function
    // has exactly one caller (`RecordingSessionKernel`'s mid-`.delivering`
    // ASR-interruption salvage), itself session-scoped.
    CallSite(
      file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift", matcher: "warmUp",
      text: "try await self.warmUp(modelReceipt: nil)", classification: .structurallySafe),
    // `retryDecode()`'s own repair-before-retry re-warm — a bare, implicit-
    // `self` call inside the SAME session-scoped `retryDecode` whose external
    // call site is already `structurallySafe` below (`RecordingSessionKernel`
    // reaches it only mid-`.delivering`). Inherits that same guarantee.
    CallSite(
      file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift", matcher: "warmUp",
      text: "try await warmUp(modelReceipt: nil)", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift",
      matcher: "cancelInFlightLoad", text: "self.asrManager.cancelInFlightLoad()",
      classification: .structurallySafe),
    // `warmUp()`'s load closure — #3546: the primary load and every reload
    // of the failure plan run through `ParakeetUpgradeCoordinator.loadPrepared`,
    // which calls this one closure. Reached only via `warmUp()`, itself both
    // gated- and structurally-safe-reachable.
    CallSite(
      file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift", matcher: "loadModel",
      text: "try await self.asrManager.loadModel()",
      classification: .transitivelyCoveredByCaller),
    // #1908 round 11: a deadline can outlive `beginSession()`'s own minting
    // window (a caller-abandoned attempt's vendor call keeps running in the
    // background). `ASRManager` now holds start admission until the attempt
    // actually unwinds, not just until its deadline fires, so a later start
    // is refused outright rather than racing this one.
    CallSite(
      file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift", matcher: "startStreaming",
      text: "try await asrManager.startStreaming(",
      classification: .structurallySafe),
    // `cancel()`'s in-flight-load release — its dominant caller is genuine
    // session termination (structurally safe); its one sessionless caller
    // (`cancelSessionlessWarmup()`, the onboarding-install Cancel) performs a
    // synchronous, generation-scoped flag reset that touches no state
    // recovery's OWN load/session generation reads, and `EngineRecoveryGate`
    // explicitly tolerates non-recovery mutations overlapping each other.
    CallSite(
      file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift",
      matcher: "cancelInFlightLoad", text: "asrManager.cancelInFlightLoad()",
      classification: .structurallySafe),
    // #5626: `cancelSessionlessWarmup()`'s own release, for a load the app had freed.
    CallSite(
      file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift",
      matcher: "cancelInFlightLoad", text: "asrManager.cancelInFlightLoad()",
      classification: .structurallySafe),
    // #5626: `abandonStuckLoad()`, called only by a take's own load limit.
    CallSite(
      file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift",
      matcher: "recoverFromWedge", text: "await recoverFromWedge()",
      classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift",
      matcher: "abandonStuckLoad", text: "await adapter.abandonStuckLoad()",
      classification: .structurallySafe),
    // `recoverFromWedge()`'s release — called only by the kernel's
    // SESSION-scoped load-wedge detector.
    CallSite(
      file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift",
      matcher: "cancelInFlightLoad", text: "asrManager.cancelInFlightLoad()",
      classification: .structurallySafe),
    // #1908: `recoverFromWedge()`'s follow-up deadline-bounded unload
    // attempt, added the line immediately after the `cancelInFlightLoad()`
    // entry directly above — same method, same SESSION-scoped-only
    // reachability, same protection.
    CallSite(
      file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift",
      matcher: "attemptWedgeRecoveryUnload", text: "await asrManager.attemptWedgeRecoveryUnload()",
      classification: .structurallySafe),
    // #1908: `retryDecode()`'s stale-readiness-mirror repair-before-retry
    // release used to live here — deleted along with the `XPCASRTransportError`
    // branch that gated it (round-trip staleness that can only happen across
    // an XPC boundary; the in-process manager's `isModelLoaded` never goes
    // stale independently of a real connection object, so there was nothing
    // left for this call to correct).

    // MARK: RecordingSessionKernel — every site below fires only from within
    // an active recording session (`.arming`/`.delivering`), which
    // structurally precludes a recovery claim from existing.
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift",
      matcher: "recoverFromASRInterruption",
      text: "let recovery = await adapter.recoverFromASRInterruption()",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift", matcher: "retryDecode",
      // #1946 chunk 2 re-spelled the operation closure so it can stamp the
      // decode's own return time. Same call, same session-scoped safety.
      text: "await adapter.retryDecode(inputSamples: retryInput)",
      classification: .structurallySafe),
    // Row 22 — "confirmed already safe, no code change" per this file's own
    // doc comment at the site.
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift", matcher: "warmUp",
      text: "try await adapter.warmUp(modelReceipt: modelReceipt)",
      classification: .structurallySafe),
    // The kernel's own session-entry dispatch to its PRIVATE `warmUp(_ sid:)`
    // (row 22 above) — a bare, implicit-`self` call to a same-instance
    // method, not a new engine touch of its own. The real engine mutation
    // happens one level deeper, inside that private method's body, via the
    // `adapter.warmUp()` member-access call already counted (both entries
    // immediately above and below this one).
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift", matcher: "warmUp",
      text: "let warmResult = await warmUp(sid, modelReceipt: modelReceipt)",
      classification: .transitivelyCoveredByCaller),
    // #5622: the load beside a live take calls the same private method, twice at most. Each
    // call starts while the session is current. A load still running after Cancel only joins
    // the backend's single-flight `prepare()`.
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift", matcher: "warmUp",
      text: "var result = await self.warmUp(sid, modelReceipt: receipt)",
      classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift", matcher: "warmUp",
      text: "result = await self.warmUp(sid, modelReceipt: receipt)",
      classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift",
      matcher: "recoverFromWedge",
      text: "await adapter.recoverFromWedge()", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift",
      matcher: "recoverFromWedge",
      text: "await adapter.recoverFromWedge()", classification: .structurallySafe),
    // `preWarm()`'s best-effort cache-only pre-load, BEFORE the "preWarm"
    // claim starts. Performs no actual engine mutation for either engine
    // today (WhisperKit: a pure readiness read; Parakeet: the protocol's
    // no-op default) — cannot conflict with recovery regardless of timing.
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift",
      matcher: "warmUpFromCache", text: "try? await adapter.warmUpFromCache()",
      classification: .structurallySafe),
    // Direct call inside "preWarm"'s own claim closure.
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift", matcher: "warmUp",
      text: "try await adapter.warmUp(modelReceipt: nil)", classification: .gated),

    // MARK: WhisperEngineAdapter
    // `recoverFromWedge()`'s deadline-bounded unload — this file's own doc
    // comment marks it "§3.2, structurally-safe row": called only by the
    // kernel's wedge detectors, which fire only within an active session.
    CallSite(
      file: "Sources/EnviousWisprPipeline/WhisperEngineAdapter.swift", matcher: "unload",
      text: "await captured.unload()", classification: .structurallySafe),
    // `unloadModel()`'s unload — reached ONLY via the user-facing Remove
    // command (`WhisperSetupService.removeModel()` -> `removeModelAction`
    // -> #4578 `SpeechModelLibrary.removeWhisperModel()` -> `WhisperRemovalHook.unloadForRemoval`
    // closure -> `KernelDictationDriver.unloadEngine()` -> here; #3849 renamed both functions),
    // which is entirely inside `removeModel()`'s own "whisperKitRemove"
    // claim closure (verified end-to-end; this is NOT the same as the two
    // `whisperKitIdleUnload` sites below, which are direct claim-closure
    // calls rather than several layers of indirection into one).
    CallSite(
      file: "Sources/EnviousWisprPipeline/WhisperEngineAdapter.swift", matcher: "unload",
      text: "await backend.unload()", classification: .transitivelyCoveredByCaller),
    // Direct calls inside the two "whisperKitIdleUnload" claim closures
    // (`.immediately` and the timed-interval branch).
    CallSite(
      file: "Sources/EnviousWisprPipeline/WhisperEngineAdapter.swift", matcher: "unload",
      text: "await backend.unload()", classification: .gated),
    CallSite(
      file: "Sources/EnviousWisprPipeline/WhisperEngineAdapter.swift", matcher: "unload",
      text: "await backend.unload()", classification: .gated),
    // #3849: `parkEngine()`'s park and `unparkEngine()`'s unpark — reached ONLY via the
    // engine switch (`WisprBootstrapper.switchEngine` -> `KernelDictationDriver` -> here),
    // whose `isSwitching` protection is the `WisprBootstrapper` rows below.
    CallSite(
      file: "Sources/EnviousWisprPipeline/WhisperEngineAdapter.swift", matcher: "park",
      text: "let receipt = await backend.park()", classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprPipeline/WhisperEngineAdapter.swift", matcher: "unpark",
      text: "await backend.unpark()", classification: .transitivelyCoveredByCaller),
    // `warmUp()`'s own prepare call — reached via the same gated- and
    // structurally-safe-mixed callers as `ParakeetEngineAdapter.warmUp()`.
    CallSite(
      file: "Sources/EnviousWisprPipeline/WhisperEngineAdapter.swift", matcher: "prepare",
      text: "let task = Task<Void, Error> { try await captured.prepare() }",
      classification: .transitivelyCoveredByCaller),
    // `startStreamingSession`'s vend — reached only at a session's own start
    // (same window `ParakeetEngineAdapter.beginSession`'s streaming-start
    // entry above covers), a `WhisperBackendDriving` requirement.
    CallSite(
      file: "Sources/EnviousWisprPipeline/WhisperEngineAdapter.swift",
      matcher: "makeStreamingSession",
      text: "let session = await backend.makeStreamingSession(",
      classification: .structurallySafe),
    // Language-ID observation inside the adapter's own finalize/decode flow —
    // session-scoped, an `ASREngineLanguageIdentifying`-adjacent read that
    // runs a real inference but never mutates persistent engine state.
    CallSite(
      file: "Sources/EnviousWisprPipeline/WhisperEngineAdapter.swift", matcher: "observeLID",
      text: "await backendForObserver.observeLID(", classification: .structurallySafe),
    // The adapter's own flush into its incremental streaming session's
    // `WhisperIncrementalSession.finalize` — session-scoped (`streamingSession`
    // is non-nil only during an active streaming session).
    CallSite(
      file: "Sources/EnviousWisprPipeline/WhisperEngineAdapter.swift", matcher: "finalize",
      text: "let result = await live.finalize(finalSamples: [], speechSegments: [])",
      classification: .structurallySafe),
    // #1749 — the Whisper batch transcribe inside `finalize()`, one of the
    // "ordinary-session operations that can remain in flight" Codex's
    // grounded review traced: not guaranteed to stop when the session's own
    // unawaited cancellation races recovery's gate opening.
    CallSite(
      file: "Sources/EnviousWisprPipeline/WhisperEngineAdapter.swift", matcher: "transcribe",
      text: "return try await backend.transcribe(",
      classification: .knownGap(
        issue: 1749,
        reason:
          "an in-flight batch transcribe is not guaranteed to stop before recovery's gate opens"
      )),

    // MARK: ASRManager — new Chunk 11 XPC-mirrored operations. Same inherited-
    // safety reasoning as the file's existing `prepare`/`startStreaming`
    // entries: these are `ASRManager`'s own forwarding implementations,
    // reached by both safe (gated/session-scoped) and, transitively, the
    // #1749-affected recovery path — the #1749 tag lives at the specific
    // `ActiveEngineOperation`/adapter-level call sites Codex's grounded
    // review named, not cascaded through every deeper forwarding layer.
    CallSite(
      file: "Sources/EnviousWisprASR/ASRManager.swift", matcher: "transcribe",
      text:
        "return try await activeBackend.transcribe(",
      classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprASR/ASRManager.swift", matcher: "feedAudio",
      text: "try await activeBackend.feedAudio(buffer)",
      classification: .transitivelyCoveredByCaller),
    // `startStreaming`'s pre-start drain, and `finalizeStreaming`'s own
    // post-finalize path — both reached via the same mixed caller set.
    CallSite(
      file: "Sources/EnviousWisprASR/ASRManager.swift", matcher: "cancelStreaming",
      text: "await activeBackend.cancelStreaming()", classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprASR/ASRManager.swift", matcher: "cancelStreaming",
      text: "await activeBackend.cancelStreaming()", classification: .transitivelyCoveredByCaller),
    // #1908 round 5 added, round 7 removed: `startStreaming()`'s own
    // generation-mismatch branch and `cancelInFlightStreamingStart()` both
    // used to reach into the backend here too. Round 7 found that reaching
    // into `activeBackend.cancelStreaming()` from an ABANDONED attempt's
    // cleanup can cancel a NEWER session's already-published stream instead
    // — `cancelStreaming()` cancels whichever stream is CURRENT, with no way
    // to tell "the one this abandoned attempt made" from "the one a session
    // that started right after made". Both cleanups now touch only this
    // manager's own local state; the abandoned backend-level publish (if any)
    // is reclaimed the next time anything calls `startStreaming()` (its own
    // unconditional pre-start clear) or `unloadModel()` — both already
    // correct to be unconditional, since at those points replacing/
    // discarding whatever is current IS the intent.
    CallSite(
      file: "Sources/EnviousWisprASR/ASRManager.swift", matcher: "finalizeStreaming",
      text: "try await activeBackend.finalizeStreaming()",
      classification: .transitivelyCoveredByCaller),

    // MARK: ParakeetBackend — new Chunk 11 entry, same inherited coverage as
    // the file's existing `prepare`/`loadModels`/`startStreaming` entries:
    // the concrete `ASRBackend.transcribe` implementation, forwarding to
    // FluidAudio's own manager.
    // #1678 wrapped this call to pass `language:`, which changed the matched
    // TEXT without changing the site: same call, same caller, same coverage.
    // The argument is a decode-time hint (script filter + blocklist gating),
    // not a mutation of shared engine state, so the classification is unchanged.
    CallSite(
      file: "Sources/EnviousWisprASR/ParakeetBackend.swift", matcher: "transcribe",
      text: "let fluidResult = try await manager.transcribe(",
      classification: .transitivelyCoveredByCaller),

    // MARK: TranscribeCppWhisperBackend (#3735 Chunk 4/6)
    // `LiveWhisperExecutorDriver`: thin forwarders to `TranscribeCppExecutor.shared`; each is
    // reached only through the backend's own methods below, so its safety is that caller's.
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppWhisperBackend.swift", matcher: "transcribe",
      text: "try await executor.transcribe(",
      classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppWhisperBackend.swift", matcher: "unload",
      text: "await executor.unload(handle)",
      classification: .transitivelyCoveredByCaller),
    // `performWarmup`'s silent decode: part of `prepare()`'s load chain, as the retired WhisperKit backend's was.
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppWhisperBackend.swift", matcher: "transcribe",
      text: "_ = try await driver.transcribe(",
      classification: .transitivelyCoveredByCaller),
    // #3735 chunk 8: `decodeForRollingSession`, the rolling session's loop and flush decode,
    // the transcribe.cpp counterpart of the retired WhisperKit streaming session's incremental decodes:
    // the same #1749 tag, never a stronger one.
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppWhisperBackend.swift", matcher: "transcribe",
      text: "let run = try await driver.transcribe(",
      classification: .knownGap(
        issue: 1749,
        reason:
          "an in-flight incremental decode is not guaranteed to stop before recovery's gate opens"
      )),
    // The `ASRBackend.transcribe` decode: the same callers as the retired WhisperKit backend's (adapter and
    // `ActiveEngineOperation`), so the same #1749 tag, never a stronger one.
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppWhisperBackend.swift", matcher: "transcribe",
      text: "run = try await driver.transcribe(",
      classification: .knownGap(
        issue: 1749,
        reason:
          "every currently-known caller of this method is itself part of the #1749 race window"
      )),
    // `release(_:)`: frees one model handle; reached only from `unload()` and from a load or
    // warm-up that lost to a newer generation, whose callers own the safety.
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppWhisperBackend.swift", matcher: "unload",
      text: "await driver.unload(handle)",
      classification: .transitivelyCoveredByCaller),
    // `pressureTeardown()`'s unload is not lexically inside a claim. Its one caller chain:
    // `handleMemoryPressure()` -> `servicePressure()` -> the installed `authorizeUnload`, which
    // is the adapter's `memoryPressureAuthorizer()`; that runs the teardown closure inside its
    // `engineMutationScope.withClaim(site: "whisperMemoryPressureUnload")` closure, after the
    // session re-check, and holds the claim until it returns.
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppWhisperBackend.swift", matcher: "unload",
      text: "await unload()", classification: .transitivelyCoveredByCaller),

    // MARK: RecordingSessionKernel — Chunk 11 additions, same session-scoped
    // reasoning as this file's existing entries for this type.
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift", matcher: "acceptAudio",
      text: "self.adapter.acceptAudio(handoff)", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift", matcher: "beginSession",
      text: "try await adapter.beginSession(", classification: .structurallySafe),
    // The real adapter-facing finalize call.
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift", matcher: "finalize",
      text: "await adapter.finalize(batchSamples: batchSamples)",
      classification: .structurallySafe),
    // The kernel's own private `finalize(sid:batchSamples:)` called
    // recursively during ASR-interruption salvage and the empty-result retry
    // ladder — bare, implicit-`self` calls to an already-counted deeper
    // engine touch, same pattern as the file's existing `warmUp(sid)` entry.
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift", matcher: "finalize",
      text: "let outcome = await finalize(sid, batchSamples: asrSamples)",
      classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift", matcher: "finalize",
      text: "let retry = await finalize(sid, batchSamples: Array(samples[trim...]))",
      classification: .transitivelyCoveredByCaller),

    // #628 snippet finalization. The matcher catches the NAME `finalize`, and these two are
    // not engine touches at all: `SnippetFinalizer` is a pure in-process substitution over the
    // context, reaching no adapter, no XPC and no model. Both live and recovery must carry one,
    // and their presence in this table is what makes a THIRD copy — or a missing one — visible.
    CallSite(
      file: "Sources/EnviousWisprPipeline/KernelFinalizationWiring.swift", matcher: "finalize",
      text: "SnippetFinalizer.finalize(&ctx)",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprPipeline/RecoveryTextProcessor.swift", matcher: "finalize",
      text: "SnippetFinalizer.finalize(&context)",
      classification: .structurallySafe),

    // MARK: ParakeetEngineAdapter — Chunk 11 additions.
    // Streaming-feed dispatch, guarded by session/terminal checks on the
    // `@MainActor` hop — session-scoped, same as this file's existing
    // `beginSession`/`startStreaming` entries for this type.
    CallSite(
      file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift", matcher: "feedAudio",
      text: "try await self.asrManager.feedAudio(pcmBuffer)", classification: .structurallySafe),
    // #1749 — the batch-rescue transcribe inside `finalize`/`retryDecode`,
    // reached during normal decode; one of the "ordinary-session operations
    // that can remain in flight" per Codex's grounded review.
    CallSite(
      file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift", matcher: "transcribe",
      text: "let result = try await asrManager.transcribe(",
      classification: .knownGap(
        issue: 1749,
        reason:
          "an in-flight batch transcribe is not guaranteed to stop before recovery's gate opens"
      )),
    CallSite(
      file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift", matcher: "transcribe",
      text: "let result = try await asrManager.transcribe(",
      classification: .knownGap(
        issue: 1749,
        reason:
          "an in-flight batch transcribe is not guaranteed to stop before recovery's gate opens"
      )),
    // #1749 — `discardSession()`'s `cancelStreaming` forward, the same
    // fire-and-forget chain `detachedAdapterCancel()` triggers.
    CallSite(
      file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift", matcher: "cancelStreaming",
      text: "await asrManager.cancelStreaming()",
      classification: .knownGap(
        issue: 1749,
        reason: "fire-and-forget cancel forward, part of the #1749 chain"
      )),
    // #1749 — `finalizeStreaming` reached when cancellation lands mid-finalize
    // (the `catch` path's own await, still able to overlap recovery).
    CallSite(
      file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift",
      matcher: "finalizeStreaming",
      text: "let result = try await asrManager.finalizeStreaming()",
      classification: .knownGap(
        issue: 1749,
        reason:
          "finalizeStreaming reached when cancellation lands mid-finalize is not guaranteed to stop before recovery's gate opens"
      )),

    // MARK: BenchmarkSuite — Chunk 11 additions, all directly inside this
    // file's own "benchmarkSuiteBatch"/"benchmarkSuiteStreaming" claims
    // (same claims the file's existing `startStreaming` entry already uses).
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/BenchmarkSuite.swift", matcher: "transcribe",
      text: "_ = try? await activeEngine.transcribe(samples, .default, nil)", classification: .gated
    ),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/BenchmarkSuite.swift", matcher: "transcribe",
      text: "let batchResult = try? await activeEngine.transcribe(testSamples, .default, nil)",
      classification: .gated),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/BenchmarkSuite.swift", matcher: "feedAudio",
      text: "try await asrManager.feedAudio(buffer)", classification: .gated),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/BenchmarkSuite.swift", matcher: "finalizeStreaming",
      text: "let streamResult = try await asrManager.finalizeStreaming()", classification: .gated),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/BenchmarkSuite.swift", matcher: "cancelStreaming",
      text: "await asrManager.cancelStreaming()", classification: .gated),

    // MARK: CohereEngineAdapter (#5414) — the same shapes as the Whisper rows above.
    // `recoverFromWedge()`'s deadline-bounded unload: called only by the kernel's wedge
    // detectors, inside a live session.
    CallSite(
      file: "Sources/EnviousWisprPipeline/CohereEngineAdapter.swift", matcher: "unload",
      text: "await captured.unload()", classification: .structurallySafe),
    // `unloadModel()`'s unload: reached only through the driver's Remove forward
    // (`KernelDictationDriver.unloadEngine()`), whose caller holds the Remove claim.
    CallSite(
      file: "Sources/EnviousWisprPipeline/CohereEngineAdapter.swift", matcher: "unload",
      text: "await backend.unload()", classification: .transitivelyCoveredByCaller),
    // Inside the "cohereIdleUnload" claim closure.
    CallSite(
      file: "Sources/EnviousWisprPipeline/CohereEngineAdapter.swift", matcher: "unload",
      text: "await backend.unload()", classification: .gated),
    // `parkEngine()`/`unparkEngine()`: reached only via the engine switch's driver forwards.
    CallSite(
      file: "Sources/EnviousWisprPipeline/CohereEngineAdapter.swift", matcher: "park",
      text: "let receipt = await backend.park()", classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprPipeline/CohereEngineAdapter.swift", matcher: "unpark",
      text: "await backend.unpark()", classification: .transitivelyCoveredByCaller),
    // `warmUp()`'s prepare, reached via the same callers as the Whisper adapter's.
    CallSite(
      file: "Sources/EnviousWisprPipeline/CohereEngineAdapter.swift", matcher: "prepare",
      text: "let task = Task<Void, Error> { try await captured.prepare() }",
      classification: .transitivelyCoveredByCaller),
    // The batch decode inside `finalize()`/`retryDecode()`: the same #1749 class as Whisper's.
    CallSite(
      file: "Sources/EnviousWisprPipeline/CohereEngineAdapter.swift", matcher: "transcribe",
      text: "return try await backend.transcribe(",
      classification: .knownGap(
        issue: 1749,
        reason:
          "an in-flight batch transcribe is not guaranteed to stop before recovery's gate opens"
      )),

    // MARK: Cohere behind the recovery and import door, its backend, switch and Remove (#5414)
    // The door's three Cohere routes sit beside Whisper's and share their callers, so they
    // carry the same tags, never stronger ones.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "prepare",
      text: "try await cohereBackend.prepare()",
      classification: .knownGap(
        issue: 1749,
        reason:
          "recovery's claim does not wait for a just-ended ordinary session's unawaited termination cleanup to finish before this call proceeds"
      )),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "transcribe",
      text: "return try await cohereBackend.transcribe(",
      classification: .knownGap(
        issue: 1749,
        reason:
          "recovery's claim does not wait for a just-ended ordinary session's unawaited termination cleanup to finish before this call proceeds"
      )),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "unload",
      text: "await cohereBackend.unload()",
      classification: .knownGap(
        issue: 1745,
        reason:
          "hardCancel fires in an unawaited Task the recovery claim's release does not wait for"
      )),
    // The live executor driver: each forward is reached only through the backend's own methods.
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppCohereBackend.swift", matcher: "transcribe",
      text: "try await executor.transcribe(",
      classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppCohereBackend.swift", matcher: "unload",
      text: "await executor.unload(handle)",
      classification: .transitivelyCoveredByCaller),
    // The warm-up's silent decode, part of `prepare()`'s load chain.
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppCohereBackend.swift", matcher: "transcribe",
      text: "_ = try await driver.transcribe(",
      classification: .transitivelyCoveredByCaller),
    // The backend's one batch decode: the adapter's and the door's, the same class as Whisper's.
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppCohereBackend.swift", matcher: "transcribe",
      text: "run = try await driver.transcribe(",
      classification: .knownGap(
        issue: 1749,
        reason:
          "every currently-known caller of this method is itself part of the #1749 race window"
      )),
    // Frees one model handle; its callers (`unload()`, a superseded load) own the safety.
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppCohereBackend.swift", matcher: "unload",
      text: "await driver.unload(handle)",
      classification: .transitivelyCoveredByCaller),
    // The pressure teardown, run by the adapter's authorizer inside its
    // "cohereMemoryPressureUnload" claim closure.
    CallSite(
      file: "Sources/EnviousWisprASR/TranscribeCppCohereBackend.swift", matcher: "unload",
      text: "await unload()",
      classification: .transitivelyCoveredByCaller),
    // `switchEngine`'s park and unpark calls, inside `performSwitch` with `isSwitching` held.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "park",
      text: "if let receipt = await park(leaving.family) {",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "unpark",
      text: "await unpark(.cohere)",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "unpark",
      text: "await unpark(.whisper)",
      classification: .structurallySafe),
    // Cohere Remove: `CohereModels` awaits the unload inside its "cohereRemove" claim closure.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/CohereModels.swift", matcher: "unloadForRemoval",
      text: "await self.unloadForRemoval(model)",
      classification: .gated),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "unloadForRemoval",
      text: "speechModels.cohere.unloadForRemoval = {",
      classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "unloadEngine",
      text: "await driver.unloadEngine()",
      classification: .transitivelyCoveredByCaller),

    // #4528 P2 (plan M70): the new Setup's cancel for the warm-up it requested, bound to the
    // driver captured when that warm-up was requested (`DictationRuntime.onboardingWarmup()`),
    // so it can never reach a newer engine's load; a just-completed load makes it a no-op.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/DictationRuntime/DictationRuntime.swift",
      matcher: "cancelSessionlessWarmup",
      text: "cancel: { await driver.cancelSessionlessWarmup() })",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprPipeline/KernelDictationDriver.swift",
      matcher: "cancelSessionlessWarmup", text: "await cancelling.cancelSessionlessWarmup()",
      classification: .transitivelyCoveredByCaller),

    // MARK: WhisperDeliveryWiring / KernelDictationDriver / WisprBootstrapper —
    // the remaining links in the ALREADY-verified "whisperKitRemove" claim chain
    // this file's existing `WhisperEngineAdapter.swift` `unloadModel` entry
    // documents end-to-end (`WhisperSetupService.removeModel()` -> #3735
    // `SpeechModelLibrary.removeWhisperModel()` (#4578) -> `WhisperRemovalHook.unloadForRemoval`
    // closure -> `KernelDictationDriver.unloadEngine()` -> the
    // already-counted adapter entry). Each is one more layer of that same
    // verified chain, not a new one. (#3735 deleted the retired WhisperKit legacy
    // upgrade coordinator and its `remove()` site.) The Remove seam property keeps
    // its `unloadForRemoval` name through #3849's rename: it names Remove's need.
    CallSite(
      file: "Sources/EnviousWisprPipeline/KernelDictationDriver.swift", matcher: "unloadModel",
      text: "await (adapter as? any ASREngineParking)?.unloadModel()",
      classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "unloadEngine",
      text: "await drivers?.driver(for: .whisper).unloadEngine()",
      classification: .transitivelyCoveredByCaller),
    // #3849: the engine switch's driver forwards, one layer of the switch chain whose
    // protection is the `WisprBootstrapper` rows below.
    CallSite(
      file: "Sources/EnviousWisprPipeline/KernelDictationDriver.swift", matcher: "parkEngine",
      text: "await (adapter as? any ASREngineParking)?.parkEngine()",
      classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprPipeline/KernelDictationDriver.swift", matcher: "unparkEngine",
      text: "await (adapter as? any ASREngineParking)?.unparkEngine()",
      classification: .transitivelyCoveredByCaller),
    // The closure WIRING itself — a property assignment, not a call; safety
    // inherited from wherever it is actually invoked (the same chain above).
    // #4578: the Remove action moved from `WhisperDeliveryWiring` to
    // `SpeechModelLibrary.removeWhisperModel()`, still the `removeModelAction` the
    // "whisperKitRemove" claim closure awaits.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/SpeechModelLibrary.swift",
      matcher: "unloadForRemoval", text: "await whisper.removal.unloadForRemoval()",
      classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "unloadForRemoval",
      text: "whisper.removal.unloadForRemoval = {",
      classification: .transitivelyCoveredByCaller),
    // #4578 C4, Parakeet Remove: `SpeechModelLibrary.removeParakeet()` runs
    // `runParakeetRemoval()` inside `engineMutationScope.withClaim(site: "parakeetRemove")`, after
    // the synchronous refusal (any dictation, inference-slot job, recovery, switch, benchmark or
    // meeting). The library's call, the bootstrapper's closure wiring and that closure's unload of
    // dictation's backend (`asrManager.unloadModel()`, which re-acquires "asrManagerUnload"
    // itself; the Ultra activation's order) all inherit that claim.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/SpeechModelLibrary.swift",
      matcher: "unloadForRemoval", text: "guard await parakeetRemoval.unloadForRemoval() else {",
      classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "unloadForRemoval",
      text: "speechModels.parakeetRemoval.unloadForRemoval = { [weak drivers, asrManager] in",
      classification: .transitivelyCoveredByCaller),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", matcher: "unloadModel",
      text: "await asrManager.unloadModel()", classification: .transitivelyCoveredByCaller),
    // #3147 PR3, Transcribe again with: the chosen model runs on a copy only this job owns
    // (`ImportedEngineCopies`: its own `MeetingParakeetEngine` backend and its own
    // `LiveMeetingWhisperEngine`), never dictation's backend or recovery's engine
    // (structurallySafe (c): a different engine instance), all under the `.fileImport` lease.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ImportedFileTranscriber.swift", matcher: "unload",
      text: "await engines.unload()", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ImportedFileTranscriber.swift", matcher: "unload",
      text: "await engines.unload()", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ImportedFileTranscriber.swift", matcher: "transcribe",
      text: "asr = try await engines.transcribe(",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ImportedFileTranscriber.swift", matcher: "transcribe",
      text: "return try await parakeetEngine.transcribe(",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ImportedFileTranscriber.swift", matcher: "transcribe",
      text: "return try await whisper.transcribe(samples, language, progress, onInferenceEntered)",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ImportedFileTranscriber.swift", matcher: "unload",
      text: "case .parakeet: await parakeetEngine.unload()", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ImportedFileTranscriber.swift", matcher: "unload",
      text: "case .whisper: await whisper.unload()", classification: .structurallySafe),
    // #5414: the Cohere copy, on its own `LiveMeetingCohereEngine`; the second
    // `engine.unload()` below is that engine's.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ImportedFileTranscriber.swift", matcher: "transcribe",
      text: "case .cohere: return try await cohere.transcribe(samples, language, onInferenceEntered)",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ImportedFileTranscriber.swift", matcher: "unload",
      text: "case .cohere: await cohere.unload()",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ImportedFileTranscriber.swift", matcher: "unload",
      text: "unload: { await engine.unload() })",
      classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ImportedFileTranscriber.swift", matcher: "unload",
      text: "unload: { await engine.unload() })", classification: .structurallySafe),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/TranscriptRetranscription.swift", matcher: "transcribe",
      text: "switch await transcriber.transcribe(", classification: .structurallySafe),
    // A Hasher over the row's link fields (the source revision), not a model's.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/ImportedSources.swift", matcher: "finalize",
      text: "return hasher.finalize()", classification: .unrelatedDomain),
    // #4891: History playback AVAudioEngine graph preparation and playback park/session helpers,
    // unrelated to ASR model mutation.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingPlaybackEngineOutput.swift", matcher: "prepare",
      text: "next.prepare(makeGraph, released: { [device] in device.released() }) {",
      classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingPlaybackEngineOutput.swift", matcher: "prepare",
      text: "engine.prepare()", classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingPlaybackEngineOutput.swift", matcher: "prepare",
      text: "engine.prepare()", classification: .unrelatedDomain),
    // #5416: a local helper that loads the start/stop cue into an audio player. No ASR model.
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/DictationRuntime/RecordingSoundCue.swift",
      matcher: "prepare",
      text: "guard let candidate = prepare() else { return }", classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/DictationRuntime/RecordingSoundCue.swift",
      matcher: "prepare",
      text: "let player = bound ?? prepare(),", classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingPlaybackController.swift",
      matcher: "beginSession",
      text: "let receipt = arbiter.beginSession(for: self)", classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingPlaybackController.swift", matcher: "park",
      text: "park(at: .paused)", classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingPlaybackController.swift", matcher: "park",
      text: "park(at: .finished)", classification: .unrelatedDomain),
    CallSite(
      file: "Sources/EnviousWisprAppKit/App/MeetingPlaybackController.swift", matcher: "park",
      text: "park(at: .finished)", classification: .unrelatedDomain),
  ]

  // MARK: Live scan

  /// Council-approved contract pivot (#1741 Chunk 10): a "hit" is any real
  /// code reference to a vocabulary name, not a proof that the reference is
  /// ultimately called. `MemberAccessExprSyntax.declName` IS ITSELF a child
  /// `DeclReferenceExprSyntax` node in the tree (Codex plan-review r1
  /// correction) — so a single hook on `DeclReferenceExprSyntax` catches
  /// both a bare reference (`warmUp`) and a member reference
  /// (`adapter.warmUp`, where `warmUp` is `declName`) with no double
  /// counting and no separate `MemberAccessExprSyntax` hook needed. This
  /// deletes the entire prior callee-resolution machinery (wrapper unwrap,
  /// operator folding, ambiguous-branch detection) — none of it matters when
  /// the question is "is the name referenced" rather than "is this
  /// specifically a call."
  ///
  /// Comments are trivia the parser already excludes from the syntax tree —
  /// this visitor never sees them at all, in any form (line, block, nested).
  /// String literal CONTENT is never parsed as an expression, so vocabulary
  /// text quoted inside a log message is never mistaken for a reference, in
  /// any string form (plain, multi-line, raw, any hash count). A real
  /// reference hidden inside string interpolation — even split across
  /// multiple physical lines — is correctly found too, because SwiftParser
  /// parses an interpolation segment as a REAL, complete expression subtree.
  /// This guarantee is parser-structural and untouched by the contract
  /// pivot.
  private final class CallSiteVisitor: SyntaxVisitor {
    private(set) var hits: [(matcher: String, line: Int, text: String)] = []
    private let converter: SourceLocationConverter
    private let sourceLines: [Substring]

    init(source: String, tree: some SyntaxProtocol) {
      self.converter = SourceLocationConverter(fileName: "", tree: tree)
      self.sourceLines = source.split(separator: "\n", omittingEmptySubsequences: false)
      super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
      // Codex round 1 correction: `.text` preserves backticks, so an escaped
      // reference (`` adapter.`warmUp`() ``) would silently bypass the
      // vocabulary check. `.identifier?.name` is SwiftSyntax's own canonical,
      // backtick-stripped identifier — the general fix, not a backtick
      // special case.
      guard let name = node.baseName.identifier?.name, vocabulary.contains(name) else {
        return .visitChildren
      }
      let line = converter.location(for: node.positionAfterSkippingLeadingTrivia).line
      let text =
        (line - 1) < sourceLines.count
        ? sourceLines[line - 1].trimmingCharacters(in: .whitespaces) : ""
      hits.append((matcher: name, line: line, text: text))
      return .visitChildren
    }
  }

  /// A source file that could not be discovered (directory enumeration
  /// failed), read, or parsed cleanly. Codex plan-review r1 correction: an
  /// unreadable or unparseable file must fail the whole scan, never be
  /// silently treated as clean (the prior `(try? ... ) ?? ""` pattern turned
  /// an unreadable file into a successfully-parsed EMPTY file — invisible to
  /// the inventory, not merely skipped).
  private struct ScanFailedError: Error, CustomStringConvertible {
    let file: String
    let reason: String
    var description: String {
      "Scan failed for \(file): \(reason). Never silently treated as clean."
    }
  }

  /// Shared by the live file scanner and the fixture-based tests below, so a
  /// test proving comment/string handling actually exercises the SAME parser
  /// + visitor path the live scan uses (Codex round 1 P3, still honored:
  /// never a parallel, simpler stand-in).
  ///
  /// `Parser.parse` never throws — it is resilient by design and always
  /// returns SOME tree, using error-recovery nodes for malformed input.
  /// `tree.hasError` is checked explicitly and throws `ScanFailedError`
  /// rather than silently scanning a best-effort recovered tree that could
  /// hide or misplace a reference.
  private static func hits(
    inSource source: String, file: String, preparedTree: SourceFileSyntax? = nil
  ) throws -> [RawHit] {
    let tree = preparedTree ?? CachedSwiftParser.parse(source: source)
    guard !tree.hasError else {
      throw ScanFailedError(file: file, reason: "source did not parse cleanly (tree.hasError)")
    }
    let visitor = CallSiteVisitor(source: source, tree: tree)
    visitor.walk(tree)
    return visitor.hits.map {
      RawHit(file: file, matcher: $0.matcher, text: $0.text, line: $0.line)
    }
  }

  /// Count of vocabulary-name references matching `matcher` in `source` —
  /// used by the fixture tests below.
  private static func hitCount(in source: String, matcher: String) throws -> Int {
    try Self.hits(inSource: source, file: "<fixture>").filter { $0.matcher == matcher }.count
  }

  /// Scans a single directory. Extracted from `scanLiveCallSites()` so a
  /// fixture test can point it at a throwaway temp directory to exercise the
  /// REAL discovery/read/parse failure paths, not a parallel simpler
  /// stand-in.
  private static func scanRoot(at rootURL: URL) throws -> [RawHit] {
    var hits: [RawHit] = []
    var enumerationError: Error?
    // A trailing closure directly in a `guard`/`if` condition is a known
    // Swift parser ambiguity (it can be read as the statement's own body) —
    // passed as an explicit `errorHandler:` argument instead.
    guard
      let enumerator = FileManager.default.enumerator(
        at: rootURL, includingPropertiesForKeys: nil,
        options: [.skipsHiddenFiles, .skipsPackageDescendants],
        errorHandler: { _, error in
          enumerationError = error
          return false
        })
    else {
      // Codex round 1 correction: `FileManager.enumerator` returns an
      // Optional; relying solely on the error-handler closure firing left a
      // theoretical path where a nil enumerator (no callback invoked) would
      // fall through the `while let` below as zero hits — a silent, wrongly
      // "clean" scan rather than a failure. Guarded explicitly here.
      throw ScanFailedError(file: rootURL.path, reason: "could not create a directory enumerator")
    }
    while let url = enumerator.nextObject() as? URL {
      guard url.pathExtension == "swift" else { continue }
      let prepared: CachedSwiftParser.Snapshot
      do {
        prepared = try CachedSwiftParser.snapshot(at: url)
      } catch {
        throw ScanFailedError(file: url.path, reason: "could not be read: \(error)")
      }
      hits.append(
        contentsOf: try Self.hits(
          inSource: prepared.source, file: url.path, preparedTree: prepared.tree))
    }
    if let enumerationError {
      throw ScanFailedError(
        file: rootURL.path, reason: "directory enumeration failed: \(enumerationError)")
    }
    return hits
  }

  private static func scanLiveCallSites() throws -> [RawHit] {
    var hits: [RawHit] = []
    let relativePrefix = RepoRoot.url.path + "/"
    for root in scannedRoots {
      let rootURL = RepoRoot.sourceURL(root)
      let rootHits = try scanRoot(at: rootURL)
      hits.append(
        contentsOf: rootHits.map {
          RawHit(
            file: $0.file.replacingOccurrences(of: relativePrefix, with: ""), matcher: $0.matcher,
            text: $0.text, line: $0.line)
        })
    }
    return hits
  }

  /// The narrow source shapes used by the whole-repo single-authority tests
  /// (5/6/7/8), structurally recognized from Swift tokens rather than text.
  private enum SourceNeedle: Hashable, Sendable {
    case identifier(String)
    case staticMember(type: String, member: String)
  }

  private static func scanSources(_ needle: SourceNeedle, at rootURL: URL) throws -> [String] {
    try scanSources([needle], at: rootURL)[needle, default: []]
  }

  /// URL-taking overload so the live single-authority checks and their
  /// adversarial fixtures exercise the same discovery/read/parse/match path.
  private static func scanSources(
    _ needles: Set<SourceNeedle>, at rootURL: URL
  ) throws -> [SourceNeedle: [String]] {
    var enumerationError: Error?
    guard
      let enumerator = FileManager.default.enumerator(
        at: rootURL, includingPropertiesForKeys: nil,
        options: [.skipsHiddenFiles, .skipsPackageDescendants],
        errorHandler: { _, error in
          enumerationError = error
          return false
        })
    else {
      throw ScanFailedError(file: rootURL.path, reason: "could not create a directory enumerator")
    }
    var hits = Dictionary(uniqueKeysWithValues: needles.map { ($0, [String]()) })
    while let url = enumerator.nextObject() as? URL {
      guard url.pathExtension == "swift" else { continue }
      let relative = url.path.replacingOccurrences(of: RepoRoot.url.path + "/", with: "")
      let prepared: CachedSwiftParser.Snapshot
      do {
        prepared = try CachedSwiftParser.snapshot(at: url)
      } catch {
        throw ScanFailedError(file: url.path, reason: "could not be read: \(error)")
      }
      let tree = prepared.tree
      guard !tree.hasError else {
        throw ScanFailedError(
          file: url.path, reason: "source did not parse cleanly (tree.hasError)")
      }
      let converter = SourceLocationConverter(fileName: url.path, tree: tree)
      let tokens = Array(tree.tokens(viewMode: .sourceAccurate))

      func appendHit(for needle: SourceNeedle, at token: TokenSyntax) {
        let line = converter.location(for: token.positionAfterSkippingLeadingTrivia).line
        hits[needle, default: []].append("\(relative):\(line)")
      }

      for needle in needles {
        switch needle {
        case .identifier(let expected):
          for token in tokens {
            if case .identifier(let name) = token.tokenKind, name == expected {
              appendHit(for: needle, at: token)
            }
          }
        case .staticMember(let expectedType, let expectedMember):
          guard tokens.count >= 3 else { continue }
          for index in 0...(tokens.count - 3) {
            guard
              case .identifier(let typeName) = tokens[index].tokenKind,
              typeName == expectedType,
              tokens[index + 1].tokenKind == .period,
              case .identifier(let memberName) = tokens[index + 2].tokenKind,
              memberName == expectedMember
            else {
              continue
            }
            appendHit(for: needle, at: tokens[index])
          }
        }
      }
    }
    if let enumerationError {
      throw ScanFailedError(
        file: rootURL.path, reason: "directory enumeration failed: \(enumerationError)")
    }
    return hits
  }

  private struct SourceAuthoritySnapshot: Sendable {
    let alwaysAllowedForTesting: [String]
    let engineMutationScopeLive: [String]
    let recoveryEngineClaimLive: [String]
  }

  /// One fail-closed parse of `Sources/`, shared by tests 5/6/7/8. Without
  /// this snapshot those four assertions would independently parse the same
  /// production tree five times.
  private static let sourceAuthoritySnapshot: Result<SourceAuthoritySnapshot, any Error> = Result {
    let alwaysAllowed = SourceNeedle.identifier("alwaysAllowedForTesting")
    let mutationScope = SourceNeedle.staticMember(type: "EngineMutationScope", member: "live")
    let recoveryClaim = SourceNeedle.staticMember(type: "RecoveryEngineClaim", member: "live")
    let hits = try scanSources(
      [alwaysAllowed, mutationScope, recoveryClaim],
      at: RepoRoot.sourceURL("Sources"))
    return SourceAuthoritySnapshot(
      alwaysAllowedForTesting: hits[alwaysAllowed, default: []],
      engineMutationScopeLive: hits[mutationScope, default: []],
      recoveryEngineClaimLive: hits[recoveryClaim, default: []])
  }

  // MARK: 1 — the live scan's raw multiset exactly matches the frozen table

  @Test("live scanner output exactly matches the frozen classified inventory, as a multiset")
  func liveInventoryMatchesFrozenClassification() throws {
    let live = try Self.scanLiveCallSites()
    var liveCounts: [SiteKey: Int] = [:]
    for hit in live { liveCounts[hit.key, default: 0] += 1 }

    var expectedCounts: [SiteKey: Int] = [:]
    for site in Self.expected {
      expectedCounts[
        SiteKey(file: site.file, matcher: site.matcher, text: site.text), default: 0] += 1
    }

    let newOrDuplicated = liveCounts.filter { expectedCounts[$0.key, default: 0] < $0.value }
    let goneOrUndersized = expectedCounts.filter { liveCounts[$0.key, default: 0] < $0.value }

    func describe(_ key: SiteKey, liveHits: [RawHit]) -> String {
      let lines = liveHits.filter { $0.key == key }.map { "\($0.file):\($0.line)" }
      return "  [\(key.file)] matcher=\(key.matcher) text=`\(key.text)` (live at: \(lines))"
    }

    #expect(
      newOrDuplicated.isEmpty,
      """
      Found \(newOrDuplicated.count) live call site(s) not fully accounted for in the frozen
      table (a new call, a moved call, or a duplicate this table under-counts):
      \(newOrDuplicated.keys.map { describe($0, liveHits: live) }.joined(separator: "\n"))
      Classify the new/duplicated site and add it to `expected` in this file.
      """)
    #expect(
      goneOrUndersized.isEmpty,
      """
      Found \(goneOrUndersized.count) frozen entry/entries no longer present in live source
      (a call was deleted, renamed, or this table over-counts):
      \(goneOrUndersized.keys.map { "  [\($0.file)] matcher=\($0.matcher) text=`\($0.text)`" }
        .joined(separator: "\n"))
      Remove the stale entry/entries from `expected` in this file.
      """)
  }

  // MARK: 2 — a call expression is detected while a declaration is not

  @Test("a call expression is detected while a method declaration with the same name is not")
  func adversarialCallSiteVsDeclaration() throws {
    let call = "adapter.warmUp()"
    let decl = "func warmUp() async throws {}"
    #expect(try Self.hitCount(in: call, matcher: "warmUp") == 1)
    #expect(try Self.hitCount(in: decl, matcher: "warmUp") == 0)
  }

  // MARK: 2b — direct/chained calls and stored references (council-approved
  // contract pivot: a reference is a hit regardless of whether, how, or
  // whether-at-all it is ultimately called — see the file-level doc comment
  // above for why this replaces the entire prior callee-resolution axis).

  @Test("a direct call is detected")
  func positiveControlDirectCallIsDetected() throws {
    #expect(try Self.hitCount(in: "adapter.warmUp()", matcher: "warmUp") == 1)
  }

  @Test("a bare call with implicit `self` (no member-access receiver at all) is detected")
  func positiveControlBareImplicitSelfCallIsDetected() throws {
    #expect(try Self.hitCount(in: "Task { await unloadModel() }", matcher: "unloadModel") == 1)
  }

  @Test(
    "switchBackend is matched uniformly regardless of argument label — the prior `to:`-only special case is retired"
  )
  func positiveControlSwitchBackendMatchedUniformly() throws {
    #expect(try Self.hitCount(in: "switchBackend(to: .whisper)", matcher: "switchBackend") == 1)
    #expect(
      try Self.hitCount(in: "switchBackend(from: .whisper)", matcher: "switchBackend") == 1)
  }

  @Test(
    "a member access is counted exactly once — `MemberAccessExprSyntax.declName` IS the same `DeclReferenceExprSyntax` node the generic visitor hook sees, not a second occurrence (Codex plan-review r1 double-count correction)"
  )
  func adversarialMemberAccessCountedOnce() throws {
    #expect(try Self.hitCount(in: "adapter.warmUp()", matcher: "warmUp") == 1)
    #expect(try Self.hitCount(in: "let f = adapter.warmUp", matcher: "warmUp") == 1)
  }

  @Test(
    "a backtick-escaped member reference is still detected — `.text` would preserve the backticks and silently miss this (Codex round 1 correction)"
  )
  func adversarialEscapedMemberReferenceIsDetected() throws {
    #expect(try Self.hitCount(in: "adapter.`warmUp`()", matcher: "warmUp") == 1)
  }

  @Test("a backtick-escaped bare reference is still detected")
  func adversarialEscapedBareReferenceIsDetected() throws {
    #expect(try Self.hitCount(in: "let f = `warmUp`", matcher: "warmUp") == 1)
  }

  // MARK: 2c — conditional compilation: every syntactically represented
  // branch is scanned in one pass, regardless of which flags this test
  // process itself was built with.

  @Test(
    "both branches of an #if/#else are scanned, regardless of which flag is active for this test process"
  )
  func positiveControlConditionalCompilationBothBranchesScanned() throws {
    let source = """
      #if USE_WARMUP
      adapter.warmUp()
      #else
      adapter.prepare()
      #endif
      """
    #expect(try Self.hitCount(in: source, matcher: "warmUp") == 1)
    #expect(try Self.hitCount(in: source, matcher: "prepare") == 1)
  }

  @Test("a postfix #if/#else directly in a member-access chain is scanned on both sides")
  func positiveControlPostfixIfConfigBothSidesScanned() throws {
    // Codex's exact counterexample from the abandoned callee-folding design
    // — a real, intentional, SwiftParser-tested form. Under the reference-
    // only contract this needs no special handling at all: both `.warmUp`
    // and `.prepare` are ordinary member references, found independently.
    let source = """
      adapter
        #if USE_WARMUP
          .warmUp
        #else
          .prepare
        #endif
        ()
      """
    #expect(try Self.hitCount(in: source, matcher: "warmUp") == 1)
    #expect(try Self.hitCount(in: source, matcher: "prepare") == 1)
  }

  // MARK: 2d — conditional and operator expressions: no ambiguity detection
  // needed anymore. Each branch is an independent reference, found and
  // counted on its own; there is nothing left to disambiguate.

  @Test("calling the RESULT of a call is not conflated with the vocabulary name that produced it")
  func adversarialDoubleCallAsCalleeIsNotFabricated() throws {
    // `adapter.warmUp()` (the INNER call) is one real reference; the OUTER
    // call's callee is that inner call's RESULT, containing no name of its
    // own — so the total is exactly 1, proving the inner reference is found
    // once and the outer call adds no phantom second reference.
    #expect(try Self.hitCount(in: "adapter.warmUp()()", matcher: "warmUp") == 1)
  }

  @Test("two distinct vocabulary references on the same line are both counted, independently")
  func positiveControlTwoDistinctReferencesOnOneLineAreBothCounted() throws {
    let source = "adapter.warmUp(); await other.unloadModel()"
    #expect(try Self.hitCount(in: source, matcher: "warmUp") == 1)
    #expect(try Self.hitCount(in: source, matcher: "unloadModel") == 1)
  }

  // MARK: 2e — ownership-related forms (Swift 5.9+ `consume`/`copy`/`borrow`,
  // supported by this project's Swift 6.3.3 toolchain). Plain references
  // under the new contract; no special unwrap logic required.

  // MARK: 2f — fail-closed on discovery/read/parse failure (Codex plan-
  // review r1 correction: the prior `(try? ...) ?? ""` pattern silently
  // turned an unreadable file into a successfully-parsed empty file).

  @Test(
    "malformed source that cannot parse cleanly fails the scan closed, rather than being silently treated as clean"
  )
  func adversarialMalformedSourceFailsClosed() throws {
    let source = "func warmUp( { this is not valid Swift at all !!! ###"
    #expect(throws: ScanFailedError.self) {
      try Self.hits(inSource: source, file: "<fixture>")
    }
  }

  @Test(
    "a directory containing a file that cannot be read fails the scan closed, rather than silently skipping it"
  )
  func adversarialUnreadableFileFailsClosed() throws {
    let tempDir = TestTemporaryDirectory.url.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("Unreadable.swift")
    try "adapter.warmUp()".write(to: fileURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path)
    }
    #expect(throws: ScanFailedError.self) {
      try Self.scanRoot(at: tempDir)
    }
    #expect(throws: ScanFailedError.self) {
      try Self.scanSources(
        .staticMember(type: "EngineMutationScope", member: "live"), at: tempDir)
    }
  }

  @Test(
    "a directory that does not exist fails the scan closed, rather than silently returning zero hits"
  )
  func adversarialNonexistentDirectoryFailsClosed() throws {
    let missingDir = TestTemporaryDirectory.url.appendingPathComponent(
      "does-not-exist-\(UUID().uuidString)")
    #expect(throws: ScanFailedError.self) {
      try Self.scanRoot(at: missingDir)
    }
    #expect(throws: ScanFailedError.self) {
      try Self.scanSources(
        .staticMember(type: "EngineMutationScope", member: "live"), at: missingDir)
    }
  }

  // MARK: 3 — comments and string content are never mistaken for a real call

  @Test("a comment-only mention of a vocabulary call is ignored — line comment")
  func negativeControlLineCommentSkipped() throws {
    let source = """
      // adapter.recoverFromWedge() used to run unconditionally here
      let x = 1
      """
    #expect(try Self.hitCount(in: source, matcher: "recoverFromWedge") == 0)
  }

  @Test("a comment-only mention of a vocabulary call is ignored — block comment")
  func negativeControlBlockCommentSkipped() throws {
    let source = """
      /* adapter.warmUp() was removed from this path */
      let x = 1
      """
    #expect(try Self.hitCount(in: source, matcher: "warmUp") == 0)
  }

  @Test("a comment-only mention of a vocabulary call is ignored — multi-line block comment")
  func negativeControlMultiLineBlockCommentSkipped() throws {
    let source = """
      /*
      adapter.warmUp() used to run here
      */
      let x = 1
      """
    #expect(try Self.hitCount(in: source, matcher: "warmUp") == 0)
  }

  @Test("vocabulary text quoted inside a string literal is not counted as a real call")
  func negativeControlVocabularyInsideStringLiteralNotCounted() throws {
    let source = #"log.info("adapter.warmUp() was skipped this run")"#
    #expect(try Self.hitCount(in: source, matcher: "warmUp") == 0)
  }

  @Test(
    "a genuine call hidden inside string interpolation IS correctly detected (Codex round 4's first counterexample, previously a fail-closed case in the hand-rolled scanner)"
  )
  func positiveControlInterpolatedCallIsDetected() throws {
    let source = #"let result = "\(await adapter.retryDecode(inputSamples: samples))""#
    #expect(try Self.hitCount(in: source, matcher: "retryDecode") == 1)
  }

  @Test(
    "a nested quote inside an interpolation neither hides nor fabricates a hit (Codex round 4's second counterexample)"
  )
  func positiveControlNestedQuoteInInterpolationIsHandledCorrectly() throws {
    // The real call here is `format(...)`, whose argument is a plain string —
    // not a member-access call — so a real parser correctly finds zero
    // `.warmUp(` calls, exactly what a human reading this code would
    // conclude. Under the old hand-rolled scanner, this exact shape could
    // make naive quote-tracking exit the outer string early and misread the
    // inner quoted text as a real `.warmUp(` call.
    let source = ##"let text = "\(format("adapter.warmUp()"))""##
    #expect(try Self.hitCount(in: source, matcher: "warmUp") == 0)
  }

  @Test(
    "multi-line interpolation spanning multiple physical lines is correctly detected (Codex round 5)"
  )
  func positiveControlMultiLineInterpolationIsDetected() throws {
    let source = #"""
      let result = """
      \(
        await adapter.retryDecode(inputSamples: samples)
      )
      """
      """#
    #expect(try Self.hitCount(in: source, matcher: "retryDecode") == 1)
  }

  // MARK: 4 — duplicate identical calls preserve multiplicity

  @Test("duplicate identical calls on separate lines preserve multiplicity")
  func duplicateCallsOnSeparateLinesPreserveMultiplicity() throws {
    let source = """
      await adapter.warmUp()
      await adapter.warmUp()
      """
    #expect(
      try Self.hitCount(in: source, matcher: "warmUp") == 2,
      "two identical calls must both be counted, never deduplicated to one")
  }

  @Test("duplicate identical calls on the SAME line preserve multiplicity")
  func duplicateCallsOnTheSameLinePreserveMultiplicity() throws {
    let source = "await first.warmUp(); await second.warmUp()"
    #expect(
      try Self.hitCount(in: source, matcher: "warmUp") == 2,
      "two calls sharing one physical line must both be counted")
  }

  // MARK: 5 — no production consumer uses .alwaysAllowedForTesting

  @Test(
    "no production consumer references .alwaysAllowedForTesting outside its declaring files")
  func alwaysAllowedForTestingHasNoProductionConsumer() throws {
    let declaringFiles: Set<String> = [
      "Sources/EnviousWisprASR/EngineMutationScope.swift",
      "Sources/EnviousWisprAppKit/App/RecoveryEngineClaim.swift",
      // #2648: the shared-resource claim's own test seam, named identically on
      // purpose so this scan covers it rather than leaving a second, unwatched
      // always-allow value in the tree.
      "Sources/EnviousWisprAppKit/App/EngineAdmissionAccess.swift",
    ]
    let hits = try Self.sourceAuthoritySnapshot.get().alwaysAllowedForTesting
    let offenders = hits.filter { hit in
      !declaringFiles.contains { hit.hasPrefix($0 + ":") }
    }
    #expect(
      offenders.isEmpty,
      """
      `.alwaysAllowedForTesting` is referenced in production outside its two declaring files:
      \(offenders.joined(separator: "\n"))
      It is `internal`, test-only, and reachable only via `@testable import`; a real production
      site using it by name would be exactly the silent-bypass risk #1741 exists to prevent.
      """)
  }

  // MARK: 6 — exactly one production EngineMutationScope.live(...) call

  @Test("a capability construction split across physical lines is still detected")
  func multilineCapabilityConstructionIsDetected() throws {
    let tempDir = TestTemporaryDirectory.url.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("MultilineConstruction.swift")
    try """
    let scope = EngineMutationScope
      .live(
        tryBegin: { true },
        end: { false },
        wake: {},
        onRefused: { _ in })
    """.write(to: fileURL, atomically: true, encoding: .utf8)

    let hits = try Self.scanSources(
      .staticMember(type: "EngineMutationScope", member: "live"), at: tempDir)
    #expect(hits.count == 1, "multiline construction must count as one hit: \(hits)")
  }

  @Test("exactly one production EngineMutationScope.live(...) construction")
  func engineMutationScopeLiveConstructedOnce() throws {
    let hits = try Self.sourceAuthoritySnapshot.get().engineMutationScopeLive
    #expect(
      hits.count == 1,
      "expected exactly one `EngineMutationScope.live(...)` construction, found \(hits.count): \(hits)"
    )
    #expect(hits.first?.contains("WisprBootstrapper.swift") == true, "found: \(hits)")
  }

  // MARK: 7 — exactly one production RecoveryEngineClaim.live(...) call

  @Test("exactly one production RecoveryEngineClaim.live(...) construction")
  func recoveryEngineClaimLiveConstructedOnce() throws {
    let hits = try Self.sourceAuthoritySnapshot.get().recoveryEngineClaimLive
    #expect(
      hits.count == 1,
      "expected exactly one `RecoveryEngineClaim.live(...)` construction, found \(hits.count): \(hits)"
    )
    #expect(hits.first?.contains("WisprBootstrapper.swift") == true, "found: \(hits)")
  }

  // MARK: 8 — both .live(...) calls live in WisprBootstrapper.swift

  @Test("both .live(...) capability constructions live in WisprBootstrapper.swift")
  func bothLiveConstructionsShareOneCompositionRoot() throws {
    let snapshot = try Self.sourceAuthoritySnapshot.get()
    let scopeHits = snapshot.engineMutationScopeLive
    let claimHits = snapshot.recoveryEngineClaimLive
    let allInBootstrapper =
      (scopeHits + claimHits).allSatisfy { $0.contains("App/WisprBootstrapper.swift") }
    let allHits = scopeHits + claimHits
    #expect(
      allInBootstrapper,
      "both capability `.live(...)` constructions must live in the composition root: \(allHits)")
  }

  // MARK: 9 — every knownGap entry is fully tracked, and only the confirmed
  // sites carry it

  /// Every issue a `knownGap` entry may currently point at. #1745 (recovery
  /// Discard's fire-and-forget engine reset) and #1749 (recovery's claim not
  /// waiting for an ordinary session's own fire-and-forget termination
  /// cleanup) — both a real, tracked, out-of-#1741-scope production gap, not
  /// a placeholder. A future third gap needs its own issue added here
  /// deliberately, never silently.
  private static let knownGapIssues: Set<Int> = [1745, 1749]

  @Test("every knownGap classification names a positive, concrete issue and reason")
  func knownGapEntriesAreFullyTracked() {
    let gaps: [(issue: Int, reason: String)] = Self.expected.compactMap { site in
      guard case .knownGap(let issue, let reason) = site.classification else { return nil }
      return (issue, reason)
    }
    #expect(
      // #1908: was 18 (2 for #1745, 16 for #1749) — 2 of the #1749 entries
      // were `ASRManagerProxy.swift`'s and `ASRServiceHandler.swift`'s own
      // fire-and-forget `cancelStreaming` forwards, deleted with those files.
      // #3546: 17 — `ActiveEngineOperation`'s reload after the upgrade
      // coordinator's failure plan was a second #1749 site of the same door.
      // #3546 Chunk 12: back to 16 — the door's direct load was folded into
      // that one `loadPrepared` load closure, so the door has one #1749 site.
      // #3735: 17 — `TranscribeCppWhisperBackend.transcribe`'s decode has the same callers as
      // WhisperKit's backend decode, so it carries the same #1749 tag.
      // #3735 chunk 8: 18 — the rolling session's decode, tagged as WhisperKit's incremental
      // decodes are.
      // #3735 chunk 10: 14 — the WhisperKit backend decode and the streaming session's three
      // decodes were deleted with WhisperKit.
      // #3973 C3: 15 — the meeting's Whisper decode on dictation's shared handle.
      // #5414: 20 — Cohere's adapter decode, backend decode and the door's three Cohere routes,
      // each the same class as Whisper's row.
      // #5414: 21 — the meeting's Cohere decode on dictation's shared handle, as Whisper's.
      gaps.count == 21,
      "expected exactly 21 `knownGap` entries (3 for #1745, 18 for #1749), found \(gaps.count)"
    )
    for gap in gaps {
      #expect(
        gap.issue > 0,
        "a `knownGap` entry must name a real, positive GitHub issue number — never a placeholder")
      #expect(
        Self.knownGapIssues.contains(gap.issue),
        "expected every current `knownGap` entry to point at #1745 or #1749; found #\(gap.issue) instead"
      )
      #expect(
        !gap.reason.trimmingCharacters(in: .whitespaces).isEmpty,
        "a `knownGap` entry must carry a concrete reason, not a blank string")
    }
  }

  @Test("knownGap applies to exactly the confirmed-unsafe sites tracked at #1745/#1749, no others")
  func knownGapAppliesOnlyToTheConfirmedUnsafeSites() {
    // Ground truth extracted directly from a failing run of this test with an
    // empty expectation (measure-with-the-real-tool, not hand-transcription).
    // Identical TEXT collapses to one `SiteKey` (for example
    // `ParakeetEngineAdapter.swift`'s two `transcribe(` sites), so this set is
    // smaller than the `knownGap` entry count; multiplicity survives only in
    // Test 1's own multiset check, not here. #1908 deleted the XPC proxy and
    // helper sites; #3735 deleted the WhisperKit backend and streaming-session sites.
    let expectedGapKeys: Set<SiteKey> = [
      // #1745
      SiteKey(
        file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "unload",
        text: "await whisperBackend.unload()"),
      SiteKey(
        file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift",
        matcher: "cancelInFlightLoad", text: "asrManager.cancelInFlightLoad()"),
      // #1749
      SiteKey(
        file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "prepare",
        text: "try await whisperBackend.prepare()"),
      SiteKey(
        file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "loadModel",
        text: "load: { try await asrManager.loadModel() })"),
      SiteKey(
        file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "transcribe",
        text:
          "return try await whisperBackend.transcribe("
      ),
      SiteKey(
        file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "transcribe",
        text: "return try await asrManager.transcribe("),
      SiteKey(
        file: "Sources/EnviousWisprAppKit/App/RecoverySpoolReplayer.swift", matcher: "transcribe",
        text: "result = try await activeEngine.transcribe(recovered.samples, options, nil)"),
      SiteKey(
        file: "Sources/EnviousWisprASR/TranscribeCppWhisperBackend.swift", matcher: "transcribe",
        text: "run = try await driver.transcribe("),
      SiteKey(
        file: "Sources/EnviousWisprASR/TranscribeCppWhisperBackend.swift", matcher: "transcribe",
        text: "let run = try await driver.transcribe("),
      SiteKey(
        file: "Sources/EnviousWisprASR/MeetingWhisperEngine.swift", matcher: "transcribe",
        text: "run = try await driver.transcribe("),
      SiteKey(
        file: "Sources/EnviousWisprASR/MeetingCohereEngine.swift", matcher: "transcribe",
        text: "run = try await driver.transcribe("),
      SiteKey(
        file: "Sources/EnviousWisprPipeline/WhisperEngineAdapter.swift", matcher: "transcribe",
        text: "return try await backend.transcribe("),
      SiteKey(
        file: "Sources/EnviousWisprPipeline/CohereEngineAdapter.swift", matcher: "transcribe",
        text: "return try await backend.transcribe("),
      SiteKey(
        file: "Sources/EnviousWisprASR/TranscribeCppCohereBackend.swift", matcher: "transcribe",
        text: "run = try await driver.transcribe("),
      SiteKey(
        file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "prepare",
        text: "try await cohereBackend.prepare()"),
      SiteKey(
        file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "transcribe",
        text: "return try await cohereBackend.transcribe("),
      SiteKey(
        file: "Sources/EnviousWisprAppKit/App/ActiveEngineOperation.swift", matcher: "unload",
        text: "await cohereBackend.unload()"),
      SiteKey(
        file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift", matcher: "transcribe",
        text: "let result = try await asrManager.transcribe("),
      SiteKey(
        file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift",
        matcher: "cancelStreaming",
        text: "await asrManager.cancelStreaming()"),
      SiteKey(
        file: "Sources/EnviousWisprPipeline/ParakeetEngineAdapter.swift",
        matcher: "finalizeStreaming", text: "let result = try await asrManager.finalizeStreaming()"),
    ]
    let actualGapKeys = Set(
      Self.expected.compactMap { site -> SiteKey? in
        guard case .knownGap = site.classification else { return nil }
        return SiteKey(file: site.file, matcher: site.matcher, text: site.text)
      })
    #expect(
      actualGapKeys == expectedGapKeys,
      """
      `knownGap` must apply to exactly the confirmed-unsafe sites tracked at #1745/#1749 — found:
      \(actualGapKeys)
      A different entry carrying `knownGap` means either a real new gap was found (open its own
      issue and add it here deliberately) or an already-safe entry was quietly weakened to dodge
      Test 1 — neither may happen silently.
      """)
  }
}
