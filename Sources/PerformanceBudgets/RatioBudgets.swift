import Foundation

/// Which way a ratio budget bounds its ratio.
public enum BudgetDirection: String, Sendable, Equatable {
  /// The ratio may be at most the bound.
  case atMost = "at-most"
  /// The ratio must be at least the bound.
  case atLeast = "at-least"

  /// How the output names it.
  var phrase: String {
    switch self {
    case .atMost: "at most"
    case .atLeast: "at least"
    }
  }
}

/// A ratio budget of record 0028: the ratio `numerator / denominator` of two numbers measured in
/// the same session, named as the measurements' JSON lines name them, stays within `bound`.
public struct RatioBudget: Sendable, Equatable {
  public var id: String
  /// The row of the record's budget table it implements.
  public var row: String
  public var direction: BudgetDirection
  public var bound: Double
  public var numerator: String
  public var denominator: String

  public init(
    id: String, row: String, direction: BudgetDirection, bound: Double, numerator: String,
    denominator: String
  ) {
    self.id = id
    self.row = row
    self.direction = direction
    self.bound = bound
    self.numerator = numerator
    self.denominator = denominator
  }

  /// Whether `ratio` is within the budget; a ratio on the bound is.
  public func allows(_ ratio: Double) -> Bool {
    switch direction {
    case .atMost: ratio <= bound
    case .atLeast: ratio >= bound
    }
  }
}

/// The budget table or a measurement file cannot be read as such.
public struct BudgetInputError: Error, Equatable, CustomStringConvertible {
  public var description: String

  public init(_ description: String) {
    self.description = description
  }
}

/// The budget table (docs/performance-budgets.txt): one budget per line, its fields separated by
/// spaces or tabs (`id row direction bound numerator denominator`); blank lines and lines
/// starting with `#` are skipped.
public enum BudgetTable {
  public static func parse(_ text: String, source: String = "budget table") throws
    -> [RatioBudget]
  {
    var budgets: [RatioBudget] = []
    for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false)
      .enumerated()
    {
      let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
      let place = "\(source):\(index + 1)"
      let fields = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
      guard fields.count == 6 else {
        throw BudgetInputError(
          "\(place): expected 6 fields (id row direction bound numerator denominator), found "
            + "\(fields.count)")
      }
      guard let direction = BudgetDirection(rawValue: fields[2]) else {
        throw BudgetInputError(
          "\(place): direction must be at-most or at-least, not \(fields[2])")
      }
      guard let bound = Double(fields[3]), bound.isFinite, bound > 0 else {
        throw BudgetInputError("\(place): bound must be a positive number, not \(fields[3])")
      }
      if budgets.contains(where: { $0.id == fields[0] }) {
        throw BudgetInputError("\(place): budget \(fields[0]) is listed twice")
      }
      budgets.append(
        RatioBudget(
          id: fields[0], row: fields[1], direction: direction, bound: bound,
          numerator: fields[4], denominator: fields[5]))
    }
    return budgets
  }
}

/// A measured number of a JSON line.
public struct MeasuredNumber: Sendable, Equatable {
  public var value: Double
  public var unit: String

  public init(value: Double, unit: String) {
    self.value = value
    self.unit = unit
  }
}

/// The measurements' JSON lines: one object per line, `{"name":…,"value":…,"unit":…}`.
public enum MeasurementLines {
  private struct Line: Decodable {
    var name: String
    var value: Double
    var unit: String?
  }

  /// Reads `text` into `numbers`. A name read again replaces what was read before: the last
  /// line wins, so a re-measure appended after the first run (or given in a later file) is the
  /// one compared. Blank lines are skipped; any other line that is not such an object is an
  /// error, never skipped.
  public static func read(
    _ text: String, source: String, into numbers: inout [String: MeasuredNumber]
  ) throws {
    let decoder = JSONDecoder()
    for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false)
      .enumerated()
    {
      let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty { continue }
      guard let decoded = try? decoder.decode(Line.self, from: Data(trimmed.utf8)) else {
        throw BudgetInputError(
          "\(source):\(index + 1): not a measurement's JSON line: \(trimmed.prefix(120))")
      }
      numbers[decoded.name] = MeasuredNumber(value: decoded.value, unit: decoded.unit ?? "")
    }
  }

  public static func parse(_ text: String, source: String = "input") throws
    -> [String: MeasuredNumber]
  {
    var numbers: [String: MeasuredNumber] = [:]
    try read(text, source: source, into: &numbers)
    return numbers
  }
}

/// A budget compared with the measured numbers.
public struct BudgetResult: Sendable, Equatable {
  public enum Status: String, Sendable, Equatable {
    case pass = "PASS"
    /// The ratio is outside its bound.
    case fail = "FAIL"
    /// A number the ratio needs was not measured.
    case missing = "MISSING"
    /// The ratio cannot be computed: the denominator is not positive, or the units differ.
    case invalid = "INVALID"
  }

  public var budget: RatioBudget
  public var numerator: MeasuredNumber?
  public var denominator: MeasuredNumber?
  public var ratio: Double?
  public var status: Status

  /// Only a ratio within its bound passes; a missing or invalid number never does.
  public var passed: Bool { status == .pass }

  public init(budget: RatioBudget, in numbers: [String: MeasuredNumber]) {
    self.budget = budget
    numerator = numbers[budget.numerator]
    denominator = numbers[budget.denominator]
    guard let numerator, let denominator else {
      status = .missing
      return
    }
    guard numerator.unit == denominator.unit, numerator.value.isFinite,
      denominator.value.isFinite, denominator.value > 0
    else {
      status = .invalid
      return
    }
    let ratio = numerator.value / denominator.value
    self.ratio = ratio
    status = budget.allows(ratio) ? .pass : .fail
  }

  /// What the output says after the result.
  var detail: String {
    switch status {
    case .pass, .fail:
      "\(Self.format(numerator)) / \(Self.format(denominator))"
    case .missing:
      "not measured: "
        + [(budget.numerator, numerator), (budget.denominator, denominator)]
        .filter { $0.1 == nil }.map(\.0).joined(separator: ", ")
    case .invalid:
      "cannot divide \(Self.format(numerator)) by \(Self.format(denominator))"
    }
  }

  static func format(_ number: MeasuredNumber?) -> String {
    guard let number else { return "?" }
    return number.unit.isEmpty
      ? format(number.value) : "\(format(number.value)) \(number.unit)"
  }

  /// Three decimals below 10,000, none above.
  static func format(_ value: Double) -> String {
    abs(value) >= 10_000 ? String(format: "%.0f", value) : String(format: "%.3f", value)
  }
}

/// The comparison's printed table.
public enum BudgetReport {
  public static func render(_ results: [BudgetResult]) -> String {
    let header = ["row", "budget", "ratio", "bound", "result", "numerator / denominator"]
    let rows =
      [header]
      + results.map { result in
        [
          result.budget.row, result.budget.id, result.ratio.map(BudgetResult.format) ?? "-",
          "\(result.budget.direction.phrase) \(boundText(result.budget.bound))",
          result.status.rawValue, result.detail,
        ]
      }
    let widths = (0..<header.count).map { column in rows.map { $0[column].count }.max() ?? 0 }
    var lines = rows.map { row in
      row.enumerated().map { column, cell in
        column == row.count - 1
          ? cell : cell.padding(toLength: widths[column], withPad: " ", startingAt: 0)
      }.joined(separator: "  ")
    }
    let broken = results.filter { !$0.passed }.count
    lines.append(
      "\(results.count) ratio budgets checked: \(results.count - broken) passed, \(broken) "
        + "broken or not measured.")
    return lines.joined(separator: "\n") + "\n"
  }

  /// A bound as the table gives it: 2 or 2.8, not 2.000.
  static func boundText(_ bound: Double) -> String {
    bound == bound.rounded() && abs(bound) < 1e15 ? String(Int(bound)) : "\(bound)"
  }
}
