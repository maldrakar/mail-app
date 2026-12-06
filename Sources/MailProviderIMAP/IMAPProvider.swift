import MailCredentials
import MailIMAP
import MailModel
import MailProvider
import MailTransport

/// The IMAP implementation of ``MailProvider/MailProvider``, on top of `MailIMAP`.
///
/// Built from an account's incoming server settings and a credential store. It keeps neither a
/// connection nor the secret: ``openSession()`` reads the secret from the store, signs in with it
/// and drops it. Sign-in follows the secret's kind: a password or app password signs in with
/// `AUTHENTICATE PLAIN` or `LOGIN`, OAuth tokens with `OAUTHBEARER` or `XOAUTH2` (refreshing
/// tokens is the caller's job). Error descriptions never contain the secret.
///
/// TLS is always verified: the certificate chain against ``Options/trustRoots`` and the server's
/// name as `IMAPConfiguration.TLSOptions` describes. There is no way to turn this off.
///
/// One session is one IMAP connection; see ``MailProvider/MailProviderSession`` for its
/// lifetime. The provider never reconnects: after a connection-level failure the session reports
/// the classified error and has ended, and the caller decides when to open a new one.
public struct IMAPProvider: MailProvider {
  /// Connection limits and TLS trust.
  public struct Options: Hashable, Sendable {
    /// Which certificate authorities are trusted: the system's by default, or a self-hosted
    /// server's own (or a test server's) certificate.
    public var trustRoots: IMAPConfiguration.TrustRoots
    /// The name the certificate must carry, when it differs from the host; `nil` uses the host.
    public var tlsServerName: String?
    /// See `IMAPConfiguration.connectTimeout`.
    public var connectTimeout: Duration
    /// See `IMAPConfiguration.commandInactivityTimeout`.
    public var commandInactivityTimeout: Duration
    /// See `IMAPConfiguration.maximumResponseSize`.
    public var maximumResponseSize: Int

    /// Creates options with the IMAP layer's defaults.
    public init(
      trustRoots: IMAPConfiguration.TrustRoots = .system,
      tlsServerName: String? = nil,
      connectTimeout: Duration = .seconds(30),
      commandInactivityTimeout: Duration = .seconds(60),
      maximumResponseSize: Int = 1024 * 1024
    ) {
      self.trustRoots = trustRoots
      self.tlsServerName = tlsServerName
      self.connectTimeout = connectTimeout
      self.commandInactivityTimeout = commandInactivityTimeout
      self.maximumResponseSize = maximumResponseSize
    }
  }

  /// The account whose secret is used.
  public let accountID: AccountID
  /// The incoming server: host, port, security and user name.
  public let server: ServerSettings
  /// Connection limits and TLS trust.
  public let options: Options
  private let credentialStore: any CredentialStore
  /// Forces a cheaper-to-test way of computing changes (tests only).
  let changeStrategyLimit: ChangeStrategy?

  /// Creates a provider for an account's incoming server.
  public init(
    accountID: AccountID, server: ServerSettings, credentialStore: any CredentialStore,
    options: Options = Options()
  ) {
    self.init(
      accountID: accountID, server: server, credentialStore: credentialStore, options: options,
      changeStrategyLimit: nil)
  }

  /// Creates a provider for `account`'s incoming server.
  public init(
    account: Account, credentialStore: any CredentialStore, options: Options = Options()
  ) {
    self.init(
      accountID: account.id, server: account.incoming, credentialStore: credentialStore,
      options: options)
  }

  init(
    accountID: AccountID, server: ServerSettings, credentialStore: any CredentialStore,
    options: Options, changeStrategyLimit: ChangeStrategy?
  ) {
    self.accountID = accountID
    self.server = server
    self.options = options
    self.credentialStore = credentialStore
    self.changeStrategyLimit = changeStrategyLimit
  }

  public func openSession() async throws -> any MailProviderSession {
    try await openIMAPSession()
  }

  /// ``openSession()`` with the concrete session type.
  func openIMAPSession() async throws -> IMAPProviderSession {
    let configuration = try Mapping.configuration(server, options: options)
    let secret: AccountSecret
    do {
      guard let stored = try await credentialStore.secret(for: accountID) else {
        throw MailProviderError(
          .credentialsMissing, "no credential is stored for account \(accountID)",
          sessionEnded: true)
      }
      secret = stored
    } catch {
      throw ErrorClassification.classify(error).endingSession()
    }
    let secretForms = Redaction.forms(
      of: Mapping.sentSecret(secret), username: server.username, host: server.host,
      port: server.port)
    let connection: IMAPConnection
    var serverBye: String?
    do {
      connection = try await IMAPConnection.connect(configuration, serverBye: &serverBye)
    } catch {
      throw ErrorClassification.classify(
        error, removing: secretForms, during: "connecting", serverBye: serverBye
      )
      .endingSession()
    }
    do {
      try await connection.authenticate(
        Mapping.credentials(secret, username: server.username))
    } catch {
      let serverBye = await connection.serverBye
      await connection.close()
      throw ErrorClassification.classify(
        error, removing: secretForms, during: "signing in", serverBye: serverBye
      )
      .endingSession()
    }
    // Read after signing in: servers may announce more capabilities to a signed-in user.
    let writeSupport = WriteSupport(
      move: await connection.supportsMove ? .singleStep : .copyThenRemove,
      removesChosenMessages: await connection.supportsUIDPlus)
    return IMAPProviderSession(
      connection: connection, changeStrategyLimit: changeStrategyLimit,
      writeSupport: writeSupport, secrets: secretForms)
  }
}

extension MailProviderError {
  /// The same error, marked as having ended the session (for failures while opening one).
  func endingSession() -> MailProviderError {
    var error = self
    error.sessionEnded = true
    return error
  }
}
