import Foundation
import GRDB
import MailModel
import Synchronization
import Testing

@testable import MailStore

/// Observations see every change to the tables they read: SQLite reports no change to a
/// `WITHOUT ROWID` table, so no observation may read one.
///
/// The observation tests await each value as the other observation tests do; the time limit
/// only turns a value that never comes into a failure instead of a test that never ends.
@Suite(.timeLimit(.minutes(1))) struct ObservedTablesTests {
  static let start = Fixtures.baseDate
  static let rejected = SendFailure(
    reason: .authenticationRejected, message: "535 Authentication failed")

  /// Each change to an account's sending settings reaches the observation of its Sent settings.
  @Test func sentSettingsObservationSeesEveryChange() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let account = world.first.id
    var values = store.observeSentSettings(of: account).makeAsyncIterator()
    var expected = SentSettings(markedMailbox: try world.sent(world.first))
    #expect(try await values.next() == expected)

    try await store.setSentCopyMode(.append, for: account)
    expected.copyMode = .append
    #expect(try await values.next() == expected)

    let archive = try world.mailbox("Archive", of: world.first)
    try await store.setSentMailbox(archive, for: account)
    expected.chosenMailbox = archive
    #expect(try await values.next() == expected)

    try await store.setOutgoingSizeLimit(25_000_000, for: account)
    expected.outgoingSizeLimit = 25_000_000
    #expect(try await values.next() == expected)

    try await store.holdSending(of: account, Self.rejected, at: Self.start)
    expected.hold = SendingHold(failure: Self.rejected, since: Self.start)
    #expect(try await values.next() == expected)

    try await store.releaseSendingHold(of: account)
    expected.hold = nil
    #expect(try await values.next() == expected)

    try await store.setSentMailbox(nil, for: account)
    expected.chosenMailbox = nil
    #expect(try await values.next() == expected)
  }

  /// A hold set on an account's sending and released, with no outbox entry changing, reaches
  /// the observation of its outbox.
  @Test func outboxObservationSeesTheHold() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let account = world.first.id
    let id = try await world.queue(world.first, "Held")
    var values = store.observeOutbox(of: account).makeAsyncIterator()
    var entries = try #require(try await values.next())
    #expect(entries.map(\.id) == [id] && entries.first?.accountHold == nil)

    try await store.holdSending(of: account, Self.rejected, at: Self.start)
    entries = try #require(try await values.next())
    #expect(entries.map(\.id) == [id])
    #expect(entries.first?.accountHold == SendingHold(failure: Self.rejected, since: Self.start))

    try await store.releaseSendingHold(of: account)
    entries = try #require(try await values.next())
    #expect(entries.map(\.id) == [id] && entries.first?.accountHold == nil)
  }

  /// The only tables without a rowid are the ones no observation reads. A new one must be
  /// added here only when no observation reads it (``noObservationReadsATableWithoutRowid()``).
  @Test func onlyUnobservedTablesHaveNoRowid() async throws {
    let store = try MailDatabase.inMemory()
    let tables = try await store.writer.read { db in try Self.tablesWithoutRowid(db) }
    #expect(tables == ["refetchRequest", "remoteImageSender"])
  }

  /// The store's own list of the tables without a rowid, which every observation it makes is
  /// checked against (in debug builds, so in every test that observes), is the schema's, and the
  /// check finds them in what a statement reads.
  @Test func everyObservationIsCheckedAgainstTheTablesWithoutRowid() async throws {
    let store = try MailDatabase.inMemory()
    let (tables, regions) = try await store.writer.read { db in
      (
        try Self.tablesWithoutRowid(db),
        try [
          "SELECT * FROM remoteImageSender",
          "SELECT * FROM mailbox WHERE id IN (SELECT mailboxId FROM refetchRequest)",
          "SELECT * FROM account JOIN accountSending ON accountSending.accountId = account.id",
        ].map { try db.makeStatement(sql: $0).databaseRegion }
      )
    }
    #expect(MailDatabase.tablesWithoutRowid == Set(tables))
    #expect(
      regions.map(MailDatabase.tablesWithoutRowid(readIn:)) == [
        ["remoteImageSender"], ["refetchRequest"], [],
      ])
  }

  /// Every observation of the store tracks only tables with a rowid, whose changes SQLite
  /// reports. (The store checks every observation it makes, as
  /// ``everyObservationIsCheckedAgainstTheTablesWithoutRowid()`` shows; this runs each kind.)
  @Test func noObservationReadsATableWithoutRowid() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let account = world.first.id
    let inbox = try world.mailbox("INBOX", of: world.first)
    let withoutRowid = try await store.writer.read { db in try Self.tablesWithoutRowid(db) }
    let regions = Mutex<[DatabaseRegion]>([])
    store.observedRegionTestHook.withLock { hook in
      hook = { region in regions.withLock { $0.append(region) } }
    }
    defer { store.observedRegionTestHook.withLock { $0 = nil } }

    let observations: [(String, @Sendable () async throws -> Void)] = [
      ("mailboxes", { try await Self.first(store.observeMailboxes(of: account)) }),
      ("messages", { try await Self.first(store.observeMessages(in: inbox, limit: 10)) }),
      (
        "unified messages",
        { try await Self.first(store.observeUnifiedMessages(role: .inbox, limit: 10)) }
      ),
      ("undone actions", { try await Self.first(store.observeUndoneActions(of: account)) }),
      ("drafts", { try await Self.first(store.observeDrafts(of: account)) }),
      (
        "kept Sent copies",
        { try await Self.first(store.observeSentCopiesKeptOnDevice(of: account)) }
      ),
      ("outbox", { try await Self.first(store.observeOutbox(of: account)) }),
      ("Sent settings", { try await Self.first(store.observeSentSettings(of: account)) }),
    ]
    for (name, observe) in observations {
      regions.withLock { $0 = [] }
      try await observe()
      let tracked = regions.withLock { $0 }
      #expect(!tracked.isEmpty, "\(name) tracks no region")
      for region in tracked {
        #expect(!region.isEmpty && !region.isFullDatabase, "\(name) tracks \(region)")
        for table in withoutRowid {
          #expect(
            !region.isModified(byEventsOfKind: .insert(tableName: table)),
            "\(name) reads \(table), which has no rowid: its changes are never observed")
        }
      }
      // The check sees the tables an observation reads.
      if name == "Sent settings" {
        #expect(
          tracked.contains { $0.isModified(byEventsOfKind: .insert(tableName: "accountSending")) })
      }
    }
  }

  /// A database left by a v7 build, holding Sent settings and holds, is upgraded in place: the
  /// rows are kept, the table gets a rowid and keeps its keys and constraints, and the schema
  /// ends as a new database's.
  @Test func v8RebuildsAccountSendingWithARowid() async throws {
    let directory = Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: "mail.sqlite")
    let first = Fixtures.account("Personal")
    let second = Fixtures.account("Work")
    let before: [String]
    do {
      let queue = try DatabaseQueue(path: url.path)
      try Schema.migrator.migrate(queue, upTo: "v7")
      before = try await queue.write { db in
        for (index, account) in [first, second].enumerated() {
          let base = 10 * (index + 1)
          try db.execute(
            sql: """
              INSERT INTO account (id, displayName, emailAddress, providerKind, incomingHost,
                incomingPort, incomingSecurity, incomingUsername, outgoingHost, outgoingPort,
                outgoingSecurity, outgoingUsername, bodyRetentionDays)
              VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
              """,
            arguments: Rows.accountArguments(account))
          try db.execute(
            sql: """
              INSERT INTO mailbox (id, accountId, path, delimiter, role, uidValidity, uidNext)
              VALUES (?, ?, 'INBOX', '/', 'inbox', 42, 9), (?, ?, 'Copies', '/', 'none', 50, 5)
              """,
            arguments: [
              base, account.id.rawValue.uuidString, base + 1, account.id.rawValue.uuidString,
            ])
        }
        try db.execute(
          sql: """
            INSERT INTO accountSending (accountId, sentMailboxId, sentCopyMode, outgoingSizeLimit,
              holdReason, holdSince)
            VALUES (?, 11, 'append', 25000000, ?, ?), (?, NULL, NULL, 10000000, NULL, NULL)
            """,
          arguments: [
            first.id.rawValue.uuidString, try Rows.encodeFailure(Self.rejected),
            Rows.millis(Self.start), second.id.rawValue.uuidString,
          ])
        return try Self.rows(db)
      }
    }

    let store = try MailDatabase.open(at: url)
    let (after, migrations, foreignKeyFailures, integrity, withoutRowid, objects) =
      try await store.writer.read { db in
        (
          try Self.rows(db),
          try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"),
          try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count,
          try String.fetchAll(db, sql: "PRAGMA integrity_check"),
          try Self.tablesWithoutRowid(db),
          try Self.objects(db)
        )
      }
    #expect(migrations == ["v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10"])
    #expect(after == before && after.count == 2)
    #expect(foreignKeyFailures == 0 && integrity == ["ok"])
    #expect(!withoutRowid.contains("accountSending"))
    let fresh = try MailDatabase.inMemory()
    #expect(try await fresh.writer.read { db in try Self.objects(db) } == objects)

    #expect(
      try await store.sentSettings(of: first.id)
        == SentSettings(
          chosenMailbox: MailboxID(rawValue: 11), copyMode: .append,
          outgoingSizeLimit: 25_000_000,
          hold: SendingHold(failure: Self.rejected, since: Self.start)))
    #expect(
      try await store.sentSettings(of: second.id) == SentSettings(outgoingSizeLimit: 10_000_000))

    // The key and the constraints hold as before.
    let firstKey = first.id.rawValue.uuidString
    await #expect(throws: DatabaseError.self) {
      try await store.writer.write { db in
        try db.execute(
          sql: "INSERT INTO accountSending (accountId) VALUES (?)", arguments: [firstKey])
      }
    }
    await #expect(throws: DatabaseError.self) {
      try await store.writer.write { db in
        try db.execute(
          sql: "UPDATE accountSending SET holdSince = NULL WHERE accountId = ?",
          arguments: [firstKey])
      }
    }
    await #expect(throws: DatabaseError.self) {
      try await store.writer.write { db in
        try db.execute(
          sql: "INSERT INTO accountSending (accountId) VALUES (?)",
          arguments: [UUID().uuidString])
      }
    }
    // The chosen Sent is forgotten with its mailbox; the row goes with its account.
    try await store.writer.write { db in
      try db.execute(sql: "DELETE FROM mailbox WHERE id = 11")
      try db.execute(
        sql: "DELETE FROM account WHERE id = ?", arguments: [second.id.rawValue.uuidString])
    }
    #expect(try await store.sentSettings(of: first.id).chosenMailbox == nil)
    #expect(try await store.writer.read { db in try Self.rows(db) }.count == 1)

    // Its changes are observed now.
    var values = store.observeSentSettings(of: first.id).makeAsyncIterator()
    #expect(try await values.next()?.hold != nil)
    try await store.releaseSendingHold(of: first.id)
    #expect(try await values.next()?.hold == nil)
  }

  private static func first<S: AsyncSequence>(_ sequence: S) async throws {
    var iterator = sequence.makeAsyncIterator()
    _ = try await iterator.next()
  }

  /// The tables of the database that have no rowid, by name.
  private static func tablesWithoutRowid(_ db: Database) throws -> [String] {
    try String.fetchAll(
      db,
      sql: """
        SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
        ORDER BY name
        """
    ).filter { table in
      do {
        _ = try Row.fetchAll(db, sql: "SELECT rowid FROM \(table.quotedDatabaseIdentifier) LIMIT 0")
        return false
      } catch {
        return true
      }
    }
  }

  /// Every row of `accountSending`, as text, in a stable order.
  private static func rows(_ db: Database) throws -> [String] {
    try Row.fetchAll(db, sql: "SELECT * FROM accountSending ORDER BY accountId").map {
      "\($0)"
    }
  }

  /// Every schema object as `type name sql`, with runs of white space made one space.
  private static func objects(_ db: Database) throws -> [String] {
    try String.fetchAll(
      db,
      sql: "SELECT type || ' ' || name || ' ' || ifnull(sql, '') FROM sqlite_master ORDER BY name"
    ).map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
  }
}
