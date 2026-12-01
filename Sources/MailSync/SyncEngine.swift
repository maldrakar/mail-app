import Foundation
import MailModel
import MailProvider
import MailStore

/// Keeps the local store equal to the server for every account, through the provider interface
/// only. Read-only towards the server.
///
/// Each account syncs in its own task, one session at a time (0011): one account failing,
/// hanging or being slow never holds up another. An account syncs when it starts, then
/// periodically (``SyncPolicy/periodicInterval``) and on ``syncNow(_:)``.
///
/// Failures are handled by their ``MailProvider/MailProviderError/Kind``:
/// - transient: retried on a new session after a growing, jittered delay, for as long as the
///   failure lasts (``SyncPolicy``);
/// - rejected or missing credentials, a failed secure connection, and unsupported or permanent
///   failures of the account: the account stops and needs attention, and nothing is retried
///   until it is updated or synced explicitly;
/// - a mailbox reset: the local copy is deleted and synchronised again; a mailbox not found:
///   the mailbox list is read again; a message not found: it is deleted locally;
/// - a header too large: the provider's recipe, which stores it with minimal detail;
/// - unsupported or permanent failures of one mailbox: that mailbox stops until told to;
/// - a session used wrongly (a bug): reported through `reportBug`, and that mailbox or account
///   stops.
///
/// Stopping is prompt and leaves the store consistent: every batch is written in one
/// transaction with the progress it represents, and the next start resumes from the store.
///
/// Apps do not read status from the server: they read the store and observe it, and observe
/// ``statusUpdates(bufferingPolicy:)`` for where sync stands.
public actor SyncEngine {
  /// Makes the provider for an account. Called again when the account's settings change.
  public typealias ProviderFactory = @Sendable (Account) -> any MailProvider

  /// The default bug reporter: stops a debug build at the bug, does nothing in release.
  public static let defaultBugReporter: @Sendable (String) -> Void = { message in
    assertionFailure("MailSync bug: \(message)")
  }

  private let context: SyncContext
  private var syncers: [AccountID: AccountSyncer] = [:]
  private var isRunning = false

  /// Creates an engine. It does nothing until ``start()``.
  ///
  /// - Parameters:
  ///   - database: The store to keep in sync. The accounts must be stored in it.
  ///   - providerFactory: Makes the provider for an account.
  ///   - clock: The time source for retries and periodic syncs.
  ///   - random: Returns values in `0..<1` for the jitter of retry delays.
  ///   - policy: Batch size, retry delays and the periodic interval.
  ///   - reportBug: Called when the engine finds a bug of its own (a session used wrongly).
  ///     Tests make it fail the test.
  public init(
    database: MailDatabase,
    providerFactory: @escaping ProviderFactory,
    clock: any SyncClock = SystemSyncClock(),
    random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
    policy: SyncPolicy = SyncPolicy(),
    reportBug: @escaping @Sendable (String) -> Void = SyncEngine.defaultBugReporter
  ) {
    context = SyncContext(
      database: database, providerFactory: providerFactory, clock: clock, random: random,
      policy: policy, hub: SyncStatusHub(), reportBug: reportBug)
  }

  // MARK: Accounts

  /// The accounts the engine syncs.
  public var accountIDs: [AccountID] { Array(syncers.keys) }

  /// Starts syncing an account (stored in the database), or, when the engine is stopped,
  /// remembers it for ``start()``. An account the engine knows is updated instead.
  public func add(_ account: Account) async {
    if syncers[account.id] != nil {
      await update(account)
      return
    }
    let syncer = AccountSyncer(account: account, context: context)
    syncers[account.id] = syncer
    if isRunning { await syncer.start() }
  }

  /// Uses an account's new settings (or credentials) from its next session on, forgets
  /// failures waiting for the user, and syncs it now. Does nothing for an unknown account.
  public func update(_ account: Account) async {
    await syncers[account.id]?.update(account)
  }

  /// Stops syncing an account and forgets it. Returns once its task has ended, so nothing
  /// writes to its data afterwards and it can be deleted from the store.
  public func remove(_ id: AccountID) async {
    guard let syncer = syncers.removeValue(forKey: id) else { return }
    await syncer.stop()
    context.hub.remove(id)
  }

  // MARK: Running

  /// Starts syncing every account the engine knows.
  public func start() async {
    isRunning = true
    for syncer in syncers.values { await syncer.start() }
  }

  /// Stops syncing every account and returns once all of them have stopped.
  public func stop() async {
    isRunning = false
    let all = Array(syncers.values)
    await withTaskGroup(of: Void.self) { group in
      for syncer in all { group.addTask { await syncer.stop() } }
    }
  }

  /// Syncs one account now, or every account when `account` is `nil`: cuts short the wait for
  /// a periodic sync or a retry, and retries what waits for the user (see
  /// ``AccountSyncStatus/Activity/needsAttention(_:)``). Returns at once; observe the status
  /// for the result.
  public func syncNow(_ account: AccountID? = nil) async {
    if let account {
      await syncers[account]?.syncNow()
    } else {
      for syncer in syncers.values { await syncer.syncNow() }
    }
  }

  // MARK: Status

  /// Where sync stands now.
  public nonisolated var status: SyncStatus { context.hub.current }

  /// Where sync stands: the current status first, then every change.
  ///
  /// - Parameter bufferingPolicy: By default only the newest unread status is kept, so a slow
  ///   reader gets the current one rather than every intermediate one.
  public nonisolated func statusUpdates(
    bufferingPolicy: AsyncStream<SyncStatus>.Continuation.BufferingPolicy = .bufferingNewest(1)
  ) -> AsyncStream<SyncStatus> {
    context.hub.subscribe(bufferingPolicy: bufferingPolicy)
  }

  // MARK: Tests

  /// The syncer of an account, for tests of the sync algorithm.
  func syncer(_ id: AccountID) -> AccountSyncer? { syncers[id] }
}
