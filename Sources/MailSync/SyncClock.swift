import Foundation
import Synchronization

/// The time source of the sync engine: what time it is, and waiting until a given time.
///
/// Injectable so that tests drive retries and periodic syncs with ``ManualSyncClock`` instead
/// of waiting for real time to pass. Times are wall-clock dates because they are shown to the
/// user ("retrying at 10:42", "last synced at 10:37").
public protocol SyncClock: Sendable {
  /// The current time.
  var now: Date { get }

  /// Returns at `deadline` or later; at once when it has passed.
  ///
  /// - Throws: `CancellationError` when the calling task is cancelled while waiting.
  func sleep(until deadline: Date) async throws
}

/// The real clock.
public struct SystemSyncClock: SyncClock {
  /// Creates the real clock.
  public init() {}

  public var now: Date { Date() }

  public func sleep(until deadline: Date) async throws {
    let interval = deadline.timeIntervalSinceNow
    if interval > 0 {
      try await Task.sleep(for: .milliseconds(Int64((interval * 1_000).rounded(.up))))
    } else {
      try Task.checkCancellation()
    }
  }
}

/// A clock that moves only when told to, for tests: time stands still until ``advance(by:)``
/// or ``advance(to:)``, which wake every sleeper whose deadline has come.
///
/// ``waitForSleepers(_:)`` returns once a given number of tasks are asleep on the clock, so a
/// test can tell that the engine is waiting (to retry, or for its next periodic sync) without
/// waiting for real time.
public final class ManualSyncClock: SyncClock {
  private struct Sleeper {
    var deadline: Date
    var continuation: CheckedContinuation<Void, any Error>
  }

  private struct State {
    var now: Date
    var sleepers: [UInt64: Sleeper] = [:]
    var cancelledBeforeSleeping: Set<UInt64> = []
    var nextID: UInt64 = 0
    var waiters: [(id: UInt64, count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    /// Waiters cancelled before they waited, or after they were woken.
    var cancelledWaiters: Set<UInt64> = []

    /// Removes and returns the waiters that `sleepers.count` satisfies.
    mutating func readyWaiters() -> [CheckedContinuation<Void, Never>] {
      let count = sleepers.count
      let ready = waiters.filter { $0.count <= count }.map(\.continuation)
      waiters.removeAll { $0.count <= count }
      return ready
    }
  }

  private let state: Mutex<State>

  /// Creates a clock that shows `now`.
  public init(now: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
    state = Mutex(State(now: now))
  }

  public var now: Date { state.withLock { $0.now } }

  /// The deadlines of the tasks asleep on the clock, earliest first.
  public var sleeperDeadlines: [Date] {
    state.withLock { $0.sleepers.values.map(\.deadline).sorted() }
  }

  public func sleep(until deadline: Date) async throws {
    let id = state.withLock { state in
      state.nextID += 1
      return state.nextID
    }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, any Error>) in
        enum Outcome {
          case sleeping([CheckedContinuation<Void, Never>])
          case done
          case cancelled
        }
        let outcome = state.withLock { state -> Outcome in
          if state.cancelledBeforeSleeping.remove(id) != nil { return .cancelled }
          if deadline <= state.now { return .done }
          state.sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
          return .sleeping(state.readyWaiters())
        }
        switch outcome {
        case .sleeping(let ready): for waiter in ready { waiter.resume() }
        case .done: continuation.resume()
        case .cancelled: continuation.resume(throwing: CancellationError())
        }
      }
    } onCancel: {
      let sleeper = state.withLock { state -> Sleeper? in
        if let sleeper = state.sleepers.removeValue(forKey: id) { return sleeper }
        state.cancelledBeforeSleeping.insert(id)
        return nil
      }
      sleeper?.continuation.resume(throwing: CancellationError())
    }
  }

  /// Moves the clock forward by `duration` and wakes the sleepers whose deadline has come.
  public func advance(by duration: Duration) {
    advance(to: now.addingTimeInterval(duration.timeInterval))
  }

  /// Moves the clock to `date` (never backwards) and wakes the sleepers whose deadline has
  /// come.
  public func advance(to date: Date) {
    let woken = state.withLock { state -> [Sleeper] in
      state.now = max(state.now, date)
      let due = state.sleepers.filter { $0.value.deadline <= state.now }
      for id in due.keys { state.sleepers[id] = nil }
      return Array(due.values)
    }
    for sleeper in woken { sleeper.continuation.resume() }
  }

  /// Returns once at least `count` tasks are asleep on the clock at the same time, or once the
  /// calling task is cancelled: a test past its time limit then goes on (and fails) instead of
  /// waiting for ever.
  public func waitForSleepers(_ count: Int = 1) async {
    let id = state.withLock { state in
      state.nextID += 1
      return state.nextID
    }
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let ready = state.withLock { state -> Bool in
          if state.sleepers.count >= count || state.cancelledWaiters.remove(id) != nil {
            return true
          }
          state.waiters.append((id, count, continuation))
          return false
        }
        if ready { continuation.resume() }
      }
    } onCancel: {
      let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
        if let index = state.waiters.firstIndex(where: { $0.id == id }) {
          return state.waiters.remove(at: index).continuation
        }
        state.cancelledWaiters.insert(id)
        return nil
      }
      waiter?.resume()
    }
  }
}

extension Duration {
  /// The duration in seconds, as a `TimeInterval`.
  package var timeInterval: TimeInterval {
    let (seconds, attoseconds) = components
    return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
  }
}
