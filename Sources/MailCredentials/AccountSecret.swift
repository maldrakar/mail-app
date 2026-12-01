import Foundation

/// The secret an account signs in with. Stored only in a ``CredentialStore`` (0012).
///
/// The secret never appears in `description`, `debugDescription`, string interpolation,
/// `dump` or other `Mirror`-based output, and the type is deliberately not `Codable`: encoding it
/// by accident (into settings, logs, iCloud) is impossible. Credential stores in this package
/// serialise it through ``keychainData()``, a package-only API.
public enum AccountSecret: Equatable, Sendable {
  /// The account's password.
  case password(String)
  /// An app-specific password (iCloud, Mail.ru, Gmail without OAuth, Yahoo). Signs in like a
  /// password; kept apart so the apps can say which one the user must enter.
  case appPassword(String)
  /// OAuth 2.0 tokens obtained by the app's sign-in flow.
  case oauth(OAuthTokens)

  /// What kind of secret this is, without the secret.
  public var kind: Kind {
    switch self {
    case .password: .password
    case .appPassword: .appPassword
    case .oauth: .oauth
    }
  }

  /// The kind of an ``AccountSecret``.
  public enum Kind: String, Hashable, Sendable, CaseIterable {
    /// ``AccountSecret/password(_:)``.
    case password
    /// ``AccountSecret/appPassword(_:)``.
    case appPassword
    /// ``AccountSecret/oauth(_:)``.
    case oauth
  }
}

/// OAuth 2.0 tokens. Like ``AccountSecret``, never printed and not `Codable`.
public struct OAuthTokens: Equatable, Sendable {
  /// The access token sent to the server.
  public var accessToken: String
  /// The refresh token, when the provider issued one.
  public var refreshToken: String?
  /// When the access token expires, when known.
  public var expiresAt: Date?

  /// Creates tokens.
  public init(accessToken: String, refreshToken: String? = nil, expiresAt: Date? = nil) {
    self.accessToken = accessToken
    self.refreshToken = refreshToken
    self.expiresAt = expiresAt
  }
}

// MARK: - Redaction

extension AccountSecret: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  /// The kind only, for example `AccountSecret.password(<redacted>)`.
  public var description: String { "AccountSecret.\(kind.rawValue)(<redacted>)" }

  public var debugDescription: String { description }

  public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .enum) }
}

extension OAuthTokens: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  /// No token; only whether a refresh token is present and the expiry date.
  public var description: String {
    "OAuthTokens(<redacted>, refresh token: \(refreshToken == nil ? "no" : "<redacted>"), "
      + "expires: \(expiresAt.map { "\($0)" } ?? "unknown"))"
  }

  public var debugDescription: String { description }

  public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

// MARK: - Serialisation for credential stores

extension AccountSecret {
  /// The secret as bytes for a credential store item (JSON with a format version).
  package func keychainData() -> Data {
    let stored: StoredSecret =
      switch self {
      case .password(let value): StoredSecret(kind: .password, value: value)
      case .appPassword(let value): StoredSecret(kind: .appPassword, value: value)
      case .oauth(let tokens):
        StoredSecret(
          kind: .oauth, value: tokens.accessToken, refreshToken: tokens.refreshToken,
          expiresAt: tokens.expiresAt?.timeIntervalSince1970)
      }
    // Encoding a struct of strings and numbers cannot fail.
    return (try? JSONEncoder().encode(stored)) ?? Data()
  }

  /// Reads bytes written by ``keychainData()``; `nil` when they are not such bytes.
  package init?(keychainData data: Data) {
    guard let stored = try? JSONDecoder().decode(StoredSecret.self, from: data),
      stored.version == StoredSecret.currentVersion
    else { return nil }
    switch stored.kind {
    case .password: self = .password(stored.value)
    case .appPassword: self = .appPassword(stored.value)
    case .oauth:
      self = .oauth(
        OAuthTokens(
          accessToken: stored.value, refreshToken: stored.refreshToken,
          expiresAt: stored.expiresAt.map { Date(timeIntervalSince1970: $0) }))
    }
  }
}

/// The stored form of a secret. Private to this file: nothing else can encode a secret.
private struct StoredSecret: Codable {
  static let currentVersion = 1

  var version = Self.currentVersion
  var kind: AccountSecret.Kind
  var value: String
  var refreshToken: String?
  var expiresAt: TimeInterval?

  init(
    kind: AccountSecret.Kind, value: String, refreshToken: String? = nil,
    expiresAt: TimeInterval? = nil
  ) {
    self.kind = kind
    self.value = value
    self.refreshToken = refreshToken
    self.expiresAt = expiresAt
  }
}

extension AccountSecret.Kind: Codable {}
