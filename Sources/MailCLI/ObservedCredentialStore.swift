import MailCredentials
import MailModel
import MailProvider
import MailSync
import Synchronization

/// A credential store that remembers the last failure reading each account's secret, so that a
/// provider error caused by the store (a Keychain that refuses access, for example) is reported
/// as a credential-store problem and not as a network or server problem.
///
/// A provider turns a store failure into a ``MailProviderError`` whose kind (transient,
/// credentials missing, permanent) also fits network and server failures; this wrapper tells
/// them apart without changing the provider.
final class ObservedCredentialStore: CredentialStore {
  let base: any CredentialStore
  /// How the store is named to people ("the Keychain").
  let name: String
  private let failures = Mutex<[AccountID: CredentialStoreError]>([:])

  init(_ base: any CredentialStore, name: String) {
    self.base = base
    self.name = name
  }

  func secret(for account: AccountID) async throws -> AccountSecret? {
    do {
      let secret = try await base.secret(for: account)
      failures.withLock { _ = $0.removeValue(forKey: account) }
      return secret
    } catch let error as CredentialStoreError {
      failures.withLock { $0[account] = error }
      throw error
    }
  }

  func setSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    try await base.setSecret(secret, for: account)
  }

  func deleteSecret(for account: AccountID) async throws {
    try await base.deleteSecret(for: account)
  }

  /// The last failure reading the secret of `account`, if the last read failed.
  func failure(for account: AccountID) -> CredentialStoreError? {
    failures.withLock { $0[account] }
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
}
