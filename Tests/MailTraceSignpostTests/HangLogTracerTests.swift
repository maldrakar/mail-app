#if canImport(os) && canImport(OSLog)
  import Foundation
  import MailTrace
  import OSLog
  import Testing

  @testable import MailTraceSignpost

  /// The hang watchdog's lines in the unified log, read back from this process's own log.
  struct HangLogTracerTests {
    /// This process's lines of `subsystem`, category `hangs`, as their messages.
    static func lines(of subsystem: String) throws -> [String] {
      let store = try OSLogStore(scope: .currentProcessIdentifier)
      let predicate = NSPredicate(
        format: "subsystem == %@ AND category == %@", subsystem, HangLogTracer.category)
      return try store.getEntries(matching: predicate).compactMap {
        ($0 as? OSLogEntryLog)?.composedMessage
      }
    }

    @Test func hangsAreLoggedWithTheirDurationOnly() throws {
      // A subsystem of this test's own, so that no other test's line is read.
      let subsystem = "io.maldrakar.mail-app.tests.\(UUID().uuidString)"
      let tracer: any Tracer = HangLogTracer(subsystem: subsystem)

      tracer.event(.hang, value: 312)
      tracer.event(.hangOngoing, value: 1_000)
      // Every other mark writes nothing.
      tracer.end(tracer.begin(.listPage, value: 7), value: 7)
      tracer.event(.sidebarShown, value: 12)

      #expect(
        try Self.lines(of: subsystem) == [
          "The main thread answered after 312 ms",
          "The main thread has not answered for 1000 ms",
        ])
    }
  }
#endif
