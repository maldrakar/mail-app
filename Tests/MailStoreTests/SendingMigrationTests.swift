import Foundation
import GRDB
import MailModel
import Testing

@testable import MailStore

@Suite struct SendingMigrationTests {
  /// A database left by a v6 build, holding two accounts with messages and queued actions, is
  /// upgraded in place: every row is kept as it was, the actions' identifier high-water mark
  /// included; the outbox, drafts and Sent copies start empty and Sent settings at their
  /// defaults; a Sent copy's append can then be queued beside the old actions.
  @Test func v7UpgradesAV6DatabaseHoldingAccountsMessagesAndActions() async throws {
    let directory = Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: "mail.sqlite")
    let first = Fixtures.account("Personal")
    let second = Fixtures.account("Work")
    let tables = ["account", "mailbox", "message", "pendingOperation", "undoneAction"]
    let before: [String]
    do {
      let queue = try DatabaseQueue(path: url.path)
      try Schema.migrator.migrate(queue, upTo: "v6")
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
              VALUES (?, ?, 'INBOX', '/', 'inbox', 42, 9), (?, ?, 'Sent', '/', 'sent', 50, 5)
              """,
            arguments: [
              base, account.id.rawValue.uuidString, base + 1, account.id.rawValue.uuidString,
            ])
          for uid in 1...3 {
            try db.execute(
              sql: """
                INSERT INTO message (id, mailboxId, uid, uidValidity, subject, receivedDate, size,
                  isSeen, bodyState)
                VALUES (?, ?, ?, 42, ?, 1780000000000, 1000, 0, 'notDownloaded')
                """,
              arguments: [100 * (index + 1) + uid, base, uid, "Message \(uid)"])
          }
          let message = 100 * (index + 1)
          try db.execute(
            sql: """
              INSERT INTO pendingOperation (id, accountId, messageId, kind, mailboxId, uid,
                uidValidity, flag, value, previousValue, revision)
              VALUES (?, ?, ?, 'flag', ?, 1, 42, 'isSeen', 1, 0, 2)
              """,
            arguments: [base + 1, account.id.rawValue.uuidString, message + 1, base])
          try db.execute(
            sql: """
              INSERT INTO pendingOperation (id, accountId, messageId, kind, mailboxId, uid,
                uidValidity, targetMailboxId, progress, heldUid, heldUidValidity)
              VALUES (?, ?, ?, 'move', ?, 2, 42, ?, '{"step":"sent"}', 7, 50)
              """,
            arguments: [base + 2, account.id.rawValue.uuidString, message + 2, base, base + 1])
        }
        // The highest identifier ever given stays used.
        try db.execute(
          sql: """
            INSERT INTO pendingOperation (id, accountId, messageId, kind, mailboxId, uid,
              uidValidity)
            VALUES (90, ?, 103, 'remove', 10, 3, 42)
            """,
          arguments: [first.id.rawValue.uuidString])
        try db.execute(sql: "DELETE FROM pendingOperation WHERE id = 90")
        return try Self.rows(tables, db)
      }
    }

    let store = try MailDatabase.open(at: url)
    let (after, migrations, foreignKeyFailures, integrity, newTables, sequence) =
      try await store.writer.read { db in
        (
          try Self.rows(tables, db),
          try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"),
          try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count,
          try String.fetchAll(db, sql: "PRAGMA integrity_check"),
          try ["accountSending", "outboxEntry", "draft", "draftAttachment", "sentCopy"].map {
            try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)")
          },
          try Int64.fetchOne(
            db, sql: "SELECT seq FROM sqlite_sequence WHERE name = 'pendingOperation'")
        )
      }
    #expect(migrations == ["v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10"])
    #expect(after == before)
    #expect(foreignKeyFailures == 0 && integrity == ["ok"])
    #expect(newTables == [0, 0, 0, 0, 0])
    #expect(sequence == 90)

    for (account, base) in [(first, 10), (second, 20)] {
      #expect(
        try await store.pendingOperations(of: account.id).map(\.id.rawValue) == [
          Int64(base + 1), Int64(base + 2),
        ])
      #expect(try await store.outbox(of: account.id).isEmpty)
      #expect(try await store.drafts(of: account.id).isEmpty)
      #expect(try await store.sentCopiesKeptOnDevice(of: account.id).isEmpty)
      #expect(
        try await store.sentSettings(of: account.id)
          == SentSettings(markedMailbox: MailboxID(rawValue: Int64(base + 1))))
    }

    // A message sent now has its copy's append queued after the old actions, numbered past
    // every identifier given before.
    let message = SendingWorld.message(from: first, subject: "After the upgrade")
    let id = try await store.queueOutgoing(
      message,
      file: OutgoingFile(name: String(repeating: "b", count: 32), size: 10, account: first.id),
      of: first.id, at: Fixtures.baseDate)
    try await store.beginAttempt(id, at: Fixtures.baseDate)
    try await store.markEndOfData(id)
    let copy = try await store.recordSent(
      id, at: Fixtures.baseDate, copy: .append(to: MailboxID(rawValue: 11)))
    let operations = try await store.pendingOperations(of: first.id)
    #expect(operations.map(\.id.rawValue) == [11, 12, 91])
    #expect(operations.last?.kind == .append && operations.last?.messageID == copy)
    #expect(try await store.pendingOperations(of: second.id).count == 2)
  }

  /// A database left by a v8 build, whose outboxes hold a message that may have been sent and a
  /// queued one in two accounts, is upgraded in place: every row keeps every column it had, and
  /// no message has evidence of its Sent copy (no look made). A look then records it with the
  /// right entry only, and the copy's row going away keeps the finding without the row.
  @Test func v9UpgradesAV8DatabaseHoldingOutboxes() async throws {
    let directory = Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: "mail.sqlite")
    let first = Fixtures.account("Personal")
    let second = Fixtures.account("Work")
    let tables = ["account", "mailbox", "message", "outboxEntry"]
    let (before, columns): ([String], [String])
    do {
      let queue = try DatabaseQueue(path: url.path)
      try Schema.migrator.migrate(queue, upTo: "v8")
      (before, columns) = try await queue.write { db in
        for (index, account) in [first, second].enumerated() {
          let key = account.id.rawValue.uuidString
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
              VALUES (?, ?, 'Sent', '/', 'sent', 50, 5)
              """,
            arguments: [base, key])
          try db.execute(
            sql: """
              INSERT INTO message (id, mailboxId, uid, uidValidity, messageIdHeader, subject,
                receivedDate, size, isSeen, bodyState)
              VALUES (?, ?, 1, 50, '<same@example.com>', 'Filed', 1780000000000, 1000, 1,
                'notDownloaded')
              """,
            arguments: [100 + base, base])
          for (offset, state) in ["mayHaveBeenSent", "queued"].enumerated() {
            let failed = state == "mayHaveBeenSent"
            try db.execute(
              sql: """
                INSERT INTO outboxEntry (id, accountId, state, fileName, fileSize, kind, sender,
                  recipients, messageIdHeader, subject, toAddresses, sentDate, queuedAt,
                  attemptCount, attemptStartedAt, lastError, lastErrorAt)
                VALUES (?, ?, ?, ?, 10, 'new', ?, '["friend@example.org"]', ?, 'Hello',
                  '[{"address":"friend@example.org"}]', 1780000000000, 1780000000000, ?, ?, ?, ?)
                """,
              arguments: [
                base + offset, key, state,
                String(repeating: String(index * 2 + offset), count: 32), account.emailAddress,
                failed ? "<same@example.com>" : "<other\(base)@example.com>", failed ? 1 : 0,
                failed ? 1_780_000_000_000 : nil,
                failed ? try Rows.encodeFailure(MailDatabase.answerLost) : nil,
                failed ? 1_780_000_000_000 : nil,
              ])
          }
        }
        return (
          try Self.rows(tables, db),
          try Row.fetchAll(db, sql: "PRAGMA table_info(outboxEntry)").map { $0["name"] as String }
        )
      }
    }

    let store = try MailDatabase.open(at: url)
    let (after, migrations, foreignKeyFailures, integrity, added) = try await store.writer.read {
      db in
      (
        try Self.rows(tables, db, outboxColumns: columns),
        try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"),
        try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count,
        try String.fetchAll(db, sql: "PRAGMA integrity_check"),
        try Row.fetchAll(db, sql: "PRAGMA table_info(outboxEntry)").map { $0["name"] as String }
          .filter { !columns.contains($0) }
      )
    }
    #expect(migrations == ["v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10"])
    #expect(after == before)
    #expect(foreignKeyFailures == 0 && integrity == ["ok"])
    #expect(added == ["sentCopyCheckedAt", "sentCopyFoundAt", "sentCopyMessageId"])
    for account in [first, second] {
      let outbox = try await store.outbox(of: account.id)
      #expect(outbox.map(\.state) == [.mayHaveBeenSent, .queued])
      #expect(outbox.allSatisfy { $0.sentCopyEvidence == nil })
    }

    // A look in the first account's Sent: its own entry only, the queued one left alone.
    let looked = Fixtures.baseDate.addingTimeInterval(86_400)
    let changed = try await store.recordSentCopyLook(
      of: first.id, in: MailboxID(rawValue: 10), syncStartedAt: looked)
    #expect(changed == [OutboxEntryID(rawValue: 10)])
    let found = try await store.outbox(of: first.id)
    #expect(
      found.map(\.sentCopyEvidence) == [
        .found(foundAt: looked, message: MessageID(rawValue: 110)), nil,
      ])
    #expect(try await store.outbox(of: second.id).allSatisfy { $0.sentCopyEvidence == nil })
    // The copy's row goes: the finding stays, without the row.
    try await store.removeMessages(uids: [1], in: MailboxID(rawValue: 10))
    #expect(
      try await store.outbox(of: first.id).first?.sentCopyEvidence
        == .found(foundAt: looked, message: nil))
  }

  /// Every row of the tables, as text, in a stable order; `outboxEntry` with `outboxColumns`
  /// only, when given.
  private static func rows(_ tables: [String], _ db: Database, outboxColumns: [String])
    throws -> [String]
  {
    try tables.flatMap { table in
      let columns = table == "outboxEntry" ? outboxColumns.joined(separator: ", ") : "*"
      return try Row.fetchAll(db, sql: "SELECT \(columns) FROM \(table) ORDER BY 1").map {
        "\(table) \($0)"
      }
    }
  }

  /// Every row of the tables, as text, in a stable order.
  private static func rows(_ tables: [String], _ db: Database) throws -> [String] {
    try tables.flatMap { table in
      try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY 1").map { "\(table) \($0)" }
    }
  }
}
