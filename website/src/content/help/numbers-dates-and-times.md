---
title: "Numbers, Dates and Times"
description: "How spoken numbers, money, dates, times, phone numbers, addresses and web addresses are written out."
category: "features"
section: "Text Processing"
order: 4
keywords: ["street address", "mailing address", "zip code", "numbers", "dates", "times", "money", "dollars", "percent", "phone number", "email address", "url", "version number", "ip address", "formatting numbers", "writes out numbers", "spelled out", "numbers come out as words", "web address wrong", "one twenty"]
related: ["spoken-punctuation-and-emoji", "how-text-gets-pasted-into-your-app"]
seeAlso: "spoken-text-formatting-dates-numbers-emails"
updated: 2026-12-27
deflection: "can_resolve"
---
EnviousWispr writes spoken numbers, money, dates, times, phone numbers, email addresses and web addresses the way you would type them, instead of spelling out every word you said. It is on from the moment you install the app, and there is nothing to configure.

### What do numbers, dates and times look like?

These examples are for English dictation.

| You say | You get |
|---|---|
| "six thousand two hundred thirty nine dollars" | $6,239 |
| "july eleventh twenty twenty six" | July 11, 2026 |
| "six fifty p m" | 6:50 PM |
| "eight two four six one nine six one seven five" | 824-619-6175 |
| "version two point five point zero" | version 2.5.0 |
| "one nine two dot one six eight dot one dot one" | 192.168.1.1 |
| "localhost colon three thousand" | localhost:3000 |
| "S dash one" | S-1 |
| "twenty twenty six dash nine dash twenty six" | 2026-09-26 |
| "john dot smith at gmail dot com" | john.smith@gmail.com |
| "hello at northwind dot com" | hello@northwind.com |
| "nine High Plains Road Shelton Connecticut zero six four eight four" | 9 High Plains Road, Shelton, Connecticut 06484 |

### Why are small numbers written as words?

In English, numbers below ten are written out as words, and numbers from ten upwards use digits. That follows the standard style used in most professional and general writing. A full street address is the exception: its house and apartment numbers are written as digits.

### How are street addresses written?

An English dictation of a US street address said in full, from the house number through the state and ZIP code, comes out with digits and commas, in the words you said. For example, "five twenty West Forty Fifth Street, apartment three ten, New York, New York one zero zero three six" becomes 520 West 45th Street, apartment 310, New York, New York 10036.

Street and state names are not shortened to postal abbreviations. An address without a state or a ZIP code is left as you spoke it. So is a ZIP code the speech engine misheard.

### How are web addresses written?

A web address said out loud comes out ready to use when it ends in a common ending such as .com, .org, .net or .io, or has several dots and a supported country-code ending, such as google.co.uk. It can start with "www" or "https colon slash slash", and it can have several dots, such as "docs dot example dot com" or "google dot co dot uk".

EnviousWispr also tidies the edges:

- A stray period at the end of the address is dropped. A real sentence period is kept.
- A leftover "dot" sitting beside an address that has already been joined up is folded into it.
- A garbled "h slash slash" from a half-heard "https" is repaired.

To dictate into a browser's address bar, see [How Text Gets Pasted Into Your App](/help/how-text-gets-pasted-into-your-app/).

### How are email addresses written?

Say the address with "at" and "dot", and EnviousWispr writes it with an @. This works whether AI polish is on or off. A first and last name can combine into one address, so "John Smith at gmail dot com" becomes johnsmith@gmail.com.

The app tries to tell an address apart from a sentence about a website or a work. "Watch Harry Potter at northwind dot com" keeps its "at". It will not get every case right, so check the address before you send it.

It also cannot hear a dot or an initial you do not say. If you need john.smith or jsmith and got something else, fix it by hand. With **Learn new words** on, EnviousWispr can use your corrected address next time.

### Why did "one twenty" stay as I said it?

Some phrases carry more than one meaning. "Meet at one twenty" is a time, whereas "paid one twenty" is an amount of money. EnviousWispr leaves ambiguous phrases as you spoke them rather than guessing which you meant.

### Does AI Polish change my formatted numbers?

Number formatting runs before any AI polish. If polish is switched off or hits an error, this formatted text is what gets pasted into your app. If polish runs successfully, the AI model may still reword it.

### Do numbers, dates and times work in other languages?

English has the broadest number-formatting rules. In other languages, the speech engine often writes numbers as digits itself, and EnviousWispr has additional rules for these cases:

| Language | Additional formatting |
|---|---|
| German | Percent signs after written numbers, postcode cleanup, phone numbers and recognised clock-time phrases. |
| French, Spanish, Italian and Portuguese | International phone numbers introduced by a plus sign or the language's word for plus, and recognised clock-time phrases. |
| Dutch | International phone numbers introduced by a plus sign or the word for plus, and recognised clock-time phrases, such as "We beginnen om half negen." becoming "We beginnen om 8.30." |
| Polish, Swedish and Ukrainian | International phone numbers introduced by a plus sign or the language's word for plus. |

These rules look for specific phone-number and time patterns. They do not convert every spoken number or date in these languages. For an international phone number, include the plus sign or spoken plus word and the country code.

Set your dictation language under **Dictation Settings** > **Engine** so EnviousWispr knows the language. Address, link and code cleanup also handles these:

- **Email addresses** with the local words for "at" and "dot", including names with accents. "maría punto lópez arroba gmail punto com" becomes maría.lópez@gmail.com. Czech works too, with "zavináč". If the speech engine drops the "at" word and writes a dot or hyphen instead, EnviousWispr can put the @ back for personal mail services. It can also do this for company addresses after phrases like "write to" or "my email is" in Spanish, Portuguese, French, Italian, German, Dutch and Polish.
- **Web addresses** with the local words for "dot", "slash" and "colon" in French, Spanish, Polish, Dutch, German, Russian, Portuguese and Italian. "beispiel Punkt de Schrägstrich hilfe" becomes beispiel.de/hilfe.
- **Codes** with a spoken dash between letters and a number. "S trattino 1" becomes S-1. A Dutch digit word after a Dutch dash word is also read in this code pattern, so "GPT streepje vier" becomes GPT-4.
- **Version numbers and IP addresses** with a spoken dot between digits. "2 Punkt 5 Punkt 0" becomes 2.5.0.
- **Dates** the speech engine wrote without leading zeros.

A word the speech engine misheard can prevent a match. Adding the right word to your custom words can help. A pattern the app does not recognise is left as it was transcribed.
