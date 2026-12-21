import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #2817 item 4 — the credit chip on Done says "Polished by X" whenever the polisher cleaned
/// any part; the exception lives on the section that kept its raw words, never on the chip.
///
/// **When this fails, the user reads "Partly polished" for a document that is thirteen good
/// parts and one raw one, or a provider name for a run that polished nothing.** Product
/// coverage.
@Suite("Transcribe a File done chip (#2817)", .tags(.productOutcome))
struct TranscribeFileDoneChipTests {

  @Test("the credit names the provider when any part was polished, and only then")
  func credit() {
    func credit(_ provider: LLMProvider?, _ size: EGOneSize? = nil, polished: Bool) -> String {
      TranscribeFileView.polishCredit(provider: provider, egOneSize: size, anyPartPolished: polished)
    }
    #expect(credit(.egOne, .full, polished: true) == "Polished by EG-1")
    #expect(credit(.egOne, .full, polished: false) == "No AI polish applied")
    #expect(credit(LLMProvider.none, polished: true) == "No AI polish")
    #expect(credit(LLMProvider.none, polished: false) == "No AI polish")
    #expect(credit(nil, polished: true) == "No AI polish")
    #expect(credit(nil, polished: false) == "No AI polish")
  }

  /// #5442: the size the run froze is credited; a frozen size this build did not know (nil) reads
  /// plain "EG-1", and a run that polished nothing claims no size.
  @Test("an EG-1 credit names the frozen size, and only when a part was polished")
  func creditNamesTheFrozenSize() {
    func credit(_ size: EGOneSize?, polished: Bool = true) -> String {
      TranscribeFileView.polishCredit(provider: .egOne, egOneSize: size, anyPartPolished: polished)
    }
    #expect(credit(.mini) == "Polished by EG-1 Mini")
    #expect(credit(.micro) == "Polished by EG-1 Micro")
    #expect(credit(nil) == "Polished by EG-1")
    #expect(credit(.mini, polished: false) == "No AI polish applied")
  }

  @Test("no provider ever reads Partly: the exception is on the section, not the chip")
  func neverPartly() {
    for provider in LLMProvider.allCases {
      let text = TranscribeFileView.polishCredit(
        provider: provider, egOneSize: nil, anyPartPolished: true)
      #expect(!text.contains("Partly"), Comment(rawValue: provider.rawValue))
      #expect(text.hasPrefix("Polished by") || text == "No AI polish", Comment(rawValue: provider.rawValue))
    }
  }
}
