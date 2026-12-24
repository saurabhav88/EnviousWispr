package enum PersonalMailHosts {
  /// Mail services where people hold personal mailboxes, so a name before one is a mailbox far
  /// more often than not.
  package static let all: Set<String> = Set(
    ("gmail.com googlemail.com yahoo.com yahoo.co.uk ymail.com hotmail.com hotmail.co.uk "
      + "outlook.com live.com msn.com icloud.com me.com mac.com aol.com proton.me "
      + "protonmail.com pm.me fastmail.com hey.com gmx.com gmx.de gmx.net web.de t-online.de "
      + "mail.com zoho.com comcast.net verizon.net btinternet.com orange.fr wanadoo.fr "
      + "laposte.net sfr.fr libero.it uol.com.br bol.com.br terra.com.br wp.pl o2.pl onet.pl "
      + "interia.pl mail.ru yandex.ru qq.com 163.com naver.com rediffmail.com")
      .split(separator: " ").map(String.init))
}
