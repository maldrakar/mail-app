import Foundation
import GRDB
import MailModel
import Testing

@testable import MailStore

/// Writers of two processes on one database file take turns: a write that meets another
/// connection's write transaction waits for it (SQLite's busy timeout) and fails, recognisably,
/// only when it waits longer than the timeout. The timeouts here are milliseconds, or long
/// enough never to run out; no test sleeps.
@Suite(.timeLimit(.minutes(1)))
struct BusyTimeoutTests {
  @Test func aWriteWaitsForAnotherConnectionsWriteAndThenSucceeds() async throws {
    let directory = Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "mail.sqlite")
    let store = try MailDatabase.open(at: url, busyTimeout: 60)
    let probe = try MailDatabase.open(at: url, busyTimeout: 0.01)

    let holder = try await WriteHolder(url)
    // The lock is real: a writer that does not wait gives up.
    await #expect {
      try await probe.createAccount(Fixtures.account("Probe"))
    } throws: { MailDatabase.isBusy($0) }
    // The other write ends only once this one has begun its transaction: the holder's thread
    // is woken when the store's writer starts `BEGIN IMMEDIATE`, so the write meets the lock
    // and waits for it inside SQLite.
    try await store.writer.writeWithoutTransaction { db in
      db.trace { event in
        if "\(event)".hasPrefix("BEGIN IMMEDIATE") { holder.releaseWithoutWaiting() }
      }
    }
    let account = Fixtures.account()
    try await store.createAccount(account)
    await holder.release()
    #expect(try await store.accounts() == [account])
  }

  @Test func aWriteThatWaitsTooLongFailsWithABusyError() async throws {
    let directory = Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "mail.sqlite")
    let store = try MailDatabase.open(at: url, busyTimeout: 0.02)

    let holder = try await WriteHolder(url)
    var failure: (any Error)?
    do {
      try await store.createAccount(Fixtures.account())
    } catch {
      failure = error
    }
    let error = try #require(failure)
    #expect(MailDatabase.isBusy(error))
    #expect(MailDatabase.isStoreFailure(error))
    await holder.release()

    // Nothing was written; the next write goes through.
    #expect(try await store.accounts().isEmpty)
    try await store.createAccount(Fixtures.account())
    #expect(try await store.accounts().count == 1)
    // Other failures are not "busy".
    #expect(!MailDatabase.isBusy(MailStoreError.accountNotFound(Fixtures.account().id)))
    #expect(MailDatabase.isStoreFailure(MailStoreError.accountNotFound(Fixtures.account().id)))
    #expect(!MailDatabase.isBusy(CancellationError()))
    #expect(!MailDatabase.isStoreFailure(CancellationError()))
  }

  @Test func openingWaitsTheSameWay() async throws {
    let directory = Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "mail.sqlite")
    _ = try MailDatabase.open(at: url)

    let holder = try await WriteHolder(url)
    // Opening brings the schema up to date, which takes the write lock for a moment.
    #expect {
      _ = try MailDatabase.open(at: url, busyTimeout: 0.02)
    } throws: { MailDatabase.isBusy($0) }
    let opening = Task { try MailDatabase.open(at: url, busyTimeout: 60) }
    await holder.release()
    let store = try await opening.value
    #expect(try await store.accounts().isEmpty)
  }
}

/// Another connection (as another process would hold it) inside a write transaction until
/// ``release()``. The connection lets a transaction outlast an access (GRDB otherwise ends it at
/// the end of each), so no thread is kept waiting while it is held.
private final class WriteHolder: Sendable {
  private let queue: DatabaseQueue

  init(_ url: URL) async throws {
    var configuration = Configuration()
    configuration.allowsUnsafeTransactions = true
    queue = try DatabaseQueue(path: url.path(percentEncoded: false), configuration: configuration)
    try await queue.writeWithoutTransaction { db in
      // An empty write-ahead log, as after a checkpoint: opening the database then needs the
      // write lock too (GRDB writes to an empty log when it opens a pool).
      _ = try Int.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)")
      try db.execute(sql: "BEGIN IMMEDIATE")
    }
  }

  /// Ends the other connection's transaction, and returns once it has ended.
  func release() async {
    try? await queue.writeWithoutTransaction { db in Self.rollBack(db) }
  }

  /// Lets the other connection end its transaction on its own queue, without waiting for it.
  func releaseWithoutWaiting() {
    queue.asyncWriteWithoutTransaction { db in Self.rollBack(db) }
  }

  private static func rollBack(_ db: Database) {
    if db.isInsideTransaction { try? db.execute(sql: "ROLLBACK") }
  }
}
