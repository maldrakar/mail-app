import Foundation
import GRDB
import MailModel

/// An account's settings and state for sending (0026): its Sent mailbox, who files its sent
/// mail, the outgoing server's last known size limit, and the hold a rejected password puts on
/// its sending. An account with none stored has every default (``MailModel/SentSettings/init``).
extension MailDatabase {
  /// The sending settings of an account.
  ///
  /// - Throws: ``MailStoreError/accountNotFound(_:)``.
  public func sentSettings(of account: AccountID) async throws -> SentSettings {
    try await writer.read { db in try Self.sentSettings(of: account, db) }
  }

  /// Observes the sending settings of an account: first the current ones, then new ones after
  /// each committed change. Only the newest unread value is kept.
  public func observeSentSettings(of account: AccountID)
    -> some AsyncSequence<SentSettings, any Error> & Sendable
  {
    observe(scheduling: .task) { db in try Self.sentSettings(of: account, db) }
  }

  /// Chooses one of an account's mailboxes as its Sent, or clears the choice (`nil`). The
  /// mailbox the server marks as Sent comes first (``MailModel/SentSettings/sentMailbox``).
  ///
  /// - Throws: ``MailStoreError/accountNotFound(_:)``; ``MailStoreError/mailboxNotFound(_:)``;
  ///   ``MailStoreError/invalidAction(_:)`` for another account's mailbox.
  public func setSentMailbox(_ mailbox: MailboxID?, for account: AccountID) async throws {
    try await writer.write { db in
      try Self.checkAccount(account, db)
      if let mailbox {
        guard
          let owner = try String.fetchOne(
            db, sql: "SELECT accountId FROM mailbox WHERE id = ?", arguments: [mailbox.rawValue])
        else { throw MailStoreError.mailboxNotFound(mailbox) }
        guard owner == account.rawValue.uuidString else {
          throw MailStoreError.invalidAction("an account's Sent is one of its own mailboxes")
        }
      }
      try Self.updateSending(account, "sentMailboxId = ?", [mailbox?.rawValue], db)
    }
  }

  /// Stores the user's choice of who files an account's sent mail, or clears it (`nil`: the
  /// default by provider kind applies, decided outside the store).
  ///
  /// - Throws: ``MailStoreError/accountNotFound(_:)``.
  public func setSentCopyMode(_ mode: SentCopyMode?, for account: AccountID) async throws {
    try await writer.write { db in
      try Self.checkAccount(account, db)
      try Self.updateSending(account, "sentCopyMode = ?", [mode?.rawValue], db)
    }
  }

  /// Stores the size limit the outgoing server announced last (bytes; `nil`: none announced).
  ///
  /// - Throws: ``MailStoreError/accountNotFound(_:)``; ``MailStoreError/invalidAction(_:)``
  ///   for a limit that is not positive.
  package func setOutgoingSizeLimit(_ limit: Int64?, for account: AccountID) async throws {
    try await writer.write { db in
      try Self.checkAccount(account, db)
      if let limit, limit <= 0 {
        throw MailStoreError.invalidAction("a size limit is positive")
      }
      try Self.updateSending(account, "outgoingSizeLimit = ?", [limit], db)
    }
  }

  /// Holds an account's sending after a rejected password, unless it is held already (the
  /// first hold is kept). ``recordSendFailure(_:_:at:retryAfter:)`` does it too.
  ///
  /// - Throws: ``MailStoreError/accountNotFound(_:)``.
  package func holdSending(of account: AccountID, _ failure: SendFailure, at date: Date)
    async throws
  {
    try await writer.write { db in
      try Self.checkAccount(account, db)
      try Self.hold(account.rawValue.uuidString, failure, at: date, db)
    }
  }

  /// Releases the hold on an account's sending (the user entered the password again): its
  /// waiting messages are due again as their times come.
  ///
  /// - Throws: ``MailStoreError/accountNotFound(_:)``.
  public func releaseSendingHold(of account: AccountID) async throws {
    try await writer.write { db in
      try Self.checkAccount(account, db)
      try Self.updateSending(account, "holdReason = NULL, holdSince = NULL", [], db)
    }
  }

  static func hold(_ account: String, _ failure: SendFailure, at date: Date, _ db: Database)
    throws
  {
    try db.execute(
      sql: "INSERT INTO accountSending (accountId) VALUES (?) ON CONFLICT DO NOTHING",
      arguments: [account])
    try db.execute(
      sql: """
        UPDATE accountSending SET holdReason = ?, holdSince = ?
        WHERE accountId = ? AND holdReason IS NULL
        """,
      arguments: [try Rows.encodeFailure(failure), Rows.millis(date), account])
  }

  private static func updateSending(
    _ account: AccountID, _ assignments: String,
    _ values: [(any DatabaseValueConvertible)?], _ db: Database
  ) throws {
    let key = account.rawValue.uuidString
    try db.execute(
      sql: "INSERT INTO accountSending (accountId) VALUES (?) ON CONFLICT DO NOTHING",
      arguments: [key])
    try db.execute(
      sql: "UPDATE accountSending SET \(assignments) WHERE accountId = ?",
      arguments: StatementArguments(values + [key]))
  }

  private static func sentSettings(of account: AccountID, _ db: Database) throws -> SentSettings {
    guard
      let row = try Row.fetchOne(
        db,
        sql: """
          SELECT accountSending.*,
            (SELECT id FROM mailbox AS sent
              WHERE sent.accountId = account.id AND sent.role = 'sent'
              ORDER BY sent.path LIMIT 1) AS markedSent
          FROM account LEFT JOIN accountSending ON accountSending.accountId = account.id
          WHERE account.id = ?
          """,
        arguments: [account.rawValue.uuidString])
    else { throw MailStoreError.accountNotFound(account) }
    let modeText: String? = row["sentCopyMode"]
    let mode = try modeText.map { text in
      guard let mode = SentCopyMode(rawValue: text) else {
        throw MailStoreError.corruptValue(column: "sentCopyMode", value: text)
      }
      return mode
    }
    return SentSettings(
      markedMailbox: (row["markedSent"] as Int64?).map(MailboxID.init(rawValue:)),
      chosenMailbox: (row["sentMailboxId"] as Int64?).map(MailboxID.init(rawValue:)),
      copyMode: mode, outgoingSizeLimit: row["outgoingSizeLimit"], hold: try Rows.hold(row))
  }
}
