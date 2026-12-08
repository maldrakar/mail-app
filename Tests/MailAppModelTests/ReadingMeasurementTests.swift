import Foundation
import MailMeasurementSupport
import MailModel
import MailProviderTestSupport
import MailTrace
import Testing

@testable import MailAppModel

/// How long opening a message takes in the reading view's model, as the app reads it. A
/// measurement, not a check: it runs only when asked for, in a release build, prints a table
/// and asserts only that what it read is right (never a time).
///
///     MAIL_READING_MEASURE=1 swift test -c release -Xswiftc -enable-testing \
///       --filter ReadingMeasurement
///
/// The app's model (``AppModel``, with the system's charset decoder on Apple platforms, as the
/// app passes it) syncs an inbox from an in-process fake server into a store in a temporary
/// data directory, then sync is stopped. Each input is on the server several times, every copy
/// older than the retention period, so that no body is stored until it is opened:
///
/// - `newsletter_mb1` and `newsletter_mb5`: the sanitiser measurement's generated newsletter of
///   1 MB and 5 MB (``GeneratedNewsletter``), sent as one HTML part, 8-bit;
/// - `plain_kb100`: 100 KB of plain text;
/// - `inline_images_4_kb256`: a short HTML part showing four images of 256 KB each from the
///   message itself (`cid:`), sent in base64.
///
/// Each read is ``MessageReader/show(_:)`` with the message, as selecting it does, until the
/// reader has the document (``MessageReader/readsUnderWay`` back to 0, awaited through the
/// observation of the reader, not by polling), then ``MessageReader/show(_:)`` with none. Its
/// parts come from the marks the engine and the reader make, read from a
/// ``MailTrace/RecordingTracer`` given as the app's tracer: `message.read` (the whole read, off
/// the main actor), `body.fetch` (the body found and its file mapped, or fetched first),
/// `message.parse`, `html.sanitize` (HTML only) and `document.build`. First every copy is opened
/// once, so each body is fetched on demand from the fake server and stored as a file
/// (`on_demand`; the first copy not counted); then the first copy is opened again and again,
/// its body read from its file in the store (the first read not counted).
///
/// Not covered: the web view's load of the document (`loadHTMLString` until `didFinish`, the
/// content rules, the `cid:` images it asks for), so `message.open` is not measured, and nothing
/// is drawn; marking the message read, which selecting it in the list also does; and a real
/// network: the fake server answers in the process, so a fetch on demand costs no round trip,
/// TLS or IMAP parsing.
///
/// The reads from the store are warm: each opens a body file written moments before, so the
/// operating system already holds it in memory. A body stored long ago may have to come from
/// disk, which this does not measure. The file is mapped, not read, at `body.fetch`, so that cost
/// would show mostly in `message.parse` (which first touches its pages) and in `message.read`,
/// not in the `on_demand.` names. With ``storedRepetitions`` and ``onDemandRepetitions``
/// samples, `.p95` is the slowest sample: ``MeasurementReport`` takes the sample at rank
/// ⌈0.95 × n⌉ in ascending order, the last one for any n under 20.
///
/// The main actor must stay responsive while a message is read (a 5 MB newsletter takes most of a
/// second off it). A ``MailTrace/HangWatchdog`` (suspending clock, its default probe on the main
/// actor, its default thresholds) watches from just before the first measured read to just after
/// the last, so its window holds every read and, between reads, only the test's own checks of
/// the read and its bookkeeping (comparisons, a look at the tracer's few dozen marks, a few rows
/// of the report: microseconds, on the main actor because the reader lives there). It leaves out
/// the test's setup (generating the inputs, the first sync, loading the list) and what follows
/// (the table and the output file). A wait of 100 ms or more is printed with the reads it
/// overlapped; a hang (250 ms or more) fails the test, and the numbers are still written; when
/// a read throws, the long waits before it are still printed and a hang among them still fails the
/// test. A probe starts every 50 ms, so a block of the main actor is seen up to 50 ms shorter than
/// it lasted.
///
/// When `MAIL_MEASURE_OUTPUT` names a file, every number is appended to it as one JSON object per
/// line, its name starting with `reading.` and the input's name: `read`, `fetch`, `parse`,
/// `sanitize` (HTML only) and `build` from the store, the same after `on_demand.` for fetches on
/// demand (timings, so `.median` and `.p95`, ms), and `body_bytes`, `html_bytes` (HTML only) and
/// `document_bytes` (bytes); then `reading.peak_memory` (MB); last the watchdog's
/// `reading.hangs.over_100ms` and `reading.hangs.over_250ms` (count) and `reading.hangs.longest`
/// (the longest answer, ms):
/// `{"name":"reading.newsletter_mb1.read.median","value":170,"unit":"ms"}`.
@MainActor
@Suite(
  .enabled(if: ProcessInfo.processInfo.environment["MAIL_READING_MEASURE"] == "1"), .serialized,
  .timeLimit(.minutes(10)))
struct ReadingMeasurementTests {
  /// Reads of each input's body from the store, after one that is not counted.
  static let storedRepetitions = 10
  /// Fetches on demand of each input, after one that is not counted.
  static let onDemandRepetitions = 5
  static let host = "imap.example.test"
  /// Older than the retention period: the background download leaves it on the server.
  static let age: TimeInterval = 400 * 86_400

  /// A message to read.
  struct Input {
    var name: String
    var body: Data
    var isHTML: Bool
    /// Images of its own it shows in place (not listed as attachments).
    var inlineImages: Int = 0
  }

  static func inputs() -> [Input] {
    [
      Input(name: "newsletter_mb1", body: newsletter(megabytes: 1), isHTML: true),
      Input(name: "newsletter_mb5", body: newsletter(megabytes: 5), isHTML: true),
      Input(name: "plain_kb100", body: plain(kilobytes: 100), isHTML: false),
      Input(
        name: "inline_images_4_kb256", body: inlineImages(4, kilobytes: 256), isHTML: true,
        inlineImages: 4),
    ]
  }

  static func newsletter(megabytes: Int) -> Data {
    ReadingTests.wire(
      """
      From: News <news@example.com>
      To: alice@example.test
      Subject: Weekly news
      MIME-Version: 1.0
      Content-Type: text/html; charset=utf-8
      Content-Transfer-Encoding: 8bit

      \(GeneratedNewsletter.newsletter(bytes: megabytes * 1_024 * 1_024))
      """)
  }

  static func plain(kilobytes: Int) -> Data {
    let paragraph = """
      Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt
      ut labore et dolore magna aliqua: «quoted» & more, naïve café, 5 € — and a link,
      https://news.example.com/articles/1?utm_source=mail.


      """
    var text = ""
    while text.utf8.count < kilobytes * 1_024 { text += paragraph }
    return ReadingTests.wire(
      """
      From: Carol <carol@example.test>
      To: alice@example.test
      Subject: A long letter
      MIME-Version: 1.0
      Content-Type: text/plain; charset=utf-8
      Content-Transfer-Encoding: 8bit

      \(text)
      """)
  }

  static func inlineImages(_ count: Int, kilobytes: Int) -> Data {
    let tags = (0..<count).map {
      "<p>Picture \($0):<br><img src=\"cid:image\($0)@example.test\" width=\"600\"></p>"
    }
    var text = """
      From: Dan <dan@example.test>
      To: alice@example.test
      Subject: Pictures
      MIME-Version: 1.0
      Content-Type: multipart/related; boundary=related

      --related
      Content-Type: text/html; charset=utf-8

      <html><body><p>The pictures from the weekend.</p>
      \(tags.joined(separator: "\n"))
      </body></html>

      """
    for index in 0..<count {
      // Bytes that do not repeat over short spans, as a compressed image's do not.
      var state = UInt64(index + 1) &* 0x9E37_79B9_7F4A_7C15
      let bytes = (0..<(kilobytes * 1_024)).map { _ -> UInt8 in
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return UInt8(truncatingIfNeeded: state >> 33)
      }
      text += """
        --related
        Content-Type: image/png; name=image\(index).png
        Content-Transfer-Encoding: base64
        Content-ID: <image\(index)@example.test>
        Content-Disposition: inline; filename=image\(index).png

        \(Data(bytes).base64EncodedString(options: .lineLength76Characters))

        """
    }
    return ReadingTests.wire(text + "--related--")
  }

  /// One read's parts, from its marks.
  struct Sample {
    var read: Duration
    var fetch: Duration
    var parse: Duration
    var sanitize: Duration?
    var build: Duration
    var bodyBytes: Int
    var htmlBytes: Int?
    var documentBytes: Int
  }

  @Test func readingMessages() async throws {
    let servers = Servers()
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let server = servers.add(Self.host, password: "secret")
    let inputs = Self.inputs()
    let copies = Self.onDemandRepetitions + 1
    var uids: [[UInt32]] = []
    for input in inputs {
      uids.append(
        (0..<copies).map { _ in
          server.append(
            MessageHeader(
              uid: 1, subject: input.name,
              receivedDate: servers.clock.now.addingTimeInterval(-Self.age),
              size: Int64(input.body.count)),
            body: input.body, to: "INBOX")
        })
    }

    let tracer = RecordingTracer()
    var environment = servers.environment(.directory(directory.url))
    environment.tracer = tracer
    environment.additionalCharsets = StoreMeasurementTests.additionalCharsets
    let model = AppModel(environment: environment)
    await model.open()
    let form = model.makeAddAccountForm()
    form.emailAddress = "alice@example.test"
    form.host = Self.host
    form.password = "secret"
    await form.submit()
    guard case .added(let account) = form.state else {
      Issue.record("not added: \(form.state)")
      return
    }
    await model.startSync()
    let total = inputs.count * copies
    try await Self.wait { model.mailboxes[account.id]?.first?.totalCount == total }
    // Nothing runs in the background while reading: fetches on demand need no sync.
    await model.stopSync()
    let inbox = try #require(model.mailboxes[account.id]?.first)
    model.selectMailbox(inbox.id)
    let list = try #require(model.messageList)
    let listFailure = { list.failure }
    try await StoreMeasurementTests.waitUntil(failure: listFailure) { !list.isLoading }
    var ids: [UInt32: MessageID] = [:]
    for message in list.messages {
      if let uid = message.uid { ids[uid] = message.id }
    }
    try #require(ids.count == total)
    model.selectMailbox(nil)

    let reader = model.reader
    var report = MeasurementReport(prefix: "reading")
    // The watchdog's own tracer: `tracer` is emptied before each read. Its times and the reads'
    // share one origin, so that each long wait can be matched with the reads it overlapped.
    let origin = ContinuousClock.now
    let hangTracer = RecordingTracer(now: { ContinuousClock.now - origin })
    var reads: [ReadWindow] = []
    func measure(_ id: MessageID, _ input: Input, fetching: Bool, label: String) async throws
      -> Sample
    {
      let begin = ContinuousClock.now - origin
      let sample = try await Self.read(
        id, input, fetching: fetching, reader: reader, tracer: tracer, server)
      reads.append(ReadWindow(label: label, begin: begin, end: ContinuousClock.now - origin))
      return sample
    }
    // Watches the measured reads only (see above). Stopped below in one place, after the last
    // read or the first error.
    let watchdog = HangWatchdog(tracer: hangTracer)
    watchdog.start()
    var thrown: (any Error)?
    do {
      for (input, inputUIDs) in zip(inputs, uids) {
        let copyIDs = try inputUIDs.map { try #require(ids[$0]) }
        var onDemand: [Sample] = []
        for (copy, id) in copyIDs.enumerated() {
          onDemand.append(
            try await measure(
              id, input, fetching: true,
              label: "\(input.name) fetched on demand, copy \(copy + 1) of \(copies)"))
        }
        var stored: [Sample] = []
        for repetition in 0...Self.storedRepetitions {
          stored.append(
            try await measure(
              copyIDs[0], input, fetching: false,
              label: "\(input.name) from the store, read \(repetition + 1) of "
                + "\(Self.storedRepetitions + 1)"))
        }
        Self.add(Array(stored.dropFirst()), as: input.name, to: &report)
        Self.add(Array(onDemand.dropFirst()), as: "\(input.name).on_demand", to: &report)
        let last = try #require(stored.last)
        report.value("\(input.name).body_bytes", Double(last.bodyBytes), unit: "bytes")
        if let html = last.htmlBytes {
          report.value("\(input.name).html_bytes", Double(html), unit: "bytes")
        }
        report.value("\(input.name).document_bytes", Double(last.documentBytes), unit: "bytes")
      }
    } catch {
      thrown = error
    }
    await watchdog.stop()
    let hangs = watchdog.summary
    let longWaits = Self.describe(hangTracer.records(of: .hang), during: reads)
    // Prints the long waits and fails the test on a hang: also when a read threw, and before the
    // output file is written, so that neither an error nor a failed write hides a hang.
    func reportHangs() {
      for wait in longWaits { print("Main actor long wait: \(wait)") }
      #expect(
        hangs.hangs == 0,
        """
        the main actor hung \(hangs.hangs) time(s) for 250 ms or more while reading, the longest \
        \(MeasurementLine.format(hangs.longest.milliseconds)) ms; long waits: \
        \(longWaits.joined(separator: "; "))
        """)
    }
    if let thrown {
      reportHangs()
      throw thrown
    }
    report.value("peak_memory", PeakMemory.residentMegabytes, unit: "MB")
    report.value("hangs.over_100ms", Double(hangs.longWaits), unit: "count")
    report.value("hangs.over_250ms", Double(hangs.hangs), unit: "count")
    report.value("hangs.longest", hangs.longest.milliseconds, unit: "ms")

    print(
      report.table(
        title: "Reading messages: \(Self.storedRepetitions) reads from the store and "
          + "\(Self.onDemandRepetitions) fetches on demand of each"))
    reportHangs()
    try report.appendToRequestedOutput()
  }

  /// When a read ran, from the watchdog's tracer's origin.
  struct ReadWindow {
    var label: String
    var begin: Duration
    var end: Duration
  }

  /// Each long wait the watchdog reported (`hang` events: their time is the answer, their value
  /// the wait in whole milliseconds), with the reads it overlapped.
  static func describe(_ events: [RecordingTracer.Record], during reads: [ReadWindow]) -> [String] {
    events.map { event in
      let start = event.time - .milliseconds(event.value)
      let overlapped = reads.filter { $0.begin < event.time && $0.end > start }.map(\.label)
      let when = overlapped.isEmpty ? "between reads" : overlapped.joined(separator: ", ")
      return "\(event.value) ms, during \(when)"
    }
  }

  /// The timings of `samples`, named after `name`.
  static func add(_ samples: [Sample], as name: String, to report: inout MeasurementReport) {
    report.timing("\(name).read", samples.map(\.read))
    report.timing("\(name).fetch", samples.map(\.fetch))
    report.timing("\(name).parse", samples.map(\.parse))
    report.timing("\(name).sanitize", samples.compactMap(\.sanitize))
    report.timing("\(name).build", samples.map(\.build))
  }

  /// Opens `id` in the reader, as selecting it does, and returns once it is read, with the
  /// parts its marks give; then shows no message. `fetching` says whether its body is fetched
  /// from the server now (or read from the store).
  static func read(
    _ id: MessageID, _ input: Input, fetching: Bool, reader: MessageReader,
    tracer: RecordingTracer, _ server: FakeMailServer
  ) async throws -> Sample {
    let fetchesBefore = fetches(server)
    tracer.removeAll()
    reader.show(id)
    let failure = { () -> String? in
      guard case .failed(_, let failure) = reader.state else { return nil }
      return "the read failed: \(failure)"
    }
    try await StoreMeasurementTests.waitUntil(failure: failure) { reader.readsUnderWay == 0 }
    let message = try #require(reader.message, "not loaded: \(reader.state)")
    #expect(message.id == id)
    #expect(message.problems.isEmpty, "\(input.name): \(message.problems)")
    #expect(message.isHTML == input.isHTML)
    #expect(message.attachments.isEmpty, "\(input.name): every image is shown in place")
    #expect(fetches(server) - fetchesBefore == (fetching ? 1 : 0), "\(input.name)")
    let document = try #require(message.document)
    if input.inlineImages > 0 {
      for index in 0..<input.inlineImages {
        #expect(document.contains("cid:image\(index)@example.test"))
      }
    }
    reader.show(nil)

    func one(_ point: TracePoint) throws -> RecordingTracer.Interval {
      let intervals = tracer.intervals(of: point)
      try #require(intervals.count == 1, "\(input.name): \(intervals.count) \(point.name)")
      return intervals[0]
    }
    let fetch = try one(.bodyFetch)
    let build = try one(.documentBuild)
    var sanitize: RecordingTracer.Interval?
    if input.isHTML { sanitize = try one(.htmlSanitize) }
    #expect(tracer.records(of: .htmlSanitize).isEmpty == !input.isHTML)
    #expect(fetch.endValue == input.body.count)
    #expect(build.endValue == document.utf8.count)
    return Sample(
      read: try one(.messageRead).duration, fetch: fetch.duration,
      parse: try one(.messageParse).duration, sanitize: sanitize?.duration,
      build: build.duration, bodyBytes: fetch.endValue, htmlBytes: sanitize?.beginValue,
      documentBytes: build.endValue)
  }

  /// How many bodies the server has sent.
  static func fetches(_ server: FakeMailServer) -> Int {
    server.calls.count(where: { if case .fetchBody = $0 { true } else { false } })
  }

  /// Returns once `condition` holds (``StoreMeasurementTests/waitUntil(failure:_:)``).
  static func wait(_ condition: () -> Bool) async throws {
    try await StoreMeasurementTests.waitUntil(failure: { nil }, condition)
  }
}
