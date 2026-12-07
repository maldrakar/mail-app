import MailModel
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
  /// The subscriber is suspended when the change is published, by construction: it and the
  /// test both run on the main actor, so the test resumes after the subscriber handed over the
  /// first status only once the subscriber gave the main actor up, which it does by waiting
  /// for the next status. Cancelling a task suspended there ends its stream at once, on the
  /// cancelling thread: the publish that follows, in the same change, finds the stream ended
  /// and drops the subscriber.
  @MainActor
  @Test func aSuspendedSubscriberCancelledInsideAChangeIsDroppedByThatChange() async {
    let hub = SyncStatusHub()
    let account = AccountID()
    let updates = hub.subscribe(bufferingPolicy: .unbounded)
    let (received, receiving) = AsyncStream<Void>.makeStream()
    let subscriber = Task { @MainActor in
      for await _ in updates { receiving.yield() }
      receiving.finish()
    }
    var arrivals = received.makeAsyncIterator()
    // The initial status; the subscriber now waits for the next one.
    _ = await arrivals.next()
    #expect(hub.subscriberCount == 1)

    hub.update(account) { status in
      subscriber.cancel()
      status.finishedPasses += 1
    }
    #expect(hub.subscriberCount == 0, "dropped by the publish of the change it was cancelled in")
    #expect(hub.current.accounts[account]?.finishedPasses == 1)
    await subscriber.value
    // It received nothing after the initial status.
    let after: Void? = await arrivals.next()
    #expect(after == nil)

    hub.remove(account)
    #expect(hub.current.accounts.isEmpty)
  }
}
