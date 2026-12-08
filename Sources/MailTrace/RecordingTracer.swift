import Synchronization

/// A tracer that keeps every mark in memory, in the order they were made, each with the time its
/// `now` closure gave: for tests (which assert order, values and counts) and for measurement runs
/// (which read the durations).
///
/// Safe to use from any task: marks are recorded under a lock, and the time is read under the
/// same lock, so times never decrease along ``records``. Interval identifiers start at 1 and
/// increase by one per ``begin(_:value:)``.
public final class RecordingTracer: Tracer {
  /// One mark.
  public struct Record: Hashable, Sendable {
    /// What kind of mark it was.
    public enum Kind: Hashable, Sendable {
      case begin
      case end
      case event
    }

    public var kind: Kind
    public var point: TracePoint
    /// The interval's identifier for a begin or an end; 0 for an event.
    public var id: UInt64
    public var value: Int
    /// The time the `now` closure gave when the mark was made.
    public var time: Duration

    public init(kind: Kind, point: TracePoint, id: UInt64, value: Int, time: Duration) {
      self.kind = kind
      self.point = point
      self.id = id
      self.value = value
      self.time = time
    }
  }

  /// An interval that has begun and ended.
  public struct Interval: Hashable, Sendable {
    public var point: TracePoint
    public var id: UInt64
    /// The value passed to begin.
    public var beginValue: Int
    /// The value passed to end.
    public var endValue: Int
    public var begin: Duration
    public var end: Duration

    public init(
      point: TracePoint, id: UInt64, beginValue: Int, endValue: Int, begin: Duration,
      end: Duration
    ) {
      self.point = point
      self.id = id
      self.beginValue = beginValue
      self.endValue = endValue
      self.begin = begin
      self.end = end
    }

    /// How long the interval lasted.
    public var duration: Duration { end - begin }
  }

  private struct State {
    var records: [Record] = []
    var nextID: UInt64 = 1
  }

  private let now: @Sendable () -> Duration
  private let state = Mutex(State())

  /// Creates a tracer whose times come from `now`, which is called under the tracer's lock and
  /// must not mark on this tracer.
  public init(now: @escaping @Sendable () -> Duration) {
    self.now = now
  }

  /// Creates a tracer whose times are the `ContinuousClock`'s time since it was made.
  public convenience init() {
    let start = ContinuousClock.now
    self.init(now: { ContinuousClock.now - start })
  }

  public func begin(_ point: TracePoint, value: Int) -> TraceInterval {
    state.withLock { state in
      let id = state.nextID
      state.nextID += 1
      state.records.append(Record(kind: .begin, point: point, id: id, value: value, time: now()))
      return TraceInterval(point: point, id: id)
    }
  }

  public func end(_ interval: TraceInterval, value: Int) {
    state.withLock { state in
      state.records.append(
        Record(kind: .end, point: interval.point, id: interval.id, value: value, time: now()))
    }
  }

  public func event(_ point: TracePoint, value: Int) {
    state.withLock { state in
      state.records.append(Record(kind: .event, point: point, id: 0, value: value, time: now()))
    }
  }

  /// Every mark so far, in the order they were made.
  public var records: [Record] {
    state.withLock { $0.records }
  }

  /// The marks so far at `point`, in order.
  public func records(of point: TracePoint) -> [Record] {
    records.filter { $0.point == point }
  }

  /// The intervals that have begun and ended, in the order they began; only those of `point`
  /// when one is given. An interval ended more than once counts with its first end.
  public func intervals(of point: TracePoint? = nil) -> [Interval] {
    let records = records.filter { point == nil || $0.point == point }
    var ends: [TraceInterval: Record] = [:]
    for record in records where record.kind == .end {
      let interval = TraceInterval(point: record.point, id: record.id)
      if ends[interval] == nil { ends[interval] = record }
    }
    return records.compactMap { begin in
      guard begin.kind == .begin,
        let end = ends[TraceInterval(point: begin.point, id: begin.id)]
      else { return nil }
      return Interval(
        point: begin.point, id: begin.id, beginValue: begin.value, endValue: end.value,
        begin: begin.time, end: end.time)
    }
  }

  /// The intervals that have begun and not ended yet, in the order they began.
  public var openIntervals: [TraceInterval] {
    let records = records
    let ended = Set(
      records.lazy.filter { $0.kind == .end }.map { TraceInterval(point: $0.point, id: $0.id) })
    return records.compactMap { record in
      let interval = TraceInterval(point: record.point, id: record.id)
      return record.kind == .begin && !ended.contains(interval) ? interval : nil
    }
  }

  /// Forgets every mark so far; identifiers keep increasing.
  public func removeAll() {
    state.withLock { $0.records.removeAll() }
  }
}
