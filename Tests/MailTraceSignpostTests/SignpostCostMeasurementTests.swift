#if canImport(os)
  import Foundation
  import MailTrace
  import MailTraceSignpost
  import Testing

  /// What a mark costs when nobody records: ``NoTracer`` and ``SignpostTracer`` called through
  /// `any Tracer`, as the app's code will call them. A measurement, not a check: it runs only when
  /// asked for, in a release build, and prints nanoseconds per mark (the median of several
  /// rounds). Run it with Instruments closed, or the signpost numbers are those of recording.
  ///
  ///     MAIL_TRACE_MEASURE=1 swift test -c release -Xswiftc -enable-testing \
  ///       --filter SignpostCostMeasurement
  @Suite(
    .enabled(if: ProcessInfo.processInfo.environment["MAIL_TRACE_MEASURE"] == "1"), .serialized)
  struct SignpostCostMeasurementTests {
    static let marks = 1_000_000
    static let rounds = 7

    @Test func nanosecondsPerMarkWhileNobodyRecords() {
      let signposts = SignpostTracer()
      let tracers: [(String, any Tracer)] = [
        ("NoTracer", NoTracer()), ("SignpostTracer", signposts),
      ]
      var lines = [
        "Signpost cost: nanoseconds per mark, median of \(Self.rounds) rounds of \(Self.marks)"
          + " marks (signposts recording: \(signposts.isRecording))",
        "tracer".padding(toLength: 16, withPad: " ", startingAt: 0)
          + "event".leftPadded(10) + "begin+end".leftPadded(12) + "per mark".leftPadded(10),
      ]
      for (name, tracer) in tracers {
        let event = Self.median((0..<Self.rounds).map { _ in Self.events(tracer, Self.marks) })
        let pair = Self.median((0..<Self.rounds).map { _ in Self.intervals(tracer, Self.marks) })
        lines.append(
          name.padding(toLength: 16, withPad: " ", startingAt: 0)
            + Self.format(event).leftPadded(10) + Self.format(pair).leftPadded(12)
            + Self.format(pair / 2).leftPadded(10))
        #expect(event >= 0 && pair >= 0)
      }
      print(lines.joined(separator: "\n"))
    }

    /// Nanoseconds per event.
    @inline(never)
    static func events(_ tracer: any Tracer, _ count: Int) -> Double {
      let clock = ContinuousClock()
      let elapsed = clock.measure {
        for index in 0..<count {
          tracer.event(.listFirstRow, value: index)
        }
      }
      return nanoseconds(elapsed) / Double(count)
    }

    /// Nanoseconds per interval: a begin and its end.
    @inline(never)
    static func intervals(_ tracer: any Tracer, _ count: Int) -> Double {
      let clock = ContinuousClock()
      let elapsed = clock.measure {
        for index in 0..<count {
          let interval = tracer.begin(.listUpdate, value: index)
          tracer.end(interval, value: index)
        }
      }
      return nanoseconds(elapsed) / Double(count)
    }

    static func nanoseconds(_ duration: Duration) -> Double {
      Double(duration.components.seconds) * 1e9 + Double(duration.components.attoseconds) / 1e9
    }

    static func median(_ values: [Double]) -> Double {
      values.sorted()[(values.count - 1) / 2]
    }

    static func format(_ value: Double) -> String {
      String(format: "%.2f", value)
    }
  }

  extension String {
    fileprivate func leftPadded(_ width: Int) -> String {
      String(repeating: " ", count: max(width - count, 0)) + self
    }
  }
#endif
