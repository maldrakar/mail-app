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
    #expect(applied == ["v1"])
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
    #expect(after.migrations == ["v1"])
    #expect(try await reopened.accounts() == [account])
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
