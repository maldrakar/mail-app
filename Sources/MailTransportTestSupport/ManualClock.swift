import MailTransport
import NIOCore
import Synchronization

/// A clock for timeouts that moves only when a test advances it.
public final class ManualClock: Sendable {
  private let base = NIODeadline.now().uptimeNanoseconds
  private let offset = Atomic<Int64>(0)

  /// Creates a clock that stands at the time it was created until it is advanced.
  public init() {}

  /// This clock as the time source of the timeouts.
  public var timeoutClock: TimeoutClock {
    TimeoutClock(now: { [self] in
      NIODeadline.uptimeNanoseconds(base + UInt64(offset.load(ordering: .relaxed)))
    })
  }

  /// Moves the clock forward by `duration`.
  public func advance(by duration: Duration) {
    let (seconds, attoseconds) = duration.components
    offset.add(seconds * 1_000_000_000 + attoseconds / 1_000_000_000, ordering: .relaxed)
  }
}
