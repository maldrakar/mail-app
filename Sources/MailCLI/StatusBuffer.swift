import Foundation
import MailModel
import MailSync
import Synchronization

/// Status updates on their way from the sync engine to a reporter that may write more slowly
/// than they come (standard output a pipe nobody reads, say).
///
/// The buffer keeps, for each account, the states not yet read, one per milestone of the
/// account: a pass that starts or ends (or fails, or waits to be retried), a body download
/// that starts or ends, a new storage problem, a new schedule. A later state with the same
/// milestones replaces the last one kept: counts (headers stored, bodies downloaded,
/// mailboxes done) and the mailboxes' own states coalesce, the newest winning. A mailbox's
/// state at the end of each pass is still read, because the end of a pass is a milestone and
/// a mailbox keeps the state its pass left it in until the next pass. At most
/// ``milestonesPerAccount`` states wait per account; beyond that the newest replaces the last
/// one kept. So what it holds is bounded by that number times the account's mailboxes,
/// however slow the reader and however many passes go by.
///
/// ``next()`` hands the states out as a whole ``SyncStatus``: the last one handed out, with
/// the account whose waiting state is oldest moved on to it.
final class StatusBuffer: Sendable {
  /// At most this many states of one account wait to be read.
  static let milestonesPerAccount = 16

  /// One account's state waiting to be read; `nil` when the account went away.
  private struct Waiting {
    var state: AccountSyncStatus?
    var milestones: Milestones?
    /// Orders the waiting states of different accounts.
    var sequence: UInt64
  }

  private struct State {
    /// What was last handed out.
    var delivered = SyncStatus()
    /// The waiting states of each account, oldest first.
    var waiting: [AccountID: [Waiting]] = [:]
    var nextSequence: UInt64 = 0
    var waiter: CheckedContinuation<SyncStatus?, Never>?
    var ended = false

    /// The newest state known of `account`, read or not.
    func newest(_ account: AccountID) -> AccountSyncStatus? {
      if let last = waiting[account]?.last { return last.state }
      return delivered.accounts[account]
    }

    mutating func add(_ account: AccountID, _ state: AccountSyncStatus?) {
      let milestones = state.map(Milestones.init)
      var queue = waiting[account] ?? []
      if let last = queue.last,
        last.milestones == milestones || queue.count >= StatusBuffer.milestonesPerAccount
      {
        queue[queue.count - 1].state = state
        queue[queue.count - 1].milestones = milestones
      } else {
        nextSequence += 1
        queue.append(Waiting(state: state, milestones: milestones, sequence: nextSequence))
      }
      waiting[account] = queue
    }

    /// Moves the account whose waiting state is oldest on to it, and returns what that makes.
    mutating func takeOldest() -> SyncStatus? {
      var oldest: (account: AccountID, sequence: UInt64)?
      for (account, queue) in waiting {
        guard let first = queue.first else { continue }
        if oldest.map({ first.sequence < $0.sequence }) ?? true {
          oldest = (account, first.sequence)
        }
      }
      guard let account = oldest?.account, var queue = waiting[account] else { return nil }
      let taken = queue.removeFirst()
      waiting[account] = queue.isEmpty ? nil : queue
      delivered.accounts[account] = taken.state
      return delivered
    }
  }

  private let state = Mutex(State())

  /// Adds an update.
  func push(_ status: SyncStatus) {
    let ready = state.withLock { state -> (CheckedContinuation<SyncStatus?, Never>, SyncStatus)? in
      guard !state.ended else { return nil }
      // An account that did not change shares its mailbox list with the state kept, so
      // comparing it costs next to nothing.
      for (account, current) in status.accounts where state.newest(account) != current {
        state.add(account, current)
      }
      let gone =
        state.delivered.accounts.keys.filter { status.accounts[$0] == nil }
        + state.waiting.keys.filter { status.accounts[$0] == nil }
      for account in Set(gone) where state.newest(account) != nil { state.add(account, nil) }
      guard let waiter = state.waiter, let next = state.takeOldest() else { return nil }
      state.waiter = nil
      return (waiter, next)
    }
    if let (waiter, next) = ready { waiter.resume(returning: next) }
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

  /// Ends the buffer and drops what waits in it.
  private func cancel() {
    let waiter = state.withLock { state -> CheckedContinuation<SyncStatus?, Never>? in
      state.ended = true
      state.waiting = [:]
      defer { state.waiter = nil }
      return state.waiter
    }
    waiter?.resume(returning: nil)
  }

  /// The states waiting to be read. For tests.
  var count: Int { state.withLock { $0.waiting.values.reduce(0) { $0 + $1.count } } }

  /// The mailbox states held, waiting or last handed out. For tests.
  var heldMailboxes: Int {
    state.withLock { state in
      let waiting = state.waiting.values.joined().reduce(0) {
        $0 + ($1.state?.mailboxes.count ?? 0)
      }
      return waiting + state.delivered.accounts.values.reduce(0) { $0 + $1.mailboxes.count }
    }
  }

  /// The next update, waiting for one; `nil` after ``end()`` once the buffer is read, or as
  /// soon as the calling task is cancelled (which ends the buffer and drops what waits in it).
  func next() async -> SyncStatus? {
    guard !Task.isCancelled else {
      cancel()
      return nil
    }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<SyncStatus?, Never>) in
        let ready = state.withLock { state -> SyncStatus?? in
          if let next = state.takeOldest() { return .some(next) }
          if state.ended { return .some(nil) }
          state.waiter = continuation
          return nil
        }
        if let ready { continuation.resume(returning: ready) }
      }
    } onCancel: {
      cancel()
    }
  }

  /// What sets one state of an account apart from the next as a milestone: everything but
  /// the counts and the mailboxes.
  private struct Milestones: Equatable {
    var activity: AccountSyncStatus.Activity
    var lastSuccessfulSync: Date?
    var nextSync: Date?
    var finishedPasses: Int
    var isDownloading: Bool
    var completedBodyRuns: Int
    var storageIssue: BodyFetchError?

    init(_ status: AccountSyncStatus) {
      activity = status.activity
      if case .syncing = activity { activity = .syncing(completed: 0, total: 0) }
      lastSuccessfulSync = status.lastSuccessfulSync
      nextSync = status.nextSync
      finishedPasses = status.finishedPasses
      isDownloading = status.bodies.isDownloading
      completedBodyRuns = status.bodies.completedRuns
      storageIssue = status.bodies.storageIssue
    }
  }
}
