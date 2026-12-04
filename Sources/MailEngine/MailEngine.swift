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
///
/// ## Accounts, secrets and order
/// An account is its row in the store plus its secret in the credential store, which may be
/// shared with the user's other devices (iCloud Keychain, 0012), so a secret deleted by mistake
/// is lost everywhere. Every operation therefore touches the secret of an account only after
/// the store has accepted the change, and an account whose row exists without a secret is a
/// supported state ("needs attention: credentials missing"), so an interruption between the two
/// writes leaves nothing worse.
///
/// The operations on accounts and ``start()`` and ``stop()`` take effect one at a time, in the
/// order they were called, each as if it ran alone: the last call wins, and once
/// ``removeAccount(_:)`` has returned, no task, status or row of that account is left, whatever
/// ran at the same time.
public actor MailEngine {
  /// The version of the engine, in semantic versioning form (`major.minor.patch`).
  public static let version = "0.1.0"

  /// The local store. Read and observe it; only the engine writes mail data.
  public nonisolated let database: MailDatabase
  private let credentials: any CredentialStore
  let sync: SyncEngine
  let lifecycle = LifecycleQueue()
  /// Deletes an account's rows from the store; replaced by tests to make the deletion fail.
  var deleteAccountRows: @Sendable (AccountID) async throws -> Void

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
  ///   - bodiesDirectory: Where message bodies are stored as files (0015), normally next to the
  ///     database. The engine keeps them in a directory of its own inside it
  ///     (`MailBodies.noindex`, owner-only, marked as the engine's, not indexed by Spotlight;
  ///     one named `MailBodies` by an earlier version is renamed to it) and touches nothing else
  ///     there; a missing `bodiesDirectory` is created owner-only, an existing one is left as it
  ///     is.
  ///     With `nil`, no bodies are downloaded or returned.
  ///
  /// ## Several processes
  /// One process syncs a store: the one that calls ``start()``. Only it tidies the bodies
  /// directory (eviction, files of deleted messages, repairs after a crash, directories of
  /// accounts deleted elsewhere) and downloads bodies in the background. Another process on the
  /// same store and bodies directory may read bodies and fetch them on demand with
  /// ``body(of:progress:)`` without starting its engine; it then deletes no body file, except
  /// those of an account it removes with ``removeAccount(_:)``. An on-demand fetch in such a
  /// process never damages what the syncing process stores, and the syncing process never
  /// deletes such a fetch while it is written. Start one engine per store at a time. See
  /// `BodyStore` for exactly what this guarantees and the one race that remains (a body fetched
  /// on demand in another process can be lost, never served damaged, and is fetched again).
  public init(
    database: MailDatabase,
    credentialStore: any CredentialStore,
    providerFactory: @escaping SyncEngine.ProviderFactory,
    clock: any SyncClock = SystemSyncClock(),
    random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
    policy: SyncPolicy = SyncPolicy(),
    reportBug: @escaping @Sendable (String) -> Void = SyncEngine.defaultBugReporter,
    bodiesDirectory: URL? = nil
  ) {
    self.database = database
    self.credentials = credentialStore
    self.deleteAccountRows = { [database] id in try await database.deleteAccount(id) }
    self.sync = SyncEngine(
      database: database, providerFactory: providerFactory, clock: clock, random: random,
      policy: policy, reportBug: reportBug, bodiesDirectory: bodiesDirectory)
  }

  /// Creates an engine that reaches accounts over IMAP.
  ///
  /// - Parameters:
  ///   - imapOptions: Connection limits and TLS trust for every account.
  ///   - bodiesDirectory: Where message bodies are stored as files; see
  ///     ``init(database:credentialStore:providerFactory:clock:random:policy:reportBug:bodiesDirectory:)``.
  public init(
    database: MailDatabase,
    credentialStore: any CredentialStore,
    imapOptions: IMAPProvider.Options = IMAPProvider.Options(),
    policy: SyncPolicy = SyncPolicy(),
    bodiesDirectory: URL? = nil
  ) {
    self.init(
      database: database, credentialStore: credentialStore,
      providerFactory: Self.imapProviderFactory(
        credentialStore: credentialStore, options: imapOptions),
      policy: policy, bodiesDirectory: bodiesDirectory)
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
  ///
  /// The row is written first: for an identifier already in use it fails before any secret is
  /// touched, so the existing account keeps its secret. When storing the secret fails, the new
  /// row is deleted again (if even that fails, the account stays without a secret and needs
  /// attention) and the error is thrown.
  public func addAccount(_ account: Account, secret: AccountSecret) async throws {
    try await lifecycle.run {
      try await database.createAccount(account)
      do {
        try await credentials.setSecret(secret, for: account.id)
      } catch {
        do {
          try await database.deleteAccount(account.id)
        } catch {
          await sync.add(account)
        }
        throw error
      }
      await sync.add(account)
    }
  }

  /// Changes an account's settings and, when given, its secret. Failures that waited for the
  /// user (a rejected password) are forgotten, and the account syncs now.
  ///
  /// The settings are written first: for an account that is not stored it fails before any
  /// secret is touched. When storing the secret fails afterwards, the new settings are kept
  /// and used from the account's next session on, the previous secret stays, a failure that
  /// waited for the user keeps waiting (the previous secret is not tried again), and the error
  /// is thrown.
  public func updateAccount(_ account: Account, secret: AccountSecret? = nil) async throws {
    try await lifecycle.run {
      try await database.updateAccount(account)
      if let secret {
        do {
          try await credentials.setSecret(secret, for: account.id)
        } catch {
          await sync.update(account, retrying: false)
          throw error
        }
      }
      await sync.update(account)
    }
  }

  /// Removes an account: stops its sync (returning once it has stopped), then deletes its
  /// mailboxes, messages and settings from the store, then its secret from the credential
  /// store.
  ///
  /// When deleting the rows fails, the account is kept as it was (a failure that waits for
  /// the user keeps waiting) and syncs as before, and the error is thrown. When deleting the
  /// secret fails, the account is gone (no task, status or row) and the error is thrown;
  /// removing it again deletes the secret.
  public func removeAccount(_ id: AccountID) async throws {
    try await lifecycle.run {
      let deleteRows = deleteAccountRows
      try await sync.remove(id, deletingWhileStopped: { try await deleteRows(id) })
      try await credentials.deleteSecret(for: id)
    }
  }

  /// Replaces how an account's rows are deleted, for tests.
  func setDeleteAccountRows(_ delete: @escaping @Sendable (AccountID) async throws -> Void) {
    deleteAccountRows = delete
  }

  // MARK: Sync

  /// Starts syncing every stored account.
  public func start() async throws {
    try await lifecycle.run {
      let known = Set(await sync.accountIDs)
      for account in try await database.accounts() where !known.contains(account.id) {
        await sync.add(account)
      }
      await sync.start()
    }
  }

  /// Stops syncing and returns once every account has stopped. The store is consistent, and
  /// the next ``start()`` resumes where sync stopped.
  public func stop() async {
    await lifecycle.run {
      await sync.stop()
    }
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
