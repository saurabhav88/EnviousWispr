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
      // No pause was heard after the name, but the next words open a message.
      ("en", "hi Maria can you send it", "hi Maria,\n\nCan you send it"),
      ("en", "It rained all day. Take care.", "It rained all day.\n\nTake care."),
      (
        "en", "Can we move it to Friday? Thanks and best regards, Elena",
        "Can we move it to Friday?\n\nThanks and best regards,\nElena"
      ),
      (
        "en", "Hi Maria, I will send the file tomorrow, thanks, Elena",
        "Hi Maria,\n\nI will send the file tomorrow.\n\nThanks,\nElena"
      ),
      ("en", "Hi. Sorry, I missed your call.", "Hi.\n\nSorry, I missed your call."),
      ("en", "Please check the logs. Thanks...", "Please check the logs.\n\nThanks..."),
      ("en", "Hi Maria, that works, thanks Elena.", "Hi Maria,\n\nThat works, thanks Elena."),
      ("en", "Hi, everyone, the plan moved.", "Hi, everyone,\n\nThe plan moved."),
      (
        "en", "Hi team the office is closed on Friday", "Hi team,\n\nThe office is closed on Friday"
      ),
      // Apple Intelligence often writes the sign-off into the last sentence, with no pause.
      (
        "en", "Hi Maria, I will send the file tomorrow thanks Owen",
        "Hi Maria,\n\nI will send the file tomorrow.\n\nThanks,\nOwen"
      ),
      (
        "en", "Hi Maria, can you send me the file today thanks?",
        "Hi Maria,\n\nCan you send me the file today?\n\nThanks"
      ),
      (
        "en", "Hi Maria, the invoice is attached kind regards Owen Blake",
        "Hi Maria,\n\nThe invoice is attached.\n\nKind regards,\nOwen Blake"
      ),
      (
        "en", "Hi Maria, the draft is ready on Monday best Owen",
        "Hi Maria,\n\nThe draft is ready on Monday.\n\nBest,\nOwen"
      ),
      (
        "en", "Maria, the keys are at the desk take care Owen",
        "Maria, the keys are at the desk.\n\nTake care,\nOwen"
      ),
      // Lines that the AI set too close together.
      (
        "en", "Hi Maria,\nThe plan moved to June.\nThanks,\nOwen",
        "Hi Maria,\n\nThe plan moved to June.\n\nThanks,\nOwen"
      ),
      ("en", "Hi Maria, iPhone orders are in.", "Hi Maria,\n\niPhone orders are in."),
      // Only the greeting is set apart here. What looks like a sign-off belongs to the sentence.
      ("en", "Hi Maria, you should try Best Buy", "Hi Maria,\n\nYou should try Best Buy"),
      (
        "en", "Hi Maria, please tell your team thank you",
        "Hi Maria,\n\nPlease tell your team thank you"
      ),
      (
        "en", "Hi Maria Lopez, I got the file. Thanks, Maria.",
        "Hi Maria Lopez,\n\nI got the file. Thanks, Maria."
      ),
      // A name inside a longer word, and a goodbye that is a deadline here.
      (
        "fr", "Bonjour Marie, j'ai relu les notes d'Omar hier, merci Omar.",
        "Bonjour Marie,\n\nJ'ai relu les notes d'Omar hier, merci Omar."
      ),
      (
        "es", "Hola Ana, pueden enviar los cambios por correo, hasta mañana.",
        "Hola Ana,\n\nPueden enviar los cambios por correo, hasta mañana."
      ),
      (
        "es", "Hola Ana, ya recibí los cambios. Hasta mañana.",
        "Hola Ana,\n\nYa recibí los cambios.\n\nHasta mañana."
      ),
      (
        "fr", "Bonjour M. Dupont, pouvez-vous m'aider ?",
        "Bonjour M. Dupont,\n\nPouvez-vous m'aider ?"
      ),
      (
        "es", "Llego a las cinco. ¡Muchas gracias, Elena!",
        "Llego a las cinco.\n\n¡Muchas gracias,\nElena!"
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
      ("en", "We loved the show. Let's talk soon, Elena"),
      ("en", "I'll send it after work thanks Elena"),
      ("en", "That works for me, thanks Maria."),
      ("en", "Great news. See you tomorrow, Maria."),
      ("en", "Where did you buy it? Best Buy."),
      ("en", "Hi John F. Kennedy, can you send it?"),
      ("en", "Hi Peter van den Berg, can you send it?"),
      ("en", "Hi Maria, Tom and Priya, can you send it?"),
      ("en", "Dear Maria, Tom, and Priya, can you send it?"),
      ("en", "Hi there is a problem with my order."),
      ("en", "Hi everyone in sales, the office is closed."),
      ("en", "Hi Sarah gave me your name."),
      ("en", "Hi all I need is the invoice."),
      ("en", "Hi! Hi Tom, please send the file."),
      ("en", "Tom, could you send the invoice? Thanks, Tom."),
      ("en", "Tom and Maria, could you send the invoice? Thanks, Maria."),
      ("es", "¡Hola! ¡Hola Tom, ¿puedes enviar el archivo?"),
      ("en", "Hi Maria,\n\nCan Tom send the invoice today, thanks Tom."),
      ("en", "Hi Maria... can you call me?"),
      ("en", "Hi Maria!! Can you call me?"),
      ("en", "Hi... can you call me?"),
      ("en", "Hi Maria! Hi Tom, please send the file."),
      ("en", "Please forward the report to Dr. Best, Elena."),
      ("en", "Hi Maria,\n\nI got the file. Thanks, Maria."),
      ("en", "Hi Tom will join us at five."),
      ("en", "Hi Oscar Petra finished the report by Friday thanks"),
      ("de", "Lieber erst am Montag, da habe ich mehr Zeit."),
      ("de", "Liebe Maria, lieber Tom, können wir das verschieben?"),
      ("fr", "Bonjour à tous et à toutes, la réunion est vendredi."),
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

  @Test(
    "Words that also close an email stay in a sentence they belong to",
    arguments: [
      "I told Omar thanks.",
      "The rep deserved an actual thank you.",
      "The card came with everyone's best wishes.",
      "The other template uses kind regards.",
      "She signed the letter kind regards Omar.",
      "Please send the whole team my kind regards.",
      "We moved our account to Regards Capital.",
      "Let me know which date works best Omar.",
      "The blue one looks best, Omar.",
      "Omar fixed the printer this morning, thanks Omar.",
      "I used Omar's notes for the review, thanks Omar.",
      "I used Omar's notes for the review,\nthanks Omar.",
      "I hope to see you soon Omar.",
      "Get some rest and please take care Omar.",
      "The detective keeps repeating talk soon Omar.",
    ])
  func keepsTheLastSentenceWhole(sentence: String) {
    #expect(
      EmailEnvelope.layout("Hi Lena, " + sentence, language: .english)?.text
        == "Hi Lena,\n\n" + sentence)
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
