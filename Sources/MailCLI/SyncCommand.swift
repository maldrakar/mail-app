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
      a rejected password), 1 when one failed (for example no network, or another process \
      kept the local database busy), 130 when interrupted.

      With --watch: keep syncing every --interval seconds until interrupted (Ctrl-C or \
      SIGTERM); the store is left consistent and the next run resumes where this one stopped.

      Message bodies of the last days (see `account set-retention`) download in the \
      background between passes. One pass ends with the headers and reports how many bodies \
      are queued; with --bodies it goes on until the download has gone through its queue \
      (exit status 1 when the download stopped before or left bodies queued, 2 when it \
      stopped because the account needs attention; bodies left for on demand because they \
      are large, or that the server refused, do not count as a failure). With --watch, \
      bodies download as long as it runs.

      The messages of the outbox that are due are sent too. With --account, a hold on that \
      account's sending (a password the outgoing server rejected) is released first and its \
      outbox sent; without it, a hold stays until the user acts.
      """)

  @OptionGroup var global: GlobalOptions

  @Option(help: "Sync only this account: its ID (or a prefix of it), address or name.")
  var account: String?

  @Flag(help: "Keep running and sync periodically until interrupted.")
  var watch = false

  @Option(help: "With --watch: seconds between the end of one sync and the start of the next.")
  var interval = 300

  @Flag(
    help: "After the headers, wait until the message bodies of the retention period are downloaded."
  )
  var bodies = false

  mutating func validate() throws {
    guard interval >= 1 else { throw ValidationError("--interval must be at least 1 second.") }
    guard !(bodies && watch) else {
      throw ValidationError("--bodies is for one pass; with --watch, bodies download anyway.")
    }
  }

  /// With --bodies, no second pass starts while the download runs (a pass due would pause it).
  private static let bodiesPassInterval: Duration = .seconds(365 * 86_400)

  func execute(_ context: CommandContext) async throws -> Int32 {
    let database = try await context.openDatabase()
    // The queues of the user's actions before this process takes the lock: an action another
    // process records after it is left to this one, which sends it (also for an account it
    // does not sync, see `MailEngine.start(only:since:)`).
    let before = try await MailEngine.queueSnapshot(of: database)
    // Taken before anything else is done, so a second sync fails at once with `busy`; handed
    // over to the engine below, whose start takes it for as long as it syncs.
    let lock = try context.lockDataDirectory()
    defer { lock.release() }
    let listed = try AccountSelection.select(account, from: try await database.accounts())
    guard !listed.isEmpty else { return Self.noAccounts(context) }
    let store = try context.credentialStore()
    let engine = context.engine(
      database: database, store: store,
      policy: SyncPolicy(periodicInterval: bodies ? Self.bodiesPassInterval : .seconds(interval)))

    // Subscribe before starting, so no change is missed. The engine's updates are taken at
    // once into a buffer that keeps the milestones of each account (a pass or a body download
    // that starts or ends) in order but only the newest counts and mailbox states, so a
    // reporter that cannot write (standard output stalled) holds back nothing that grows with
    // each update or pass.
    let updates = engine.statusUpdates(bufferingPolicy: .unbounded)
    let buffer = StatusBuffer()
    let pump = Task {
      for await status in updates { buffer.push(status) }
      buffer.end()
    }
    defer { pump.cancel() }
    let interrupts = context.environment.interrupts()
    // An account removed since it was listed does not start; one pass waits only for those
    // that did, or it would wait for ever.
    // The engine takes the data directory's lock itself. Another process can take it between
    // this release and the start; the start then fails with `busy` as the open above would
    // have, and never do two processes sync at once.
    lock.release()
    if account != nil, let target = listed.first {
      try await Self.releaseHold(of: target, engine, context)
    }
    let ids: Set<AccountID>
    do {
      ids = try await engine.start(only: Set(listed.map(\.id)), since: before)
    } catch let error as DataDirectoryLockError {
      throw CLIError(error)
    }
    let targets = listed.filter { ids.contains($0.id) }
    guard !targets.isEmpty else {
      await engine.stop()
      return Self.noAccounts(context)
    }
    let reporter = SyncReporter(
      context: context, accounts: targets, database: database, store: store, watch: watch,
      waitsForBodies: bodies)
    let watch = watch
    // No shortcut when a pass has already ended: the updates subscribed above deliver it, and
    // the report needs that status (after `stop()` every account shows as stopped).
    let outcome = await withTaskGroup(of: Outcome?.self) { group in
      group.addTask {
        let finished = await Self.follow(buffer) { status in
          await reporter.update(status)
          guard !watch else { return false }
          return await reporter.isFinished(status, ids)
        }
        return finished.map { .finished($0) }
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
    // Returns once every account has stopped; every batch already written is consistent. After
    // one pass, each account first sends the actions and messages another process recorded
    // during it and left to this one (it holds the data directory's lock); SIGINT or SIGTERM
    // cuts that short, and the sync then ends as interrupted (what was not tried stays queued;
    // a message cut short mid-send is settled by the next run).
    var lastLookInterrupted = false
    if case .finished = outcome {
      do {
        lastLookInterrupted = try await Cancellable.run(context) {
          await engine.stop(sendingLeftActions: true)
        }.interrupted
      } catch {
        lastLookInterrupted = true
      }
    } else {
      await engine.stop()
    }
    // What the store holds now; the status's counts may be older.
    var bodyCounts: [AccountID: BodyDownloadStatus] = [:]
    for account in targets {
      bodyCounts[account.id] = try? await engine.bodyDownloadStatus(of: account.id)
    }
    switch outcome {
    case .finished(let status):
      // Interrupted in the last look: every account finished its pass, so each keeps its
      // result, and the sync as a whole is interrupted (130).
      return await reporter.finish(status, interrupted: lastLookInterrupted, bodies: bodyCounts)
    case .interrupted:
      return await reporter.finish(engine.status, interrupted: true, bodies: bodyCounts)
    }
  }

  private enum Outcome: Sendable {
    case finished(SyncStatus)
    case interrupted
  }

  /// A sync that names an account is the user acting on it (0026): a hold on its sending (a
  /// rejected password, say) is released, and its outbox is sent now, before the sync starts
  /// (which sends what is due after that). Without --account nothing is released: a sync that
  /// runs by itself must not retry a password the server rejected.
  static func releaseHold(
    of account: Account, _ engine: MailEngine, _ context: CommandContext
  ) async throws {
    guard let hold = try await engine.sentSettings(of: account.id).hold else { return }
    let outcomes: [OutboxEntryID: SendOutcome]
    do {
      outcomes = try await engine.retrySending(of: account.id)
    } catch let error as DataDirectoryLockError {
      throw CLIError(error)
    }
    let sent = outcomes.values.filter { $0 == .sent }.count
    let left = outcomes.count - sent
    var text: HumanText =
      "\(account.emailAddress): sending was held since \(context.formatDate(hold.since)) "
      + "(\(hold.failure.message)); released, and the outbox sent again: \(sent) sent"
    if left > 0 {
      text = text + ", \(left) still in the outbox or returned (`\(AppIdentity.name) status`)"
    }
    context.note(text + ".")
  }

  /// Hands the buffered updates to `report`, in order, until it returns `true` (then returns
  /// that update), the buffer ends, or the task is cancelled (then returns `nil` as soon as
  /// the update being reported is, dropping those still queued).
  static func follow(
    _ buffer: StatusBuffer, _ report: (SyncStatus) async -> Bool
  ) async -> SyncStatus? {
    // `next()` returns `nil` once the task is cancelled.
    while let status = await buffer.next() {
      if await report(status) { return status }
    }
    return nil
  }

  /// Whether every account of `ids` has finished a pass.
  static func passFinished(_ status: SyncStatus, _ ids: Set<AccountID>) -> Bool {
    ids.allSatisfy { (status.accounts[$0]?.finishedPasses ?? 0) >= 1 }
  }

  private static func noAccounts(_ context: CommandContext) -> Int32 {
    context.note("No accounts. Add one with `\(AppIdentity.name) account add`.")
    if context.json {
      context.printJSONLine(SyncReporter.Summary(result: "ok", exitCode: 0, accounts: []))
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
  /// With --bodies: one pass ends when the body download has gone through its queue.
  private let waitsForBodies: Bool
  private let mode: Mode
  private var previous: [AccountID: AccountSyncStatus] = [:]
  private var liveLines = 0
  private var lastDrawn: [[Cell]] = []
  /// With --bodies: whether each account's download was seen running after its pass.
  private var sawDownloading: Set<AccountID> = []
  /// With --bodies: how each account's download ended, once it has.
  private var bodyOutcomes: [AccountID: BodyOutcome] = [:]
  /// When a `bodies` event that only updated counts was last reported, per account.
  private var lastBodyCounts: [AccountID: Date] = [:]

  /// How the body download of one pass ended (with --bodies).
  enum BodyOutcome: Equatable {
    /// It went through its queue.
    case completed
    /// It stopped before, for `error`.
    case failed(CLIError)
    /// It did not run: the header pass did not succeed.
    case notRun
  }

  init(
    context: CommandContext, accounts: [Account], database: MailDatabase,
    store: ObservedCredentialStore, watch: Bool, waitsForBodies: Bool = false
  ) {
    self.context = context
    self.accounts = accounts
    self.database = database
    self.store = store
    self.watch = watch
    self.waitsForBodies = waitsForBodies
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
    /// In the summary only: the account's message bodies.
    var bodies: SummaryBodies?
  }

  /// An account's message bodies at the end of `sync`.
  struct SummaryBodies: Encodable {
    var queued: Int
    var queuedBytes: Int64
    var downloaded: Int
    var downloadedBytes: Int64
    var skippedLarge: Int
    var failed: Int
    /// With --bodies: `completed`, `incomplete`, `failed`, `notRun` or `interrupted`.
    var result: String?
    var error: JSONOutput.ErrorInfo?

    init(_ counts: JSONOutput.Bodies, result: String?, error: CLIError?) {
      queued = counts.queued
      queuedBytes = counts.queuedBytes
      downloaded = counts.downloaded
      downloadedBytes = counts.downloadedBytes
      skippedLarge = counts.skippedLarge
      failed = counts.failed
      self.result = result
      self.error = error.map {
        JSONOutput.ErrorInfo(code: $0.code.rawValue, message: $0.message.raw)
      }
    }
  }

  /// Where an account's background body download stands (`sync --bodies` and `--watch`).
  struct BodiesEvent: Encodable {
    var type = "bodies"
    var account: String
    var email: String
    var downloading: Bool
    var queued: Int
    var queuedBytes: Int64
    var downloaded: Int
    var downloadedBytes: Int64
    var skippedLarge: Int
    var failed: Int
    var completedRuns: Int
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
      // An account that did not move on in this update shares its mailbox list with the one
      // seen before, so this costs next to nothing.
      if before == current { continue }
      if mode != .live {
        reportMailboxEvents(account, current, before)
      }
      if current.finishedPasses > (before?.finishedPasses ?? 0) {
        await reportPass(account, current)
      }
      if waitsForBodies { followBodies(account, current) }
      if (watch || waitsForBodies) && mode != .live { reportBodies(account, current, before) }
      previous[account.id] = current
    }
    if mode == .live { drawLive(status) }
  }

  /// Whether one pass is over: every account of `ids` finished a pass and, with --bodies, its
  /// body download ended.
  func isFinished(_ status: SyncStatus, _ ids: Set<AccountID>) -> Bool {
    guard SyncCommand.passFinished(status, ids) else { return false }
    return !waitsForBodies || ids.allSatisfy { bodyOutcomes[$0] != nil }
  }

  // MARK: Bodies

  /// With --bodies: notes how the download that follows the account's first pass ends.
  private func followBodies(_ account: Account, _ status: AccountSyncStatus) {
    guard status.finishedPasses >= 1, bodyOutcomes[account.id] == nil else { return }
    let bodies = status.bodies
    if bodies.isDownloading { sawDownloading.insert(account.id) }
    let ran = sawDownloading.contains(account.id)
    if bodies.completedRuns >= 1 {
      bodyOutcomes[account.id] = .completed
      return
    }
    switch status.activity {
    case .needsAttention(let issue), .waitingToRetry(_, let issue):
      bodyOutcomes[account.id] = ran ? .failed(explain(issue, account)) : .notRun
      return
    case .stopped, .idle, .syncing:
      break
    }
    if ran && !bodies.isDownloading {
      bodyOutcomes[account.id] = .failed(bodyFailure(bodies, account))
    }
  }

  /// Why a download stopped before it went through its queue.
  private func bodyFailure(_ bodies: BodyDownloadStatus, _ account: Account) -> CLIError {
    if let issue = bodies.storageIssue {
      return CLIError.body(issue, account: account, store: store)
    }
    return CLIError(
      .failed,
      "The download of message bodies stopped before it went through its queue (for example "
        + "the connection was lost again and again); the next sync goes on with it.")
  }

  /// Reports a change of the body download: at once when it starts or stops or a storage
  /// problem appears or goes, otherwise (the counts) at most once a second.
  private func reportBodies(
    _ account: Account, _ current: AccountSyncStatus, _ before: AccountSyncStatus?
  ) {
    guard current.finishedPasses >= 1, let before, current.bodies != before.bodies else { return }
    let (now, old) = (current.bodies, before.bodies)
    let moment = context.environment.clock.now
    let changed =
      now.isDownloading != old.isDownloading || now.completedRuns != old.completedRuns
      || now.storageIssue != old.storageIssue
    if !changed {
      guard now.isDownloading,
        lastBodyCounts[account.id].map({ moment.timeIntervalSince($0) >= 1 }) ?? true
      else { return }
    }
    lastBodyCounts[account.id] = moment
    let error = now.storageIssue.map { CLIError.body($0, account: account, store: store) }
    switch mode {
    case .json:
      context.printJSONLine(
        BodiesEvent(
          account: account.id.description, email: account.emailAddress,
          downloading: now.isDownloading, queued: now.queuedCount, queuedBytes: now.queuedBytes,
          downloaded: now.downloadedCount, downloadedBytes: now.downloadedBytes,
          skippedLarge: now.skippedLargeCount, failed: now.failedCount,
          completedRuns: now.completedRuns,
          error: error.map {
            JSONOutput.ErrorInfo(code: $0.code.rawValue, message: $0.message.raw)
          }))
    case .lines:
      var line: HumanText
      if now.isDownloading {
        line = "downloading, \(Self.bodiesLeft(now)), \(Self.bodiesStored(now))"
      } else if now.completedRuns > old.completedRuns && now.queuedCount > 0 {
        // Went through its queue, but bodies whose download failed are still queued: the
        // summary says "stopped" (result `incomplete`), and so does this line.
        line = "stopped, \(Self.bodiesLeft(now)), \(Self.bodiesStored(now))"
      } else if now.completedRuns > old.completedRuns {
        line = "done, \(Self.bodiesStored(now))\(Self.bodiesLeftOut(now))"
      } else {
        line = "stopped, \(Self.bodiesLeft(now)), \(Self.bodiesStored(now))"
      }
      if let error { line = "\(line): \(error.message)" }
      context.printLine("\(account.emailAddress): bodies: \(line)")
    case .live:
      break
    }
  }

  private static func bodiesLeft(_ bodies: BodyDownloadStatus) -> String {
    "\(bodies.queuedCount) to download (\(BodyText.size(bodies.queuedBytes)))"
  }

  private static func bodiesStored(_ bodies: BodyDownloadStatus) -> String {
    "\(bodies.downloadedCount) stored (\(BodyText.size(bodies.downloadedBytes)))"
  }

  /// ", 2 large left for when they are shown, 1 failed", or nothing.
  private static func bodiesLeftOut(_ bodies: BodyDownloadStatus) -> String {
    var text = ""
    if bodies.skippedLargeCount > 0 {
      text += ", \(bodies.skippedLargeCount) large left for when they are shown"
    }
    if bodies.failedCount > 0 { text += ", \(bodies.failedCount) failed" }
    return text
  }

  private func reportMailboxEvents(
    _ account: Account, _ current: AccountSyncStatus, _ before: AccountSyncStatus?
  ) {
    let older = before?.mailboxes ?? []
    // Looked up by path only when the list changed (mailboxes added or removed).
    var byPath: [String: MailboxSyncStatus]?
    for (index, mailbox) in current.mailboxes.enumerated() {
      let old: MailboxSyncStatus?
      if index < older.count, older[index].path == mailbox.path {
        old = older[index]
      } else {
        if byPath == nil {
          byPath = Dictionary(older.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        }
        old = byPath?[mailbox.path]
      }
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
      context.printJSONLine(
        MailboxEvent(
          account: account.id.description, email: account.emailAddress, mailbox: mailbox.path,
          role: mailbox.role.rawValue, result: result,
          error: error.map {
            JSONOutput.ErrorInfo(code: $0.code.rawValue, message: $0.message.raw)
          }))
    case .lines:
      var what: HumanText = "synced"
      if let error {
        what =
          result == "failed" ? "failed: \(error.message)" : "needs attention: \(error.message)"
      }
      context.printLine("\(account.emailAddress): \(mailbox.path): \(what)")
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
      context.printJSONLine(event)
    case .lines:
      context.printLine("\(account.emailAddress): \(describe(result))")
    case .live:
      break
    }
  }

  private func describe(_ result: AccountResult) -> HumanText {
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
    context.redraw(table, over: liveLines)
    liveLines = lines.count
  }

  private func liveState(_ account: Account, _ status: AccountSyncStatus) -> [Cell] {
    switch status.activity {
    case .stopped:
      return [Cell("waiting", .dim), Cell("")]
    case .idle:
      if status.bodies.isDownloading {
        return [
          Cell("bodies", .bold),
          Cell("\(Self.bodiesLeft(status.bodies)), \(Self.bodiesStored(status.bodies))"),
        ]
      }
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
        Cell("at \(context.formatDate(until)): \(explain(issue, account).message.raw)"),
      ]
    case .needsAttention(let issue):
      return [Cell("needs attention", .red), Cell(explain(issue, account).message.raw)]
    }
  }

  // MARK: Results

  /// Ends the report and returns the exit status. `bodies` holds each account's body counts
  /// from the store.
  func finish(
    _ status: SyncStatus, interrupted: Bool, bodies: [AccountID: BodyDownloadStatus] = [:]
  ) async -> Int32 {
    if watch && interrupted {
      if mode == .json {
        context.printJSONLine(Stopped())
      } else {
        context.note("Stopped.")
      }
      return ExitStatus.success
    }
    var results: [AccountResult] = []
    // The exit statuses of the body downloads that did not complete (with --bodies).
    var bodyStatuses: [Int32] = []
    for account in accounts {
      var result = await accountResult(account, status.accounts[account.id] ?? AccountSyncStatus())
      if interrupted, (status.accounts[account.id]?.finishedPasses ?? 0) == 0 {
        result.result = "interrupted"
      }
      if let counts = bodies[account.id] {
        let (summary, failure) = summaryBodies(account, counts, interrupted: interrupted)
        result.bodies = summary
        if let failure { bodyStatuses.append(failure.exitStatus) }
      }
      results.append(result)
    }
    let exitCode: Int32
    let overall: String
    if interrupted {
      (exitCode, overall) = (ExitStatus.interrupted, "interrupted")
    } else if results.contains(where: { $0.result == "failed" })
      || bodyStatuses.contains(where: { $0 != ExitStatus.needsAttention })
    {
      (exitCode, overall) = (ExitStatus.failure, "failed")
    } else if results.contains(where: { $0.result == "needsAttention" })
      || bodyStatuses.contains(ExitStatus.needsAttention)
    {
      (exitCode, overall) = (ExitStatus.needsAttention, "needsAttention")
    } else {
      (exitCode, overall) = (ExitStatus.success, "ok")
    }
    switch mode {
    case .json:
      context.printJSONLine(Summary(result: overall, exitCode: exitCode, accounts: results))
    case .live, .lines:
      if mode == .live { context.printLine() }
      var table = Table(columns: [
        .init(header: "ACCOUNT", flexible: true, minimum: 10), .init(header: "RESULT"),
        .init(header: "MAILBOXES", alignRight: true), .init(header: "MESSAGES", alignRight: true),
        .init(header: "UNREAD", alignRight: true), .init(header: "BODIES"),
        .init(header: "PROBLEM", flexible: true),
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
          Cell("\(result.messages)"), Cell("\(result.unread)"),
          Cell(result.bodies.map(Self.describe) ?? ""),
          Cell(result.error?.message ?? result.bodies?.error?.message ?? ""),
        ])
      }
      context.printTable(table)
      if interrupted { context.note("Interrupted; the next sync resumes where this one stopped.") }
    }
    return exitCode
  }

  /// An account's bodies in the summary, with the outcome of the download with --bodies, and
  /// the failure that decides the exit status when the download did not complete.
  private func summaryBodies(
    _ account: Account, _ counts: BodyDownloadStatus, interrupted: Bool
  ) -> (SummaryBodies, CLIError?) {
    guard waitsForBodies else {
      return (SummaryBodies(JSONOutput.Bodies(counts), result: nil, error: nil), nil)
    }
    switch bodyOutcomes[account.id] {
    case .completed where counts.queuedCount > 0:
      // Bodies whose download failed in the run (a lost connection, say) wait for the next.
      let error = CLIError(
        .network,
        "\(counts.queuedCount) message bodies could not be downloaded now (for example the "
          + "connection was lost); the next sync tries them again.")
      return (
        SummaryBodies(JSONOutput.Bodies(counts), result: "incomplete", error: error), error
      )
    case .completed:
      return (SummaryBodies(JSONOutput.Bodies(counts), result: "completed", error: nil), nil)
    case .failed(let error):
      // A rejected password during the download makes the account need attention (2).
      return (SummaryBodies(JSONOutput.Bodies(counts), result: "failed", error: error), error)
    case .notRun:
      return (SummaryBodies(JSONOutput.Bodies(counts), result: "notRun", error: nil), nil)
    case nil:
      return (
        SummaryBodies(
          JSONOutput.Bodies(counts), result: interrupted ? "interrupted" : "notRun", error: nil),
        nil
      )
    }
  }

  /// "12 queued (3.4 MB)", or with --bodies "140 stored (16.8 MB), 2 large, 1 failed".
  private static func describe(_ bodies: SummaryBodies) -> String {
    let queued = "\(bodies.queued) queued (\(BodyText.size(bodies.queuedBytes)))"
    switch bodies.result {
    case "completed":
      var text = "\(bodies.downloaded) stored (\(BodyText.size(bodies.downloadedBytes)))"
      if bodies.skippedLarge > 0 { text += ", \(bodies.skippedLarge) large" }
      if bodies.failed > 0 { text += ", \(bodies.failed) failed" }
      return text
    case "failed", "incomplete":
      return "stopped, \(queued)"
    default:
      return queued
    }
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
      error: error.map {
        JSONOutput.ErrorInfo(code: $0.code.rawValue, message: $0.message.raw)
      })
  }

  private func explain(_ issue: SyncIssue, _ account: Account) -> CLIError {
    store.explain(issue, for: account)
  }
}
