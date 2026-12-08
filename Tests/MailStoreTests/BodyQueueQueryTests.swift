import Foundation
import GRDB
import MailModel
import Testing

@testable import MailStore

/// The background download's queue (`bodyQueue`): the same bodies in the same order as a query
/// that sorts every queued body, read through indexes whose cost does not grow with the number
/// of messages; its order (one mailbox after the other); and the migration that adds the
/// indexes.
@Suite struct BodyQueueQueryTests {
  /// The queue as plainly as SQL can say it: every queued body of the account, sorted by group
  /// (inbox, others, junk, trash and all mail), by mailbox in the order of a pass (role, then
  /// path) and newest first within each mailbox. The reference for the order.
  static func referenceQueue(
    _ db: Database, of account: AccountID, window: BodyWindow,
    excludingMailboxes excludedMailboxes: Set<MailboxID>,
    excludingMessages excludedMessages: Set<MessageID>,
    limit: Int
  ) throws -> [Int64] {
    var arguments: StatementArguments = [
      account.rawValue.uuidString, window.lowerBound, window.sizeLimit, window.nowMillis,
    ]
    var exclusion = ""
    if !excludedMailboxes.isEmpty {
      exclusion =
        "AND message.mailboxId NOT IN (\(Array(repeating: "?", count: excludedMailboxes.count).joined(separator: ", ")))"
      arguments += StatementArguments(excludedMailboxes.map(\.rawValue))
    }
    if !excludedMessages.isEmpty {
      exclusion +=
        " AND message.id NOT IN (\(Array(repeating: "?", count: excludedMessages.count).joined(separator: ", ")))"
      arguments += StatementArguments(excludedMessages.map(\.rawValue))
    }
    arguments += [max(limit, 0)]
    return try Int64.fetchAll(
      db,
      sql: """
        SELECT message.id FROM message JOIN mailbox ON mailbox.id = message.mailboxId
        WHERE mailbox.accountId = ? AND message.bodyState = 'notDownloaded'
          AND message.bodyFailure IS NULL AND message.receivedDate >= ?
          AND (message.size IS NULL OR message.size <= ?)
          AND (message.bodyRetryAfter IS NULL OR message.bodyRetryAfter <= ?)
          AND message.uid IS NOT NULL AND message.isRemoved = 0
          AND mailbox.uidValidity IS NOT NULL \(exclusion)
        ORDER BY CASE WHEN mailbox.path = 'INBOX' OR mailbox.role = 'inbox' THEN 0
            WHEN mailbox.role IN ('junk', 'trash', 'allMail') THEN 2 ELSE 1 END,
          CASE mailbox.role WHEN 'sent' THEN 1 WHEN 'drafts' THEN 2 WHEN 'archive' THEN 3
            WHEN 'flagged' THEN 4 WHEN 'junk' THEN 6 WHEN 'trash' THEN 7 WHEN 'allMail' THEN 8
            ELSE 5 END,
          mailbox.path, message.receivedDate DESC, message.id DESC
        LIMIT ?
        """,
      arguments: arguments)
  }

  /// A deterministic generator (SplitMix64), so a failure can be reproduced.
  struct Generator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return z ^ (z >> 31)
    }
  }

  static let base: Int64 = 1_780_000_000_000

  /// Mailboxes of every group of the order (by path or by role), one never synchronised, and
  /// another account's inbox; `count` messages spread over them with every state the queue
  /// rules look at, and many equal dates (so the identifier decides between them).
  static func fill(_ db: Database, _ account: Account, _ other: Account, count: Int) throws {
    let mailboxes: [(Int64, Account, String, String, Int64?)] = [
      (1, account, "INBOX", "none", 1), (2, account, "Lists", "none", 2),
      (3, account, "Sent", "sent", 3), (4, account, "Archive", "archive", 4),
      (5, account, "Junk", "junk", 5), (6, account, "Trash", "trash", 6),
      (7, account, "All Mail", "allMail", 7), (8, account, "Unsynchronised", "none", nil),
      (9, account, "Incoming", "inbox", 9), (20, other, "INBOX", "inbox", 20),
    ]
    for (id, owner, path, role, validity) in mailboxes {
      try db.execute(
        sql: """
          INSERT INTO mailbox (id, accountId, path, delimiter, role, uidValidity)
          VALUES (?, ?, ?, '/', ?, ?)
          """,
        arguments: [id, owner.id.rawValue.uuidString, path, role, validity])
    }
    var random = Generator(state: 2026)
    for index in 1...count {
      let mailbox = mailboxes[Int.random(in: 0..<mailboxes.count, using: &random)].0
      let hasUID = Int.random(in: 0..<20, using: &random) != 0
      let roll = Int.random(in: 0..<100, using: &random)
      let retryAfter: Int64? =
        switch roll {
        case 0..<10: base + 50_000  // set aside until after "now"
        case 10..<15: base + 10_000  // set aside until before "now"
        case 15..<20: base + 30_000  // set aside until exactly the first two windows' "now"
        default: nil
        }
      try db.execute(
        sql: """
          INSERT INTO message (id, mailboxId, uid, uidValidity, receivedDate, size, bodyState,
            bodyFailure, bodyRetryAfter, bodyRefused, isRemoved)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          """,
        arguments: [
          index, mailbox, hasUID ? index : nil, hasUID ? 1 : nil,
          base + Int64.random(in: 0..<150, using: &random) * 1_000,
          Int.random(in: 0..<10, using: &random) == 0
            ? nil : Int64.random(in: 100...3_000, using: &random),
          Int.random(in: 0..<5, using: &random) == 0 ? "downloaded" : "notDownloaded",
          Int.random(in: 0..<20, using: &random) == 0 ? "permanent" : nil,
          retryAfter, retryAfter == nil ? 0 : Int.random(in: 0...1, using: &random),
          Int.random(in: 0..<20, using: &random) == 0,
        ])
    }
  }

  static let windows = [
    BodyWindow(notBefore: nil, sizeLimit: .max, now: Date(timeIntervalSince1970: 1_780_000_030)),
    BodyWindow(
      notBefore: Date(timeIntervalSince1970: 1_780_000_060), sizeLimit: 2_500,
      now: Date(timeIntervalSince1970: 1_780_000_030)),
    BodyWindow(notBefore: nil, sizeLimit: 2_500, now: Date(timeIntervalSince1970: 1_780_000_100)),
  ]

  /// Compares the queue with the reference for every window, exclusion and limit.
  static func expectSameQueue(
    _ store: MailDatabase, _ account: Account, sourceLocation: SourceLocation = #_sourceLocation
  ) async throws {
    let exclusions: [(Set<MailboxID>, Set<MessageID>)] = [
      ([], []), ([MailboxID(rawValue: 2), MailboxID(rawValue: 9)], []),
      ([], Set((1...400).filter { $0 % 7 == 0 }.map { MessageID(rawValue: Int64($0)) })),
      ([MailboxID(rawValue: 1)], [MessageID(rawValue: 5), MessageID(rawValue: 6)]),
    ]
    for window in windows {
      for (mailboxes, messages) in exclusions {
        for limit in [0, 1, 2, 7, 10_000] {
          let queue = try await store.bodyQueue(
            of: account.id, window: window, excludingMailboxes: mailboxes,
            excludingMessages: messages, limit: limit
          ).map(\.messageID.rawValue)
          let reference = try await store.writer.read { db in
            try referenceQueue(
              db, of: account.id, window: window, excludingMailboxes: mailboxes,
              excludingMessages: messages, limit: limit)
          }
          #expect(
            queue == reference, "window \(window), limit \(limit)", sourceLocation: sourceLocation)
        }
      }
    }
  }

  /// The same bodies in the same order as the reference, for every window, exclusion and
  /// limit; and still after the store changed between two reads (bodies stored, refused,
  /// released by a body of their mailbox, removed): each read sees the store as it is.
  @Test func theQueueKeepsTheOrderAndTheRulesOfTheSortedQuery() async throws {
    let store = try MailDatabase.inMemory()
    let account = Fixtures.account("Personal")
    let other = Fixtures.account("Work")
    try await store.createAccount(account)
    try await store.createAccount(other)
    try await store.writer.write { db in try Self.fill(db, account, other, count: 1_500) }
    let full = try await store.bodyQueue(
      of: account.id, window: Self.windows[0], excludingMailboxes: [], limit: 10_000)
    #expect(full.count > 500)
    #expect(Set(full.map(\.mailboxID.rawValue)) == [1, 2, 3, 4, 5, 6, 7, 9])
    try await Self.expectSameQueue(store, account)

    // The store changes between reads, as the download and on-demand fetches change it.
    let now = Self.windows[0].now
    for target in full.prefix(40) {
      #expect(
        try await store.recordBodyStored(
          target.messageID, size: 10, downloadedAt: now, openedAt: nil))
    }
    var setAside: [BodyTarget] = []
    for target in full.dropFirst(40).prefix(10) {
      if try await !store.recordBodyRefused(target.messageID, setAsideUntil: now + 3_600) {
        setAside.append(target)
      }
    }
    let refused = try #require(setAside.first)
    var queue = try await store.bodyQueue(
      of: account.id, window: Self.windows[0], excludingMailboxes: [], limit: 10_000)
    #expect(!queue.contains(refused))
    try await Self.expectSameQueue(store, account)
    // A body stored in the mailbox of the refused ones releases them at once.
    let next = try #require(full.dropFirst(50).first { $0.mailboxID == refused.mailboxID })
    #expect(
      try await store.recordBodyStored(next.messageID, size: 10, downloadedAt: now, openedAt: nil))
    queue = try await store.bodyQueue(
      of: account.id, window: Self.windows[0], excludingMailboxes: [], limit: 10_000)
    #expect(queue.contains(refused))
    try await Self.expectSameQueue(store, account)
    try await store.writer.write { db in
      try db.execute(sql: "UPDATE message SET isRemoved = 1 WHERE id % 11 = 0")
    }
    try await Self.expectSameQueue(store, account)
  }

  /// Within a group, one mailbox after the other, each newest first, even where the dates of
  /// two mailboxes interleave; the inbox still comes before them, and junk and trash still come
  /// last, even with newer bodies.
  @Test func eachMailboxOfAGroupComesWholeBeforeTheNext() async throws {
    let store = try MailDatabase.inMemory()
    let account = Fixtures.account("Personal")
    try await store.createAccount(account)
    try await store.writer.write { db in
      let mailboxes: [(Int64, String, String)] = [
        (1, "INBOX", "inbox"), (2, "Lists", "none"), (3, "Archive", "archive"),
        (4, "Bills", "none"), (5, "Trash", "trash"), (6, "Junk", "junk"),
      ]
      for (id, path, role) in mailboxes {
        try db.execute(
          sql: """
            INSERT INTO mailbox (id, accountId, path, delimiter, role, uidValidity)
            VALUES (?, ?, ?, '/', ?, 1)
            """,
          arguments: [id, account.id.rawValue.uuidString, path, role])
      }
      // (message, mailbox, seconds after the base date)
      let messages: [(Int64, Int64, Int64)] = [
        (1, 1, 10), (2, 1, 40), (3, 2, 90), (4, 3, 80), (5, 2, 70), (6, 3, 60), (7, 4, 95),
        (8, 5, 100), (9, 6, 50), (10, 5, 20),
      ]
      for (id, mailbox, seconds) in messages {
        try db.execute(
          sql: """
            INSERT INTO message (id, mailboxId, uid, uidValidity, receivedDate, size)
            VALUES (?, ?, ?, 1, ?, 100)
            """,
          arguments: [id, mailbox, id, Self.base + seconds * 1_000])
      }
    }
    let window = BodyWindow(notBefore: nil, sizeLimit: .max, now: Date(timeIntervalSince1970: 0))
    func queue(limit: Int) async throws -> [Int64] {
      try await store.bodyQueue(
        of: account.id, window: window, excludingMailboxes: [], limit: limit
      ).map(\.messageID.rawValue)
    }
    // INBOX; then Archive (a role), Bills and Lists (none, by path); then Junk and Trash.
    let expected: [Int64] = [2, 1, 4, 6, 7, 3, 5, 9, 8, 10]
    #expect(try await queue(limit: 100) == expected)
    for limit in 1...expected.count {
      #expect(try await queue(limit: limit) == Array(expected.prefix(limit)))
    }
  }

  /// A queued body's target says where to fetch it, as before.
  @Test func aQueuedBodysTargetNamesItsMailboxAndUID() async throws {
    let store = try MailDatabase.inMemory()
    let account = Fixtures.account("Personal")
    let other = Fixtures.account("Work")
    try await store.createAccount(account)
    try await store.createAccount(other)
    try await store.writer.write { db in try Self.fill(db, account, other, count: 200) }
    let queue = try await store.bodyQueue(
      of: account.id, window: Self.windows[0], excludingMailboxes: [], limit: 10_000)
    for target in queue {
      let record = try #require(try await store.bodyRecord(of: target.messageID))
      #expect(record.target == target)
    }
  }

  /// The plans: the queue reads each mailbox's queued bodies from `message_body_queue` and scans
  /// no table; releasing a mailbox's refused bodies reads `message_body_refused`.
  @Test func theQueueAndTheReleaseOfRefusedBodiesReadOnlyThroughIndexes() async throws {
    let store = try MailDatabase.inMemory()
    let account = Fixtures.account("Personal")
    let other = Fixtures.account("Work")
    try await store.createAccount(account)
    try await store.createAccount(other)
    try await store.writer.write { db in try Self.fill(db, account, other, count: 300) }
    let query = MailDatabase.bodyQueueQuery(
      of: account.id, window: Self.windows[1], excludingMailboxes: [MailboxID(rawValue: 2)],
      excludingMessages: [MessageID(rawValue: 3)], limit: 1)
    let (queuePlan, releasePlan) = try await store.writer.read { db in
      (
        try Row.fetchAll(
          db, sql: "EXPLAIN QUERY PLAN \(query.sql)", arguments: query.arguments
        ).map { $0["detail"] as String },
        try Row.fetchAll(
          db, sql: "EXPLAIN QUERY PLAN \(MailDatabase.releaseRefusedBodies)", arguments: [1]
        ).map { $0["detail"] as String }
      )
    }
    #expect(queuePlan.contains { $0.contains("USING INDEX message_body_queue (mailboxId=?") })
    #expect(!queuePlan.contains { $0.hasPrefix("SCAN") }, "\(queuePlan)")
    #expect(releasePlan.contains { $0.contains("USING INDEX message_body_refused (mailboxId=?)") })
    #expect(!releasePlan.contains { $0.hasPrefix("SCAN") }, "\(releasePlan)")
  }

  /// A database left by a v9 build, holding queued, stored, refused and failed bodies in two
  /// accounts, is upgraded in place: every row is kept, the two indexes are added, and the queue
  /// is the same as the reference.
  @Test func v10UpgradesAV9DatabaseHoldingBodies() async throws {
    let directory = Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: "mail.sqlite")
    let account = Fixtures.account("Personal")
    let other = Fixtures.account("Work")
    let tables = ["account", "mailbox", "message", "bodyGarbage"]
    let before: [String]
    do {
      let queue = try DatabaseQueue(path: url.path)
      try Schema.migrator.migrate(queue, upTo: "v9")
      before = try await queue.write { db in
        for owner in [account, other] {
          try db.execute(
            sql: """
              INSERT INTO account (id, displayName, emailAddress, providerKind, incomingHost,
                incomingPort, incomingSecurity, incomingUsername, outgoingHost, outgoingPort,
                outgoingSecurity, outgoingUsername, bodyRetentionDays)
              VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
              """,
            arguments: Rows.accountArguments(owner))
        }
        try Self.fill(db, account, other, count: 400)
        return try Self.rows(tables, db)
      }
    }

    let store = try MailDatabase.open(at: url)
    let (after, migrations, indexes, integrity) = try await store.writer.read { db in
      (
        try Self.rows(tables, db),
        try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"),
        try String.fetchAll(
          db,
          sql: """
            SELECT name FROM sqlite_master
            WHERE type = 'index' AND name IN ('message_body_queue', 'message_body_refused')
            ORDER BY name
            """),
        try String.fetchAll(db, sql: "PRAGMA integrity_check")
      )
    }
    #expect(migrations == ["v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10"])
    #expect(after == before)
    #expect(indexes == ["message_body_queue", "message_body_refused"])
    #expect(integrity == ["ok"])
    try await Self.expectSameQueue(store, account)
  }

  /// Every row of the tables, as text, in a stable order.
  private static func rows(_ tables: [String], _ db: Database) throws -> [String] {
    try tables.flatMap { table in
      try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY 1").map { "\(table) \($0)" }
    }
  }
}
