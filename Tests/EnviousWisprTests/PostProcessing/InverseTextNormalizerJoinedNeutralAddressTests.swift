import Testing

@testable import EnviousWisprPostProcessing

/// An address whose host already has its dot is joined on a take that is not English (#5620).
///
/// **When this fails, a speaker of another language pastes "ventas arroba verbena.com", or an
/// ordinary sentence about a website or a sign turns into an address.** Product coverage. Names
/// and hosts are invented.
@Suite(
  "ITN joins an address with a dotted host on a non-English take (#5620)",
  .tags(.productOutcome))
struct InverseTextNormalizerJoinedNeutralAddressTests {

  private static let itn = InverseTextNormalizer()

  private static func route(_ text: String, german: Bool, saved: Set<String> = []) -> String {
    itn.neutralSubset(text, savedAddresses: saved, german: german)
  }

  /// `nil` means the text stays as said.
  nonisolated static let rows: [(said: String, joined: String?)] = [
    // an at-word that names no website joins unless the word before it is refused
    ("ventas arroba verbena.com", "ventas@verbena.com"),
    ("Escribe arroba verbena.com", nil),
    ("Escribe arroba gmail punto com", nil),
    ("digite arroba verbena.com", nil),
    ("claire arobase solaris.fr", "claire@solaris.fr"),
    ("Tape arobase solaris.fr", nil),
    ("Tape arobase solaris point fr", nil),
    ("marco chiocciola verbena.it", "marco@verbena.it"),
    ("Digita chiocciola verbena.it", nil),
    ("Digita chiocciola verbena punto it", nil),
    // chiocciola glued on one side needs no address word; glued on both it does
    ("info chiocciolaverbena.it", "info@verbena.it"),
    ("marcochiocciola verbena.it", "marco@verbena.it"),
    ("Digita chiocciolaverbena.it", nil),
    ("marcochiocciolaverbena.it", nil),
    // Portuguese function words, with no spoken dot word to name the language
    ("envie ao arroba verbena.com", nil),
    ("escreva para nós em arroba verbena.com", nil),
    ("mande que arroba verbena.com", nil),
    ("envie em arroba verbena.tech", nil),
    ("o meu email é arroba verbena.com", nil),
    ("info apenstaartje tulpen.nl", "info@tulpen.nl"),
    ("typ apestaartje tulpen.nl", nil),
    ("typ apenstaartje tulpen punt nl", nil),
    ("иван собака solaris.ru", "иван@solaris.ru"),
    ("напиши собака solaris.ru", nil),
    ("иван собачка solaris.ru", "иван@solaris.ru"),
    ("info apestaartje tulpen.nl", "info@tulpen.nl"),
    ("typ apenstaartje tulpen.nl", nil),
    ("напиши собачка solaris.ru", nil),
    ("напиши собачка solaris точка ru", nil),
    ("напиши собака solaris точка ru", nil),
    ("digite arroba verbena ponto com", nil),
    ("Jan zavináč seznam.cz", "Jan@seznam.cz"),
    ("napiš zavináč seznam.cz", nil),
    ("napiš zavináč seznam tečka cz", nil),
    ("jan zavináč seznam tečka cz", "jan@seznam.cz"),
    // zavináč glued on one side or both
    ("janzavináčseznam.cz", "jan@seznam.cz"),
    ("Jan zavináčseznam.cz", "Jan@seznam.cz"),
    ("janzavináč seznam.cz", "jan@seznam.cz"),
    ("napiš zavináčseznam.cz", nil),
    ("jzavináčseznam.cz", nil),
    // the wider endings, on the ready-dotted shape only
    ("ventas arroba verbena.tech", "ventas@verbena.tech"),
    ("ventas arroba verbena punto tech", nil),
    ("ventas arroba www.verbena.com", nil),
    // "at": the name's shape, or the whole dictation
    ("john punkt smith at example.com", "john.smith@example.com"),
    ("skriv til jan88 at northwind.dk", "skriv til jan88@northwind.dk"),
    ("Priya at Northwind.com", "priya@northwind.com"),
    ("jeg tror at northwind.com er nede", nil),
    ("b jan88 at northwind.com", nil),
    ("j maria.lopez at northwind.com", nil),
    ("J. maria.lopez at northwind.com", nil),
    ("raport.pdf at northwind.com", nil),
    ("jan88 at northwind.com/help", nil),
    ("jan88 ät northwind.com", nil),
    // half a name: a dot, dash or symbol word, or digits, right before it
    ("punkt jan88 at northwind.com", nil),
    ("bindestrich jan88 at northwind.com", nil),
    ("plus jan88 at northwind.com", nil),
    ("42 jan88 at northwind.com", nil),
    // a spoken underscore in the name, on both shapes and before each kind of at-word
    ("unterstrich jan88 at northwind.com", nil),
    ("maria guion bajo lopez arroba verbena.com", nil),
    ("maria guion bajo lopez arroba verbena punto com", nil),
    ("marco trattino basso rossi chiocciola verbena.it", nil),
    // the name was not heard, or the word before the sign only looks like one
    ("Mon adresse est arobase solaris.fr", nil),
    ("D'abord arobase solaris.fr", nil),
    ("à l'adresse d'alice arobase solaris.fr", "à l'adresse d'alice@solaris.fr"),
    ("La mia email è chiocciola verbena.it", nil),
    ("nella chiocciolaverbena.it", nil),
    ("juan 23 arroba verbena.com", nil),
    ("la palabra arroba verbena.com", nil),
    // a full name, of which only the last word would be written
    ("Scrivi a Mario Rossi chiocciola verbena.it", "Scrivi a mariorossi@verbena.it"),
    ("Scrivi a Mario Rossichiocciola verbena.it", nil),
    ("Mario di Rossi chiocciola verbena.it", nil),
    ("Mario di Rossichiocciola verbena.it", nil),
    ("Jan van der Berg apenstaartje verbena.nl", nil),
    ("L'indirizzo di Mario chiocciola verbena.it", "L'indirizzo di Mario@verbena.it"),
    ("Escribe Juan arroba verbena.com", "Escribe Juan@verbena.com"),
    ("Hola Juan.Perez arroba verbena.com", "Hola Juan.Perez@verbena.com"),
    ("můj e-mail je zavináč seznam.cz", nil),
    // "at": a written underscore, and a whole dictation that names no mailbox
    ("skriv til lapiz_azul at northwind.com", "skriv til lapiz_azul@northwind.com"),
    ("ao at northwind.com", nil),
    ("email at northwind.com", nil),
    ("Download at northwind.com", nil),
  ]

  @Test("the neutral route", arguments: rows)
  func neutral(row: (said: String, joined: String?)) {
    let output = Self.route(row.said, german: false)
    #expect(output == row.joined ?? row.said)
    #expect(Self.route(output, german: false) == output)
  }

  nonisolated static let germanRows: [(said: String, joined: String?)] = [
    ("learn more at birkwald.de", nil),
    ("schick das an info at birkwald.de", "schick das an info@birkwald.de"),
    ("Schreib mir an lena.weber at birkwald.de", "Schreib mir an lena.weber@birkwald.de"),
    ("Lena at Gmail.com", "lena@gmail.com"),
    ("schick das an priya ät birkwald.de", "schick das an priya@birkwald.de"),
    ("E-Mail: rose at birkwald.de", "E-Mail: rose@birkwald.de"),
    ("E-Mail ist Lena Weber at birkwald.de", "E-Mail ist lenaweber@birkwald.de"),
    ("Frag Lena Weber at birkwald.de", "Frag lenaweber@birkwald.de"),
    ("per E-Mail ( info at birkwald.de", "per E-Mail ( info@birkwald.de"),
    ("du erreichst mich unter rose at birkwald.de", "du erreichst mich unter rose@birkwald.de"),
    // refused as a function word, and as a command word
    ("schick das an ihn at birkwald.de", nil),
    ("frag noch at birkwald.de", nil),
    ("schreib at birkwald.de", nil),
    ("alles steht at birkwald.de", nil),
    ("Ich arbeite at birkwald.de", nil),
    ("Das Team at birkwald.de hilft dir", nil),
    ("Ursula von Weber at birkwald.de", nil),
    ("rose at birkwald.de", "rose@birkwald.de"),
    ("Download at birkwald.de", nil),
    ("max unterstrich mustermann at birkwald.de", nil),
  ]

  @Test("the German route", arguments: germanRows)
  func german(row: (said: String, joined: String?)) {
    let output = Self.route(row.said, german: true)
    #expect(output == row.joined ?? row.said)
    #expect(Self.route(output, german: true) == output)
  }

  @Test(
    "a saved address joins; the same words unsaved do not",
    arguments: [
      (said: "y rose at northwind.com", german: false, joined: "y rose@northwind.com"),
      (said: "more rose ät northwind.com", german: true, joined: "more rose@northwind.com"),
      (said: "Escribe arroba northwind.com", german: false, joined: "Escribe@northwind.com"),
      // the fully spoken shape and the glued shape
      (said: "Escribe arroba northwind punto com", german: false, joined: "Escribe@northwind.com"),
      (said: "Digita chiocciolanorthwind.com", german: false, joined: "Digita@northwind.com"),
    ])
  func saved(row: (said: String, german: Bool, joined: String)) {
    #expect(Self.route(row.said, german: row.german) == row.said)
    let saved: Set<String> = [
      "Rose@Northwind.com", "escribe@northwind.com", "digita@northwind.com",
    ]
    #expect(Self.route(row.said, german: row.german, saved: saved) == row.joined)
  }

  @Test("a saved address that is the end of a longer mailbox stays as said")
  func savedTail() {
    for said in ["john dash rose at northwind.com", "juan guion bajo rose arroba northwind.com"] {
      #expect(Self.route(said, german: false, saved: ["rose@northwind.com"]) == said)
    }
  }
}
