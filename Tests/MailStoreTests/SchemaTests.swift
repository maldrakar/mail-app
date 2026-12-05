import Foundation
import GRDB
import MailModel
import Testing

@testable import MailStore

@Suite struct SchemaTests {
  @Test func migratesAnEmptyDatabase() throws {
    let queue = try DatabaseQueue()
    try Schema.migrator.migrate(queue)
    let (applied, completed, tables) = try queue.read { db in
      (
        try Schema.migrator.appliedIdentifiers(db),
        try Schema.migrator.hasCompletedMigrations(db),
        try ["account", "mailbox", "message"].filter { try db.tableExists($0) }
      )
    }
    #expect(applied == ["v1", "v2", "v3"])
    #expect(completed)
    #expect(tables == ["account", "mailbox", "message"])
  }

  @Test func migratingAnAlreadyMigratedDatabaseChangesNothing() throws {
    let queue = try DatabaseQueue()
    try Schema.migrator.migrate(queue)
    let before = try queue.read { db in try Self.schema(db) }
    try Schema.migrator.migrate(queue)
    let after = try queue.read { db in try Self.schema(db) }
    // `schema_version` grows with every schema change, so an unchanged value proves that the
    // second run did nothing.
    #expect(after == before)
  }

  @Test func openingAnAlreadyMigratedFileIsANoOp() async throws {
    let directory = Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "mail.sqlite")
    let account = Fixtures.account()

    let before: SchemaSnapshot
    do {
      let store = try MailDatabase.open(at: url)
      try await store.createAccount(account)
      before = try await store.writer.read { db in try Self.schema(db) }
    }

    let reopened = try MailDatabase.open(at: url)
    let after = try await reopened.writer.read { db in try Self.schema(db) }
    // Opening a pool may create and drop a scratch table to set up WAL files, which bumps
    // `schema_version`; the schema itself and the applied migrations must not change.
    #expect(after.objects == before.objects)
    #expect(after.migrations == ["v1", "v2", "v3"])
    #expect(try await reopened.accounts() == [account])
  }

  /// A database left by the previous version (v1 only), holding accounts, mailboxes and
  /// messages, is upgraded in place: every row and value is kept, and the body columns start
  /// empty.
  @Test func v2UpgradesAV1DatabaseHoldingData() async throws {
    let directory = Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: "mail.sqlite")
    let account = Fixtures.account()
    do {
      let queue = try DatabaseQueue(path: url.path)
      try Schema.migrator.migrate(queue, upTo: "v1")
      try await queue.write { db in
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
            VALUES (7, ?, 'INBOX', '/', 'inbox', 42, 4)
            """,
          arguments: [account.id.rawValue.uuidString])
        for uid in 1...3 {
          try db.execute(
            sql: """
              INSERT INTO message (mailboxId, uid, subject, receivedDate, size, isSeen, bodyState)
              VALUES (7, ?, ?, ?, 1000, ?, ?)
              """,
            arguments: [
              uid, "Message \(uid)", 1_780_000_000_000 + uid, uid == 2,
              uid == 3 ? "downloaded" : "notDownloaded",
            ])
        }
      }
    }

    let store = try MailDatabase.open(at: url)
    let migrations = try await store.writer.read { db in
      try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations")
    }
    #expect(migrations == ["v1", "v2", "v3"])
    #expect(try await store.accounts() == [account])
    let summaries = try await store.mailboxes(of: account.id)
    #expect(summaries.map(\.totalCount) == [3])
    #expect(summaries.map(\.unreadCount) == [2])
    let mailbox = try #require(summaries.first).id
    #expect(try await store.syncState(of: mailbox).uidValidity == 42)
    let page = try await store.messages(in: mailbox, limit: 10)
    #expect(page.messages.map(\.header.subject) == ["Message 3", "Message 2", "Message 1"])
    // No body was stored by v1, whatever its state said.
    #expect(page.messages.allSatisfy { $0.bodyState == .notDownloaded })
    // Rows are not Sendable: check them inside the read.
    try await store.writer.read { db in
      let bodies = try Row.fetchAll(
        db,
        sql: """
          SELECT bodySize, bodyDownloadedAt, bodyOpenedAt, bodyFailure, bodyAttempts,
            bodyNoByteFailures, bodyRefused, bodyRetryAfter
          FROM message
          """)
      for row in bodies {
        #expect(row["bodySize"] as Int64? == nil)
        #expect(row["bodyDownloadedAt"] as Int64? == nil)
        #expect(row["bodyOpenedAt"] as Int64? == nil)
        #expect(row["bodyFailure"] as String? == nil)
        #expect(row["bodyAttempts"] as Int64 == 0)
        #expect(row["bodyNoByteFailures"] as Int64 == 0)
        #expect(row["bodyRefused"] as Int64 == 0)
        #expect(row["bodyRetryAfter"] as Int64? == nil)
      }
    }
    #expect(try await Self.garbage(store) == [])
    let record = try #require(await store.bodyRecord(of: page.messages[0].id))
    #expect(record.target.uid == 3 && record.target.uidValidity == 42)
    #expect(record.target.mailboxPath == "INBOX" && record.target.declaredSize == 1000)
  }

  /// A database left by the previous version (v2), holding accounts, mailboxes, messages and a
  /// stored body, is upgraded in place: every row is kept, the body triggers still work, and
  /// the new remote-image opt-in list starts empty and works.
  @Test func v3UpgradesAV2DatabaseHoldingData() async throws {
    let directory = Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: "mail.sqlite")
    let account = Fixtures.account()
    do {
      let queue = try DatabaseQueue(path: url.path)
      try Schema.migrator.migrate(queue, upTo: "v2")
      try await queue.write { db in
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
            VALUES (7, ?, 'INBOX', '/', 'inbox', 42, 4)
            """,
          arguments: [account.id.rawValue.uuidString])
        for uid in 1...3 {
          try db.execute(
            sql: """
              INSERT INTO message (id, mailboxId, uid, subject, receivedDate, size, isSeen,
                bodyState, bodySize, bodyDownloadedAt)
              VALUES (?, 7, ?, ?, ?, 1000, ?, ?, ?, ?)
              """,
            arguments: [
              10 + uid, uid, "Message \(uid)", 1_780_000_000_000 + uid, uid == 2,
              uid == 3 ? "downloaded" : "notDownloaded", uid == 3 ? 1000 : nil,
              uid == 3 ? 1_780_000_000_000 : nil,
            ])
        }
      }
    }

    let store = try MailDatabase.open(at: url)
    let migrations = try await store.writer.read { db in
      try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations")
    }
    #expect(migrations == ["v1", "v2", "v3"])
    #expect(try await store.accounts() == [account])
    let summaries = try await store.mailboxes(of: account.id)
    #expect(summaries.map(\.totalCount) == [3])
    #expect(summaries.map(\.unreadCount) == [2])
    let mailbox = try #require(summaries.first).id
    let page = try await store.messages(in: mailbox, limit: 10)
    #expect(page.messages.map(\.id.rawValue) == [13, 12, 11])
    #expect(page.messages.map(\.header.subject) == ["Message 3", "Message 2", "Message 1"])
    #expect(page.messages.map(\.bodyState) == [.downloaded, .notDownloaded, .notDownloaded])
    let record = try #require(await store.bodyRecord(of: MessageID(rawValue: 13)))
    #expect(record.state == .downloaded && record.size == 1000)

    // The body triggers of v2 still list a deleted message's file.
    try await store.removeMessages(uids: [3], in: mailbox)
    #expect(try await Self.garbage(store) == [MessageID(rawValue: 13)])

    #expect(try await store.remoteImageSenders() == [])
    let sender = try #require(SenderAddress("news@example.com"))
    try await store.setRemoteImagesAllowed(true, from: sender)
    #expect(try await store.remoteImagesAllowed(from: sender))
  }

  /// Every way a stored body stops being valid lists its file for deletion, in the same
  /// transaction: a message deleted, a mailbox deleted directly or with its account, a body
  /// evicted or found missing. Bodies not stored list nothing.
  @Test func invalidatedBodiesAreListedForDeletion() async throws {
    let (store, account, mailboxes) = try await Fixtures.store(mailboxes: [
      MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
      MailboxDescriptor(path: "Archive", delimiter: "/", role: .archive),
    ])
    let other = Fixtures.account("Other")
    try await store.createAccount(other)
    let otherBox = try await store.upsertMailboxes(
      [MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox)], for: other.id)[0]
    let state = MailboxSyncState(uidValidity: 1, uidNext: 100)
    for mailbox in mailboxes + [otherBox] {
      try await store.writeMessages(Fixtures.headers(1...4), to: mailbox.id, syncState: state)
    }
    func id(_ mailbox: Mailbox, _ uid: UInt32) async throws -> MessageID {
      let page = try await store.messages(in: mailbox.id, limit: 10)
      return try #require(page.messages.first { $0.header.uid == uid }).id
    }
    let (inbox, archive) = (
      mailboxes.first { $0.path == "INBOX" }!, mailboxes.first { $0.path == "Archive" }!
    )
    var stored: [String: MessageID] = [:]
    for (name, mailbox, uid) in [
      ("expunged", inbox, UInt32(1)), ("evicted", inbox, 2), ("missing", inbox, 3),
      ("archived", archive, 3), ("other", otherBox, 1),
    ] {
      let message = try await id(mailbox, uid)
      #expect(
        try await store.recordBodyStored(
          message, size: 10, downloadedAt: Fixtures.baseDate, openedAt: nil))
      stored[name] = message
    }
    let notStored = try await id(inbox, 4)

    try await store.removeMessages(uids: [1, 4], in: inbox.id)
    #expect(try await Self.garbage(store) == [stored["expunged"]!])
    #expect(try await store.bodyGarbage(of: account.id).map(\.messageID) == [stored["expunged"]!])
    _ = notStored

    try await store.evictBodies(
      of: account.id, receivedBefore: Fixtures.baseDate.addingTimeInterval(150),
      keepingOpenedSince: Fixtures.baseDate)
    try await store.forgetStoredBodies([stored["missing"]!])
    #expect(
      try await Self.garbage(store)
        == [stored["expunged"]!, stored["evicted"]!, stored["missing"]!])

    try await store.upsertMailboxes(
      [MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox)], for: account.id)
    try await store.deleteAccount(other.id)
    let garbage = try await store.writer.read { db in
      try Row.fetchAll(db, sql: "SELECT accountId, messageId FROM bodyGarbage ORDER BY id")
        .map { "\($0["accountId"] as String) \($0["messageId"] as Int64)" }
    }
    let expected = [
      (account.id, "expunged"), (account.id, "evicted"), (account.id, "missing"),
      (account.id, "archived"), (other.id, "other"),
    ].map { "\($0.0.rawValue.uuidString) \(stored[$0.1]!.rawValue)" }
    #expect(garbage == expected)
  }

  private static func garbage(_ store: MailDatabase) async throws -> [MessageID] {
    try await store.writer.read { db in
      try Int64.fetchAll(db, sql: "SELECT messageId FROM bodyGarbage ORDER BY id")
        .map(MessageID.init(rawValue:))
    }
  }

  private struct SchemaSnapshot: Equatable {
    var version: Int
    var objects: [String]
    var migrations: [String]
  }

  private static func schema(_ db: Database) throws -> SchemaSnapshot {
    SchemaSnapshot(
      version: try Int.fetchOne(db, sql: "PRAGMA schema_version") ?? -1,
      objects: try String.fetchAll(
        db,
        sql: "SELECT type || ' ' || name || ' ' || ifnull(sql, '') FROM sqlite_master ORDER BY name"
      ),
      migrations: try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations")
    )
  }
}
