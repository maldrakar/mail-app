/// Marks the moments and spans that measurements and Instruments look at: a store opening, a page
/// of the message list loading, a message being read, a sync pass.
///
/// Injected where it is used, like a clock, never a global: parallel tests would see each other's
/// marks. Code that is given no tracer uses ``NoTracer``. The Apple implementation
/// (`SignpostTracer`, in `MailTraceSignpost`) turns marks into signposts; ``RecordingTracer``
/// keeps them in memory for tests and measurement runs.
///
/// The only payload of a mark is one integer (a count, a size, a page index; see ``TracePoint``
/// for each point's meaning). No string ever reaches a mark, so no subject, address or account
/// name can end up in a trace. Marks are per page, update, message or pass, never per row: no
/// mark belongs inside a loop over rows.
public protocol Tracer: Sendable {
  /// Begins an interval at `point` and returns what ends it. The interval may end on another
  /// task or actor than the one that began it.
  func begin(_ point: TracePoint, value: Int) -> TraceInterval

  /// Ends `interval`, which ``begin(_:value:)`` of this tracer returned.
  func end(_ interval: TraceInterval, value: Int)

  /// Marks a single moment at `point`.
  func event(_ point: TracePoint, value: Int)
}

extension Tracer {
  /// Begins an interval at `point` with the value 0.
  public func begin(_ point: TracePoint) -> TraceInterval {
    begin(point, value: 0)
  }

  /// Ends `interval` with the value 0.
  public func end(_ interval: TraceInterval) {
    end(interval, value: 0)
  }

  /// Marks a single moment at `point` with the value 0.
  public func event(_ point: TracePoint) {
    event(point, value: 0)
  }
}

/// A begun interval: its point and an identifier that tells it apart from other intervals of the
/// same point that overlap it. A value, so it can begin on one actor and end on another.
public struct TraceInterval: Hashable, Sendable {
  /// Where the interval began.
  public let point: TracePoint
  /// The identifier the tracer gave the interval; 0 when it gave none (``NoTracer``, or signposts
  /// while nobody records).
  public let id: UInt64

  /// Creates an interval of `point` with the identifier `id`; for tracers.
  public init(point: TracePoint, id: UInt64) {
    self.point = point
    self.id = id
  }
}

/// The tracer that does nothing: the default wherever no tracer is given.
public struct NoTracer: Tracer {
  /// Creates the tracer that does nothing.
  public init() {}

  public func begin(_ point: TracePoint, value: Int) -> TraceInterval {
    TraceInterval(point: point, id: 0)
  }

  public func end(_ interval: TraceInterval, value: Int) {}

  public func event(_ point: TracePoint, value: Int) {}
}
