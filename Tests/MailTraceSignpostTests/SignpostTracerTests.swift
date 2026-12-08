#if canImport(os)
  import MailTrace
  import Testing

  @testable import MailTraceSignpost

  struct SignpostTracerTests {
    @Test func everyPointHasItsNameAsItsSignpostName() {
      for point in TracePoint.allCases {
        #expect(SignpostTracer.name(of: point).description == point.name)
      }
    }

    /// While a tool records, every interval gets its own identifier; while nobody records (the
    /// usual case in a test run), the system gives none, and every identifier is 0.
    static func expectIdentifiers(_ ids: [UInt64], recording: Bool) {
      if recording {
        #expect(Set(ids).count == ids.count)
        #expect(!ids.contains(0))
      } else {
        #expect(ids.allSatisfy { $0 == 0 })
      }
    }

    @Test func intervalsKeepTheirPointAndEndOnAnotherTask() async {
      let signposts = SignpostTracer(subsystem: "io.maldrakar.mail-app.tests")
      let tracer: any Tracer = signposts

      let first = tracer.begin(.listPage, value: 0)
      let second = tracer.begin(.listPage, value: 1)
      // Ended on another task, as an interval begun on one actor and ended on another is.
      await Task.detached {
        tracer.end(second, value: 10)
        tracer.end(first, value: 20)
      }.value
      tracer.event(.hang, value: 300)

      #expect(first.point == .listPage)
      #expect(second.point == .listPage)
      Self.expectIdentifiers([first.id, second.id], recording: signposts.isRecording)
    }

    @Test func concurrentMarksGetDistinctIdentifiersWhileRecording() async {
      let tracer = SignpostTracer(subsystem: "io.maldrakar.mail-app.tests")

      let ids = await withTaskGroup(of: [UInt64].self) { group in
        for _ in 0..<16 {
          group.addTask {
            (0..<100).map { index in
              let interval = tracer.begin(.syncMailbox, value: index)
              tracer.end(interval, value: index)
              return interval.id
            }
          }
        }
        return await group.reduce(into: []) { $0 += $1 }
      }

      #expect(ids.count == 1_600)
      Self.expectIdentifiers(ids, recording: tracer.isRecording)
    }
  }
#endif
