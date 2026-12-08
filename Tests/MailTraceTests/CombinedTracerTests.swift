import MailTrace
import Testing

struct CombinedTracerTests {
  /// A mark as both inner tracers must see it, without its identifier and time.
  struct Mark: Hashable {
    var kind: RecordingTracer.Record.Kind
    var point: TracePoint
    var value: Int
  }

  static func marks(_ tracer: RecordingTracer) -> [Mark] {
    tracer.records.map { Mark(kind: $0.kind, point: $0.point, value: $0.value) }
  }

  @Test func everyInnerTracerSeesEveryMarkWithItsPointAndValue() {
    let first = RecordingTracer(now: { .zero })
    let second = RecordingTracer(now: { .zero })
    // The inner tracers' identifiers differ from each other and from the combined one's.
    _ = second.begin(.hang)
    second.removeAll()
    let tracer = CombinedTracer(first, second)

    let page = tracer.begin(.listPage, value: 3)
    let decode = tracer.begin(.listDecode, value: 200)
    tracer.event(.listFirstRow, value: 7)
    tracer.end(page, value: 4)
    tracer.end(decode, value: 201)

    let expected = [
      Mark(kind: .begin, point: .listPage, value: 3),
      Mark(kind: .begin, point: .listDecode, value: 200),
      Mark(kind: .event, point: .listFirstRow, value: 7),
      Mark(kind: .end, point: .listPage, value: 4),
      Mark(kind: .end, point: .listDecode, value: 201),
    ]
    #expect(Self.marks(first) == expected)
    #expect(Self.marks(second) == expected)
    // Each inner tracer paired its own begins and ends.
    for inner in [first, second] {
      #expect(inner.openIntervals.isEmpty)
      #expect(inner.intervals().map(\.point) == [.listPage, .listDecode])
      #expect(inner.intervals().map(\.endValue) == [4, 201])
    }
    #expect(page.id == 1 && decode.id == 2)
    #expect(tracer.openCount == 0)
  }

  @Test func endingAnUnknownIntervalIsHarmless() {
    let first = RecordingTracer(now: { .zero })
    let second = RecordingTracer(now: { .zero })
    let tracer = CombinedTracer([first, second])

    let open = tracer.begin(.syncPass, value: 1)
    // Never given, given by another tracer, of another point, or ended already: nothing ends.
    tracer.end(TraceInterval(point: .syncPass, id: 0), value: 9)
    tracer.end(TraceInterval(point: .syncPass, id: 99), value: 9)
    tracer.end(TraceInterval(point: .syncMailbox, id: open.id), value: 9)
    #expect(Self.marks(first) == [Mark(kind: .begin, point: .syncPass, value: 1)])
    #expect(tracer.openCount == 1)

    tracer.end(open, value: 2)
    tracer.end(open, value: 3)
    let expected = [
      Mark(kind: .begin, point: .syncPass, value: 1),
      Mark(kind: .end, point: .syncPass, value: 2),
    ]
    #expect(Self.marks(first) == expected)
    #expect(Self.marks(second) == expected)
    #expect(tracer.openCount == 0)
  }

  @Test func noInnerTracerIsATracerThatDoesNothing() {
    let tracer = CombinedTracer([])
    let interval = tracer.begin(.messageOpen)
    tracer.event(.hang)
    tracer.end(interval)
    #expect(tracer.openCount == 0)
  }

  @Test func concurrentUseKeepsEveryIntervalPaired() async {
    let first = RecordingTracer(now: { .zero })
    let second = RecordingTracer(now: { .zero })
    let tracer = CombinedTracer(first, second)
    let tasks = 8
    let marksPerTask = 500

    await withTaskGroup(of: Void.self) { group in
      for task in 0..<tasks {
        group.addTask {
          for mark in 0..<marksPerTask {
            let value = task * marksPerTask + mark
            let interval = tracer.begin(.listPage, value: value)
            tracer.event(.listFirstRow, value: value)
            tracer.end(interval, value: value)
          }
        }
      }
    }

    let count = tasks * marksPerTask
    #expect(tracer.openCount == 0)
    for inner in [first, second] {
      #expect(inner.openIntervals.isEmpty)
      let intervals = inner.intervals(of: .listPage)
      #expect(intervals.count == count)
      // Each inner interval ended with the value it began with: no end reached another's.
      #expect(intervals.allSatisfy { $0.beginValue == $0.endValue })
      #expect(Set(intervals.map(\.beginValue)) == Set(0..<count))
      #expect(inner.records(of: .listFirstRow).count == count)
    }
  }
}
