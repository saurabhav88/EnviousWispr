import EnviousWisprCore
import EnviousWisprServices
import Foundation

/// The Language screen's matching and greeting data (#4528 D1, plan M75). Language names and
/// support come from `LanguageCatalog.all` only (no second inventory); folding and typo distance
/// from `SearchText`.
enum SetupLanguage {
  /// What a typed text resolves to.
  enum Match: Equatable {
    case language(LanguageCatalog.Entry)
    /// An existing Auto choice, restored or re-typed ("Detect automatically" or "auto").
    case automatic

    var mode: LanguageMode {
      switch self {
      case .language(let entry): .locked(entry.lockCode)
      case .automatic: .auto
      }
    }

    /// The chip's text: "Deutsch · German", or the one name when both are the same.
    var label: String {
      switch self {
      case .automatic: String(localized: automaticLabel)
      case .language(let entry):
        entry.nativeName == entry.displayName
          ? entry.displayName
          : String(
            localized: "\(entry.nativeName) · \(entry.displayName)",
            comment:
              "Setup language match: the language's own name, then its name in the interface language, as in Deutsch · German."
          )
      }
    }

    /// The code whose greeting plays, if any.
    var greetingCode: String? {
      if case .language(let entry) = self { return entry.code }
      return nil
    }
  }

  static let automaticLabel = LocalizedStringResource(
    "Detect automatically",
    comment:
      "Setup language field: shown for a person who already chose automatic language detection.")

  /// Resolves typed text (mockup `matchLanguage`): an exact name or a code (2+ letters) first,
  /// then a prefix (2+ letters, shorter names first), then a typo (distance 1 from 4 letters, 2
  /// from 7). nil when nothing matches.
  static func match(_ input: String) -> Match? {
    let query = fold(input)
    guard !query.isEmpty else { return nil }
    if query == "auto" || query == fold(String(localized: automaticLabel)) { return .automatic }
    var best: (score: Double, entry: LanguageCatalog.Entry)?
    for entry in LanguageCatalog.all {
      for name in names(of: entry) {
        guard let score = score(query: query, name: name, code: entry.code) else { continue }
        if let current = best, score >= current.score { continue }
        best = (score, entry)
      }
    }
    return best.map { .language($0.entry) }
  }

  /// The field's starting text: the committed language when there is one (Auto included), else
  /// the Mac's language when the catalog has it, else blank (founder D8: never a default).
  static func initialText(committed: LanguageMode?, macCode: String?) -> (
    text: String, guessed: Bool
  ) {
    switch committed {
    case .locked(let code)?:
      return (LanguageCatalog.entry(for: code).nativeName, false)
    case .auto?:
      return (String(localized: automaticLabel), false)
    case nil:
      guard let macCode, let entry = LanguageCatalog.all.first(where: { $0.code == macCode })
      else { return ("", false) }
      return (entry.nativeName, true)
    }
  }

  /// The hint shows once at least three folded letters match nothing (mockup `noMatch`).
  static func showsNoMatch(_ input: String) -> Bool {
    fold(input).count >= 3 && match(input) == nil
  }

  // MARK: Greetings (mockup `GREET`: "Hello" and its spoken beats)

  struct Greeting: Equatable {
    let text: String
    let beats: Int
    /// How long the bubble stays: the beats, then a short hold (mockup greetFor).
    var seconds: Double { Double(beats) * 0.3 + 1.6 }
  }

  /// The pause before a new greeting appears (mockup greetFor `wait`).
  static let greetingDelay: Double = 0.15

  static func greeting(for code: String) -> Greeting? {
    greetings[code].map { Greeting(text: $0.0, beats: $0.1) }
  }

  /// Each language's own word for hello; never translated (it IS the language). DRAFT values from
  /// the mockup; G's native-speaker review checks them.
  private static let greetings: [String: (String, Int)] = [
    "en": ("Hello!", 2), "es": ("¡Hola!", 2), "fr": ("Bonjour !", 2), "de": ("Hallo!", 2),
    "it": ("Ciao!", 1), "pt": ("Olá!", 2), "nl": ("Hallo!", 2), "pl": ("Cześć!", 1),
    "ru": ("Привет!", 2), "uk": ("Привіт!", 2), "cs": ("Ahoj!", 2), "sk": ("Ahoj!", 2),
    "sl": ("Živjo!", 2), "hr": ("Bok!", 1), "bg": ("Здравей!", 2), "ro": ("Salut!", 2),
    "hu": ("Szia!", 2), "el": ("Γεια σου!", 3), "sv": ("Hej!", 1), "da": ("Hej!", 1),
    "fi": ("Hei!", 1), "et": ("Tere!", 2), "lv": ("Sveiki!", 2), "lt": ("Labas!", 2),
    "mt": ("Bonġu!", 2), "ja": ("こんにちは！", 5), "zh": ("你好！", 2), "yue": ("你好！", 2),
    "ko": ("안녕하세요!", 5), "hi": ("नमस्ते!", 3), "ar": ("مرحبا!", 3), "he": ("שלום!", 2),
    "tr": ("Merhaba!", 3), "fa": ("سلام!", 2), "ur": ("سلام!", 2), "bn": ("নমস্কার!", 3),
    "ta": ("வணக்கம்!", 3), "te": ("నమస్కారం!", 4), "mr": ("नमस्कार!", 3), "gu": ("નમસ્તે!", 3),
    "kn": ("ನಮಸ್ಕಾರ!", 4), "ml": ("നമസ്കാരം!", 4), "pa": ("ਸਤ ਸ੍ਰੀ ਅਕਾਲ!", 5), "th": ("สวัสดี!", 3),
    "vi": ("Xin chào!", 2), "id": ("Halo!", 2), "ms": ("Helo!", 2), "tl": ("Kumusta!", 3),
    "sw": ("Jambo!", 2), "no": ("Hei!", 1), "is": ("Halló!", 2), "ca": ("Hola!", 2),
    "gl": ("Ola!", 2), "eu": ("Kaixo!", 2), "cy": ("Helo!", 2), "sr": ("Здраво!", 2),
    "bs": ("Zdravo!", 2), "be": ("Прывітанне!", 4), "kk": ("Сәлем!", 2), "az": ("Salam!", 2),
    "hy": ("Բարև!", 2), "ka": ("გამარჯობა!", 4), "ne": ("नमस्ते!", 3), "si": ("ආයුබෝවන්!", 4),
    "km": ("សួស្តី!", 2), "my": ("မင်္ဂလာပါ!", 4), "am": ("ሰላም!", 2), "af": ("Hallo!", 2),
    "yo": ("Báwo!", 2), "haw": ("Aloha!", 3), "la": ("Salve!", 2), "mi": ("Kia ora!", 3),
  ]

  // MARK: Practice lines (#5462)

  /// The line Practice asks the person to say, in the language they dictate in (#5462).
  struct PracticeLine: Equatable {
    /// The `LanguageCatalog` code the line is written in.
    let code: String
    let text: String
  }

  /// The English line, and the fallback when no other line fits.
  static let englishPracticeLine = PracticeLine(
    code: "en", text: "“Um, I think we should, uh, meet tomorrow morning.”")

  /// Locked: that language's line. Automatic, or no choice yet: the Mac's language. Each code is
  /// tried exactly, then by its base code (a Bokmål Mac reports `nb`, the catalog has `no`).
  /// Anything else: English. The words around the line stay in the interface language.
  static func practiceLine(for mode: LanguageMode?, macCode: String?) -> PracticeLine {
    let code: String?
    switch mode {
    case .locked(let locked)?: code = locked
    case .auto?, nil: code = macCode.map { macCodeAliases[$0] ?? $0 }
    }
    for candidate in [code, LanguageNormalizer.baseCode(code)] {
      guard let candidate else { continue }
      if candidate == "en" { return englishPracticeLine }
      if let text = practiceLines[candidate] { return PracticeLine(code: candidate, text: text) }
    }
    return englishPracticeLine
  }

  /// Mac language codes the catalog spells differently (macOS says `fil` and `jv`).
  private static let macCodeAliases = ["fil": "tl", "jv": "jw"]

  /// One spoken line per `LanguageCatalog.all` language except English (`englishPracticeLine`):
  /// "I think we should meet tomorrow morning" with two of that language's own hesitation
  /// sounds, so AI polish has something visible to clean. Never translated through the interface
  /// catalog: the line IS the dictation language. Machine-written and checked by GPT and Gemini
  /// (two rounds, 2026-12-18); not native-reviewed. German and Spanish keep the wording they
  /// shipped with in the interface catalog. French opens with "Hum", not "Euh": Parakeet heard a
  /// spoken opening "euh" as the word "eux", which AI polish kept (live take, 2026-12-18).
  static let practiceLines: [String: String] = [
    "af": "“Uhm, ek dink ons moet, uh, mekaar môreoggend sien.”",  // Afrikaans
    "am": "«እም፣ ነገ ጠዋት፣ እ…፣ ብንገናኝ ጥሩ ይመስለኛል።»",  // Amharic
    "ar": "«أمم، أعتقد أن علينا، يعني، أن نلتقي صباح الغد.»",  // Arabic
    "as": "“উম, মই ভাবোঁ আমি, আ…, কাইলৈ পুৱা লগ হোৱা উচিত।”",  // Assamese
    "az": "«Hmm, məncə, biz, eee, sabah səhər görüşməliyik.»",  // Azerbaijani
    "ba": "«Мм, минеңсә, беҙгә, э-э, иртәгә иртән осрашырға кәрәк.»",  // Bashkir
    "be": "«Эм, я думаю, нам трэба, э-э, сустрэцца заўтра раніцай.»",  // Belarusian
    "bg": "„Ъм, мисля, че трябва, ъъ, да се срещнем утре сутринта.“",  // Bulgarian
    "bn": "“উম, আমার মনে হয় আমাদের, ইয়ে, কাল সকালে দেখা করা উচিত।”",  // Bengali
    "bo": "“ཨཱ། ང་ཚོ་ཨེ་ནི་སང་ཉིན་ཞོགས་པ་ཐུག་ན་ཡག་པོ་འདུག་བསམ་གྱི་འདུག”",  // Tibetan
    "br": "«\u{00A0}Euh, d’am soñj e tlefemp, euh, en em gavout warc’hoazh vintin.\u{00A0}»",  // Breton
    "bs": "„Hm, mislim da bismo se trebali, ovaj, naći sutra ujutro.“",  // Bosnian
    "ca": "«Ehm, crec que, eh, hauríem de quedar demà al matí.»",  // Catalan
    "cs": "„Hmm, myslím, že bychom se měli, eee, sejít zítra ráno.“",  // Czech
    "cy": "“Ym, dw i’n meddwl y dylen ni, ym, gwrdd bore fory.”",  // Welsh
    "da": "»Øh, jeg synes, vi skal, øhm, mødes i morgen tidlig.«",  // Danish
    "de": "„Ähm, ich glaube, wir sollten uns, äh, morgen früh treffen.“",  // German
    "el": "«Εμ, νομίζω ότι πρέπει, εε, να βρεθούμε αύριο το πρωί.»",  // Greek
    "es": "“Eh, creo que deberíamos, eh, reunirnos mañana por la mañana.”",  // Spanish
    "et": "„Ee, ma arvan, et me peaksime, ää, homme hommikul kokku saama.“",  // Estonian
    "eu": "“Ba, uste dut, ee, bihar goizean elkartu beharko genukeela.”",  // Basque
    "fa": "«اِمم، فکر می‌کنم باید، اِ…، فردا صبح همدیگه رو ببینیم.»",  // Persian
    "fi": "”Öö, mun mielestä meidän pitäis, tota, nähdä huomenna aamulla.”",  // Finnish
    "fo": "“Øhm, eg haldi, at vit skulu, øh, hittast tíðliga í morgin.”",  // Faroese
    "fr": "«\u{00A0}Hum, je pense qu’on devrait, euh, se retrouver demain matin.\u{00A0}»",  // French
    "gl": "“Ehm, creo que deberiamos, eh, quedar mañá pola mañá.”",  // Galician
    "gu": "“હમ્મ, મને લાગે છે કે આપણે, અ…, કાલે સવારે મળવું જોઈએ.”",  // Gujarati
    "ha": "“Hmm, ina ganin, eee, ya kamata mu haɗu gobe da safe.”",  // Hausa
    "haw": "“ʻŪ, manaʻo au, ʻē, e hui kākou i ke kakahiaka ʻapōpō.”",  // Hawaiian
    "he": "“אממ, נראה לי שכדאי שניפגש, אה, מחר בבוקר.”",  // Hebrew
    "hi": "“हम्म, मुझे लगता है कि हमें, अ…, कल सुबह मिलना चाहिए।”",  // Hindi
    "hr": "„Hm, mislim da bismo se trebali, ovaj, naći sutra ujutro.“",  // Croatian
    "ht": "“Emm, mwen panse nou ta dwe, ee, rankontre demen maten.”",  // Haitian Creole
    "hu": "„Ööö, szerintem, hmm, holnap reggel kéne találkoznunk.”",  // Hungarian
    "hy": "«Ըմ, կարծում եմ, որ մենք, ըըը, պետք է վաղը առավոտյան հանդիպենք։»",  // Armenian
    "id": "“Emm, menurut saya kita, eee, sebaiknya ketemu besok pagi.”",  // Indonesian
    "is": "„Öö, ég held að við ættum að hittast, sko, í fyrramálið.“",  // Icelandic
    "it": "«Mmm, penso che dovremmo, ehm, vederci domani mattina.»",  // Italian
    "ja": "「えーと、明日の朝、あのー、会ったほうがいいと思います。」",  // Japanese
    "jw": "“Emm, miturutku apike awake dhewe, eee, ketemu sesuk esuk.”",  // Javanese
    "ka": "„მმმ, ვფიქრობ, რომ, ისა, ხვალ დილით უნდა შევხვდეთ.“",  // Georgian
    "kk": "«Ммм, менің ойымша, біз, э-э, ертең таңертең кездесуіміз керек.»",  // Kazakh
    "km": "«អឹម ខ្ញុំគិតថាយើងគួរតែ អឺ ជួបគ្នានៅព្រឹកស្អែក។»",  // Khmer
    "kn": "“ಅಂ, ನಾವು, ಅ…, ನಾಳೆ ಬೆಳಿಗ್ಗೆ ಭೇಟಿಯಾಗಬೇಕು ಅಂತ ನನಗೆ ಅನ್ಸುತ್ತೆ.”",  // Kannada
    "ko": "“음, 우리 내일 아침에, 어, 만나는 게 좋을 것 같아요.”",  // Korean
    "la": "“Ehem, puto nos, hm, cras mane convenire debere.”",  // Latin
    "lb": "„Äh, ech mengen, mir sollten eis, ähm, muer de Moien treffen.“",  // Luxembourgish
    "ln": "“Mmm, nakanisi tosengeli, e…, kokutana lobi na ntongo.”",  // Lingala
    "lo": "“ອືມ ຂ້ອຍຄິດວ່າເຮົາຄວນ ເອີ ພໍ້ກັນມື້ອື່ນຕອນເຊົ້າ”",  // Lao
    "lt": "„Ee, manau, kad turėtume, mm, susitikti rytoj ryte.“",  // Lithuanian
    "lv": "„Ēē, man liekas, mums vajadzētu, nu, satikties rīt no rīta.“",  // Latvian
    "mg": "“Mmm, heveriko fa tokony, ee, hihaona rahampitso maraina isika.”",  // Malagasy
    "mi": "“Ā, ki tōku whakaaro, me tūtaki tātou, ē, āpōpō i te ata.”",  // Māori
    "mk": "„Ммм, мислам дека треба, еее, да се сретнеме утре наутро.“",  // Macedonian
    "ml": "“ഉം, നമ്മൾ, അ…, നാളെ രാവിലെ കാണണമെന്ന് എനിക്ക് തോന്നുന്നു.”",  // Malayalam
    "mn": "“Ммм, бид, ээ, маргааш өглөө уулзах хэрэгтэй гэж бодож байна.”",  // Mongolian
    "mr": "“अं, मला वाटतं आपण, अ…, उद्या सकाळी भेटायला हवं.”",  // Marathi
    "ms": "“Emm, saya rasa kita patut, err, berjumpa esok pagi.”",  // Malay
    "mt": "“Mmm, naħseb li għandna, ehm, niltaqgħu għada filgħodu.”",  // Maltese
    "my": "“အင်း၊ မနက်ဖြန် မနက်၊ အဲ၊ တွေ့သင့်တယ်လို့ ထင်တယ်။”",  // Burmese
    "ne": "“उम, मलाई लाग्छ हामीले, अ…, भोलि बिहान भेट्नुपर्छ।”",  // Nepali
    "nl": "“Eh, ik denk dat we, ehm, morgenochtend moeten afspreken.”",  // Dutch
    "nn": "«Ehm, eg trur vi burde, eh, møtast i morgon tidleg.»",  // Norwegian Nynorsk
    "no": "«Eh, jeg tror vi burde, ehm, møtes i morgen tidlig.»",  // Norwegian Bokmål
    "oc": "«\u{00A0}Mmm, pensi que nos caldriá, èh, nos trobar deman de matin.\u{00A0}»",  // Occitan
    "pa": "“ਉਮ, ਮੈਨੂੰ ਲੱਗਦਾ ਹੈ ਕਿ ਸਾਨੂੰ, ਅ…, ਕੱਲ੍ਹ ਸਵੇਰੇ ਮਿਲਣਾ ਚਾਹੀਦਾ ਹੈ।”",  // Punjabi
    "pl": "„Yyy, myślę, że powinniśmy się, eee, spotkać jutro rano.”",  // Polish
    "ps": "«امم، زما په خیال، موږ باید، اَ…، سبا سهار سره ووینو.»",  // Pashto
    "pt": "“Hum, acho que deveríamos, ãh, nos encontrar amanhã de manhã.”",  // Portuguese
    "ro": "„Mmm, cred că ar trebui, ăăă, să ne vedem mâine dimineață.”",  // Romanian
    "ru": "«Эм, я думаю, нам надо, э-э, встретиться завтра утром.»",  // Russian
    "sa": "“अम्, मन्ये वयं, अ…, श्वः प्रातः मिलेम।”",  // Sanskrit
    "sd": "«امم، منهنجي خيال ۾ اسان کي، آ…، سڀاڻي صبح ملڻ گهرجي.»",  // Sindhi
    "si": "“ම්ම්, මට හිතෙන්නේ අපි, අ…, හෙට උදේ හමුවෙන්න ඕනේ.”",  // Sinhala
    "sk": "„Hmm, myslím, že by sme sa mali, eee, stretnúť zajtra ráno.“",  // Slovak
    "sl": "»Eee, mislim, da bi se morali, hmm, dobiti jutri zjutraj.«",  // Slovenian
    "sn": "“Mmm, ndinofunga kuti tinofanira, aaa, kusangana mangwana mangwanani.”",  // Shona
    "so": "“Ee, waxaan filayaa inaynu, ee…, kulanno berri subax.”",  // Somali
    "sq": "“Ëm, mendoj se duhet, ëëë, të takohemi nesër në mëngjes.”",  // Albanian
    "sr": "„Хм, мислим да би требало да се, овај, нађемо сутра ујутру.“",  // Serbian
    "su": "“Euh, sigana urang kudu, emh, papanggih isukan isuk-isuk.”",  // Sundanese
    "sv": "”Öh, jag tycker att vi borde, eh, ses i morgon bitti.”",  // Swedish
    "sw": "“Mmm, nadhani tunapaswa, yaani, kukutana kesho asubuhi.”",  // Swahili
    "ta": "“ம்ம், நாம, வந்து, நாளைக்கு காலையில சந்திக்கணும்னு நினைக்கிறேன்.”",  // Tamil
    "te": "“మ్మ్, మనం, అ…, రేపు ఉదయం కలిస్తే బాగుంటుందని అనిపిస్తోంది.”",  // Telugu
    "tg": "«Ммм, ба фикрам, мо бояд, э-э, пагоҳ саҳар вохӯрем.»",  // Tajik
    "th": "“เอ่อ คิดว่าเรา อืม น่าจะเจอกันพรุ่งนี้เช้านะ”",  // Thai
    "tk": "“Hmm, meniň pikirimçe, biz, e-e, ertir irden duşuşmaly.”",  // Turkmen
    "tl": "“Ah, sa tingin ko, ano, dapat tayong magkita bukas ng umaga.”",  // Tagalog
    "tr": "“Iıı, bence yarın sabah, eee, buluşmalıyız.”",  // Turkish
    "tt": "«Мм, минемчә, безгә, э-э, иртәгә иртән очрашырга кирәк.»",  // Tatar
    "uk": "«Ем, я думаю, нам треба, е-е, зустрітися завтра вранці.»",  // Ukrainian
    "ur": "“اممم، میرا خیال ہے کہ ہمیں، آ…، کل صبح ملنا چاہیے۔”",  // Urdu
    "uz": "“Hmm, menimcha, biz, e-e, ertaga ertalab uchrashishimiz kerak.”",  // Uzbek
    "vi": "“Ừm, tôi nghĩ là chúng ta, ờ, nên gặp nhau sáng mai.”",  // Vietnamese
    "yi": "„עם, איך מיין, מיר דאַרפֿן, ע…, זיך טרעפֿן מאָרגן אין דער פֿרי.“",  // Yiddish
    "yo": "“Mmm, mo rò pé ó yẹ ká pàdé, ẹ̀ẹ̀, ní àárọ̀ ọ̀la.”",  // Yoruba
    "yue": "「嗯，我覺得我哋，呃，聽朝見面好啲。」",  // Cantonese
    "zh": "“嗯，我觉得我们，呃，明天早上见个面吧。”",  // Chinese (Mandarin)
  ]

  // MARK: Matching internals

  private static func fold(_ text: String) -> String {
    SearchText.normalize(text).split(separator: " ").joined(separator: " ")
  }

  private static func names(of entry: LanguageCatalog.Entry) -> [String] {
    var seen = Set<String>()
    let spellings = [entry.englishName, entry.displayName, entry.nativeName]
      + (aliases[entry.code] ?? [])
    return spellings.map(fold).filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  /// Other names people type for a catalog language (the approved mockup's extra spellings),
  /// keyed by `LanguageCatalog` code: metadata on the catalog's own entries, never a language
  /// the catalog lacks.
  static let aliases: [String: [String]] = [
    "ar": ["arabi"],
    "az": ["azeri"],
    "bn": ["bangla"],
    "cs": ["cesky", "tschechisch"],
    "de": ["aleman", "alemán", "allemand", "tedesco"],
    "el": ["ellinika"],
    "en": ["eng", "inglés", "ingles", "anglais", "englisch", "american", "british"],
    "es": ["castellano", "espanol", "espagnol", "spanisch"],
    "fa": ["farsi", "dari"],
    "fr": ["francais", "francés", "frances", "französisch"],
    "haw": ["olelo"],
    "he": ["ivrit"],
    "hi": ["hindustani"],
    "id": ["bahasa"],
    "it": ["italien", "italienisch"],
    "ja": ["nihongo"],
    "km": ["cambodian"],
    "ko": ["hangul"],
    "mi": ["te", "reo"],
    "ms": ["melayu"],
    "my": ["myanmar"],
    "nl": ["flemish", "vlaams", "hollands"],
    "no": ["bokmal", "nynorsk"],
    "pa": ["panjabi"],
    "pl": ["polnisch"],
    "pt": ["portugues", "brazilian", "brasileiro", "portugais"],
    "ro": ["romana", "moldovan"],
    "ru": ["russkiy", "russisch"],
    "si": ["sinhalese"],
    "sk": ["slovencina"],
    "sl": ["slovene"],
    "sr": ["srpski"],
    "tl": ["filipino", "pilipino"],
    "tr": ["turkce"],
    "uk": ["ukrainska"],
    "vi": ["tieng", "viet"],
    "yue": ["guangdonghua", "广东话"],
    "zh": ["mandarin", "putonghua", "zhongwen", "普通话"],
  ]

  private static func score(query: String, name: String, code: String) -> Double? {
    if name == query || (query.count >= 2 && query == code) { return 0 }
    if query.count >= 2, name.hasPrefix(query) {
      return 1 + Double(name.count - query.count) / 100
    }
    guard query.count >= 4 else { return nil }
    let limit = query.count >= 7 ? 2 : 1
    let prefixLength = max(query.count, min(name.count, query.count + 1))
    let distance = min(
      SearchText.editDistance(query, String(name.prefix(prefixLength)), limit: limit),
      SearchText.editDistance(query, name, limit: limit))
    return distance <= limit ? 2 + Double(distance) : nil
  }
}
