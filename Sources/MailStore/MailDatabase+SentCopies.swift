import Foundation
import GRDB
import MailModel

/// Sent copies the app files itself (0026). A copy is stored when the server accepts the
/// message, as a Sent copy (a `sentCopy` row with its file and what its list needs) and its local
/// message in the Sent mailbox (without a UID; its body is the copy's file), and appended to the
/// server through the queue of pending operations (0020) by an append operation
/// (``PendingOperation/Kind/append``).
///
/// - The server named the copy's UID: ``completeOperation(_:revision:newUID:)`` stores it on the
///   message (and on the operations that waited behind the append), and lets go of the copy and
///   its file; the body is then the server's, downloaded as any other.
/// - The server refused it for good: ``keepSentCopyOnDevice(_:serverAnswer:at:)`` keeps it on
///   this device only, its message still in Sent, marked and listed
///   (``sentCopiesKeptOnDevice(of:)``) for the report. ``dropOperation(_:reason:)`` of an append
///   keeps it the same way, whatever the reason (``KeptSentCopyReason``).
/// - The mailbox it was to be appended to is gone while the append waits: the copy is kept, as
///   ``KeptSentCopyReason/sentMailboxGone``. Its local message goes with the mailbox; if the
///   user had moved it elsewhere meanwhile, that move is undone and reported
///   (``UndoReason/mailboxGone``) and the message deleted: the server never held it, and the
///   copy is kept on this device instead. Any other way its message's row is deleted keeps the
///   copy the same way (the schema's trigger), so that no copy the server does not hold is lost.
///
/// A kept copy is never removed locally but by the user (``discardKeptSentCopy(_:)``) or with
/// its account; the user can retry it into the account's current Sent mailbox
/// (``retrySentCopy(_:)``). No other action applies to its message (``record(_:on:)`` refuses).
extension MailDatabase {
  /// Keeps a Sent copy the server refused for good on this device only, in one transaction: the
  /// append operation leaves the queue, every later operation on its message is dropped and
  /// undone as ``UndoReason/refused`` (the message goes back to the append's mailbox, without a
  /// UID), and the copy is marked ``KeptSentCopyReason/refused`` with the server's answer.
  ///
  /// - Returns: The later actions undone, newest first.
  /// - Throws: ``MailStoreError/invalidAction(_:)`` for an operation that is not an append.
  @discardableResult
  package func keepSentCopyOnDevice(
    _ operation: PendingOperationID, serverAnswer: String, at date: Date
  ) async throws -> [UndoneAction] {
    try await writer.write { db in
      guard let op = try Self.operationRow(operation, db) else { return [] }
      guard op.kind == .append else {
        throw MailStoreError.invalidAction("only a Sent copy's append is kept on the device")
      }
      return try Self.keepSentCopy(
        op, .refused, serverAnswer: serverAnswer, at: date, db)
    }
  }

  /// Keeps the copy of an append on this device only, in the caller's transaction: the later
  /// operations on its message are dropped (as ``UndoReason/mailboxGone`` when the mailbox is
  /// gone, which deletes the message, else as ``UndoReason/refused``), the append leaves the
  /// queue, and the copy is marked with `reason`.
  @discardableResult
  static func keepSentCopy(
    _ op: OperationRow, _ reason: KeptSentCopyReason, serverAnswer: String?, at date: Date?,
    _ db: Database
  ) throws -> [UndoneAction] {
    let copy = try Int64.fetchOne(
      db, sql: "SELECT id FROM sentCopy WHERE messageId = ?", arguments: [op.messageID])
    var undone: [UndoneAction] = []
    if let later = try operations(of: op.messageID, db).first(where: { $0.id > op.id }) {
      undone = try drop(
        from: later, reason: reason == .sentMailboxGone ? .mailboxGone : .refused, db)
    }
    try db.execute(sql: "DELETE FROM pendingOperation WHERE id = ?", arguments: [op.id])
    // Last: a message deleted on the way marked its copy as gone with its mailbox (the trigger).
    try db.execute(
      sql: "UPDATE sentCopy SET keptReason = ?, serverAnswer = ?, keptAt = ? WHERE id = ?",
      arguments: [reason.rawValue, serverAnswer, date.map(Rows.millis), copy])
    return undone
  }

  /// Why an append dropped for `reason` keeps its copy.
  static func keptReason(droppedFor reason: UndoReason) -> KeptSentCopyReason {
    switch reason {
    case .refused: .refused
    case .mailboxGone, .targetMailboxGone: .sentMailboxGone
    case .failed, .messageGone, .mailboxReset: .failed
    }
  }

  /// The Sent copies of an account kept on this device only, in the order they were stored.
  public func sentCopiesKeptOnDevice(of account: AccountID) async throws -> [KeptSentCopy] {
    try await writer.read { db in try Self.keptSentCopies(of: account, db) }
  }

  /// Observes the Sent copies of an account kept on this device only, as
  /// ``sentCopiesKeptOnDevice(of:)`` lists them. Only the newest unread list is kept.
  public func observeSentCopiesKeptOnDevice(of account: AccountID)
    -> some AsyncSequence<[KeptSentCopy], any Error> & Sendable
  {
    observeSentCopiesKeptOnDevice(of: account, scheduling: .task)
  }

  /// ``observeSentCopiesKeptOnDevice(of:)`` with a chosen scheduler, so that tests can tell when
  /// a value has been delivered.
  func observeSentCopiesKeptOnDevice(
    of account: AccountID, scheduling scheduler: some ValueObservationScheduler
  ) -> AsyncValueObservation<[KeptSentCopy]> {
    observe(scheduling: scheduler) { db in try Self.keptSentCopies(of: account, db) }
  }

  /// The user retries a Sent copy kept on this device only, in one transaction: it is filed in
  /// the account's current Sent mailbox (``SentSettings/sentMailbox``): its local message moves
  /// there, or a new one is stored there when it has none, and a new append is queued.
  ///
  /// - Returns: The new append.
  /// - Throws: ``MailModel/OutgoingMailError/sentCopyNotKept(_:)``;
  ///   ``MailModel/OutgoingMailError/noSentMailbox(_:)`` when the account has no Sent mailbox
  ///   (nothing changed).
  @discardableResult
  public func retrySentCopy(_ copy: SentCopyID) async throws -> PendingOperationID {
    try await writer.write { db in
      guard
        let row = try Row.fetchOne(
          db,
          sql: "SELECT accountId, messageId FROM sentCopy WHERE id = ? AND keptReason IS NOT NULL",
          arguments: [copy.rawValue])
      else { throw OutgoingMailError.sentCopyNotKept(copy) }
      let account = try Rows.accountID(row["accountId"])
      guard let sent = try Self.sentSettings(of: account, db).sentMailbox else {
        throw OutgoingMailError.noSentMailbox(account)
      }
      try db.execute(
        sql: """
          UPDATE sentCopy SET keptReason = NULL, serverAnswer = NULL, keptAt = NULL WHERE id = ?
          """,
        arguments: [copy.rawValue])
      if let message = row["messageId"] as Int64? {
        try db.execute(
          sql: "UPDATE message SET mailboxId = ? WHERE id = ?",
          arguments: [sent.rawValue, message])
        return try Self.queueAppend(of: message, to: sent.rawValue, row["accountId"], db)
      }
      return try Self.storeCopyMessage(copy.rawValue, in: sent.rawValue, row["accountId"], db).1
    }
  }

  /// The user discards a Sent copy kept on this device only: it is deleted with its local
  /// message, if it has one (its file is let go).
  ///
  /// - Throws: ``MailModel/OutgoingMailError/sentCopyNotKept(_:)``.
  public func discardKeptSentCopy(_ copy: SentCopyID) async throws {
    try await writer.write { db in
      guard
        let row = try Row.fetchOne(
          db, sql: "SELECT messageId FROM sentCopy WHERE id = ? AND keptReason IS NOT NULL",
          arguments: [copy.rawValue])
      else { throw OutgoingMailError.sentCopyNotKept(copy) }
      try db.execute(sql: "DELETE FROM sentCopy WHERE id = ?", arguments: [copy.rawValue])
      if let message = row["messageId"] as Int64? {
        try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [message])
      }
    }
  }

  /// The file of a message's local Sent copy, while the store keeps one.
  package func sentCopyFile(of message: MessageID) async throws -> OutgoingFile? {
    try await writer.read { db in
      try Row.fetchOne(
        db, sql: "SELECT accountId, fileName, fileSize FROM sentCopy WHERE messageId = ?",
        arguments: [message.rawValue]
      ).map(Rows.outgoingFile)
    }
  }

  /// Whether a message is the local message of a Sent copy kept on this device only.
  static func isKeptSentCopy(_ message: Int64, _ db: Database) throws -> Bool {
    try Bool.fetchOne(
      db, sql: "SELECT keptReason IS NOT NULL FROM sentCopy WHERE messageId = ?",
      arguments: [message]) == true
  }

  /// Stores the local message of a Sent copy in `mailbox`, from what the copy keeps (without a
  /// UID, seen, received when the server accepted it, as large as the copy's file), and queues
  /// its append.
  ///
  /// - Returns: The message and its append.
  static func storeCopyMessage(
    _ copy: Int64, in mailbox: Int64, _ account: String, _ db: Database
  ) throws -> (Int64, PendingOperationID) {
    try db.execute(
      sql: """
        INSERT INTO message (mailboxId, messageIdHeader, inReplyTo, referencesHeader, subject,
          fromAddresses, toAddresses, ccAddresses, bccAddresses, sentDate, receivedDate, size,
          isSeen)
        SELECT ?, messageIdHeader, inReplyTo, referencesHeader, subject, fromAddresses,
          toAddresses, ccAddresses, bccAddresses, sentDate, sentAt, fileSize, 1
        FROM sentCopy WHERE id = ?
        """,
      arguments: [mailbox, copy])
    let message = db.lastInsertedRowID
    try db.execute(
      sql: "UPDATE sentCopy SET messageId = ? WHERE id = ?", arguments: [message, copy])
    return (message, try queueAppend(of: message, to: mailbox, account, db))
  }

  private static func queueAppend(
    of message: Int64, to mailbox: Int64, _ account: String, _ db: Database
  ) throws -> PendingOperationID {
    try db.execute(
      sql: """
        INSERT INTO pendingOperation (accountId, messageId, mailboxId, kind)
        VALUES (?, ?, ?, 'append')
        """,
      arguments: [account, message, mailbox])
    return PendingOperationID(rawValue: db.lastInsertedRowID)
  }

  private static func keptSentCopies(of account: AccountID, _ db: Database) throws
    -> [KeptSentCopy]
  {
    let decoder = JSONDecoder()
    return try Row.fetchAll(
      db,
      sql: """
        SELECT sentCopy.*, message.mailboxId FROM sentCopy
        LEFT JOIN message ON message.id = sentCopy.messageId
        WHERE sentCopy.accountId = ? AND sentCopy.keptReason IS NOT NULL
        ORDER BY sentCopy.id
        """,
      arguments: [account.rawValue.uuidString]
    ).map { row in
      let reasonText: String = row["keptReason"]
      guard let reason = KeptSentCopyReason(rawValue: reasonText) else {
        throw MailStoreError.corruptValue(column: "keptReason", value: reasonText)
      }
      return KeptSentCopy(
        id: SentCopyID(rawValue: row["id"]), accountID: account,
        messageID: (row["messageId"] as Int64?).map(MessageID.init(rawValue:)),
        mailboxID: (row["mailboxId"] as Int64?).map(MailboxID.init(rawValue:)),
        subject: row["subject"], to: try Rows.decodeJSON(row["toAddresses"], decoder),
        date: Rows.date(millis: row["sentDate"]), sentAt: Rows.date(millis: row["sentAt"]),
        reason: reason, serverAnswer: row["serverAnswer"],
        keptAt: Rows.optionalDate(row["keptAt"]), file: try Rows.outgoingFile(row))
    }
  }
}

extension Rows {
  /// The outgoing file a row names in `fileName` and `fileSize`, in its `accountId`.
  static func outgoingFile(_ row: Row) throws -> OutgoingFile {
    OutgoingFile(
      name: row["fileName"], size: row["fileSize"], account: try accountID(row["accountId"]))
  }
}
