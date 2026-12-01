/// A mail account and its connection settings.
///
/// It never holds a password, app password or token: credentials live only in the Keychain.
public struct Account: Identifiable, Hashable, Sendable {
  /// The stable identifier of the account.
  public var id: AccountID
  /// The name shown for the account in the apps.
  public var displayName: String
  /// The account's primary email address.
  public var emailAddress: String
  /// Which kind of provider serves the account.
  public var providerKind: ProviderKind
  /// The server that mail is read from.
  public var incoming: ServerSettings
  /// The server that mail is sent through.
  public var outgoing: ServerSettings
  /// How long downloaded message bodies are kept on the device.
  public var bodyRetention: BodyRetention

  /// Creates an account value.
  public init(
    id: AccountID = AccountID(),
    displayName: String,
    emailAddress: String,
    providerKind: ProviderKind,
    incoming: ServerSettings,
    outgoing: ServerSettings,
    bodyRetention: BodyRetention = .default
  ) {
    self.id = id
    self.displayName = displayName
    self.emailAddress = emailAddress
    self.providerKind = providerKind
    self.incoming = incoming
    self.outgoing = outgoing
    self.bodyRetention = bodyRetention
  }
}

/// The kind of provider behind an account.
///
/// It is an open set of string values so that new providers can be added without changing
/// stored data.
public struct ProviderKind: RawRepresentable, Hashable, Sendable, Codable {
  /// The stored string value.
  public let rawValue: String

  /// Wraps a stored string value.
  public init(rawValue: String) {
    self.rawValue = rawValue
  }

  /// A generic IMAP and SMTP server.
  public static let genericIMAP = ProviderKind(rawValue: "genericIMAP")
  /// Google (Gmail).
  public static let gmail = ProviderKind(rawValue: "gmail")
  /// Microsoft (Outlook.com, Microsoft 365).
  public static let microsoft = ProviderKind(rawValue: "microsoft")
  /// Apple iCloud Mail.
  public static let iCloud = ProviderKind(rawValue: "iCloud")
  /// Yahoo Mail.
  public static let yahoo = ProviderKind(rawValue: "yahoo")
  /// Fastmail.
  public static let fastmail = ProviderKind(rawValue: "fastmail")
  /// Yandex Mail.
  public static let yandex = ProviderKind(rawValue: "yandex")
  /// Mail.ru.
  public static let mailRu = ProviderKind(rawValue: "mailRu")
}

/// How to reach one server of an account.
public struct ServerSettings: Hashable, Sendable {
  /// The host name.
  public var host: String
  /// The TCP port.
  public var port: Int
  /// How the connection is secured.
  public var security: ConnectionSecurity
  /// The user name to sign in with. The secret that goes with it lives in the Keychain.
  public var username: String

  /// Creates server settings.
  public init(host: String, port: Int, security: ConnectionSecurity, username: String) {
    self.host = host
    self.port = port
    self.security = security
    self.username = username
  }
}

/// How a connection to a server is secured.
public enum ConnectionSecurity: String, Hashable, Sendable, Codable, CaseIterable {
  /// TLS from the first byte (implicit TLS).
  case tls
  /// A plain connection upgraded with STARTTLS.
  case startTLS
  /// No encryption. Only for local test servers.
  case none
}

/// How long downloaded message bodies are kept on the device. Headers are always kept.
public enum BodyRetention: Hashable, Sendable {
  /// Keep bodies of messages received in the last given number of days (at least 1).
  case days(Int)
  /// Keep every downloaded body.
  case keepEverything

  /// The default: 90 days.
  public static let `default` = BodyRetention.days(90)
}
