import ArgumentParser
import Foundation
import MailEngine
import MailModel
import MailProvider
import MailStore
import MailSync

struct SyncCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "sync",
    abstract: "Bring the local copy of the accounts up to date with their servers.",
    discussion: """
      Without --watch: one pass over every mailbox of every account (or of --account), then \
      exit. Exit status 0 when every account synced, 2 when one needs attention (for example \
      a rejected password), 1 when one failed (for example no network), 130 when interrupted.

      With --watch: keep syncing every --interval seconds until interrupted (Ctrl-C or \
      SIGTERM); the store is left consistent and the next run resumes where this one stopped.
      """)

  @OptionGroup var global: GlobalOptions

  @Option(help: "Sync only this account: its ID (or a prefix of it), address or name.")
  var account: String?

  @Flag(help: "Keep running and sync periodically until interrupted.")
  var watch = false

  @Option(help: "With --watch: seconds between the end of one sync and the start of the next.")
  var interval = 300

  mutating func validate() throws {
    guard interval >= 1 else { throw ValidationError("--interval must be at least 1 second.") }
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let (database, lock) = try context.openDatabaseForWriting()
    defer { withExtendedLifetime(lock) {} }
    let listed = try AccountSelection.select(account, from: try await database.accounts())
    guard !listed.isEmpty else { return Self.noAccounts(context) }
    let store = try context.credentialStore()
    let engine = context.engine(
      database: database, store: store,
      policy: SyncPolicy(periodicInterval: .seconds(interval)))

    // Subscribe before starting, so no change is missed.
    let updates = engine.statusUpdates()
    let interrupts = context.environment.interrupts()
    // An account removed since it was listed does not start; one pass waits only for those
    // that did, or it would wait for ever.
    let ids = try await engine.start(only: Set(listed.map(\.id)))
    let targets = listed.filter { ids.contains($0.id) }
    guard !targets.isEmpty else {
      await engine.stop()
      return Self.noAccounts(context)
    }
    let reporter = SyncReporter(
      context: context, accounts: targets, database: database, store: store, watch: watch)
    let watch = watch
    // No shortcut when a pass has already ended: the updates subscribed above deliver it, and
    // the report needs that status (after `stop()` every account shows as stopped).
    let outcome = await withTaskGroup(of: Outcome?.self) { group in
      group.addTask {
        for await status in updates {
          await reporter.update(status)
          if !watch, Self.passFinished(status, ids) {
            return .finished(status)
          }
        }
        return nil
      }
      group.addTask {
        for await _ in interrupts { return .interrupted }
        return nil
      }
      var result: Outcome = .interrupted
      while let next = await group.next() {
        if let next {
          result = next
          break
        }
      }
      group.cancelAll()
      return result
    }
    // Returns once every account has stopped; every batch already written is consistent.
    await engine.stop()
    switch outcome {
    case .finished(let status):
      return await reporter.finish(status, interrupted: false)
    case .interrupted:
      return await reporter.finish(engine.status, interrupted: true)
    }
  }

  private enum Outcome: Sendable {
    case finished(SyncStatus)
    case interrupted
  }

  /// Whether every account of `ids` has finished a pass.
  static func passFinished(_ status: SyncStatus, _ ids: Set<AccountID>) -> Bool {
    ids.allSatisfy { (status.accounts[$0]?.finishedPasses ?? 0) >= 1 }
  }

  private static func noAccounts(_ context: CommandContext) -> Int32 {
    context.note("No accounts. Add one with `\(AppIdentity.name) account add`.")
    if context.json {
      context.print(
        JSONOutput.line(SyncReporter.Summary(result: "ok", exitCode: 0, accounts: [])))
    }
    return ExitStatus.success
  }
}

/// Shows sync as it happens: a live block on a terminal, one line per event otherwise, or
/// JSON lines.
actor SyncReporter {
  private enum Mode {
    case live, lines, json
  }

  private let context: CommandContext
  private let accounts: [Account]
  private let database: MailDatabase
  private let store: ObservedCredentialStore
  private let watch: Bool
  private let mode: Mode
  private var previous: [AccountID: AccountSyncStatus] = [:]
  private var liveLines = 0
  private var lastDrawn: [[Cell]] = []

  init(
    context: CommandContext, accounts: [Account], database: MailDatabase,
    store: ObservedCredentialStore, watch: Bool
  ) {
    self.context = context
    self.accounts = accounts
    self.database = database
    self.store = store
    self.watch = watch
    if context.json {
      mode = .json
    } else if context.terminal.cursorControl {
      mode = .live
    } else {
      mode = .lines
    }
  }

  // MARK: JSON shapes

  struct MailboxEvent: Encodable {
    var type = "mailbox"
    var account: String
    var email: String
    var mailbox: String
    var role: String
    var result: String
    var error: JSONOutput.ErrorInfo?
  }

  struct AccountResult: Encodable {
    var type: String?
    var account: String
    var email: String
    var result: String
    var mailboxes: Int
    var messages: Int
    var unread: Int
    var error: JSONOutput.ErrorInfo?
  }

  struct Summary: Encodable {
    var type = "summary"
    var result: String
    var exitCode: Int32
    var accounts: [AccountResult]
  }

  struct Stopped: Encodable {
    var type = "stopped"
  }

  // MARK: Updates

  func update(_ status: SyncStatus) async {
    for account in accounts {
      guard let current = status.accounts[account.id] else { continue }
      let before = previous[account.id]
      if mode != .live {
        reportMailboxEvents(account, current, before)
      }
      if current.finishedPasses > (before?.finishedPasses ?? 0) {
        await reportPass(account, current)
      }
      previous[account.id] = current
    }
    if mode == .live { drawLive(status) }
  }

  private func reportMailboxEvents(
    _ account: Account, _ current: AccountSyncStatus, _ before: AccountSyncStatus?
  ) {
    for mailbox in current.mailboxes {
      let old = before?.mailbox(mailbox.path)
      if let synced = mailbox.lastSuccessfulSync, synced != old?.lastSuccessfulSync {
        emitMailbox(account, mailbox, result: "synced", issue: nil)
      }
      switch mailbox.activity {
      case .failed(let issue) where old?.activity != mailbox.activity:
        emitMailbox(account, mailbox, result: "failed", issue: issue)
      case .needsAttention(let issue) where old?.activity != mailbox.activity:
        emitMailbox(account, mailbox, result: "needsAttention", issue: issue)
      default:
        break
      }
    }
  }

  private func emitMailbox(
    _ account: Account, _ mailbox: MailboxSyncStatus, result: String, issue: SyncIssue?
  ) {
    let error = issue.map { explain($0, account) }
    switch mode {
    case .json:
      context.print(
        JSONOutput.line(
          MailboxEvent(
            account: account.id.description, email: account.emailAddress, mailbox: mailbox.path,
            role: mailbox.role.rawValue, result: result,
            error: error.map { JSONOutput.ErrorInfo(code: $0.code.rawValue, message: $0.message) })
        ))
    case .lines:
      let what = error.map { "\(result == "failed" ? "failed" : "needs attention"): \($0.message)" }
      context.printLine("\(account.emailAddress): \(mailbox.path): \(what ?? "synced")")
    case .live:
      break
    }
  }

  private func reportPass(_ account: Account, _ status: AccountSyncStatus) async {
    let result = await accountResult(account, status)
    switch mode {
    case .json:
      var event = result
      event.type = "pass"
      context.print(JSONOutput.line(event))
    case .lines:
      context.printLine("\(account.emailAddress): \(describe(result))")
    case .live:
      break
    }
  }

  private func describe(_ result: AccountResult) -> String {
    switch result.result {
    case "ok":
      return "synced: \(result.mailboxes) mailboxes, \(result.messages) messages, "
        + "\(result.unread) unread"
    case "needsAttention":
      return "needs attention: \(result.error?.message ?? "")"
    default:
      return "failed: \(result.error?.message ?? "")"
    }
  }

  // MARK: Live view

  private func drawLive(_ status: SyncStatus) {
    var lines: [[Cell]] = []
    for account in accounts {
      let current = status.accounts[account.id] ?? AccountSyncStatus()
      lines.append([Cell(account.emailAddress)] + liveState(account, current))
    }
    guard lines != lastDrawn else { return }
    lastDrawn = lines
    var table = Table(columns: [
      .init(header: "ACCOUNT", flexible: true, minimum: 10), .init(header: "STATE"),
      .init(header: "DETAIL", flexible: true, minimum: 10),
    ])
    table.showsHeader = false
    for line in lines { table.append(line) }
    var text = ""
    if liveLines > 0 { text += "\r\u{1B}[\(liveLines)A" }
    for line in table.render(width: context.terminal.width.map { $0 - 1 }, colors: context.colors)
      .split(separator: "\n", omittingEmptySubsequences: false).dropLast()
    {
      text += "\u{1B}[2K" + line + "\n"
    }
    liveLines = lines.count
    context.print(text)
  }

  private func liveState(_ account: Account, _ status: AccountSyncStatus) -> [Cell] {
    switch status.activity {
    case .stopped:
      return [Cell("waiting", .dim), Cell("")]
    case .idle:
      let next = status.nextSync.map { "next sync at \(context.formatDate($0))" } ?? ""
      return [Cell("synced", .green), Cell(watch ? next : "")]
    case .syncing(let completed, let total):
      var detail = total > 0 ? "\(completed)/\(total) mailboxes" : "listing mailboxes"
      for mailbox in status.mailboxes {
        if case .syncing(let stored, let total) = mailbox.activity {
          detail += "  \(mailbox.path) \(stored)/\(total)"
          break
        }
      }
      return [Cell("syncing", .bold), Cell(detail)]
    case .waitingToRetry(let until, let issue):
      return [
        Cell("retrying", .yellow),
        Cell("at \(context.formatDate(until)): \(explain(issue, account).message)"),
      ]
    case .needsAttention(let issue):
      return [Cell("needs attention", .red), Cell(explain(issue, account).message)]
    }
  }

  // MARK: Results

  /// Ends the report and returns the exit status.
  func finish(_ status: SyncStatus, interrupted: Bool) async -> Int32 {
    if watch && interrupted {
      if mode == .json {
        context.print(JSONOutput.line(Stopped()))
      } else {
        context.note("Stopped.")
      }
      return ExitStatus.success
    }
    var results: [AccountResult] = []
    for account in accounts {
      var result = await accountResult(account, status.accounts[account.id] ?? AccountSyncStatus())
      if interrupted, (status.accounts[account.id]?.finishedPasses ?? 0) == 0 {
        result.result = "interrupted"
      }
      results.append(result)
    }
    let exitCode: Int32
    let overall: String
    if interrupted {
      (exitCode, overall) = (ExitStatus.interrupted, "interrupted")
    } else if results.contains(where: { $0.result == "failed" }) {
      (exitCode, overall) = (ExitStatus.failure, "failed")
    } else if results.contains(where: { $0.result == "needsAttention" }) {
      (exitCode, overall) = (ExitStatus.needsAttention, "needsAttention")
    } else {
      (exitCode, overall) = (ExitStatus.success, "ok")
    }
    switch mode {
    case .json:
      context.print(
        JSONOutput.line(Summary(result: overall, exitCode: exitCode, accounts: results)))
    case .live, .lines:
      if mode == .live { context.printLine() }
      var table = Table(columns: [
        .init(header: "ACCOUNT", flexible: true, minimum: 10), .init(header: "RESULT"),
        .init(header: "MAILBOXES", alignRight: true), .init(header: "MESSAGES", alignRight: true),
        .init(header: "UNREAD", alignRight: true), .init(header: "PROBLEM", flexible: true),
      ])
      for result in results {
        let style: Style =
          switch result.result {
          case "ok": .green
          case "needsAttention": .red
          default: .yellow
          }
        table.append([
          Cell(result.email), Cell(Self.word(result.result), style), Cell("\(result.mailboxes)"),
          Cell("\(result.messages)"), Cell("\(result.unread)"), Cell(result.error?.message ?? ""),
        ])
      }
      context.print(table.render(width: context.terminal.width, colors: context.colors))
      if interrupted { context.note("Interrupted; the next sync resumes where this one stopped.") }
    }
    return exitCode
  }

  private static func word(_ result: String) -> String {
    switch result {
    case "needsAttention": "needs attention"
    default: result
    }
  }

  private func accountResult(_ account: Account, _ status: AccountSyncStatus) async
    -> AccountResult
  {
    var result = "ok"
    var issue: SyncIssue?
    switch status.activity {
    case .needsAttention(let found):
      (result, issue) = ("needsAttention", found)
    case .waitingToRetry(_, let found):
      (result, issue) = ("failed", found)
    case .stopped, .idle, .syncing:
      for mailbox in status.mailboxes {
        switch mailbox.activity {
        case .failed(let found):
          (result, issue) = ("failed", found)
        case .needsAttention(let found) where result == "ok":
          (result, issue) = ("needsAttention", found)
        default:
          break
        }
        if result == "failed" { break }
      }
    }
    let summaries = (try? await database.mailboxes(of: account.id)) ?? []
    let error = issue.map { explain($0, account) }
    // A Keychain that refuses access needs the user, whatever the provider made of it.
    if error?.exitStatus == ExitStatus.needsAttention { result = "needsAttention" }
    return AccountResult(
      account: account.id.description, email: account.emailAddress, result: result,
      mailboxes: summaries.count, messages: summaries.reduce(0) { $0 + $1.totalCount },
      unread: summaries.reduce(0) { $0 + $1.unreadCount },
      error: error.map { JSONOutput.ErrorInfo(code: $0.code.rawValue, message: $0.message) })
  }

  private func explain(_ issue: SyncIssue, _ account: Account) -> CLIError {
    store.explain(MailProviderError(issue.kind, issue.detail, sessionEnded: false), for: account)
  }
}
