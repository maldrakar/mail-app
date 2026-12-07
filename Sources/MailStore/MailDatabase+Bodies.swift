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
  /// The validity the message's UID belongs to; `nil` when it has no UID.
  package var uidValidity: UInt32?
  /// The message's UID in its mailbox; `nil` while it has none (a pending move put it there
  /// and its UID there is not proven yet): its body cannot be fetched meanwhile.
  package var uid: UInt32?
  /// The size the header declares (the server's own count), if known.
  package var declaredSize: Int64?
  package var receivedDate: Date

  /// ``uid`` with its validity, or `nil` while the message has no UID.
  package var storedUID: StoredUID? {
    guard let uid, let uidValidity else { return nil }
    return StoredUID(uid: uid, uidValidity: uidValidity)
  }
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

/// Which bodies the background download wants at ``now``: those of messages received at or
/// after ``notBefore`` (every message when `nil`) whose declared size is at most ``sizeLimit``
/// (or unknown), and that are not set aside after repeated failures until after ``now``.
package struct BodyWindow: Hashable, Sendable {
  package var notBefore: Date?
  package var sizeLimit: Int64
  package var now: Date

  package init(notBefore: Date?, sizeLimit: Int64, now: Date) {
    self.notBefore = notBefore
    self.sizeLimit = sizeLimit
    self.now = now
  }

  /// The lower bound in store units; the smallest value when every message is in the window.
  var lowerBound: Int64 { notBefore.map(Rows.millis) ?? Int64.min }
  var nowMillis: Int64 { Rows.millis(now) }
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
  /// Bodies in the window that the background download stopped trying: for good (the server
  /// refused them), or for now (set aside after repeated failures).
  package var failed = 0

  package init() {}
}

/// Message bodies stored on the device, counted (see
/// ``MailDatabase/storedBodyTotals(of:)``).
public struct StoredBodyTotals: Hashable, Sendable {
  /// The number of stored bodies.
  public var count: Int
  /// Their sizes on disk added up, in bytes.
  public var bytes: Int64

  /// Creates a value.
  public init(count: Int = 0, bytes: Int64 = 0) {
    self.count = count
    self.bytes = bytes
  }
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
      message.bodyFailure, mailbox.path, message.uidValidity, mailbox.accountId
    FROM message JOIN mailbox ON mailbox.id = message.mailboxId
    """

  private static func target(_ row: Row) throws -> BodyTarget {
    let uid: Int64? = row["uid"]
    let validity: Int64? = row["uidValidity"]
    return BodyTarget(
      messageID: MessageID(rawValue: row["id"]),
      accountID: try Rows.accountID(row["accountId"]),
      mailboxID: MailboxID(rawValue: row["mailboxId"]),
      mailboxPath: row["path"],
      uidValidity: validity.map { UInt32(truncatingIfNeeded: $0) },
      uid: uid.map { UInt32(truncatingIfNeeded: $0) },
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
  /// junk, trash and all-mail mailboxes last; within each group one mailbox after the other,
  /// newest first within each mailbox.
  ///
  /// The mailboxes come by role with the ranks of a sync pass (`AccountSyncer.syncOrder`:
  /// inbox; sent, drafts, archive, flagged, the others; junk, trash, all mail), then by path in
  /// byte order (SQLite compares the text byte by byte). A pass compares paths as Swift strings,
  /// by Unicode canonical equivalence, so the two orders differ for paths not in NFC form
  /// (`"e\u{301}x"` comes before `"f"` here and after it in a pass); nothing depends on their
  /// agreeing. The first rank of each group is the group itself, so the groups and their order
  /// are unchanged. Role and path are unique within the account and the same in every run and
  /// every process, so the order is too, and they are columns of the mailbox row: sorting by
  /// them costs nothing more than the sort the query already does.
  ///
  /// Finishing one mailbox before the next spares the server most mailbox switches (each one a
  /// new selection: a round trip, and a scan of the mailbox on some servers). Dates are compared
  /// only within a mailbox: every queued body of one mailbox comes before any of the next
  /// mailbox of its group, however much older (as far back as the retention period reaches), so
  /// all those of sent, drafts, archive and flagged come before any of the user's own folders.
  /// Taking first the mailbox with the newest queued body was not chosen: once its newest
  /// bodies are stored another mailbox's are newer, so without state of its own the download
  /// would switch back and forth as before; and a mailbox's newest message changes as mail
  /// arrives, so that order would not be stable.
  private static let queueOrder = """
    CASE WHEN mailbox.path = 'INBOX' OR mailbox.role = 'inbox' THEN 0
      WHEN mailbox.role = 'sent' THEN 1 WHEN mailbox.role = 'drafts' THEN 2
      WHEN mailbox.role = 'archive' THEN 3 WHEN mailbox.role = 'flagged' THEN 4
      WHEN mailbox.role = 'junk' THEN 6 WHEN mailbox.role = 'trash' THEN 7
      WHEN mailbox.role = 'allMail' THEN 8 ELSE 5 END,
    mailbox.path, message.receivedDate DESC, message.id DESC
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
  /// downloaded, not refused, not set aside, inside `window`, not in `excludedMessages`, with
  /// a UID and not removed for good by the user, in a mailbox that was synchronised and is not
  /// in `excludedMailboxes`.
  ///
  /// Its cost does not grow with the number of messages (see ``bodyQueueQuery``).
  package func bodyQueue(
    of account: AccountID, window: BodyWindow, excludingMailboxes excludedMailboxes: Set<MailboxID>,
    excludingMessages excludedMessages: Set<MessageID> = [], limit: Int
  ) async throws -> [BodyTarget] {
    let query = Self.bodyQueueQuery(
      of: account, window: window, excludingMailboxes: excludedMailboxes,
      excludingMessages: excludedMessages, limit: limit)
    return try await writer.read { db in
      try Row.fetchAll(db, sql: query.sql, arguments: query.arguments).map(Self.target)
    }
  }

  /// The statement of ``bodyQueue(of:window:excludingMailboxes:excludingMessages:limit:)``.
  ///
  /// The order (``queueOrder``) puts each mailbox's rank first, so no index of the messages can
  /// give it across mailboxes, and sorting every queued body made each call cost as much as the
  /// queue. Instead, for each mailbox of the account (few), the newest `limit` wanted bodies are
  /// read from `message_body_queue` (the mailbox's bodies still wanted, by date), and only
  /// those are sorted: the first `limit` of the whole queue are among them, as the order takes
  /// each mailbox's bodies newest first. Only rows of that index that
  /// the window or the set-aside rules skip (a body over the size limit, set aside, without a
  /// UID, removed) are read in vain, and they are few.
  static func bodyQueueQuery(
    of account: AccountID, window: BodyWindow, excludingMailboxes excludedMailboxes: Set<MailboxID>,
    excludingMessages excludedMessages: Set<MessageID>, limit: Int
  ) -> (sql: String, arguments: StatementArguments) {
    func placeholders(_ count: Int) -> String {
      Array(repeating: "?", count: count).joined(separator: ", ")
    }
    let limit = max(limit, 0)
    var arguments: StatementArguments = [account.rawValue.uuidString]
    var mailboxExclusion = ""
    if !excludedMailboxes.isEmpty {
      mailboxExclusion = "AND mailbox.id NOT IN (\(placeholders(excludedMailboxes.count)))"
      arguments += StatementArguments(excludedMailboxes.map(\.rawValue))
    }
    arguments += [window.lowerBound, window.sizeLimit, window.nowMillis]
    var messageExclusion = ""
    if !excludedMessages.isEmpty {
      messageExclusion = "AND queued.id NOT IN (\(placeholders(excludedMessages.count)))"
      arguments += StatementArguments(excludedMessages.map(\.rawValue))
    }
    arguments += [limit, limit]
    // `CROSS JOIN` keeps the mailboxes as the outer loop, so each mailbox's subquery runs once.
    let sql = """
      SELECT message.id, message.mailboxId, message.uid, message.size, message.receivedDate,
        message.uidValidity, mailbox.path, mailbox.accountId
      FROM mailbox CROSS JOIN message
      WHERE mailbox.accountId = ? AND mailbox.uidValidity IS NOT NULL \(mailboxExclusion)
        AND message.id IN (
          SELECT queued.id FROM message AS queued
          WHERE queued.mailboxId = mailbox.id AND queued.bodyState = 'notDownloaded'
            AND queued.bodyFailure IS NULL AND queued.receivedDate >= ?
            AND (queued.size IS NULL OR queued.size <= ?)
            AND (queued.bodyRetryAfter IS NULL OR queued.bodyRetryAfter <= ?)
            AND queued.uid IS NOT NULL AND queued.isRemoved = 0 \(messageExclusion)
          ORDER BY queued.receivedDate DESC, queued.id DESC
          LIMIT ?)
      ORDER BY \(Self.queueOrder)
      LIMIT ?
      """
    return (sql, arguments)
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
            TOTAL(message.bodyState = 'notDownloaded' AND message.receivedDate >= :from
              AND (message.bodyFailure IS NOT NULL OR message.bodyRetryAfter > :now)) AS failed
          FROM (
            SELECT message.*, (message.bodyState = 'notDownloaded'
              AND message.bodyFailure IS NULL AND message.receivedDate >= :from
              AND (message.bodyRetryAfter IS NULL OR message.bodyRetryAfter <= :now)
              AND message.uid IS NOT NULL AND message.isRemoved = 0
              AND mailbox.uidValidity IS NOT NULL) AS wanted
            FROM message JOIN mailbox ON mailbox.id = message.mailboxId
            WHERE mailbox.accountId = :account
          ) AS message
          """,
        arguments: [
          "account": account.rawValue.uuidString, "from": window.lowerBound,
          "limit": window.sizeLimit, "now": window.nowMillis,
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
  /// `openedAt`, it was also opened then. Forgets earlier failures. The mailbox served a body,
  /// so bodies of the same mailbox it refused (``recordBodyRefused(_:setAsideUntil:)``) are no
  /// longer set aside, and a refusal again gives them up for good.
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
            bodyOpenedAt = COALESCE(?, bodyOpenedAt), bodyFailure = NULL, bodyAttempts = 0,
            bodyNoByteFailures = 0, bodyRefused = 0, bodyRetryAfter = NULL
          WHERE id = ?
          """,
        arguments: [size, Rows.millis(downloadedAt), openedAt.map(Rows.millis), message.rawValue])
      guard db.changesCount > 0 else { return false }
      try db.execute(sql: Self.releaseRefusedBodies, arguments: [message.rawValue])
      return true
    }
  }

  /// Releases the refused bodies of the mailbox of the message given as argument (see
  /// ``recordBodyStored(_:size:downloadedAt:openedAt:)``). It reads only those bodies, through
  /// `message_body_refused`, not every message of the mailbox.
  static let releaseRefusedBodies = """
    UPDATE message SET bodyRefused = 2, bodyRetryAfter = NULL
    WHERE bodyRefused = 1 AND bodyState = 'notDownloaded'
      AND mailboxId = (SELECT mailboxId FROM message WHERE id = ?)
    """

  /// Records that the server refused a body on a session that went on. When the body's mailbox
  /// served another body since an earlier refusal of it, the body is given up for good (the
  /// refusal is about the message); otherwise it is set aside until `setAsideUntil` (the
  /// mailbox may be what refuses).
  ///
  /// - Returns: Whether the body was given up for good.
  @discardableResult
  package func recordBodyRefused(_ message: MessageID, setAsideUntil: Date) async throws -> Bool {
    try await writer.write { db in
      try db.execute(
        sql: """
          UPDATE message SET bodyFailure = 'permanent', bodyRefused = 0
          WHERE id = ? AND bodyState = 'notDownloaded' AND bodyRefused = 2
          """,
        arguments: [message.rawValue])
      if db.changesCount > 0 { return true }
      try db.execute(
        sql: """
          UPDATE message SET bodyRefused = 1, bodyRetryAfter = ?
          WHERE id = ? AND bodyState = 'notDownloaded'
          """,
        arguments: [Rows.millis(setAsideUntil), message.rawValue])
      return false
    }
  }

  /// Counts a failure before the first byte against each of `messages` (there was evidence
  /// that the connection worked); a body that reaches `limit` of them is set aside until
  /// `setAsideUntil`, and counts again from zero then.
  package func recordBodyNoByteFailures(
    _ messages: [MessageID], limit: Int, setAsideUntil: Date
  ) async throws {
    try await writer.write { db in
      let limit = max(limit, 1)
      for message in messages {
        try db.execute(
          sql: """
            UPDATE message SET
              bodyRetryAfter = CASE WHEN bodyNoByteFailures + 1 >= ? THEN ? ELSE bodyRetryAfter END,
              bodyNoByteFailures =
                CASE WHEN bodyNoByteFailures + 1 >= ? THEN 0 ELSE bodyNoByteFailures + 1 END
            WHERE id = ? AND bodyState = 'notDownloaded'
            """,
          arguments: [limit, Rows.millis(setAsideUntil), limit, message.rawValue])
      }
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

  /// Makes the background download stop trying a body for good, for `reason`: the server
  /// refused it again after its mailbox served another body, or the provider cannot take the
  /// response that carries it.
  package func recordBodyUnavailable(_ message: MessageID, reason: String) async throws {
    try await writer.write { db in
      try db.execute(
        sql: "UPDATE message SET bodyFailure = ? WHERE id = ? AND bodyState = 'notDownloaded'",
        arguments: [reason, message.rawValue])
    }
  }

  /// Counts a failure that may pass for a body; once `limit` are counted, the background
  /// download sets the body aside until `setAsideUntil` (and counts again from zero then).
  ///
  /// - Returns: Whether the body was set aside now.
  @discardableResult
  package func recordBodyAttemptFailed(_ message: MessageID, limit: Int, setAsideUntil: Date)
    async throws -> Bool
  {
    try await writer.write { db in
      let limit = max(limit, 1)
      try db.execute(
        sql: """
          UPDATE message SET
            bodyRetryAfter = CASE WHEN bodyAttempts + 1 >= ? THEN ? ELSE bodyRetryAfter END,
            bodyAttempts = CASE WHEN bodyAttempts + 1 >= ? THEN 0 ELSE bodyAttempts + 1 END
          WHERE id = ? AND bodyState = 'notDownloaded'
          """,
        arguments: [limit, Rows.millis(setAsideUntil), limit, message.rawValue])
      guard db.changesCount > 0 else { return false }
      return try Int.fetchOne(
        db, sql: "SELECT bodyAttempts FROM message WHERE id = ?", arguments: [message.rawValue])
        == 0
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

  /// The message bodies stored on the device for each mailbox of an account, counted and with
  /// their sizes on disk added up (0015). Mailboxes without a stored body are left out.
  public func storedBodyTotals(of account: AccountID) async throws
    -> [MailboxID: StoredBodyTotals]
  {
    try await writer.read { db in
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT message.mailboxId, COUNT(*) AS count, TOTAL(message.bodySize) AS bytes
          FROM message JOIN mailbox ON mailbox.id = message.mailboxId
          WHERE mailbox.accountId = ? AND message.bodyState = 'downloaded'
          GROUP BY message.mailboxId
          """,
        arguments: [account.rawValue.uuidString])
      var totals: [MailboxID: StoredBodyTotals] = [:]
      for row in rows {
        totals[MailboxID(rawValue: row["mailboxId"])] = StoredBodyTotals(
          count: row["count"], bytes: Int64((row["bytes"] as Double?) ?? 0))
      }
      return totals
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

  /// Deletes one message the server says no longer exists under `uid` in `mailbox`: where the
  /// caller found it before asking (a ``BodyTarget``).
  ///
  /// Nothing changes unless the message's row is still in `mailbox` with that UID and
  /// validity. A message the user moved since (its move pending, or completed and the row given
  /// its UID in the target) is not touched: its UID in `mailbox` is expected to vanish, and the
  /// move resolves what happened, as ``removeMessages(uids:in:syncState:)`` leaves it. By
  /// identifier as well, so a message stored since under the same UID (after a mailbox reset)
  /// is never touched either. The pending operations of the deleted message are settled as
  /// ``removeMessages(uids:in:syncState:)`` describes, in the same transaction.
  ///
  /// - Returns: Whether the message was deleted.
  @discardableResult
  package func removeMessage(_ message: MessageID, in mailbox: MailboxID, uid: StoredUID)
    async throws -> Bool
  {
    try await writer.write { db in
      guard
        try Bool.fetchOne(
          db,
          sql: """
            SELECT EXISTS (SELECT 1 FROM message
              WHERE id = ? AND mailboxId = ? AND uid = ? AND uidValidity = ?)
            """,
          arguments: [
            message.rawValue, mailbox.rawValue, Int64(uid.uid), Int64(uid.uidValidity),
          ]) == true
      else { return false }
      try Self.settleOperations(ofGoneMessage: message.rawValue, db)
      try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [message.rawValue])
      return true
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
