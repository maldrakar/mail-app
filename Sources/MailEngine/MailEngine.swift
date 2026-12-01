import Foundation
import MailCredentials
import MailModel
import MailProvider
import MailProviderIMAP
import MailStore
import MailSync

/// The facade apps and the command-line client use: accounts with their credentials, sync of
/// every account into the local store, and where sync stands.
///
/// Apps never talk to a mail server: they read the store (``database``) and observe it, and
/// observe ``statusUpdates(bufferingPolicy:)``. Only the engine talks to servers, read-only in
/// this stage.
///
/// Secrets go to the credential store only (0012), never to the database or the status.
public actor MailEngine {
  /// The version of the engine, in semantic versioning form (`major.minor.patch`).
  public static let version = "0.1.0"

  /// The local store. Read and observe it; only the engine writes mail data.
  public nonisolated let database: MailDatabase
  private let credentials: any CredentialStore
  private let sync: SyncEngine

  /// Creates an engine with a provider factory of your own (tests pass fakes).
  ///
  /// - Parameters:
  ///   - database: The store.
  ///   - credentialStore: Where account secrets are kept.
  ///   - providerFactory: Makes the provider for an account; it reads the secret from
  ///     `credentialStore` when it opens a session.
  ///   - clock: The time source for retries and periodic syncs.
  ///   - random: Returns values in `0..<1` for the jitter of retry delays.
  ///   - policy: Batch size, retry delays and the periodic interval.
  ///   - reportBug: Called when the engine finds a bug of its own.
  public init(
    database: MailDatabase,
    credentialStore: any CredentialStore,
    providerFactory: @escaping SyncEngine.ProviderFactory,
    clock: any SyncClock = SystemSyncClock(),
    random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
    policy: SyncPolicy = SyncPolicy(),
    reportBug: @escaping @Sendable (String) -> Void = SyncEngine.defaultBugReporter
  ) {
    self.database = database
    self.credentials = credentialStore
    self.sync = SyncEngine(
      database: database, providerFactory: providerFactory, clock: clock, random: random,
      policy: policy, reportBug: reportBug)
  }

  /// Creates an engine that reaches accounts over IMAP.
  ///
  /// - Parameter imapOptions: Connection limits and TLS trust for every account.
  public init(
    database: MailDatabase,
    credentialStore: any CredentialStore,
    imapOptions: IMAPProvider.Options = IMAPProvider.Options(),
    policy: SyncPolicy = SyncPolicy()
  ) {
    self.init(
      database: database, credentialStore: credentialStore,
      providerFactory: Self.imapProviderFactory(
        credentialStore: credentialStore, options: imapOptions),
      policy: policy)
  }

  /// A provider factory that reaches each account's incoming server over IMAP, signing in with
  /// the secret in `credentialStore`.
  public static func imapProviderFactory(
    credentialStore: any CredentialStore, options: IMAPProvider.Options = IMAPProvider.Options()
  ) -> SyncEngine.ProviderFactory {
    { account in IMAPProvider(account: account, credentialStore: credentialStore, options: options)
    }
  }

  // MARK: Accounts

  /// The stored accounts, in the order they were added.
  public func accounts() async throws -> [Account] {
    try await database.accounts()
  }

  /// Adds an account: its settings to the store, its secret to the credential store. Once the
  /// engine is started, the account syncs at once.
  public func addAccount(_ account: Account, secret: AccountSecret) async throws {
    try await credentials.setSecret(secret, for: account.id)
    do {
      try await database.createAccount(account)
    } catch {
      try? await credentials.deleteSecret(for: account.id)
      throw error
    }
    await sync.add(account)
  }

  /// Changes an account's settings and, when given, its secret. Failures that waited for the
  /// user (a rejected password) are forgotten, and the account syncs now.
  public func updateAccount(_ account: Account, secret: AccountSecret? = nil) async throws {
    try await database.updateAccount(account)
    if let secret { try await credentials.setSecret(secret, for: account.id) }
    await sync.update(account)
  }

  /// Removes an account: stops its sync (returning once it has stopped), then deletes its
  /// mailboxes, messages and settings from the store and its secret from the credential store.
  public func removeAccount(_ id: AccountID) async throws {
    await sync.remove(id)
    try await database.deleteAccount(id)
    try await credentials.deleteSecret(for: id)
  }

  // MARK: Sync

  /// Starts syncing every stored account.
  public func start() async throws {
    let known = Set(await sync.accountIDs)
    for account in try await database.accounts() where !known.contains(account.id) {
      await sync.add(account)
    }
    await sync.start()
  }

  /// Stops syncing and returns once every account has stopped. The store is consistent, and
  /// the next ``start()`` resumes where sync stopped.
  public func stop() async {
    await sync.stop()
  }

  /// Syncs one account now, or all of them; see ``MailSync/SyncEngine/syncNow(_:)``.
  public func syncNow(_ account: AccountID? = nil) async {
    await sync.syncNow(account)
  }

  // MARK: Status

  /// Where sync stands now.
  public nonisolated var status: SyncStatus { sync.status }

  /// Where sync stands: the current status first, then every change. By default only the
  /// newest unread status is kept.
  public nonisolated func statusUpdates(
    bufferingPolicy: AsyncStream<SyncStatus>.Continuation.BufferingPolicy = .bufferingNewest(1)
  ) -> AsyncStream<SyncStatus> {
    sync.statusUpdates(bufferingPolicy: bufferingPolicy)
  }
}

// MARK: - Syncing some of the accounts

extension MailEngine {
  /// Starts syncing only the stored accounts in `accounts`; the others are not synced by this
  /// engine. For a command-line run that syncs one account (`sync --account`).
  ///
  /// Accounts this engine already knows (added through it, or by an earlier start) start too.
  /// Identifiers of accounts that are not stored (removed meanwhile, for example) are ignored.
  ///
  /// - Returns: The accounts of `accounts` that sync: those this engine knows after the call.
  ///   Wait only for these; the others will never report a pass.
  @discardableResult
  public func start(only accounts: Set<AccountID>) async throws -> Set<AccountID> {
    let known = Set(await sync.accountIDs)
    for account in try await database.accounts()
    where accounts.contains(account.id) && !known.contains(account.id) {
      await sync.add(account)
    }
    await sync.start()
    return accounts.intersection(await sync.accountIDs)
  }
}
