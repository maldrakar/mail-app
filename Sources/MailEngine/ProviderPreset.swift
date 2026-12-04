import MailCredentials
import MailModel

/// Server settings of well-known providers, so that adding an account needs only an address
/// and a password. Shared by the command-line client and the apps.
public struct ProviderPreset: Hashable, Sendable {
  /// The name used on the command line (`--provider gmail`), stable and lower case.
  public var name: String
  /// The name shown to people.
  public var title: String
  public var kind: ProviderKind
  public var incomingHost: String
  /// The outgoing (SMTP) server as the provider documents it for mail clients.
  public var outgoingHost: String
  public var outgoingPort: Int
  public var outgoingSecurity: ConnectionSecurity
  /// Address domains that belong to this provider.
  public var domains: [String]
  /// Whether the provider needs an app password (rather than the account's password) for IMAP.
  public var usesAppPassword: Bool
  /// What to tell someone whose password was rejected, about the password.
  public var passwordHint: String?
  /// What to tell them about the user name, for providers where it may differ from the address:
  /// one clause, without a final full stop, so that a client can add how to give one.
  public var userNameHint: String?

  /// What to tell someone whose password was rejected, in words that name no control or option
  /// of a particular client.
  public var signInHint: String? {
    hint(userName: userNameHint.map { "\($0)." })
  }

  /// The password hint followed by `userName`, when there is either.
  public func hint(userName: String?) -> String? {
    let parts = [passwordHint, userName].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: " ")
  }

  public static let gmail = ProviderPreset(
    name: "gmail", title: "Gmail", kind: .gmail, incomingHost: "imap.gmail.com",
    outgoingHost: "smtp.gmail.com", outgoingPort: 465, outgoingSecurity: .tls,
    domains: ["gmail.com", "googlemail.com"],
    usesAppPassword: true,
    passwordHint:
      "Gmail needs an app password (Google Account > Security > 2-Step Verification > App "
      + "passwords), not the account's password, and IMAP must be on in Gmail's settings.")

  public static let iCloud = ProviderPreset(
    name: "icloud", title: "iCloud Mail", kind: .iCloud, incomingHost: "imap.mail.me.com",
    // Apple documents port 587 with "SSL required"; on 587 that is STARTTLS.
    outgoingHost: "smtp.mail.me.com", outgoingPort: 587, outgoingSecurity: .startTLS,
    domains: ["icloud.com", "me.com", "mac.com"],
    usesAppPassword: true,
    passwordHint:
      "iCloud Mail needs an app-specific password (account.apple.com > Sign-In and Security > "
      + "App-Specific Passwords).",
    userNameHint: "The user name is the address without @icloud.com for some accounts")

  public static let yandex = ProviderPreset(
    name: "yandex", title: "Yandex Mail", kind: .yandex, incomingHost: "imap.yandex.com",
    outgoingHost: "smtp.yandex.com", outgoingPort: 465, outgoingSecurity: .tls,
    domains: ["yandex.ru", "yandex.com", "ya.ru", "yandex.by", "yandex.kz", "yandex.ua"],
    usesAppPassword: true,
    passwordHint:
      "Yandex Mail needs an app password (Yandex ID > Security > App passwords) and IMAP "
      + "access turned on in the mail settings.")

  public static let mailRu = ProviderPreset(
    name: "mailru", title: "Mail.ru", kind: .mailRu, incomingHost: "imap.mail.ru",
    outgoingHost: "smtp.mail.ru", outgoingPort: 465, outgoingSecurity: .tls,
    domains: ["mail.ru", "bk.ru", "inbox.ru", "list.ru"],
    usesAppPassword: true,
    passwordHint:
      "Mail.ru needs a password for external applications (Account settings > Security > "
      + "Passwords for external applications).")

  public static let fastmail = ProviderPreset(
    name: "fastmail", title: "Fastmail", kind: .fastmail, incomingHost: "imap.fastmail.com",
    outgoingHost: "smtp.fastmail.com", outgoingPort: 465, outgoingSecurity: .tls,
    domains: ["fastmail.com", "fastmail.fm"],
    usesAppPassword: true,
    passwordHint: "Fastmail needs an app password (Settings > Privacy & Security > App passwords).")

  /// Every preset, in the order help lists them.
  public static let all: [ProviderPreset] = [gmail, iCloud, yandex, mailRu, fastmail]

  /// The preset named `name` (case-insensitive).
  public static func named(_ name: String) -> ProviderPreset? {
    all.first { $0.name == name.lowercased() }
  }

  /// The preset whose domains include the domain of `email`.
  public static func matching(email: String) -> ProviderPreset? {
    guard let at = email.lastIndex(of: "@") else { return nil }
    let domain = email[email.index(after: at)...].lowercased()
    return all.first { $0.domains.contains(domain) }
  }

  /// The preset of a provider kind, when there is one.
  public static func of(_ kind: ProviderKind) -> ProviderPreset? {
    all.first { $0.kind == kind }
  }

  /// The outgoing server settings for an account signing in as `username`.
  public func outgoing(username: String) -> ServerSettings {
    ServerSettings(
      host: outgoingHost, port: outgoingPort, security: outgoingSecurity, username: username)
  }

  /// Outgoing settings that are not set (an empty host), for a server without a preset:
  /// sending (stage 3) will ask for them instead of trusting a guess.
  public static func notSet(username: String) -> ServerSettings {
    ServerSettings(host: "", port: 0, security: .tls, username: username)
  }

  /// The secret to store for a password typed for this provider.
  public func secret(_ password: String) -> AccountSecret {
    usesAppPassword ? .appPassword(password) : .password(password)
  }
}
