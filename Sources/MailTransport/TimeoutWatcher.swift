import NIOCore

/// Fails a wait for the server when it takes too long: the timeout logic a protocol client's
/// last channel handler calls into, shared by the mail protocols (0025).
///
/// The handler that owns a watcher holds at most one ``Watch`` at a time, begun when a wait starts
/// (connecting, a command, a reply) and ended when it is over. A watch has up to two limits:
///
/// - An absolute ``Watch/deadline``: the watch expires at that time on the clock, whatever
///   arrives meanwhile and whether or not reading is paused. A connect deadline, taken with
///   ``TimeoutClock/deadline(after:)`` before the TCP connect, covers the TLS handshake and the
///   server's greeting this way.
/// - An ``Watch/inactivityTimeout``: the watch expires when no activity was seen for that long
///   while a read is outstanding. Activity is the latest of: bytes arriving at the
///   ``ActivityTracker`` (any bytes, also part of an incomplete element), a completed read
///   (``readCompleted()``), the start of the watch (``begin(_:)``), and a read requested after
///   none was outstanding (``readRequested()``). With no read outstanding (none requested yet,
///   or reading paused by back-pressure, see ``readingPaused()``) the inactivity timeout does not
///   run, so time the consumer spends not reading never counts against the server.
///
/// With both limits set, the watch expires at whichever comes first. With neither, it never
/// expires. When it expires, the watcher calls ``onExpiry`` with the watch's ``Watch/error``,
/// once per timer; the watch stays in place, and the owner fails its wait and closes the channel
/// (and calls ``cancelTimer()``).
///
/// Time is read from a ``TimeoutClock``; the timer that wakes the watcher is scheduled on the
/// channel's event loop with a delay measured on that clock, and when it fires the watcher checks
/// the clock again: a test clock that is not advanced never lets a watch expire.
///
/// Not thread-safe: every method must be called on the event loop given to ``attach(to:)``
/// (in practice, from the owning channel handler).
public final class TimeoutWatcher {
  /// What to wait for and how to fail.
  public struct Watch: Sendable {
    /// How long a wait may go without activity while a read is outstanding; `nil` for no limit.
    public var inactivityTimeout: TimeAmount?
    /// When the watch expires regardless of activity; `nil` for no deadline.
    public var deadline: NIODeadline?
    /// What ``TimeoutWatcher/onExpiry`` is called with.
    public var error: any Error

    /// Creates a watch with the given limits; leaving both out makes a watch that never expires.
    public init(
      inactivityTimeout: TimeAmount? = nil, deadline: NIODeadline? = nil, error: any Error
    ) {
      self.inactivityTimeout = inactivityTimeout
      self.deadline = deadline
      self.error = error
    }
  }

  /// Called on the event loop with the watch's error when the watch expires: by its timer, or by
  /// ``check()``.
  public var onExpiry: ((any Error) -> Void)?

  private let activity: ActivityTracker
  private let clock: TimeoutClock
  private var eventLoop: (any EventLoop)?
  private var watch: Watch?
  private var watchStarted: NIODeadline
  /// Since when the watcher waits for bytes (a read is outstanding, or the event loop is about
  /// to ask for one); `nil` while no read is outstanding.
  private var readOutstandingSince: NIODeadline?
  private var timer: Scheduled<Void>?
  /// The time on the clock ``timer`` was scheduled for.
  private var timerDeadline: NIODeadline?

  /// Creates a watcher that starts with `watch` (or none), counts bytes seen by `activity` as
  /// activity and reads the time from `clock`. No read is outstanding yet, and no timer runs
  /// until ``attach(to:)``.
  public init(watch: Watch?, activity: ActivityTracker, clock: TimeoutClock) {
    self.watch = watch
    self.activity = activity
    self.clock = clock
    self.watchStarted = clock.now()
  }

  /// Starts scheduling timers on `eventLoop` (the channel's), and schedules one now if the watch
  /// already has a time to expire. Call when the owning handler is added.
  public func attach(to eventLoop: any EventLoop) {
    self.eventLoop = eventLoop
    armTimer()
  }

  /// Cancels the timer and schedules no more. Call when the owning handler is removed.
  public func detach() {
    cancelTimer()
    eventLoop = nil
  }

  /// Replaces the watch with `watch`, which starts now (the start counts as activity).
  ///
  /// An inactivity timeout runs only while a read is outstanding: begun before the first
  /// ``readRequested()`` (or while reading is paused, ``readingPaused()``), the watch is not
  /// timed for inactivity until the next ``readRequested()``. Its deadline, if any, runs anyway.
  public func begin(_ watch: Watch) {
    self.watch = watch
    watchStarted = clock.now()
    cancelTimer()
    armTimer()
  }

  /// Ends the watch: nothing expires until the next ``begin(_:)``.
  public func end() {
    watch = nil
    cancelTimer()
  }

  /// A read is being requested from the channel. When none was outstanding, the wait for bytes
  /// starts now (reading resumes after back-pressure, or the first read); a read requested while
  /// one is outstanding changes nothing. Call before passing the read on.
  public func readRequested() {
    if readOutstandingSince == nil { readOutstandingSince = clock.now() }
    armTimer()
  }

  /// A read completed (`channelReadComplete`): the silence after its bytes starts now, and a read
  /// counts as outstanding from now on. Call before handing what was read to the consumer, so
  /// the time does not depend on when the consumer acts on it or when the event loop asks for the
  /// next read. Schedules nothing: a running timer finds the later time when it fires.
  public func readCompleted() {
    readOutstandingSince = clock.now()
  }

  /// Back-pressure stopped reading: no read is outstanding until the next ``readRequested()``,
  /// so the inactivity timeout does not run meanwhile. The deadline still does.
  public func readingPaused() {
    readOutstandingSince = nil
  }

  /// Whether a read is outstanding, that is whether the inactivity timeout is running.
  public var isReadOutstanding: Bool { readOutstandingSince != nil }

  /// Checks the watch now instead of when its timer fires, and calls ``onExpiry`` if it has
  /// expired (tests advance their clock, then call this).
  public func check() {
    if let deadline = currentDeadline(), deadline <= clock.now(), let watch {
      onExpiry?(watch.error)
    }
  }

  /// Cancels the scheduled timer without ending the watch; the next ``begin(_:)`` or
  /// ``readRequested()`` schedules one again. The owner calls it once it has failed the wait, or
  /// when the channel has gone inactive.
  public func cancelTimer() {
    timer?.cancel()
    timer = nil
    timerDeadline = nil
  }

  // MARK: Timer

  /// Schedules the timer for the current expiry, unless one is already scheduled for that time
  /// or earlier. One scheduled later is moved earlier: a read requested under a watch with a
  /// deadline brings in an inactivity limit that may come first.
  private func armTimer() {
    guard let deadline = currentDeadline() else { return }
    if timer != nil {
      if let timerDeadline, timerDeadline <= deadline { return }
      cancelTimer()
    }
    schedule(at: deadline)
  }

  /// When the current watch expires if nothing changes, or `nil` when nothing is being timed (no
  /// watch, or no deadline and no read outstanding).
  private func currentDeadline() -> NIODeadline? {
    guard let watch else { return nil }
    var expiry = watch.deadline
    if let timeout = watch.inactivityTimeout, let since = readOutstandingSince {
      let inactivity = max(since, activity.lastRead, watchStarted) + timeout
      expiry = min(expiry ?? inactivity, inactivity)
    }
    return expiry
  }

  /// Schedules a check at `deadline` of the timeout clock. The delay is measured on that clock,
  /// so a test clock that is not advanced never lets a timer expire on its own.
  private func schedule(at deadline: NIODeadline) {
    guard let eventLoop else { return }
    let delay = max(deadline - clock.now(), .milliseconds(1))
    timerDeadline = deadline
    timer = eventLoop.assumeIsolated().scheduleTask(in: delay) {
      self.timerFired()
    }
  }

  private func timerFired() {
    timer = nil
    timerDeadline = nil
    guard let deadline = currentDeadline(), let watch else { return }
    if deadline <= clock.now() {
      onExpiry?(watch.error)
    } else {
      schedule(at: deadline)
    }
  }
}

extension TimeoutClock {
  /// The time `timeout` from now on this clock: a connect deadline, taken before the TCP connect
  /// so that it bounds the connect, the TLS handshake and the greeting together.
  public func deadline(after timeout: Duration) -> NIODeadline {
    now() + TimeAmount(timeout)
  }
}
