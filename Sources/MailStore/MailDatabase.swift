import Foundation
import GRDB
import MailModel

/// The local mail store: accounts, mailboxes with their sync state, and message headers.
///
/// Only the sync engine writes mail data; apps read it and observe its changes. Every account
/// lives in the same database, and every row belongs to exactly one account.
///
/// The type is a `Sendable` class rather than an actor: the underlying database connection
/// already serialises writes and lets reads run concurrently with them (WAL), which an actor
/// would prevent by queueing reads behind writes.
public final class MailDatabase: Sendable {
  /// The underlying database. Internal so that tests can inspect it.
  let writer: any DatabaseWriter

  private init(writer: any DatabaseWriter) throws {
    self.writer = writer
    try Schema.migrator.migrate(writer)
  }

  /// Opens (creating it if needed) the database file at `url`, in WAL mode, and brings its
  /// schema up to date. The parent directory is created if it does not exist.
  public static func open(at url: URL) throws -> MailDatabase {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    // A pool opens the file in WAL mode with `synchronous = NORMAL`: every transaction stays
    // atomic and the file consistent; a power loss can only lose the last transactions, which
    // the next sync fetches again.
    let pool = try DatabasePool(path: url.path(percentEncoded: false))
    return try MailDatabase(writer: pool)
  }

  /// Creates an empty database that lives in memory only. For tests and previews.
  public static func inMemory() throws -> MailDatabase {
    try MailDatabase(writer: DatabaseQueue())
  }

  // MARK: - Accounts

  /// Stores a new account. Fails if an account with the same identifier exists.
  public func createAccount(_ account: Account) async throws {
    try await writer.write { db in
      try db.execute(
        sql: """
          INSERT INTO account (id, displayName, emailAddress, providerKind,
            incomingHost, incomingPort, incomingSecurity, incomingUsername,
            outgoingHost, outgoingPort, outgoingSecurity, outgoingUsername, bodyRetentionDays)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          """,
        arguments: Rows.accountArguments(account))
    }
  }

  /// Replaces the stored settings of an existing account.
  ///
  /// - Throws: ``MailStoreError/accountNotFound(_:)`` if the account is not stored.
  public func updateAccount(_ account: Account) async throws {
    try await writer.write { db in
      var arguments = Rows.accountArguments(account)
      arguments += [account.id.rawValue.uuidString]
      try db.execute(
        sql: """
          UPDATE account SET id = ?, displayName = ?, emailAddress = ?, providerKind = ?,
            incomingHost = ?, incomingPort = ?, incomingSecurity = ?, incomingUsername = ?,
            outgoingHost = ?, outgoingPort = ?, outgoingSecurity = ?, outgoingUsername = ?,
            bodyRetentionDays = ?
          WHERE id = ?
          """,
        arguments: arguments)
      if db.changesCount == 0 { throw MailStoreError.accountNotFound(account.id) }
    }
  }

  /// Deletes an account with all its mailboxes and messages. Does nothing if it is not stored.
  public func deleteAccount(_ id: AccountID) async throws {
    try await writer.write { db in
      try db.execute(sql: "DELETE FROM account WHERE id = ?", arguments: [id.rawValue.uuidString])
    }
  }

  /// All accounts, in the order they were created.
  public func accounts() async throws -> [Account] {
    try await writer.read { db in
      try Row.fetchAll(db, sql: "SELECT * FROM account ORDER BY rowid").map(Rows.account)
    }
  }

  // MARK: - Mailboxes

  /// Makes the stored mailbox list of an account match `descriptors`, matched by path.
  ///
  /// New paths are added, existing ones get the new delimiter and role (their sync state and
  /// messages are kept), and stored mailboxes whose path is not listed are deleted with their
  /// messages.
  ///
  /// - Returns: The account's mailboxes after the change, ordered by path.
  /// - Throws: ``MailStoreError/accountNotFound(_:)`` if the account is not stored.
  @discardableResult
  public func upsertMailboxes(_ descriptors: [MailboxDescriptor], for account: AccountID)
    async throws -> [Mailbox]
  {
    try await writer.write { db in
      let accountKey = account.rawValue.uuidString
      guard
        try Bool.fetchOne(
          db, sql: "SELECT EXISTS (SELECT 1 FROM account WHERE id = ?)", arguments: [accountKey])
          == true
      else { throw MailStoreError.accountNotFound(account) }

      let upsert = try db.cachedStatement(
        sql: """
          INSERT INTO mailbox (accountId, path, delimiter, role) VALUES (?, ?, ?, ?)
          ON CONFLICT (accountId, path) DO UPDATE
          SET delimiter = excluded.delimiter, role = excluded.role
          """)
      for descriptor in descriptors {
        try upsert.execute(arguments: [
          accountKey, descriptor.path, descriptor.delimiter, descriptor.role.rawValue,
        ])
      }

      let listed = Set(descriptors.map(\.path))
      let stored = try Row.fetchAll(
        db, sql: "SELECT id, path FROM mailbox WHERE accountId = ?", arguments: [accountKey])
      let delete = try db.cachedStatement(sql: "DELETE FROM mailbox WHERE id = ?")
      for row in stored where !listed.contains(row["path"] as String) {
        try delete.execute(arguments: [row["id"] as Int64])
      }

      return try Row.fetchAll(
        db, sql: "SELECT * FROM mailbox WHERE accountId = ? ORDER BY path",
        arguments: [accountKey]
      ).map(Rows.mailbox)
    }
  }

  /// The mailboxes of an account with their message counts, ordered by path.
  public func mailboxes(of account: AccountID) async throws -> [MailboxSummary] {
    try await writer.read { db in try Self.mailboxSummaries(db, account) }
  }

  /// Observes the mailboxes of an account with their message counts.
  ///
  /// The sequence first emits the current list, then a new list after each committed change
  /// that alters it.
  public func observeMailboxes(of account: AccountID)
    -> some AsyncSequence<[MailboxSummary], any Error> & Sendable
  {
    ValueObservation
      .tracking { db in try Self.mailboxSummaries(db, account) }
      .removeDuplicates()
      .values(in: writer)
  }

  private static func mailboxSummaries(_ db: Database, _ account: AccountID) throws
    -> [MailboxSummary]
  {
    let rows = try Row.fetchAll(
      db,
      sql: """
        SELECT mailbox.*,
          (SELECT COUNT(*) FROM message WHERE mailboxId = mailbox.id) AS totalCount,
          (SELECT COUNT(*) FROM message WHERE mailboxId = mailbox.id AND isSeen = 0)
            AS unreadCount
        FROM mailbox
        WHERE accountId = ?
        ORDER BY path
        """,
      arguments: [account.rawValue.uuidString])
    return try rows.map { row in
      MailboxSummary(
        mailbox: try Rows.mailbox(row), totalCount: row["totalCount"],
        unreadCount: row["unreadCount"])
    }
  }

  // MARK: - Sync state

  /// The sync state of a mailbox.
  ///
  /// - Throws: ``MailStoreError/mailboxNotFound(_:)`` if the mailbox is not stored.
  public func syncState(of mailbox: MailboxID) async throws -> MailboxSyncState {
    try await writer.read { db in
      guard
        let row = try Row.fetchOne(
          db, sql: "SELECT * FROM mailbox WHERE id = ?", arguments: [mailbox.rawValue])
      else { throw MailStoreError.mailboxNotFound(mailbox) }
      return Rows.syncState(row)
    }
  }

  /// The UIDs stored for a mailbox, as ascending, non-overlapping, non-adjacent ranges.
  public func storedUIDRanges(in mailbox: MailboxID) async throws -> [ClosedRange<UInt32>] {
    try await writer.read { db in
      // Consecutive UIDs share the same `uid - row_number`, so each group is one range.
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT MIN(uid) AS lower, MAX(uid) AS upper FROM (
            SELECT uid, uid - ROW_NUMBER() OVER (ORDER BY uid) AS run
            FROM message WHERE mailboxId = ?
          )
          GROUP BY run ORDER BY lower
          """,
        arguments: [mailbox.rawValue])
      return rows.map { row in
        let lower: Int64 = row["lower"]
        let upper: Int64 = row["upper"]
        return UInt32(truncatingIfNeeded: lower)...UInt32(truncatingIfNeeded: upper)
      }
    }
  }

  // MARK: - Message writes

  /// Stores a batch of message headers for a mailbox and the mailbox's new sync state in one
  /// transaction: after a crash either both are stored or neither is.
  ///
  /// A header whose UID is already stored in the mailbox replaces the stored header; the
  /// message keeps its identifier and body state.
  ///
  /// - Throws: ``MailStoreError/mailboxNotFound(_:)`` if the mailbox is not stored.
  public func writeMessages(
    _ headers: [MessageHeader], to mailbox: MailboxID, syncState: MailboxSyncState
  ) async throws {
    try await writer.write { db in
      try Self.saveSyncState(db, syncState, for: mailbox)
      let encoder = JSONEncoder()
      let columns = Rows.headerColumns
      let statement = try db.cachedStatement(
        sql: """
          INSERT INTO message (mailboxId, \(columns.joined(separator: ", ")))
          VALUES (?, \(Array(repeating: "?", count: columns.count).joined(separator: ", ")))
          ON CONFLICT (mailboxId, uid) DO UPDATE SET
          \(columns.dropFirst().map { "\($0) = excluded.\($0)" }.joined(separator: ", "))
          """)
      for header in headers {
        let values: [(any DatabaseValueConvertible)?] =
          [mailbox.rawValue] + (try Rows.headerArguments(header, encoder))
        try statement.execute(arguments: StatementArguments(values))
      }
    }
  }

  /// Applies flag changes to messages of a mailbox, and optionally saves the mailbox's new
  /// sync state, in one transaction.
  ///
  /// - Throws: ``MailStoreError/mailboxNotFound(_:)`` if the mailbox is not stored.
  public func applyFlagChanges(
    _ changes: [FlagChange], in mailbox: MailboxID, syncState: MailboxSyncState? = nil
  ) async throws {
    try await writer.write { db in
      try Self.requireMailbox(db, mailbox, syncState: syncState)
      for change in changes {
        try Self.apply(change, in: mailbox, db)
      }
    }
  }

  /// Deletes messages of a mailbox by UID, and optionally saves the mailbox's new sync state,
  /// in one transaction. UIDs that are not stored are ignored.
  ///
  /// - Throws: ``MailStoreError/mailboxNotFound(_:)`` if the mailbox is not stored.
  public func removeMessages(
    uids: [UInt32], in mailbox: MailboxID, syncState: MailboxSyncState? = nil
  ) async throws {
    try await writer.write { db in
      try Self.requireMailbox(db, mailbox, syncState: syncState)
      for chunk in Self.chunks(of: uids) {
        try db.execute(
          sql: "DELETE FROM message WHERE mailboxId = ? AND uid IN (\(Self.placeholders(chunk)))",
          arguments: StatementArguments([mailbox.rawValue] + chunk.map { Int64($0) }))
      }
    }
  }

  /// Deletes every message of a mailbox and replaces its sync state, for example after the
  /// server's UIDVALIDITY changed. The mailbox itself is kept.
  ///
  /// - Throws: ``MailStoreError/mailboxNotFound(_:)`` if the mailbox is not stored.
  public func resetMailbox(_ mailbox: MailboxID, syncState: MailboxSyncState = MailboxSyncState())
    async throws
  {
    try await writer.write { db in
      try Self.saveSyncState(db, syncState, for: mailbox)
      try db.execute(sql: "DELETE FROM message WHERE mailboxId = ?", arguments: [mailbox.rawValue])
    }
  }

  private static func saveSyncState(
    _ db: Database, _ state: MailboxSyncState, for mailbox: MailboxID
  ) throws {
    var arguments = Rows.syncStateArguments(state)
    arguments += [mailbox.rawValue]
    try db.execute(
      sql: """
        UPDATE mailbox SET uidValidity = ?, uidNext = ?, highestModSeq = ?, progressCursor = ?
        WHERE id = ?
        """,
      arguments: arguments)
    if db.changesCount == 0 { throw MailStoreError.mailboxNotFound(mailbox) }
  }

  private static func requireMailbox(
    _ db: Database, _ mailbox: MailboxID, syncState: MailboxSyncState?
  ) throws {
    if let syncState {
      try saveSyncState(db, syncState, for: mailbox)
    } else if try Bool.fetchOne(
      db, sql: "SELECT EXISTS (SELECT 1 FROM mailbox WHERE id = ?)", arguments: [mailbox.rawValue]
    ) != true {
      throw MailStoreError.mailboxNotFound(mailbox)
    }
  }

  private static func apply(_ change: FlagChange, in mailbox: MailboxID, _ db: Database) throws {
    var assignments: [String] = []
    for (column, flag) in Rows.flagColumns {
      switch change.operation {
      case .replace: assignments.append("\(column) = \(change.flags.contains(flag) ? 1 : 0)")
      case .add where change.flags.contains(flag): assignments.append("\(column) = 1")
      case .remove where change.flags.contains(flag): assignments.append("\(column) = 0")
      case .add, .remove: break
      }
    }
    var keywordArguments: [(any DatabaseValueConvertible)?] = []
    if change.operation == .replace {
      assignments.append("keywords = ?")
      keywordArguments.append(try Rows.encodeKeywords(change.keywords, JSONEncoder()))
    }

    for chunk in chunks(of: change.uids) {
      let uidArguments: [(any DatabaseValueConvertible)?] =
        [mailbox.rawValue] + chunk.map { Int64($0) }
      let uidFilter = "mailboxId = ? AND uid IN (\(placeholders(chunk)))"
      if !assignments.isEmpty {
        try db.execute(
          sql: "UPDATE message SET \(assignments.joined(separator: ", ")) WHERE \(uidFilter)",
          arguments: StatementArguments(keywordArguments + uidArguments))
      }
      if change.operation != .replace && !change.keywords.isEmpty {
        try updateKeywords(
          db, where: uidFilter, uidArguments, adding: change.operation == .add,
          change.keywords)
      }
    }
  }

  /// Adds or removes keywords row by row, since they are stored as a JSON array.
  private static func updateKeywords(
    _ db: Database, where filter: String, _ arguments: [(any DatabaseValueConvertible)?],
    adding: Bool, _ keywords: Set<String>
  ) throws {
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    let rows = try Row.fetchAll(
      db, sql: "SELECT id, keywords FROM message WHERE \(filter)",
      arguments: StatementArguments(arguments))
    let update = try db.cachedStatement(sql: "UPDATE message SET keywords = ? WHERE id = ?")
    for row in rows {
      let current: [String] = try Rows.decodeJSON(row["keywords"], decoder)
      var updated = Set(current)
      if adding { updated.formUnion(keywords) } else { updated.subtract(keywords) }
      if updated != Set(current) {
        try update.execute(arguments: [
          try Rows.encodeKeywords(updated, encoder), row["id"] as Int64,
        ])
      }
    }
  }

  /// Splits UIDs into chunks that stay well below SQLite's limit on statement arguments.
  private static func chunks(of uids: [UInt32]) -> [ArraySlice<UInt32>] {
    stride(from: 0, to: uids.count, by: 500).map { uids[$0..<min($0 + 500, uids.count)] }
  }

  private static func placeholders(_ values: ArraySlice<UInt32>) -> String {
    Array(repeating: "?", count: values.count).joined(separator: ", ")
  }

  // MARK: - Message reads

  /// A page of the messages of one mailbox, newest first (by received date, then by
  /// identifier).
  ///
  /// - Parameters:
  ///   - cursor: Where the page starts: `nil` for the first page, otherwise the
  ///     ``MessagePage/nextCursor`` of the previous page.
  ///   - limit: The maximum number of messages in the page.
  public func messages(in mailbox: MailboxID, after cursor: MessageCursor? = nil, limit: Int)
    async throws -> MessagePage
  {
    try await writer.read { db in
      try Self.page(db, filter: .mailbox(mailbox), after: cursor, limit: limit)
    }
  }

  /// Observes a page of the messages of one mailbox, newest first.
  ///
  /// The sequence first emits the current page, then a new page after each committed change
  /// that alters it. Changes to other mailboxes do not produce a value.
  public func observeMessages(
    in mailbox: MailboxID, after cursor: MessageCursor? = nil, limit: Int
  ) -> some AsyncSequence<MessagePage, any Error> & Sendable {
    ValueObservation
      .tracking { db in try Self.page(db, filter: .mailbox(mailbox), after: cursor, limit: limit) }
      .removeDuplicates()
      .values(in: writer)
  }

  /// A page of the messages of every account's mailboxes with the given role (for example
  /// the unified inbox), newest first (by received date, then by identifier).
  public func unifiedMessages(role: MailboxRole, after cursor: MessageCursor? = nil, limit: Int)
    async throws -> MessagePage
  {
    try await writer.read { db in
      try Self.page(db, filter: .role(role), after: cursor, limit: limit)
    }
  }

  /// Observes a page of the unified list for a role, newest first.
  public func observeUnifiedMessages(
    role: MailboxRole, after cursor: MessageCursor? = nil, limit: Int
  ) -> some AsyncSequence<MessagePage, any Error> & Sendable {
    ValueObservation
      .tracking { db in try Self.page(db, filter: .role(role), after: cursor, limit: limit) }
      .removeDuplicates()
      .values(in: writer)
  }

  private enum PageFilter {
    case mailbox(MailboxID)
    case role(MailboxRole)
  }

  private static func page(
    _ db: Database, filter: PageFilter, after cursor: MessageCursor?, limit: Int
  ) throws -> MessagePage {
    var conditions: [String] = []
    var arguments: StatementArguments = []
    switch filter {
    case .mailbox(let mailbox):
      conditions.append("message.mailboxId = ?")
      arguments += [mailbox.rawValue]
    case .role(let role):
      conditions.append("mailbox.role = ?")
      arguments += [role.rawValue]
    }
    if let cursor {
      conditions.append("(message.receivedDate, message.id) < (?, ?)")
      arguments += [cursor.receivedDate, cursor.id]
    }
    // One extra row tells whether another page follows.
    arguments += [max(limit, 0) + 1]
    let rows = try Row.fetchAll(
      db,
      sql: """
        SELECT \(Rows.messageSelection)
        FROM message JOIN mailbox ON mailbox.id = message.mailboxId
        WHERE \(conditions.joined(separator: " AND "))
        ORDER BY message.receivedDate DESC, message.id DESC
        LIMIT ?
        """,
      arguments: arguments)
    let decoder = JSONDecoder()
    let pageRows = rows.prefix(max(limit, 0))
    var nextCursor: MessageCursor?
    if rows.count > pageRows.count, let last = pageRows.last {
      nextCursor = MessageCursor(receivedDate: last["receivedDate"], id: last["id"])
    }
    return MessagePage(
      messages: try pageRows.map { try Rows.message($0, decoder) }, nextCursor: nextCursor)
  }
}
