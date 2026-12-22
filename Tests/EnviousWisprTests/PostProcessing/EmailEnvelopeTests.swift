import Testing

@testable import EnviousWisprPostProcessing

/// #5556: when this fails, the user sees a sentence of their email broken over two lines, a word of
/// theirs changed, or a greeting stuck to the message.
@Suite("Email greeting and sign-off (#5556)", .tags(.productOutcome))
struct EmailEnvelopeTests {
  private typealias Language = EmailEnvelope.Language

  @Test(
    "The greeting and the sign-off get their own lines",
    arguments: [
      (
        "en", "Hi Maria, can we move the review to Tuesday? Thanks, Elena. ",
        "Hi Maria,\n\nCan we move the review to Tuesday?\n\nThanks,\nElena "
      ),
      // One end is already set, as an AI model may leave it.
      (
        "en", "Hi Maria,\n\nCan we move it? Thanks, Elena.",
        "Hi Maria,\n\nCan we move it?\n\nThanks,\nElena"
      ),
      ("en", "Dear John, it's over.", "Dear John,\n\nIt's over."),
      // Speech with no pause, as it arrives when AI cleanup is off.
      (
        "en", "Hi Oscar Petra finished the report by Friday thanks",
        "Hi Oscar,\n\nPetra finished the report by Friday.\n\nThanks"
      ),
      (
        "en", "Hi Maria, I will bring the spare battery best Jamal.",
        "Hi Maria,\n\nI will bring the spare battery.\n\nBest,\nJamal"
      ),
      ("en", "It rained all day. Take care.", "It rained all day.\n\nTake care."),
      ("en", "I'll send it after work thanks Elena", "I'll send it after work.\n\nThanks,\nElena"),
      // Only the greeting is set apart here. The shop and the plain sentence stay whole.
      ("en", "Hi Maria, you should try Best Buy", "Hi Maria,\n\nYou should try Best Buy"),
      (
        "en", "Hi Maria, I just wanted to say thanks", "Hi Maria,\n\nI just wanted to say thanks"
      ),
      (
        "de", "Hallo Maria, können wir das verschieben? Viele Grüße Elena",
        "Hallo Maria,\n\nkönnen wir das verschieben?\n\nViele Grüße\nElena"
      ),
      (
        "fr", "Bonjour Marie, peut-on déplacer la réunion ? Merci, Élena.",
        "Bonjour Marie,\n\nPeut-on déplacer la réunion ?\n\nMerci,\nÉlena"
      ),
      (
        "es", "¡Hola María! ¿Podemos moverla? Saludos, Elena.",
        "¡Hola María!\n\n¿Podemos moverla?\n\nSaludos,\nElena"
      ),
    ])
  func laysOut(code: String, text: String, expected: String) throws {
    let layout = EmailEnvelope.layout(text, language: try #require(Language(code: code)))
    #expect(layout?.text == expected)
  }

  @Test(
    "Everything else stays as it was said",
    arguments: [
      ("en", "Priya, can you check the invoice?"),
      ("en", "Thanks for sending the draft."),
      ("en", "No, thanks."),
      ("en", "Dear me, that is a lot."),
      ("en", "I told him many thanks. Tom."),
      ("en", "Hi Monday works for me."),
      ("en", "Hi Oscar Petra can you send it"),
      ("en", "Hi Mary Jane would it be possible to move the meeting?"),
      ("en", "Hi Mary Jane is the meeting still on?"),
      ("en", "Hi Mary Jane can you, by any chance, send me the file?"),
      ("en", "Hi Mary Jane is dinner still on?"),
      ("en", "We're meeting at Cheers Beacon Hill."),
      ("en", "We loved Cheers Boston"),
      ("en", "Please let your parents know I send them my warmest regards."),
      ("en", "When they offered me another drink at dinner I said no, thanks."),
      ("de", "Ich schicke dir und deiner ganzen Familie ganz liebe Grüße."),
      ("fr", "Malgré notre désaccord sur le fond je lui ai répondu cordialement."),
      ("es", "Aunque no estaba de acuerdo con ellos los escuché atentamente."),
      ("en", "He told me at length about the whole trip and gave thanks"),
      ("en", "Hi Maria,\n\nCan we move it?\n\nThanks,\nElena"),
      ("de", "Liebe Grüße an Maria."),
      ("de", "Hallo Welt ist ein Programm."),
      ("fr", "Merci pour ton aide."),
      ("es", "No, gracias."),
    ])
  func leavesAlone(code: String, text: String) throws {
    #expect(EmailEnvelope.layout(text, language: try #require(Language(code: code))) == nil)
  }

  @Test("In the middle of a line, only the end that is free is laid out")
  func followsTheCursor() {
    let text = "Hi Maria, see you at 5. Best, Elena"
    #expect(
      EmailEnvelope.layout(text, language: .english, startsLine: false)?.text
        == "Hi Maria, see you at 5.\n\nBest,\nElena")
    #expect(
      EmailEnvelope.layout(text, language: .english, endsLine: false)?.text
        == "Hi Maria,\n\nSee you at 5. Best, Elena")
    #expect(Language(code: "ja") == nil)
  }

  @Test("A full stop is still owed after a greeting, never after a sign-off")
  func knowsWhenTheEmailIsFinished() {
    func hasSignOff(_ text: String) -> Bool? {
      EmailEnvelope.layout(text, language: .english, startsLine: false)?.hasSignOff
    }
    #expect(hasSignOff("it. Thanks, Elena") == true)
    #expect(hasSignOff("Thanks, Elena") == nil, "nothing in front of it to lay out")
    #expect(
      EmailEnvelope.layout("Hi Maria, see you at 5", language: .english)?.hasSignOff == false)
  }
}
