import Foundation
import GRDB
import MailModel

/// The user's actions on messages (0020): each changes the store at once and, in the same
/// transaction, queues a pending operation for the syncing process to send.
///
/// The store shows the server's state with the pending operations applied on top:
/// - A flag action sets the flag's column; the operation records the value before.
/// - A move puts the row in the target mailbox without a UID there (`Message/uid` is `nil`);
///   the operation records the mailbox, UID and validity it had. The body stays.
/// - A removal for good hides the row from lists, counts and lookups; it stays until the
///   server confirms, so that a refusal can bring it back.
///
/// Sync writes keep these changes (see the sync writes in `MailDatabase`): a header or flag
/// change for a message with pending flag operations is stored and the operations applied again
/// in the same transaction, and what the server says about the UID a pending move left behind
/// (in its source mailbox) is applied to the moved row instead of storing a second copy.
///
/// Operations leave the queue in three ways: ``completeOperation(_:revision:newUID:)`` once
/// the server confirmed one; ``dropOperation(_:reason:)`` when it cannot be sent, which undoes
/// it and every later operation on the same message; and the store's own drops, in the same
/// transaction as a sync write that makes them impossible (the message removed from the server,
/// its mailbox reset or removed). Every undone action is recorded for the report
/// (``undoneActions(of:)``).
extension MailDatabase {
  // MARK: - Actions

  /// Applies `action` to each of `messages` in the local store and queues the operations that
  /// send it, all in one transaction: on any failure nothing is changed and nothing queued.
  ///
  /// - A flag action on a flag that already has a pending operation for the message is merged
  ///   into it (0020): the operation takes the new value and a new revision, keeps its place in
  ///   the queue and the value recorded before the first action, and is sent even when the new
  ///   value matches what the server last reported. A flag action is queued even when the flag
  ///   already has the value: the user's action is sent as given.
  /// - A move to the mailbox the message is already in does nothing. A message whose UID in
  ///   its mailbox is not known yet can be acted on; the operations wait behind the move.
  ///
  /// - Returns: The operations queued or merged into, in order.
  /// - Throws: ``MailStoreError/messageNotFound(_:)`` for a message not shown (not stored, or
  ///   removed for good); ``MailStoreError/mailboxNotFound(_:)`` for an unknown move target;
  ///   ``MailStoreError/invalidAction(_:)`` for a flag no action sets, no flag at all, or a
  ///   move to another account's mailbox.
  @discardableResult
  public func record(_ action: MessageAction, on messages: [MessageID]) async throws
    -> [PendingOperationID]
  {
    try await writer.write { db in
      var recorded: [PendingOperationID] = []
      for message in messages {
        recorded += try Self.record(action, on: message, db)
      }
      return recorded
    }
  }

  /// Applies to each of `messages` the action `plan` chooses for it from where it is, as
  /// ``record(_:on:)`` does, all in one transaction: `plan` sees each message's place as it is
  /// in that transaction, and when it throws (or recording fails), nothing is changed and
  /// nothing queued. For an action that depends on the message, or several actions in one call
  /// (a delete, a move of several accounts' messages).
  ///
  /// The operations are queued by action, in the order each action first came, and in the order
  /// of `messages` within an action: the queue's consecutive operations then do the same thing.
  ///
  /// - Returns: The operations queued or merged into, in order.
  /// - Throws: What `plan` throws; otherwise as ``record(_:on:)``.
  @discardableResult
  public func record(
    on messages: [MessageID],
    planning plan: @escaping @Sendable (MessagePlace) throws -> MessageAction
  ) async throws -> [PendingOperationID] {
    try await writer.write { db in
      var groups: [(action: MessageAction, messages: [MessageID])] = []
      for message in messages {
        let action = try plan(try Self.place(of: message, db))
        if let index = groups.firstIndex(where: { $0.action == action }) {
          groups[index].messages.append(message)
        } else {
          groups.append((action, [message]))
        }
      }
      var recorded: [PendingOperationID] = []
      for group in groups {
        for message in group.messages { recorded += try Self.record(group.action, on: message, db) }
      }
      return recorded
    }
  }

  /// Where a message shown is, with its account's Trash.
  private static func place(of message: MessageID, _ db: Database) throws -> MessagePlace {
    guard
      let row = try Row.fetchOne(
        db,
        sql: """
          SELECT message.mailboxId AS mailboxId, mailbox.accountId AS accountId,
            chosen.id AS chosenTrash, chosen.role AS chosenRole, chosen.path AS chosenPath,
            (SELECT id FROM mailbox AS trash
              WHERE trash.accountId = mailbox.accountId AND trash.role = 'trash'
              ORDER BY trash.path LIMIT 1) AS markedTrash
          FROM message
          JOIN mailbox ON mailbox.id = message.mailboxId
          JOIN account ON account.id = mailbox.accountId
          LEFT JOIN mailbox AS chosen ON chosen.id = account.trashMailboxId
          WHERE message.id = ? AND message.isRemoved = 0
          """,
        arguments: [message.rawValue]),
      let account = UUID(uuidString: row["accountId"])
    else { throw MailStoreError.messageNotFound(message) }
    let trash = (row["markedTrash"] as Int64?) ?? Self.chosenTrash(row)
    return MessagePlace(
      message: message, accountID: AccountID(rawValue: account),
      mailboxID: MailboxID(rawValue: row["mailboxId"]),
      trash: trash.map(MailboxID.init(rawValue:)))
  }

  private static func record(_ action: MessageAction, on message: MessageID, _ db: Database)
    throws -> [PendingOperationID]
  {
    guard
      let row = try Row.fetchOne(
        db,
        sql: """
          SELECT message.*, mailbox.accountId AS accountId
          FROM message JOIN mailbox ON mailbox.id = message.mailboxId
          WHERE message.id = ? AND message.isRemoved = 0
          """,
        arguments: [message.rawValue])
    else { throw MailStoreError.messageNotFound(message) }
    guard try !isKeptSentCopy(message.rawValue, db) else {
      throw MailStoreError.invalidAction(keptSentCopyRefusal)
    }
    let account: String = row["accountId"]
    let mailbox: Int64 = row["mailboxId"]
    let location: [(any DatabaseValueConvertible)?] = [
      account, message.rawValue, mailbox, row["uid"] as Int64?, row["uidValidity"] as Int64?,
    ]
    let insert = """
      INSERT INTO pendingOperation (accountId, messageId, mailboxId, uid, uidValidity, kind,
        flag, value, previousValue, targetMailboxId)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      """

    switch action {
    case .setFlag(let flags, let value):
      var ids: [PendingOperationID] = []
      for column in try actionColumns(flags) {
        if let existing = try Int64.fetchOne(
          db,
          sql: "SELECT id FROM pendingOperation WHERE messageId = ? AND kind = 'flag' AND flag = ?",
          arguments: [message.rawValue, column])
        {
          try db.execute(
            sql: "UPDATE pendingOperation SET value = ?, revision = revision + 1 WHERE id = ?",
            arguments: [value, existing])
          ids.append(PendingOperationID(rawValue: existing))
        } else {
          let previous: Bool = row[column]
          try db.execute(
            sql: insert,
            arguments: StatementArguments(location + ["flag", column, value, previous, nil]))
          ids.append(PendingOperationID(rawValue: db.lastInsertedRowID))
        }
        try db.execute(
          sql: "UPDATE message SET \(column) = ? WHERE id = ?",
          arguments: [value, message.rawValue])
      }
      return ids

    case .move(let target):
      guard
        let targetAccount = try String.fetchOne(
          db, sql: "SELECT accountId FROM mailbox WHERE id = ?", arguments: [target.rawValue])
      else { throw MailStoreError.mailboxNotFound(target) }
      guard targetAccount == account else {
        throw MailStoreError.invalidAction("a message can only move within its account")
      }
      if target.rawValue == mailbox { return [] }
      try db.execute(
        sql: insert,
        arguments: StatementArguments(location + ["move", nil, nil, nil, target.rawValue]))
      let id = PendingOperationID(rawValue: db.lastInsertedRowID)
      try db.execute(
        sql: "UPDATE message SET mailboxId = ?, uid = NULL, uidValidity = NULL WHERE id = ?",
        arguments: [target.rawValue, message.rawValue])
      return [id]

    case .remove:
      try db.execute(
        sql: insert, arguments: StatementArguments(location + ["remove", nil, nil, nil, nil]))
      let id = PendingOperationID(rawValue: db.lastInsertedRowID)
      try db.execute(
        sql: "UPDATE message SET isRemoved = 1 WHERE id = ?", arguments: [message.rawValue])
      return [id]
    }
  }

  /// Why ``record(_:on:)`` refuses an action on a Sent copy kept on this device only.
  static let keptSentCopyRefusal =
    "a Sent copy kept on this device only can be retried or discarded, nothing else"

  /// The columns of the flags an action sets, one per flag.
  private static func actionColumns(_ flags: MessageFlags) throws -> [String] {
    var remaining = flags
    var columns: [String] = []
    for (_, flag) in Rows.flagColumns where flags.contains(flag) {
      guard let column = Rows.actionFlagColumn(flag) else {
        throw MailStoreError.invalidAction("no action sets the deleted flag")
      }
      columns.append(column)
      remaining.remove(flag)
    }
    guard remaining.isEmpty, !columns.isEmpty else {
      throw MailStoreError.invalidAction("a flag action names one or more known flags")
    }
    return columns
  }

  // MARK: - The queue

  /// The pending operations of an account, in the order they are to be sent.
  public func pendingOperations(of account: AccountID) async throws -> [PendingOperation] {
    try await writer.read { db in
      try Row.fetchAll(
        db, sql: "SELECT * FROM pendingOperation WHERE accountId = ? ORDER BY id",
        arguments: [account.rawValue.uuidString]
      ).map { try OperationRow($0).operation() }
    }
  }

  /// Stores what the sending side records about the steps it took for an operation (`nil`
  /// clears it), so that it can resume after a crash or a lost answer.
  ///
  /// - Parameter held: For a move, the message of its target (by UID, with the target's
  ///   validity) that the sending side keeps from being stored as a row of its own while the move
  ///   is resolved: a proven copy whose source is still to be removed, or a match held back until
  ///   the source decides. When the move is dropped, by the sending side or by the store, that
  ///   message is fetched again (``refetchRequests(of:)``) in the same transaction, so that it is
  ///   not left on the server without a row. `nil` holds nothing.
  /// - Returns: Whether the operation is still queued (when not, nothing changed).
  @discardableResult
  package func setProgress(
    _ progress: String?, holding held: StoredUID? = nil, of operation: PendingOperationID
  ) async throws -> Bool {
    try await writer.write { db in
      try db.execute(
        sql: """
          UPDATE pendingOperation SET progress = ?, heldUid = ?, heldUidValidity = ?
          WHERE id = ?
          """,
        arguments: [
          progress, held.map { Int64($0.uid) }, held.map { Int64($0.uidValidity) },
          operation.rawValue,
        ])
      return db.changesCount > 0
    }
  }

  /// Removes an operation the server confirmed, at the revision that was sent.
  ///
  /// - A flag operation leaves the queue; the local state already shows it.
  /// - A move leaves the queue and its `newUID` (the message's UID in the target, as the
  ///   server named it or the target's sync proved it; required) is stored where it belongs:
  ///   on the operations that waited behind the move in the target (up to and including the
  ///   next move, whose source it is), and on the row itself when no later move took the
  ///   message further. A row of the target without pending operations that holds the same UID
  ///   (the target's sync stored the message before the move was resolved) is deleted, so the
  ///   message is shown once, with its own identifier and body.
  ///
  ///   Known gap, for the sending side to handle: while a move is unresolved, the target's sync
  ///   can store the server's copy of the moved message as a second row of the target (a new
  ///   UID there, not known to belong to the moved message), shown beside the moved row. If the
  ///   user acts on that copy, the copy gets pending operations of its own, and completing the
  ///   move with that UID as `newUID` throws ``MailStoreError/uidInUse(_:uid:)``, changing
  ///   nothing: the move stays queued and the message stays shown twice until one of the two
  ///   rows' operations is completed or dropped. The store does not resolve this.
  /// - A removal deletes the message's row and every operation on it.
  /// - An append (a Sent copy) leaves the queue and its `newUID` (required) is stored as a
  ///   move's is, in the mailbox it was appended to; the copy's file is let go (the body is the
  ///   server's from then on).
  ///
  /// - Returns: `false`, changing nothing, when the operation is no longer queued or a later
  ///   action was merged into it since `revision` (it must then be sent again).
  /// - Throws: ``MailStoreError/invalidAction(_:)`` for a move or an append without `newUID`;
  ///   ``MailStoreError/uidInUse(_:uid:)`` when a row of the target with pending operations of
  ///   its own holds `newUID`.
  @discardableResult
  package func completeOperation(
    _ operation: PendingOperationID, revision: Int, newUID: StoredUID? = nil
  ) async throws -> Bool {
    try await writer.write { db in
      guard let op = try Self.operationRow(operation, db), op.revision == revision else {
        return false
      }
      switch op.kind {
      case .flag:
        try db.execute(sql: "DELETE FROM pendingOperation WHERE id = ?", arguments: [op.id])
      case .remove:
        try db.execute(
          sql: "DELETE FROM pendingOperation WHERE messageId = ?", arguments: [op.messageID])
        try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [op.messageID])
      case .move:
        guard let newUID, let target = op.targetMailboxID else {
          throw MailStoreError.invalidAction("a completed move needs the message's new UID")
        }
        try db.execute(sql: "DELETE FROM pendingOperation WHERE id = ?", arguments: [op.id])
        try Self.storeMovedUID(newUID, of: op.messageID, in: target, after: op.id, db)
      case .append:
        guard let newUID else {
          throw MailStoreError.invalidAction("a completed append needs the message's new UID")
        }
        try db.execute(sql: "DELETE FROM pendingOperation WHERE id = ?", arguments: [op.id])
        try Self.storeMovedUID(newUID, of: op.messageID, in: op.mailboxID, after: op.id, db)
        // The server holds the copy: the copy and its file are let go.
        try db.execute(sql: "DELETE FROM sentCopy WHERE messageId = ?", arguments: [op.messageID])
      }
      return true
    }
  }

  private static func storeMovedUID(
    _ uid: StoredUID, of message: Int64, in target: Int64, after operation: Int64,
    _ db: Database
  ) throws {
    let arguments: [(any DatabaseValueConvertible)?] = [Int64(uid.uid), Int64(uid.uidValidity)]
    for later in try operations(of: message, db) where later.id > operation {
      guard later.mailboxID == target, later.uid == nil else { break }
      try db.execute(
        sql: "UPDATE pendingOperation SET uid = ?, uidValidity = ? WHERE id = ?",
        arguments: StatementArguments(arguments + [later.id]))
      if later.kind == .move { return }
    }
    guard
      try Bool.fetchOne(
        db, sql: "SELECT mailboxId = ? AND uid IS NULL FROM message WHERE id = ?",
        arguments: [target, message]) == true
    else { return }
    if let occupant = try Int64.fetchOne(
      db, sql: "SELECT id FROM message WHERE mailboxId = ? AND uid = ?",
      arguments: [target, Int64(uid.uid)])
    {
      guard
        try Bool.fetchOne(
          db, sql: "SELECT EXISTS (SELECT 1 FROM pendingOperation WHERE messageId = ?)",
          arguments: [occupant]) == false
      else { throw MailStoreError.uidInUse(MailboxID(rawValue: target), uid: uid.uid) }
      try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [occupant])
    }
    try db.execute(
      sql: "UPDATE message SET uid = ?, uidValidity = ? WHERE id = ?",
      arguments: StatementArguments(arguments + [message]))
  }

  /// Drops an operation that cannot be sent, with every later operation on the same message,
  /// in one transaction: each is undone, newest first, from what it recorded, and recorded as
  /// an undone action (see ``undoneActions(of:)``) with `reason`.
  ///
  /// Undoing restores each flag's recorded value and brings back a message removed for good.
  /// A move is undone by putting the message back in the mailbox it was moved from, with the
  /// UID it had there. When that is impossible (the UID is not known, unless an earlier move
  /// still pending put the message there and will name it; or the mailbox was reset since; or
  /// another row holds the UID), or when `reason` deletes the message
  /// (``UndoReason/deletesMessage``), the message's row is deleted with every operation on it,
  /// each recorded as undone.
  ///
  /// The message's server state is then to be fetched again (``refetchRequests(of:)``): its
  /// UID when the row stays with one; when the row is deleted, each UID the dropped operations
  /// recorded that is still valid (the message may not be gone after all), except for
  /// ``UndoReason/messageGone`` (the server just said it is), and every message of the mailbox
  /// a move was to put it back in when its UID there was not known. So is the message a dropped
  /// move held back in its target (see ``setProgress(_:holding:of:)``), whatever the reason:
  /// the server may hold it there, and nothing else would store it.
  ///
  /// An append (a Sent copy) is never recorded as undone and never deletes its copy, whatever
  /// the reason: the copy is kept on this device only (``KeptSentCopyReason``), as
  /// ``keepSentCopyOnDevice(_:serverAnswer:at:)`` does.
  ///
  /// - Returns: The undone actions, newest first; empty when the operation is no longer queued.
  @discardableResult
  package func dropOperation(_ operation: PendingOperationID, reason: UndoReason) async throws
    -> [UndoneAction]
  {
    try await writer.write { db in
      guard let op = try Self.operationRow(operation, db) else { return [] }
      if op.kind == .append {
        return try Self.keepSentCopy(
          op, Self.keptReason(droppedFor: reason), serverAnswer: nil, at: nil, db)
      }
      return try Self.drop(from: op, reason: reason, db)
    }
  }

  // MARK: - Undone actions and re-fetches

  /// The user's actions undone in an account and not yet removed from the report, oldest
  /// first.
  public func undoneActions(of account: AccountID) async throws -> [UndoneAction] {
    try await writer.read { db in try Self.undoneActions(of: account, db) }
  }

  /// Observes the undone actions of an account, as ``undoneActions(of:)`` lists them: first the
  /// current list, then a new one after each committed change to it. Only the newest unread
  /// list is kept.
  public func observeUndoneActions(of account: AccountID)
    -> some AsyncSequence<[UndoneAction], any Error> & Sendable
  {
    observe(scheduling: .task) { db in try Self.undoneActions(of: account, db) }
  }

  /// Removes entries from the report of undone actions (the user saw them). Unknown
  /// identifiers are ignored.
  public func removeUndoneActions(_ ids: [UndoneActionID]) async throws {
    try await writer.write { db in
      for id in ids {
        try db.execute(sql: "DELETE FROM undoneAction WHERE id = ?", arguments: [id.rawValue])
      }
    }
  }

  // MARK: - The chosen Trash

  /// The mailbox the user chose as an account's Trash (0020), or `nil`. The chosen Trash
  /// stands in only for a server that marks no mailbox as Trash; it is forgotten when its
  /// mailbox is deleted from the store. The inbox, which cannot be chosen
  /// (``MailModel/Mailbox/mayBeChosenAsTrash``) but an earlier version let through, counts as
  /// no choice, so that the user is asked again.
  ///
  /// - Throws: ``MailStoreError/accountNotFound(_:)`` for an account that is not stored.
  public func chosenTrash(of account: AccountID) async throws -> MailboxID? {
    try await writer.read { db in
      guard
        let row = try Row.fetchOne(
          db,
          sql: """
            SELECT chosen.id AS chosenTrash, chosen.role AS chosenRole, chosen.path AS chosenPath
            FROM account LEFT JOIN mailbox AS chosen ON chosen.id = account.trashMailboxId
            WHERE account.id = ?
            """,
          arguments: [account.rawValue.uuidString])
      else { throw MailStoreError.accountNotFound(account) }
      return Self.chosenTrash(row).map(MailboxID.init(rawValue:))
    }
  }

  /// The chosen Trash of a row with `chosenTrash`, `chosenRole` and `chosenPath` (the chosen
  /// mailbox's columns), unless it is a mailbox that cannot be chosen (the inbox).
  private static func chosenTrash(_ row: Row) -> Int64? {
    guard let id = row["chosenTrash"] as Int64?, let path = row["chosenPath"] as String? else {
      return nil
    }
    let role = (row["chosenRole"] as String?).flatMap(MailboxRole.init(rawValue:)) ?? .none
    return Mailbox.mayBeChosenAsTrash(path: path, role: role) ? id : nil
  }

  /// Chooses one of an account's mailboxes as its Trash, or clears the choice (`nil`): any
  /// mailbox of the account but its inbox (``MailModel/Mailbox/mayBeChosenAsTrash``).
  ///
  /// - Throws: ``MailStoreError/accountNotFound(_:)`` for an account that is not stored;
  ///   ``MailStoreError/mailboxNotFound(_:)`` for an unknown mailbox;
  ///   ``MailStoreError/invalidAction(_:)`` for another account's mailbox, or for the inbox
  ///   (with ``MailModel/Mailbox/inboxAsTrashRefusal``).
  public func setChosenTrash(_ mailbox: MailboxID?, for account: AccountID) async throws {
    try await writer.write { db in
      if let mailbox {
        guard
          let row = try Row.fetchOne(
            db, sql: "SELECT accountId, path, role FROM mailbox WHERE id = ?",
            arguments: [mailbox.rawValue])
        else { throw MailStoreError.mailboxNotFound(mailbox) }
        let owner: String = row["accountId"]
        guard owner == account.rawValue.uuidString else {
          guard
            try Bool.fetchOne(
              db, sql: "SELECT 1 FROM account WHERE id = ?",
              arguments: [account.rawValue.uuidString]) != nil
          else { throw MailStoreError.accountNotFound(account) }
          throw MailStoreError.invalidAction("an account's Trash is one of its own mailboxes")
        }
        let role = MailboxRole(rawValue: row["role"]) ?? .none
        guard Mailbox.mayBeChosenAsTrash(path: row["path"], role: role) else {
          throw MailStoreError.invalidAction(Mailbox.inboxAsTrashRefusal)
        }
      }
      try db.execute(
        sql: "UPDATE account SET trashMailboxId = ? WHERE id = ?",
        arguments: [mailbox?.rawValue, account.rawValue.uuidString])
      if db.changesCount == 0 { throw MailStoreError.accountNotFound(account) }
    }
  }

  /// The header of a stored message, also when the user removed it for good and it is no
  /// longer shown (a removal waiting behind a move): what the sending side matches the server's
  /// copy of a moved message against. `nil` when no such row exists.
  package func storedHeader(of message: MessageID) async throws -> MessageHeader? {
    try await writer.read { db in
      try Row.fetchOne(
        db,
        sql: """
          SELECT \(Rows.messageSelection)
          FROM message JOIN mailbox ON mailbox.id = message.mailboxId
          WHERE message.id = ?
          """,
        arguments: [message.rawValue]
      ).map { try Rows.message($0, JSONDecoder()).header }
    }
  }

  /// The re-fetches dropped operations asked for in an account's mailboxes, by mailbox and
  /// UID (every message of a mailbox first).
  package func refetchRequests(of account: AccountID) async throws -> [RefetchRequest] {
    try await writer.read { db in
      try Row.fetchAll(
        db,
        sql: """
          SELECT refetchRequest.* FROM refetchRequest
          JOIN mailbox ON mailbox.id = refetchRequest.mailboxId
          WHERE mailbox.accountId = ?
          ORDER BY refetchRequest.mailboxId, refetchRequest.uid
          """,
        arguments: [account.rawValue.uuidString]
      ).map { row in
        let uid: Int64 = row["uid"]
        let validity: Int64? = row["uidValidity"]
        return RefetchRequest(
          mailboxID: MailboxID(rawValue: row["mailboxId"]),
          uid: validity.map {
            StoredUID(
              uid: UInt32(truncatingIfNeeded: uid), uidValidity: UInt32(truncatingIfNeeded: $0))
          })
      }
    }
  }

  /// Asks for the message with `uid` in `mailbox` to be fetched again (``refetchRequests(of:)``):
  /// for the sending side, a message it knows the server holds there that is not stored (an
  /// original whose removal after a proven copy failed, or a message of a move's target held
  /// back as the move's match until the move's outcome was known).
  package func requestRefetch(_ uid: StoredUID, in mailbox: MailboxID) async throws {
    try await writer.write { db in
      try Self.requestRefetch(
        mailbox: mailbox.rawValue, uid: Int64(uid.uid), validity: Int64(uid.uidValidity), db)
    }
  }

  /// Deletes the row of `mailbox` stored under `uid` (at that validity) when no operation is
  /// pending on it, checked in the same transaction as the deletion: for the sending side, a
  /// row an earlier sync stored for a message that is to become a moved row (a proven copy).
  /// A row the user acted on meanwhile is kept.
  ///
  /// - Returns: Whether a row was deleted.
  @discardableResult
  package func removeMessageWithoutOperations(_ uid: StoredUID, in mailbox: MailboxID)
    async throws -> Bool
  {
    try await writer.write { db in
      try db.execute(
        sql: """
          DELETE FROM message
          WHERE mailboxId = ? AND uid = ? AND uidValidity = ?
            AND NOT EXISTS (SELECT 1 FROM pendingOperation WHERE messageId = message.id)
          """,
        arguments: [mailbox.rawValue, Int64(uid.uid), Int64(uid.uidValidity)])
      return db.changesCount > 0
    }
  }

  /// Removes re-fetch requests that were served. Unknown ones are ignored.
  package func removeRefetchRequests(_ requests: [RefetchRequest]) async throws {
    try await writer.write { db in
      for request in requests {
        try db.execute(
          sql: "DELETE FROM refetchRequest WHERE mailboxId = ? AND uid = ?",
          arguments: [request.mailboxID.rawValue, Int64(request.uid?.uid ?? 0)])
      }
    }
  }

  private static func undoneActions(of account: AccountID, _ db: Database) throws
    -> [UndoneAction]
  {
    try undoneActions(where: "accountId = ?", [account.rawValue.uuidString], db)
  }

  private static func undoneActions(
    where filter: String, _ arguments: StatementArguments, _ db: Database
  ) throws -> [UndoneAction] {
    let decoder = JSONDecoder()
    return try Row.fetchAll(
      db, sql: "SELECT * FROM undoneAction WHERE \(filter) ORDER BY id", arguments: arguments
    ).map { row in
      let kind: String = row["kind"]
      let action: UndoneAction.Action
      switch kind {
      case "flag": action = .setFlag(try Rows.actionFlag(column: row["flag"]), row["value"])
      case "move": action = .move(toPath: row["targetPath"])
      case "remove": action = .remove
      default: throw MailStoreError.corruptValue(column: "kind", value: kind)
      }
      let reasonText: String = row["reason"]
      guard let reason = UndoReason(rawValue: reasonText) else {
        throw MailStoreError.corruptValue(column: "reason", value: reasonText)
      }
      return UndoneAction(
        id: UndoneActionID(rawValue: row["id"]),
        accountID: try Rows.accountID(row["accountId"]),
        operationID: PendingOperationID(rawValue: row["operationId"]),
        droppedOperationID: PendingOperationID(rawValue: row["droppedOperationId"]),
        messageID: MessageID(rawValue: row["messageId"]), action: action, reason: reason,
        mailboxPath: row["mailboxPath"], subject: row["subject"],
        from: try Rows.decodeJSON(row["fromAddresses"], decoder),
        receivedDate: Rows.date(millis: row["receivedDate"]))
    }
  }

  // MARK: - Undoing

  /// One row of `pendingOperation`.
  struct OperationRow {
    enum Kind: String {
      case flag, move, remove, append
    }

    var id: Int64
    var accountID: String
    var messageID: Int64
    var kind: Kind
    var mailboxID: Int64
    var uid: Int64?
    var uidValidity: Int64?
    var flag: String?
    var value: Bool?
    var previousValue: Bool?
    var targetMailboxID: Int64?
    var revision: Int
    var progress: String?
    var heldUID: Int64?
    var heldUIDValidity: Int64?

    init(_ row: Row) throws {
      let kindText: String = row["kind"]
      guard let kind = Kind(rawValue: kindText) else {
        throw MailStoreError.corruptValue(column: "kind", value: kindText)
      }
      id = row["id"]
      accountID = row["accountId"]
      messageID = row["messageId"]
      self.kind = kind
      mailboxID = row["mailboxId"]
      uid = row["uid"]
      uidValidity = row["uidValidity"]
      flag = row["flag"]
      value = row["value"]
      previousValue = row["previousValue"]
      targetMailboxID = row["targetMailboxId"]
      revision = row["revision"]
      progress = row["progress"]
      heldUID = row["heldUid"]
      heldUIDValidity = row["heldUidValidity"]
    }

    func operation() throws -> PendingOperation {
      let operationKind: PendingOperation.Kind
      switch kind {
      case .flag:
        guard let flag, let value, let previousValue else {
          throw MailStoreError.corruptValue(column: "flag", value: flag ?? "NULL")
        }
        operationKind = .setFlag(
          try Rows.actionFlag(column: flag), value: value, previousValue: previousValue)
      case .move:
        guard let targetMailboxID else {
          throw MailStoreError.corruptValue(column: "targetMailboxId", value: "NULL")
        }
        operationKind = .move(to: MailboxID(rawValue: targetMailboxID))
      case .remove:
        operationKind = .remove
      case .append:
        operationKind = .append
      }
      return PendingOperation(
        id: PendingOperationID(rawValue: id), accountID: try Rows.accountID(accountID),
        messageID: MessageID(rawValue: messageID), kind: operationKind,
        mailboxID: MailboxID(rawValue: mailboxID),
        uid: storedUID, revision: revision, progress: progress)
    }

    /// The mailbox a move or an append puts the message in.
    var placedMailboxID: Int64? {
      switch kind {
      case .move: targetMailboxID
      case .append: mailboxID
      case .flag, .remove: nil
      }
    }

    var storedUID: StoredUID? {
      guard let uid, let uidValidity else { return nil }
      return StoredUID(
        uid: UInt32(truncatingIfNeeded: uid), uidValidity: UInt32(truncatingIfNeeded: uidValidity))
    }
  }

  static func operationRow(_ id: PendingOperationID, _ db: Database) throws -> OperationRow? {
    try Row.fetchOne(
      db, sql: "SELECT * FROM pendingOperation WHERE id = ?", arguments: [id.rawValue]
    )
    .map(OperationRow.init)
  }

  /// The operations on a message, in queue order.
  static func operations(of message: Int64, _ db: Database) throws -> [OperationRow] {
    try Row.fetchAll(
      db, sql: "SELECT * FROM pendingOperation WHERE messageId = ? ORDER BY id",
      arguments: [message]
    ).map(OperationRow.init)
  }

  /// Drops `first` and every later operation on its message, as
  /// ``dropOperation(_:reason:)`` describes.
  @discardableResult
  static func drop(from first: OperationRow, reason: UndoReason, _ db: Database) throws
    -> [UndoneAction]
  {
    let all = try operations(of: first.messageID, db)
    guard var start = all.firstIndex(where: { $0.id == first.id }),
      let message = try Row.fetchOne(
        db, sql: "SELECT * FROM message WHERE id = ?", arguments: [first.messageID])
    else { return [] }

    var deletes = reason.deletesMessage
    var restoredPlace: (mailbox: Int64, uid: Int64?, validity: Int64?)?
    var wholeMailboxRefetch: Int64?
    if !deletes, let move = all[start...].first(where: { $0.kind == .move }) {
      // Back where the earliest dropped move found the message.
      if let uid = move.uid, let validity = move.uidValidity {
        let current = try Int64.fetchOne(
          db, sql: "SELECT uidValidity FROM mailbox WHERE id = ?", arguments: [move.mailboxID])
        let occupied =
          try Bool.fetchOne(
            db,
            sql:
              "SELECT EXISTS (SELECT 1 FROM message WHERE mailboxId = ? AND uid = ? AND id <> ?)",
            arguments: [move.mailboxID, uid, first.messageID]) ?? false
        if current == validity && !occupied {
          restoredPlace = (move.mailboxID, uid, validity)
        } else {
          deletes = true
        }
      } else if all[..<start].last(where: { $0.placedMailboxID != nil })?.placedMailboxID
        == move.mailboxID
      {
        // An earlier move or append, still pending, put the message there and names it when it
        // completes.
        restoredPlace = (move.mailboxID, nil, nil)
      } else {
        deletes = true
        wholeMailboxRefetch = move.mailboxID
      }
    }
    // A deleted row takes every operation on it along.
    if deletes { start = all.startIndex }
    let dropped = all[start...]

    var undone: [UndoneAction] = []
    // An append is the store's own, not the user's action: never reported as undone.
    for op in dropped.reversed() where op.kind != .append {
      undone.append(try recordUndone(op, droppedBy: first.id, reason: reason, message, db))
    }
    try releaseHeld(dropped, db)
    try db.execute(
      sql: "DELETE FROM pendingOperation WHERE messageId = ? AND id >= ?",
      arguments: [first.messageID, dropped.first?.id ?? first.id])

    if deletes {
      try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [first.messageID])
      // What the server has under the UIDs the operations recorded, where still valid: the
      // message itself if it was not gone after all. Not when the server just said it is.
      for op in dropped where reason != .messageGone {
        guard let uid = op.uid, let validity = op.uidValidity,
          try Int64.fetchOne(
            db, sql: "SELECT uidValidity FROM mailbox WHERE id = ?", arguments: [op.mailboxID])
            == validity
        else { continue }
        try requestRefetch(mailbox: op.mailboxID, uid: uid, validity: validity, db)
      }
    } else {
      var assignments: [String] = []
      var arguments: StatementArguments = []
      for op in dropped where op.kind == .flag {
        if let flag = op.flag, let previous = op.previousValue {
          assignments.append("\(flag) = ?")
          arguments += [previous]
        }
      }
      if dropped.contains(where: { $0.kind == .remove }) { assignments.append("isRemoved = 0") }
      if let restoredPlace {
        assignments.append("mailboxId = ?, uid = ?, uidValidity = ?")
        arguments += [restoredPlace.mailbox, restoredPlace.uid, restoredPlace.validity]
      }
      if !assignments.isEmpty {
        arguments += [first.messageID]
        try db.execute(
          sql: "UPDATE message SET \(assignments.joined(separator: ", ")) WHERE id = ?",
          arguments: arguments)
      }
      let place = try Row.fetchOne(
        db, sql: "SELECT mailboxId, uid, uidValidity FROM message WHERE id = ?",
        arguments: [first.messageID])
      if let place, let uid = place["uid"] as Int64? {
        try requestRefetch(
          mailbox: place["mailboxId"], uid: uid, validity: place["uidValidity"], db)
      }
    }
    if let wholeMailboxRefetch {
      try requestRefetch(mailbox: wholeMailboxRefetch, uid: 0, validity: nil, db)
    }
    return undone
  }

  /// Asks for the messages that the moves among `operations` held back in their targets (see
  /// ``setProgress(_:holding:of:)``) to be fetched again, where the target still has the
  /// validity they were held at: the operations are about to leave the queue, and nothing else
  /// would store those messages.
  static func releaseHeld(_ operations: some Sequence<OperationRow>, _ db: Database) throws {
    for op in operations where op.kind == .move {
      guard let uid = op.heldUID, let validity = op.heldUIDValidity,
        let target = op.targetMailboxID,
        try Int64.fetchOne(
          db, sql: "SELECT uidValidity FROM mailbox WHERE id = ?", arguments: [target])
          == validity
      else { continue }
      try requestRefetch(mailbox: target, uid: uid, validity: validity, db)
    }
  }

  private static func requestRefetch(
    mailbox: Int64, uid: Int64, validity: Int64?, _ db: Database
  ) throws {
    try db.execute(
      sql: "INSERT OR REPLACE INTO refetchRequest (mailboxId, uid, uidValidity) VALUES (?, ?, ?)",
      arguments: [mailbox, uid, validity])
  }

  private static func recordUndone(
    _ op: OperationRow, droppedBy dropped: Int64, reason: UndoReason, _ message: Row,
    _ db: Database
  ) throws -> UndoneAction {
    func path(_ mailbox: Int64) throws -> String {
      try String.fetchOne(db, sql: "SELECT path FROM mailbox WHERE id = ?", arguments: [mailbox])
        ?? ""
    }
    let targetPath = try op.targetMailboxID.map(path)
    try db.execute(
      sql: """
        INSERT INTO undoneAction (accountId, operationId, droppedOperationId, messageId, kind,
          flag, value, targetPath, reason, mailboxPath, subject, fromAddresses, receivedDate)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
      arguments: [
        op.accountID, op.id, dropped, op.messageID, op.kind.rawValue, op.flag, op.value,
        targetPath, reason.rawValue, try path(op.mailboxID), message["subject"] as String?,
        message["fromAddresses"] as String?, message["receivedDate"] as Int64,
      ])
    let id = db.lastInsertedRowID
    guard let action = try undoneActions(where: "id = ?", [id], db).first else {
      throw MailStoreError.corruptValue(column: "undoneAction.id", value: "\(id)")
    }
    return action
  }

  // MARK: - Sync writes

  /// Settles the operations of the messages of `mailbox` (with a UID) that `filter` selects,
  /// before a sync write deletes them because the server no longer has them: a message the user
  /// removed for good is gone as asked, and its operations leave the queue silently; every
  /// other message's operations are dropped as ``UndoReason/messageGone`` (its row deleted).
  ///
  /// Only rows in the mailbox with that UID are concerned: the UID a pending move left behind
  /// in its source is expected to vanish once the move is done, and the move resolves it.
  static func settleOperations(
    ofMessagesGoneFrom mailbox: MailboxID, where filter: String, _ arguments: StatementArguments,
    _ db: Database
  ) throws {
    let messages = try Int64.fetchAll(
      db,
      sql: """
        SELECT DISTINCT pendingOperation.messageId FROM pendingOperation
        JOIN message ON message.id = pendingOperation.messageId
        WHERE message.mailboxId = ? AND message.uid IS NOT NULL AND (\(filter))
        """,
      arguments: [mailbox.rawValue] + arguments)
    for message in messages {
      try settleOperations(ofGoneMessage: message, db)
    }
  }

  /// Settles the operations of one message the server no longer has, as
  /// ``settleOperations(ofMessagesGoneFrom:where:_:_:)`` does.
  static func settleOperations(ofGoneMessage message: Int64, _ db: Database) throws {
    let operations = try operations(of: message, db)
    guard let first = operations.first else { return }
    if operations.contains(where: { $0.kind == .remove }) {
      try releaseHeld(operations, db)
      try db.execute(sql: "DELETE FROM pendingOperation WHERE messageId = ?", arguments: [message])
    } else {
      try drop(from: first, reason: .messageGone, db)
    }
  }

  /// Drops, as ``UndoReason/mailboxReset``, the operations of every message whose UID in
  /// `mailbox` a reset to the validity `kept` (`nil`: none is kept) voids: a row of the
  /// mailbox with a UID at another validity, or an operation that recorded such a UID there (a
  /// move from it). Their rows are deleted. A row moved into the mailbox and still without a
  /// UID there keeps its operations: the reset voids no UID of it.
  static func dropOperationsVoidedByReset(
    of mailbox: MailboxID, keeping kept: Int64?, _ db: Database
  ) throws {
    let messages = try Int64.fetchAll(
      db,
      sql: """
        SELECT messageId FROM pendingOperation
        WHERE mailboxId = :mailbox AND uid IS NOT NULL AND uidValidity IS NOT :kept
        UNION
        SELECT pendingOperation.messageId FROM pendingOperation
        JOIN message ON message.id = pendingOperation.messageId
        WHERE message.mailboxId = :mailbox AND message.uid IS NOT NULL
          AND message.uidValidity IS NOT :kept
        """,
      arguments: ["mailbox": mailbox.rawValue, "kept": kept])
    for message in messages {
      if let first = try operations(of: message, db).first {
        try drop(from: first, reason: .mailboxReset, db)
      }
    }
  }

  /// Drops the operations that mailboxes about to be deleted make impossible, from the
  /// earliest operation of each message that names one: a move to one of them goes back to
  /// its source (``UndoReason/targetMailboxGone``); any other operation is dropped as
  /// ``UndoReason/mailboxGone`` (the row deleted). Afterwards no operation names them.
  ///
  /// A message the user removed for good whose operations would be dropped as
  /// ``UndoReason/mailboxGone`` is treated as one the server reports gone
  /// (``settleOperations(ofGoneMessage:_:)``): a mailbox gone from the server takes its
  /// messages with it, so the removal is done as asked; its operations leave the queue
  /// silently, nothing is reported, and the row is deleted.
  ///
  /// A Sent copy whose append's mailbox is about to be deleted is kept on this device only
  /// (``KeptSentCopyReason/sentMailboxGone``, see ``keepSentCopy(_:_:serverAnswer:at:_:)``),
  /// wherever its message is, removed for good or not: the server never held it.
  static func dropOperations(inRemovedMailboxes removed: Set<Int64>, _ db: Database) throws {
    guard !removed.isEmpty else { return }
    let list = Array(repeating: "?", count: removed.count).joined(separator: ", ")
    let ids = Array(removed)
    let messages = try Int64.fetchAll(
      db,
      sql: """
        SELECT DISTINCT pendingOperation.messageId FROM pendingOperation
        JOIN message ON message.id = pendingOperation.messageId
        WHERE pendingOperation.mailboxId IN (\(list))
          OR pendingOperation.targetMailboxId IN (\(list)) OR message.mailboxId IN (\(list))
        """,
      arguments: StatementArguments(ids + ids + ids))
    for message in messages {
      let operations = try operations(of: message, db)
      guard
        let first = operations.first(where: {
          removed.contains($0.mailboxID) || $0.targetMailboxID.map(removed.contains) == true
        })
      else { continue }
      if first.kind == .move, !removed.contains(first.mailboxID) {
        try drop(from: first, reason: .targetMailboxGone, db)
      } else if operations.contains(where: { $0.kind == .remove }) {
        try releaseHeld(operations, db)
        try db.execute(
          sql: "DELETE FROM pendingOperation WHERE messageId = ?", arguments: [message])
        try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [message])
      } else if first.kind == .append {
        try keepSentCopy(first, .sentMailboxGone, serverAnswer: nil, at: nil, db)
      } else {
        try drop(from: first, reason: .mailboxGone, db)
      }
    }
  }

  /// The messages a pending move took out of `mailbox` while its UID there (at the mailbox's
  /// current validity) is still the server's: by that UID. What the server says about such a
  /// UID is applied to the moved row.
  static func movedAway(from mailbox: MailboxID, _ db: Database) throws -> [UInt32: Int64] {
    let rows = try Row.fetchAll(
      db,
      sql: """
        SELECT pendingOperation.uid, pendingOperation.messageId FROM pendingOperation, mailbox
        WHERE mailbox.id = ? AND \(movedAwayCondition)
        """,
      arguments: [mailbox.rawValue])
    var moved: [UInt32: Int64] = [:]
    for row in rows {
      moved[UInt32(truncatingIfNeeded: row["uid"] as Int64)] = row["messageId"]
    }
    return moved
  }

  /// The pending flag operations of the messages in a mailbox (both arguments) and of those a
  /// pending move took out of it. `CROSS JOIN` keeps the queue as the outer loop, each message
  /// found by its key: with a plain join, SQLite reads the mailbox's whole date index for the
  /// `OR` (`OperationsTests.reapplyingPendingFlagsReadsTheQueueNotTheMailbox`).
  static let pendingFlagsQuery = """
    SELECT pendingOperation.messageId, pendingOperation.flag, pendingOperation.value
    FROM pendingOperation CROSS JOIN message ON message.id = pendingOperation.messageId
    WHERE pendingOperation.kind = 'flag'
      AND (message.mailboxId = ? OR message.id IN (
        SELECT messageId FROM pendingOperation
        WHERE kind = 'move' AND mailboxId = ? AND uid IS NOT NULL))
    """

  /// Applies again the pending flag operations of the messages in `mailbox` and of those a
  /// pending move took out of it, after a sync write stored the server's flags for them.
  ///
  /// It runs after every sync write, so it reads the pending flag operations (the queue, short)
  /// and looks up each one's message by its key, never the mailbox's messages: without pending
  /// flag operations it costs nothing however large the mailbox.
  static func reapplyPendingFlags(in mailbox: MailboxID, _ db: Database) throws {
    let rows = try Row.fetchAll(
      db, sql: pendingFlagsQuery, arguments: [mailbox.rawValue, mailbox.rawValue])
    for row in rows {
      let flag: String = row["flag"]
      _ = try Rows.actionFlag(column: flag)
      try db.execute(
        sql: "UPDATE message SET \(flag) = ? WHERE id = ?",
        arguments: [row["value"] as Bool, row["messageId"] as Int64])
    }
  }
}

extension Mailbox {
  /// Whether the user may choose this mailbox as its account's Trash (0020): any mailbox but
  /// the inbox, where deleted messages would stay among the new ones and deleting there again
  /// would remove them for good. The one rule for every client: the store refuses the inbox
  /// (``MailStore/MailDatabase/setChosenTrash(_:for:)``), and a client may check it first.
  public var mayBeChosenAsTrash: Bool { Self.mayBeChosenAsTrash(path: path, role: role) }

  /// Whether a mailbox at `path` with `role` may be chosen as a Trash; see
  /// ``mayBeChosenAsTrash``. The inbox has the inbox role, and its path is `INBOX` whatever the
  /// server's case (the IMAP client names it so).
  static func mayBeChosenAsTrash(path: String, role: MailboxRole) -> Bool {
    role != .inbox && path != "INBOX"
  }

  /// The reason of the store's refusal of the inbox as a chosen Trash
  /// (``MailStore/MailStoreError/invalidAction(_:)``).
  public static let inboxAsTrashRefusal = "the inbox cannot be an account's Trash"
}
