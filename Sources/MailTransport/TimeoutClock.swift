import NIOCore

/// The time source of the timeouts. Production uses the system's monotonic clock; tests use a
/// clock they advance by hand, so no timeout depends on how fast a loaded machine runs.
public struct TimeoutClock: Sendable {
  /// The current time on this clock.
  public let now: @Sendable () -> NIODeadline

  /// Creates a clock that reads the time from `now`.
  public init(now: @escaping @Sendable () -> NIODeadline) {
    self.now = now
  }

  /// The system's monotonic clock.
  public static let system = TimeoutClock(now: { .now() })
}
