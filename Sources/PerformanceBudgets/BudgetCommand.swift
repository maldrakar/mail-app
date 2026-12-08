import Foundation

/// The comparison command: reads the measurements' JSON lines and the budget table, prints each
/// ratio with its bound and whether it holds, and exits non-zero when one is broken or cannot be
/// computed. Everything but the process's own input and output is here, so that it is tested.
public enum BudgetCommand {
  public static let usage = """
    usage: performance-budgets [--budgets PATH] [--only PREFIX] [--recheck PATH] [--failed PATH]
                               FILE...

    Compares the ratio budgets of record 0028 with the measurements' JSON lines in FILE...
    (read in order; a name given again replaces what was read before, so the last line wins).
      --budgets PATH  the budget table (default: docs/performance-budgets.txt)
      --only PREFIX   check only the budgets whose two names start with PREFIX (store., sync.)
      --recheck PATH  check only the budgets whose ids PATH lists, one per line (a list
                      written by --failed: after a re-measure, what failed the first time)
      --failed PATH   write the ids of the budgets that did not pass to PATH, one per line
    Exit status: 0 every budget checked passed; 1 one is broken, or a number it needs is missing
    or not a positive number in the same unit; 2 wrong arguments or unreadable input.

    """

  public static let defaultBudgets = "docs/performance-budgets.txt"

  /// What a run printed and how it ended.
  public struct Outcome: Sendable, Equatable {
    public var output: String
    public var errors: String
    public var status: Int32
  }

  public static func run(_ arguments: [String]) -> Outcome {
    var budgetsPath = defaultBudgets
    var prefix: String?
    var recheckPath: String?
    var failedPath: String?
    var files: [String] = []
    var remaining = arguments[...]
    while let argument = remaining.popFirst() {
      switch argument {
      case "--budgets", "--only", "--recheck", "--failed":
        guard let value = remaining.popFirst() else {
          return usageError("\(argument) needs a value")
        }
        switch argument {
        case "--budgets": budgetsPath = value
        case "--only": prefix = value
        case "--recheck": recheckPath = value
        default: failedPath = value
        }
      case "-h", "--help":
        return Outcome(output: usage, errors: "", status: 0)
      default:
        if argument.hasPrefix("-") { return usageError("unknown option \(argument)") }
        files.append(argument)
      }
    }
    if files.isEmpty { return usageError("no measurement file given") }

    do {
      var budgets = try BudgetTable.parse(read(budgetsPath), source: budgetsPath)
      if let prefix {
        budgets = budgets.filter {
          $0.numerator.hasPrefix(prefix) && $0.denominator.hasPrefix(prefix)
        }
      }
      if let recheckPath {
        let ids = try read(recheckPath).split(whereSeparator: \.isNewline)
          .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let unknown = ids.first(where: { id in !budgets.contains { $0.id == id } }) {
          throw BudgetInputError("\(recheckPath): no budget \(unknown) among those checked")
        }
        budgets = budgets.filter { ids.contains($0.id) }
      }
      // Nothing to check must not read as a pass.
      if budgets.isEmpty { throw BudgetInputError("no budget to check") }

      var numbers: [String: MeasuredNumber] = [:]
      for file in files {
        try MeasurementLines.read(read(file), source: file, into: &numbers)
      }
      let results = budgets.map { BudgetResult(budget: $0, in: numbers) }
      if let failedPath {
        let failed = results.filter { !$0.passed }.map { $0.budget.id + "\n" }.joined()
        try write(failed, to: failedPath)
      }
      return Outcome(
        output: BudgetReport.render(results), errors: "",
        status: results.allSatisfy(\.passed) ? 0 : 1)
    } catch {
      return Outcome(output: "", errors: "performance-budgets: \(error)\n", status: 2)
    }
  }

  private static func usageError(_ message: String) -> Outcome {
    Outcome(output: "", errors: "performance-budgets: \(message)\n\n\(usage)", status: 2)
  }

  private static func read(_ path: String) throws -> String {
    guard let data = FileManager.default.contents(atPath: path) else {
      throw BudgetInputError("\(path): cannot be read")
    }
    guard let text = String(data: data, encoding: .utf8) else {
      throw BudgetInputError("\(path): not UTF-8 text")
    }
    return text
  }

  private static func write(_ text: String, to path: String) throws {
    do {
      try Data(text.utf8).write(to: URL(filePath: path))
    } catch {
      throw BudgetInputError("\(path): cannot be written (\(error))")
    }
  }
}
