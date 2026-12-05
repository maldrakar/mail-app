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
  /// Recorded only: another process (or another engine of this process) syncs the store, and
  /// sends the queue.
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
/// An action changes the store at once and queues an operation per message and flag, in one
/// transaction per kind of action and account; then it is sent to the server:
///
/// - In a process that syncs the account (a started engine), the account's sync sends it soon:
///   ``ActionDelivery/queued(_:)``.
/// - In a process that does not sync the account but may (no other process holds the data
///   directory's lock; see ``init(database:credentialStore:providerFactory:clock:random:policy:reportBug:bodiesDirectory:)``),
///   the action sends the account's whole queue now and returns once it is sent:
///   ``ActionDelivery/sent(undone:)``, or ``ActionDelivery/queued(_:)`` for what stayed. The
///   lock is held while the action runs, and released after unless the engine was started.
///   This is the command-line client's case.
/// - In a process while another one syncs the store, the action is only recorded:
///   ``ActionDelivery/leftForSyncingProcess``. The syncing process finds it in the queue.
///
/// An action the server cannot apply is undone in the store and reported until dismissed
/// (``undoneActionUpdates(of:)``, ``dismissUndoneActions(_:)``). Where sending stands, per
/// account, is in the status (``MailSync/AccountSyncStatus/operations``): the operations in
/// the queue, and the failure that keeps them there.
///
/// Every action runs as one step with ``start()``, ``stop()`` and the account operations: a
/// send now delays them until it ends.
///
/// - Throws (every action): ``MailStore/MailStoreError/messageNotFound(_:)`` for a message that
///   is not shown (never stored, deleted, removed for good, or its account removed), before
///   anything is recorded; the store's errors;
///   ``MailStore/DataDirectoryLockError/unusable(directory:code:)`` when the data directory's
///   lock file cannot be used, before anything is recorded.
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
  ///   has no target in `targets`, or whose target is not one of that account's mailboxes;
  ///   nothing is recorded then.
  @discardableResult
  public func move(_ messages: [MessageID], to targets: [AccountID: MailboxID]) async throws
    -> ActionResult
  {
    var groups: [(target: MailboxID, messages: [MessageID])] = []
    for message in messages {
      let account = try await accountOf(message)
      guard let target = targets[account] else {
        throw MailStoreError.invalidAction("no target mailbox for account \(account)")
      }
      guard try await database.mailboxes(of: account).contains(where: { $0.id == target }) else {
        throw MailStoreError.invalidAction("a message can only move within its account")
      }
      if let index = groups.firstIndex(where: { $0.target == target }) {
        groups[index].messages.append(message)
      } else {
        groups.append((target, [message]))
      }
    }
    return try await act(on: messages) {
      var recorded: [PendingOperationID] = []
      for group in groups {
        recorded += try await sync.record(.move(to: group.target), on: group.messages)
      }
      return recorded
    }
  }

  /// Deletes messages as the user means it (0020): a message outside its account's Trash
  /// moves to the Trash; a message in the Trash is removed for good, only when
  /// `confirmingRemoval` says the user confirmed that.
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

  /// Removes messages for good, wherever they are, without going through the Trash. Callers
  /// confirm it with the user first: there is no way back.
  @discardableResult
  public func removeForGood(_ messages: [MessageID]) async throws -> ActionResult {
    try await act(on: messages) { try await sync.record(.remove, on: messages) }
  }

  /// Sends the queue of the user's actions now, for one account or every stored account, in
  /// a process that does not sync them: one that recorded actions while it could not send them
  /// (offline, or while another process synced), or that waits for an earlier failure to pass.
  /// In a started engine, the accounts that sync are only asked to send at once.
  ///
  /// - Returns: For each account, as for an action: ``ActionDelivery/sent(undone:)`` when the
  ///   queue is empty after (with the actions this send undid), ``ActionDelivery/queued(_:)``
  ///   when operations stay in it, ``ActionDelivery/leftForSyncingProcess`` while another
  ///   process syncs the store.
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
      return try await whileMaySend { maySend in
        try await deliver(accounts, operations: nil, maySend: maySend)
      }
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
  /// is gone from the server (deleted from the store).
  ///
  /// - Throws: ``MailStore/MailStoreError/accountNotFound(_:)`` for an account that is not
  ///   stored; ``MailStore/MailStoreError/mailboxNotFound(_:)`` for an unknown mailbox;
  ///   ``MailStore/MailStoreError/invalidAction(_:)`` for another account's mailbox.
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
      var accounts: [AccountID] = []
      for message in messages {
        let account = try await accountOf(message)
        if !accounts.contains(account) { accounts.append(account) }
      }
      return try await whileMaySend { maySend in
        let operations = try await record()
        let delivery = try await deliver(
          accounts, operations: Set(operations), maySend: maySend)
        return ActionResult(operations: operations, delivery: delivery)
      }
    }
  }

  /// The account of a message that is shown.
  ///
  /// - Throws: ``MailStore/MailStoreError/messageNotFound(_:)`` otherwise.
  private func accountOf(_ message: MessageID) async throws -> AccountID {
    guard let found = try await database.message(message) else {
      throw MailStoreError.messageNotFound(message)
    }
    return found.accountID
  }

  /// Sends the queues of `accounts` now where this process may and the account does not sync
  /// here, and says what became of `operations` (`nil`: of the whole queue).
  private func deliver(
    _ accounts: [AccountID], operations: Set<PendingOperationID>?, maySend: Bool
  ) async throws -> [AccountID: ActionDelivery] {
    var delivery: [AccountID: ActionDelivery] = [:]
    for id in accounts {
      guard maySend else {
        delivery[id] = .leftForSyncingProcess
        continue
      }
      // Its sync was asked to send when the action was recorded.
      guard !(await sync.isSyncing(id)), let account = try await database.account(id) else {
        delivery[id] = .queued(nil)
        continue
      }
      let undoneBefore = Set(try await database.undoneActions(of: id).map(\.id))
      let issue: SyncIssue?
      switch await sync.sendPendingOperationsNow(of: account) {
      case .requested:
        delivery[id] = .queued(nil)
        continue
      case .attempted(let left):
        issue = left
      }
      let pending = try await database.pendingOperations(of: id).map(\.id)
      if pending.contains(where: { operations?.contains($0) ?? true }) {
        delivery[id] = .queued(issue)
        continue
      }
      let undone = try await database.undoneActions(of: id).filter {
        !undoneBefore.contains($0.id) && (operations?.contains($0.operationID) ?? true)
      }
      delivery[id] = .sent(undone: undone)
    }
    return delivery
  }
}
