import Foundation
import MailModel
import MailProvider
import MailStore
import MailTrace
import Synchronization

/// Keeps the local store equal to the server for every account, through the provider interface
/// only. The only changes it makes on the server are the user's own, recorded in the store and
/// sent from its queue (0020; see ``record(_:on:)``).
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
///   until it is updated or synced explicitly; the first three are retried only when the
///   account is updated or synced by name (see ``syncNow(_:)``), not by a restart;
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
/// ## One lifecycle operation at a time
/// ``add(_:)``, ``update(_:)``, ``remove(_:)``, ``start()`` and ``stop()`` take effect one at a
/// time, in the order they were called, each as if it ran alone, however long one of them waits
/// (stopping waits for sessions to close). So the last call wins: a start called while a stop
/// waits leaves the engine running once both have returned, and a stop called after a start
/// leaves it stopped. Once ``remove(_:)`` has returned, no task and no status of that account
/// is left, whatever ran at the same time, until it is added again. ``syncNow(_:)`` and the
/// status do not wait.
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
  /// Accounts the engine does not sync whose queue was sent now
  /// (``sendPendingOperationsNow(of:)``), or is sent while the engine runs
  /// (``sendWhileRunning(_:since:)``): kept apart from ``syncers``, so that sending never
  /// makes ``start()`` sync an account nobody added.
  private var senders: [AccountID: AccountSyncer] = [:]
  private var isRunning = false
  /// Internal for tests (``LifecycleQueue/waitUntilWaiting(_:)``).
  let lifecycle = LifecycleQueue()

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
  ///   - bodiesDirectory: Where message bodies are stored as files (0015), normally a directory
  ///     next to the database that holds nothing else; it is created owner-only when needed.
  ///     With `nil`, the engine neither downloads nor returns bodies.
  ///   - tracer: Marks each account's passes (`sync.pass`) and the mailboxes synced
  ///     (`sync.mailbox`).
  public init(
    database: MailDatabase,
    providerFactory: @escaping ProviderFactory,
    clock: any SyncClock = SystemSyncClock(),
    random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
    policy: SyncPolicy = SyncPolicy(),
    reportBug: @escaping @Sendable (String) -> Void = SyncEngine.defaultBugReporter,
    bodiesDirectory: URL? = nil,
    tracer: any Tracer = NoTracer()
  ) {
    context = SyncContext(
      database: database, providerFactory: providerFactory, clock: clock, random: random,
      policy: policy, hub: SyncStatusHub(), reportBug: reportBug,
      bodies: bodiesDirectory.map { BodyStore(directory: $0, database: database) },
      tracer: tracer)
  }

  // MARK: Accounts

  /// The accounts the engine syncs.
  public var accountIDs: [AccountID] { Array(syncers.keys) }

  /// Starts syncing an account (stored in the database), or, when the engine is stopped,
  /// remembers it for ``start()``. An account the engine knows is updated instead.
  public func add(_ account: Account) async {
    await lifecycle.run {
      if let syncer = syncers[account.id] {
        await syncer.update(account)
        return
      }
      // One that only sends its queue (see `sendPendingOperationsNow`, `sendWhileRunning`) is
      // stopped: a syncer of its own replaces it.
      await senders.removeValue(forKey: account.id)?.stop()
      let syncer = AccountSyncer(account: account, context: context)
      syncers[account.id] = syncer
      if isRunning { await syncer.start() }
    }
  }

  /// Uses an account's new settings (or credentials) from its next session on, forgets
  /// failures waiting for the user, and syncs it now. Does nothing for an unknown account.
  public func update(_ account: Account) async {
    await update(account, retrying: true)
  }

  /// Uses an account's new settings from its next session on. With `retrying`, also forgets
  /// failures waiting for the user and syncs it now (``update(_:)``); without, a failure that
  /// waits for the user keeps waiting. Does nothing for an unknown account.
  package func update(_ account: Account, retrying: Bool) async {
    await lifecycle.run {
      await (syncers[account.id] ?? senders[account.id])?.update(account, retrying: retrying)
    }
  }

  /// Stops syncing an account and forgets it. Returns once its task has ended, so nothing
  /// writes to its data afterwards and it can be deleted from the store.
  public func remove(_ id: AccountID) async {
    await lifecycle.run {
      let sender = senders.removeValue(forKey: id)
      await sender?.stop()
      guard let syncer = syncers.removeValue(forKey: id) else {
        if sender != nil { context.hub.remove(id) }
        return
      }
      await syncer.stop()
      context.hub.remove(id)
    }
  }

  /// Stops syncing an account, runs `deleteData` while it is stopped, and forgets the account
  /// once `deleteData` has succeeded. When it throws, the account is kept as it was (with
  /// whatever waits for the user, such as a rejected password), syncs again if the engine
  /// runs, and the error is rethrown. Nothing else of the engine's lifecycle runs meanwhile.
  package func remove(
    _ id: AccountID, deletingWhileStopped deleteData: @Sendable () async throws -> Void
  ) async throws {
    try await lifecycle.run {
      let syncer = syncers[id]
      await syncer?.stop()
      let sender = senders[id]
      let wasSending = await sender?.isRunning ?? false
      await sender?.stop()
      do {
        try await deleteData()
      } catch {
        if isRunning {
          await syncer?.start()
          if wasSending { await sender?.start(sendingOnly: true) }
        }
        throw error
      }
      syncers[id] = nil
      senders[id] = nil
      context.hub.remove(id)
      // The rows are gone, so the files are no body of anything any more. When deleting them
      // fails, the next start deletes them (`removeAccounts(notIn:)`).
      if let bodies = context.bodies {
        try? bodies.removeAccount(id)
        try? await context.database.removeBodyGarbage(of: id)
      }
    }
  }

  // MARK: Running

  /// Starts syncing every account the engine knows.
  ///
  /// With a bodies directory, the started engine is the one that tidies it: it deletes the
  /// body files of deleted accounts, reconciles files with the store, evicts and deletes body
  /// files, and downloads bodies in the background. Start one engine per bodies directory at a
  /// time (the process that syncs); other processes may only read bodies and fetch them on
  /// demand (``body(of:progress:)`` on an engine that is not started), which deletes no body
  /// file but those of an account they remove.
  public func start() async {
    await lifecycle.run {
      if let bodies = context.bodies, let accounts = try? await context.database.accounts() {
        // Body files of accounts deleted from the store (a crash before their files were).
        try? bodies.removeAccounts(notIn: Set(accounts.map(\.id)))
      }
      isRunning = true
      for syncer in syncers.values { await syncer.start() }
    }
  }

  /// Stops syncing every account and returns once all of them have stopped.
  public func stop() async {
    await stop(sendingLeftOperations: false)
  }

  /// Stops syncing every account (and sending for those of ``sendWhileRunning(_:since:)``), and
  /// returns once all of them have stopped. With `sendingLeftOperations`, each of these accounts
  /// then looks once more at its outbox and its queue, and sends what another process recorded
  /// and left to this one while it ran, such as a message queued or an action recorded during a
  /// single pass after the pass's own send: the outbox's messages asked to go now (queued, or
  /// sent again by the user), and the queue when it holds operations its last send did not
  /// leave in it (see ``AccountSyncer/sendWhatWasRecordedSinceLastRun()``). The accounts send at
  /// the same time (0011), and never while their task runs. Once only: a message or an
  /// operation recorded after this look is left to the next process that sends. A message
  /// waiting for its retry time or one that may have been sent, a queue left as it was by the
  /// last send (waiting for a server, or a move's turn), and an account held for the user (a
  /// rejected password, for its sending or its sync), are not touched. Cancelling the call ends
  /// these sends: an operation, or a message not tried yet, stays queued; a message whose
  /// submission was cut short stays as being sent until the next run settles it (sent again
  /// or, once its end of data was marked, as one that may have been sent).
  ///
  /// The caller keeps it from sending while another process may send (it holds the data
  /// directory's lock).
  package func stop(sendingLeftOperations: Bool) async {
    await lifecycle.run {
      isRunning = false
      let all = Array(syncers.values) + Array(senders.values)
      await withTaskGroup(of: Void.self) { group in
        for syncer in all { group.addTask { await syncer.stop() } }
      }
      guard sendingLeftOperations else { return }
      await withTaskGroup(of: Void.self) { group in
        for syncer in all { group.addTask { await syncer.sendWhatWasRecordedSinceLastRun() } }
      }
    }
  }

  /// The queues of the user's actions of every stored account as they stand now, for
  /// ``sendWhileRunning(_:since:)``.
  package func queueSnapshot() async throws -> QueueSnapshot {
    try await QueueSnapshot(of: context.database)
  }

  /// The queues of the stored accounts at one moment (``queueSnapshot()``).
  package struct QueueSnapshot: Sendable {
    fileprivate var signatures: [AccountID: [Int64]]

    /// The queues of every account stored in `database` as they stand now.
    package init(of database: MailDatabase) async throws {
      var signatures: [AccountID: [Int64]] = [:]
      for account in try await database.accounts() {
        signatures[account.id] = AccountSyncer.signature(
          of: try await database.pendingOperations(of: account.id))
      }
      self.signatures = signatures
    }
  }

  /// While the engine runs, sends the queues of `accounts` that it does not sync, without
  /// syncing them: each such account gets a task of its own (0011) that looks at its queue as a
  /// syncing account does between passes (``SyncPolicy/pendingOperationCheckInterval``), and
  /// sends it when it holds operations it did not hold in `snapshot` or after the task's last
  /// send: actions another process recorded and left to this one, because this process holds
  /// the data directory's lock. A queue unchanged since `snapshot` (an old operation waiting
  /// for a password the server rejects) is not touched. For a process that syncs only some of
  /// the stored accounts (the command-line client's `sync --account`); ``stop()`` ends these
  /// tasks, and neither ``accountIDs`` nor ``isSyncing(_:)`` include their accounts.
  ///
  /// Does nothing while the engine is stopped. An account added to the engine afterwards
  /// (``add(_:)``) is synced instead.
  package func sendWhileRunning(_ accounts: [Account], since snapshot: QueueSnapshot) async {
    await lifecycle.run {
      guard isRunning else { return }
      for account in accounts where syncers[account.id] == nil {
        let sender: AccountSyncer
        if let known = senders[account.id] {
          sender = known
        } else {
          sender = AccountSyncer(account: account, context: context)
          senders[account.id] = sender
        }
        guard await !sender.isRunning else { continue }
        await sender.setLastQueueSignature(snapshot.signatures[account.id] ?? [])
        await sender.start(sendingOnly: true)
      }
    }
  }

  /// Syncs one account now, or every account when `account` is `nil`: cuts short the wait for
  /// a periodic sync or a retry, and retries what waits for the user (see
  /// ``AccountSyncStatus/Activity/needsAttention(_:)``). Returns at once; observe the status
  /// for the result.
  ///
  /// A failure of the account's credentials or secure connection (a rejected password, missing
  /// credentials, an untrusted certificate) is retried only when the account is named, or
  /// updated: a sync of every account (`nil`) leaves it waiting, and so do ``stop()`` and
  /// ``start()``, because providers lock accounts after repeated failed sign-ins.
  public func syncNow(_ account: AccountID? = nil) async {
    if let account {
      await syncers[account]?.syncNow(named: true)
    } else {
      for syncer in syncers.values { await syncer.syncNow(named: false) }
    }
  }

  // MARK: The user's changes

  /// Applies `action` to `messages` in the local store at once, and sends it to the server
  /// soon (0020): right away while the account waits between passes after a successful one,
  /// otherwise before its next pass. Works when the engine is stopped too: the action is then
  /// sent once it runs (by this process, or by the one that syncs).
  ///
  /// Actions that cannot be sent are undone in the store and reported there
  /// (``MailStore/MailDatabase/undoneActions(of:)``).
  ///
  /// - Returns: The operations queued or merged into, in order.
  /// - Throws: The store's errors (see ``MailStore/MailDatabase/record(_:on:)``); nothing is
  ///   recorded then.
  @discardableResult
  public func record(_ action: MessageAction, on messages: [MessageID]) async throws
    -> [PendingOperationID]
  {
    var accounts = Set<AccountID>()
    for message in messages {
      if let found = try await context.database.message(message) {
        accounts.insert(found.accountID)
      }
    }
    let recorded = try await context.database.record(action, on: messages)
    for account in accounts { await syncers[account]?.sendSoon() }
    return recorded
  }

  /// Applies to each of `messages` the action `plan` chooses for it from where it is, all in
  /// one transaction (see ``MailStore/MailDatabase/record(on:planning:)``), and sends them as
  /// ``record(_:on:)`` does: for several actions in one call, such as a move of several
  /// accounts' messages, each to its own account's mailbox.
  ///
  /// - Returns: The operations queued or merged into, in order.
  /// - Throws: What `plan` throws, and the store's errors; nothing is recorded then.
  @discardableResult
  public func record(
    on messages: [MessageID],
    planning plan: @escaping @Sendable (MessagePlace) throws -> MessageAction
  ) async throws -> [PendingOperationID] {
    let accounts = Mutex(Set<AccountID>())
    let recorded = try await context.database.record(on: messages) { place in
      accounts.withLock { _ = $0.insert(place.accountID) }
      return try plan(place)
    }
    for account in accounts.withLock({ $0 }) { await syncers[account]?.sendSoon() }
    return recorded
  }

  /// Deletes `messages` as the user means it (0020): a message outside the Trash is moved to
  /// its account's Trash; a message in the Trash is removed for good, only when the caller
  /// confirms it (`confirmingRemoval`, after asking the user). `confirmingRemoval` applies to
  /// the whole call: every message of it that is in its Trash is removed for good. Recorded and
  /// sent as ``record(on:planning:)`` does: the whole call in one transaction, each message's
  /// place and Trash read in it.
  ///
  /// An account's Trash is the mailbox its server marks as Trash; only when none is marked, the
  /// mailbox the user chose (``MailStore/MailDatabase/setChosenTrash(_:for:)``). The server's
  /// mark wins: on Gmail, delete must be a move to the marked Trash.
  ///
  /// - Returns: The operations queued, in order.
  /// - Throws: ``MessageDeletionError`` for an account without a Trash, or a message in the
  ///   Trash without `confirmingRemoval`; ``MailStore/MailStoreError/messageNotFound(_:)`` for
  ///   a message not shown; the store's errors. Nothing is recorded then.
  @discardableResult
  public func delete(_ messages: [MessageID], confirmingRemoval: Bool = false) async throws
    -> [PendingOperationID]
  {
    try await record(on: messages) { place in
      guard let trash = place.trash else {
        throw MessageDeletionError(.noTrash, account: place.accountID)
      }
      guard place.mailboxID == trash else { return .move(to: trash) }
      guard confirmingRemoval else {
        throw MessageDeletionError(.removalNotConfirmed, account: place.accountID)
      }
      return .remove
    }
  }

  /// Sends the queue of the user's changes of one account, or of every account when `account`
  /// is `nil`, without waiting for a backoff: for a process that recorded actions in the store
  /// directly. Returns at once.
  public func sendPendingOperations(of account: AccountID? = nil) async {
    let targets = account.map { syncers[$0].map { [$0] } ?? [] } ?? Array(syncers.values)
    for syncer in targets { await syncer.sendNow() }
  }

  /// What ``sendPendingOperationsNow(of:)`` did.
  public enum ImmediateSend: Hashable, Sendable {
    /// The account syncs in this engine: its task was asked to send the queue at once.
    case requested
    /// The queue was sent now, outside sync. Operations left in it wait for the failure given
    /// (one that may pass, or one that needs the user), or with `nil` for their turn: a move
    /// whose new identifier only the target's sync can prove, or an action behind it.
    case attempted(SyncIssue?)
  }

  /// Sends one account's queue now and returns once it is sent: for a process that may send
  /// (it holds the data directory's lock) and does not sync the account. When the account's
  /// task runs, it is only asked to send at once, as ``sendPendingOperations(of:)`` does.
  ///
  /// An account the engine does not know is not added to it: it is sent for on the side, and
  /// neither ``accountIDs`` nor ``start()`` include it until it is added. A failure is not
  /// held for the user as in sync (a rejected password is tried again by the next call); it is
  /// reported in the result and in the account's status (``AccountSyncStatus/operations``).
  ///
  /// Accounts may be sent for at the same time, but each by one call at a time; the caller
  /// keeps it from running at the same time as a start, an addition or a removal of that
  /// account.
  public func sendPendingOperationsNow(of account: Account) async -> ImmediateSend {
    let syncer = await lifecycle.run {
      if let known = syncers[account.id] ?? senders[account.id] { return known }
      let added = AccountSyncer(account: account, context: context)
      senders[account.id] = added
      return added
    }
    return await syncer.sendOutsideLoop()
  }

  /// Whether the account syncs in this engine (its task runs).
  public func isSyncing(_ account: AccountID) async -> Bool {
    await syncers[account]?.isRunning ?? false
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

  // MARK: Bodies

  /// The raw content of a stored message (0015), as a file: at once when it is stored on the
  /// device (recording that it was opened), otherwise fetched from the server now, ahead of the
  /// background download, stored, and returned.
  ///
  /// Callers asking for the same body share one download. Cancelling the call stops waiting;
  /// the download stops when no caller waits any more. The account must be known to the engine
  /// (``add(_:)``), running or not.
  ///
  /// Works in a process that does not sync (an engine never started): it reads the stored body
  /// or fetches it, and deletes nothing (see ``start()``).
  ///
  /// - Parameter progress: Called as the body arrives, when it is fetched.
  /// - Throws: ``BodyFetchError``, or `CancellationError`.
  public func body(
    of message: MessageID, progress: (@Sendable (BodyProgress) -> Void)? = nil
  ) async throws -> MessageBody {
    guard let bodies = context.bodies else { throw BodyFetchError(.notConfigured) }
    let record: BodyRecord?
    do {
      if let stored = try await bodies.storedBody(message, openedAt: context.clock.now) {
        return stored
      }
      record = try await context.database.bodyRecord(of: message)
    } catch {
      throw BodyFetchError.storage(error)
    }
    guard let record else { throw BodyFetchError(.messageNotFound) }
    guard let syncer = syncers[record.target.accountID] else {
      throw BodyFetchError(.accountUnknown)
    }
    // A message moved by a pending action has no UID in its new mailbox until the move is
    // resolved (0020): its body can be fetched only then.
    guard record.target.uid != nil else { throw BodyFetchError(.notAvailableOffline) }
    return try await syncer.body(of: record.target, progress: progress)
  }

  /// Counts an account's bodies in the store now, as the background download counts them: with
  /// this engine's policy and the account's retention period (see ``BodyDownloadStatus``).
  package func bodyCounts(of account: Account) async throws -> BodyCounts {
    try await context.database.bodyCounts(
      of: account.id,
      window: context.policy.bodyWindow(for: account.bodyRetention, at: context.clock.now))
  }

  /// Uses an account's new settings (such as its body retention) from now on and applies them
  /// soon (a pass runs, which downloads or evicts bodies), without retrying failures that wait
  /// for the user. Does nothing for an unknown account.
  package func apply(_ account: Account) async {
    await lifecycle.run {
      guard let syncer = syncers[account.id] else { return }
      await syncer.update(account, retrying: false)
      await syncer.requestPass()
    }
  }

  // MARK: Tests

  /// The syncer of an account, for tests of the sync algorithm.
  func syncer(_ id: AccountID) -> AccountSyncer? { syncers[id] }

  /// For tests: returns once the account's task waits between passes, and whether only a
  /// request (sync now, an update, a stop) ends that wait: it has no deadline, so no timer is
  /// on the clock, and nothing happens however far the clock moves. `false` at once for an
  /// account the engine does not sync, or whose task does not run.
  package func waitsForARequestOnly(_ id: AccountID) async -> Bool {
    guard let syncer = syncers[id], await syncer.isRunning else { return false }
    return await syncer.waitUntilWaiting() == nil
  }

  /// The store of body files, for tests.
  var bodyStore: BodyStore? { context.bodies }
}

/// Why ``SyncEngine/delete(_:)`` cannot delete a message.
public struct MessageDeletionError: Error, Hashable, Sendable {
  /// What prevents it.
  public enum Kind: Hashable, Sendable {
    /// The account has no mailbox with the trash role and the user chose none, so a deletion
    /// would remove the message for good without a way back (0020); the core refuses rather
    /// than guess. Choosing a Trash (``MailStore/MailDatabase/setChosenTrash(_:for:)``) lets
    /// deletion go on; removing for good stays available as
    /// ``MailStore/MessageAction/remove``.
    case noTrash
    /// The message is in the Trash, where deleting removes it for good, and the caller did not
    /// confirm that (0020).
    case removalNotConfirmed
  }

  /// What prevents it.
  public var kind: Kind
  /// The account concerned.
  public var account: AccountID

  /// Creates a value.
  public init(_ kind: Kind, account: AccountID) {
    self.kind = kind
    self.account = account
  }
}
