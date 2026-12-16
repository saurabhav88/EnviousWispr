import Foundation

// MARK: - Crash-recovery audio spool: shared value types (#1063 PR0)
//
// A recording lives only in RAM until stop, so a crash / OS memory-kill /
// kernel panic / power loss mid-take loses everything. The crash-recovery limb
// streams captured samples to an encrypted, append-only file while recording,
// and replays it on the next launch. These value types are the contract shared
// across process and module boundaries:
//   - the directive the recording kernel hands the capture manager at capture start,
//   - the on-disk header,
//   - the record-time settings snapshot recovery must replay under,
//   - the decoded frame the store yields.
// The actual cipher + frame codec is `RecoverySpoolCipher`; the helper-side
// writer (`EnviousWisprAudio`) and host-side store (`EnviousWisprStorage`) both
// go through it, which is why these types and the codec live in Core (the only
// module both depend on).
//
// Everything here is a LIMB: nothing in this file is reachable from the heart
// path (capture -> ASR -> paste). A malformed directive, header, or frame is
// discarded, never fatal.

/// How a spool's frames (and its settings block) are protected at rest.
/// `aesGcm256` is the only mode shipped writers use (encryption is live from
/// PR1); `none` is a format affordance for a degraded writer that could not
/// obtain a key, and keeps the on-disk frame shape identical so turning
/// encryption on is never a format rewrite.
public enum RecoverySpoolCipherMode: String, Codable, Sendable {
  case none = "none"
  case aesGcm256 = "aes-gcm-256"
}

/// What a frame carries. Audio frames hold captured samples; a single terminal
/// marker frame records WHY writing stopped so the recovered entry can be
/// honest ("recording cut short, disk was full").
public enum RecoveryFrameKind: UInt8, Sendable {
  case audio = 0
  case marker = 1
}

/// Why a spool stopped being written. Encoded in the terminal marker frame.
public enum RecoverySpoolTerminationReason: UInt8, Codable, Sendable {
  /// The user stopped normally; the live transcript is being saved.
  case cleanFinalized = 0
  /// A write failed because the volume filled up mid-recording.
  case diskFull = 1
  /// Spooling stopped because free space crossed the low-disk watermark.
  case lowDiskWatermark = 2
  /// The helper is exiting (XPC invalidation / termination) and flushed.
  case interrupted = 3
}

/// The record-time settings recovery must replay under, NOT whatever the user
/// has set now. Replaying a Spanish dictation under English settings would
/// produce 45 minutes of hallucinations; this snapshot prevents that. Captured
/// at capture start, encrypted into the spool header, read back on recovery.
public struct RecordingSettingsSnapshot: Codable, Sendable, Equatable {
  /// The ASR engine the recording used (recovery replays through the neutral
  /// engine interface; this is metadata, never an identity branch).
  public let backendType: ASRBackendType
  /// Whether the recording's engine could detect language, captured at record
  /// time from `adapter.capabilities.supportsLanguageDetection` (a CAPABILITY,
  /// never an engine-identity literal). Recovery applies it to the inverse-text-
  /// normalization gate so a recovered take is processed exactly like the live
  /// one — a LID engine with unknown language skips ITN instead of rewriting
  /// possibly-non-English text.
  public let backendSupportsLanguageDetection: Bool
  /// The decode language the user had locked (or `.auto`).
  public private(set) var languageMode: LanguageMode
  public let wordCorrectionEnabled: Bool

  /// Missing in snapshots from before learned fixes had their own switch.
  public let fixLearnedWords: Bool?

  package var allowsLearnedFixes: Bool { wordCorrectionEnabled && fixLearnedWords != false }
  public let fillerRemovalEnabled: Bool
  public let emojiFormatterEnabled: Bool
  /// Spoken-punctuation switch at record time (#1794). OPTIONAL: spools written before
  /// #1794 have no key, and this type uses synthesized `Codable` with no custom decoder,
  /// so a non-optional field would fail the WHOLE settings decode. `RecoverySpoolStore`
  /// swallows that with `try?`, which would silently drop engine, language and polish
  /// replay fidelity too. `nil` means no preference was recorded because the setting did
  /// not exist yet; recovery resolves that to the founder-directed default, OFF. Do not
  /// infer delivery state from spool existence — spools are armed for EVERY recording.
  ///
  /// The initializer parameter below is deliberately NOT defaulted: it is the only
  /// compile-time force on `RecoveryCoordinator` to pass the record-time value. Giving
  /// it a default would let a new spool silently carry `nil` forever.
  public let spokenPunctuationEnabled: Bool?
  /// #2450: the EFFECTIVE start word for each supported language at record time (the override when
  /// the user had one, else the default), so a recovered take replays under the words in force when
  /// it was recorded and never under whatever defaults a later build ships. OPTIONAL for the same
  /// reason as `spokenPunctuationEnabled`: spools written before this field exist, and synthesized
  /// `Codable` would fail the whole settings decode on a missing non-optional key. `nil` means the
  /// spool predates start words; recovery then uses the shipped defaults of the build doing the
  /// replay, which is the accepted behaviour for spools older than the feature.
  ///
  /// The initializer parameter is deliberately NOT defaulted, exactly like its siblings: it is the
  /// only compile-time force on a writer to state which case applies. Optional decoding (a missing
  /// key) and caller omission (a forgotten argument) are separate contracts; legacy fixtures pass
  /// `nil` explicitly.
  public let spokenPunctuationStartWords: [String: String]?
  /// #4216: the "say period for a dot" switch at record time. OPTIONAL for the same reason as its
  /// siblings: spools and frozen imports written before this field exist, and a missing non-optional
  /// key would fail the whole decode. `nil` means the snapshot predates the switch, which is ON
  /// (the word "period" was a command). The initializer parameter is not defaulted, so every writer
  /// must state the value it froze.
  public let spokenPunctuationEnglishPeriodWord: Bool?
  /// Version/hash of the custom-words vocabulary at record time, so recovery
  /// can note when the vocabulary has since changed. Nil when unknown.
  public let customWordsVersion: String?
  /// Polish provider/model identity at record time (e.g. "appleIntelligence").
  public let llmProvider: String
  public let llmModel: String
  /// #4473: the EG-1 size at record time, as its raw value; nil for every other provider. A
  /// String, not the enum, so a size written by a newer build cannot fail the whole decode and
  /// lose every other field. nil with provider EG-1 means the snapshot predates sizes: full.
  /// Read through `polishModelID`. Not defaulted, so every writer states what it froze.
  public let egOneSize: String?
  /// Polish prompt version at record time. Nil for providers without one.
  public let polishPromptVersion: String?
  /// #2649: the S1-mini control-line picks at record time, so a recovered take
  /// polishes under the tone the user had chosen, not the one they have now.
  /// OPTIONAL for the same reason as `spokenPunctuationEnabled`: spools written
  /// before this field exist, synthesized `Codable` would fail the WHOLE settings
  /// decode on a missing non-optional key, and `RecoverySpoolStore` swallows that
  /// with `try?`. `nil` means the spool predates the pickers; recovery resolves
  /// that to the shipped default, which is what those takes were polished under.
  ///
  /// The initializer parameter is deliberately NOT defaulted, for the same reason
  /// as its sibling: it is the only compile-time force on `RecoveryCoordinator`
  /// to pass the record-time value.
  public let s1Control: S1ControlSettings?
  /// #3124: the spelling IN FORCE at record time (`EnglishSpelling.effective`), so a recovered or
  /// imported take replays under it. OPTIONAL for the same reason as its siblings: spools written
  /// before this field exist, and a missing non-optional key would fail the whole decode. `nil`
  /// means the spool predates English (UK), which is `.american`. The initializer parameter is not
  /// defaulted, so every writer must pass the record-time value.
  public let englishSpelling: EnglishSpelling?
  /// #3737: the Casual mode switch at record time. Recovery uses this saved value;
  /// live dictation reads the switch when its final cleanup step runs, so changing
  /// the switch during a take can make live delivery and recovery disagree. OPTIONAL for the same reason as its siblings: spools written before
  /// this field exist, and a missing non-optional key would fail the whole decode. `nil` means the spool
  /// predates Casual mode, which is OFF. The initializer parameter is not defaulted, so every writer
  /// must pass a value (file import passes `false`: Casual mode never applies to an imported recording).
  public let casualModeEnabled: Bool?
  /// #5414: the speech model at record time, as a `SpeechModelID` raw value. A String, so a
  /// value from a newer build cannot fail the whole decode. Nil for older recordings.
  public let speechModelRaw: String?

  public init(
    backendType: ASRBackendType,
    backendSupportsLanguageDetection: Bool,
    languageMode: LanguageMode,
    wordCorrectionEnabled: Bool,
    fixLearnedWords: Bool? = nil,
    fillerRemovalEnabled: Bool,
    emojiFormatterEnabled: Bool,
    spokenPunctuationEnabled: Bool?,
    spokenPunctuationStartWords: [String: String]?,
    spokenPunctuationEnglishPeriodWord: Bool?,
    customWordsVersion: String? = nil,
    llmProvider: String,
    llmModel: String,
    egOneSize: String?,
    polishPromptVersion: String? = nil,
    s1Control: S1ControlSettings?,
    englishSpelling: EnglishSpelling?,
    casualModeEnabled: Bool?,
    speechModelRaw: String? = nil
  ) {
    self.backendType = backendType
    self.backendSupportsLanguageDetection = backendSupportsLanguageDetection
    self.languageMode = languageMode
    self.wordCorrectionEnabled = wordCorrectionEnabled
    self.fixLearnedWords = fixLearnedWords
    self.fillerRemovalEnabled = fillerRemovalEnabled
    self.emojiFormatterEnabled = emojiFormatterEnabled
    self.spokenPunctuationEnabled = spokenPunctuationEnabled
    self.spokenPunctuationStartWords = spokenPunctuationStartWords
    self.spokenPunctuationEnglishPeriodWord = spokenPunctuationEnglishPeriodWord
    self.customWordsVersion = customWordsVersion
    self.llmProvider = llmProvider
    self.llmModel = llmModel
    self.egOneSize = egOneSize
    self.polishPromptVersion = polishPromptVersion
    self.s1Control = s1Control
    self.englishSpelling = englishSpelling
    self.casualModeEnabled = casualModeEnabled
    self.speechModelRaw = speechModelRaw
  }

  /// The spoken-punctuation settings this snapshot replays under (#2450): the recorded switch (absent
  /// means OFF, the founder-directed default) and the recorded effective start words, re-validated
  /// because a spool is data read back from disk. Effective words are kept even when they equal
  /// today's default, so the captured vocabulary stays authoritative.
  /// #5414 §3.8: the same settings with the language replaced, for a replay on an engine that
  /// does not know the recorded lock.
  package func with(languageMode: LanguageMode) -> RecordingSettingsSnapshot {
    var copy = self
    copy.languageMode = languageMode
    return copy
  }

  public var spokenPunctuationSettings: SpokenPunctuationSettings {
    SpokenPunctuationSettings(
      enabled: spokenPunctuationEnabled ?? false,
      startWordOverrides: SpokenPunctuationRules.validatedStartWords(
        spokenPunctuationStartWords ?? [:], dropDefaults: false),
      englishPeriodWord: spokenPunctuationEnglishPeriodWord ?? true)
  }
}

/// The limb configuration the recording kernel hands the capture manager at
/// capture start, encoded as a `Codable` `Data` payload on the
/// `beginCapturePhase(recoveryPayload:)` seam. `enabled == false` (or a
/// nil/garbage payload) means capture behaves exactly as it does today — no
/// spool, no key use.
public struct RecoverySpoolDirective: Codable, Sendable, Equatable {
  public let enabled: Bool
  /// The durable session key shared by the spool and its History entry. A
  /// host-minted per-recording id (created before the kernel starts), NOT a
  /// per-XPC-call operation id, so a crash in the save->delete window cannot
  /// duplicate a recovered transcript.
  public let recoverySessionID: String
  /// Absolute path to the `.ewrec` file the writer appends to.
  public let spoolPath: String
  /// The 32-byte AES-256 key bytes, generated host-side and persisted in the
  /// Keychain so it survives a crash. Nil ⇒ `cipher == .none` / disabled.
  public let keyData: Data?
  /// Record-time settings recovery replays under.
  public let settingsSnapshot: RecordingSettingsSnapshot

  public init(
    enabled: Bool,
    recoverySessionID: String,
    spoolPath: String,
    keyData: Data?,
    settingsSnapshot: RecordingSettingsSnapshot
  ) {
    self.enabled = enabled
    self.recoverySessionID = recoverySessionID
    self.spoolPath = spoolPath
    self.keyData = keyData
    self.settingsSnapshot = settingsSnapshot
  }

  public var cipherMode: RecoverySpoolCipherMode {
    keyData == nil ? .none : .aesGcm256
  }
}

/// The fixed, mostly-plaintext header at the top of a `.ewrec` file. The audio
/// format is uniform across every engine (16 kHz mono Float32), so recovery can
/// read frames even if this header is damaged — it carries provenance plus the
/// ENCRYPTED settings block, not anything required to decode audio. The session
/// key is keyed in the Keychain by `recoverySessionID` (also the filename), so
/// the header never holds key material.
public struct RecoverySpoolHeader: Codable, Sendable, Equatable {
  public let formatVersion: Int
  public let cipher: RecoverySpoolCipherMode
  public let sampleRate: Double
  public let channels: Int
  public let recoverySessionID: String
  public let createdAt: Date
  public let appVersion: String
  /// The `RecordingSettingsSnapshot` sealed with the session key (combined
  /// nonce||ciphertext||tag). Nil when `cipher == .none`.
  public let encryptedSettings: Data?

  public init(
    formatVersion: Int = RecoveryConstants.formatVersion,
    cipher: RecoverySpoolCipherMode,
    sampleRate: Double = AudioConstants.sampleRate,
    channels: Int = AudioConstants.channels,
    recoverySessionID: String,
    createdAt: Date,
    appVersion: String,
    encryptedSettings: Data?
  ) {
    self.formatVersion = formatVersion
    self.cipher = cipher
    self.sampleRate = sampleRate
    self.channels = channels
    self.recoverySessionID = recoverySessionID
    self.createdAt = createdAt
    self.appVersion = appVersion
    self.encryptedSettings = encryptedSettings
  }
}

/// Sidecar record marking a spool as belonging to an Escape Recovery (#2087).
///
/// **Why it exists.** If the app dies after the user pressed their cancel
/// shortcut but before finalization finished, the spool alone cannot say WHY the
/// recording stopped — it records id, date, settings and cipher, never the
/// ending. Launch replay would then save a permanent `isRecovered: true`
/// transcript with no expiry, which is exactly the outcome the toggle did not
/// disclose: the user cancelled, and a crash upgraded their cancelled dictation
/// to a permanent History row wearing the crash-rescue badge.
///
/// **Metadata only, by construction.** No audio, no text, no transcript. It says
/// that a session ended a particular way and when; the audio stays in the spool
/// it already lived in, and nothing here widens what leaves the machine.
///
/// It does NOT make the spool same-session eligible. This is provenance for the
/// EXISTING launch-recovery path, not a second route into recovery.
public struct EscapeRecoveryMarker: Codable, Sendable, Equatable {
  /// Versioned so a future shape can be rejected rather than misread. An unknown
  /// version fails closed at the read site — a marker we cannot interpret must
  /// not be treated as absent, because "absent" means ordinary crash recovery
  /// and would produce the permanent row this marker exists to prevent.
  public let version: Int
  public let recoverySessionID: String
  /// When the user pressed cancel. The 24-hour recovery window is measured from
  /// here, not from replay: the clock the user was promised starts at the
  /// keypress, and a crash plus a relaunch must not silently hand them back a
  /// fresh 24 hours they were never offered.
  public let triggeredAt: Date
  /// The originating take's correlation id, when one was known.
  ///
  /// Optional because it is a telemetry join key, never a correctness input —
  /// recovery must work identically without it, and an older marker that
  /// predates this field must still decode. Carried so that a pending row
  /// created by CRASH replay can still join the funnel: `restored`, `kept` and
  /// `expired` fire hours later, and without this those rows would be the only
  /// ones permanently unjoinable — precisely the sessions where something went
  /// wrong, which are the interesting ones.
  public let takeID: String?

  public init(
    version: Int = EscapeRecoveryMarker.currentVersion,
    recoverySessionID: String,
    triggeredAt: Date,
    takeID: String? = nil
  ) {
    self.version = version
    self.recoverySessionID = recoverySessionID
    self.triggeredAt = triggeredAt
    self.takeID = takeID
  }

  public static let currentVersion = 1
}

/// A single decoded frame the store yields while reconstructing the valid
/// continuous prefix. Audio frames carry `samples`; the terminal marker frame
/// carries `terminationReason`.
public struct RecoveryFrame: Sendable, Equatable {
  public let kind: RecoveryFrameKind
  public let chunkIndex: UInt32
  /// Index of this chunk's first sample within the whole session.
  public let startSample: UInt64
  public let sampleCount: UInt32
  public let nonceCounter: UInt64
  /// Decoded audio samples for an `.audio` frame; empty for a marker.
  public let samples: [Float]
  /// Termination reason for a `.marker` frame; nil for audio.
  public let terminationReason: RecoverySpoolTerminationReason?

  public init(
    kind: RecoveryFrameKind,
    chunkIndex: UInt32,
    startSample: UInt64,
    sampleCount: UInt32,
    nonceCounter: UInt64,
    samples: [Float],
    terminationReason: RecoverySpoolTerminationReason?
  ) {
    self.kind = kind
    self.chunkIndex = chunkIndex
    self.startSample = startSample
    self.sampleCount = sampleCount
    self.nonceCounter = nonceCounter
    self.samples = samples
    self.terminationReason = terminationReason
  }
}

extension RecordingSettingsSnapshot {
  /// The exact polish model this snapshot names, or nil when it names an EG-1 size this build
  /// does not know (#4473). nil means: keep every other setting of the snapshot and run the
  /// work without local polish; never pick another size.
  public var polishModelID: LocalPolishModelID? {
    LocalPolishModelID.stored(
      provider: LLMProvider(rawValue: llmProvider) ?? .none, egOneSize: egOneSize)
  }
}
