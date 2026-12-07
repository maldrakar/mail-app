import MailModel
import Synchronization
import Testing

@testable import MailSync

@Suite(.timeLimit(.minutes(1)))
struct StatusHubTests {
  /// A subscriber suspended waiting for the next status, cancelled while a change is published,
  /// with the hub's lock held: ending its stream must not take that lock. It did once, and a
  /// thread cancelling a subscriber (the app's main thread) then waited for the lock while the
  /// thread holding it, yielding to that subscriber, waited for the subscriber's task, which
  /// the cancel holds. Here the cancel runs on the thread that holds the lock (inside the
  /// change), so taking the lock again would not wait at all but stop the process.
  ///
  /// Cancelling a task that waits inside its stream's `next()` ends the stream at once, on the
  /// cancelling thread: the publish that follows, in the same change, finds the stream ended
  /// and drops the subscriber. A task that has not reached that wait yet is different: its
  /// stream ends only when it gets there, so the publish keeps it and buffers the status for
  /// it. Giving up its actor does not mean the subscriber waits there: `AsyncStream`'s
  /// `next()` leaves the caller's actor before it registers the wait, so a test that resumes
  /// on the main actor can run before a main-actor subscriber waits in the stream (it did, now
  /// and then, on Linux). The subscriber therefore runs on an executor the test drives: once
  /// the test has run every job given to it, the subscriber is suspended, and only the stream
  /// can resume it.
  @Test func aSuspendedSubscriberCancelledInsideAChangeIsDroppedByThatChange() async {
    let hub = SyncStatusHub()
    let account = AccountID()
    let updates = hub.subscribe(bufferingPolicy: .unbounded)
    let (received, receiving) = AsyncStream<Void>.makeStream()
    let executor = ManualTaskExecutor()
    let subscriber = Task(executorPreference: executor) {
      for await _ in updates { receiving.yield() }
      receiving.finish()
    }
    // The initial status; the subscriber then waits in the stream for the next one.
    executor.runUntilIdle()
    var arrivals = received.makeAsyncIterator()
    _ = await arrivals.next()
    #expect(hub.subscriberCount == 1)

    hub.update(account) { status in
      subscriber.cancel()
      status.finishedPasses += 1
    }
    #expect(hub.subscriberCount == 0, "dropped by the publish of the change it was cancelled in")
    #expect(hub.current.accounts[account]?.finishedPasses == 1)
    // The subscriber's stream ended: it leaves its loop.
    executor.runUntilIdle()
    await subscriber.value
    // It received nothing after the initial status.
    let after: Void? = await arrivals.next()
    #expect(after == nil)

    hub.remove(account)
    #expect(hub.current.accounts.isEmpty)
  }
}

/// A task executor that runs the jobs given to it only in ``runUntilIdle()``, on the caller's
/// thread. When that returns, every task that prefers this executor is suspended, waiting for
/// something outside it.
private final class ManualTaskExecutor: TaskExecutor {
  private let jobs = Mutex<[UnownedJob]>([])

  func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    jobs.withLock { $0.append(job) }
  }

  /// Runs the jobs given to this executor, including those they give it, until none is left.
  func runUntilIdle() {
    while let job = jobs.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) {
      job.runSynchronously(on: asUnownedTaskExecutor())
    }
  }
}
