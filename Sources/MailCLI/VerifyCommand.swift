import ArgumentParser
import Foundation
import MailEngine
import MailModel
import MailProvider

struct VerifyCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "verify",
    abstract: "Check that every mailbox's local copy matches the server right now.",
    discussion: """
      Compares, for each mailbox, the number of messages stored locally with the number on the \
      server (and, with --deep, the sets of message UIDs). Read-only towards the server. Exit \
      status 3 when a mailbox does not match; 1 or 2 when an account could not be checked. \
      Mail that arrives while it runs can show as a mismatch; sync and check again.
      """)

  @OptionGroup var global: GlobalOptions

  @Option(help: "Check only this account: its ID (or a prefix of it), address or name.")
  var account: String?

  @Flag(help: "Compare the sets of message UIDs too, not only the counts.")
  var deep = false

  struct MailboxResult: Encodable {
    var path: String
    var role: String
    var result: String
    var localMessages: Int?
    var serverMessages: Int?
    var missingLocally: Int?
    var extraLocally: Int?
    var differences: [String]
  }

  struct AccountResult: Encodable {
    var account: JSONOutput.AccountInfo
    var result: String
    var error: JSONOutput.ErrorInfo?
    var mailboxes: [MailboxResult]
  }

  struct Document: Encodable {
    var result: String
    var deep: Bool
    var accounts: [AccountResult]
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let database = try context.openDatabase()
    let accounts = try AccountSelection.select(account, from: try await database.accounts())
    guard !accounts.isEmpty else {
      if context.json {
        context.print(JSONOutput.document(Document(result: "match", deep: deep, accounts: [])))
      } else {
        context.note("No accounts. Add one with `\(AppIdentity.name) account add`.")
      }
      return ExitStatus.success
    }
    let store = try context.credentialStore()
    let engine = context.engine(database: database, store: store)

    var results: [AccountResult] = []
    var errorStatus: Int32?
    for account in accounts {
      context.note("Checking \(TextWidth.sanitize(account.emailAddress))...")
      do {
        let comparison = try await engine.compareWithServer(
          account.id, provider: context.provider(for: account, store: store), deep: deep)
        results.append(
          AccountResult(
            account: JSONOutput.AccountInfo(account),
            result: comparison.matches ? "match" : "mismatch", error: nil,
            mailboxes: comparison.mailboxes.map(Self.result)))
      } catch let error as MailProviderError {
        let failure = CLIError.provider(
          error, server: "\(account.incoming.host):\(account.incoming.port)",
          hint: AccountChecks.preset(of: account)?.signInHint)
        errorStatus = errorStatus ?? failure.exitStatus
        results.append(
          AccountResult(
            account: JSONOutput.AccountInfo(account), result: "error",
            error: JSONOutput.ErrorInfo(code: failure.code.rawValue, message: failure.message),
            mailboxes: []))
      }
    }

    let mismatched = results.flatMap(\.mailboxes).filter { $0.result != "match" }.count
    let overall =
      errorStatus != nil
      ? "error"
      : (mismatched > 0 || results.contains { $0.result == "mismatch" } ? "mismatch" : "match")
    let status = errorStatus ?? (overall == "mismatch" ? ExitStatus.mismatch : ExitStatus.success)

    if context.json {
      context.print(JSONOutput.document(Document(result: overall, deep: deep, accounts: results)))
      return status
    }
    for (index, result) in results.enumerated() {
      if index > 0 { context.printLine() }
      context.printLine(
        Style.bold.apply(TextWidth.sanitize(result.account.email), enabled: context.colors))
      if let error = result.error {
        context.printLine(
          "  " + Style.red.apply("error", enabled: context.colors) + ": "
            + TextWidth.sanitize(error.message))
        continue
      }
      var columns: [Table.Column] = [
        .init(header: "MAILBOX", flexible: true, minimum: 10), .init(header: "ROLE"),
        .init(header: "LOCAL", alignRight: true), .init(header: "SERVER", alignRight: true),
      ]
      if deep {
        columns += [
          .init(header: "MISSING", alignRight: true), .init(header: "EXTRA", alignRight: true),
        ]
      }
      columns.append(.init(header: "RESULT", flexible: true, minimum: 8))
      var table = Table(columns: columns)
      for mailbox in result.mailboxes {
        var row = [
          Cell(mailbox.path), Cell(mailbox.role == "none" ? "" : mailbox.role),
          Cell(mailbox.localMessages.map(String.init) ?? "-"),
          Cell(mailbox.serverMessages.map(String.init) ?? "-"),
        ]
        if deep {
          row += [
            Cell(mailbox.missingLocally.map(String.init) ?? "-"),
            Cell(mailbox.extraLocally.map(String.init) ?? "-"),
          ]
        }
        row.append(
          mailbox.result == "match"
            ? Cell("match", .green)
            : Cell(
              "mismatch: " + mailbox.differences.map(Self.describe).joined(separator: ", "), .red))
        table.append(row)
      }
      context.print(
        table.render(width: context.terminal.width, indent: "  ", colors: context.colors))
    }
    context.printLine()
    let total = results.flatMap(\.mailboxes).count
    switch overall {
    case "match":
      context.printLine(
        Style.green.apply("All \(total) mailboxes match the server.", enabled: context.colors))
    case "mismatch":
      context.printLine(
        Style.red.apply(
          "\(mismatched) of \(total) mailboxes do not match the server.", enabled: context.colors))
    default:
      let failed = results.filter { $0.result == "error" }.count
      context.printLine(
        Style.red.apply(
          "\(failed) of \(results.count) accounts could not be checked"
            + (mismatched > 0 ? "; \(mismatched) mailboxes do not match." : "."),
          enabled: context.colors))
    }
    return status
  }

  static func result(_ comparison: MailboxComparison) -> MailboxResult {
    MailboxResult(
      path: comparison.path, role: comparison.role.rawValue,
      result: comparison.matches ? "match" : "mismatch", localMessages: comparison.storedCount,
      serverMessages: comparison.serverCount, missingLocally: comparison.missingLocally,
      extraLocally: comparison.extraLocally, differences: comparison.differences.map(\.rawValue))
  }

  static func describe(_ difference: String) -> String {
    switch difference {
    case "missingLocally": "not stored locally"
    case "missingOnServer": "not on the server"
    case "countDiffers": "counts differ"
    case "validityDiffers": "mailbox was reset on the server"
    case "uidsDiffer": "UIDs differ"
    default: difference
    }
  }
}
