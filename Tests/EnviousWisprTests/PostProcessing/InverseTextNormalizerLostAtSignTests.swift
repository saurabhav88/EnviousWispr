import Testing

@testable import EnviousWisprPostProcessing

/// An address whose sign the engine wrote as a dot or a hyphen (#5643).
///
/// **When this fails, "Julie Martin arobase gmail point com" is pasted as `juliemartin.gmail.com`,
/// or the name of a website gets an @.** Product coverage. The first rows of `others` are what
/// Parakeet, Whisper and Cohere wrote for invented names.
@Suite(
  "ITN puts back the @ that the engine wrote as a dot or a hyphen (#5643)",
  .tags(.productOutcome))
struct InverseTextNormalizerLostAtSignTests {

  private static let itn = InverseTextNormalizer()

  /// `nil` means the text stays as said.
  nonisolated static let others: [(said: String, written: String?)] = [
    // a personal mail service
    ("Mon adresse est juliemartin.gmail.com.", "Mon adresse est juliemartin@gmail.com."),
    (
      "Escreve para pedro.costa.gmail.com, por favor.",
      "Escreve para pedro.costa@gmail.com, por favor."
    ),
    ("Envoie la facture à camille-hotmail.com.", "Envoie la facture à camille@hotmail.com."),
    ("Schick das an sabine.gmx.de", "Schick das an sabine@gmx.de"),
    ("Tu peux écrire à claire.petit.orange.fr", "Tu peux écrire à claire.petit@orange.fr"),
    ("juanpérez.hotmail.es", "juanperez@hotmail.es"),
    // any host, after a cue
    (
      "Para reservar la sala, escribe a info.verbena.es.",
      "Para reservar la sala, escribe a info@verbena.es."
    ),
    ("Schreib an info.birkwald-bau.de", "Schreib an info@birkwald-bau.de"),
    ("Du kannst an info.birkwald.de schreiben", "Du kannst an info@birkwald.de schreiben"),
    (
      "Om te reserveren mail je naar info-verbena.nl",
      "Om te reserveren mail je naar info@verbena.nl"
    ),
    ("L'e-mail du bureau est sophie-verbena.com.", "L'e-mail du bureau est sophie@verbena.com."),
    ("El correo de Eva es eva.sol.verbena.com.mx", "El correo de Eva es eva.sol@verbena.com.mx"),
    ("Napisz na adres kontakt.verbena.pl", "Napisz na adres kontakt@verbena.pl"),
    ("Escribe a info-verbena-sol.es", "Escribe a info@verbena-sol.es"),
    // websites
    ("Abre la página mail.google.com", nil),
    ("Czytaj wiadomosci.wp.pl i sport.interia.pl", nil),
    ("Mira info.verbena.es", nil),
    ("La dirección es info.verbena.es", nil),
    ("El correo dice que la web es info.verbena.es", nil),
    ("Escribe a www.verbena.es", nil),
    ("Écris à marie-claire.fr", nil),
    ("Escribe a info.verbena.es/contacto", nil),
    // the name began earlier, or the sign was heard
    ("Escribe a Juan Pérez.gmail.com", nil),
    ("Napisz do marekmałpa.gmail.com", nil),
    ("Manda la fattura a paolo-chiocciolalibero.it", nil),
    // the engine dropped the mail service or its start: whose address is this?
    ("Escríbeme a maria.lopez.com", nil),
    ("Envoie la facture à camille.mail.com", nil),
  ]

  @Test("the other languages", arguments: others)
  func otherRoutes(row: (said: String, written: String?)) {
    let output = Self.itn.neutralSubset(row.said, savedAddresses: [], german: false)
    #expect(output == row.written ?? row.said)
  }

  /// A dictation that is only an address has no language, so it can take the English route.
  nonisolated static let english: [(said: String, written: String?)] = [
    ("juliemartin.gmail.com", "juliemartin@gmail.com"),
    ("maria.lopez.gmail.com", "maria.lopez@gmail.com"),
    ("My email is coffee.gmail.com", "My email is coffee@gmail.com"),
    // pages and machines of the service
    ("Open calendar.gmail.com", nil),
    ("The server is smtp.gmail.com", nil),
    ("Read finance.yahoo.com", nil),
    ("Write to info.northwind.com", nil),
  ]

  @Test("the English route", arguments: english)
  func englishRoute(row: (said: String, written: String?)) {
    let output = Self.itn.normalize(row.said)
    #expect(output == row.written ?? row.said)
    #expect(Self.itn.normalize(output) == output)
  }

  @Test("a saved address gets its @ at any host, and a website with its name does not")
  func saved() {
    let saved: Set<String> = [
      "Lucia@verbena.com", "support@verbena.com", "perez@gmail.com", "lucia@pena.com",
    ]
    for (said, written) in [
      ("Ask lucia.verbena.com", "Ask lucia@verbena.com"),
      ("Ask lucia-verbena.com", "Ask lucia@verbena.com"),
      ("Open support.verbena.com", "Open support.verbena.com"),
      ("Send an email to support.verbena.com", "Send an email to support@verbena.com"),
      // someone else's mailbox
      ("Write to Juan Pérez.gmail.com", "Write to Juan Pérez.gmail.com"),
    ] {
      #expect(Self.itn.normalize(said, savedAddresses: saved) == written)
    }
    for (said, written) in [
      ("Pregunta a lucía.verbena.com", "Pregunta a lucia@verbena.com"),
      ("Pregunta a lucía.peña.com", "Pregunta a lucia@pena.com"),
      (
        "Ouvre https deux points barre oblique barre oblique lucia.verbena.com",
        "Ouvre https://lucia.verbena.com"
      ),
      (
        "Ouvre https deux points barre oblique barre oblique lucia.verbena.com deux points 8443",
        "Ouvre https deux points barre oblique barre oblique lucia.verbena.com deux points 8443"
      ),
    ] {
      #expect(Self.itn.normalizeLanguageNeutral(said, savedAddresses: saved) == written)
    }
    // Not `mueller@`: the user fixed it to this one.
    let german = Self.itn.neutralSubset(
      "Frag müller.verbena.com", savedAddresses: ["muller@verbena.com"], german: true)
    #expect(german == "Frag muller@verbena.com")
  }
}
