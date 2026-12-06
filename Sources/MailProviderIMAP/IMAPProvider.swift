import MailCredentials
import MailIMAP
import MailModel
import MailProvider
import MailSMTP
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
/// Sending goes through the account's outgoing server with `MailSMTP`
/// (``submit(_:envelope:beforeCommitting:)``,
/// ``checkOutgoingServer()``), signing in with the outgoing secret (the separate one when set,
/// else the account's), verified as for IMAP; each call makes its own connection.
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
    /// The name the outgoing server's certificate must carry, when it differs from its host;
    /// `nil` uses the host.
    public var outgoingTLSServerName: String?
    /// See `IMAPConfiguration.connectTimeout`; also the outgoing server's connect timeout.
    public var connectTimeout: Duration
    /// See `IMAPConfiguration.commandInactivityTimeout`.
    public var commandInactivityTimeout: Duration
    /// See `IMAPConfiguration.maximumResponseSize`.
    public var maximumResponseSize: Int

    /// Creates options with the IMAP layer's defaults.
    public init(
      trustRoots: IMAPConfiguration.TrustRoots = .system,
      tlsServerName: String? = nil,
      outgoingTLSServerName: String? = nil,
      connectTimeout: Duration = .seconds(30),
      commandInactivityTimeout: Duration = .seconds(60),
      maximumResponseSize: Int = 1024 * 1024
    ) {
      self.trustRoots = trustRoots
      self.tlsServerName = tlsServerName
      self.outgoingTLSServerName = outgoingTLSServerName
      self.connectTimeout = connectTimeout
      self.commandInactivityTimeout = commandInactivityTimeout
      self.maximumResponseSize = maximumResponseSize
    }
  }

  /// The account whose secret is used.
  public let accountID: AccountID
  /// The incoming server: host, port, security and user name.
  public let server: ServerSettings
  /// The outgoing server; `nil` when the provider has none (every send then fails with
  /// ``MailProvider/OutgoingFailure/Reason/notConfigured``).
  public let outgoing: ServerSettings?
  /// The account's provider kind, for ``filesSentMessagesItself``; `nil` when unknown.
  public let providerKind: ProviderKind?
  /// Connection limits and TLS trust.
  public let options: Options
  private let credentialStore: any CredentialStore
  /// Forces a cheaper-to-test way of computing changes (tests only).
  let changeStrategyLimit: ChangeStrategy?
  /// How the outgoing server is reached (`MailSMTP`, or a stand-in in tests).
  let outgoingTransport: OutgoingTransport

  /// Creates a provider for an account's incoming server and, when given, its outgoing server.
  public init(
    accountID: AccountID, server: ServerSettings, outgoing: ServerSettings? = nil,
    providerKind: ProviderKind? = nil, credentialStore: any CredentialStore,
    options: Options = Options()
  ) {
    self.init(
      accountID: accountID, server: server, outgoing: outgoing, providerKind: providerKind,
      credentialStore: credentialStore, options: options, changeStrategyLimit: nil)
  }

  /// Creates a provider for `account`'s incoming and outgoing servers.
  public init(
    account: Account, credentialStore: any CredentialStore, options: Options = Options()
  ) {
    self.init(
      accountID: account.id, server: account.incoming, outgoing: account.outgoing,
      providerKind: account.providerKind, credentialStore: credentialStore, options: options)
  }

  init(
    accountID: AccountID, server: ServerSettings, outgoing: ServerSettings? = nil,
    providerKind: ProviderKind? = nil, credentialStore: any CredentialStore, options: Options,
    changeStrategyLimit: ChangeStrategy?, outgoingTransport: OutgoingTransport = .smtp
  ) {
    self.accountID = accountID
    self.server = server
    self.outgoing = outgoing
    self.providerKind = providerKind
    self.options = options
    self.credentialStore = credentialStore
    self.changeStrategyLimit = changeStrategyLimit
    self.outgoingTransport = outgoingTransport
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

// MARK: - Sending

extension IMAPProvider {
  public var filesSentMessagesItself: Bool { providerKind?.filesSentMessagesItself ?? false }

  /// `beforeCommitting` is SMTP's moment before the end-of-data terminator.
  public func submit(
    _ message: OutgoingMessageFile, envelope: SubmissionEnvelope,
    beforeCommitting: @Sendable () async throws -> Void
  ) async -> SubmissionResult {
    let prepared: PreparedOutgoing
    do {
      prepared = try await prepareOutgoing()
    } catch {
      return SubmissionResult(outcome: .notSent(error), server: nil)
    }
    let (outcome, info) = await outgoingTransport.send(
      prepared.configuration,
      SMTPMessage(
        file: message.file, byteCount: message.byteCount,
        needsSMTPUTF8: message.hasNonASCIIAddresses,
        contains8BitBytes: message.contains8BitBytes),
      SMTPEnvelope(sender: envelope.sender, recipients: envelope.recipients),
      prepared.credentials, beforeCommitting)
    return SubmissionResult(
      outcome: OutgoingMapping.outcome(
        outcome, sizeLimit: info?.sizeLimit, removing: prepared.secrets),
      server: info.map(OutgoingMapping.info))
  }

  public func checkOutgoingServer() async throws(OutgoingFailure) -> OutgoingServerInfo {
    let prepared = try await prepareOutgoing()
    switch await outgoingTransport.check(prepared.configuration, prepared.credentials) {
    case .success(let info):
      return OutgoingMapping.info(info)
    case .failure(let failure):
      throw OutgoingMapping.failure(failure, sizeLimit: nil, removing: prepared.secrets)
    }
  }

  /// The outgoing configuration and credential: the separate outgoing secret when one is set,
  /// else the account's. Nothing is connected.
  private func prepareOutgoing() async throws(OutgoingFailure) -> PreparedOutgoing {
    let configuration = try OutgoingMapping.configuration(outgoing, options: options)
    // `configuration` succeeded, so there is an outgoing server.
    let settings = outgoing ?? server
    let secret: AccountSecret
    do {
      guard let stored = try await credentialStore.outgoingSecret(for: accountID) else {
        throw OutgoingFailure(
          .credentialsMissing, detail: "no credential is stored for account \(accountID)")
      }
      secret = stored
    } catch let failure as OutgoingFailure {
      throw failure
    } catch {
      throw OutgoingMapping.credentialFailure(error)
    }
    return PreparedOutgoing(
      configuration: configuration,
      credentials: try OutgoingMapping.credentials(secret, username: settings.username),
      secrets: Redaction.forms(
        of: Mapping.sentSecret(secret), username: settings.username, host: settings.host,
        port: settings.port))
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
