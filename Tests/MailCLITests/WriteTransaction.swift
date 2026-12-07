import Foundation
import GRDB
import Synchronization

/// Write transactions that other connections hold on one database file, as other processes
/// would: each begins at once (``begin(emptyingLog:change:)``), and all end at ``release()``.
/// The connections let a transaction outlast an access (GRDB otherwise ends it at the end of
/// each), so no thread is kept waiting while one is held, and beginning or ending one waits for
/// no other thread: it can be done from a synchronous hook.
final class OtherWrites: Sendable {
  let file: URL
  private let held = Mutex<[DatabaseQueue]>([])

  init(on file: URL) { self.file = file }

  /// Begins a write transaction (`BEGIN IMMEDIATE`) on a connection of its own and returns once
  /// it holds the database; `false` when it could not begin.
  ///
  /// - Parameters:
  ///   - emptyingLog: Whether the write-ahead log is emptied first, as a checkpoint does:
  ///     opening the database then needs the write lock (GRDB writes to an empty log when it
  ///     opens a pool), so a command that opens it meanwhile finds it locked. With a non-empty
  ///     log, opening needs no lock at all. `false` is returned when the checkpoint could not
  ///     finish.
  ///   - change: A statement run inside the transaction.
  @discardableResult
  func begin(emptyingLog: Bool = false, change: String? = nil) -> Bool {
    var configuration = Configuration()
    configuration.allowsUnsafeTransactions = true
    guard let writer = try? DatabaseQueue(path: file.path, configuration: configuration) else {
      return false
    }
    let began = try? writer.inDatabase { db in
      // The first column is 1 when the checkpoint could not finish.
      if emptyingLog, try Int.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)") != 0 {
        return false
      }
      try db.execute(sql: "BEGIN IMMEDIATE")
      if let change { try db.execute(sql: change) }
      return true
    }
    guard began == true else { return false }
    held.withLock { $0.append(writer) }
    return true
  }

  /// Ends the transactions, and returns once they have ended.
  func release() async {
    for writer in held.withLock({ $0 }) {
      try? await writer.writeWithoutTransaction { db in Self.rollBack(db) }
    }
  }

  /// Lets the transactions end, each on its connection's own queue, without waiting for them.
  func releaseWithoutWaiting() {
    for writer in held.withLock({ $0 }) {
      writer.asyncWriteWithoutTransaction { db in Self.rollBack(db) }
    }
  }

  private static func rollBack(_ db: Database) {
    if db.isInsideTransaction { try? db.execute(sql: "ROLLBACK") }
  }
}
