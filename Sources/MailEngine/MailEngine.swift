import Foundation
import MailCredentials
import MailModel
import MailProvider
import MailProviderIMAP
import MailStore
import MailSync
import MailTrace
import Synchronization

/// The facade apps and the command-line client use: accounts with their credentials, sync of
/// every account into the local store, and where sync stands.
///
/// Apps never talk to a mail server: they read the store (``database``) and observe it, and
/// observe ``statusUpdates(bufferingPolicy:)``. Only the engine talks to servers. Apps change
/// mail only through the engine's actions (`MailEngine+Actions.swift`), which change the store
/// at once and send the change to the server after (0020).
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
/// ``removeAccount(_:discardingUnsentMail:)`` has returned, no task, status or row of that account is left, whatever
/// ran at the same time.
public actor MailEngine {
  /// The version of the engine, in semantic versioning form (`major.minor.patch`).
  public static let version = "0.1.0"

  /// The local store. Read and observe it; only the engine writes mail data.
  public nonisolated let database: MailDatabase
  let credentials: any CredentialStore
  let sync: SyncEngine
  let lifecycle = LifecycleQueue()
  /// Deletes an account's rows from the store, discarding its unsent mail when told to;
  /// replaced by tests to make the deletion fail.
  var deleteAccountRows: @Sendable (AccountID, _ discardingUnsentMail: Bool) async throws -> Void
  /// Makes each account's provider: the sync's, asked here only what the provider does by
  /// itself (whether it files sent messages in Sent).
  let providerFactory: SyncEngine.ProviderFactory
  /// The outgoing files (drafts' attachments, the outbox's messages), in the bodies directory;
  /// `nil` without one (see `MailEngine+Drafts.swift`).
  let outgoingFiles: BodyStore?
  /// The directory whose ``MailStore/DataDirectoryLock`` a start takes: the bodies directory.
  private let lockedDirectory: URL?
  /// The data directory's lock, held from a start to the next stop.
  private var syncLock: DataDirectoryLock?
  /// The engine's clock and policy, which the wait for another process's send uses.
  let clock: any SyncClock
  let policy: SyncPolicy
  /// Marks reading a message (`body.fetch`, `message.parse`, `html.sanitize`); sync has it too.
  nonisolated let tracer: any Tracer
  /// Called with a draft's identifier after a call read the draft holding a returned message's
  /// file and before it reads that file: a test restores the draft there, as a call made at
  /// the same time could. For tests.
  nonisolated let returnedFileReadTestHook = Mutex<(@Sendable (DraftID) async throws -> Void)?>(nil)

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
  ///     is. With `nil`, no bodies are downloaded or returned. It is also the data directory
  ///     whose lock a start takes (see "Several processes").
  ///   - tracer: Marks reading a message, and sync's passes and mailboxes.
  ///
  /// Creating an engine does not block, and neither does ``start()``. Opening the database
  /// can: open it with ``MailStore/MailDatabase/openInBackground(at:)`` from an actor that must
  /// stay responsive.
  ///
  /// ## Several processes
  /// One process syncs a store: the one that calls ``start()``. With a `bodiesDirectory`, a
  /// start takes that directory's ``MailStore/DataDirectoryLock`` and holds it until
  /// ``stop()``, or until the engine goes away; a start while another process (or another
  /// engine in this process) holds it fails at once with
  /// ``MailStore/DataDirectoryLockError/busy(directory:)``, and syncs nothing. An engine that
  /// is not started takes no lock. Only the syncing process tidies the bodies
  /// directory (eviction, files of deleted messages, repairs after a crash, directories of
  /// accounts deleted elsewhere) and downloads bodies in the background. Another process on the
  /// same store and bodies directory may read bodies and fetch them on demand with
  /// ``body(of:progress:)`` without starting its engine; it then deletes no body file, except
  /// those of an account it removes with ``removeAccount(_:discardingUnsentMail:)``. An on-demand fetch in such a
  /// process never damages what the syncing process stores, and the syncing process never
  /// deletes such a fetch while it is written. See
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
    bodiesDirectory: URL? = nil,
    tracer: any Tracer = NoTracer()
  ) {
    self.database = database
    self.credentials = credentialStore
    self.deleteAccountRows = { [database] id, discarding in
      try await database.deleteAccount(id, discardingUnsentMail: discarding)
    }
    self.providerFactory = providerFactory
    self.outgoingFiles = bodiesDirectory.map { BodyStore(directory: $0, database: database) }
    self.lockedDirectory = bodiesDirectory
    self.clock = clock
    self.policy = policy
    self.tracer = tracer
    self.sync = SyncEngine(
      database: database, providerFactory: providerFactory, clock: clock, random: random,
      policy: policy, reportBug: reportBug, bodiesDirectory: bodiesDirectory, tracer: tracer)
  }

  /// Creates an engine that reaches accounts over IMAP.
  ///
  /// - Parameters:
  ///   - imapOptions: Connection limits and TLS trust for every account.
  ///   - bodiesDirectory: Where message bodies are stored as files; see
  ///     ``init(database:credentialStore:providerFactory:clock:random:policy:reportBug:bodiesDirectory:tracer:)``.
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
  /// mailboxes, messages, drafts, outbox and settings from the store, then its secret from the
  /// credential store. Its files go with it: the bodies, the drafts' attachments and the
  /// outbox's messages (the account's directory in the bodies directory).
  ///
  /// An account with unsent mail in its outbox (any message not yet accepted by the server,
  /// ``MailModel/OutboxState/isUnsent``: queued, waiting, being sent, or that may have been
  /// sent) is removed only with `discardingUnsentMail`, the user's consent to lose those
  /// messages (0026). Without it the call fails with
  /// ``MailModel/OutgoingMailError/unsentMail(_:count:)``, giving how many there are, before
  /// anything is stopped or deleted: the caller asks the user, then calls again with
  /// `discardingUnsentMail: true`. The store checks again in the transaction that deletes, so
  /// a message queued meanwhile (by another process) is never discarded without the consent.
  /// Messages that were sent and only wait for their Sent copy go without asking.
  ///
  /// When deleting the rows fails, the account is kept as it was (a failure that waits for
  /// the user keeps waiting) and syncs as before, and the error is thrown. When deleting the
  /// secret fails, the account is gone (no task, status or row) and the error is thrown;
  /// removing it again deletes the secret.
  public func removeAccount(_ id: AccountID, discardingUnsentMail: Bool = false) async throws {
    try await lifecycle.run {
      if !discardingUnsentMail {
        let unsent = try await database.unsentMailCount(of: id)
        if unsent > 0 { throw OutgoingMailError.unsentMail(id, count: unsent) }
      }
      let deleteRows = deleteAccountRows
      try await sync.remove(
        id, deletingWhileStopped: { try await deleteRows(id, discardingUnsentMail) })
      try await credentials.deleteSecret(for: id)
    }
  }

  /// Replaces how an account's rows are deleted, for tests.
  func setDeleteAccountRows(_ delete: @escaping @Sendable (AccountID) async throws -> Void) {
    deleteAccountRows = { id, _ in try await delete(id) }
  }

  // MARK: Sync

  /// Starts syncing every stored account.
  ///
  /// - Throws: ``MailStore/DataDirectoryLockError``: another process or engine syncs the data
  ///   directory (``MailStore/DataDirectoryLockError/busy(directory:)``), or its lock file
  ///   cannot be used; nothing is started then. Or a failure to read the store.
  public func start() async throws {
    try await lifecycle.run {
      try await whileHoldingSyncLock {
        let known = Set(await sync.accountIDs)
        for account in try await database.accounts() where !known.contains(account.id) {
          await sync.add(account)
        }
        // What composing left in the data directory when a process died in it.
        if let lockedDirectory { ScratchDirectory.removeLeftovers(in: lockedDirectory) }
        await sync.start()
      }
    }
  }

  /// Stops syncing and returns once every account has stopped. The store is consistent, and
  /// the next ``start()`` resumes where sync stopped. Releases the data directory's lock.
  public func stop() async {
    await stop(sendingLeftActions: false)
  }

  /// Stops syncing as ``stop()`` does. With `sendingLeftActions`, before it releases the data
  /// directory's lock, every account this engine synced (or sent for, see
  /// ``start(only:)``) looks once more at its outbox and its queue of the user's actions, and
  /// sends the messages and actions recorded since the account's last send: those another
  /// process queued or recorded while this one held the lock, and left to it (a message sent
  /// again by the user included). For a run that syncs once and ends (the command-line client's
  /// one-pass `sync`), so that it does not leave them unsent. The accounts send at the same time
  /// (0011). Once only: a message or an action recorded after this look is left to the next
  /// process that sends. A message waiting for its retry time or one that may have been sent, a
  /// queue the last send left as it was, and an account that waits for the user (a rejected
  /// password), are not touched. Cancelling the call ends these sends and still stops: an
  /// action, or a message not tried yet, stays queued; a message whose submission was cut short
  /// stays as being sent until the next process that sends settles it (sent again or, once its
  /// end of data was marked, as one that may have been sent, for the user). Nothing is sent by
  /// an engine that was not started while another process may hold the lock.
  public func stop(sendingLeftActions: Bool) async {
    await lifecycle.run {
      let mayLook = sendingLeftActions && (syncLock != nil || lockedDirectory == nil)
      await sync.stop(sendingLeftOperations: mayLook)
      syncLock?.release()
      syncLock = nil
    }
  }

  /// Runs `start` holding the data directory's lock, taking it unless this engine holds it
  /// already. A lock taken here is released again when `start` fails.
  private func whileHoldingSyncLock<T>(_ start: () async throws -> T) async throws -> T {
    guard syncLock == nil, let lockedDirectory else { return try await start() }
    let lock = try DataDirectoryLock(directory: lockedDirectory)
    syncLock = lock
    do {
      return try await start()
    } catch {
      lock.release()
      syncLock = nil
      throw error
    }
  }

  /// Whether this process may send the queue of the user's actions now.
  enum SendAccess {
    /// It holds the data directory's lock (it was started), or has no data directory to lock.
    case held
    /// It took the lock for one call; the caller releases it.
    case taken(DataDirectoryLock)
    /// Another process, or another engine of this process, holds it.
    case busy
  }

  /// Takes the data directory's lock for one send unless this engine holds it, without waiting.
  ///
  /// - Throws: ``MailStore/DataDirectoryLockError/unusable(directory:code:)`` when the lock
  ///   file cannot be used.
  func sendAccess() throws(DataDirectoryLockError) -> SendAccess {
    guard syncLock == nil, let lockedDirectory else { return .held }
    do {
      return .taken(try DataDirectoryLock(directory: lockedDirectory))
    } catch .busy {
      return .busy
    }
  }

  /// How often ``waitForSendLock()`` tries the lock again.
  static let sendLockRetryInterval: TimeInterval = 0.1

  /// Waits on the engine's clock, at most ``MailSync/SyncPolicy/sendLockWait``, for the data
  /// directory's lock that another process holds, and takes it. `nil` when it is still held
  /// then, or the wait is cancelled.
  ///
  /// - Throws: ``MailStore/DataDirectoryLockError/unusable(directory:code:)`` when the lock
  ///   file cannot be used.
  func waitForSendLock() async throws(DataDirectoryLockError) -> DataDirectoryLock? {
    guard let lockedDirectory else { return nil }
    let deadline = clock.now.addingTimeInterval(policy.sendLockWait.timeInterval)
    while clock.now < deadline {
      let next = clock.now.addingTimeInterval(Self.sendLockRetryInterval)
      do {
        try await clock.sleep(until: min(next, deadline))
      } catch {
        return nil
      }
      do {
        return try DataDirectoryLock(directory: lockedDirectory)
      } catch .busy {
        continue
      }
    }
    return nil
  }

  /// An engine that goes away while it syncs stops its accounts, and releases the data
  /// directory's lock once they have stopped: never while one of them still runs.
  deinit {
    guard let syncLock else { return }
    Task { [sync] in
      await sync.stop()
      syncLock.release()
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
  /// While it runs, the engine holds the data directory's lock, so another process that records
  /// an action on one of the other accounts leaves the action to it. The engine therefore also
  /// sends, without syncing them, the queues of the other stored accounts: each in a task of its
  /// own that looks at its queue every ``MailSync/SyncPolicy/pendingOperationCheckInterval``, as
  /// a syncing account does, and sends what was recorded since the lock was taken (a queue
  /// unchanged since then, such as an old operation waiting for a rejected password, is not
  /// touched). ``stop()`` ends them.
  ///
  /// Accounts this engine already knows (added through it, or by an earlier start) start too;
  /// an account whose queue an action only sent is not one of them. Identifiers of accounts
  /// that are not stored (removed meanwhile, for example) are ignored.
  ///
  /// - Returns: The accounts of `accounts` that sync: those this engine knows after the call.
  ///   Wait only for these; the others will never report a pass.
  /// - Throws: As ``start()``: the data directory's lock is taken the same way.
  @discardableResult
  public func start(only accounts: Set<AccountID>) async throws -> Set<AccountID> {
    try await start(only: accounts, since: nil)
  }

  /// The queues of the user's actions of every account stored in `database`, as they stand
  /// now: for ``start(only:since:)`` in a process that takes the data directory's lock before
  /// its engine does.
  package static func queueSnapshot(of database: MailDatabase) async throws
    -> SyncEngine.QueueSnapshot
  {
    try await SyncEngine.QueueSnapshot(of: database)
  }

  /// ``start(only:)``, for a process that took the data directory's lock before this engine
  /// (the command-line client's `sync`, which hands it over): the queues of the accounts not
  /// synced are sent when they hold what `snapshot` did not, so `snapshot` must be read
  /// (``queueSnapshot(of:)``) before the process first took the lock. With `nil`, it is read
  /// here, before the engine takes the lock.
  @discardableResult
  package func start(
    only accounts: Set<AccountID>, since snapshot: SyncEngine.QueueSnapshot?
  ) async throws -> Set<AccountID> {
    try await lifecycle.run {
      // Read before the lock is taken: what another process records after it is left to this one.
      let before: SyncEngine.QueueSnapshot
      if let snapshot {
        before = snapshot
      } else {
        before = try await sync.queueSnapshot()
      }
      return try await whileHoldingSyncLock {
        let stored = try await database.accounts()
        let known = Set(await sync.accountIDs)
        for account in stored where accounts.contains(account.id) && !known.contains(account.id) {
          await sync.add(account)
        }
        await sync.start()
        let syncing = Set(await sync.accountIDs)
        await sync.sendWhileRunning(stored.filter { !syncing.contains($0.id) }, since: before)
        return accounts.intersection(syncing)
      }
    }
  }
}
