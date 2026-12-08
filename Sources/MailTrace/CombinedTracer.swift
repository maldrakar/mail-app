import Synchronization

/// A tracer that hands every mark to several tracers, in the order given: for example a
/// ``RecordingTracer`` that a measurement run reads, next to the signposts that Instruments
/// shows.
///
/// Each inner tracer gives its own ``TraceInterval`` for a begin, so this tracer gives its own
/// identifiers (from 1, increasing by one per ``begin(_:value:)``) and keeps, under a lock, the
/// inner intervals of each interval it gave until it ends. An end removes that entry and ends
/// every inner interval with the same value. An interval it did not give, or one already ended,
/// ends nothing. An interval that is never ended keeps its entry (its point, identifier and the
/// inner intervals) for as long as this tracer lives, and the inner tracers see it as never
/// ended too.
///
/// Safe to use from any task. The inner tracers are called outside the lock, so an inner tracer
/// may be slow, or mark on another tracer, without holding up the others' marks; marks made at
/// the same time from several tasks may reach the inner tracers in different orders.
public final class CombinedTracer: Tracer {
  /// The tracers every mark goes to, in order.
  public let tracers: [any Tracer]

  private struct State {
    var nextID: UInt64 = 1
    var open: [TraceInterval: [TraceInterval]] = [:]
  }

  private let state = Mutex(State())

  /// Creates a tracer that hands every mark to each of `tracers`, in order.
  public init(_ tracers: [any Tracer]) {
    self.tracers = tracers
  }

  /// Creates a tracer that hands every mark to each of `tracers`, in order.
  public convenience init(_ tracers: any Tracer...) {
    self.init(tracers)
  }

  public func begin(_ point: TracePoint, value: Int) -> TraceInterval {
    let inner = tracers.map { $0.begin(point, value: value) }
    return state.withLock { state in
      let interval = TraceInterval(point: point, id: state.nextID)
      state.nextID += 1
      state.open[interval] = inner
      return interval
    }
  }

  public func end(_ interval: TraceInterval, value: Int) {
    guard let inner = state.withLock({ $0.open.removeValue(forKey: interval) }) else { return }
    for (tracer, innerInterval) in zip(tracers, inner) {
      tracer.end(innerInterval, value: value)
    }
  }

  public func event(_ point: TracePoint, value: Int) {
    for tracer in tracers { tracer.event(point, value: value) }
  }

  /// How many intervals have begun and not ended yet: the entries this tracer keeps.
  public var openCount: Int {
    state.withLock { $0.open.count }
  }
}
