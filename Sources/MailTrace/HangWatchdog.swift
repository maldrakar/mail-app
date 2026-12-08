import Synchronization

/// Notices when the main thread stops answering, and reports it through a ``Tracer``.
///
/// The watchdog measures how long its `probe` takes to answer; by default the probe is
/// `await MainActor.run {}`, which waits behind whatever the main thread is doing (layout, a long
/// main-actor job): the responsiveness a user feels. Its loop:
///
/// 1. Note the time and call the probe.
/// 2. While the probe has not answered: when it has been waiting for
///    ``Configuration/ongoing`` (1 s), report a ``TracePoint/hangOngoing`` event once, so that a
///    run can fail while the hang still lasts.
/// 3. When the probe answers, its latency is the time from step 1 to the answer. A latency of
///    ``Configuration/longWait`` (100 ms) or more is reported as a ``TracePoint/hang`` event with
///    its full length in milliseconds, and counted in ``summary``; one of ``Configuration/hang``
///    (250 ms) or more is also counted as a hang.
/// 4. Sleep until ``Configuration/interval`` (50 ms) after step 1 (not at all when the answer took
///    longer), then go to 1.
///
/// Every time comes from the clock it is given: production uses `SuspendingClock`, so a Mac asleep
/// is not a hang; tests use a clock that moves only when told to. Nothing leaves the process but
/// the tracer's marks.
///
/// Runs for as long as ``run()``'s task is not cancelled, or between ``start()`` and ``stop()``.
/// The probe under way when it is cancelled is the last one: its answer is counted and reported
/// like any other (a hang that ends the run is the one that matters most), and no probe follows.
/// A probe that does not return when its task is cancelled (the default does not) keeps the loop,
/// and the ``stop()`` that ends it, waiting until it answers; ``stop()`` is called from one place
/// at a time.
public final class HangWatchdog<C: Clock>: Sendable where C.Duration == Duration {
  /// The watchdog's thresholds.
  public struct Configuration: Hashable, Sendable {
    /// The shortest time from one probe to the next.
    public var interval: Duration
    /// A latency of this or more is a long wait, reported as a ``TracePoint/hang`` event.
    public var longWait: Duration
    /// A latency of this or more is a hang.
    public var hang: Duration
    /// A probe still waiting after this long is reported as a ``TracePoint/hangOngoing`` event.
    public var ongoing: Duration

    /// Creates thresholds; the defaults are the plan's (50 ms, 100 ms, 250 ms, 1 s).
    public init(
      interval: Duration = .milliseconds(50), longWait: Duration = .milliseconds(100),
      hang: Duration = .milliseconds(250), ongoing: Duration = .seconds(1)
    ) {
      self.interval = interval
      self.longWait = longWait
      self.hang = hang
      self.ongoing = ongoing
    }
  }

  /// What the watchdog has seen so far: the probes that answered, the last one included (the one
  /// under way when the watchdog was stopped, counted once it answered).
  public struct Summary: Hashable, Sendable {
    /// Answers that took ``Configuration/longWait`` or more, hangs included.
    public var longWaits: Int
    /// Answers that took ``Configuration/hang`` or more.
    public var hangs: Int
    /// The longest time an answer took.
    public var longest: Duration

    public init(longWaits: Int = 0, hangs: Int = 0, longest: Duration = .zero) {
      self.longWaits = longWaits
      self.hangs = hangs
      self.longest = longest
    }
  }

  private struct State {
    var summary = Summary()
    var task: Task<Void, Never>?
  }

  private let clock: C
  private let tracer: any Tracer
  private let configuration: Configuration
  private let probe: @Sendable () async -> Void
  private let state = Mutex(State())

  /// Creates a watchdog that times `probe` on `clock` and reports to `tracer`. It does nothing
  /// until ``run()`` or ``start()``.
  public init(
    clock: C, tracer: any Tracer, configuration: Configuration = Configuration(),
    probe: @escaping @Sendable () async -> Void = { await MainActor.run {} }
  ) {
    self.clock = clock
    self.tracer = tracer
    self.configuration = configuration
    self.probe = probe
  }

  /// What the watchdog has seen so far.
  public var summary: Summary {
    state.withLock { $0.summary }
  }

  /// Watches until the calling task is cancelled, and returns once the probe under way then has
  /// answered and its answer is reported. Run one at a time.
  public func run() async {
    while !Task.isCancelled {
      let start = clock.now
      let answer = await withTaskGroup(of: Void.self, returning: C.Instant.self) { group in
        group.addTask { await self.reportOngoing(since: start) }
        await probe()
        let answer = clock.now
        group.cancelAll()
        return answer
      }
      // Reported even when the task was cancelled meanwhile: the wait was real.
      answered(after: start.duration(to: answer))
      guard !Task.isCancelled else { return }
      do {
        try await clock.sleep(until: start.advanced(by: configuration.interval), tolerance: nil)
      } catch {
        return
      }
    }
  }

  /// Starts watching in a task of its own, unless it already is.
  public func start() {
    state.withLock { state in
      guard state.task == nil else { return }
      state.task = Task { await self.run() }
    }
  }

  /// Stops watching, and returns once the loop that ``start()`` started has ended (at once if it
  /// was not started): once the probe under way, if any, has answered and its answer is counted
  /// and reported. Nothing is reported after it returns, and no probe starts.
  ///
  /// Call it from one place at a time: that guarantee holds for the call that ends the loop. A
  /// second call made while the first still waits finds no loop and returns at once, possibly
  /// before the answer under way has been reported.
  public func stop() async {
    let task = state.withLock { state in
      defer { state.task = nil }
      return state.task
    }
    task?.cancel()
    await task?.value
  }

  /// Reports the probe begun at `start` as an ongoing hang once it has waited for
  /// ``Configuration/ongoing``, unless it answers (and this task is cancelled) before.
  private func reportOngoing(since start: C.Instant) async {
    do {
      try await clock.sleep(until: start.advanced(by: configuration.ongoing), tolerance: nil)
    } catch {
      return
    }
    guard !Task.isCancelled else { return }
    tracer.event(.hangOngoing, value: Self.milliseconds(start.duration(to: clock.now)))
  }

  private func answered(after latency: Duration) {
    state.withLock { state in
      if latency >= configuration.longWait { state.summary.longWaits += 1 }
      if latency >= configuration.hang { state.summary.hangs += 1 }
      state.summary.longest = max(state.summary.longest, latency)
    }
    if latency >= configuration.longWait {
      tracer.event(.hang, value: Self.milliseconds(latency))
    }
  }

  /// `duration` in whole milliseconds, rounded down.
  static func milliseconds(_ duration: Duration) -> Int {
    let (seconds, attoseconds) = duration.components
    return Int(seconds) * 1_000 + Int(attoseconds / 1_000_000_000_000_000)
  }
}

extension HangWatchdog where C == SuspendingClock {
  /// Creates a watchdog on the suspending clock, so that time the Mac sleeps is not a hang.
  public convenience init(
    tracer: any Tracer, configuration: Configuration = Configuration(),
    probe: @escaping @Sendable () async -> Void = { await MainActor.run {} }
  ) {
    self.init(clock: SuspendingClock(), tracer: tracer, configuration: configuration, probe: probe)
  }
}
