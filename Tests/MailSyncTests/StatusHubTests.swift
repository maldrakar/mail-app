import MailModel
import Testing

@testable import MailSync

@Suite(.timeLimit(.minutes(1)))
struct StatusHubTests {
  /// A subscriber cancelled while a change is published, with the hub's lock held: ending its
  /// stream must not take that lock. It did once, and a thread cancelling a subscriber (the
  /// app's main thread) then waited for the lock while the thread holding it, yielding to that
  /// subscriber, waited for the subscriber's task, which the cancel holds. Here the cancel
  /// runs on the thread that holds the lock (inside the change), so taking the lock again
  /// would not wait at all but stop the process. The subscriber is dropped at a later change.
  @Test func aSubscriberCancelledWhileAChangeIsPublishedIsDroppedLater() async {
    let hub = SyncStatusHub()
    let account = AccountID()
    let updates = hub.subscribe(bufferingPolicy: .unbounded)
    let (received, receiving) = AsyncStream<Void>.makeStream()
    let subscriber = Task {
      for await _ in updates { receiving.yield() }
      receiving.finish()
    }
    var arrivals = received.makeAsyncIterator()
    // The initial status: the subscriber then waits for the next one.
    _ = await arrivals.next()

    hub.update(account) { status in
      subscriber.cancel()
      status.finishedPasses += 1
    }
    await subscriber.value
    #expect(hub.current.accounts[account]?.finishedPasses == 1)

    hub.update(account) { $0.finishedPasses += 1 }
    #expect(hub.subscriberCount == 0)
    hub.remove(account)
    #expect(hub.current.accounts.isEmpty)
  }
}
