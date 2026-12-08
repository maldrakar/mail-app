import Foundation
import GRDB
import MailModel
import Synchronization

/// The local mail store: accounts, mailboxes with their sync state, and message headers.
///
/// Mail data is written by the sync engine, which stores what the server says, and by the
/// user's actions (`MailDatabase+Operations.swift`), which change it locally at once and queue
/// the operations that send the change (0020). The store shows the server's state with the
/// pending operations applied on top, and every sync write keeps them applied. Apps read the
/// data, observe its changes and record actions. Every account lives in the same database, and
/// every row belongs to exactly one account.
///
/// The type is a `Sendable` class rather than an actor: the underlying database connection
/// already serialises writes and lets reads run concurrently with them (WAL), which an actor
/// would prevent by queueing reads behind writes.
public final class MailDatabase: Sendable {
  /// The underlying database. Internal so that tests can inspect it.
  let writer: any DatabaseWriter
  /// The observations of the store, and what each write changes for them.
  let observations: StoreObservations
  /// Called at the end of every outbox transition's transaction; what it throws rolls the
  /// transition back. For tests.
  let outboxTestHook = Mutex<(@Sendable (OutboxTransition) throws -> Void)?>(nil)
  /// Called right after an outbox transition's transaction committed (a test acts there, as
  /// another caller could, while an attempt is in flight); what it throws reaches
  /// the caller as if the process had stopped there (the change stays). For tests.
  let outboxCommittedTestHook = Mutex<(@Sendable (OutboxTransition) async throws -> Void)?>(nil)
  /// Called by ``queueOutgoing(_:file:sentCopyFile:of:replacing:expecting:at:)`` before its
  /// transaction begins: a test changes the draft there, as another caller could. For tests.
  let queueTestHook = Mutex<(@Sendable () async throws -> Void)?>(nil)
  /// Called with the database region an observation of the store tracks, once its first fetch
  /// read it (the observation follows the writes from then on). For tests.
  let observedRegionTestHook = Mutex<(@Sendable (DatabaseRegion) -> Void)?>(nil)
  /// Called by the store's observations as they deliver values and defer fetches, on the
  /// thread doing it (a reader's, or the queue of ``StoreObservations``); it may block that
  /// thread to hold the observation there. For tests.
  let observationTestHook = Mutex<(@Sendable (ObservationTestEvent) -> Void)?>(nil)
  /// Called with the value of every fetch of an observation of the store, on the reader
  /// connection's thread, before it is compared with the value before. For tests.
  let fetchTestHook = Mutex<(@Sendable (any Sendable) -> Void)?>(nil)
  /// The outbox entries this process recorded as sent (identifiers are never reused).
  let entriesSentHere = Mutex<Set<Int64>>([])
  /// The outbox entries this process returned as drafts, with the draft each became.
  let entriesReturnedHere = Mutex<[Int64: DraftID]>([:])

  private init(writer: any DatabaseWriter) throws {
    self.writer = writer
    try Schema.migrator.migrate(writer)
    observations = StoreObservations(writer: writer)
  }

  /// How long, in seconds, a write waits while another process is writing to the same
  /// database file before it fails: SQLite's busy timeout.
  ///
  /// Several processes may use one database file (an app and the command-line client, or a
  /// `sync` and a `show`). SQLite lets one of them write at a time; without a timeout, a write
  /// that meets another process's write fails at once ("database is locked"). Every write of
  /// the store is short (one batch of headers, one body's record), so the writers take turns
  /// instead. A write still waiting after this long fails with an error that ``isBusy(_:)``
  /// recognises. Opening the file (which brings the schema up to date) waits the same way.
  public static let busyTimeout: TimeInterval = 5

  /// Opens (creating it if needed) the database file at `url`, in WAL mode, and brings its
  /// schema up to date. The parent directory is created if it does not exist. Writes wait for
  /// other processes' writes for up to ``busyTimeout``.
  ///
  /// Opening waits that way too, blocking the calling thread; from an actor that must stay
  /// responsive (the main actor), use ``openInBackground(at:)``.
  public static func open(at url: URL) throws -> MailDatabase {
    try open(at: url, busyTimeout: busyTimeout)
  }

  /// Opens the database file at `url` like ``open(at:)``, with writes waiting for other
  /// processes' writes for up to `busyTimeout` seconds instead of ``busyTimeout``. For tests,
  /// which wait milliseconds.
  package static func open(at url: URL, busyTimeout: TimeInterval) throws -> MailDatabase {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var configuration = Configuration()
    // SQLite's own wait for another process's lock, on every connection of the pool (the
    // writer, which also runs the migrations, and the readers). It is not a sleep of ours: the
    // project's rule that code waits on its clock concerns the waits the code schedules; this
    // one is inside SQLite, lasts as long as the other process's write, and tests shorten it
    // with `busyTimeout`.
    configuration.busyMode = .timeout(busyTimeout)
    // A pool opens the file in WAL mode with `synchronous = NORMAL`: every transaction stays
    // atomic and the file consistent; a power loss can only lose the last transactions, which
    // the next sync fetches again.
    let pool = try DatabasePool(
      path: url.path(percentEncoded: false), configuration: configuration)
    return try MailDatabase(writer: pool)
  }

  /// Opens the database file at `url` like ``open(at:)``, on a thread of its own: the caller's
  /// thread, and its actor (the main actor of an app, say), stay free meanwhile.
  ///
  /// ``open(at:)`` blocks its thread while another process is inside a write transaction on
  /// the file, for up to ``busyTimeout`` (bringing the schema up to date needs the write lock
  /// for a moment). This one waits the same way, but suspends its caller instead of blocking
  /// it, and does not hold one of the threads that run Swift's tasks either. Cancelling the
  /// caller does not end the wait early; it ends within ``busyTimeout``.
  public static func openInBackground(at url: URL) async throws -> MailDatabase {
    try await openInBackground(at: url, busyTimeout: busyTimeout)
  }

  /// Opens the database file at `url` like ``openInBackground(at:)``, with the busy timeout
  /// `busyTimeout`. `willOpen` is called on the opening thread just before the open begins.
  /// For tests.
  package static func openInBackground(
    at url: URL, busyTimeout: TimeInterval, willOpen: @escaping @Sendable () -> Void = {}
  ) async throws -> MailDatabase {
    try await withCheckedThrowingContinuation { continuation in
      let thread = Thread {
        willOpen()
        continuation.resume(with: Result { try open(at: url, busyTimeout: busyTimeout) })
      }
      thread.name = "MailDatabase.openInBackground"
      thread.start()
    }
  }

  /// Whether `error` (thrown by the store, or by ``open(at:)``) means that another process kept
  /// the database locked for longer than ``busyTimeout``. Trying again later may work.
  public static func isBusy(_ error: any Error) -> Bool {
    StorageFailure.isBusy(error)
  }

  /// Whether `error` is a failure of the local store (the database or a body file) rather than,
  /// for example, of a mail server.
  public static func isStoreFailure(_ error: any Error) -> Bool {
    StorageFailure.isStorage(error)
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

  /// Deletes an account with all its mailboxes, messages, pending operations, undone actions,
  /// drafts and sending settings, unless its outbox holds unsent mail. Does nothing if it is not
  /// stored.
  ///
  /// Same as ``deleteAccount(_:discardingUnsentMail:)`` without the user's consent to discard
  /// unsent mail.
  ///
  /// - Throws: ``MailModel/OutgoingMailError/unsentMail(_:count:)`` when the account's outbox
  ///   holds unsent mail; nothing is deleted then.
  public func deleteAccount(_ id: AccountID) async throws {
    try await deleteAccount(id, discardingUnsentMail: false)
  }

  /// Deletes an account with all its mailboxes, messages, pending operations, undone actions,
  /// drafts (0027: kept on this device only, for this account) and sending settings, in one
  /// transaction. Does nothing if it is not stored.
  ///
  /// Its outbox goes too: messages that are sent and wait only for their Sent copy at once;
  /// unsent ones (``MailModel/OutboxState/isUnsent``) only with `discardingUnsentMail`, the
  /// user's consent to discard them (0026). The files the deleted rows named are deleted with
  /// the account's directory (``BodyStore/removeAccount(_:)``).
  ///
  /// - Throws: ``MailModel/OutgoingMailError/unsentMail(_:count:)`` when the outbox holds unsent
  ///   mail and `discardingUnsentMail` is false; nothing is deleted then.
  public func deleteAccount(_ id: AccountID, discardingUnsentMail: Bool) async throws {
    try await writer.write { db in
      let key = id.rawValue.uuidString
      let unsent =
        try Int.fetchOne(
          db,
          sql:
            "SELECT COUNT(*) FROM outboxEntry WHERE accountId = ? AND state <> 'sentCopyWaiting'",
          arguments: [key]) ?? 0
      if unsent > 0 && !discardingUnsentMail {
        throw OutgoingMailError.unsentMail(id, count: unsent)
      }
      // The outbox keeps its account (`RESTRICT`); operations name their messages and mailboxes
      // without cascading. They go first.
      try db.execute(sql: "DELETE FROM outboxEntry WHERE accountId = ?", arguments: [key])
      try db.execute(sql: "DELETE FROM pendingOperation WHERE accountId = ?", arguments: [key])
      try db.execute(sql: "DELETE FROM account WHERE id = ?", arguments: [key])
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
  /// Mailboxes are matched by exact, case-sensitive path within the account. A renamed
  /// mailbox, or one whose path only changed letter case, is therefore seen as the removal of
  /// the old mailbox and the addition of a new one: the old mailbox's messages and sync state
  /// are deleted and the new one starts unsynchronised.
  ///
  /// IMAP treats the name INBOX case-insensitively, so a server may list it as `Inbox` or
  /// `inbox`. Callers must normalise that special name (for example to `INBOX`) before calling,
  /// or a change of spelling between two listings drops the local inbox.
  ///
  /// Pending operations that a deleted mailbox makes impossible are dropped first, in the same
  /// transaction, and recorded as undone: a move to it goes back to its source
  /// (``UndoReason/targetMailboxGone``); any other operation in it, or on a message in it,
  /// is dropped as ``UndoReason/mailboxGone``, which deletes the message's row. A message the
  /// user removed for good is gone with the mailbox, as asked: its operations leave the queue
  /// silently, as when the server reports the message gone.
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

      // A mailbox listed as stored is not written: a write would change no value but still
      // count as a change of `mailbox`, which every message list's page and every sidebar
      // reads, so each sync pass would make them all fetch again.
      let upsert = try db.cachedStatement(
        sql: """
          INSERT INTO mailbox (accountId, path, delimiter, role) VALUES (?, ?, ?, ?)
          ON CONFLICT (accountId, path) DO UPDATE
          SET delimiter = excluded.delimiter, role = excluded.role
          WHERE delimiter IS NOT excluded.delimiter OR role IS NOT excluded.role
          """)
      for descriptor in descriptors {
        try upsert.execute(arguments: [
          accountKey, descriptor.path, descriptor.delimiter, descriptor.role.rawValue,
        ])
      }

      let listed = Set(descriptors.map(\.path))
      let stored = try Row.fetchAll(
        db, sql: "SELECT id, path FROM mailbox WHERE accountId = ?", arguments: [accountKey])
      let removed = Set(
        stored.filter { !listed.contains($0["path"] as String) }.map { $0["id"] as Int64 })
      try Self.dropOperations(inRemovedMailboxes: removed, db)
      let delete = try db.cachedStatement(sql: "DELETE FROM mailbox WHERE id = ?")
      for id in removed {
        try delete.execute(arguments: [id])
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
  /// that alters it. Only the newest unread list is kept: a consumer that reads slowly gets
  /// the current list, not every intermediate one.
  public func observeMailboxes(of account: AccountID)
    -> some AsyncSequence<[MailboxSummary], any Error> & Sendable
  {
    observeMailboxes(of: account, scheduling: .task)
  }

  /// ``observeMailboxes(of:)`` with a chosen scheduler, so that tests can tell when a value
  /// has been delivered.
  func observeMailboxes(of account: AccountID, scheduling scheduler: some ValueObservationScheduler)
    -> StoreObservation<[MailboxSummary]>
  {
    observe(scheduling: scheduler) { db in try Self.mailboxSummaries(db, account) }
  }

  /// Observes a value with the buffering policy shared by every observation of the store.
  ///
  /// Only the newest unread value is kept: a consumer that falls behind, for example during a
  /// long sync, receives the current state when it next reads instead of a replay of every
  /// intermediate one. Duplicate values are not emitted. Every table `fetch` reads must have a
  /// rowid (see ``Schema``): in a debug build, an observation that reads one of
  /// ``tablesWithoutRowid`` stops the process when it starts tracking it, so every observation
  /// a test runs is checked.
  ///
  /// Writes never wait for observations: each new value is fetched on a reader connection
  /// after the write that changed it has committed, while the write returns and the next one
  /// goes on (``StoreObservations``). The observation tracks what `fetch` read the first time.
  /// Hence two rules:
  /// - `fetch` reads the same tables and columns whatever the data holds: it runs the same
  ///   statements every time and never skips one because an earlier one found nothing, or a
  ///   change to what it skipped would never be seen. A debug build checks it at every fetch.
  /// - A caller that needs its own write in the value it shows waits for the value that holds
  ///   it, not for the write's return.
  ///
  /// An observation's fetches run one at a time, each in a snapshot taken after the one before,
  /// and each value is handed to the scheduler before the next fetch starts, so values come in
  /// the order of the writes and never go back; a write committed while a fetch runs (or its
  /// value is being handed over) is followed by another fetch, so the last value delivered
  /// shows every write.
  func observe<Value: Equatable & Sendable>(
    scheduling scheduler: some ValueObservationScheduler,
    _ fetch: @escaping @Sendable (Database) throws -> Value
  ) -> StoreObservation<Value> {
    StoreObservation(
      database: self, scheduler: scheduler, narrows: false, fetch: { db in (try fetch(db), nil) })
  }

  /// Observes a value like ``observe(scheduling:_:)``, whose fetch also says which rows of
  /// `message` the value depends on: a committed change of `message` makes it fetch again only
  /// when it changed one of those rows or put a row in their range (``MessageRowInterest``).
  /// Changes of the other tables `fetch` reads count as in ``observe(scheduling:_:)``.
  func observeNarrowed<Value: Equatable & Sendable>(
    scheduling scheduler: some ValueObservationScheduler,
    _ fetch: @escaping @Sendable (Database) throws -> (Value, MessageRowInterest?)
  ) -> StoreObservation<Value> {
    StoreObservation(database: self, scheduler: scheduler, narrows: true, fetch: fetch)
  }

  /// An observation recorded the region it reads (``observe(scheduling:_:)``), and follows it
  /// from now on.
  func startedTracking(_ region: DatabaseRegion) {
    let unobservable = Self.tablesWithoutRowid(readIn: region)
    assert(
      unobservable.isEmpty,
      "an observation reads \(unobservable), whose changes SQLite never reports")
    observedRegionTestHook.withLock { $0 }?(region)
  }

  /// The tables without a rowid (`WITHOUT ROWID`), whose changes SQLite does not report: no
  /// observation may read them (``Schema``). `ObservedTablesTests` keeps it equal to the schema.
  static let tablesWithoutRowid: Set<String> = ["refetchRequest", "remoteImageSender"]

  /// Those of ``tablesWithoutRowid`` that `region` reads, by name; none for a region an
  /// observation may track.
  static func tablesWithoutRowid(readIn region: DatabaseRegion) -> [String] {
    tablesWithoutRowid.sorted().filter {
      region.isModified(byEventsOfKind: .insert(tableName: $0))
    }
  }

  private static func mailboxSummaries(_ db: Database, _ account: AccountID) throws
    -> [MailboxSummary]
  {
    // Shown rows are all rows minus the few a pending removal hides, so that each count is
    // read from an index alone (on a 50,000-message mailbox, filtering on `isRemoved` directly
    // made the counts several times slower).
    let rows = try Row.fetchAll(
      db,
      sql: """
        SELECT mailbox.*,
          (SELECT COUNT(*) FROM message WHERE mailboxId = mailbox.id)
            - (SELECT COUNT(*) FROM message WHERE mailboxId = mailbox.id AND isRemoved = 1)
            AS totalCount,
          (SELECT COUNT(*) FROM message WHERE mailboxId = mailbox.id AND isSeen = 0)
            - (SELECT COUNT(*) FROM message
              WHERE mailboxId = mailbox.id AND isRemoved = 1 AND isSeen = 0) AS unreadCount,
          (SELECT COUNT(*) FROM message WHERE mailboxId = mailbox.id AND uid IS NOT NULL)
            + (SELECT COUNT(*) FROM pendingOperation
              WHERE \(Self.movedAwayCondition)) AS identifiedCount
        FROM mailbox
        WHERE accountId = ?
        ORDER BY path
        """,
      arguments: [account.rawValue.uuidString])
    return try rows.map { row in
      MailboxSummary(
        mailbox: try Rows.mailbox(row), totalCount: row["totalCount"],
        unreadCount: row["unreadCount"], identifiedCount: row["identifiedCount"])
    }
  }

  /// Selects, in a query over `mailbox`, the pending moves out of that mailbox whose UID there
  /// is still the server's (recorded at the mailbox's current validity): the message is still
  /// in the mailbox on the server until the move is sent.
  static let movedAwayCondition = """
    pendingOperation.kind = 'move' AND pendingOperation.mailboxId = mailbox.id
      AND pendingOperation.uid IS NOT NULL
      AND pendingOperation.uidValidity = mailbox.uidValidity
    """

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

  /// The UIDs stored for a mailbox, as ascending, non-overlapping, non-adjacent ranges: the
  /// server's content of the mailbox as the store holds it. A message moved into the mailbox
  /// whose UID there is not proven yet has none; one moved out of it by a pending move still
  /// counts with its UID there, as on the server (``MailboxSummary/identifiedCount`` counts the
  /// same).
  public func storedUIDRanges(in mailbox: MailboxID) async throws -> [ClosedRange<UInt32>] {
    try await writer.read { db in
      // Consecutive UIDs share the same `uid - row_number`, so each group is one range.
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT MIN(uid) AS lower, MAX(uid) AS upper FROM (
            SELECT uid, uid - ROW_NUMBER() OVER (ORDER BY uid) AS run FROM (
              SELECT uid FROM message WHERE mailboxId = :mailbox AND uid IS NOT NULL
              UNION
              SELECT pendingOperation.uid FROM pendingOperation, mailbox
              WHERE mailbox.id = :mailbox AND \(Self.movedAwayCondition)
            )
          )
          GROUP BY run ORDER BY lower
          """,
        arguments: ["mailbox": mailbox.rawValue])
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
  /// `syncState` replaces the entire stored state: a field that is `nil` in it is stored as
  /// unknown. Pass every field the mailbox should keep.
  ///
  /// A header whose UID is already stored in the mailbox replaces the stored header; the
  /// message keeps its identifier and body state. The UIDs are stored with the validity of
  /// `syncState`.
  ///
  /// Pending operations stay applied (0020): a header for a UID that a pending move took out
  /// of the mailbox updates the moved message where it now is (its mailbox and lack of UID
  /// there unchanged) instead of storing a second copy, and the pending flag operations of the
  /// messages written are applied again.
  ///
  /// - Throws: ``MailStoreError/mailboxNotFound(_:)`` if the mailbox is not stored;
  ///   ``MailStoreError/validityMissing(_:)`` if `headers` is not empty and `syncState` has no
  ///   validity.
  public func writeMessages(
    _ headers: [MessageHeader], to mailbox: MailboxID, syncState: MailboxSyncState
  ) async throws {
    try await writer.write { db in
      try Self.saveSyncState(db, syncState, for: mailbox)
      guard !headers.isEmpty else { return }
      guard let validity = syncState.uidValidity else {
        throw MailStoreError.validityMissing(mailbox)
      }
      let movedAway = try Self.movedAway(from: mailbox, db)
      let encoder = JSONEncoder()
      let columns = Rows.headerColumns
      let insert = try db.cachedStatement(
        sql: """
          INSERT INTO message (mailboxId, uidValidity, \(columns.joined(separator: ", ")))
          VALUES (?, ?, \(Array(repeating: "?", count: columns.count).joined(separator: ", ")))
          ON CONFLICT (mailboxId, uid) DO UPDATE SET uidValidity = excluded.uidValidity,
          \(columns.dropFirst().map { "\($0) = excluded.\($0)" }.joined(separator: ", "))
          """)
      let updateMoved = try db.cachedStatement(
        sql: """
          UPDATE message SET \(columns.dropFirst().map { "\($0) = ?" }.joined(separator: ", "))
          WHERE id = ?
          """)
      for header in headers {
        let values = try Rows.headerArguments(header, encoder)
        if let moved = movedAway[header.uid] {
          try updateMoved.execute(arguments: StatementArguments(values.dropFirst() + [moved]))
        } else {
          try insert.execute(
            arguments: StatementArguments([mailbox.rawValue, Int64(validity)] + values))
        }
      }
      try Self.reapplyPendingFlags(in: mailbox, db)
    }
  }

  /// Applies flag changes to messages of a mailbox, and saves a partial update of the
  /// mailbox's sync state, in one transaction.
  ///
  /// Pending operations stay applied (0020): a change for a UID that a pending move took out
  /// of the mailbox applies to the moved message, and the pending flag operations of the
  /// messages concerned are applied again on top.
  ///
  /// - Parameter syncState: The sync state fields to change. Fields it leaves out keep their
  ///   stored values; the default changes nothing.
  /// - Throws: ``MailStoreError/mailboxNotFound(_:)`` if the mailbox is not stored.
  public func applyFlagChanges(
    _ changes: [FlagChange], in mailbox: MailboxID,
    syncState: MailboxSyncStateUpdate = MailboxSyncStateUpdate()
  ) async throws {
    try await writer.write { db in
      try Self.updateSyncState(db, syncState, for: mailbox)
      guard !changes.isEmpty else { return }
      let movedAway = try Self.movedAway(from: mailbox, db)
      for change in changes {
        try Self.apply(change, in: mailbox, movedAway: movedAway, db)
      }
      try Self.reapplyPendingFlags(in: mailbox, db)
    }
  }

  /// Deletes messages of a mailbox by UID, and saves a partial update of the mailbox's sync
  /// state, in one transaction. UIDs that are not stored are ignored.
  ///
  /// Pending operations of the deleted messages are settled in the same transaction: a message
  /// the user removed for good is gone as asked; every other message's operations are dropped
  /// and recorded as undone (``UndoReason/messageGone``). A message a pending move took out of
  /// the mailbox is not touched: its UID there vanishes once the move is done, and the move
  /// resolves what happened.
  ///
  /// - Parameter syncState: The sync state fields to change. Fields it leaves out keep their
  ///   stored values; the default changes nothing.
  /// - Throws: ``MailStoreError/mailboxNotFound(_:)`` if the mailbox is not stored.
  public func removeMessages(
    uids: [UInt32], in mailbox: MailboxID,
    syncState: MailboxSyncStateUpdate = MailboxSyncStateUpdate()
  ) async throws {
    try await writer.write { db in
      try Self.updateSyncState(db, syncState, for: mailbox)
      for chunk in Self.chunks(of: uids) {
        let uidArguments = StatementArguments(chunk.map { Int64($0) })
        try Self.settleOperations(
          ofMessagesGoneFrom: mailbox, where: "message.uid IN (\(Self.placeholders(chunk)))",
          uidArguments, db)
        try db.execute(
          sql: "DELETE FROM message WHERE mailboxId = ? AND uid IN (\(Self.placeholders(chunk)))",
          arguments: [mailbox.rawValue] + uidArguments)
      }
    }
  }

  /// Deletes the messages of a mailbox whose UIDs fall in any of `uidRanges`, and saves a
  /// partial update of the mailbox's sync state, in one transaction.
  ///
  /// Each range is one range delete, so a server report such as "UIDs 1 to 100000 vanished"
  /// costs one statement however many UIDs it spans. Ranges may overlap or cover UIDs that are
  /// not stored. Pending operations of the deleted messages are settled as
  /// ``removeMessages(uids:in:syncState:)`` describes.
  ///
  /// - Parameter syncState: The sync state fields to change. Fields it leaves out keep their
  ///   stored values; the default changes nothing.
  /// - Throws: ``MailStoreError/mailboxNotFound(_:)`` if the mailbox is not stored.
  public func removeMessages(
    uidRanges: [ClosedRange<UInt32>], in mailbox: MailboxID,
    syncState: MailboxSyncStateUpdate = MailboxSyncStateUpdate()
  ) async throws {
    try await writer.write { db in
      try Self.updateSyncState(db, syncState, for: mailbox)
      let delete = try db.cachedStatement(
        sql: "DELETE FROM message WHERE mailboxId = ? AND uid BETWEEN ? AND ?")
      for range in uidRanges {
        let bounds: StatementArguments = [Int64(range.lowerBound), Int64(range.upperBound)]
        try Self.settleOperations(
          ofMessagesGoneFrom: mailbox, where: "message.uid BETWEEN ? AND ?", bounds, db)
        try delete.execute(arguments: [mailbox.rawValue] + bounds)
      }
    }
  }

  /// Deletes the messages of a mailbox that have a UID there, and replaces its sync state, for
  /// example after the server's UIDVALIDITY changed. The mailbox itself is kept.
  ///
  /// A message stored with a UID at the validity of `syncState` keeps its row: that UID is
  /// still valid (a move into the mailbox completed before the mailbox's first sync stored
  /// one). A message moved into the mailbox whose UID there is not proven yet keeps its row and
  /// its pending operations: the reset voids no UID of it.
  ///
  /// Every pending operation on a message whose UID the reset voids (one deleted here, or one
  /// a pending move took out of the mailbox) is dropped first, in the same transaction, and
  /// recorded as undone (``UndoReason/mailboxReset``); the message's row is deleted (0020: the
  /// reset's full fetch brings it back if it still exists). The mailbox's re-fetch requests are
  /// cleared: the full fetch covers them.
  ///
  /// - Throws: ``MailStoreError/mailboxNotFound(_:)`` if the mailbox is not stored.
  public func resetMailbox(_ mailbox: MailboxID, syncState: MailboxSyncState = MailboxSyncState())
    async throws
  {
    try await writer.write { db in
      try Self.saveSyncState(db, syncState, for: mailbox)
      let validity = syncState.uidValidity.map { Int64($0) }
      try Self.dropOperationsVoidedByReset(of: mailbox, keeping: validity, db)
      try db.execute(
        sql: "DELETE FROM message WHERE mailboxId = ? AND uid IS NOT NULL AND uidValidity IS NOT ?",
        arguments: [mailbox.rawValue, validity])
      try db.execute(
        sql: "DELETE FROM refetchRequest WHERE mailboxId = ?", arguments: [mailbox.rawValue])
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

  /// Writes only the fields that `update` changes, and checks that the mailbox exists.
  private static func updateSyncState(
    _ db: Database, _ update: MailboxSyncStateUpdate, for mailbox: MailboxID
  ) throws {
    var assignments: [String] = []
    var arguments: StatementArguments = []
    if let uidNext = update.uidNext {
      assignments.append("uidNext = ?")
      arguments += [Int64(uidNext)]
    }
    if let highestModSequence = update.highestModSequence {
      assignments.append("highestModSeq = ?")
      arguments += [Int64(bitPattern: highestModSequence)]
    }
    switch update.progressCursor {
    case .unchanged: break
    case .set(let cursor):
      assignments.append("progressCursor = ?")
      arguments += [cursor]
    case .clear:
      assignments.append("progressCursor = NULL")
    }

    if assignments.isEmpty {
      guard
        try Bool.fetchOne(
          db, sql: "SELECT EXISTS (SELECT 1 FROM mailbox WHERE id = ?)",
          arguments: [mailbox.rawValue]) == true
      else { throw MailStoreError.mailboxNotFound(mailbox) }
      return
    }
    arguments += [mailbox.rawValue]
    try db.execute(
      sql: "UPDATE mailbox SET \(assignments.joined(separator: ", ")) WHERE id = ?",
      arguments: arguments)
    if db.changesCount == 0 { throw MailStoreError.mailboxNotFound(mailbox) }
  }

  private static func apply(
    _ change: FlagChange, in mailbox: MailboxID, movedAway: [UInt32: Int64], _ db: Database
  ) throws {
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

    func update(where filter: String, _ arguments: [(any DatabaseValueConvertible)?]) throws {
      if !assignments.isEmpty {
        try db.execute(
          sql: "UPDATE message SET \(assignments.joined(separator: ", ")) WHERE \(filter)",
          arguments: StatementArguments(keywordArguments + arguments))
      }
      if change.operation != .replace && !change.keywords.isEmpty {
        try updateKeywords(
          db, where: filter, arguments, adding: change.operation == .add, change.keywords)
      }
    }

    for chunk in chunks(of: change.uids) {
      try update(
        where: "mailboxId = ? AND uid IN (\(placeholders(chunk)))",
        [mailbox.rawValue] + chunk.map { Int64($0) })
      // The messages a pending move took out of the mailbox, where they now are.
      let moved = chunk.compactMap { movedAway[$0] }
      if !moved.isEmpty {
        try update(
          where: "id IN (\(Array(repeating: "?", count: moved.count).joined(separator: ", ")))",
          moved)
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

  /// A page of the messages of one mailbox, newest first.
  ///
  /// Messages are ordered by received date (the server's INTERNALDATE), descending, then by
  /// local identifier, descending. Local identifiers grow in the order messages were first
  /// stored, so messages with identical dates appear in reverse insertion order: the one
  /// stored last comes first. Rewriting a stored message keeps its local identifier, so it
  /// keeps its place unless the rewrite changes its received date.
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

  /// Observes a page of the messages of one mailbox, newest first, in the order described in
  /// ``messages(in:after:limit:)``.
  ///
  /// The sequence first emits the current page, then a new page after each committed change
  /// that alters it. Changes to other mailboxes do not produce a value. Only the newest unread
  /// page is kept: a consumer that reads slowly gets the current page, not every
  /// intermediate one.
  public func observeMessages(
    in mailbox: MailboxID, after cursor: MessageCursor? = nil, limit: Int
  ) -> some AsyncSequence<MessagePage, any Error> & Sendable {
    observeMessages(in: mailbox, after: cursor, limit: limit, scheduling: .task)
  }

  /// ``observeMessages(in:after:limit:)`` with a chosen scheduler, so that tests can tell when
  /// a value has been delivered.
  func observeMessages(
    in mailbox: MailboxID, after cursor: MessageCursor?, limit: Int,
    scheduling scheduler: some ValueObservationScheduler
  ) -> StoreObservation<MessagePage> {
    observeNarrowed(scheduling: scheduler) { db in
      try Self.pageAndInterest(db, filter: .mailbox(mailbox), after: cursor, limit: limit)
    }
  }

  /// Observes the messages of one mailbox after `cursor` (all of them for `nil`) down to `end`
  /// included, newest first, in the order described in ``messages(in:after:limit:)``: every
  /// message the page that `end` was made from showed, from `cursor` on, and every message
  /// stored among them since, however many. The page's ``MessagePage/nextCursor`` is `end`
  /// when the mailbox holds a message older than it, `nil` otherwise.
  ///
  /// Like ``observeMessages(in:after:limit:)``, it emits the current page, then a new page
  /// after each committed change that alters it, and keeps only the newest unread page.
  public func observeMessages(
    in mailbox: MailboxID, after cursor: MessageCursor?, through end: MessageCursor
  ) -> some AsyncSequence<MessagePage, any Error> & Sendable {
    observeMessages(in: mailbox, after: cursor, through: end, scheduling: .task)
  }

  /// ``observeMessages(in:after:through:)`` with a chosen scheduler.
  func observeMessages(
    in mailbox: MailboxID, after cursor: MessageCursor?, through end: MessageCursor,
    scheduling scheduler: some ValueObservationScheduler
  ) -> StoreObservation<MessagePage> {
    observeNarrowed(scheduling: scheduler) { db in
      try Self.range(db, mailbox: mailbox, after: cursor, through: end)
    }
  }

  /// A page of the messages of every account's mailboxes with the given role (for example
  /// the unified inbox), newest first.
  ///
  /// The order is the one described in ``messages(in:after:limit:)``: received date, then
  /// local identifier, both descending, so messages with identical dates appear in reverse
  /// insertion order, across accounts as within one.
  public func unifiedMessages(role: MailboxRole, after cursor: MessageCursor? = nil, limit: Int)
    async throws -> MessagePage
  {
    try await writer.read { db in
      try Self.page(db, filter: .role(role), after: cursor, limit: limit)
    }
  }

  /// Observes a page of the unified list for a role, newest first, in the order described in
  /// ``unifiedMessages(role:after:limit:)``.
  ///
  /// Like ``observeMessages(in:after:limit:)``, it keeps only the newest unread page.
  public func observeUnifiedMessages(
    role: MailboxRole, after cursor: MessageCursor? = nil, limit: Int
  ) -> some AsyncSequence<MessagePage, any Error> & Sendable {
    observe(scheduling: .task) { db in
      try Self.page(db, filter: .role(role), after: cursor, limit: limit)
    }
  }

  /// The stored message with this local identifier, or `nil` when it is not shown (it was
  /// never stored, was deleted since, or the user removed it for good). Local identifiers are
  /// never reused, so an identifier kept from an earlier read names this message or none.
  public func message(_ id: MessageID) async throws -> Message? {
    try await writer.read { db in
      try Row.fetchOne(
        db,
        sql: """
          SELECT \(Rows.messageSelection)
          FROM message JOIN mailbox ON mailbox.id = message.mailboxId
          WHERE message.id = ? AND message.isRemoved = 0
          """,
        arguments: [id.rawValue]
      ).map { try Rows.message($0, JSONDecoder()) }
    }
  }

  private enum PageFilter {
    case mailbox(MailboxID)
    case role(MailboxRole)
  }

  private static func page(
    _ db: Database, filter: PageFilter, after cursor: MessageCursor?, limit: Int
  ) throws -> MessagePage {
    try pageAndInterest(db, filter: filter, after: cursor, limit: limit).0
  }

  /// A page, and for a mailbox's page the rows of `message` it depends on: the rows of the
  /// mailbox from `cursor` on, down to the oldest row it shows when another row follows (that
  /// row only by identifier: whether it exists is all the page shows of it); every row when none
  /// follows, as a row stored older than the page's last then becomes part of it.
  private static func pageAndInterest(
    _ db: Database, filter: PageFilter, after cursor: MessageCursor?, limit: Int
  ) throws -> (MessagePage, MessageRowInterest?) {
    // A message the user removed for good is hidden until the server confirms.
    var conditions = ["message.isRemoved = 0"]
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
    let page = MessagePage(
      messages: try pageRows.map { try Rows.message($0, decoder) }, nextCursor: nextCursor)
    guard case .mailbox(let mailbox) = filter else { return (page, nil) }
    var notBefore: MessageKey?
    if nextCursor != nil, let last = pageRows.last {
      notBefore = MessageKey(date: last["receivedDate"], id: last["id"])
    }
    let interest = MessageRowInterest(
      mailbox: mailbox.rawValue, before: cursor.map(MessageKey.init), notBefore: notBefore,
      rows: Set(rows.map { $0["id"] as Int64 }))
    return (page, interest)
  }

  /// The messages of a mailbox after `cursor` down to `end` included
  /// (``observeMessages(in:after:through:)``), and the rows of `message` they depend on: those
  /// of the mailbox from `cursor` down to `end`, and the first row older than `end` only by
  /// identifier (whether one exists is all the page shows of it); every older row when none
  /// exists.
  private static func range(
    _ db: Database, mailbox: MailboxID, after cursor: MessageCursor?, through end: MessageCursor
  ) throws -> (MessagePage, MessageRowInterest?) {
    // A message the user removed for good is hidden until the server confirms.
    var conditions = [
      "message.isRemoved = 0", "message.mailboxId = ?",
      "(message.receivedDate, message.id) >= (?, ?)",
    ]
    var arguments: StatementArguments = [mailbox.rawValue, end.receivedDate, end.id]
    if let cursor {
      conditions.append("(message.receivedDate, message.id) < (?, ?)")
      arguments += [cursor.receivedDate, cursor.id]
    }
    let rows = try Row.fetchAll(
      db,
      sql: """
        SELECT \(Rows.messageSelection)
        FROM message JOIN mailbox ON mailbox.id = message.mailboxId
        WHERE \(conditions.joined(separator: " AND "))
        ORDER BY message.receivedDate DESC, message.id DESC
        """,
      arguments: arguments)
    let older = try Int64.fetchOne(
      db,
      sql: """
        SELECT id FROM message
        WHERE isRemoved = 0 AND mailboxId = ? AND (receivedDate, id) < (?, ?)
        ORDER BY receivedDate DESC, id DESC
        LIMIT 1
        """,
      arguments: [mailbox.rawValue, end.receivedDate, end.id])
    let decoder = JSONDecoder()
    let page = MessagePage(
      messages: try rows.map { try Rows.message($0, decoder) },
      nextCursor: older == nil ? nil : end)
    var ids = Set(rows.map { $0["id"] as Int64 })
    if let older { ids.insert(older) }
    let interest = MessageRowInterest(
      mailbox: mailbox.rawValue, before: cursor.map(MessageKey.init),
      notBefore: older == nil ? nil : MessageKey(end), rows: ids)
    return (page, interest)
  }
}
