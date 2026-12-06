import Foundation
import MailModel
import MailStore
import MailSync

/// What became of an action's operations in one account, right after the action was recorded.
public enum ActionDelivery: Hashable, Sendable {
  /// Sent: this process sent the account's queue now, and every operation of the action left
  /// it. Those the server could not apply were undone; they are listed here as the report lists
  /// them (``MailEngine/undoneActionUpdates(of:)``), and stay in the report until dismissed.
  case sent(undone: [UndoneAction])
  /// Queued for this process. Either the account syncs in this engine, which sends the queue
  /// soon (`nil`); or this process sent the queue now and some of the action's operations
  /// stayed in it: for the failure given (one that may pass, or one that needs the user), or,
  /// with `nil`, for their turn (a move whose new identifier only the target's sync proves, or
  /// an action waiting behind it). The next send or sync of the store sends them.
  case queued(SyncIssue?)
  /// Recorded only: another process (or another engine of this process) holds the data
  /// directory's lock, so this one may not send. The holder cannot be told apart: one that
  /// syncs, or sends while it runs (``MailEngine/start(only:)``), sends it with its check of
  /// the queue or its last look before it lets go of the lock; one that does neither (the
  /// command-line client adding an account) leaves it to the next send or sync of the store.
  case leftForSyncingProcess
}

/// What an action did.
public struct ActionResult: Hashable, Sendable {
  /// The operations queued or merged into, in order. Empty when there was nothing to do (a
  /// move to the mailbox the message is in).
  public var operations: [PendingOperationID]
  /// What became of them, for each account the action's messages belong to.
  public var delivery: [AccountID: ActionDelivery]

  /// Creates a value.
  public init(operations: [PendingOperationID], delivery: [AccountID: ActionDelivery]) {
    self.operations = operations
    self.delivery = delivery
  }
}

/// The user's actions on messages (0020): mark read or unread, flag or unflag, move, delete,
/// remove for good. Each takes messages by the store's identifier, of one account or of
/// several (each message names its account, 0011).
///
/// An action changes the store at once and queues an operation per message and flag, the whole
/// call in one transaction (all its accounts and kinds of action, checked in it: when anything
/// is refused, nothing is recorded); then it is sent to the server:
///
/// - In a process that syncs the account (a started engine), the account's sync sends it soon:
///   ``ActionDelivery/queued(_:)``.
/// - In a process that does not sync the account but may (no other process holds the data
///   directory's lock; see ``init(database:credentialStore:providerFactory:clock:random:policy:reportBug:bodiesDirectory:)``),
///   the action sends the queue of each of its accounts now, the accounts at the same time,
///   and returns once they are sent: ``ActionDelivery/sent(undone:)``, or
///   ``ActionDelivery/queued(_:)`` for what stayed. The lock is held while the action runs, and
///   released after unless the engine was started. Before releasing it, the process looks once
///   more at every account's queue, and sends those that gained operations since it took the
///   lock: what another process recorded meanwhile (see below). A queue unchanged since, such
///   as an old operation waiting for a password or a server, is not touched: an action on one
///   account neither signs in to nor waits for another (0011). This is the command-line
///   client's case.
/// - In a process while another one holds the lock, the action is recorded, and the process
///   waits for the lock, at most ``MailSync/SyncPolicy/sendLockWait`` on the engine's clock:
///   another short send usually ends within it, and the action is then sent as above. Otherwise
///   ``ActionDelivery/leftForSyncingProcess``: a holder that syncs or sends finds it in the
///   queue (a syncing process with its check of the queue, for the accounts it syncs and those
///   it only sends for, see ``start(only:)``; a single pass or a short send with its last look,
///   see ``stop(sendingLeftActions:)``). A holder that does neither (the command-line client
///   while it adds or removes an account) leaves it to the next send or sync.
///
/// An action the server cannot apply is undone in the store and reported until dismissed
/// (``undoneActionUpdates(of:)``, ``dismissUndoneActions(_:)``). Where sending stands, per
/// account, is in the status (``MailSync/AccountSyncStatus/operations``): the operations in
/// the queue, and the failure that keeps them there. The failure is known only to the process
/// that sends: in another process, the status shows the operations in the queue (once it
/// reads it) and the report the actions undone, not why the queue waits.
///
/// Every action runs as one step with ``start()``, ``stop()`` and the account operations: a
/// send now, and the wait for another process's lock, delay them until it ends (see
/// `docs/known-limitations.md`). Cancelling an action once it is recorded ends its sends and
/// returns what became of it (what was not sent stays queued); it does not throw
/// `CancellationError`.
///
/// - Throws (every action): ``MailStore/MailStoreError/messageNotFound(_:)`` for a message that
///   is not shown (never stored, deleted, removed for good, or its account removed); the
///   store's errors; ``MailStore/DataDirectoryLockError/unusable(directory:code:)`` when the
///   data directory's lock file cannot be used. Before anything is recorded, except for an
///   unusable lock file found while waiting for another process's lock: the action is then
///   recorded, and sent by the next send or sync.
extension MailEngine {
  // MARK: Actions

  /// Marks messages read (`true`) or unread (`false`).
  @discardableResult
  public func setRead(_ read: Bool, on messages: [MessageID]) async throws -> ActionResult {
    try await act(on: messages) { try await sync.record(.setFlag(.seen, read), on: messages) }
  }

  /// Flags (`true`) or unflags (`false`) messages.
  @discardableResult
  public func setFlagged(_ flagged: Bool, on messages: [MessageID]) async throws -> ActionResult {
    try await act(on: messages) {
      try await sync.record(.setFlag(.flagged, flagged), on: messages)
    }
  }

  /// Moves messages of one account to one of its mailboxes. A message already there stays.
  ///
  /// - Throws: Also ``MailStore/MailStoreError/mailboxNotFound(_:)`` for an unknown target,
  ///   and ``MailStore/MailStoreError/invalidAction(_:)`` for a message of another account;
  ///   nothing is recorded then.
  @discardableResult
  public func move(_ messages: [MessageID], to target: MailboxID) async throws -> ActionResult {
    try await act(on: messages) { try await sync.record(.move(to: target), on: messages) }
  }

  /// Moves messages of several accounts, each to its own account's mailbox in `targets`.
  ///
  /// - Throws: Also ``MailStore/MailStoreError/invalidAction(_:)`` for a message whose account
  ///   has no target in `targets`, or whose target is another account's mailbox, and
  ///   ``MailStore/MailStoreError/mailboxNotFound(_:)`` for a target that is not stored (gone
  ///   by the time the call records); nothing is recorded then, for any account.
  @discardableResult
  public func move(_ messages: [MessageID], to targets: [AccountID: MailboxID]) async throws
    -> ActionResult
  {
    try await act(on: messages) {
      try await sync.record(on: messages) { place in
        guard let target = targets[place.accountID] else {
          throw MailStoreError.invalidAction("no target mailbox for account \(place.accountID)")
        }
        return .move(to: target)
      }
    }
  }

  /// Deletes messages as the user means it (0020): a message outside its account's Trash
  /// moves to the Trash; a message in the Trash is removed for good, only when
  /// `confirmingRemoval` says the user confirmed that. `confirmingRemoval` applies to the
  /// whole call: the caller asks the user about every message of it that is in its Trash
  /// (0020), or passes `false` and asks once the call is refused.
  ///
  /// An account's Trash is the mailbox its server marks as Trash; only when it marks none, the
  /// mailbox the user chose (``setChosenTrash(_:for:)``). The server's mark wins over the
  /// choice: on Gmail, delete must be a move to the marked Trash.
  ///
  /// - Throws: Also ``MailSync/MessageDeletionError``, before anything is recorded:
  ///   ``MailSync/MessageDeletionError/Kind/noTrash`` for an account without a Trash (the
  ///   caller asks the user to choose one, or to remove for good with ``removeForGood(_:)``),
  ///   ``MailSync/MessageDeletionError/Kind/removalNotConfirmed`` for a message in the Trash
  ///   without `confirmingRemoval`.
  @discardableResult
  public func delete(_ messages: [MessageID], confirmingRemoval: Bool = false) async throws
    -> ActionResult
  {
    try await act(on: messages) {
      try await sync.delete(messages, confirmingRemoval: confirmingRemoval)
    }
  }

  /// Removes messages for good, wherever they are, without going through the Trash. Call it
  /// only after the client asked the user and the user confirmed (0020): there is no way back.
  @discardableResult
  public func removeForGood(_ messages: [MessageID]) async throws -> ActionResult {
    try await act(on: messages) { try await sync.record(.remove, on: messages) }
  }

  /// Sends the queue of the user's actions now, for one account or every stored account, in
  /// a process that does not sync them: one that recorded actions while it could not send them
  /// (offline, or while another process synced), or that waits for an earlier failure to pass.
  /// In a started engine, the accounts that sync are asked to send at once, without waiting for
  /// the backoff of an earlier failure. With one account, the last look before the lock is
  /// released sends another account's queue only when it gained operations meanwhile (see the
  /// extension's documentation), never its old queue. Cancelled, it returns what became of the
  /// queues, as an action does.
  ///
  /// - Returns: For each account, as for an action: ``ActionDelivery/sent(undone:)`` when the
  ///   queue is empty after (with the actions this send undid), ``ActionDelivery/queued(_:)``
  ///   when operations stay in it (`nil` for an account that syncs here, which sends them
  ///   now), ``ActionDelivery/leftForSyncingProcess`` while another process holds the lock.
  /// - Throws: ``MailStore/MailStoreError/accountNotFound(_:)`` for an account that is not
  ///   stored (never added, or removed); the store's errors; the lock's as for an action.
  @discardableResult
  public func sendPendingActions(of account: AccountID? = nil) async throws
    -> [AccountID: ActionDelivery]
  {
    try await lifecycle.run {
      let accounts: [AccountID]
      if let account {
        guard try await database.account(account) != nil else {
          throw MailStoreError.accountNotFound(account)
        }
        accounts = [account]
      } else {
        accounts = try await database.accounts().map(\.id)
      }
      return try await recordAndSend(accounts, askingSyncing: true) { [] }.delivery
    }
  }

  // MARK: The undone-action report

  /// The report of the user's actions undone in an account (0020), as a list: first the
  /// current one, then a new one after each change (an action undone, entries dismissed).
  /// Only the newest unread list is kept. Entries stay until ``dismissUndoneActions(_:)``.
  /// Empty for an account that is not stored.
  public nonisolated func undoneActionUpdates(of account: AccountID)
    -> some AsyncSequence<[UndoneAction], any Error> & Sendable
  {
    database.observeUndoneActions(of: account)
  }

  /// Removes entries from the report of undone actions, once the user saw them. Unknown
  /// identifiers are ignored.
  public func dismissUndoneActions(_ ids: [UndoneActionID]) async throws {
    try await database.removeUndoneActions(ids)
  }

  // MARK: The chosen Trash

  /// The mailbox the user chose as an account's Trash, or `nil`; see ``setChosenTrash(_:for:)``.
  ///
  /// - Throws: ``MailStore/MailStoreError/accountNotFound(_:)`` for an account that is not
  ///   stored.
  public func chosenTrash(of account: AccountID) async throws -> MailboxID? {
    try await database.chosenTrash(of: account)
  }

  /// Chooses one of an account's mailboxes as its Trash, for a server that marks none as Trash
  /// (0020), or clears the choice (`nil`). ``delete(_:confirmingRemoval:)`` then moves
  /// messages there, and removes those already there for good once confirmed. While the server
  /// marks a mailbox as Trash, the choice is kept but not used. It is forgotten when its mailbox
  /// is gone from the server (deleted from the store). The inbox cannot be chosen
  /// (``MailModel/Mailbox/mayBeChosenAsTrash``); an inbox an earlier version stored counts as
  /// no choice.
  ///
  /// - Throws: ``MailStore/MailStoreError/accountNotFound(_:)`` for an account that is not
  ///   stored; ``MailStore/MailStoreError/mailboxNotFound(_:)`` for an unknown mailbox;
  ///   ``MailStore/MailStoreError/invalidAction(_:)`` for another account's mailbox, or for
  ///   the inbox (with ``MailModel/Mailbox/inboxAsTrashRefusal``).
  public func setChosenTrash(_ mailbox: MailboxID?, for account: AccountID) async throws {
    try await database.setChosenTrash(mailbox, for: account)
  }

  // MARK: Running an action

  /// Records an action on `messages` with `record`, then sends it as the extension's
  /// documentation says.
  private func act(
    on messages: [MessageID], _ record: () async throws -> [PendingOperationID]
  ) async throws -> ActionResult {
    try await lifecycle.run {
      // Each message's account, read before recording: a message removed for good is no
      // longer shown after. The store checks again, in the transaction that records.
      var accounts: [AccountID] = []
      for message in messages {
        guard let found = try await database.message(message) else {
          throw MailStoreError.messageNotFound(message)
        }
        if !accounts.contains(found.accountID) { accounts.append(found.accountID) }
      }
      let (operations, delivery) = try await recordAndSend(
        accounts, askingSyncing: false, record)
      return ActionResult(operations: operations, delivery: delivery)
    }
  }

  /// Records with `record`, then sends the queues of `accounts` where this process may (see the
  /// extension's documentation), and says what became of the operations recorded (of the whole
  /// queue when `record` records nothing). With `askingSyncing`, the accounts that sync here
  /// are asked to send now, without waiting for a backoff (their sync was asked to send soon
  /// when the action was recorded).
  ///
  /// Once `record` has recorded, cancelling the call does not make it throw
  /// `CancellationError`: the sends under way end, the store is still read, and the result
  /// says what became of the operations (those not sent stay queued).
  private func recordAndSend(
    _ accounts: [AccountID], askingSyncing: Bool,
    _ record: () async throws -> [PendingOperationID]
  ) async throws -> (operations: [PendingOperationID], delivery: [AccountID: ActionDelivery]) {
    let access = try sendAccess()
    let operations: [PendingOperationID]
    // Every queue as the lock was taken: the last look sends only what was added after.
    var before: [AccountID: Set<[Int64]>] = [:]
    do {
      if case .taken = access { before = try await Self.queues(database) }
      operations = try await record()
    } catch {
      if case .taken(let lock) = access { lock.release() }
      throw error
    }
    let lock: DataDirectoryLock?
    switch access {
    case .held:
      lock = nil
    case .taken(let taken):
      lock = taken
    case .busy:
      // Recorded first: a holder that sends looks at the queues once more before it lets go.
      guard let taken = try await waitForSendLock() else {
        return (
          operations,
          Dictionary(uniqueKeysWithValues: accounts.map { ($0, .leftForSyncingProcess) })
        )
      }
      lock = taken
    }
    defer { lock?.release() }
    if case .busy = access { before = try await Self.queues(database) }
    let wanted = operations.isEmpty ? nil : Set(operations)
    let sent = try await Self.send(
      accounts, operations: wanted, askingSyncing: askingSyncing, sync: sync, database: database)
    if lock != nil {
      // Another process that recorded actions while this one held the lock left them to it.
      try await sendWhatOthersLeft(after: sent, since: before)
    }
    return (operations, sent.mapValues(\.delivery))
  }

  /// Runs `read` (of the store) to its end even when the calling task is cancelled: once an
  /// action is recorded, its call says what became of it rather than throwing for cancellation.
  private static func uncancelled<T: Sendable>(
    _ read: @escaping @Sendable () async throws -> T
  ) async throws -> T {
    try await Task { try await read() }.value
  }

  /// Every stored account's queue: its operations, with their revisions.
  private static func queues(_ database: MailDatabase) async throws
    -> [AccountID: Set<[Int64]>]
  {
    try await uncancelled {
      var queues: [AccountID: Set<[Int64]>] = [:]
      for account in try await database.accounts() {
        queues[account.id] = Set(try await database.pendingOperations(of: account.id).map(state))
      }
      return queues
    }
  }

  /// What sending one account's queue came to.
  private struct AccountSend: Sendable {
    var delivery: ActionDelivery
    /// The operations, with their revisions, in the queue right after it was sent; `nil` when
    /// this process did not send it.
    var left: Set<[Int64]>?
  }

  private static func state(_ operation: PendingOperation) -> [Int64] {
    [operation.id.rawValue, Int64(operation.revision)]
  }

  /// Sends the queues of `accounts` at the same time (0011), and says what became of
  /// `operations` (`nil`: of the whole queue).
  private static func send(
    _ accounts: [AccountID], operations: Set<PendingOperationID>?, askingSyncing: Bool,
    sync: SyncEngine, database: MailDatabase
  ) async throws -> [AccountID: AccountSend] {
    try await withThrowingTaskGroup(of: (AccountID, AccountSend).self) { group in
      for id in accounts {
        group.addTask {
          (
            id,
            try await send(
              id, operations: operations, askingSyncing: askingSyncing, sync: sync,
              database: database)
          )
        }
      }
      var sent: [AccountID: AccountSend] = [:]
      for try await (id, result) in group { sent[id] = result }
      return sent
    }
  }

  private static func send(
    _ id: AccountID, operations: Set<PendingOperationID>?, askingSyncing: Bool,
    sync: SyncEngine, database: MailDatabase
  ) async throws -> AccountSend {
    guard let account = try await uncancelled({ try await database.account(id) }) else {
      return AccountSend(delivery: .queued(nil))
    }
    if await sync.isSyncing(id) {
      if askingSyncing { await sync.sendPendingOperations(of: id) }
      return AccountSend(delivery: .queued(nil))
    }
    let undoneBefore = Set(
      try await uncancelled { try await database.undoneActions(of: id) }.map(\.id))
    let issue: SyncIssue?
    switch await sync.sendPendingOperationsNow(of: account) {
    case .requested:
      return AccountSend(delivery: .queued(nil))
    case .attempted(let left):
      issue = left
    }
    let pending = try await uncancelled { try await database.pendingOperations(of: id) }
    let left = Set(pending.map(state))
    if pending.contains(where: { operations?.contains($0.id) ?? true }) {
      return AccountSend(delivery: .queued(issue), left: left)
    }
    let undone = try await uncancelled { try await database.undoneActions(of: id) }.filter {
      !undoneBefore.contains($0.id) && (operations?.contains($0.operationID) ?? true)
    }
    return AccountSend(delivery: .sent(undone: undone), left: left)
  }

  /// The last look before the lock is released: sends, at the same time, the queues of the
  /// accounts that gained operations (or whose operations changed, as when an action merged
  /// into one) since this call last knew them: right after it sent them, or, for the others,
  /// as the lock was taken (`before`). Those hold what another process recorded meanwhile and
  /// left to this one. A queue unchanged since (an old operation waiting for a password the
  /// server rejects, for a server that does not answer, or for a move's turn) is not touched:
  /// one failing account neither costs nor delays an action on another (0011). Once only:
  /// what is recorded after this look is left to the next process that sends. Skipped when
  /// the call is cancelled.
  private func sendWhatOthersLeft(
    after sent: [AccountID: AccountSend], since before: [AccountID: Set<[Int64]>]
  ) async throws {
    guard !Task.isCancelled else { return }
    let due = try await Self.queues(database).compactMap { id, queue -> AccountID? in
      queue.isSubset(of: sent[id]?.left ?? before[id] ?? []) ? nil : id
    }
    guard !due.isEmpty else { return }
    _ = try await Self.send(
      due, operations: nil, askingSyncing: false, sync: sync, database: database)
  }
}
