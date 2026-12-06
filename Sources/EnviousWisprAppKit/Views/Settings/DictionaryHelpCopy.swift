import Foundation

/// English copy of the Dictionary Help tab (#5007): the founder-approved mock's text, checked
/// against the code in round 2 of the mock review. The Quick Add steps keep their own strings
/// in `SettingsItemCopy.Dictionary`, which search reads too.
enum DictionaryHelpCopy {
  struct Question {
    let icon: String
    let question: LocalizedStringResource
    let answer: LocalizedStringResource
  }

  // MARK: How self-learning works

  static let demoHeader = LocalizedStringResource(
    "How self-learning works", comment: "Dictionary Help: heading over the self-learning illustration.")
  static let demoAppName = LocalizedStringResource(
    "Notes", comment: "Dictionary Help, self-learning illustration: title of the pretend note window.")
  static let demoAccessibility = LocalizedStringResource(
    "Illustration: in a note, the misheard word \u{201C}twist\u{201D} is corrected to \u{201C}Tuist\u{201D}, and a pill says Tuist was added to your dictionary.",
    comment: "Dictionary Help: VoiceOver description of the self-learning illustration. Keep twist and Tuist as is.")
  static let demoStep1 = LocalizedStringResource(
    "You dictate", comment: "Dictionary Help, self-learning: step 1 title.")
  static let demoStep1Body = LocalizedStringResource(
    "EnviousWispr pastes what it heard. Here it heard \u{201C}twist\u{201D}.",
    comment: "Dictionary Help, self-learning: step 1. Keep twist as is.")
  static let demoStep2 = LocalizedStringResource(
    "You fix the word", comment: "Dictionary Help, self-learning: step 2 title.")
  static let demoStep2Body = LocalizedStringResource(
    "Correct it the way you normally would, right where you typed.",
    comment: "Dictionary Help, self-learning: step 2.")
  static let demoStep3 = LocalizedStringResource(
    "It learns the word", comment: "Dictionary Help, self-learning: step 3 title.")
  static let demoStep3Body = LocalizedStringResource(
    "EnviousWispr adds \u{201C}Tuist\u{201D} to your dictionary. Undo it from the pill, or remove it later in Your Words.",
    comment: "Dictionary Help, self-learning: step 3. Keep Tuist as is. Your Words is a tab name.")

  // MARK: How adding words yourself works

  static let manualHeader = LocalizedStringResource(
    "How adding words yourself works", comment: "Dictionary Help: heading over the three steps to add a word.")
  static let manualStep1 = LocalizedStringResource(
    "Press Add word", comment: "Dictionary Help, adding words: step 1 title. Add word is a button name.")
  static let manualStep1Body = LocalizedStringResource(
    "Open Your Words and press Add word.",
    comment: "Dictionary Help, adding words: step 1. Your Words is a tab name; Add word a button name.")
  static let manualStep2 = LocalizedStringResource(
    "Type the word", comment: "Dictionary Help, adding words: step 2 title.")
  static let manualStep2Body = LocalizedStringResource(
    "Write it the way it should be spelled, and pick a category.",
    comment: "Dictionary Help, adding words: step 2.")
  static let manualStep3 = LocalizedStringResource(
    "Add how it sounds", comment: "Dictionary Help, adding words: step 3 title.")
  static let manualStep3Body = LocalizedStringResource(
    "Optional: add the ways dictation gets it wrong, so it fixes them too.",
    comment: "Dictionary Help, adding words: step 3.")

  // MARK: Quick Add

  static let quickAddHeader = LocalizedStringResource(
    "Quick Add: add a word from any app", comment: "Dictionary Help: heading over the Quick Add steps. Quick Add is a feature name.")

  // MARK: Common questions

  static let faqSelfLearningHeader = LocalizedStringResource(
    "Common questions: self-learning", comment: "Dictionary Help: heading over questions about self-learning.")
  static let faqManualHeader = LocalizedStringResource(
    "Common questions: adding words yourself", comment: "Dictionary Help: heading over questions about adding words.")
  static let faqGeneralHeader = LocalizedStringResource(
    "Common questions: general", comment: "Dictionary Help: heading over general questions.")

  static let faqSelfLearning: [Question] = [
    Question(
      icon: "sparkles",
      question: LocalizedStringResource(
        "Self-learning has two switches. What does each one do?",
        comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "Learn new words can add a word when you correct text EnviousWispr pasted, in apps where it can read your edit. Fix words it learned uses those learned words in new recordings. Turn off learning to stop adding words; words it already learned can still be fixed. Turn off fixing to stop applying learned corrections. Corrections you saved as Self-Learning in Quick Add also stop applying. Hard swaps, other words you added and enabled packs still work. When the status beside a switch says Not ready or Not available, that switch cannot work in dictation yet.",
        comment: "Dictionary Help answer. Learn new words and Fix words it learned are switch names; Self-Learning and Hard swap are Quick Add save choices.")),
    Question(
      icon: "arrow.uturn.backward",
      question: LocalizedStringResource(
        "How do I take back a word it learned?", comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "Press Undo on the pill that shows the word. Later, open Your Words and choose Auto-learned. If it learned a new word, delete that word. If it learned a mishearing for a word you added, press Edit on that word and remove only that mishearing.",
        comment: "Dictionary Help answer. Your Words is a tab name; Auto-learned a filter name; Edit a button name.")),
    Question(
      icon: "nosign",
      question: LocalizedStringResource("Why was a word blocked?", comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "When you undo or delete the same learned fix twice, EnviousWispr blocks it. It stays blocked until you remove it: open Self-Learning, press the blocked count on the Learning memory row, then press Remove next to the fix.",
        comment: "Dictionary Help answer. Self-Learning is a tab name; Learning memory a row name; Remove a button name.")),
  ]

  static let faqManual: [Question] = [
    Question(
      icon: "arrow.left.arrow.right",
      question: LocalizedStringResource(
        "What is the difference between self-learning and adding words myself?",
        comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "Self-learning can add words for you, from fixes you make to text EnviousWispr pasted. Adding words yourself puts you in charge: you type the word, pick its category and can add the ways dictation gets it wrong. Both kinds of words live in Your Words.",
        comment: "Dictionary Help answer. Your Words is a tab name.")),
    Question(
      icon: "square.and.arrow.down",
      question: LocalizedStringResource(
        "Can I bring my words from another dictation app?", comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "Yes. On Your Words, press Import, or open \u{201C}Switching from another dictation app?\u{201D} and pick the app you used before.",
        comment: "Dictionary Help answer. Your Words is a tab name; Import a button; the quoted text is a card title on Your Words.")),
    Question(
      icon: "laptopcomputer",
      question: LocalizedStringResource(
        "How do I move my words to another Mac?", comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "On Your Words, press Export your words to save a JSON or CSV file. On the other Mac, press Import on Your Words and choose the file.",
        comment: "Dictionary Help answer. Export and Import are button names; Your Words is a tab name.")),
  ]

  static let faqGeneral: [Question] = [
    Question(
      icon: "power",
      question: LocalizedStringResource(
        "What happens when I turn Dictionary off?", comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "Dictionary corrections pause, including fixes from packs and learned words. If AI Polish is on, it can still use the spellings of words you added. Your choices stay as they are. You can still add, edit, import and export words.",
        comment: "Dictionary Help answer.")),
    Question(
      icon: "shippingbox",
      question: LocalizedStringResource("What are Vocabulary Packs?", comment: "Dictionary Help question."),
      answer: LocalizedStringResource(
        "Ready-made word lists for a field, such as medical or legal. Turn one on and EnviousWispr fixes the words that field often gets wrong.",
        comment: "Dictionary Help answer. Vocabulary Packs is a tab name.")),
  ]
}
