import MailCredentials
import MailModel

/// Server settings of well-known providers, so that adding an account needs only an address
/// and a password.
struct ProviderPreset: Hashable, Sendable {
  /// The name used on the command line (`--provider gmail`).
  var name: String
  /// The name shown to people.
  var title: String
  var kind: ProviderKind
  var incomingHost: String
  /// The outgoing (SMTP) server as the provider documents it for mail clients.
  var outgoingHost: String
  var outgoingPort: Int
  var outgoingSecurity: ConnectionSecurity
  /// Address domains that belong to this provider.
  var domains: [String]
  /// Whether the provider needs an app password (rather than the account's password) for IMAP.
  var usesAppPassword: Bool
  /// What to tell someone whose password was rejected.
  var signInHint: String?

  static let gmail = ProviderPreset(
    name: "gmail", title: "Gmail", kind: .gmail, incomingHost: "imap.gmail.com",
    outgoingHost: "smtp.gmail.com", outgoingPort: 465, outgoingSecurity: .tls,
    domains: ["gmail.com", "googlemail.com"],
    usesAppPassword: true,
    signInHint:
      "Gmail needs an app password (Google Account > Security > 2-Step Verification > App "
      + "passwords), not the account's password, and IMAP must be on in Gmail's settings.")

  static let iCloud = ProviderPreset(
    name: "icloud", title: "iCloud Mail", kind: .iCloud, incomingHost: "imap.mail.me.com",
    // Apple documents port 587 with "SSL required"; on 587 that is STARTTLS.
    outgoingHost: "smtp.mail.me.com", outgoingPort: 587, outgoingSecurity: .startTLS,
    domains: ["icloud.com", "me.com", "mac.com"],
    usesAppPassword: true,
    signInHint:
      "iCloud Mail needs an app-specific password (account.apple.com > Sign-In and Security > "
      + "App-Specific Passwords). The user name is the address without @icloud.com for some "
      + "accounts; try --username.")

  static let yandex = ProviderPreset(
    name: "yandex", title: "Yandex Mail", kind: .yandex, incomingHost: "imap.yandex.com",
    outgoingHost: "smtp.yandex.com", outgoingPort: 465, outgoingSecurity: .tls,
    domains: ["yandex.ru", "yandex.com", "ya.ru", "yandex.by", "yandex.kz", "yandex.ua"],
    usesAppPassword: true,
    signInHint:
      "Yandex Mail needs an app password (Yandex ID > Security > App passwords) and IMAP "
      + "access turned on in the mail settings.")

  static let mailRu = ProviderPreset(
    name: "mailru", title: "Mail.ru", kind: .mailRu, incomingHost: "imap.mail.ru",
    outgoingHost: "smtp.mail.ru", outgoingPort: 465, outgoingSecurity: .tls,
    domains: ["mail.ru", "bk.ru", "inbox.ru", "list.ru"],
    usesAppPassword: true,
    signInHint:
      "Mail.ru needs a password for external applications (Account settings > Security > "
      + "Passwords for external applications).")

  static let fastmail = ProviderPreset(
    name: "fastmail", title: "Fastmail", kind: .fastmail, incomingHost: "imap.fastmail.com",
    outgoingHost: "smtp.fastmail.com", outgoingPort: 465, outgoingSecurity: .tls,
    domains: ["fastmail.com", "fastmail.fm"],
    usesAppPassword: true,
    signInHint: "Fastmail needs an app password (Settings > Privacy & Security > App passwords).")

  /// Every preset, in the order help lists them.
  static let all: [ProviderPreset] = [gmail, iCloud, yandex, mailRu, fastmail]

  /// The preset named `name` (case-insensitive).
  static func named(_ name: String) -> ProviderPreset? {
    all.first { $0.name == name.lowercased() }
  }

  /// The preset whose domains include the domain of `email`.
  static func matching(email: String) -> ProviderPreset? {
    guard let at = email.lastIndex(of: "@") else { return nil }
    let domain = email[email.index(after: at)...].lowercased()
    return all.first { $0.domains.contains(domain) }
  }

  /// The outgoing server settings for an account signing in as `username`.
  func outgoing(username: String) -> ServerSettings {
    ServerSettings(
      host: outgoingHost, port: outgoingPort, security: outgoingSecurity, username: username)
  }

  /// Outgoing settings that are not set (an empty host), for a server without a preset:
  /// sending (stage 3) will ask for them instead of trusting a guess.
  static func notSet(username: String) -> ServerSettings {
    ServerSettings(host: "", port: 0, security: .tls, username: username)
  }

  /// The secret to store for a password typed for this provider.
  func secret(_ password: String) -> AccountSecret {
    usesAppPassword ? .appPassword(password) : .password(password)
  }
}
