import ArgumentParser
import Foundation
import MailContent
import MailEngine
import MailModel
import MailStore

// MARK: - status

struct StatusCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "status",
    abstract: "Show where the local copy of each account stands, and the actions not yet sent.",
    discussion: """
      Read from the local store only; nothing is asked of the servers, unless --send is given. \
      A mailbox is incomplete when its first sync was interrupted or failed; `sync` completes \
      it. PENDING counts the actions taken here (mark, move, delete) that the server has not \
      confirmed yet. Actions the server could not apply were undone; they are listed until \
      dismissed with --dismiss.

      Why actions wait in the queue is known only to the process that sends them: --send sends \
      them now and says why when that fails (while another process holds the data directory, \
      they are not sent: run it again once that process has ended).

      Each account's outbox follows, when it holds anything: the messages queued, waiting \
      (with the last error), that may have been sent and that came back as drafts, a hold on \
      its sending, and the Sent copies kept on this device only (see `outbox list`).
      """)

  @OptionGroup var global: GlobalOptions

  @Option(help: "Show only this account: its ID (or a prefix of it), address or name.")
  var account: String?

  @Flag(
    help: ArgumentHelp(
      "Send the queue of actions to the servers first, and say why when that fails."))
  var send = false

  @Flag(help: "Remove the undone actions shown from the report, once you have seen them.")
  var dismiss = false

  struct AccountState: Encodable {
    var account: JSONOutput.AccountInfo
    var state: String
    var mailboxes: Int
    var syncedMailboxes: Int
    var incompleteMailboxes: Int
    var messages: Int
    var unread: Int
    /// The account's message bodies in the store.
    var bodies: JSONOutput.Bodies
    /// The user's actions (0020).
    var operations: Operations
    /// The account's mail to send (0026).
    var outbox: OutboxReport
  }

  /// An account's outbox: the hold on its sending, its messages by state, the messages that
  /// came back as drafts, and the Sent copies kept on this device only.
  struct OutboxReport: Encodable {
    var hold: JSONOutput.Hold?
    /// Queued for their first attempt, or being sent.
    var queued: [JSONOutput.OutboxMessage]
    /// Waiting for their next attempt after a failure (each with its last error).
    var waiting: [JSONOutput.OutboxMessage]
    var mayHaveBeenSent: [JSONOutput.OutboxMessage]
    /// Messages refused for good, back in the drafts.
    var returned: [JSONOutput.DraftInfo]
    var keptSentCopies: [JSONOutput.KeptSentCopyInfo]
    /// Messages sent whose Sent copy waits for a Sent mailbox.
    var sentCopiesWaiting: Int

    init(_ account: Account, _ engine: MailEngine) async throws {
      let outbox = try await JSONOutput.AccountOutbox(account, engine)
      hold = outbox.hold
      let states = Dictionary(grouping: outbox.messages, by: \.state)
      queued = outbox.messages.filter {
        [OutboxState.queued, .sending, .awaitingAnswer].map(\.rawValue).contains($0.state)
      }
      waiting = states[OutboxState.waiting.rawValue] ?? []
      mayHaveBeenSent = states[OutboxState.mayHaveBeenSent.rawValue] ?? []
      sentCopiesWaiting = states[OutboxState.sentCopyWaiting.rawValue]?.count ?? 0
      keptSentCopies = outbox.keptSentCopies
      var returned: [JSONOutput.DraftInfo] = []
      for draft in try await engine.drafts(of: account.id) where draft.returned != nil {
        returned.append(try await JSONOutput.DraftInfo(draft, engine))
      }
      self.returned = returned
    }

    var isEmpty: Bool {
      hold == nil && queued.isEmpty && waiting.isEmpty && mayHaveBeenSent.isEmpty
        && returned.isEmpty && keptSentCopies.isEmpty && sentCopiesWaiting == 0
    }
  }

  /// The user's actions in an account: those still queued, what a send now came to, and the
  /// report of those undone.
  struct Operations: Encodable {
    /// Operations recorded and not yet confirmed by the server.
    var pending: Int
    /// With --send: what became of the queue.
    var send: Send?
    var undone: [JSONOutput.Undone]
  }

  struct Send: Encodable {
    /// `sent`, `queued`, `leftForSyncingProcess`, or `nothingToSend` (the queue was empty).
    var result: String
    /// Why the queue waits (with `queued`).
    var error: JSONOutput.ErrorInfo?
  }

  struct Document: Encodable {
    var accounts: [AccountState]
    /// With --send: whether SIGINT or SIGTERM cut the sending short.
    var interrupted: Bool?
    /// With --dismiss: the number of undone actions removed from the report.
    var dismissed: Int?
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let database = try await context.openDatabase()
    let accounts = try AccountSelection.select(account, from: try await database.accounts())
    // Sending takes the data directory's lock itself (as an action does): no lock here.
    var sent: [AccountID: Delivery] = [:]
    /// With --send: the accounts whose queue was empty before the send.
    var nothingToSend: Set<AccountID> = []
    var interrupted = false
    if send, !accounts.isEmpty {
      for account in accounts where try await database.pendingOperations(of: account.id).isEmpty {
        nothingToSend.insert(account.id)
      }
      let store = try context.credentialStore()
      let engine = context.engine(database: database, store: store)
      let one = account == nil ? nil : accounts.first?.id
      let deliveries: [AccountID: ActionDelivery]
      do {
        (deliveries, interrupted) = try await Cancellable.run(context) {
          try await engine.sendPendingActions(of: one)
        }
      } catch let error as DataDirectoryLockError {
        throw CLIError(error)
      }
      for account in accounts where !nothingToSend.contains(account.id) {
        guard let delivery = deliveries[account.id] else { continue }
        sent[account.id] = Delivery(
          account: account, delivery: delivery, store: store, kind: .send)
      }
    }
    let engine = context.localEngine(database: database)
    var states: [AccountState] = []
    var undone: [AccountID: [UndoneAction]] = [:]
    for account in accounts {
      let mailboxes = try await database.mailboxes(of: account.id)
      var incomplete = 0
      for mailbox in mailboxes {
        let state = try await database.syncState(of: mailbox.id)
        if state.uidValidity == nil || state.progressCursor != nil { incomplete += 1 }
      }
      let state =
        mailboxes.isEmpty ? "neverSynced" : (incomplete > 0 ? "incomplete" : "synced")
      let report = try await database.undoneActions(of: account.id)
      undone[account.id] = report
      states.append(
        AccountState(
          account: JSONOutput.AccountInfo(account), state: state, mailboxes: mailboxes.count,
          syncedMailboxes: mailboxes.count - incomplete, incompleteMailboxes: incomplete,
          messages: mailboxes.reduce(0) { $0 + $1.totalCount },
          unread: mailboxes.reduce(0) { $0 + $1.unreadCount },
          bodies: JSONOutput.Bodies(try await engine.bodyDownloadStatus(of: account.id)),
          operations: Operations(
            pending: try await database.pendingOperations(of: account.id).count,
            send: nothingToSend.contains(account.id)
              ? Send(result: "nothingToSend")
              : sent[account.id].map { Send(result: $0.result, error: $0.json.error) },
            undone: report.map(JSONOutput.Undone.init)),
          outbox: try await OutboxReport(account, engine)))
    }
    let shown = accounts.flatMap { undone[$0.id] ?? [] }
    if dismiss, !shown.isEmpty {
      try await engine.dismissUndoneActions(shown.map(\.id))
    }
    let status = interrupted ? ExitStatus.interrupted : ExitStatus.success
    if context.json {
      context.printDocument(
        Document(
          accounts: states, interrupted: send ? interrupted : nil,
          dismissed: dismiss ? shown.count : nil))
      return status
    }
    guard !states.isEmpty else {
      context.note("No accounts. Add one with `\(AppIdentity.name) account add`.")
      return status
    }
    var table = Table(columns: [
      .init(header: "ACCOUNT", flexible: true, minimum: 10), .init(header: "STATE"),
      .init(header: "MAILBOXES", alignRight: true), .init(header: "MESSAGES", alignRight: true),
      .init(header: "UNREAD", alignRight: true), .init(header: "BODIES", alignRight: true),
      .init(header: "QUEUED", alignRight: true), .init(header: "PENDING", alignRight: true),
    ])
    for state in states {
      let label: Cell =
        switch state.state {
        case "synced": Cell("synced", .green)
        case "incomplete": Cell("incomplete (\(state.incompleteMailboxes))", .yellow)
        default: Cell("never synced", .yellow)
        }
      table.append([
        Cell(state.account.email), label, Cell("\(state.mailboxes)"), Cell("\(state.messages)"),
        Cell("\(state.unread)"),
        Cell(BodyText.count(state.bodies.downloaded, bytes: state.bodies.downloadedBytes)),
        Cell(BodyText.count(state.bodies.queued, bytes: state.bodies.queuedBytes)),
        Cell("\(state.operations.pending)", state.operations.pending > 0 ? .yellow : nil),
      ])
    }
    context.printTable(table)
    for (account, state) in zip(accounts, states) {
      if let delivery = sent[account.id] {
        context.printLine()
        delivery.print(context)
      }
      if !state.outbox.isEmpty {
        context.printLine()
        Self.print(state.outbox, of: account, context)
      }
      guard let report = undone[account.id], !report.isEmpty else { continue }
      context.printLine()
      let what = report.count == 1 ? "1 action" : "\(report.count) actions"
      context.printLine(
        "\(account.emailAddress): \(what) undone, not applied by the server:", style: .red)
      UndoneReport.print(report, context)
    }
    if dismiss, !shown.isEmpty {
      context.note(
        shown.count == 1
          ? "Dismissed 1 undone action." : "Dismissed \(shown.count) undone actions.")
    } else if !shown.isEmpty {
      context.note(
        "Remove the undone actions from this report with `\(AppIdentity.name) status --dismiss`.")
    }
    if interrupted {
      context.note("Interrupted: what was not sent stays queued; the next sync sends it.")
    }
    return status
  }

  /// Writes an account's outbox: a line of counts, then one line for each message that needs
  /// a look.
  static func print(_ outbox: OutboxReport, of account: Account, _ context: CommandContext) {
    let name = AppIdentity.name
    let email = account.emailAddress
    var parts: [String] = []
    func count(_ number: Int, _ what: String) {
      if number > 0 { parts.append("\(number) \(what)") }
    }
    count(outbox.queued.count, "queued")
    count(outbox.waiting.count, "waiting")
    count(outbox.mayHaveBeenSent.count, "may have been sent")
    count(outbox.returned.count, "returned as a draft")
    count(outbox.sentCopiesWaiting, "sent, waiting for a Sent mailbox")
    count(
      outbox.keptSentCopies.count,
      outbox.keptSentCopies.count == 1
        ? "Sent copy kept on this device only" : "Sent copies kept on this device only")
    let attention =
      outbox.hold != nil || !outbox.mayHaveBeenSent.isEmpty || !outbox.returned.isEmpty
    context.printLine(
      "\(email): outbox: \(parts.isEmpty ? "empty" : parts.joined(separator: ", ")).",
      style: attention ? .red : (outbox.waiting.isEmpty ? nil : .yellow))
    if let hold = outbox.hold {
      context.printLine(
        "  Sending is held since \(context.formatDate(hold.since)): "
          + OutboxText.sentence("\(hold.error.message)") + " Fix it (`\(name) account "
          + "set-outgoing \(email)`), then send with `\(name) outbox retry --account \(email)`.")
    }
    for message in outbox.waiting {
      var when: HumanText = ""
      if let retry = message.retryAfter {
        when = " Tried again by the next sync from \(context.formatDate(retry))."
      }
      context.printLine(
        "  Message \(message.id) to \(message.to.map(\.address).joined(separator: ", ")) waits: "
          + OutboxText.sentence("\(message.error?.message ?? "")") + when)
    }
    for message in outbox.mayHaveBeenSent {
      context.printLine(
        "  Message \(message.id) to \(message.to.map(\.address).joined(separator: ", ")) may "
          + "have been sent: " + OutboxText.sentence("\(message.error?.message ?? "")")
          + " If it arrived, `\(name) outbox mark-sent \(message.id)`; if not, "
          + "`\(name) outbox send-again \(message.id)`.")
    }
    for draft in outbox.returned {
      context.printLine(
        "  Draft \(draft.id) came back: "
          + OutboxText.sentence("\(draft.returned?.error.message ?? "")")
          + " See it with `\(name) drafts show \(draft.id)`.")
    }
    for copy in outbox.keptSentCopies {
      context.printLine(
        "  Sent copy \(copy.id) (\(copy.subject ?? "no subject")) is kept on this device only: "
          + "\(OutboxText.keptReason(copy.reason)). `\(name) outbox retry-copy \(copy.id)` "
          + "tries again.")
    }
  }
}

// MARK: - mailboxes

/// Mailboxes as people expect them: the inbox first, then by path.
enum MailboxOrder {
  static func sorted(_ mailboxes: [MailboxSummary]) -> [MailboxSummary] {
    mailboxes.sorted {
      ($0.mailbox.path == "INBOX" ? 0 : 1, $0.mailbox.path)
        < ($1.mailbox.path == "INBOX" ? 0 : 1, $1.mailbox.path)
    }
  }
}

struct MailboxesCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "mailboxes",
    abstract: "List each account's mailboxes with their roles and message counts.",
    discussion: "Read from the local store; run `sync` first.")

  @OptionGroup var global: GlobalOptions

  @Option(help: "Show only this account: its ID (or a prefix of it), address or name.")
  var account: String?

  struct MailboxInfo: Encodable {
    var path: String
    var role: String
    var messages: Int
    var unread: Int
    var synced: Bool
    /// The mailbox's message bodies stored on the device.
    var bodies: JSONOutput.StoredBodies
  }

  struct AccountMailboxes: Encodable {
    var account: JSONOutput.AccountInfo
    var mailboxes: [MailboxInfo]
  }

  struct Document: Encodable {
    var accounts: [AccountMailboxes]
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let database = try await context.openDatabase()
    let accounts = try AccountSelection.select(account, from: try await database.accounts())
    var groups: [AccountMailboxes] = []
    for account in accounts {
      var infos: [MailboxInfo] = []
      let bodies = try await database.storedBodyTotals(of: account.id)
      for summary in MailboxOrder.sorted(try await database.mailboxes(of: account.id)) {
        let state = try await database.syncState(of: summary.id)
        infos.append(
          MailboxInfo(
            path: summary.mailbox.path, role: summary.mailbox.role.rawValue,
            messages: summary.totalCount, unread: summary.unreadCount,
            synced: state.uidValidity != nil && state.progressCursor == nil,
            bodies: JSONOutput.StoredBodies(bodies[summary.id])))
      }
      groups.append(AccountMailboxes(account: JSONOutput.AccountInfo(account), mailboxes: infos))
    }
    if context.json {
      context.printDocument(Document(accounts: groups))
      return ExitStatus.success
    }
    guard !groups.isEmpty else {
      context.note("No accounts. Add one with `\(AppIdentity.name) account add`.")
      return ExitStatus.success
    }
    for (index, group) in groups.enumerated() {
      if index > 0 { context.printLine() }
      context.printLine("\(group.account.email)", style: .bold)
      guard !group.mailboxes.isEmpty else {
        context.printLine("  no mailboxes yet; run `\(AppIdentity.name) sync`")
        continue
      }
      var table = Table(columns: [
        .init(header: "MAILBOX", flexible: true, minimum: 10), .init(header: "ROLE"),
        .init(header: "MESSAGES", alignRight: true), .init(header: "UNREAD", alignRight: true),
        .init(header: "SYNCED"), .init(header: "BODIES", alignRight: true),
      ])
      for mailbox in group.mailboxes {
        table.append([
          Cell(mailbox.path), Cell(mailbox.role == "none" ? "" : mailbox.role),
          Cell("\(mailbox.messages)"), Cell("\(mailbox.unread)"),
          mailbox.synced ? Cell("yes") : Cell("no", .yellow),
          Cell(BodyText.count(mailbox.bodies.downloaded, bytes: mailbox.bodies.downloadedBytes)),
        ])
      }
      context.printTable(table, indent: "  ")
    }
    return ExitStatus.success
  }
}

// MARK: - messages

struct MessagesCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "messages",
    abstract: "List messages, newest first: the unified inbox, or one mailbox.",
    discussion: """
      Without --mailbox: every account's mailbox with --role (the inbox by default), merged. \
      With --mailbox: that mailbox of --account (needed when there are several accounts). \
      When more messages follow, the cursor for the next page is printed to standard error \
      (in the JSON document as nextCursor); pass it back with --cursor. Flags: N unread, \
      F flagged, A answered, D draft, X deleted. The ID (id in JSON) names the message for \
      `show`.
      """)

  @OptionGroup var global: GlobalOptions

  @Option(help: "Only this account: its ID (or a prefix of it), address or name.")
  var account: String?

  @Option(help: "The mailbox's path, as `mailboxes` shows it.")
  var mailbox: String?

  @Option(
    help: ArgumentHelp(
      "Without --mailbox: the role of the mailboxes to merge (\(MailboxRole.allCases.filter { $0 != .none }.map(\.rawValue).joined(separator: ", ")))."
    ))
  var role = "inbox"

  @Option(help: "The most messages to show.")
  var limit = 50

  @Option(help: "Where the page starts: the cursor printed by the previous page.")
  var cursor: String?

  mutating func validate() throws {
    guard (1...100_000).contains(limit) else {
      throw ValidationError("--limit must be between 1 and 100000.")
    }
    guard let parsed = MailboxRole(rawValue: role), parsed != .none else {
      throw ValidationError("Unknown role \"\(role)\".")
    }
  }

  struct MessageInfo: Encodable {
    var id: String
    var account: String
    var mailbox: String
    var uid: UInt32?
    var date: Date
    var sentDate: Date?
    var from: [JSONOutput.Address]
    var to: [JSONOutput.Address]
    var cc: [JSONOutput.Address]
    var subject: String?
    var flags: [String]
    var keywords: [String]
    var size: Int64?
    var messageId: String?
  }

  struct Document: Encodable {
    var messages: [MessageInfo]
    var nextCursor: String?

    private enum CodingKeys: String, CodingKey {
      case messages, nextCursor
    }

    func encode(to encoder: any Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encode(messages, forKey: .messages)
      // Always present: null on the last page.
      try container.encode(nextCursor, forKey: .nextCursor)
    }
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let database = try await context.openDatabase()
    let all = try await database.accounts()
    let start: MessageCursor?
    if let cursor {
      guard let parsed = MessageCursor(token: cursor) else {
        throw CLIError.usage(
          "\"\(cursor)\" is not a cursor printed by `messages`.")
      }
      start = parsed
    } else {
      start = nil
    }
    let selected = try account.map { [try AccountSelection.resolve($0, in: all)] } ?? all
    // Mailbox paths by identifier, for every account shown.
    var paths: [MailboxID: String] = [:]
    var summaries: [AccountID: [MailboxSummary]] = [:]
    for account in selected {
      let list = try await database.mailboxes(of: account.id)
      summaries[account.id] = list
      for summary in list { paths[summary.id] = summary.mailbox.path }
    }

    let page: MessagePage
    if let mailbox {
      guard selected.count == 1, let owner = selected.first else {
        throw CLIError.usage("--mailbox needs --account when there are several accounts.")
      }
      guard let found = summaries[owner.id]?.first(where: { $0.mailbox.path == mailbox }) else {
        throw CLIError(
          .notFound,
          "\(owner.emailAddress) has no mailbox \"\(mailbox)\"; list them with "
            + "`\(AppIdentity.name) mailboxes`.")
      }
      page = try await database.messages(in: found.id, after: start, limit: limit)
    } else {
      let role = MailboxRole(rawValue: role) ?? .inbox
      if account != nil, let owner = selected.first {
        let matching = (summaries[owner.id] ?? []).filter { $0.mailbox.role == role }
        guard let found = matching.first else {
          throw CLIError(
            .notFound,
            "\(owner.emailAddress) has no \(role.rawValue) mailbox (yet); run "
              + "`\(AppIdentity.name) sync`.")
        }
        page = try await database.messages(in: found.id, after: start, limit: limit)
      } else {
        page = try await database.unifiedMessages(role: role, after: start, limit: limit)
      }
    }

    let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    // Encoded-words that sync kept as written (charsets the built-in tables lack) are decoded.
    let charsets = context.environment.additionalCharsets
    if context.json {
      let infos = page.messages.map { message in
        let header = StoredHeaderText.decode(message.header, additionalCharsets: charsets)
        return MessageInfo(
          id: message.id.description, account: message.accountID.description,
          mailbox: paths[message.mailboxID] ?? "", uid: message.uid,
          date: message.header.receivedDate, sentDate: message.header.sentDate,
          from: header.from.map(JSONOutput.Address.init),
          to: header.to.map(JSONOutput.Address.init),
          cc: header.cc.map(JSONOutput.Address.init), subject: header.subject,
          flags: JSONOutput.flagNames(message.header.flags),
          keywords: message.header.keywords.sorted(), size: message.header.size,
          messageId: message.header.messageIDHeader)
      }
      context.printDocument(Document(messages: infos, nextCursor: page.nextCursor?.token))
      return ExitStatus.success
    }

    guard !page.messages.isEmpty else {
      context.note("No messages.")
      return ExitStatus.success
    }
    let showsAccount = mailbox == nil && account == nil && all.count > 1
    var columns: [Table.Column] = [
      .init(header: "ID", alignRight: true), .init(header: "DATE"), .init(header: "FLAGS"),
    ]
    if showsAccount { columns.append(.init(header: "ACCOUNT", flexible: true, minimum: 8)) }
    columns += [
      .init(header: "FROM", flexible: true, minimum: 8),
      .init(header: "SUBJECT", flexible: true, minimum: 10),
    ]
    var table = Table(columns: columns)
    for message in page.messages {
      let header = StoredHeaderText.decode(message.header, additionalCharsets: charsets)
      var row = [
        Cell(message.id.description), Cell(context.formatDate(header.receivedDate)),
        Cell(Self.flagLetters(header.flags), header.flags.contains(.seen) ? nil : .bold),
      ]
      if showsAccount { row.append(Cell(byID[message.accountID]?.emailAddress ?? "")) }
      let sender = header.from.first.map { $0.name?.isEmpty == false ? $0.name! : $0.address } ?? ""
      row += [Cell(sender), Cell(header.subject ?? "(no subject)")]
      table.append(row)
    }
    context.printTable(table)
    if let next = page.nextCursor {
      context.note("More messages: add --cursor \(next.token)")
    }
    return ExitStatus.success
  }

  /// `N` unread, `F` flagged, `A` answered, `D` draft, `X` deleted, `-` for each absent one.
  static func flagLetters(_ flags: MessageFlags) -> String {
    [
      flags.contains(.seen) ? "-" : "N", flags.contains(.flagged) ? "F" : "-",
      flags.contains(.answered) ? "A" : "-", flags.contains(.draft) ? "D" : "-",
      flags.contains(.deleted) ? "X" : "-",
    ].joined()
  }
}
