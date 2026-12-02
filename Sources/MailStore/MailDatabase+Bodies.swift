import Foundation
import GRDB
import MailModel

/// A stored message whose body can be fetched: where it lives on the server, and what its header
/// says about it.
package struct BodyTarget: Hashable, Sendable {
  package var messageID: MessageID
  package var accountID: AccountID
  package var mailboxID: MailboxID
  /// The mailbox's path on the server.
  package var mailboxPath: String
  /// The validity the message's UID belongs to; `nil` when the mailbox was never synchronised.
  package var uidValidity: UInt32?
  package var uid: UInt32
  /// The size the header declares (the server's own count), if known.
  package var declaredSize: Int64?
  package var receivedDate: Date
}

/// What the store records about one message's body.
package struct BodyRecord: Hashable, Sendable {
  package var target: BodyTarget
  package var state: BodyState
  /// The size of the body file, while ``state`` is `downloaded`.
  package var size: Int64?
  package var downloadedAt: Date?
  package var openedAt: Date?
  /// Why the background download stopped trying the body, or `nil`.
  package var failure: String?
}

/// Which bodies the background download wants: those of messages received at or after
/// ``notBefore`` (every message when `nil`) whose declared size is at most ``sizeLimit`` (or
/// unknown).
package struct BodyWindow: Hashable, Sendable {
  package var notBefore: Date?
  package var sizeLimit: Int64

  package init(notBefore: Date?, sizeLimit: Int64) {
    self.notBefore = notBefore
    self.sizeLimit = sizeLimit
  }

  /// The lower bound in store units; the smallest value when every message is in the window.
  var lowerBound: Int64 { notBefore.map(Rows.millis) ?? Int64.min }
}

/// Counts of one account's bodies, for the sync status.
package struct BodyCounts: Hashable, Sendable {
  /// Bodies the background download still wants.
  package var queued = 0
  /// Their declared sizes added up (a body of unknown size counts as 0).
  package var queuedBytes: Int64 = 0
  /// Bodies stored on the device.
  package var downloaded = 0
  /// Their sizes on disk added up.
  package var downloadedBytes: Int64 = 0
  /// Bodies in the window that the background download leaves for on demand because they are
  /// larger than the window's size limit.
  package var large = 0
  /// Bodies in the window that the background download stopped trying.
  package var failed = 0

  package init() {}
}

/// One body file waiting to be deleted.
package struct BodyGarbage: Hashable, Sendable {
  package var sequence: Int64
  package var messageID: MessageID
}

/// The body records of the store, for the sync engine. Body files themselves live outside the
/// database (see `BodyStore`); every method here changes only rows.
extension MailDatabase {
  private static let targetSelection = """
    SELECT message.id, message.mailboxId, message.uid, message.size, message.receivedDate,
      message.bodyState, message.bodySize, message.bodyDownloadedAt, message.bodyOpenedAt,
      message.bodyFailure, mailbox.path, mailbox.uidValidity, mailbox.accountId
    FROM message JOIN mailbox ON mailbox.id = message.mailboxId
    """

  private static func target(_ row: Row) throws -> BodyTarget {
    let uid: Int64 = row["uid"]
    let validity: Int64? = row["uidValidity"]
    return BodyTarget(
      messageID: MessageID(rawValue: row["id"]),
      accountID: try Rows.accountID(row["accountId"]),
      mailboxID: MailboxID(rawValue: row["mailboxId"]),
      mailboxPath: row["path"],
      uidValidity: validity.map { UInt32(truncatingIfNeeded: $0) },
      uid: UInt32(truncatingIfNeeded: uid),
      declaredSize: row["size"],
      receivedDate: Rows.date(millis: row["receivedDate"]))
  }

  private static func record(_ row: Row) throws -> BodyRecord {
    let stateText: String = row["bodyState"]
    guard let state = BodyState(rawValue: stateText) else {
      throw MailStoreError.corruptValue(column: "bodyState", value: stateText)
    }
    let downloadedAt: Int64? = row["bodyDownloadedAt"]
    let openedAt: Int64? = row["bodyOpenedAt"]
    return BodyRecord(
      target: try target(row), state: state, size: row["bodySize"],
      downloadedAt: downloadedAt.map(Rows.date(millis:)),
      openedAt: openedAt.map(Rows.date(millis:)), failure: row["bodyFailure"])
  }

  /// The order of the background download: the inbox first, then every other mailbox, and the
  /// junk, trash and all-mail mailboxes last; newest first within each group, across its
  /// mailboxes.
  private static let queueOrder = """
    CASE WHEN mailbox.path = 'INBOX' OR mailbox.role = 'inbox' THEN 0
      WHEN mailbox.role IN ('junk', 'trash', 'allMail') THEN 2 ELSE 1 END,
    message.receivedDate DESC, message.id DESC
    """

  /// What the store records about a message's body, or `nil` when the message is not stored.
  package func bodyRecord(of message: MessageID) async throws -> BodyRecord? {
    try await writer.read { db in
      try Row.fetchOne(
        db, sql: "\(Self.targetSelection) WHERE message.id = ?", arguments: [message.rawValue]
      ).map(Self.record)
    }
  }

  /// The next bodies the background download wants for an account, in its order: not
  /// downloaded, not given up on, inside `window`, in a mailbox that was synchronised and is not
  /// in `excludedMailboxes`.
  package func bodyQueue(
    of account: AccountID, window: BodyWindow, excludingMailboxes excludedMailboxes: Set<MailboxID>,
    limit: Int
  ) async throws -> [BodyTarget] {
    try await writer.read { db in
      var arguments: StatementArguments = [
        account.rawValue.uuidString, window.lowerBound, window.sizeLimit,
      ]
      var exclusion = ""
      if !excludedMailboxes.isEmpty {
        exclusion =
          "AND message.mailboxId NOT IN (\(Array(repeating: "?", count: excludedMailboxes.count).joined(separator: ", ")))"
        arguments += StatementArguments(excludedMailboxes.map(\.rawValue))
      }
      arguments += [max(limit, 0)]
      return try Row.fetchAll(
        db,
        sql: """
          \(Self.targetSelection)
          WHERE mailbox.accountId = ? AND message.bodyState = 'notDownloaded'
            AND message.bodyFailure IS NULL AND message.receivedDate >= ?
            AND (message.size IS NULL OR message.size <= ?)
            AND mailbox.uidValidity IS NOT NULL \(exclusion)
          ORDER BY \(Self.queueOrder)
          LIMIT ?
          """,
        arguments: arguments
      ).map(Self.target)
    }
  }

  /// Counts an account's bodies for the status (see ``BodyCounts``).
  package func bodyCounts(of account: AccountID, window: BodyWindow) async throws -> BodyCounts {
    try await writer.read { db in
      let row = try Row.fetchOne(
        db,
        sql: """
          SELECT
            TOTAL(message.bodyState = 'downloaded') AS downloaded,
            TOTAL(CASE WHEN message.bodyState = 'downloaded' THEN message.bodySize END)
              AS downloadedBytes,
            TOTAL(wanted AND (message.size IS NULL OR message.size <= :limit)) AS queued,
            TOTAL(CASE WHEN wanted AND (message.size IS NULL OR message.size <= :limit)
              THEN message.size END) AS queuedBytes,
            TOTAL(wanted AND message.size > :limit) AS large,
            TOTAL(message.bodyState = 'notDownloaded' AND message.bodyFailure IS NOT NULL
              AND message.receivedDate >= :from) AS failed
          FROM (
            SELECT message.*, (message.bodyState = 'notDownloaded'
              AND message.bodyFailure IS NULL AND message.receivedDate >= :from
              AND mailbox.uidValidity IS NOT NULL) AS wanted
            FROM message JOIN mailbox ON mailbox.id = message.mailboxId
            WHERE mailbox.accountId = :account
          ) AS message
          """,
        arguments: [
          "account": account.rawValue.uuidString, "from": window.lowerBound,
          "limit": window.sizeLimit,
        ])
      var counts = BodyCounts()
      guard let row else { return counts }
      func value(_ column: String) -> Int64 { Int64((row[column] as Double?) ?? 0) }
      counts.downloaded = Int(value("downloaded"))
      counts.downloadedBytes = value("downloadedBytes")
      counts.queued = Int(value("queued"))
      counts.queuedBytes = value("queuedBytes")
      counts.large = Int(value("large"))
      counts.failed = Int(value("failed"))
      return counts
    }
  }

  /// Records a body as stored: its file holds `size` bytes, written at `downloadedAt`; with
  /// `openedAt`, it was also opened then. Forgets earlier failures.
  ///
  /// - Returns: Whether the message is still stored (when not, nothing changed and the file
  ///   must be deleted).
  package func recordBodyStored(
    _ message: MessageID, size: Int64, downloadedAt: Date, openedAt: Date?
  ) async throws -> Bool {
    try await writer.write { db in
      try db.execute(
        sql: """
          UPDATE message SET bodyState = 'downloaded', bodySize = ?, bodyDownloadedAt = ?,
            bodyOpenedAt = COALESCE(?, bodyOpenedAt), bodyFailure = NULL, bodyAttempts = 0
          WHERE id = ?
          """,
        arguments: [size, Rows.millis(downloadedAt), openedAt.map(Rows.millis), message.rawValue])
      return db.changesCount > 0
    }
  }

  /// Records that a stored body was opened at `date`.
  package func recordBodyOpened(_ message: MessageID, at date: Date) async throws {
    try await writer.write { db in
      try db.execute(
        sql: "UPDATE message SET bodyOpenedAt = ? WHERE id = ?",
        arguments: [Rows.millis(date), message.rawValue])
    }
  }

  /// Makes the background download stop trying a body, for `reason`.
  package func recordBodyUnavailable(_ message: MessageID, reason: String) async throws {
    try await writer.write { db in
      try db.execute(
        sql: "UPDATE message SET bodyFailure = ? WHERE id = ? AND bodyState = 'notDownloaded'",
        arguments: [reason, message.rawValue])
    }
  }

  /// Counts a failure that may pass for a body; once `limit` are counted, the background
  /// download stops trying it.
  ///
  /// - Returns: Whether the body was given up on now.
  @discardableResult
  package func recordBodyAttemptFailed(_ message: MessageID, limit: Int) async throws -> Bool {
    try await writer.write { db in
      try db.execute(
        sql: """
          UPDATE message SET bodyAttempts = bodyAttempts + 1,
            bodyFailure = CASE WHEN bodyAttempts + 1 >= ? THEN 'repeatedFailures'
              ELSE bodyFailure END
          WHERE id = ? AND bodyState = 'notDownloaded'
          """,
        arguments: [max(limit, 1), message.rawValue])
      return try String.fetchOne(
        db, sql: "SELECT bodyFailure FROM message WHERE id = ?", arguments: [message.rawValue])
        == "repeatedFailures"
    }
  }

  /// Evicts an account's stored bodies of messages received before `receivedBefore`, except
  /// those opened at or after `openedBefore`. Headers stay; each evicted body's file is listed
  /// for deletion.
  ///
  /// - Returns: The number of bodies evicted.
  @discardableResult
  package func evictBodies(
    of account: AccountID, receivedBefore: Date, keepingOpenedSince openedSince: Date
  ) async throws -> Int {
    try await writer.write { db in
      try db.execute(
        sql: """
          UPDATE message SET bodyState = 'notDownloaded', bodySize = NULL, bodyDownloadedAt = NULL
          WHERE bodyState = 'downloaded' AND receivedDate < ?
            AND (bodyOpenedAt IS NULL OR bodyOpenedAt < ?)
            AND mailboxId IN (SELECT id FROM mailbox WHERE accountId = ?)
          """,
        arguments: [
          Rows.millis(receivedBefore), Rows.millis(openedSince), account.rawValue.uuidString,
        ])
      return db.changesCount
    }
  }

  /// The bodies of an account recorded as stored, with their sizes.
  package func storedBodies(of account: AccountID) async throws -> [MessageID: Int64?] {
    try await writer.read { db in
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT message.id, message.bodySize FROM message
          JOIN mailbox ON mailbox.id = message.mailboxId
          WHERE mailbox.accountId = ? AND message.bodyState = 'downloaded'
          """,
        arguments: [account.rawValue.uuidString])
      var stored: [MessageID: Int64?] = [:]
      for row in rows { stored[MessageID(rawValue: row["id"])] = row["bodySize"] as Int64? }
      return stored
    }
  }

  /// Of `messages`, those whose body is recorded as stored.
  package func storedBodies(among messages: [MessageID]) async throws -> Set<MessageID> {
    try await writer.read { db in
      var stored = Set<MessageID>()
      for chunk in Self.chunks(messages) {
        let ids = try Int64.fetchAll(
          db,
          sql: """
            SELECT id FROM message WHERE bodyState = 'downloaded'
            AND id IN (\(Array(repeating: "?", count: chunk.count).joined(separator: ", ")))
            """,
          arguments: StatementArguments(chunk.map(\.rawValue)))
        stored.formUnion(ids.map(MessageID.init(rawValue:)))
      }
      return stored
    }
  }

  /// Records bodies as not stored (their files are missing or damaged).
  package func forgetStoredBodies(_ messages: [MessageID]) async throws {
    try await writer.write { db in
      for chunk in Self.chunks(messages) {
        try db.execute(
          sql: """
            UPDATE message SET bodyState = 'notDownloaded', bodySize = NULL, bodyDownloadedAt = NULL
            WHERE bodyState = 'downloaded'
            AND id IN (\(Array(repeating: "?", count: chunk.count).joined(separator: ", ")))
            """,
          arguments: StatementArguments(chunk.map(\.rawValue)))
      }
    }
  }

  /// The body files of an account waiting to be deleted, oldest first.
  package func bodyGarbage(of account: AccountID) async throws -> [BodyGarbage] {
    try await writer.read { db in
      try Row.fetchAll(
        db, sql: "SELECT id, messageId FROM bodyGarbage WHERE accountId = ? ORDER BY id",
        arguments: [account.rawValue.uuidString]
      ).map { row in
        BodyGarbage(sequence: row["id"], messageID: MessageID(rawValue: row["messageId"]))
      }
    }
  }

  /// Forgets body files that were deleted (or need no deletion any more).
  package func removeBodyGarbage(_ sequences: [Int64]) async throws {
    try await writer.write { db in
      for chunk in stride(from: 0, to: sequences.count, by: 500).map({
        sequences[$0..<min($0 + 500, sequences.count)]
      }) {
        try db.execute(
          sql: """
            DELETE FROM bodyGarbage
            WHERE id IN (\(Array(repeating: "?", count: chunk.count).joined(separator: ", ")))
            """,
          arguments: StatementArguments(Array(chunk)))
      }
    }
  }

  /// Forgets every body file of an account waiting to be deleted (its whole body directory is
  /// deleted instead).
  package func removeBodyGarbage(of account: AccountID) async throws {
    try await writer.write { db in
      try db.execute(
        sql: "DELETE FROM bodyGarbage WHERE accountId = ?",
        arguments: [account.rawValue.uuidString])
    }
  }

  /// Deletes one message (the server says it no longer exists). By identifier rather than UID,
  /// so a message stored since with the same UID (after a mailbox reset) is never touched.
  package func removeMessage(_ message: MessageID) async throws {
    try await writer.write { db in
      try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [message.rawValue])
    }
  }

  /// The stored account with this identifier, or `nil`.
  package func account(_ id: AccountID) async throws -> Account? {
    try await writer.read { db in
      try Row.fetchOne(
        db, sql: "SELECT * FROM account WHERE id = ?", arguments: [id.rawValue.uuidString]
      ).map(Rows.account)
    }
  }

  /// Changes only how long an account's bodies are kept.
  ///
  /// - Throws: ``MailStoreError/accountNotFound(_:)`` if the account is not stored.
  package func setBodyRetention(_ retention: BodyRetention, for account: AccountID) async throws {
    let days: Int?
    switch retention {
    case .days(let value): days = max(value, 1)
    case .keepEverything: days = nil
    }
    try await writer.write { db in
      try db.execute(
        sql: "UPDATE account SET bodyRetentionDays = ? WHERE id = ?",
        arguments: [days, account.rawValue.uuidString])
      if db.changesCount == 0 { throw MailStoreError.accountNotFound(account) }
    }
  }

  private static func chunks(_ messages: [MessageID]) -> [ArraySlice<MessageID>] {
    stride(from: 0, to: messages.count, by: 500).map {
      messages[$0..<min($0 + 500, messages.count)]
    }
  }
}
