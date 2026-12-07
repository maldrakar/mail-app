import MailCredentials
import MailModel
import MailProvider
import MailSync
import Synchronization

/// A credential store that remembers the last failure reading each of an account's secrets, so
/// that a provider error caused by the store (a Keychain that refuses access, for example) is
/// reported as a credential-store problem and not as a network or server problem.
///
/// The account's secret and its separate outgoing secret are remembered apart: a failure
/// reading one is never reported for the other, and reading one does not forget a failure
/// reading the other.
///
/// A provider turns a store failure into a ``MailProviderError`` whose kind (transient,
/// credentials missing, permanent) also fits network and server failures; this wrapper tells
/// them apart without changing the provider.
final class ObservedCredentialStore: CredentialStore {
  let base: any CredentialStore
  /// How the store is named to people ("the Keychain").
  let name: String
  /// Which of an account's secrets a read was for.
  enum Item: Hashable {
    /// The account's secret (the one it reads mail with, and sends with unless a separate
    /// outgoing secret is stored).
    case account
    /// The separate outgoing secret.
    case separateOutgoing
  }

  private struct Key: Hashable {
    var account: AccountID
    var item: Item
  }

  private let failures = Mutex<[Key: CredentialStoreError]>([:])

  init(_ base: any CredentialStore, name: String) {
    self.base = base
    self.name = name
  }

  func secret(for account: AccountID) async throws -> AccountSecret? {
    try await observed(Key(account: account, item: .account)) {
      try await base.secret(for: account)
    }
  }

  func setSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    try await base.setSecret(secret, for: account)
  }

  func deleteSecret(for account: AccountID) async throws {
    try await base.deleteSecret(for: account)
  }

  func separateOutgoingSecret(for account: AccountID) async throws -> AccountSecret? {
    try await observed(Key(account: account, item: .separateOutgoing)) {
      try await base.separateOutgoingSecret(for: account)
    }
  }

  func setSeparateOutgoingSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    try await base.setSeparateOutgoingSecret(secret, for: account)
  }

  func deleteSeparateOutgoingSecret(for account: AccountID) async throws {
    try await base.deleteSeparateOutgoingSecret(for: account)
  }

  /// The base store's check, which reads no secret where it can (not a read: no failure is
  /// remembered).
  func hasSeparateOutgoingSecret(for account: AccountID) async throws -> Bool {
    try await base.hasSeparateOutgoingSecret(for: account)
  }

  /// Reads one of the secrets of an account, remembering whether the read failed.
  private func observed(
    _ key: Key, _ read: () async throws -> AccountSecret?
  ) async throws -> AccountSecret? {
    do {
      let secret = try await read()
      failures.withLock { _ = $0.removeValue(forKey: key) }
      return secret
    } catch let error as CredentialStoreError {
      failures.withLock { $0[key] = error }
      throw error
    }
  }

  /// The last failure reading the secret `item` of `account`, if its last read failed.
  func failure(of item: Item, for account: AccountID) -> CredentialStoreError? {
    failures.withLock { $0[Key(account: account, item: item)] }
  }

  /// The last failure reading the account's secret (not its separate outgoing secret), if
  /// its last read failed: what the incoming server's sessions read.
  func failure(for account: AccountID) -> CredentialStoreError? {
    failure(of: .account, for: account)
  }

  /// An issue the sync engine reported for `account` explained: a failure of the local store
  /// as such (``MailSync/SyncIssue/localFailure``), one the engine describes itself as it
  /// describes it (``MailSync/SyncIssue/reason``), anything else as ``explain(_:for:)`` does.
  func explain(_ issue: SyncIssue, for account: Account) -> CLIError {
    if let local = issue.localFailure { return CLIError.local(local, detail: issue.detail) }
    let server = "\(account.incoming.host):\(account.incoming.port)"
    if let described = CLIError.described(issue, server: server) { return described }
    return explain(
      MailProviderError(
        issue.kind, issue.detail, sessionEnded: false,
        reportedByServer: issue.reason == .reportedByServer),
      for: account)
  }

  /// A provider's failure for `account` explained: as a credential-store failure when the last
  /// read of its secret failed, otherwise as the provider reported it.
  func explain(_ error: MailProviderError, for account: Account) -> CLIError {
    if error.kind != .authenticationRejected, let failure = failure(for: account.id) {
      return CLIError.credentialStore(failure, storeName: name, account: account.emailAddress)
    }
    return CLIError.provider(
      error, server: "\(account.incoming.host):\(account.incoming.port)",
      hint: AccountChecks.preset(of: account)?.commandLineSignInHint)
  }

  /// A failure of the outgoing server for `account` (`server` holds its settings) explained: as
  /// a credential-store failure when the provider found no secret to send with and the last
  /// read of one failed (the separate outgoing secret first, then the account's secret, which
  /// it sends with when no separate one is stored), otherwise as the provider reported it.
  func explain(_ failure: OutgoingFailure, for account: Account, server: ServerSettings)
    -> CLIError
  {
    switch failure.reason {
    case .credentialsMissing, .credentialUnavailable:
      if let error = self.failure(of: .separateOutgoing, for: account.id) {
        return CLIError(
          .credentialStore,
          "Could not read the outgoing password of \(account.emailAddress) from \(name): "
            + "\(error). " + CredentialStores.accessHint)
      }
      if let error = self.failure(of: .account, for: account.id) {
        return CLIError.credentialStore(error, storeName: name, account: account.emailAddress)
      }
    default:
      break
    }
    return CLIError.outgoing(
      failure, server: "\(server.host):\(server.port)",
      hint: AccountChecks.preset(of: account)?.commandLineSignInHint)
  }
}
