import Foundation
import MailTrace

/// How the app was asked to measure itself, from its launch arguments; `nil` from ``parse(_:)``
/// for a launch like any other.
///
/// The switches are in every build, Release and shipped ones included, so that what is measured
/// is what users run (the owner's decision, 2026-12-08):
///
/// - `-MailMeasure launch|scroll`: the measurement to run. Without it, the other two are refused.
/// - `-MailMeasureStore <name>`: the store to open, `Application Support/Measurement/<name>` in
///   the app's container (``storeDirectory(in:)``), never the user's own. Required; exactly one
///   path component.
/// - `-MailMeasureHangAfterFirstPage <ms>`: blocks the main thread once, for that many
///   milliseconds (1 to 60,000), after the message list's first page arrives. Its only use is to
///   prove that the launch measurement fails on a hang.
///
/// Arguments that are not these switches (AppKit's own, such as
/// `-ApplePersistenceIgnoreState YES`) are left alone. Portable: no Apple API, so that it is
/// unit-tested on Linux too.
public struct MeasurementLaunch: Hashable, Sendable {
  /// The measurement to run.
  public enum Mode: String, CaseIterable, Hashable, Sendable {
    /// Launch until the selected inbox's first row appears, print the milestones, quit.
    case launch
    /// Scroll the list after its first row (its driver is not built yet).
    case scroll
  }

  /// Why the measurement switches cannot be used as given.
  public struct Invalid: Error, Hashable, CustomStringConvertible {
    public var description: String

    public init(_ description: String) {
      self.description = description
    }
  }

  /// The measurement to run.
  public var mode: Mode
  /// The name of the measurement's store directory: one path component.
  public var storeName: String
  /// How long to block the main thread once after the first page, if at all.
  public var hangAfterFirstPage: Duration?

  public static let modeSwitch = "-MailMeasure"
  public static let storeSwitch = "-MailMeasureStore"
  public static let hangSwitch = "-MailMeasureHangAfterFirstPage"
  /// The longest injected hang, in milliseconds.
  public static let longestInjectedHang = 60_000
  /// The folder in Application Support that holds the measurements' stores.
  public static let storesFolder = "Measurement"

  public init(mode: Mode, storeName: String, hangAfterFirstPage: Duration? = nil) {
    self.mode = mode
    self.storeName = storeName
    self.hangAfterFirstPage = hangAfterFirstPage
  }

  /// Reads the measurement switches from `arguments` (the process's arguments; its path, the
  /// first of them, is not a switch and is ignored like any other argument): `nil` when none of
  /// them is there.
  ///
  /// - Throws: ``Invalid`` when a switch has no value or is given twice, the mode is unknown,
  ///   the store is missing or not exactly one path component, the hang is not a whole number
  ///   of milliseconds from 1 to ``longestInjectedHang``, or a switch is given without
  ///   `-MailMeasure`.
  public static func parse(_ arguments: [String]) throws(Invalid) -> MeasurementLaunch? {
    var values: [String: String] = [:]
    let switches: Set<String> = [modeSwitch, storeSwitch, hangSwitch]
    var index = arguments.startIndex
    while index < arguments.endIndex {
      let argument = arguments[index]
      index += 1
      guard switches.contains(argument) else { continue }
      guard index < arguments.endIndex else { throw Invalid("\(argument) needs a value") }
      guard values[argument] == nil else { throw Invalid("\(argument) is given more than once") }
      values[argument] = arguments[index]
      index += 1
    }
    guard !values.isEmpty else { return nil }
    guard let modeName = values[modeSwitch] else {
      throw Invalid("\(storeSwitch) and \(hangSwitch) are used only with \(modeSwitch)")
    }
    guard let mode = Mode(rawValue: modeName) else {
      let modes = Mode.allCases.map(\.rawValue).joined(separator: " or ")
      throw Invalid("\(modeSwitch) is \(modes), not \"\(modeName)\"")
    }
    guard let storeName = values[storeSwitch] else {
      throw Invalid("\(modeSwitch) needs \(storeSwitch) <name>")
    }
    guard isStoreName(storeName) else {
      throw Invalid(
        "\(storeSwitch) must name one folder (no \"/\", not \".\" or \"..\"), not \"\(storeName)\"")
    }
    var hang: Duration?
    if let text = values[hangSwitch] {
      guard text.allSatisfy({ $0.isASCII && $0.isNumber }), let milliseconds = Int(text),
        (1...longestInjectedHang).contains(milliseconds)
      else {
        throw Invalid(
          "\(hangSwitch) is a whole number of milliseconds from 1 to \(longestInjectedHang), "
            + "not \"\(text)\"")
      }
      hang = .milliseconds(milliseconds)
    }
    return MeasurementLaunch(mode: mode, storeName: storeName, hangAfterFirstPage: hang)
  }

  /// Whether `name` is exactly one path component: not empty, not `.` or `..`, without `/` or
  /// NUL, and at most 255 bytes (the longest file name).
  public static func isStoreName(_ name: String) -> Bool {
    !name.isEmpty && name != "." && name != ".." && !name.contains("/")
      && !name.contains("\0") && name.utf8.count <= 255
  }

  /// The measurement's data directory: `Measurement/<name>` in `applicationSupport` (the app's
  /// container's Application Support directory).
  public func storeDirectory(in applicationSupport: URL) -> URL {
    applicationSupport.appendingPathComponent(Self.storesFolder, isDirectory: true)
      .appendingPathComponent(storeName, isDirectory: true)
  }
}

// MARK: The milestones and their lines

extension MeasurementLaunch {
  /// A moment of the launch, read from the run's trace.
  public enum Milestone: String, CaseIterable, Hashable, Sendable {
    /// The main window's task started (`launch.window`).
    case window
    /// The store was opened (`store.open` ended).
    case storeOpen = "store_open"
    /// Every account had its mailboxes (`sidebar.shown`).
    case sidebar
    /// The selected list's first page arrived (the first `list.page` of page 0 ended).
    case firstPage = "first_page"
    /// The list's first row appeared (`list.first_row`): the number a user feels.
    case firstRow = "first_row"
  }

  /// When each milestone happened, in the time of `records` (a ``MailTrace/RecordingTracer``'s),
  /// the first time it did; a milestone that did not happen is missing.
  public static func milestones(_ records: [RecordingTracer.Record]) -> [Milestone: Duration] {
    var times: [Milestone: Duration] = [:]
    var firstPage: UInt64?
    for record in records {
      let milestone: Milestone?
      switch (record.kind, record.point) {
      case (.event, .launchWindow): milestone = .window
      case (.end, .storeOpen): milestone = .storeOpen
      case (.event, .sidebarShown): milestone = .sidebar
      case (.event, .listFirstRow): milestone = .firstRow
      case (.begin, .listPage) where record.value == 0 && firstPage == nil:
        firstPage = record.id
        milestone = nil
      case (.end, .listPage) where record.id == firstPage: milestone = .firstPage
      default: milestone = nil
      }
      if let milestone, times[milestone] == nil { times[milestone] = record.time }
    }
    return times
  }

  /// The lines a run prints, named after the mode (`launch.first_row`): each milestone that
  /// happened, in milliseconds from the origin of `records`' times (the process's start, in the
  /// app); the peak memory in megabytes; the watchdog's counts (`hangs.over_100ms`,
  /// `hangs.over_250ms`, `hangs.longest`, named after `configuration`'s thresholds); and the
  /// hangs that began once the window was there (`hangs_after_window.over_250ms`), read from the
  /// watchdog's `hang` events in `records` (a wait that began before is part of the launch's
  /// numbers). No line holds anything but a name, a number and a unit.
  public func lines<C: Clock>(
    records: [RecordingTracer.Record], hangs: HangWatchdog<C>.Summary,
    configuration: HangWatchdog<C>.Configuration, peakMemoryBytes: Int
  ) -> [MeasurementLine] where C.Duration == Duration {
    let prefix = mode.rawValue
    let times = Self.milestones(records)
    var lines = Milestone.allCases.compactMap { milestone in
      times[milestone].map {
        MeasurementLine(
          name: "\(prefix).\(milestone.rawValue)", value: $0.inMilliseconds, unit: "ms")
      }
    }
    lines.append(
      MeasurementLine(
        name: "\(prefix).peak_memory", value: Double(peakMemoryBytes) / 1_048_576, unit: "MB"))
    let longWait = Self.wholeMilliseconds(configuration.longWait)
    let hang = Self.wholeMilliseconds(configuration.hang)
    lines.append(
      MeasurementLine(
        name: "\(prefix).hangs.over_\(longWait)ms", value: Double(hangs.longWaits), unit: "count"))
    lines.append(
      MeasurementLine(
        name: "\(prefix).hangs.over_\(hang)ms", value: Double(hangs.hangs), unit: "count"))
    lines.append(
      MeasurementLine(
        name: "\(prefix).hangs.longest", value: hangs.longest.inMilliseconds, unit: "ms"))
    let window = times[.window] ?? .zero
    let afterWindow = records.filter { record in
      record.kind == .event && record.point == .hang && record.value >= hang
        && record.time - .milliseconds(record.value) >= window
    }
    lines.append(
      MeasurementLine(
        name: "\(prefix).hangs_after_window.over_\(hang)ms", value: Double(afterWindow.count),
        unit: "count"))
    return lines
  }

  private static func wholeMilliseconds(_ duration: Duration) -> Int {
    Int(duration.inMilliseconds.rounded(.down))
  }
}

extension Duration {
  /// The duration in milliseconds, with its fraction.
  fileprivate var inMilliseconds: Double {
    let (seconds, attoseconds) = components
    return Double(seconds) * 1_000 + Double(attoseconds) / 1e15
  }
}
