import Synchronization

/// Runs operations one at a time, in the order they asked to run, even across suspension
/// points.
///
/// An actor alone does not serialise its async methods: while one waits (for a task to stop,
/// for the store), another may run. The engines run every operation that changes which
/// accounts sync, or whether they sync (add, update, remove, start, stop), through one of
/// these, so each takes effect as if it ran alone: the last call wins, and no operation sees
/// another half done.
///
/// Waiting for a turn is not cancellable: an operation that asked to run always runs. Never call
/// ``run(_:)`` from inside an operation of the same queue: it would wait for itself.
package final class LifecycleQueue: Sendable {
  private struct State {
    var busy = false
    var waiting: [CheckedContinuation<Void, Never>] = []
  }

  private let state = Mutex(State())

  package init() {}

  /// The number of operations waiting for their turn (not counting the running one).
  var waitingCount: Int { state.withLock { $0.waiting.count } }

  /// Runs `body` once every operation that asked before it has finished.
  package nonisolated(nonsending) func run<T>(
    _ body: () async throws -> T
  ) async rethrows -> T {
    await acquire()
    defer { release() }
    return try await body()
  }

  private nonisolated(nonsending) func acquire() async {
    let acquired = state.withLock { state -> Bool in
      guard !state.busy else { return false }
      state.busy = true
      return true
    }
    if acquired { return }
    await withCheckedContinuation { continuation in
      let acquiredNow = state.withLock { state -> Bool in
        guard state.busy else {
          state.busy = true
          return true
        }
        state.waiting.append(continuation)
        return false
      }
      if acquiredNow { continuation.resume() }
    }
  }

  private func release() {
    let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
      guard !state.waiting.isEmpty else {
        state.busy = false
        return nil
      }
      // Handed over: the queue stays busy for the next operation.
      return state.waiting.removeFirst()
    }
    next?.resume()
  }
}
