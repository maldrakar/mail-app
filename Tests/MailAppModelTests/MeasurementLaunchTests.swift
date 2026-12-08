import Foundation
import MailAppModel
import MailTrace
import Synchronization
import Testing

/// The app's measurement switches (`-MailMeasure …`), and the lines a measurement run prints,
/// made from a trace recorded on a clock moved by hand.
struct MeasurementLaunchTests {
  typealias Invalid = MeasurementLaunch.Invalid

  /// The app's own path first, as in the process's arguments.
  static func parse(_ arguments: String...) throws(Invalid) -> MeasurementLaunch? {
    try MeasurementLaunch.parse(["/Applications/MailApp.app/Contents/MacOS/MailApp"] + arguments)
  }

  // MARK: Parsing

  @Test func withoutTheSwitchesItIsNoMeasurement() throws {
    #expect(try Self.parse() == nil)
    // AppKit's own arguments are left alone.
    #expect(
      try Self.parse("-ApplePersistenceIgnoreState", "YES", "-NSDocumentRevisionsDebugMode", "YES")
        == nil)
  }

  @Test func aLaunchMeasurementNamesItsStore() throws {
    let launch = try Self.parse(
      "-ApplePersistenceIgnoreState", "YES", "-MailMeasure", "launch", "-MailMeasureStore",
      "c100000")
    #expect(launch == MeasurementLaunch(mode: .launch, storeName: "c100000"))
    #expect(launch?.hangAfterFirstPage == nil)
  }

  @Test func theSwitchesCanComeInAnyOrder() throws {
    let launch = try Self.parse(
      "-MailMeasureHangAfterFirstPage", "400", "-MailMeasureStore", "c2000 warm", "-MailMeasure",
      "scroll")
    #expect(
      launch
        == MeasurementLaunch(
          mode: .scroll, storeName: "c2000 warm", hangAfterFirstPage: .milliseconds(400)))
  }

  @Test(arguments: ["1", "250", "60000"])
  func anInjectedHangIsAWholeNumberOfMilliseconds(_ text: String) throws {
    let launch = try Self.parse(
      "-MailMeasure", "launch", "-MailMeasureStore", "s", "-MailMeasureHangAfterFirstPage", text)
    #expect(launch?.hangAfterFirstPage == .milliseconds(Int(text) ?? 0))
  }

  /// Each of these is refused, with a reason.
  @Test(arguments: [
    // An unknown mode, or none.
    ["-MailMeasure", "launches", "-MailMeasureStore", "s"],
    ["-MailMeasure", "", "-MailMeasureStore", "s"],
    // No store, or one that is not exactly one path component.
    ["-MailMeasure", "launch"],
    ["-MailMeasure", "launch", "-MailMeasureStore", ""],
    ["-MailMeasure", "launch", "-MailMeasureStore", "."],
    ["-MailMeasure", "launch", "-MailMeasureStore", ".."],
    ["-MailMeasure", "launch", "-MailMeasureStore", "a/b"],
    ["-MailMeasure", "launch", "-MailMeasureStore", "/"],
    ["-MailMeasure", "launch", "-MailMeasureStore", "../user"],
    ["-MailMeasure", "launch", "-MailMeasureStore", "/Users/someone/Library"],
    ["-MailMeasure", "launch", "-MailMeasureStore", "store/"],
    ["-MailMeasure", "launch", "-MailMeasureStore", "a\0b"],
    ["-MailMeasure", "launch", "-MailMeasureStore", String(repeating: "x", count: 256)],
    // A switch without its value, or given twice.
    ["-MailMeasure"],
    ["-MailMeasure", "launch", "-MailMeasureStore"],
    ["-MailMeasure", "launch", "-MailMeasureStore", "a", "-MailMeasureStore", "b"],
    ["-MailMeasure", "launch", "-MailMeasure", "launch", "-MailMeasureStore", "a"],
    // An injected hang out of range, or not a whole number.
    ["-MailMeasure", "launch", "-MailMeasureStore", "s", "-MailMeasureHangAfterFirstPage", "0"],
    ["-MailMeasure", "launch", "-MailMeasureStore", "s", "-MailMeasureHangAfterFirstPage", "-5"],
    [
      "-MailMeasure", "launch", "-MailMeasureStore", "s", "-MailMeasureHangAfterFirstPage",
      "60001",
    ],
    ["-MailMeasure", "launch", "-MailMeasureStore", "s", "-MailMeasureHangAfterFirstPage", "1.5"],
    ["-MailMeasure", "launch", "-MailMeasureStore", "s", "-MailMeasureHangAfterFirstPage", "ms"],
    ["-MailMeasure", "launch", "-MailMeasureStore", "s", "-MailMeasureHangAfterFirstPage", "+5"],
    // A measurement switch without -MailMeasure.
    ["-MailMeasureStore", "s"],
    ["-MailMeasureHangAfterFirstPage", "400"],
  ])
  func switchesThatCannotBeUsedAreRefused(_ arguments: [String]) {
    #expect(throws: Invalid.self) { try MeasurementLaunch.parse(arguments) }
    do {
      _ = try MeasurementLaunch.parse(arguments)
    } catch {
      #expect(!error.description.isEmpty)
    }
  }

  @Test func aStoreNameIsExactlyOnePathComponent() {
    for name in ["c100000", "warm run", ".hidden", "~", "名前", String(repeating: "x", count: 255)] {
      #expect(MeasurementLaunch.isStoreName(name), "\(name)")
    }
    for name in ["", ".", "..", "a/b", "/a", "a/", "a\0"] {
      #expect(!MeasurementLaunch.isStoreName(name), "\(name)")
    }
  }

  @Test func theStoreIsInTheMeasurementFolderOfApplicationSupport() {
    let support = URL(fileURLWithPath: "/Container/Data/Library/Application Support")
    let launch = MeasurementLaunch(mode: .launch, storeName: "c100000")
    let directory = launch.storeDirectory(in: support)
    #expect(directory.path == "/Container/Data/Library/Application Support/Measurement/c100000")
    #expect(directory.deletingLastPathComponent().deletingLastPathComponent().path == support.path)
  }

  // MARK: Milestones and lines

  /// A clock moved by hand, for a recording tracer.
  final class HandClock: Sendable {
    private let time = Mutex(Duration.zero)
    var now: Duration { time.withLock { $0 } }
    func set(milliseconds: Int) { time.withLock { $0 = .milliseconds(milliseconds) } }
  }

  /// A launch's marks as the app makes them, at these times from the process's start: the
  /// window at 100 ms, the store open at 130, the sidebar at 150, page 0 at 210 (page 1 later,
  /// and page 0 again after a restart), the first row at 230; and the watchdog's waits: one of
  /// 120 ms that began before the window, a hang of 260 ms after it, a long wait of 150 ms.
  static func launchTrace() -> RecordingTracer {
    let clock = HandClock()
    let tracer = RecordingTracer(now: { clock.now })
    func at(_ milliseconds: Int, _ mark: () -> Void) {
      clock.set(milliseconds: milliseconds)
      mark()
    }
    var launch = TraceInterval(point: .launch, id: 0)
    var store = launch
    var page = launch
    at(20) { launch = tracer.begin(.launch) }
    at(90) { tracer.event(.hang, value: 120) }
    at(100) { tracer.event(.launchWindow) }
    at(110) { store = tracer.begin(.storeOpen) }
    at(130) { tracer.end(store) }
    at(150) { tracer.event(.sidebarShown, value: 12) }
    at(150) { tracer.end(launch, value: 0) }
    at(160) { page = tracer.begin(.listPage, value: 0) }
    at(210) { tracer.end(page, value: 0) }
    at(230) { tracer.event(.listFirstRow) }
    at(240) { page = tracer.begin(.listPage, value: 1) }
    at(250) { tracer.end(page, value: 1) }
    at(260) { page = tracer.begin(.listPage, value: 0) }
    at(270) { tracer.end(page, value: 0) }
    at(280) { tracer.event(.listFirstRow) }
    at(500) { tracer.event(.hang, value: 260) }
    at(600) { tracer.event(.hang, value: 150) }
    return tracer
  }

  @Test func theMilestonesAreTheFirstTimeEachHappened() {
    let times = MeasurementLaunch.milestones(Self.launchTrace().records)
    #expect(
      times == [
        .window: .milliseconds(100), .storeOpen: .milliseconds(130), .sidebar: .milliseconds(150),
        .firstPage: .milliseconds(210), .firstRow: .milliseconds(230),
      ])
  }

  @Test func aRunPrintsItsMilestonesMemoryAndHangs() {
    let launch = MeasurementLaunch(mode: .launch, storeName: "c100000")
    let summary = HangWatchdog<ContinuousClock>.Summary(
      longWaits: 3, hangs: 1, longest: .milliseconds(260))
    let lines = launch.lines(
      records: Self.launchTrace().records, hangs: summary,
      configuration: HangWatchdog<ContinuousClock>.Configuration(),
      peakMemoryBytes: 96 * 1_048_576 + 524_288)

    #expect(
      lines.map(\.json) == [
        #"{"name":"launch.window","value":100,"unit":"ms"}"#,
        #"{"name":"launch.store_open","value":130,"unit":"ms"}"#,
        #"{"name":"launch.sidebar","value":150,"unit":"ms"}"#,
        #"{"name":"launch.first_page","value":210,"unit":"ms"}"#,
        #"{"name":"launch.first_row","value":230,"unit":"ms"}"#,
        #"{"name":"launch.peak_memory","value":96.500,"unit":"MB"}"#,
        #"{"name":"launch.hangs.over_100ms","value":3,"unit":"count"}"#,
        #"{"name":"launch.hangs.over_250ms","value":1,"unit":"count"}"#,
        #"{"name":"launch.hangs.longest","value":260,"unit":"ms"}"#,
        // The wait of 120 ms began before the window; the one of 150 ms is not a hang.
        #"{"name":"launch.hangs_after_window.over_250ms","value":1,"unit":"count"}"#,
      ])
  }

  @Test func aMilestoneThatDidNotHappenHasNoLine() {
    let tracer = RecordingTracer(now: { .milliseconds(42) })
    tracer.event(.launchWindow)
    let interval = tracer.begin(.storeOpen)
    tracer.end(interval)
    // Page 1 is not the first page.
    tracer.end(tracer.begin(.listPage, value: 1), value: 1)
    let launch = MeasurementLaunch(mode: .scroll, storeName: "s")
    let lines = launch.lines(
      records: tracer.records,
      hangs: HangWatchdog<ContinuousClock>.Summary(longWaits: 0, hangs: 0, longest: .zero),
      configuration: HangWatchdog<ContinuousClock>.Configuration(), peakMemoryBytes: 0)

    #expect(
      lines.map(\.name) == [
        "scroll.window", "scroll.store_open", "scroll.peak_memory", "scroll.hangs.over_100ms",
        "scroll.hangs.over_250ms", "scroll.hangs.longest", "scroll.hangs_after_window.over_250ms",
      ])
    #expect(lines.allSatisfy { !$0.json.contains("\\") })
  }

  @Test func withoutAWindowEveryHangCountsAsAfterIt() {
    let tracer = RecordingTracer(now: { .milliseconds(400) })
    tracer.event(.hang, value: 300)
    let lines = MeasurementLaunch(mode: .launch, storeName: "s").lines(
      records: tracer.records,
      hangs: HangWatchdog<ContinuousClock>.Summary(longWaits: 1, hangs: 1, longest: .zero),
      configuration: HangWatchdog<ContinuousClock>.Configuration(), peakMemoryBytes: 0)
    #expect(lines.last?.name == "launch.hangs_after_window.over_250ms")
    #expect(lines.last?.value == 1)
  }
}
