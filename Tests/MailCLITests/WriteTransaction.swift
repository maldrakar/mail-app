import Foundation
import GRDB

/// Begins a write transaction on the database `file`, on a thread of its own, as another process
/// would. Returns once the transaction holds the database, with what ends it; `nil` when it
/// could not begin.
func holdWriteTransaction(on file: URL) async -> (@Sendable () -> Void)? {
  let finish = DispatchSemaphore(value: 0)
  let holding = await withCheckedContinuation { (began: CheckedContinuation<Bool, Never>) in
    Thread {
      guard let writer = try? DatabaseQueue(path: file.path) else {
        began.resume(returning: false)
        return
      }
      try? writer.inDatabase { db in
        do {
          try db.execute(sql: "BEGIN IMMEDIATE")
        } catch {
          began.resume(returning: false)
          return
        }
        began.resume(returning: true)
        finish.wait()
        try db.execute(sql: "ROLLBACK")
      }
    }.start()
  }
  guard holding else { return nil }
  return { finish.signal() }
}
