import MailTransport
import MailTransportTestSupport
import NIOCore
import NIOEmbedded
import Testing

/// The error a test watch expires with, named so a test can tell watches apart.
private struct Expired: Error, Equatable {
  var name: String
}

/// A watcher on an embedded channel whose only handler is the activity tracker. Time moves only
/// when the test moves it: the manual clock the watcher reads and the embedded event loop that
/// runs its timer advance together, so a timer fires exactly when the clock reaches its time.
private final class Harness {
  let clock: ManualClock
  let channel: EmbeddedChannel
  let watcher: TimeoutWatcher
  /// The errors ``TimeoutWatcher/onExpiry`` was called with, in order.
  private(set) var expired: [String] = []
  /// Seconds since the harness was made, on both clocks.
  private(set) var elapsed: Int64 = 0

  /// Starts with no watch, or with a connect deadline `connectDeadlineIn` seconds away.
  init(connectDeadlineIn seconds: Int64? = nil) {
    let clock = ManualClock()
    self.clock = clock
    let watch = seconds.map {
      TimeoutWatcher.Watch(
        deadline: clock.timeoutClock.deadline(after: .seconds($0)), error: Expired(name: "connect"))
    }
    let tracker = ActivityTracker(statistics: TransportStatistics(), clock: clock.timeoutClock)
    channel = EmbeddedChannel(handler: tracker)
    watcher = TimeoutWatcher(watch: watch, activity: tracker, clock: clock.timeoutClock)
    watcher.onExpiry = { [unowned self] error in
      expired.append((error as? Expired)?.name ?? "\(error)")
    }
    watcher.attach(to: channel.embeddedEventLoop)
  }

  /// A watch that expires after `seconds` without activity.
  func inactivity(_ seconds: Int64, _ name: String) -> TimeoutWatcher.Watch {
    .init(inactivityTimeout: .seconds(seconds), error: Expired(name: name))
  }

  /// The time `seconds` from now on the watcher's clock.
  func deadline(in seconds: Int64) -> NIODeadline {
    clock.timeoutClock.deadline(after: .seconds(seconds))
  }

  /// Advances both clocks by `seconds`, running the timers that come due.
  func advance(by seconds: Int64) {
    clock.advance(by: .seconds(seconds))
    channel.embeddedEventLoop.advanceTime(by: .seconds(seconds))
    elapsed += seconds
  }

  /// Bytes arrive at the tracker, and the read completes.
  func receive() throws {
    try channel.writeInbound(ByteBuffer(string: "+ more\r\n"))
    _ = try channel.readInbound(as: ByteBuffer.self)
    watcher.readCompleted()
  }

  /// Bytes arrive at the tracker, in the middle of a read that has not completed.
  func receivePartial() throws {
    try channel.writeInbound(ByteBuffer(string: "+ mo"))
    _ = try channel.readInbound(as: ByteBuffer.self)
  }

  func finish() throws {
    watcher.detach()
    _ = try channel.finish()
  }
}

@Suite(.timeLimit(.minutes(1))) struct TimeoutWatcherTests {
  @Test func inactivityExpiresAfterSilenceAndNotBefore() throws {
    let harness = Harness()
    harness.watcher.begin(harness.inactivity(30, "silence"))
    harness.watcher.readRequested()
    harness.advance(by: 29)
    harness.watcher.check()
    #expect(harness.expired == [])
    harness.advance(by: 1)
    #expect(harness.expired == ["silence"])
    try harness.finish()
  }

  /// ``TimeoutWatcher/check()`` sees what the timer would, without the event loop moving.
  @Test func checkExpiresAWatchWhoseTimeHasCome() throws {
    let harness = Harness()
    harness.watcher.begin(harness.inactivity(30, "silence"))
    harness.watcher.readRequested()
    harness.clock.advance(by: .seconds(29))
    harness.watcher.check()
    #expect(harness.expired == [])
    harness.clock.advance(by: .seconds(1))
    harness.watcher.check()
    #expect(harness.expired == ["silence"])
    try harness.finish()
  }

  @Test func activityPushesTheInactivityTimeoutOut() throws {
    let harness = Harness()
    harness.watcher.begin(harness.inactivity(30, "silence"))
    harness.watcher.readRequested()
    harness.advance(by: 20)
    try harness.receivePartial()  // bytes of an element not yet complete count too
    harness.advance(by: 20)  // the first timer fires at 30 and finds the silence began at 20
    try harness.receive()
    harness.advance(by: 29)
    #expect(harness.expired == [])
    harness.advance(by: 1)
    #expect(harness.expired == ["silence"])
    #expect(harness.elapsed == 70)
    try harness.finish()
  }

  @Test func theDeadlineExpiresDespiteSteadyActivity() throws {
    let harness = Harness()
    harness.watcher.begin(.init(deadline: harness.deadline(in: 60), error: Expired(name: "late")))
    harness.watcher.readRequested()
    for _ in 0..<5 {
      harness.advance(by: 10)
      try harness.receive()
    }
    harness.advance(by: 9)
    #expect(harness.expired == [])
    harness.advance(by: 1)
    #expect(harness.expired == ["late"])
    try harness.finish()
  }

  /// A watch given at creation runs from ``TimeoutWatcher/attach(to:)``, as a connect deadline
  /// does: no read needs to be outstanding for a deadline.
  @Test func aWatchGivenAtCreationRunsOnceAttached() throws {
    let harness = Harness(connectDeadlineIn: 60)
    harness.advance(by: 59)
    #expect(harness.expired == [])
    harness.advance(by: 1)
    #expect(harness.expired == ["connect"])
    try harness.finish()
  }

  @Test func theDeadlineWinsWhenItIsEarlier() throws {
    let harness = Harness()
    harness.watcher.begin(
      .init(
        inactivityTimeout: .seconds(30), deadline: harness.deadline(in: 60),
        error: Expired(name: "either")))
    harness.watcher.readRequested()
    for _ in 0..<3 {
      harness.advance(by: 20)
      try harness.receive()
    }
    #expect(harness.expired == ["either"])
    #expect(harness.elapsed == 60)
    try harness.finish()
  }

  @Test func theInactivityTimeoutWinsWhenItIsEarlier() throws {
    let harness = Harness()
    harness.watcher.begin(
      .init(
        inactivityTimeout: .seconds(30), deadline: harness.deadline(in: 60),
        error: Expired(name: "either")))
    harness.watcher.readRequested()
    harness.advance(by: 29)
    #expect(harness.expired == [])
    harness.advance(by: 1)
    #expect(harness.expired == ["either"])
    try harness.finish()
  }

  @Test func endingTheWatchStopsIt() throws {
    let harness = Harness()
    harness.watcher.begin(harness.inactivity(30, "silence"))
    harness.watcher.readRequested()
    harness.advance(by: 10)
    harness.watcher.end()
    harness.advance(by: 3_600)
    harness.watcher.check()
    #expect(harness.expired == [])
    try harness.finish()
  }

  /// An idle connection with no read outstanding is not timed: there is nothing to wait for.
  @Test func noReadOutstandingIsNotTimed() throws {
    let harness = Harness()
    harness.watcher.begin(harness.inactivity(30, "silence"))
    #expect(!harness.watcher.isReadOutstanding)
    harness.advance(by: 3_600)
    harness.watcher.check()
    #expect(harness.expired == [])
    try harness.finish()
  }

  /// While back-pressure pauses reading, the inactivity timeout does not run; the silence counts
  /// again from when reading resumes.
  @Test func timePausedByBackPressureDoesNotCount() throws {
    let harness = Harness()
    harness.watcher.begin(harness.inactivity(30, "silence"))
    harness.watcher.readRequested()
    harness.advance(by: 10)
    try harness.receive()
    harness.watcher.readingPaused()
    #expect(!harness.watcher.isReadOutstanding)
    harness.advance(by: 3_600)
    harness.watcher.check()
    #expect(harness.expired == [])
    harness.watcher.readRequested()
    #expect(harness.watcher.isReadOutstanding)
    harness.advance(by: 29)
    #expect(harness.expired == [])
    harness.advance(by: 1)
    #expect(harness.expired == ["silence"])
    try harness.finish()
  }

  /// A completed read is activity even when it brought no bytes the tracker counts (a TLS
  /// record without application data, say): the silence starts again from it.
  @Test func aCompletedReadWithoutBytesCountsAsActivity() throws {
    let harness = Harness()
    harness.watcher.begin(harness.inactivity(30, "silence"))
    harness.watcher.readRequested()
    harness.advance(by: 20)
    harness.watcher.readCompleted()
    harness.advance(by: 29)
    harness.watcher.check()
    #expect(harness.expired == [], "the silence restarted at 20 seconds")
    harness.advance(by: 1)
    #expect(harness.expired == ["silence"])
    #expect(harness.elapsed == 50)
    try harness.finish()
  }

  /// A second request while a read is outstanding does not restart the silence.
  @Test func aRepeatedReadRequestDoesNotPostponeTheTimeout() throws {
    let harness = Harness()
    harness.watcher.begin(harness.inactivity(30, "silence"))
    harness.watcher.readRequested()
    harness.advance(by: 20)
    harness.watcher.readRequested()
    harness.advance(by: 10)
    #expect(harness.expired == ["silence"])
    try harness.finish()
  }

  @Test func theDeadlineRunsWhileReadingIsPaused() throws {
    let harness = Harness()
    harness.watcher.begin(.init(deadline: harness.deadline(in: 60), error: Expired(name: "late")))
    harness.watcher.readRequested()
    try harness.receive()
    harness.watcher.readingPaused()
    harness.advance(by: 60)
    #expect(harness.expired == ["late"])
    try harness.finish()
  }

  /// The second watch starts when it begins, after the first ended, and fails with its own error.
  @Test func aSecondWatchAfterTheFirst() throws {
    let harness = Harness()
    harness.watcher.begin(harness.inactivity(30, "first"))
    harness.watcher.readRequested()
    harness.advance(by: 10)
    harness.watcher.end()
    harness.advance(by: 100)
    harness.watcher.begin(harness.inactivity(30, "second"))
    harness.advance(by: 29)
    #expect(harness.expired == [])
    harness.advance(by: 1)
    #expect(harness.expired == ["second"])
    try harness.finish()
  }

  /// Beginning a watch replaces the running one, its limits and its error.
  @Test func beginningAWatchReplacesTheRunningOne() throws {
    let harness = Harness()
    harness.watcher.begin(.init(deadline: harness.deadline(in: 10), error: Expired(name: "first")))
    harness.watcher.readRequested()
    harness.advance(by: 5)
    harness.watcher.begin(harness.inactivity(30, "second"))
    harness.advance(by: 29)
    #expect(harness.expired == [])
    harness.advance(by: 1)
    #expect(harness.expired == ["second"])
    try harness.finish()
  }

  @Test func detachingStopsTheTimer() throws {
    let harness = Harness()
    harness.watcher.begin(harness.inactivity(30, "silence"))
    harness.watcher.readRequested()
    harness.watcher.detach()
    harness.advance(by: 3_600)
    #expect(harness.expired == [])
    try harness.finish()
  }
}
