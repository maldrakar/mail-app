import Foundation
import GRDB
import MailModel

/// Sent copies the app files itself (0026): stored in the Sent mailbox at once, as a message row
/// without a UID whose body is the copy's file, and appended to the server through the queue of
/// pending operations (0020) by an append operation (``PendingOperation/Kind/append``).
///
/// - The server named the copy's UID: ``completeOperation(_:revision:newUID:)`` stores it on the
///   row (and on the operations that waited behind the append), and lets go of the file; the
///   body is then the server's, downloaded as any other.
/// - The server refused it for good: ``keepSentCopyOnDevice(_:refusal:at:)`` keeps the row in
///   Sent on this device only, marked and listed (``sentCopiesKeptOnDevice(of:)``) for the
///   report; ``dropOperation(_:reason:)`` of an append does the same unless its reason deletes
///   the message. The user can retry it (``retrySentCopy(_:)``) or discard it
///   (``discardKeptSentCopy(_:)``); no other action applies to it
///   (``record(_:on:)`` refuses).
/// - Its mailbox is gone from the server while the append waits: the copy is deleted with it,
///   as any message of the mailbox.
extension MailDatabase {
  /// Keeps a Sent copy the server refused for good on this device only, in one transaction: the
  /// append operation leaves the queue, every later operation on the message is dropped and
  /// undone as ``UndoReason/refused`` (the row goes back to the append's mailbox, without a UID),
  /// and the copy is marked with `refusal`, the server's reason.
  ///
  /// - Returns: The later actions undone, newest first.
  /// - Throws: ``MailStoreError/invalidAction(_:)`` for an operation that is not an append.
  @discardableResult
  package func keepSentCopyOnDevice(
    _ operation: PendingOperationID, refusal: String, at date: Date
  ) async throws -> [UndoneAction] {
    try await writer.write { db in
      guard let op = try Self.operationRow(operation, db) else { return [] }
      guard op.kind == .append else {
        throw MailStoreError.invalidAction("only a Sent copy's append is kept on the device")
      }
      return try Self.keepSentCopy(op, refusal: refusal, at: date, db)
    }
  }

  /// The append of ``keepSentCopyOnDevice(_:refusal:at:)``, in the caller's transaction.
  static func keepSentCopy(
    _ op: OperationRow, refusal: String, at date: Date?, _ db: Database
  ) throws -> [UndoneAction] {
    var undone: [UndoneAction] = []
    if let later = try operations(of: op.messageID, db).first(where: { $0.id > op.id }) {
      undone = try drop(from: later, reason: .refused, db)
    }
    try db.execute(sql: "DELETE FROM pendingOperation WHERE id = ?", arguments: [op.id])
    try db.execute(
      sql: """
        UPDATE sentCopy SET keptOnDevice = 1, refusal = ?, refusedAt = ? WHERE messageId = ?
        """,
      arguments: [refusal, date.map(Rows.millis), op.messageID])
    return undone
  }

  /// The Sent copies of an account kept on this device only, oldest refusal first.
  public func sentCopiesKeptOnDevice(of account: AccountID) async throws -> [KeptSentCopy] {
    try await writer.read { db in try Self.keptSentCopies(of: account, db) }
  }

  /// Observes the Sent copies of an account kept on this device only, as
  /// ``sentCopiesKeptOnDevice(of:)`` lists them. Only the newest unread list is kept.
  public func observeSentCopiesKeptOnDevice(of account: AccountID)
    -> some AsyncSequence<[KeptSentCopy], any Error> & Sendable
  {
    observe(scheduling: .task) { db in try Self.keptSentCopies(of: account, db) }
  }

  /// The user retries a Sent copy kept on this device only: it is unmarked and a new append to
  /// the mailbox it is in is queued, in one transaction.
  ///
  /// - Throws: ``MailModel/OutgoingMailError/sentCopyNotKept(_:)``.
  @discardableResult
  public func retrySentCopy(_ message: MessageID) async throws -> PendingOperationID {
    try await writer.write { db in
      guard
        let row = try Row.fetchOne(
          db,
          sql: """
            SELECT message.mailboxId, mailbox.accountId FROM sentCopy
            JOIN message ON message.id = sentCopy.messageId
            JOIN mailbox ON mailbox.id = message.mailboxId
            WHERE sentCopy.messageId = ? AND sentCopy.keptOnDevice = 1
            """,
          arguments: [message.rawValue])
      else { throw OutgoingMailError.sentCopyNotKept(message) }
      try db.execute(
        sql: """
          UPDATE sentCopy SET keptOnDevice = 0, refusal = NULL, refusedAt = NULL
          WHERE messageId = ?
          """,
        arguments: [message.rawValue])
      try db.execute(
        sql: """
          INSERT INTO pendingOperation (accountId, messageId, mailboxId, kind)
          VALUES (?, ?, ?, 'append')
          """,
        arguments: [row["accountId"] as String, message.rawValue, row["mailboxId"] as Int64])
      return PendingOperationID(rawValue: db.lastInsertedRowID)
    }
  }

  /// The user discards a Sent copy kept on this device only: its row is deleted (its file is
  /// let go).
  ///
  /// - Throws: ``MailModel/OutgoingMailError/sentCopyNotKept(_:)``.
  public func discardKeptSentCopy(_ message: MessageID) async throws {
    try await writer.write { db in
      guard
        try Bool.fetchOne(
          db, sql: "SELECT keptOnDevice FROM sentCopy WHERE messageId = ?",
          arguments: [message.rawValue]) == true
      else { throw OutgoingMailError.sentCopyNotKept(message) }
      try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [message.rawValue])
    }
  }

  /// The file of a message's local Sent copy, with its account, while the store keeps one.
  package func sentCopyFile(of message: MessageID) async throws -> (AccountID, OutgoingFile)? {
    try await writer.read { db in
      guard
        let row = try Row.fetchOne(
          db,
          sql: """
            SELECT sentCopy.fileName, sentCopy.fileSize, mailbox.accountId FROM sentCopy
            JOIN message ON message.id = sentCopy.messageId
            JOIN mailbox ON mailbox.id = message.mailboxId
            WHERE sentCopy.messageId = ?
            """,
          arguments: [message.rawValue])
      else { return nil }
      return (
        try Rows.accountID(row["accountId"]),
        OutgoingFile(name: row["fileName"], size: row["fileSize"])
      )
    }
  }

  /// Whether a message is a Sent copy kept on this device only.
  static func isKeptSentCopy(_ message: Int64, _ db: Database) throws -> Bool {
    try Bool.fetchOne(
      db, sql: "SELECT keptOnDevice FROM sentCopy WHERE messageId = ?", arguments: [message])
      == true
  }

  private static func keptSentCopies(of account: AccountID, _ db: Database) throws
    -> [KeptSentCopy]
  {
    let decoder = JSONDecoder()
    return try Row.fetchAll(
      db,
      sql: """
        SELECT message.id, message.mailboxId, message.subject, message.toAddresses,
          message.sentDate, sentCopy.refusal, sentCopy.refusedAt
        FROM sentCopy
        JOIN message ON message.id = sentCopy.messageId
        JOIN mailbox ON mailbox.id = message.mailboxId
        WHERE mailbox.accountId = ? AND sentCopy.keptOnDevice = 1
        ORDER BY sentCopy.refusedAt, message.id
        """,
      arguments: [account.rawValue.uuidString]
    ).map { row in
      KeptSentCopy(
        messageID: MessageID(rawValue: row["id"]), accountID: account,
        mailboxID: MailboxID(rawValue: row["mailboxId"]), subject: row["subject"],
        to: try Rows.decodeJSON(row["toAddresses"], decoder),
        date: Rows.optionalDate(row["sentDate"]), reason: row["refusal"],
        refusedAt: Rows.optionalDate(row["refusedAt"]))
    }
  }
}
