import MailTrace
import Synchronization
import Testing

/// A time that moves one nanosecond each time it is read: no real clock, and every mark gets its
/// own time.
final class Ticks: Sendable {
  private let count = Mutex<Int64>(0)

  func now() -> Duration {
    count.withLock { count in
      count += 1
      return .nanoseconds(count)
    }
  }
}

struct RecordingTracerTests {
  @Test func marksAreKeptInOrderWithTheirPointsValuesAndTimes() {
    let ticks = Ticks()
    let tracer = RecordingTracer(now: ticks.now)

    let page = tracer.begin(.listPage, value: 3)
    let decode = tracer.begin(.listDecode)
    tracer.end(decode, value: 200)
    tracer.event(.listFirstRow)
    tracer.end(page, value: 4)

    #expect(
      tracer.records == [
        .init(kind: .begin, point: .listPage, id: 1, value: 3, time: .nanoseconds(1)),
        .init(kind: .begin, point: .listDecode, id: 2, value: 0, time: .nanoseconds(2)),
        .init(kind: .end, point: .listDecode, id: 2, value: 200, time: .nanoseconds(3)),
        .init(kind: .event, point: .listFirstRow, id: 0, value: 0, time: .nanoseconds(4)),
        .init(kind: .end, point: .listPage, id: 1, value: 4, time: .nanoseconds(5)),
      ])
    #expect(tracer.records(of: .listDecode).map(\.kind) == [.begin, .end])
  }

  @Test func intervalsPairEachBeginWithItsEnd() {
    let ticks = Ticks()
    let tracer = RecordingTracer(now: ticks.now)

    let first = tracer.begin(.listPage, value: 0)
    let second = tracer.begin(.listPage, value: 1)
    tracer.end(second, value: 10)
    tracer.end(first, value: 20)
    // Ended twice: the first end counts.
    tracer.end(first, value: 30)
    let open = tracer.begin(.listPage, value: 2)

    let intervals = tracer.intervals(of: .listPage)
    #expect(intervals.map(\.id) == [first.id, second.id])
    #expect(intervals.map(\.beginValue) == [0, 1])
    #expect(intervals.map(\.endValue) == [20, 10])
    #expect(intervals.map(\.duration) == [.nanoseconds(3), .nanoseconds(1)])
    #expect(tracer.openIntervals == [open])
    #expect(tracer.intervals(of: .listUpdate).isEmpty)
    #expect(tracer.intervals().count == 2)
  }

  @Test func intervalsOfDifferentPointsDoNotPairWithEachOther() {
    let tracer = RecordingTracer(now: Ticks().now)

    let page = tracer.begin(.listPage)
    tracer.end(TraceInterval(point: .listUpdate, id: page.id))

    #expect(tracer.intervals().isEmpty)
    #expect(tracer.openIntervals == [page])
  }

  @Test func identifiersAreUniqueAndKeepIncreasingAfterRemoveAll() {
    let tracer = RecordingTracer(now: Ticks().now)

    let first = tracer.begin(.syncPass)
    tracer.end(first)
    tracer.removeAll()
    #expect(tracer.records.isEmpty)
    let second = tracer.begin(.syncPass)

    #expect(first.id == 1)
    #expect(second.id == 2)
    #expect(tracer.openIntervals == [second])
  }

  @Test func anIntervalBegunOnOneTaskEndsOnAnother() async {
    let tracer = RecordingTracer(now: Ticks().now)

    let interval = await Task.detached { tracer.begin(.messageOpen, value: 1) }.value
    await Task.detached { tracer.end(interval, value: 2) }.value

    #expect(
      tracer.intervals() == [
        .init(
          point: .messageOpen, id: interval.id, beginValue: 1, endValue: 2,
          begin: .nanoseconds(1), end: .nanoseconds(2))
      ])
  }

  @Test func anIntervalBegunOnAnActorEndsOnTheMainActor() async {
    actor Loader {
      let tracer: any Tracer
      init(tracer: any Tracer) { self.tracer = tracer }
      func load() -> TraceInterval { tracer.begin(.messageRead, value: 5) }
    }
    let tracer = RecordingTracer(now: Ticks().now)

    let interval = await Loader(tracer: tracer).load()
    await MainActor.run { tracer.end(interval, value: 6) }

    #expect(tracer.intervals().map(\.endValue) == [6])
    #expect(tracer.openIntervals.isEmpty)
  }

  @Test func concurrentMarksAreAllKept() async {
    let tracer = RecordingTracer(now: Ticks().now)
    let tasks = 64
    let rounds = 50

    await withTaskGroup(of: Void.self) { group in
      for task in 0..<tasks {
        group.addTask {
          for round in 0..<rounds {
            let interval = tracer.begin(.syncMailbox, value: task)
            tracer.event(.hang, value: round)
            tracer.end(interval, value: task)
          }
        }
      }
    }

    let records = tracer.records
    #expect(records.count == tasks * rounds * 3)
    #expect(records.filter { $0.kind == .event }.count == tasks * rounds)
    let intervals = tracer.intervals(of: .syncMailbox)
    #expect(intervals.count == tasks * rounds)
    #expect(Set(intervals.map(\.id)) == Set(1...UInt64(tasks * rounds)))
    #expect(intervals.allSatisfy { $0.beginValue == $0.endValue && $0.end > $0.begin })
    #expect(tracer.openIntervals.isEmpty)
    // Times are read under the lock: they increase along the records.
    #expect(zip(records, records.dropFirst()).allSatisfy { $0.time < $1.time })
  }

  @Test func theDefaultTimeNeverDecreases() {
    let tracer = RecordingTracer()

    tracer.event(.launchWindow)
    tracer.event(.sidebarShown)

    let times = tracer.records.map(\.time)
    #expect(times.count == 2)
    #expect(times[0] >= .zero)
    #expect(times[1] >= times[0])
  }
}

struct NoTracerTests {
  @Test func noTracerReturnsAnIntervalOfThePointAndKeepsNothing() {
    let tracer: any Tracer = NoTracer()

    let interval = tracer.begin(.storeOpen, value: 1)
    tracer.end(interval, value: 2)
    tracer.event(.hang, value: 300)

    #expect(interval == TraceInterval(point: .storeOpen, id: 0))
  }
}

struct TracePointTests {
  @Test func everyPointOfThePlanIsThereWithItsKind() {
    let events: Set<TracePoint> = [
      .launchWindow, .sidebarShown, .listFirstRow, .hang, .hangOngoing,
    ]
    let names = [
      "launch", "launch.window", "store.open", "accounts.read", "sidebar.shown", "list.page",
      "list.decode", "list.update", "list.rebuild", "list.first_row", "rules.compile",
      "message.open", "message.read", "body.fetch", "message.parse", "html.sanitize",
      "document.build", "webview.load", "sync.pass", "sync.mailbox", "hang", "hang.ongoing",
    ]

    #expect(TracePoint.allCases.map(\.name) == names)
    for point in TracePoint.allCases {
      #expect(point.kind == (events.contains(point) ? .event : .interval), "\(point)")
    }
  }
}
