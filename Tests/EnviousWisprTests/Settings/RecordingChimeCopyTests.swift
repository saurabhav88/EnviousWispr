import EnviousWisprCore
import Foundation
import SwiftParser
import SwiftSyntax
import Testing

@testable import EnviousWisprAppKit

/// Preview and selection must describe different states, including when chimes are off.
@Suite("Recording chime copy (#3385)", .tags(.productOutcome))
struct RecordingChimeCopyTests {
  typealias Copy = DictationSettingsCopy.Chimes

  static let expected: [String: (LocalizedStringResource, String)] = [
    "sectionHeading": (Copy.sectionHeading, "Choose a sound"),
    "toggleTitle": (Copy.toggleTitle, "Recording chimes"),
    "toggleHelp": (
      Copy.toggleHelp,
      "Plays a short sound when recording starts and stops. People nearby may hear it."
    ),
    "previewExplanation": (
      Copy.previewExplanation, "Play a sound to hear both cues. Select its name to save it."
    ),
    "previewUnavailable": (
      Copy.previewUnavailable, "Preview is unavailable while a recording is in progress."
    ),
    "choiceHelp": (
      Copy.choiceHelp,
      "You can preview and choose sounds even when recording chimes are off. Only the checked sound plays during recording."
    ),
  ]

  @Test("every Chimes string keeps its approved English, and the short lines fit")
  func approvedEnglish() {
    for (name, (resource, english)) in Self.expected {
      #expect(String(localized: resource) == english, "\(name)")
    }
    #expect(Copy.status(enabled: false, name: "Paper Tap") == "Off. Paper Tap is saved for next time.")
    #expect(Copy.status(enabled: true, name: "Paper Tap") == "Plays Paper Tap when recording starts and stops.")
    #expect(Copy.summary(previewing: false, name: "Paper Tap") == "Selected Paper Tap")
    #expect(Copy.summary(previewing: true, name: "Low Nod") == "Previewing Low Nod")
    #expect(Copy.stopPreview(name: "Low Nod") == "Stop previewing Low Nod")
    for short in [Copy.previewExplanation] {
      let line = String(localized: short)
      #expect(!line.isEmpty && line.count <= 60, "\(line) is \(line.count) characters")
    }
  }

  @Test("the twelve chimes keep their names, descriptions and order")
  func catalogUnchanged() {
    let expected: [(RecordingSoundPairing, String, String)] = [
      (.dustMote, "Dust Mote", "Soft filtered air, no tone."),
      (.velvetHush, "Velvet Hush", "Two close tones, gentle warmth."),
      (.mutedConfirm, "Muted Confirm", "Same pitch both ways, plain."),
      (.whisperTick, "Whisper Tick", "Barely-there tick."),
      (.roundPebble, "Round Pebble", "Rounded, no edge."),
      (.paperTap, "Paper Tap", "Soft paper-like tap."),
      (.softHush, "Soft Hush", "Slow fade, like a breath."),
      (.lowNod, "Low Nod", "Low, warm, unhurried."),
      (.cloudPop, "Cloud Pop", "Tiny filtered-air pop."),
      (.velvetTap, "Velvet Tap", "Muted, compact tap."),
      (.satinShift, "Satin Shift", "Smooth two-tone shift."),
      (.airGlint, "Air Glint", "Clean, airy glint."),
    ]
    #expect(
      RecordingSoundPairing.allCases == expected.map(\.0), "catalog order or membership moved")
    for (pairing, name, description) in expected {
      #expect(RecordingChimeCatalog.name(for: pairing) == name)
      #expect(RecordingChimeCatalog.description(for: pairing) == description)
    }
  }

  @Test("the test lists every Chimes string, and the page uses every one")
  func everyStringIsCoveredAndUsed() throws {
    let copySource = try String(
      contentsOf: RepoRoot.url.appending(
        path: "Sources/EnviousWisprAppKit/Views/Settings/DictationSettingsCopy.swift"),
      encoding: .utf8)
    let declared = PillSettingsCopyTests.staticLets(inEnum: "Chimes", source: copySource)
    #expect(declared.count >= 6, "parsed \(declared.count); the enum has moved")
    #expect(declared == Set(Self.expected.keys), "declared \(declared.sorted())")

    let page = CachedSwiftParser.parse(
      source: try String(
        contentsOf: RepoRoot.url.appending(
          path: "Sources/EnviousWisprAppKit/Views/Settings/RecordingChimesContent.swift"),
        encoding: .utf8))
    // #3482: the switch title and section heading reach the page through the Settings Map.
    let map = CachedSwiftParser.parse(
      source: try String(
        contentsOf: RepoRoot.url.appending(
          path: "Sources/EnviousWisprAppKit/Views/Settings/SettingsMap.swift"),
        encoding: .utf8))
    let used = Self.members(of: ["Copy", "DictationSettingsCopy.Chimes"], in: page)
      .union(Self.members(of: ["DictationSettingsCopy.Chimes"], in: map))
    #expect(used.count > 0, "no Chimes copy read from the page; the reader has stopped matching")
    let unused = declared.subtracting(used).sorted()
    #expect(unused.isEmpty, "declared but not shown on the page: \(unused)")
  }

  @Test("a member read through the alias or the full name is seen, and a comment is not")
  func memberReaderControl() {
    let fixture = CachedSwiftParser.parse(
      source: """
        // Copy.ghost
        let a = Copy.sectionHeading
        let b = DictationSettingsCopy.Chimes.choiceHelp
        let c = Other.toggleTitle
        """)
    #expect(
      Self.members(of: ["Copy", "DictationSettingsCopy.Chimes"], in: fixture) == [
        "sectionHeading", "choiceHelp",
      ])
  }

  /// Names read as `<base>.<name>` for any of `bases`, from real member accesses only.
  static func members(of bases: Set<String>, in tree: SourceFileSyntax) -> Set<String> {
    final class Finder: SyntaxVisitor {
      let bases: Set<String>
      var found: Set<String> = []
      init(bases: Set<String>) {
        self.bases = bases
        super.init(viewMode: .sourceAccurate)
      }
      override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        if let base = node.base?.trimmedDescription, bases.contains(base) {
          found.insert(node.declName.baseName.text)
        }
        return .visitChildren
      }
    }
    let finder = Finder(bases: bases)
    finder.walk(tree)
    return finder.found
  }
}
