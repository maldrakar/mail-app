import MailTrace
import Synchronization
import Testing

/// The watchdog driven by a clock that moves only when the test says so and a probe that answers
/// only when the test says so: nothing here waits for real time or reads a real clock.
@Suite(.timeLimit(.minutes(1)))
struct HangWatchdogTests {
  let clock = TestClock()
  let probe = ManualProbe()
  let tracer: WaitingTracer

  init() {
    tracer = WaitingTracer(now: { [clock] in clock.now.offset })
  }

  func makeWatchdog() -> HangWatchdog<TestClock> {
    HangWatchdog(clock: clock, tracer: tracer, probe: { [probe] in await probe.call() })
  }

  @Test func theDefaultThresholdsAreThePlans() {
    let configuration = HangWatchdog<TestClock>.Configuration()

    #expect(configuration.interval == .milliseconds(50))
    #expect(configuration.longWait == .milliseconds(100))
    #expect(configuration.hang == .milliseconds(250))
    #expect(configuration.ongoing == .seconds(1))
  }

  @Test func aQuickAnswerReportsNothingAndTheNextProbeWaitsForTheInterval() async throws {
    let watchdog = makeWatchdog()
    let run = Task { await watchdog.run() }

    await probe.waitForCalls(1)
    clock.advance(by: .milliseconds(20))
    try #require(probe.answer())
    await clock.waitForSleeper(at: .milliseconds(50))
    #expect(probe.calls == 1)
    clock.advance(by: .milliseconds(30))
    await probe.waitForCalls(2)

    #expect(tracer.records.isEmpty)
    #expect(watchdog.summary == .init(longWaits: 0, hangs: 0, longest: .milliseconds(20)))
    run.cancel()
    await run.value
  }

  @Test(arguments: [99, 100, 249, 250, 300])
  func aWaitPastAThresholdIsReportedOnceWithItsLength(milliseconds: Int) async throws {
    let watchdog = makeWatchdog()
    let run = Task { await watchdog.run() }
    let latency = Duration.milliseconds(milliseconds)

    await probe.waitForCalls(1)
    clock.advance(by: latency)
    try #require(probe.answer())
    // The answer took longer than the interval, so the next probe follows at once.
    await probe.waitForCalls(2)
    try #require(probe.answer())
    await clock.waitForSleeper(at: latency + .milliseconds(50))

    let expected = milliseconds >= 100 ? [hang(.hang, milliseconds, at: latency)] : []
    #expect(tracer.records == expected)
    #expect(
      watchdog.summary
        == .init(
          longWaits: milliseconds >= 100 ? 1 : 0, hangs: milliseconds >= 250 ? 1 : 0,
          longest: latency))
    run.cancel()
    await run.value
  }

  @Test func aHangIsReportedWhileItLastsAndWithItsFullLengthWhenItEnds() async throws {
    let watchdog = makeWatchdog()
    let run = Task { await watchdog.run() }

    await probe.waitForCalls(1)
    clock.advance(by: .milliseconds(999))
    await clock.waitForSleeper(at: .seconds(1))
    #expect(tracer.records.isEmpty)
    clock.advance(by: .milliseconds(1))
    await tracer.waitForRecords(1)
    #expect(tracer.records == [hang(.hangOngoing, 1_000, at: .seconds(1))])
    #expect(watchdog.summary == .init())

    // Reported once while it lasts.
    clock.advance(by: .seconds(2))
    try #require(probe.answer())
    await probe.waitForCalls(2)

    #expect(
      tracer.records == [
        hang(.hangOngoing, 1_000, at: .seconds(1)), hang(.hang, 3_000, at: .seconds(3)),
      ])
    #expect(watchdog.summary == .init(longWaits: 1, hangs: 1, longest: .seconds(3)))
    run.cancel()
    await run.value
  }

  @Test func nothingIsReportedAfterTheWatchdogIsStopped() async throws {
    let watchdog = makeWatchdog()
    watchdog.start()

    await probe.waitForCalls(1)
    clock.advance(by: .milliseconds(400))
    // Stopping cancels the waiting probe, which then answers: its 400 ms are reported before
    // `stop()` returns, and nothing after.
    await watchdog.stop()
    let reported = tracer.records
    clock.advance(by: .seconds(2))

    #expect(reported == [hang(.hang, 400, at: .milliseconds(400))])
    #expect(tracer.records == reported)
    #expect(watchdog.summary == .init(longWaits: 1, hangs: 1, longest: .milliseconds(400)))
    #expect(probe.calls == 1)
    #expect(clock.sleeperCount == 0)
  }

  /// The probe under way when the watchdog is stopped is its last: its answer counts by the same
  /// thresholds as any other, before `stop()` returns.
  @Test(arguments: [50, 99, 100, 150, 249, 250, 400])
  func theAnswerInFlightWhenStoppedIsCountedAndReported(milliseconds: Int) async throws {
    let watchdog = makeWatchdog()
    watchdog.start()
    let latency = Duration.milliseconds(milliseconds)

    await probe.waitForCalls(1)
    clock.advance(by: latency)
    await watchdog.stop()

    let expected = milliseconds >= 100 ? [hang(.hang, milliseconds, at: latency)] : []
    #expect(tracer.records == expected)
    #expect(
      watchdog.summary
        == .init(
          longWaits: milliseconds >= 100 ? 1 : 0, hangs: milliseconds >= 250 ? 1 : 0,
          longest: latency))
    #expect(probe.calls == 1)
    #expect(clock.sleeperCount == 0)
  }

  @Test func aLaterAnswerInFlightWhenStoppedIsCountedWithTheOnesBefore() async throws {
    let watchdog = makeWatchdog()
    watchdog.start()

    await probe.waitForCalls(1)
    clock.advance(by: .milliseconds(150))
    try #require(probe.answer())
    await probe.waitForCalls(2)
    clock.advance(by: .milliseconds(300))
    await watchdog.stop()

    #expect(
      tracer.records == [
        hang(.hang, 150, at: .milliseconds(150)), hang(.hang, 300, at: .milliseconds(450)),
      ])
    #expect(watchdog.summary == .init(longWaits: 2, hangs: 1, longest: .milliseconds(300)))
    #expect(probe.calls == 2)
  }

  @Test func anOngoingHangStoppedStillEndsWithTheHangsReport() async throws {
    let watchdog = makeWatchdog()
    watchdog.start()

    await probe.waitForCalls(1)
    clock.advance(by: .seconds(1))
    await tracer.waitForRecords(1)
    #expect(tracer.records == [hang(.hangOngoing, 1_000, at: .seconds(1))])
    clock.advance(by: .milliseconds(500))
    await watchdog.stop()

    #expect(
      tracer.records == [
        hang(.hangOngoing, 1_000, at: .seconds(1)), hang(.hang, 1_500, at: .milliseconds(1_500)),
      ])
    #expect(watchdog.summary == .init(longWaits: 1, hangs: 1, longest: .milliseconds(1_500)))
    #expect(clock.sleeperCount == 0)
  }

  @Test func aRunWhoseTaskIsCancelledReportsTheAnswerInFlight() async throws {
    let watchdog = makeWatchdog()
    let run = Task { await watchdog.run() }

    await probe.waitForCalls(1)
    clock.advance(by: .milliseconds(300))
    run.cancel()
    await run.value

    #expect(tracer.records == [hang(.hang, 300, at: .milliseconds(300))])
    #expect(watchdog.summary == .init(longWaits: 1, hangs: 1, longest: .milliseconds(300)))
    #expect(probe.calls == 1)
  }

  @Test func stoppingBetweenProbesEndsTheLoopAtOnce() async throws {
    let watchdog = makeWatchdog()
    watchdog.start()
    watchdog.start()

    await probe.waitForCalls(1)
    try #require(probe.answer())
    await clock.waitForSleeper(at: .milliseconds(50))
    await watchdog.stop()
    clock.advance(by: .seconds(2))

    #expect(probe.calls == 1)
    #expect(clock.sleeperCount == 0)
    #expect(tracer.records.isEmpty)
    // Stopping again does nothing.
    await watchdog.stop()
  }

  func hang(_ point: TracePoint, _ milliseconds: Int, at time: Duration) -> RecordingTracer.Record {
    RecordingTracer.Record(kind: .event, point: point, id: 0, value: milliseconds, time: time)
  }
}

/// A value that tasks can wait on until it meets a condition. A waiting task that is cancelled
/// goes on, so a test past its time limit fails instead of waiting for ever.
final class Watched<Value: Sendable>: Sendable {
  private struct Waiter {
    let id: UInt64
    let condition: @Sendable (Value) -> Bool
    let continuation: CheckedContinuation<Void, Never>
  }

  private struct State {
    var value: Value
    var waiters: [Waiter] = []
    var nextID: UInt64 = 0
    var cancelled: Set<UInt64> = []
  }

  private let state: Mutex<State>

  init(_ value: Value) {
    state = Mutex(State(value: value))
  }

  var value: Value { state.withLock { $0.value } }

  /// Changes the value, and wakes the waiters whose condition it now meets.
  func update<Result: Sendable>(_ body: (inout Value) -> Result) -> Result {
    let (result, ready) = state.withLock { state in
      let result = body(&state.value)
      let value = state.value
      let ready = state.waiters.filter { $0.condition(value) }.map(\.continuation)
      state.waiters.removeAll { $0.condition(value) }
      return (result, ready)
    }
    for continuation in ready { continuation.resume() }
    return result
  }

  /// Returns once the value meets `condition`, or once the calling task is cancelled.
  func wait(until condition: @escaping @Sendable (Value) -> Bool) async {
    let id = state.withLock { state in
      state.nextID += 1
      return state.nextID
    }
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let ready = state.withLock { state in
          if state.cancelled.remove(id) != nil || condition(state.value) { return true }
          state.waiters.append(Waiter(id: id, condition: condition, continuation: continuation))
          return false
        }
        if ready { continuation.resume() }
      }
    } onCancel: {
      let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
        if let index = state.waiters.firstIndex(where: { $0.id == id }) {
          return state.waiters.remove(at: index).continuation
        }
        state.cancelled.insert(id)
        return nil
      }
      waiter?.resume()
    }
  }
}

private enum SleepOutcome: Sendable {
  case asleep
  case due
  case cancelled
}

/// A clock that moves only when ``advance(by:)`` moves it, waking the sleepers whose deadline has
/// come. Its instants are durations since its start.
final class TestClock: Clock {
  struct Instant: InstantProtocol {
    var offset: Duration

    func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
    func duration(to other: Instant) -> Duration { other.offset - offset }
    static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
  }

  private struct Sleeper {
    var deadline: Duration
    var continuation: CheckedContinuation<Void, any Error>
  }

  private struct State {
    var now: Duration = .zero
    var sleepers: [UInt64: Sleeper] = [:]
    var cancelledBeforeSleeping: Set<UInt64> = []
    var nextID: UInt64 = 0
  }

  private let state = Watched(State())

  var now: Instant { Instant(offset: state.value.now) }
  var minimumResolution: Duration { .zero }

  /// How many tasks are asleep on the clock.
  var sleeperCount: Int { state.value.sleepers.count }

  func sleep(until deadline: Instant, tolerance: Duration?) async throws {
    let id = state.update { state in
      state.nextID += 1
      return state.nextID
    }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, any Error>) in
        let outcome = state.update { state -> SleepOutcome in
          if state.cancelledBeforeSleeping.remove(id) != nil { return .cancelled }
          if deadline.offset <= state.now { return .due }
          state.sleepers[id] = Sleeper(deadline: deadline.offset, continuation: continuation)
          return .asleep
        }
        switch outcome {
        case .asleep: break
        case .due: continuation.resume()
        case .cancelled: continuation.resume(throwing: CancellationError())
        }
      }
    } onCancel: {
      let sleeper = state.update { state -> CheckedContinuation<Void, any Error>? in
        if let sleeper = state.sleepers.removeValue(forKey: id) { return sleeper.continuation }
        state.cancelledBeforeSleeping.insert(id)
        return nil
      }
      sleeper?.resume(throwing: CancellationError())
    }
  }

  /// Moves the clock forward and wakes the sleepers whose deadline has come.
  func advance(by duration: Duration) {
    let woken = state.update { state in
      state.now += duration
      let now = state.now
      let due = state.sleepers.filter { $0.value.deadline <= now }
      for id in due.keys { state.sleepers[id] = nil }
      return due.values.map(\.continuation)
    }
    for continuation in woken { continuation.resume() }
  }

  /// Returns once a task is asleep on the clock until `deadline` (a time since the start).
  func waitForSleeper(at deadline: Duration) async {
    await state.wait { $0.sleepers.values.contains { $0.deadline == deadline } }
  }
}

/// A probe that answers only when ``answer()`` is called, or when its task is cancelled.
final class ManualProbe: Sendable {
  private struct State {
    var calls = 0
    var waiting: [(id: UInt64, continuation: CheckedContinuation<Void, Never>)] = []
    var cancelled: Set<UInt64> = []
    var nextID: UInt64 = 0
  }

  private let state = Watched(State())

  /// How many times the probe has been called.
  var calls: Int { state.value.calls }

  func call() async {
    let id = state.update { state in
      state.nextID += 1
      return state.nextID
    }
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let cancelled = state.update { state in
          state.calls += 1
          if state.cancelled.remove(id) != nil { return true }
          state.waiting.append((id, continuation))
          return false
        }
        if cancelled { continuation.resume() }
      }
    } onCancel: {
      let waiting = state.update { state -> CheckedContinuation<Void, Never>? in
        if let index = state.waiting.firstIndex(where: { $0.id == id }) {
          return state.waiting.remove(at: index).continuation
        }
        state.cancelled.insert(id)
        return nil
      }
      waiting?.resume()
    }
  }

  /// Answers the oldest waiting call; false when no call is waiting.
  func answer() -> Bool {
    let waiting = state.update { state in
      state.waiting.isEmpty ? nil : state.waiting.removeFirst().continuation
    }
    waiting?.resume()
    return waiting != nil
  }

  /// Returns once the probe has been called `count` times and its last call is waiting.
  func waitForCalls(_ count: Int) async {
    await state.wait { $0.calls >= count && !$0.waiting.isEmpty }
  }
}

/// A recording tracer that tests can wait on.
final class WaitingTracer: Tracer {
  private let recording: RecordingTracer
  private let count = Watched(0)

  init(now: @escaping @Sendable () -> Duration) {
    recording = RecordingTracer(now: now)
  }

  var records: [RecordingTracer.Record] { recording.records }

  func begin(_ point: TracePoint, value: Int) -> TraceInterval {
    defer { count.update { $0 += 1 } }
    return recording.begin(point, value: value)
  }

  func end(_ interval: TraceInterval, value: Int) {
    recording.end(interval, value: value)
    count.update { $0 += 1 }
  }

  func event(_ point: TracePoint, value: Int) {
    recording.event(point, value: value)
    count.update { $0 += 1 }
  }

  /// Returns once at least `count` marks have been made.
  func waitForRecords(_ count: Int) async {
    await self.count.wait { $0 >= count }
  }
}
