import Foundation
import MailTrace

/// The measured numbers: timings as median and 95th percentile in milliseconds, and single
/// values.
public struct MeasurementReport: Sendable {
  public struct Row: Sendable {
    public var name: String
    public var value: Double
    public var p95: Double?
    public var unit: String
    public var samples: Int?
  }

  /// What every name starts with (`store.c100000`).
  public let prefix: String
  public private(set) var rows: [Row] = []

  public init(prefix: String) {
    self.prefix = prefix
  }

  /// The file named by `MAIL_MEASURE_OUTPUT`, if one is named: where the measurements append
  /// their JSON lines.
  public static var requestedOutput: String? {
    guard let output = ProcessInfo.processInfo.environment["MAIL_MEASURE_OUTPUT"],
      !output.isEmpty
    else { return nil }
    return output
  }

  public mutating func timing(_ name: String, _ times: [Duration]) {
    let sorted = times.sorted()
    guard !sorted.isEmpty else { return }
    let p95 = sorted[Int((Double(sorted.count) * 0.95).rounded(.up)) - 1]
    rows.append(
      Row(
        name: "\(prefix).\(name)", value: sorted[(sorted.count - 1) / 2].milliseconds,
        p95: p95.milliseconds,
        unit: "ms", samples: sorted.count))
  }

  public mutating func value(_ name: String, _ value: Double, unit: String) {
    rows.append(Row(name: "\(prefix).\(name)", value: value, unit: unit))
  }

  /// One line per row: name, median (or value), p95, unit, samples.
  public func table(title: String) -> String {
    let width = rows.map(\.name.count).max() ?? 0
    func cell(_ text: String, _ width: Int) -> String {
      String(repeating: " ", count: max(width - text.count, 0)) + text
    }
    var lines = [
      title,
      "name".padding(toLength: width, withPad: " ", startingAt: 0) + cell("median/value", 14)
        + cell("p95", 11) + "  unit   n",
    ]
    for row in rows {
      lines.append(
        row.name.padding(toLength: width, withPad: " ", startingAt: 0)
          + cell(MeasurementLine.format(row.value), 14)
          + cell(row.p95.map(MeasurementLine.format) ?? "", 11) + "  "
          + row.unit.padding(toLength: 6, withPad: " ", startingAt: 0)
          + cell(row.samples.map(String.init) ?? "", 4))
    }
    return lines.joined(separator: "\n")
  }

  /// The measured numbers as lines: a timing gives `.median` and `.p95`, a value its name as is.
  public var lines: [MeasurementLine] {
    rows.flatMap { row -> [MeasurementLine] in
      guard let p95 = row.p95 else {
        return [MeasurementLine(name: row.name, value: row.value, unit: row.unit)]
      }
      return [
        MeasurementLine(name: "\(row.name).median", value: row.value, unit: row.unit),
        MeasurementLine(name: "\(row.name).p95", value: p95, unit: row.unit),
      ]
    }
  }

  /// The JSON lines (``MeasurementLine/json``), without line breaks.
  public var jsonLines: [String] { lines.map(\.json) }

  /// The output file could not be created.
  public struct OutputFailed: Error {
    public var path: String
  }

  public func append(toFile path: String) throws {
    let data = Data(jsonLines.map { $0 + "\n" }.joined().utf8)
    // `createFile` is not `@discardableResult` in swift-corelibs-foundation.
    if !FileManager.default.fileExists(atPath: path),
      !FileManager.default.createFile(atPath: path, contents: nil)
    {
      throw OutputFailed(path: path)
    }
    let handle = try FileHandle(forWritingTo: URL(filePath: path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
  }

  /// Appends the JSON lines to ``requestedOutput``, if a file is named.
  public func appendToRequestedOutput() throws {
    if let output = Self.requestedOutput { try append(toFile: output) }
  }
}

extension Duration {
  public var seconds: Double {
    Double(components.seconds) + Double(components.attoseconds) / 1e18
  }

  public var milliseconds: Double { seconds * 1_000 }
}

/// Runs `body` away from the caller's actor and times it there, so that work queued on the
/// main actor (a list taking new rows) does not count.
@concurrent public func timed<Value: Sendable>(
  _ body: @Sendable () async throws -> Value
) async throws -> (value: Value, start: ContinuousClock.Instant, duration: Duration) {
  let start = ContinuousClock.now
  let value = try await body()
  return (value, start, start.duration(to: .now))
}
