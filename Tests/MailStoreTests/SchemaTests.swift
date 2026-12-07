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
    #expect(applied == ["v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10"])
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
    #expect(after.migrations == ["v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10"])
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
    #expect(migrations == ["v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10"])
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
    #expect(migrations == ["v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10"])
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

  /// A database left by the previous version (v3), holding messages and stored bodies, is
  /// upgraded in place: message identifiers, UIDs (now with their mailbox's validity), bodies
  /// and the identifier high-water mark are kept; the indexes and body triggers of the rebuilt
  /// table are recreated as they were; the body triggers still list deleted and evicted bodies.
  /// Messages of a never-synchronised mailbox are deleted, their bodies listed.
  @Test func v4UpgradesAV3DatabaseHoldingMessagesAndBodies() async throws {
    let directory = Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: "mail.sqlite")
    let account = Fixtures.account()
    let before: [String]
    do {
      let queue = try DatabaseQueue(path: url.path)
      try Schema.migrator.migrate(queue, upTo: "v3")
      before = try await queue.write { db in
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
            VALUES (7, :account, 'INBOX', '/', 'inbox', 42, 4),
              (8, :account, 'Never', '/', 'none', NULL, NULL)
            """,
          arguments: ["account": account.id.rawValue.uuidString])
        for (id, mailbox, uid) in [(11, 7, 1), (12, 7, 2), (13, 7, 3), (20, 8, 1), (30, 7, 9)] {
          try db.execute(
            sql: """
              INSERT INTO message (id, mailboxId, uid, subject, receivedDate, size, isSeen,
                bodyState, bodySize, bodyDownloadedAt)
              VALUES (?, ?, ?, ?, ?, 1000, ?, 'downloaded', 1000, 1780000000000)
              """,
            arguments: [id, mailbox, uid, "Message \(uid)", 1_780_000_000_000 + uid, uid == 2])
        }
        // The highest identifier ever given stays used.
        try db.execute(sql: "DELETE FROM message WHERE id = 30")
        try db.execute(sql: "DELETE FROM bodyGarbage")
        return try Self.objects(db)
      }
    }

    let store = try MailDatabase.open(at: url)
    let (migrations, after, foreignKeyFailures, integrity, columns) = try await store.writer.read {
      db in
      (
        try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"),
        try Self.objects(db),
        try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count,
        try String.fetchAll(db, sql: "PRAGMA integrity_check"),
        try Row.fetchAll(db, sql: "PRAGMA table_info(message)").map {
          "\($0["name"] as String) \($0["notnull"] as Int)"
        }
      )
    }
    #expect(migrations == ["v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10"])
    #expect(foreignKeyFailures == 0)
    #expect(integrity == ["ok"])
    // Everything but the rebuilt table itself is as before, its indexes and triggers included;
    // the account table has only v6's column more.
    let isChangedTable = { (object: String) in
      object.hasPrefix("table message ") || object.hasPrefix("table account ")
    }
    #expect(before.filter { !isChangedTable($0) }.allSatisfy(after.contains))
    let accountBefore = try #require(before.first { $0.hasPrefix("table account ") })
    #expect(accountBefore.hasSuffix(" )"))
    #expect(
      after.first { $0.hasPrefix("table account ") }
        == accountBefore.dropLast()
        + ", trashMailboxId INTEGER REFERENCES mailbox(id) ON DELETE SET NULL)")
    let added = after.filter { !before.contains($0) }.map {
      $0.split(separator: " ").prefix(2).joined(separator: " ")
    }
    #expect(
      Set(added) == [
        "table account", "table message", "index message_removed", "table pendingOperation",
        "index pendingOperation_account",
        "index pendingOperation_message", "index pendingOperation_mailbox",
        "index pendingOperation_target", "index pendingOperation_flag", "table undoneAction",
        "index undoneAction_account", "table refetchRequest", "table accountSending",
        "table outboxEntry", "index outboxEntry_account", "index outboxEntry_original",
        "table draft", "index draft_account", "index draft_original", "table draftAttachment",
        "index draftAttachment_draft", "table sentCopy", "index sqlite_autoindex_outboxEntry_1",
        "index sqlite_autoindex_outboxEntry_2", "index sqlite_autoindex_draft_1",
        "index sqlite_autoindex_draftAttachment_1", "index sqlite_autoindex_sentCopy_1",
        "index sqlite_autoindex_sentCopy_2", "index sentCopy_account",
        "trigger sentCopy_messageGone", "index sqlite_autoindex_accountSending_1",
        "index outboxEntry_sentCopyMessage", "index message_body_queue",
        "index message_body_refused",
      ])
    #expect(columns.contains("uid 0") && columns.contains("uidValidity 0"))
    #expect(columns.contains("isRemoved 1") && columns.contains("id 0"))

    let mailbox = MailboxID(rawValue: 7)
    let page = try await store.messages(in: mailbox, limit: 10)
    #expect(page.messages.map(\.id.rawValue) == [13, 12, 11])
    #expect(page.messages.map(\.uid) == [3, 2, 1])
    #expect(page.messages.map(\.bodyState) == [.downloaded, .downloaded, .downloaded])
    let validities = try await store.writer.read { db in
      try Int64?.fetchAll(db, sql: "SELECT uidValidity FROM message ORDER BY id")
    }
    #expect(validities == [42, 42, 42])
    let record = try #require(await store.bodyRecord(of: MessageID(rawValue: 13)))
    #expect(record.state == .downloaded && record.size == 1000)
    #expect(record.target.uid == 3 && record.target.uidValidity == 42)
    // The never-synchronised mailbox's message is gone, its body listed.
    #expect(try await Self.garbage(store) == [MessageID(rawValue: 20)])

    // New messages never reuse an identifier.
    try await store.writeMessages(
      [Fixtures.header(uid: 4)], to: mailbox, syncState: MailboxSyncState(uidValidity: 42))
    #expect(try await store.messages(in: mailbox, limit: 1).messages.first?.id.rawValue == 31)

    // The body triggers list a deleted, an evicted and a mailbox's bodies.
    try await store.removeMessages(uids: [3], in: mailbox)
    try await store.forgetStoredBodies([MessageID(rawValue: 12)])
    try await store.upsertMailboxes([], for: account.id)
    #expect(try await Self.garbage(store) == [20, 13, 12, 11].map(MessageID.init(rawValue:)))
  }

  /// A database left by a v4 build with moves under way is upgraded in place: the message each
  /// move holds back, which the v4 build saved only in the move's progress (a copied move's new
  /// UID, or a match held back), is kept beside the progress, so that dropping the move asks
  /// for it to be fetched again. A progress that names nothing, or cannot be read, holds nothing.
  @Test func v5UpgradesAV4DatabaseWithMovesUnderWay() async throws {
    let directory = Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: "mail.sqlite")
    let account = Fixtures.account()
    let progress = [
      21:
        #"{"heldUID":6,"inSource":false,"mode":"single","step":"awaiting","targetNext":5,"targetValidity":50}"#,
      22: #"{"mode":"copy","newUID":7,"step":"copied","targetNext":5,"targetValidity":50}"#,
      23: #"{"mode":"single","step":"sent","targetNext":5,"targetValidity":50}"#,
      24: "not what a build writes",
    ]
    do {
      let queue = try DatabaseQueue(path: url.path)
      try Schema.migrator.migrate(queue, upTo: "v4")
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
            VALUES (7, :account, 'INBOX', '/', 'inbox', 42, 9),
              (8, :account, 'Archive', '/', 'archive', 50, 5)
            """,
          arguments: ["account": account.id.rawValue.uuidString])
        // Each message moved to the archive, without a UID there until the move is resolved.
        for (operation, uid) in [(21, 1), (22, 2), (23, 3), (24, 4)] {
          try db.execute(
            sql: """
              INSERT INTO message (id, mailboxId, subject, receivedDate, size, isSeen, bodyState)
              VALUES (?, 8, ?, 1780000000000, 1000, 0, 'notDownloaded')
              """,
            arguments: [10 + uid, "Message \(uid)"])
          try db.execute(
            sql: """
              INSERT INTO pendingOperation (id, accountId, messageId, kind, mailboxId, uid,
                uidValidity, targetMailboxId, progress)
              VALUES (?, ?, ?, 'move', 7, ?, 42, 8, ?)
              """,
            arguments: [
              operation, account.id.rawValue.uuidString, 10 + uid, uid, progress[operation],
            ])
        }
      }
    }

    let store = try MailDatabase.open(at: url)
    let held = try await store.writer.read { db in
      try Row.fetchAll(
        db, sql: "SELECT id, heldUid, heldUidValidity FROM pendingOperation ORDER BY id"
      ).map { "\($0["id"] as Int64) \($0["heldUid"] as Int64?) \($0["heldUidValidity"] as Int64?)" }
    }
    #expect(
      held == [
        "21 Optional(6) Optional(50)", "22 Optional(7) Optional(50)", "23 nil nil", "24 nil nil",
      ])
    #expect(try await store.pendingOperations(of: account.id).count == 4)

    // A reset of the source drops every move: the messages they held are fetched again.
    try await store.resetMailbox(
      MailboxID(rawValue: 7), syncState: MailboxSyncState(uidValidity: 43))
    #expect(try await store.pendingOperations(of: account.id).isEmpty)
    let archive = MailboxID(rawValue: 8)
    #expect(
      try await store.refetchRequests(of: account.id).filter { $0.mailboxID == archive }
        == [6, 7].map {
          RefetchRequest(mailboxID: archive, uid: StoredUID(uid: $0, uidValidity: 50))
        })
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

  /// Every schema object as `type name sql`, with runs of white space made one space.
  private static func objects(_ db: Database) throws -> [String] {
    try String.fetchAll(
      db,
      sql: "SELECT type || ' ' || name || ' ' || ifnull(sql, '') FROM sqlite_master ORDER BY name"
    ).map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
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
