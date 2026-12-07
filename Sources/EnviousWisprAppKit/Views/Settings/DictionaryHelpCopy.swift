import Foundation

/// English copy of the Dictionary Help tab (#5007, #5268): the questions and the Quick Add block.
/// The tour's own copy is `HelpTourCopy`. The Quick Add steps keep their own strings in
/// `SettingsItemCopy.Dictionary`, which search reads too.
enum DictionaryHelpCopy {
  /// The topic a question belongs to, which the questions filter shows (#5268 §3.3).
  enum Topic: CaseIterable, Hashable {
    case selfLearning, addingWords, general
  }

  struct Question: Identifiable {
    let id: String
    let topic: Topic
    let icon: String
    let question: LocalizedStringResource
    let answer: LocalizedStringResource

    init(
      _ id: String, _ topic: Topic, icon: String, question: LocalizedStringResource,
      answer: LocalizedStringResource
    ) {
      self.id = id
      self.topic = topic
      self.icon = icon
      self.question = question
      self.answer = answer
    }
  }

  // MARK: Quick Add

  static let quickAddHeader = LocalizedStringResource(
    "Quick Add: add a word from any app", comment: "Dictionary Help: heading over the Quick Add steps. Quick Add is a feature name.")
  static let watchHow = LocalizedStringResource(
    "Watch how",
    comment: "Dictionary Help, Quick Add block: button that shows the Quick Add tour picture again.")

  // MARK: Questions

  static let questionsHeader = LocalizedStringResource(
    "Questions", comment: "Dictionary Help: heading over the common questions.")
  static let filterAll = LocalizedStringResource(
    "All", comment: "Dictionary Help, questions filter: show every question.")
  static let filterSelfLearning = LocalizedStringResource(
    "Self-learning", comment: "Dictionary Help, questions filter: show questions about self-learning.")
  static let filterAddingWords = LocalizedStringResource(
    "Adding words", comment: "Dictionary Help, questions filter: show questions about adding words yourself.")
  static let filterGeneral = LocalizedStringResource(
    "General", comment: "Dictionary Help, questions filter: show general questions.")
  static let questionOpen = LocalizedStringResource(
    "Expanded", comment: "Dictionary Help: VoiceOver value of a question whose answer is shown.")
  static let questionClosed = LocalizedStringResource(
    "Collapsed", comment: "Dictionary Help: VoiceOver value of a question whose answer is hidden.")

  /// Every question, in the order the All filter shows them.
  static var questions: [Question] { faqSelfLearning + faqManual + faqGeneral }

  static let faqSelfLearning: [Question] = [
    Question(
      "learn1", .selfLearning,
      icon: "sparkles",
      question: LocalizedStringResource(
        "Self-learning has two switches. What does each one do?",
        comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "Learn new words can add a word when you correct text EnviousWispr pasted, in apps where it can read your edit. Fix words it learned uses those learned words in new recordings. Turn off learning to stop adding words; words it already learned can still be fixed. Turn off fixing to stop applying learned corrections. Corrections you saved as Self-Learning in Quick Add also stop applying. Hard swaps, other words you added and enabled packs still work. When the status beside a switch says Not ready or Not available, that switch cannot work in dictation yet.",
        comment: "Dictionary Help answer. Learn new words and Fix words it learned are switch names; Self-Learning and Hard swap are Quick Add save choices.")),
    Question(
      "learn2", .selfLearning,
      icon: "arrow.uturn.backward",
      question: LocalizedStringResource(
        "How do I take back a word it learned?", comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "Press Undo on the pill that shows the word. Later, open Your Words and choose Auto-learned. If it learned a new word, delete that word. If it learned a mishearing for a word you added, press Edit on that word and remove only that mishearing.",
        comment: "Dictionary Help answer. Your Words is a tab name; Auto-learned a filter name; Edit a button name.")),
    Question(
      "learn3", .selfLearning,
      icon: "nosign",
      question: LocalizedStringResource("Why was a word blocked?", comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "When you undo or delete the same learned fix twice, EnviousWispr blocks it. It stays blocked until you remove it: open Self-Learning, press the blocked count on the Learning memory row, then press Remove next to the fix.",
        comment: "Dictionary Help answer. Self-Learning is a tab name; Learning memory a row name; Remove a button name.")),
  ]

  static let faqManual: [Question] = [
    Question(
      "add1", .addingWords,
      icon: "arrow.left.arrow.right",
      question: LocalizedStringResource(
        "What is the difference between self-learning and adding words myself?",
        comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "Self-learning can add words for you, from fixes you make to text EnviousWispr pasted. Adding words yourself puts you in charge: you type the word, pick its category and can add the ways dictation gets it wrong. Both kinds of words live in Your Words.",
        comment: "Dictionary Help answer. Your Words is a tab name.")),
    Question(
      "add2", .addingWords,
      icon: "square.and.arrow.down",
      question: LocalizedStringResource(
        "Can I bring my words from another dictation app?", comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "Yes. On Your Words, press Import and pick the app you used before.",
        comment: "Dictionary Help answer. Your Words is a tab name; Import a button name.")),
    Question(
      "add3", .addingWords,
      icon: "laptopcomputer",
      question: LocalizedStringResource(
        "How do I move my words to another Mac?", comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "On Your Words, press Export your words to save a JSON or CSV file. On the other Mac, press Import on Your Words and choose the file.",
        comment: "Dictionary Help answer. Export and Import are button names; Your Words is a tab name.")),
  ]

  static let faqGeneral: [Question] = [
    Question(
      "general1", .general,
      icon: "power",
      question: LocalizedStringResource(
        "What happens when I turn Dictionary off?", comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "Dictionary corrections pause, including fixes from packs and learned words. If AI Polish is on, it can still use the spellings of words you added. Your choices stay as they are. You can still add, edit, import and export words.",
        comment: "Dictionary Help answer.")),
    Question(
      "general2", .general,
      icon: "shippingbox",
      question: LocalizedStringResource("What are Vocabulary Packs?", comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "Ready-made word lists for a field, such as medical or legal. Turn one on and EnviousWispr fixes the words that field often gets wrong.",
        comment: "Dictionary Help answer. Vocabulary Packs is a tab name.")),
    Question(
      "general3", .general,
      icon: "character.cursor.ibeam",
      question: LocalizedStringResource(
        "What if Quick Add can\u{2019}t read the word I highlighted?",
        comment: "Dictionary Help question. Quick Add is a feature name."),
      answer: LocalizedStringResource(
        "Type the word in the Quick Add panel instead. If the panel does not open, go to Your Words and press Add word.",
        comment: "Dictionary Help answer. Quick Add is a feature name; Your Words is a tab name; Add word a button name.")),
  ]
}
