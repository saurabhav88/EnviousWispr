import Testing

@testable import EnviousWisprPostProcessing

/// A full name before the at-word is one address (#5632).
///
/// **When this fails, "my email is John Smith at gmail.com" is pasted without its @, or with only
/// the surname before it, or a sentence about a film or a book turns into an address.** Product
/// coverage. Names and hosts are invented, except mail services.
@Suite(
  "ITN writes a full name before the at-word as one address (#5632)",
  .tags(.productOutcome))
struct InverseTextNormalizerFullNameAddressTests {

  private static let itn = InverseTextNormalizer()

  /// `nil` means the text stays as said.
  nonisolated static let english: [(said: String, joined: String?)] = [
    // a mail service, with a written and with a spoken dot
    ("John Smith at gmail.com", "johnsmith@gmail.com"),
    ("John Smith at gmail dot com", "johnsmith@gmail.com"),
    ("You can reach John Smith at gmail.com.", "You can reach johnsmith@gmail.com."),
    ("ask Will Smith at gmail.com", "ask willsmith@gmail.com"),
    ("sent by John Smith at gmail.com", "sent by johnsmith@gmail.com"),
    ("John Smith at the rate gmail.com", "johnsmith@gmail.com"),
    ("John O'Brien at gmail.com", "johnobrien@gmail.com"),
    ("Mary Jane Watson at gmail.com", "maryjanewatson@gmail.com"),
    // a company host
    ("My email is John Smith at northwind.com", "My email is johnsmith@northwind.com"),
    ("Bruno Silva at northwind.com called", "brunosilva@northwind.com called"),
    ("I met John Smith at northwind.co.uk", "I met johnsmith@northwind.co.uk"),
    ("Ask the CEO John Smith at northwind.com", "Ask the CEO johnsmith@northwind.com"),
    ("Thanks, John Smith at northwind.com is right", "Thanks, johnsmith@northwind.com is right"),
    ("John Smith at mail.northwind.edu", "johnsmith@mail.northwind.edu"),
    // after an address cue the two words are the mailbox, whatever they are
    ("Please email Sunny Vostrik at northwind.com", "Please email sunnyvostrik@northwind.com"),
    ("Email Customer Care at northwind dot com", "Email customercare@northwind.com"),
    // a misheard name, and one that is on no list
    ("Zorvan Vostrik at northwind.com", "zorvanvostrik@northwind.com"),
    // a verb that is also a first name, after an address cue
    ("My email: Will Taylor at gmail dot com", "My email: willtaylor@gmail.com"),
    ("My email: will taylor at gmail dot com", "My email: willtaylor@gmail.com"),
    ("send it to may taylor at gmail.com", "send it to maytaylor@gmail.com"),
    ("My email will stay at gmail.com", nil),
    ("My email may change at gmail dot com", "My email may change at gmail.com"),
    // a name this pass does not read keeps its first word
    ("My email: Al Taylor at gmail dot com", "My email: Al Taylor at gmail.com"),
    ("My email: zorvan vostrik at gmail dot com", "My email: zorvan vostrik at gmail.com"),
    ("Ask John Q. Smith at gmail dot com", "Ask John Q. Smith at gmail.com"),
    ("Ask Bruno van Dyke at gmail dot com", "Ask Bruno van Dyke at gmail.com"),
    ("Ask Bruno van der Dyke at gmail dot com", "Ask Bruno van der Dyke at gmail.com"),
    ("My email is Al Taylor at gmail dot com", "My email is Al Taylor at gmail.com"),
    ("It is late. Mark Taylor at gmail dot com", "It is late. Mark Taylor at gmail.com"),
    ("Venmo Priya at gmail dot com", "Venmo Priya at gmail.com"),
    // a surname that is also a function word
    ("My email: Priya May at gmail dot com", "My email: priyamay@gmail.com"),
    ("Ask David He at gmail.com", "Ask davidhe@gmail.com"),
    // no accents in a mailbox
    ("My email is José Núñez at gmail dot com", "My email is josenunez@gmail.com"),
    // a word before one name
    ("Cc Priya at gmail dot com", "Cc Priya@gmail.com"),
    // a title is part of the mailbox
    ("Dr Vostrik at gmail dot com", "drvostrik@gmail.com"),
    // the word before the mailbox is no name
    ("My email id priya at gmail dot com", "My email id priya@gmail.com"),
    ("My email address hello at gmail dot com", "My email address hello@gmail.com"),
    // an ending that a one-word name does not read with a spoken dot
    ("Please email John Smith at northwind dot ai", "Please email johnsmith@northwind.ai"),
    // small letters only right after an address cue
    ("my email is john smith at gmail.com", "my email is johnsmith@gmail.com"),
    ("the shop has john deere at northwind.com", nil),
    // a website, a work, a brand
    ("Watch Harry Potter at northwind.com", nil),
    // the surname alone is not the mailbox
    ("Watch Harry Potter at northwind dot com", "Watch Harry Potter at northwind.com"),
    // a refusal is for that one place, not for the surname everywhere
    (
      "Read Jane Austen at northwind dot de. Email: Austen at northwind dot de.",
      "Read Jane Austen at northwind dot de. Email: Austen@northwind.de."
    ),
    ("Will John Smith at gmail.com reply?", "Will johnsmith@gmail.com reply?"),
    ("a book by Clara Penwick at northwind.com", nil),
    ("Red Cross at northwind.com", nil),
    ("Adam Penwick at adampenwick.com", nil),
    ("John Smith at www.northwind.com", nil),
    ("John Smith at northwind.com/team", nil),
    ("Wavie Gang at northwind.com", nil),
    ("Wavie Gangel at docs.northwind.com", nil),
    ("free returns on Wavie Gangel at northwind.com", nil),
    // not a full name
    ("Email Priya at gmail.com", "Email priya@gmail.com"),
    ("CC Priya at northwind.com", "CC priya@northwind.com"),
    ("Our San Francisco at northwind.com", nil),
    ("Mark Priya at northwind.com as done", nil),
    ("Mark Smith at gmail.com is the one", "marksmith@gmail.com is the one"),
    ("Maria Support at northwind.com", nil),
    ("John Dodd Smith at northwind.com", nil),
    ("Jan van der Berg at northwind.com", nil),
    ("I met John Smith at Northwind", nil),
  ]

  @Test("the English route", arguments: english)
  func englishRoute(row: (said: String, joined: String?)) {
    let output = Self.itn.normalize(row.said)
    #expect(output == row.joined ?? row.said)
    #expect(Self.itn.normalize(output) == output)
  }

  /// Some first names are also words that other rules hold back. The address must never lose one.
  @Test("every first name on the list stays with its surname after an address cue")
  func everyListedName() {
    let lost = InverseTextNormalizer.firstNames.flatMap { [$0, $0.capitalized] }.filter { first in
      let last = first == first.lowercased() ? "taylor" : "Taylor"
      let mailbox = Self.itn.normalize("My email: \(first) \(last) at gmail dot com")
        .dropFirst("My email: ".count)
      return mailbox.contains(" ") || !mailbox.hasSuffix("taylor@gmail.com")
    }
    #expect(lost.isEmpty)
  }

  nonisolated static let others: [(said: String, joined: String?)] = [
    ("Escribe a Juan Pérez arroba gmail.com", "Escribe a juanperez@gmail.com"),
    ("Escribe a Juan Perez arroba verbena punto com", "Escribe a juanperez@verbena.com"),
    ("Mon adresse est Claire Dubois arobase solaris.fr", "Mon adresse est clairedubois@solaris.fr"),
    ("Scrivi a Mario Rossi chiocciola gmail punto com", "Scrivi a mariorossi@gmail.com"),
    ("Escreva para João Silva arroba verbena.com", "Escreva para joaosilva@verbena.com"),
    ("Stuur het naar Daan Bakker apenstaartje tulpen.nl", "Stuur het naar daanbakker@tulpen.nl"),
    ("Напиши Иван Петров собака solaris.ru", "Напиши иванпетров@solaris.ru"),
    ("Piši Jan Novák zavináč seznam.cz", "Piši jannovak@seznam.cz"),
    ("Schreib mir an Lena Weber at birkwald.de", "Schreib mir an lenaweber@birkwald.de"),
    ("Lena Weber at birkwald Punkt de", "lenaweber@birkwald.de"),
    ("Skriv til Lars Jensen at gmail.com", "Skriv til larsjensen@gmail.com"),
    ("E-Mail: Zorvan Vostrik at birkwald.de", "E-Mail: zorvanvostrik@birkwald.de"),
    ("Email: Zorvan Vostrik chiocciola gmail.com", "Email: zorvanvostrik@gmail.com"),
    // on no list, inside a sentence
    ("Escribe a Zorvan Vostrik arroba gmail.com", "Escribe a zorvanvostrik@gmail.com"),
    // a verb that opens the sentence is not a first name
    ("Escribe Juan arroba gmail.com", "Escribe Juan@gmail.com"),
    // a German noun is not a first name
    ("Das Team Berlin at birkwald.de", nil),
    // not a whole address, and no half of it
    ("L’adresse est Jean Dupré arobase www.solaris.fr", nil),
    // a name with its particle is not read
    ("Mario di Rossi chiocciola verbena.it", nil),
  ]

  @Test("the other languages", arguments: others)
  func otherRoutes(row: (said: String, joined: String?)) {
    let german = row.said.contains("birkwald")
    let output = Self.itn.neutralSubset(row.said, savedAddresses: [], german: german)
    #expect(output == row.joined ?? row.said)
  }

  /// The user saved the address, or fixed `johnsmith` once by hand.
  nonisolated static let savedRows: [(saved: Set<String>, written: String)] = [
    (["john.smith@gmail.com"], "john.smith@gmail.com"),
    (["John_Smith@gmail.com"], "john_smith@gmail.com"),
    // another host
    (["john.smith@northwind.com"], "johnsmith@gmail.com"),
    // these can be another person, so only the learned-word check may write them
    (["jsmith@gmail.com"], "johnsmith@gmail.com"),
    (["johnsmith2@gmail.com"], "johnsmith@gmail.com"),
    // two fit, so neither is chosen
    (["john.smith@gmail.com", "john_smith@gmail.com"], "johnsmith@gmail.com"),
  ]

  @Test("a saved address with the same letters wins", arguments: savedRows)
  func saved(row: (saved: Set<String>, written: String)) {
    let said = "My email is John Smith at gmail.com"
    #expect(
      Self.itn.normalize(said, savedAddresses: row.saved) == "My email is \(row.written)")
    #expect(
      Self.itn.neutralSubset(
        "Escribe a John Smith arroba gmail.com", savedAddresses: row.saved, german: false)
        == "Escribe a \(row.written)")
  }
}
