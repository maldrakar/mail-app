import Foundation
import PerformanceBudgets
import Testing

/// The comparison of the ratio budgets with measured JSON lines, on small files written here:
/// nothing is measured.
@Suite struct BudgetCommandTests {
  /// A table with one budget of each direction.
  static let table = """
    # A comment, then a blank line.

    settled  1  at-most   2.8  store.c100.settled.pages_50.median  store.c100.settled.pages_1.median
    rate     1  at-least  0.6  store.c100.rate.pages_50            store.c100.rate.pages_1
    """

  static func line(_ name: String, _ value: Double, _ unit: String) -> String {
    "{\"name\":\"\(name)\",\"value\":\(value),\"unit\":\"\(unit)\"}"
  }

  /// Settled 3.6 against 3.0 ms (1.2 times), rate 33,000 against 35,000 /s (0.943 times).
  static let passing = [
    line("store.c100.settled.pages_50.median", 3.6, "ms"),
    line("store.c100.settled.pages_1.median", 3.0, "ms"),
    line("store.c100.rate.pages_50", 33_000, "per_s"),
    line("store.c100.rate.pages_1", 35_000, "per_s"),
    line("store.c100.something.else", 1, "ms"),
  ]

  /// A temporary directory with the table and the given files, removed afterwards.
  final class Files {
    let directory: URL

    init(table: String = BudgetCommandTests.table, files: [String: String]) throws {
      directory = FileManager.default.temporaryDirectory.appending(
        path: "BudgetCommandTests-\(UUID().uuidString)", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try write(table, "budgets.txt")
      for (name, text) in files { try write(text, name) }
    }

    deinit {
      try? FileManager.default.removeItem(at: directory)
    }

    func write(_ text: String, _ name: String) throws {
      try Data(text.utf8).write(to: directory.appending(path: name))
    }

    func path(_ name: String) -> String {
      directory.appending(path: name).path(percentEncoded: false)
    }

    func read(_ name: String) throws -> String {
      String(decoding: try Data(contentsOf: directory.appending(path: name)), as: UTF8.self)
    }

    func run(_ arguments: [String]) -> BudgetCommand.Outcome {
      BudgetCommand.run(["--budgets", path("budgets.txt")] + arguments)
    }
  }

  /// The output line of budget `id`.
  static func row(_ id: String, in output: String) -> String? {
    output.split(separator: "\n").map(String.init).first {
      $0.split(separator: " ").dropFirst().first.map(String.init) == id
    }
  }

  @Test func passingInputPrintsEveryRatioWithItsBoundAndExitsZero() throws {
    let files = try Files(files: ["run.jsonl": Self.passing.joined(separator: "\n") + "\n"])
    let outcome = files.run([files.path("run.jsonl")])
    #expect(outcome.status == 0)
    #expect(outcome.errors == "")
    let settled = try #require(Self.row("settled", in: outcome.output))
    #expect(settled.contains("1.200"))
    #expect(settled.contains("at most 2.8"))
    #expect(settled.contains("PASS"))
    #expect(settled.contains("3.600 ms / 3.000 ms"))
    let rate = try #require(Self.row("rate", in: outcome.output))
    #expect(rate.contains("0.943"))
    #expect(rate.contains("at least 0.6"))
    #expect(rate.contains("PASS"))
    #expect(outcome.output.contains("2 ratio budgets checked: 2 passed, 0 broken"))
  }

  @Test func anAtMostRatioAboveItsBoundFails() throws {
    let lines = Self.passing + [Self.line("store.c100.settled.pages_50.median", 8.5, "ms")]
    let files = try Files(files: ["run.jsonl": lines.joined(separator: "\n")])
    let outcome = files.run(["--failed", files.path("failed.txt"), files.path("run.jsonl")])
    #expect(outcome.status == 1)
    #expect(try #require(Self.row("settled", in: outcome.output)).contains("2.833"))
    #expect(try #require(Self.row("settled", in: outcome.output)).contains("FAIL"))
    #expect(try #require(Self.row("rate", in: outcome.output)).contains("PASS"))
    #expect(try files.read("failed.txt") == "settled\n")
  }

  @Test func anAtLeastRatioBelowItsBoundFails() throws {
    let lines = Self.passing + [Self.line("store.c100.rate.pages_50", 20_000, "per_s")]
    let files = try Files(files: ["run.jsonl": lines.joined(separator: "\n")])
    let outcome = files.run(["--failed", files.path("failed.txt"), files.path("run.jsonl")])
    #expect(outcome.status == 1)
    #expect(try #require(Self.row("rate", in: outcome.output)).contains("0.571"))
    #expect(try #require(Self.row("rate", in: outcome.output)).contains("FAIL"))
    #expect(try #require(Self.row("settled", in: outcome.output)).contains("PASS"))
    #expect(try files.read("failed.txt") == "rate\n")
  }

  @Test func aRatioOnItsBoundPasses() {
    let atMost = RatioBudget(
      id: "a", row: "1", direction: .atMost, bound: 2, numerator: "n", denominator: "d")
    let atLeast = RatioBudget(
      id: "b", row: "1", direction: .atLeast, bound: 0.5, numerator: "n", denominator: "d")
    #expect(atMost.allows(2))
    #expect(!atMost.allows(2.0001))
    #expect(atLeast.allows(0.5))
    #expect(!atLeast.allows(0.4999))
  }

  @Test func aMissingNumberFailsAndIsNamed() throws {
    let lines = Self.passing.filter { !$0.contains("rate.pages_1\"") }
    let files = try Files(files: ["run.jsonl": lines.joined(separator: "\n")])
    let outcome = files.run(["--failed", files.path("failed.txt"), files.path("run.jsonl")])
    #expect(outcome.status == 1)
    let rate = try #require(Self.row("rate", in: outcome.output))
    #expect(rate.contains("MISSING"))
    #expect(rate.contains("not measured: store.c100.rate.pages_1"))
    #expect(!rate.contains("PASS"))
    #expect(try files.read("failed.txt") == "rate\n")
  }

  @Test func anEmptyFileFailsEveryBudget() throws {
    let files = try Files(files: ["run.jsonl": ""])
    let outcome = files.run([files.path("run.jsonl")])
    #expect(outcome.status == 1)
    #expect(outcome.output.contains("0 passed, 2 broken"))
  }

  @Test func aDenominatorOfZeroOrAnotherUnitIsInvalid() throws {
    let lines =
      Self.passing + [
        Self.line("store.c100.settled.pages_1.median", 0, "ms"),
        Self.line("store.c100.rate.pages_1", 35, "count"),
      ]
    let files = try Files(files: ["run.jsonl": lines.joined(separator: "\n")])
    let outcome = files.run([files.path("run.jsonl")])
    #expect(outcome.status == 1)
    #expect(try #require(Self.row("settled", in: outcome.output)).contains("INVALID"))
    #expect(try #require(Self.row("rate", in: outcome.output)).contains("INVALID"))
  }

  /// The last line of a name wins, within a file and across files, so that a re-measure
  /// appended after the first run, or given in a later file, is the one compared.
  @Test func aDuplicatedNameTakesItsLastLine() throws {
    let broken = Self.line("store.c100.settled.pages_50.median", 9, "ms")
    let remeasured = Self.line("store.c100.settled.pages_50.median", 3.3, "ms")
    let files = try Files(files: [
      "appended.jsonl": ([broken] + Self.passing + [remeasured]).joined(separator: "\n"),
      "first.jsonl": (Self.passing + [broken]).joined(separator: "\n"),
      "second.jsonl": remeasured,
    ])
    let appended = files.run([files.path("appended.jsonl")])
    #expect(appended.status == 0)
    #expect(try #require(Self.row("settled", in: appended.output)).contains("1.100"))
    let twoFiles = files.run([files.path("first.jsonl"), files.path("second.jsonl")])
    #expect(twoFiles.status == 0)
    #expect(try #require(Self.row("settled", in: twoFiles.output)).contains("1.100"))
    let reversed = files.run([files.path("second.jsonl"), files.path("first.jsonl")])
    #expect(reversed.status == 1)
  }

  @Test func onlyChecksTheBudgetsWhoseNamesHaveThePrefix() throws {
    let table = Self.table + "\nsync  4  at-least  0.5  sync.c50.rate  sync.c5.rate\n"
    let files = try Files(
      table: table, files: ["run.jsonl": Self.passing.joined(separator: "\n")])
    let store = files.run(["--only", "store.", files.path("run.jsonl")])
    #expect(store.status == 0)
    #expect(Self.row("sync", in: store.output) == nil)
    let all = files.run([files.path("run.jsonl")])
    #expect(all.status == 1)
    #expect(try #require(Self.row("sync", in: all.output)).contains("MISSING"))
    let none = files.run(["--only", "nothing.", files.path("run.jsonl")])
    #expect(none.status == 2)
    #expect(none.errors.contains("no budget to check"))
  }

  /// After a re-measure only what failed the first time is judged again: a budget counts as
  /// broken only if it is outside its bound twice.
  @Test func recheckJudgesOnlyTheListedBudgets() throws {
    let first = Self.passing + [Self.line("store.c100.settled.pages_50.median", 9, "ms")]
    let second = Self.passing + [Self.line("store.c100.rate.pages_50", 1, "per_s")]
    let files = try Files(files: [
      "first.jsonl": first.joined(separator: "\n"),
      "second.jsonl": second.joined(separator: "\n"),
      "unknown.txt": "settled\nnone\n",
    ])
    let firstRun = files.run(["--failed", files.path("failed.txt"), files.path("first.jsonl")])
    #expect(firstRun.status == 1)
    let recheck = files.run(["--recheck", files.path("failed.txt"), files.path("second.jsonl")])
    #expect(recheck.status == 0)
    #expect(Self.row("rate", in: recheck.output) == nil)
    #expect(try #require(Self.row("settled", in: recheck.output)).contains("PASS"))
    let stillBroken = files.run([
      "--recheck", files.path("failed.txt"), files.path("first.jsonl"),
    ])
    #expect(stillBroken.status == 1)
    let unknown = files.run(["--recheck", files.path("unknown.txt"), files.path("first.jsonl")])
    #expect(unknown.status == 2)
    #expect(unknown.errors.contains("no budget none"))
  }

  @Test func unreadableInputIsAnErrorNotAPass() throws {
    let files = try Files(files: [
      "garbled.jsonl": Self.passing.joined(separator: "\n") + "\n{\"name\":\"x\",\"val",
      "badtable.txt": "settled  1  below  2.8  a  b\n",
    ])
    let garbled = files.run([files.path("garbled.jsonl")])
    #expect(garbled.status == 2)
    #expect(garbled.errors.contains("garbled.jsonl:6"))
    let absent = files.run([files.path("absent.jsonl")])
    #expect(absent.status == 2)
    let badTable = BudgetCommand.run([
      "--budgets", files.path("badtable.txt"), files.path("garbled.jsonl"),
    ])
    #expect(badTable.status == 2)
    #expect(badTable.errors.contains("at-most or at-least"))
    #expect(files.run([]).status == 2)
    #expect(files.run(["--bogus", files.path("garbled.jsonl")]).status == 2)
  }

  @Test func theTableRejectsADuplicatedIdAndABadBound() {
    #expect(throws: BudgetInputError.self) {
      try BudgetTable.parse("a 1 at-most 2 n d\na 2 at-most 2 n d\n")
    }
    #expect(throws: BudgetInputError.self) { try BudgetTable.parse("a 1 at-most 0 n d\n") }
    #expect(throws: BudgetInputError.self) { try BudgetTable.parse("a 1 at-most 2 n\n") }
  }

  /// The repository's table: every ratio row of record 0028, at the record's sizes.
  @Test func theRepositoryTableHoldsTheRecordsRatioBudgets() throws {
    let path = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appending(path: BudgetCommand.defaultBudgets)
    let budgets = try BudgetTable.parse(String(contentsOf: path, encoding: .utf8))
    let summary = budgets.map {
      "\($0.row) \($0.direction.rawValue) \($0.bound) \($0.numerator) \($0.denominator)"
    }
    #expect(
      summary == [
        "1 at-most 2.8 store.c100000.write.header.pages_50.settled.median "
          + "store.c100000.write.header.pages_1.settled.median",
        "1 at-most 2.8 store.c100000.write.flag.pages_50.settled.median "
          + "store.c100000.write.flag.pages_1.settled.median",
        "1 at-least 0.6 store.c100000.write.batch_1000.pages_50.rate "
          + "store.c100000.write.batch_1000.pages_1.rate",
        "2 at-most 2.0 store.c100000.write.header.pages_50.commit.median "
          + "store.c100000.write.header.pages_0.commit.median",
        "3 at-most 2.0 store.c100000.deep_page.median store.c100000.first_page.median",
        "4 at-least 0.5 sync.c50000.m5.first.rate sync.c5000.m5.first.rate",
        "4 at-least 0.5 sync.c50000.m5.bodies.rate sync.c5000.m5.bodies.rate",
      ])
  }
}
