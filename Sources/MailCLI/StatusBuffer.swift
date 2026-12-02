import MailSync
import Synchronization

/// Status updates on their way from the sync engine to a reporter that may write more slowly
/// than they come (standard output a pipe nobody reads, say).
///
/// An update that only moves counts (headers stored, bodies downloaded, mailboxes done)
/// replaces the last update not yet read, so the buffer does not grow with them: the newest
/// counts win. Every other change is kept, in order: a pass or a body download that starts or
/// ends, a mailbox that starts, is synced or fails, a new problem, a new schedule.
final class StatusBuffer: Sendable {
  private struct Entry {
    var status: SyncStatus
    var milestones: SyncStatus
  }

  private struct State {
    var pending: [Entry] = []
    var waiter: CheckedContinuation<SyncStatus?, Never>?
    var ended = false
  }

  private let state = Mutex(State())

  /// Adds an update.
  func push(_ status: SyncStatus) {
    let milestones = Self.milestones(status)
    let waiter = state.withLock { state -> CheckedContinuation<SyncStatus?, Never>? in
      guard !state.ended else { return nil }
      if let waiter = state.waiter {
        state.waiter = nil
        return waiter
      }
      if let last = state.pending.last, last.milestones == milestones {
        state.pending[state.pending.count - 1] = Entry(status: status, milestones: milestones)
      } else {
        state.pending.append(Entry(status: status, milestones: milestones))
      }
      return nil
    }
    waiter?.resume(returning: status)
  }

  /// No more updates: ``next()`` returns `nil` once the buffer is read.
  func end() {
    let waiter = state.withLock { state -> CheckedContinuation<SyncStatus?, Never>? in
      state.ended = true
      defer { state.waiter = nil }
      return state.waiter
    }
    waiter?.resume(returning: nil)
  }

  /// The updates waiting to be read. For tests.
  var count: Int { state.withLock { $0.pending.count } }

  /// The next update, waiting for one; `nil` after ``end()`` or when the calling task is
  /// cancelled (which ends the buffer).
  func next() async -> SyncStatus? {
    await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<SyncStatus?, Never>) in
        let ready = state.withLock { state -> SyncStatus?? in
          if !state.pending.isEmpty { return .some(state.pending.removeFirst().status) }
          if state.ended { return .some(nil) }
          state.waiter = continuation
          return nil
        }
        if let ready { continuation.resume(returning: ready) }
      }
    } onCancel: {
      end()
    }
  }

  /// `status` without its counts: two updates with the same milestones differ only in how far
  /// something has come.
  static func milestones(_ status: SyncStatus) -> SyncStatus {
    var copy = status
    for (id, var account) in copy.accounts {
      if case .syncing = account.activity { account.activity = .syncing(completed: 0, total: 0) }
      for index in account.mailboxes.indices {
        if case .syncing = account.mailboxes[index].activity {
          account.mailboxes[index].activity = .syncing(stored: 0, total: 0)
        }
      }
      account.bodies.queuedCount = 0
      account.bodies.queuedBytes = 0
      account.bodies.downloadedCount = 0
      account.bodies.downloadedBytes = 0
      account.bodies.skippedLargeCount = 0
      account.bodies.failedCount = 0
      copy.accounts[id] = account
    }
    return copy
  }
}
