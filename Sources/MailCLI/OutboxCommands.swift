import ArgumentParser
import Foundation
import MailEngine
import MailModel
import MailStore
import MailSync

// The outbox and the drafts (0026): what waits to be sent, what may have been sent, the Sent
// copies kept on this device only, and the messages that came back as drafts. A draft's text
// cannot be edited here: discard it and send anew.

/// An outbox entry's id on the command line.
private func entryID(_ text: String) -> OutboxEntryID? {
  guard let value = Int64(text), value > 0 else { return nil }
  return OutboxEntryID(rawValue: value)
}

private func draftID(_ text: String) -> DraftID? {
  guard let value = Int64(text), value > 0 else { return nil }
  return DraftID(rawValue: value)
}

private func copyID(_ text: String) -> SentCopyID? {
  guard let value = Int64(text), value > 0 else { return nil }
  return SentCopyID(rawValue: value)
}

private let entryHelp = ArgumentHelp(
  "The message's id in the outbox, as `outbox list` prints it.", valueName: "id")

struct OutboxCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "outbox",
    abstract: "List and act on the messages that wait to be sent, and on Sent copies kept here.",
    subcommands: [
      OutboxListCommand.self, OutboxSendAgainCommand.self, OutboxMarkSentCommand.self,
      OutboxDiscardCommand.self, OutboxReturnCommand.self, OutboxRetryCommand.self,
      OutboxRetryCopyCommand.self, OutboxDiscardCopyCommand.self,
    ])
}

// MARK: - outbox list

struct OutboxListCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "list",
    abstract: "List each account's outbox and the Sent copies kept on this device only.",
    discussion: """
      Read from the local store only. Each message shows its state: queued, waiting (with why \
      and when it is tried again), being sent, may have been sent (it needs `outbox mark-sent` \
      or `outbox send-again`), or sent with its Sent copy waiting for a Sent mailbox. A hold \
      on an account's sending (a rejected password) is shown with the account. Sent copies \
      kept on this device only are messages sent whose copy could not be put in the Sent \
      mailbox: `outbox retry-copy` tries again, `outbox discard-copy` lets it go.
      """)

  @OptionGroup var global: GlobalOptions

  @Option(help: "Show only this account: its ID (or a prefix of it), address or name.")
  var account: String?

  struct Document: Encodable {
    var accounts: [JSONOutput.AccountOutbox]
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let database = try await context.openDatabase()
    let accounts = try AccountSelection.select(account, from: try await database.accounts())
    let engine = context.localEngine(database: database)
    var outboxes: [JSONOutput.AccountOutbox] = []
    for account in accounts {
      outboxes.append(try await JSONOutput.AccountOutbox(account, engine))
    }
    if context.json {
      context.printDocument(Document(accounts: outboxes))
      return ExitStatus.success
    }
    guard !accounts.isEmpty else {
      context.note("No accounts. Add one with `\(AppIdentity.name) account add`.")
      return ExitStatus.success
    }
    var empty = true
    for (account, outbox) in zip(accounts, outboxes) where !outbox.isEmpty {
      if !empty { context.printLine() }
      empty = false
      OutboxText.print(account, outbox, context)
    }
    if empty {
      context.printLine(
        accounts.count == 1 ? "The outbox is empty." : "The outboxes are empty.")
    }
    return ExitStatus.success
  }
}

// MARK: - outbox send-again

struct OutboxSendAgainCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "send-again",
    abstract: "Send a message of the outbox again: one that may have been sent, or that waits.",
    discussion: """
      A message that may have been sent is sent afresh: it may then arrive twice (use \
      `outbox mark-sent` when it arrived). A message that waits for its next attempt is tried \
      now.

      \(sendDiscussion)
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: entryHelp)
  var id: String

  mutating func validate() throws {
    guard entryID(id) != nil else { throw ValidationError("\"\(id)\" is not an outbox id.") }
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    guard let id = entryID(id) else { throw CLIError.usage("No id.") }
    let run = try await ComposeRun.prepare(context)
    let found = try await run.engine.outboxEntry(id)
    let account = found.flatMap { run.account($0.accountID) }
    let engine = run.engine
    do {
      let (result, interrupted) = try await Cancellable.run(context) {
        try await engine.sendAgain(id)
      }
      return run.report(
        SendReport(result, account: account, accounts: run.accounts, interrupted: interrupted),
        context)
    } catch let error as CLIError where error.code == .interrupted {
      // What the store holds for it now: it may have been sent before the interrupt came.
      guard let found, let account else { throw error }
      return run.report(
        SendReport(
          interrupted: id, messageID: found.message.messageIDHeader,
          outcome: await run.outcome(ofInterrupted: id), account: account,
          accounts: run.accounts), context)
    } catch {
      throw run.explain(error, account: account)
    }
  }
}

// MARK: - outbox mark-sent

struct OutboxMarkSentCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "mark-sent",
    abstract: "Mark a message that may have been sent as sent: it arrived.",
    discussion: """
      Only for a message that may have been sent. It leaves the outbox, its copy is put in \
      the Sent mailbox as the account's Sent settings say, and the message it replies to is \
      marked answered; these are sent to the server as actions are.
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: entryHelp)
  var id: String

  mutating func validate() throws {
    guard entryID(id) != nil else { throw ValidationError("\"\(id)\" is not an outbox id.") }
  }

  struct Document: Encodable {
    var entry: String
    var account: JSONOutput.AccountDelivery
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    guard let id = entryID(id) else { throw CLIError.usage("No id.") }
    let run = try await ComposeRun.prepare(context)
    let account = try await run.existingEntry(id)
    let engine = run.engine
    let (delivery, interrupted) = try await run.sending(account, context) {
      try await engine.markAsSent(id)
    }
    return OutboxText.report(
      delivery, of: account, run: run, interrupted: interrupted,
      summary: "Outbox message \(id) marked as sent.", context
    ) { Document(entry: id.description, account: $0) }
  }
}

// MARK: - outbox discard

struct OutboxDiscardCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "discard",
    abstract: "Discard a message from the outbox, unsent.",
    discussion: """
      Not while it is being sent: the attempt's answer decides first. A message that may have \
      been sent is only removed from the outbox (it may have arrived). A message sent whose \
      copy waits for a Sent mailbox is removed without its copy.
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: entryHelp)
  var id: String

  mutating func validate() throws {
    guard entryID(id) != nil else { throw ValidationError("\"\(id)\" is not an outbox id.") }
  }

  struct Document: Encodable {
    var discarded: String
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    guard let id = entryID(id) else { throw CLIError.usage("No id.") }
    let run = try await ComposeRun.prepare(context)
    let account = try await run.existingEntry(id)
    do {
      try await run.engine.discardFromOutbox(id)
    } catch {
      throw run.explain(error, account: account)
    }
    if context.json {
      context.printDocument(Document(discarded: id.description))
    } else {
      context.printLine("Discarded outbox message \(id) of \(account.emailAddress).")
    }
    return ExitStatus.success
  }
}

// MARK: - outbox return

struct OutboxReturnCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "return",
    abstract: "Take a message back from the outbox into the drafts, unsent.",
    discussion: """
      Only while it is certainly unsent: queued, waiting, or in an attempt that has not handed \
      the whole message over. The draft can be shown, sent or discarded with `drafts`.
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: entryHelp)
  var id: String

  mutating func validate() throws {
    guard entryID(id) != nil else { throw ValidationError("\"\(id)\" is not an outbox id.") }
  }

  struct Document: Encodable {
    var entry: String
    var draft: String
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    guard let id = entryID(id) else { throw CLIError.usage("No id.") }
    let run = try await ComposeRun.prepare(context)
    let account = try await run.existingEntry(id)
    let draft: Draft
    do {
      draft = try await run.engine.returnToDrafts(id)
    } catch {
      throw run.explain(error, account: account)
    }
    if context.json {
      context.printDocument(Document(entry: id.description, draft: draft.id.description))
    } else {
      context.printLine(
        "Outbox message \(id) of \(account.emailAddress) is draft \(draft.id) now, not sent. "
          + "See it with `\(AppIdentity.name) drafts show \(draft.id)`.")
    }
    return ExitStatus.success
  }
}

// MARK: - outbox retry

struct OutboxRetryCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "retry",
    abstract: "Send the outbox now: release a hold on sending, and try the messages that wait.",
    discussion: """
      For after you fixed what held an account's sending (a rejected password; `account \
      set-outgoing` releases that hold too), or to try the waiting messages now instead of at \
      the next sync. Messages that may have been sent are left as they are: each needs \
      `outbox mark-sent` or `outbox send-again`.

      \(sendDiscussion)
      """)

  @OptionGroup var global: GlobalOptions

  @Option(help: "Only this account: its ID (or a prefix of it), address or name.")
  var account: String?

  struct Document: Encodable {
    var messages: [JSONOutput.SendInfo]
    var interrupted: Bool
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let run = try await ComposeRun.prepare(context)
    let accounts = try AccountSelection.select(account, from: run.accounts)
    let engine = run.engine
    var reports: [SendReport] = []
    var interrupted = false
    for account in accounts {
      let entries = try await engine.outbox(of: account.id)
      let held = try await engine.sentSettings(of: account.id).hold != nil
      // Nothing to send: no call, so no lock is taken.
      guard held || entries.contains(where: { $0.state.isUnsent && $0.state != .mayHaveBeenSent })
      else { continue }
      let id = account.id
      do {
        let (outcomes, cut) = try await Cancellable.run(context) {
          try await engine.retrySending(of: id)
        }
        interrupted = interrupted || cut
        for entry in entries where entry.state.isUnsent {
          guard let outcome = outcomes[entry.id] else { continue }
          reports.append(
            SendReport(
              SendResult(
                entry: entry.id, messageID: entry.message.messageIDHeader, outcome: outcome),
              account: account, accounts: run.accounts, interrupted: cut))
        }
      } catch let error as CLIError where error.code == .interrupted {
        // What the store holds now for each message the retry may have tried: some may have
        // been sent before the interrupt came.
        interrupted = true
        for entry in entries where entry.state.isUnsent && entry.state != .mayHaveBeenSent {
          reports.append(
            SendReport(
              interrupted: entry.id, messageID: entry.message.messageIDHeader,
              outcome: await run.outcome(ofInterrupted: entry.id), account: account,
              accounts: run.accounts))
        }
      } catch {
        throw run.explain(error, account: account)
      }
      if interrupted { break }
    }
    // The worst outcome; cut short by SIGINT or SIGTERM, 130 unless a message needs more
    // (it may have been sent, or it came back).
    var status =
      reports.map(\.status).max { SendReport.rank($0) < SendReport.rank($1) }
      ?? ExitStatus.success
    if interrupted && SendReport.rank(status) < SendReport.rank(ExitStatus.interrupted) {
      status = ExitStatus.interrupted
    }
    if context.json {
      context.printDocument(Document(messages: reports.map(\.json), interrupted: interrupted))
      return status
    }
    if reports.isEmpty && !interrupted {
      context.printLine("Nothing to send.")
    }
    for report in reports { report.print(context) }
    if interrupted {
      context.note(
        "Interrupted: the lines above say what became of each message tried; the outboxes not "
          + "tried yet stay as they were (`\(AppIdentity.name) outbox list`).")
    }
    return status
  }
}

// MARK: - outbox retry-copy, discard-copy

struct OutboxRetryCopyCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "retry-copy",
    abstract: "Put a Sent copy kept on this device only in the Sent mailbox again.",
    discussion: """
      The copy is appended to the account's Sent mailbox through the queue of actions, sent \
      as an action is. An account without a Sent mailbox needs one first (`account set-sent \
      --mailbox`).
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(
    help: ArgumentHelp(
      "The copy's id, as `outbox list` prints it under the Sent copies.", valueName: "id"))
  var id: String

  mutating func validate() throws {
    guard copyID(id) != nil else { throw ValidationError("\"\(id)\" is not a Sent copy's id.") }
  }

  struct Document: Encodable {
    var copy: String
    var account: JSONOutput.AccountDelivery
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    guard let id = copyID(id) else { throw CLIError.usage("No id.") }
    let run = try await ComposeRun.prepare(context)
    let account = try await run.keptCopyAccount(id)
    let engine = run.engine
    let (delivery, interrupted) = try await run.sending(account, context) {
      try await engine.retrySentCopy(id)
    }
    return OutboxText.report(
      delivery, of: account, run: run, interrupted: interrupted,
      summary: "Sent copy \(id) queued for the Sent mailbox.", context
    ) { Document(copy: id.description, account: $0) }
  }
}

struct OutboxDiscardCopyCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "discard-copy",
    abstract: "Let a Sent copy kept on this device only go: the message stays sent.")

  @OptionGroup var global: GlobalOptions

  @Argument(
    help: ArgumentHelp(
      "The copy's id, as `outbox list` prints it under the Sent copies.", valueName: "id"))
  var id: String

  mutating func validate() throws {
    guard copyID(id) != nil else { throw ValidationError("\"\(id)\" is not a Sent copy's id.") }
  }

  struct Document: Encodable {
    var discarded: String
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    guard let id = copyID(id) else { throw CLIError.usage("No id.") }
    let run = try await ComposeRun.prepare(context)
    let account = try await run.keptCopyAccount(id)
    do {
      try await run.engine.discardKeptSentCopy(id)
    } catch {
      throw run.explain(error, account: account)
    }
    if context.json {
      context.printDocument(Document(discarded: id.description))
    } else {
      context.printLine("Discarded Sent copy \(id) of \(account.emailAddress).")
    }
    return ExitStatus.success
  }
}

extension ComposeRun {
  /// The account of an outbox entry; `notFound` for one that is not stored.
  func existingEntry(_ id: OutboxEntryID) async throws -> Account {
    guard let entry = try await engine.outboxEntry(id), let account = account(entry.accountID)
    else { throw explain(OutgoingMailError.outboxEntryNotFound(id)) }
    return account
  }

  /// The account of a kept Sent copy; `notFound` for one that is not kept.
  func keptCopyAccount(_ id: SentCopyID) async throws -> Account {
    for account in accounts
    where try await engine.sentCopiesKeptOnDevice(of: account.id).contains(where: { $0.id == id }) {
      return account
    }
    throw explain(OutgoingMailError.sentCopyNotKept(id))
  }

  /// A stored draft and its account; `notFound` for one that is not stored.
  func existingDraft(_ id: DraftID) async throws -> (Draft, Account) {
    guard let draft = try await engine.draft(id), let account = account(draft.accountID) else {
      throw explain(OutgoingMailError.draftNotFound(id))
    }
    return (draft, account)
  }
}

// MARK: - drafts

struct DraftsCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "drafts",
    abstract: "List, show, send and discard drafts, among them messages that came back unsent.",
    discussion: """
      A message the server refused for good (an unknown recipient, say) comes back as a \
      draft, with why. A draft's text cannot be edited with \(AppIdentity.name): discard it \
      and send the message anew.
      """,
    subcommands: [
      DraftsListCommand.self, DraftsShowCommand.self, DraftsSendCommand.self,
      DraftsDiscardCommand.self,
    ])
}

private let draftHelp = ArgumentHelp(
  "The draft's id, as `drafts list` prints it.", valueName: "id")

struct DraftsListCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "list", abstract: "List each account's drafts, the last saved first.")

  @OptionGroup var global: GlobalOptions

  @Option(help: "Show only this account: its ID (or a prefix of it), address or name.")
  var account: String?

  struct AccountDrafts: Encodable {
    var account: JSONOutput.AccountInfo
    var drafts: [JSONOutput.DraftInfo]
  }

  struct Document: Encodable {
    var accounts: [AccountDrafts]
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let database = try await context.openDatabase()
    let accounts = try AccountSelection.select(account, from: try await database.accounts())
    let engine = context.localEngine(database: database)
    var groups: [AccountDrafts] = []
    for account in accounts {
      var infos: [JSONOutput.DraftInfo] = []
      for draft in try await engine.drafts(of: account.id) {
        infos.append(JSONOutput.DraftInfo(draft))
      }
      groups.append(AccountDrafts(account: JSONOutput.AccountInfo(account), drafts: infos))
    }
    if context.json {
      context.printDocument(Document(accounts: groups))
      return ExitStatus.success
    }
    guard groups.contains(where: { !$0.drafts.isEmpty }) else {
      context.printLine("No drafts.")
      return ExitStatus.success
    }
    var table = Table(columns: [
      .init(header: "ID", alignRight: true), .init(header: "ACCOUNT", flexible: true, minimum: 8),
      .init(header: "KIND"), .init(header: "TO", flexible: true, minimum: 8),
      .init(header: "SUBJECT", flexible: true, minimum: 8), .init(header: "SAVED"),
      .init(header: "NOTE", flexible: true, minimum: 8),
    ])
    for group in groups {
      for draft in group.drafts {
        table.append([
          Cell(draft.id), Cell(group.account.email), Cell(draft.kind),
          Cell(draft.to.map(\.address).joined(separator: ", ")),
          Cell(draft.subject ?? "(no subject)"), Cell(context.formatDate(draft.savedAt)),
          draft.returned.map { Cell("returned: \($0.error.message)", .red) } ?? Cell(""),
        ])
      }
    }
    context.printTable(table)
    return ExitStatus.success
  }
}

struct DraftsShowCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "show",
    abstract: "Show a draft: its recipients, subject, attachments and text.",
    discussion: """
      A message that came back unsent is shown as it was written, with why it came back and \
      the address the server refused.
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: draftHelp)
  var id: String

  mutating func validate() throws {
    guard draftID(id) != nil else { throw ValidationError("\"\(id)\" is not a draft's id.") }
  }

  struct Document: Encodable {
    var account: String
    var email: String
    var draft: JSONOutput.DraftInfo
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    guard let id = draftID(id) else { throw CLIError.usage("No id.") }
    let run = try await ComposeRun.prepare(context)
    let (draft, account) = try await run.existingDraft(id)
    let info: JSONOutput.DraftInfo
    do {
      info = try await JSONOutput.DraftInfo(showing: draft, run.engine)
    } catch {
      throw run.explain(error, account: account)
    }
    let status = info.messageUnreadable == true ? ExitStatus.failure : ExitStatus.success
    if context.json {
      context.printDocument(
        Document(account: account.id.description, email: account.emailAddress, draft: info))
      return status
    }
    context.printLine("Draft:    \(info.id) (\(info.kind)) of \(account.emailAddress)")
    for (label, list) in [("To:      ", info.to), ("Cc:      ", info.cc), ("Bcc:     ", info.bcc)]
    where !list.isEmpty {
      let shown = list.map { address in
        address.name.map { "\($0) <\(address.address)>" } ?? address.address
      }
      context.printLine("\(label) \(shown.joined(separator: ", "))")
    }
    context.printLine("Subject:  \(info.subject ?? "(no subject)")")
    context.printLine("Saved:    \(context.formatDate(info.savedAt))")
    if let returned = info.returned {
      context.printLine(
        "Returned: \(context.formatDate(returned.returnedAt)): \(returned.error.message)",
        style: .red)
      if let address = returned.refusedAddress {
        context.printLine("Refused:  \(address)", style: .red)
      }
    }
    for attachment in info.attachments ?? [] {
      context.printLine(
        "Attached: \(attachment.name) (\(attachment.mediaType), "
          + "\(BodyText.size(attachment.size)))")
    }
    if info.messageUnreadable == true {
      context.printLine()
      context.printLine(
        "The message as it was written cannot be read: its text and attachments are not shown, "
          + "and it cannot be sent again. Discard it with "
          + "`\(AppIdentity.name) drafts discard \(info.id)` and send anew.", style: .red)
      return status
    }
    context.printLine()
    context.printLine("\(lines: info.text ?? "")")
    if info.returned != nil {
      context.note(
        "Send it as it is with `\(AppIdentity.name) drafts send \(info.id)`, or discard it with "
          + "`\(AppIdentity.name) drafts discard \(info.id)` and send anew.")
    }
    return ExitStatus.success
  }
}

struct DraftsSendCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "send",
    abstract: "Send a draft as it is stored.",
    discussion: """
      A message that came back unsent is sent as it was written, as a new message.

      \(sendDiscussion)
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: draftHelp)
  var id: String

  mutating func validate() throws {
    guard draftID(id) != nil else { throw ValidationError("\"\(id)\" is not a draft's id.") }
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    guard let id = draftID(id) else { throw CLIError.usage("No id.") }
    let run = try await ComposeRun.prepare(context)
    let (draft, account) = try await run.existingDraft(id)
    return try await run.sendingDraft(draft, of: account, context)
  }
}

struct DraftsDiscardCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "discard", abstract: "Discard a draft with its attachments.")

  @OptionGroup var global: GlobalOptions

  @Argument(help: draftHelp)
  var id: String

  mutating func validate() throws {
    guard draftID(id) != nil else { throw ValidationError("\"\(id)\" is not a draft's id.") }
  }

  struct Document: Encodable {
    var discarded: String
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    guard let id = draftID(id) else { throw CLIError.usage("No id.") }
    let run = try await ComposeRun.prepare(context)
    let (_, account) = try await run.existingDraft(id)
    do {
      try await run.engine.discardDraft(id)
    } catch {
      throw run.explain(error, account: account)
    }
    if context.json {
      context.printDocument(Document(discarded: id.description))
    } else {
      context.printLine("Discarded draft \(id) of \(account.emailAddress).")
    }
    return ExitStatus.success
  }
}

// MARK: - Shared text and shapes

/// The outbox in words.
enum OutboxText {
  /// The kind of outcome an entry still in the outbox stands for.
  static func result(_ entry: OutboxEntry) -> SendReport.Result {
    if entry.accountHold != nil, entry.state != .mayHaveBeenSent { return .held }
    switch entry.state {
    case .queued: return .queued
    case .waiting: return .waiting
    case .sending, .awaitingAnswer: return .beingSent
    case .mayHaveBeenSent: return .mayHaveBeenSent
    case .sentCopyWaiting: return .sent
    }
  }

  /// A failure the outbox recorded, as an error: its code, and the engine's words.
  static func error(_ failure: SendFailure) -> CLIError {
    let code: CLIError.Code =
      switch failure.reason {
      case .noAnswer, .temporary, .recipientRefusedForNow, .recipientLimit, .answerLost: .network
      case .authenticationRejected: .authenticationRejected
      case .recipientRefused: .recipientRefused
      case .tooLarge: .tooLarge
      case .permanent: .server
      case .fileMissing: .store
      case .takenBack: .failed
      }
    return CLIError(code, "\(failure.message)")
  }

  /// `text` ending with a full stop.
  static func sentence(_ text: HumanText) -> HumanText {
    guard let last = text.raw.last, !".!?".contains(last) else { return text }
    return text + "."
  }

  /// What the command would have done to an entry, for a refusal.
  static func verb(_ transition: OutboxTransition) -> String {
    switch transition {
    case .sendAgain: "sent again"
    case .recordSent, .fileSentCopy: "marked as sent"
    case .returnToDrafts: "taken back into the drafts"
    case .discard: "discarded"
    default: "changed"
    }
  }

  /// What an entry is, after "it".
  static func stateWords(_ state: OutboxState) -> String {
    switch state {
    case .queued: "is queued"
    case .waiting: "waits for its next attempt"
    case .sending, .awaitingAnswer: "is being sent"
    case .mayHaveBeenSent: "may have been sent"
    case .sentCopyWaiting: "was sent (its Sent copy waits for a Sent mailbox)"
    }
  }

  /// An entry's state for a table.
  static func stateLabel(_ entry: JSONOutput.OutboxMessage) -> Cell {
    if entry.held { return Cell("held", .red) }
    switch entry.state {
    case OutboxState.queued.rawValue: return Cell("queued")
    case OutboxState.waiting.rawValue: return Cell("waiting", .yellow)
    case OutboxState.mayHaveBeenSent.rawValue: return Cell("may have been sent", .red)
    case OutboxState.sentCopyWaiting.rawValue: return Cell("sent, copy waits")
    default: return Cell("being sent")
    }
  }

  /// Writes an account's outbox: the hold, the messages, the kept Sent copies.
  static func print(
    _ account: Account, _ outbox: JSONOutput.AccountOutbox, _ context: CommandContext
  ) {
    let name = AppIdentity.name
    let email = account.emailAddress
    context.printLine("\(email):", style: .bold)
    if let hold = outbox.hold {
      context.printLine(
        "  Sending is held since \(context.formatDate(hold.since)): "
          + sentence("\(hold.error.message)") + " Fix it (`\(name) account set-outgoing "
          + "\(email)`), then send with `\(name) outbox retry --account \(email)`.", style: .red)
    }
    if !outbox.messages.isEmpty {
      var table = Table(columns: [
        .init(header: "ID", alignRight: true), .init(header: "STATE"),
        .init(header: "TO", flexible: true, minimum: 8),
        .init(header: "SUBJECT", flexible: true, minimum: 8), .init(header: "QUEUED"),
        .init(header: "WHY", flexible: true, minimum: 8),
      ])
      for message in outbox.messages {
        var why = message.error?.message ?? ""
        if let retry = message.retryAfter, message.state == OutboxState.waiting.rawValue {
          why += (why.isEmpty ? "" : "; ") + "tried again from \(context.formatDate(retry))"
        }
        table.append([
          Cell(message.id), stateLabel(message),
          Cell(message.to.map(\.address).joined(separator: ", ")),
          Cell(message.subject ?? "(no subject)"), Cell(context.formatDate(message.queuedAt)),
          Cell(why),
        ])
      }
      context.printTable(table, indent: "  ")
      for message in outbox.messages where message.state == OutboxState.mayHaveBeenSent.rawValue {
        context.printLine(
          "  Message \(message.id) may have been sent: if it arrived, `\(name) outbox mark-sent "
            + "\(message.id)`; if not, `\(name) outbox send-again \(message.id)`.")
        if let check = message.sentCopyCheck {
          context.printLine("    " + sentCopyCheck(check, context))
        }
      }
    }
    if !outbox.keptSentCopies.isEmpty {
      context.printLine("  Sent copies kept on this device only:")
      var table = Table(columns: [
        .init(header: "COPY", alignRight: true), .init(header: "SENT"),
        .init(header: "TO", flexible: true, minimum: 8),
        .init(header: "SUBJECT", flexible: true, minimum: 8),
        .init(header: "WHY", flexible: true, minimum: 8),
      ])
      for copy in outbox.keptSentCopies {
        table.append([
          Cell(copy.id), Cell(context.formatDate(copy.sentAt)),
          Cell(copy.to.map(\.address).joined(separator: ", ")),
          Cell(copy.subject ?? "(no subject)"),
          Cell(keptReason(copy.reason) + (copy.serverAnswer.map { ": \($0)" } ?? "")),
        ])
      }
      context.printTable(table, indent: "  ")
      context.printLine(
        "  Put one in the Sent mailbox with `\(name) outbox retry-copy ID`, or let it go with "
          + "`\(name) outbox discard-copy ID`.")
    }
  }

  /// What the last look in the Sent mailbox found for a message that may have been sent: the
  /// evidence, never a verdict.
  static func sentCopyCheck(
    _ check: JSONOutput.OutboxMessage.SentCopyCheck, _ context: CommandContext
  ) -> HumanText {
    let when = context.formatDate(check.checkedAt)
    return check.found
      ? "A copy with its Message-ID was in the account's Sent mailbox (seen \(when)): it most "
        + "likely went out."
      : "No copy with its Message-ID was in the account's Sent mailbox when last checked "
        + "(\(when)). That does not show it was not sent: the provider may file it later."
  }

  static func keptReason(_ reason: String) -> String {
    switch KeptSentCopyReason(rawValue: reason) {
    case .refused?: "refused by the server"
    case .failed?: "failed"
    case .sentMailboxGone?: "Sent mailbox gone"
    case nil: reason
    }
  }

  /// Writes what became of an action on the outbox sent through the queue of actions
  /// (`outbox mark-sent`, `outbox retry-copy`), and returns the exit status.
  static func report<Document: Encodable>(
    _ delivery: ActionDelivery, of account: Account, run: ComposeRun, interrupted: Bool,
    summary: HumanText, _ context: CommandContext,
    document: (JSONOutput.AccountDelivery) -> Document
  ) -> Int32 {
    let shown = Delivery(account: account, delivery: delivery, store: run.store)
    let status =
      interrupted
      ? ExitStatus.interrupted
      : (shown.undone.isEmpty ? ExitStatus.success : ExitStatus.failure)
    if context.json {
      context.printDocument(document(shown.json))
      return status
    }
    context.printLine(summary)
    shown.print(context)
    if !shown.undone.isEmpty {
      context.note(
        "Undone actions stay listed in `\(AppIdentity.name) status` until dismissed "
          + "(`\(AppIdentity.name) status --dismiss`).")
    }
    if interrupted {
      context.note("Interrupted: what was not sent stays queued; the next sync sends it.")
    }
    return status
  }
}

extension SendReport {
  /// How bad an exit status is, to report the worst of several: a message cut short and not
  /// sent counts less than one that needs the user (held, may have been sent) or came back.
  static func rank(_ status: Int32) -> Int {
    switch status {
    case ExitStatus.success: 0
    case ExitStatus.interrupted: 1
    case ExitStatus.needsAttention: 2
    default: 3
    }
  }
}

extension JSONOutput {
  /// A message in the outbox.
  struct OutboxMessage: Encodable {
    var id: String
    /// `queued`, `waiting`, `sending`, `awaitingAnswer`, `mayHaveBeenSent` or
    /// `sentCopyWaiting`.
    var state: String
    /// Whether the account's sending is held (see the account's `hold`).
    var held: Bool
    /// `new`, `reply`, `replyAll` or `forward`.
    var kind: String
    var messageId: String
    var subject: String?
    var to: [Address]
    var cc: [Address]
    var bcc: [Address]
    var queuedAt: Date
    var attempts: Int
    var failures: Int
    /// Why its last attempt failed.
    var error: ErrorInfo?
    var lastErrorAt: Date?
    /// With `waiting`: when it is tried again by itself.
    var retryAfter: Date?
    /// With `sentCopyWaiting`: when it was sent.
    var sentAt: Date?
    /// With `mayHaveBeenSent`, for an account whose provider files sent mail itself: what the
    /// last look in its Sent mailbox found; left out while none was made. Evidence only.
    var sentCopyCheck: SentCopyCheck?

    /// What the last look in the Sent mailbox found for a message that may have been sent.
    struct SentCopyCheck: Encodable {
      /// Whether a message with its Message-ID was there.
      var found: Bool
      /// When the sync of the Sent mailbox that the look read began.
      var checkedAt: Date

      init?(_ evidence: SentCopyEvidence?) {
        switch evidence {
        case nil: return nil
        case .notFound(let checkedAt)?: (found, self.checkedAt) = (false, checkedAt)
        case .found(let foundAt, _)?: (found, checkedAt) = (true, foundAt)
        }
      }
    }

    init(_ entry: OutboxEntry) {
      id = entry.id.description
      state = entry.state.rawValue
      held = entry.accountHold != nil
      kind = entry.message.kind.rawValue
      messageId = entry.message.messageIDHeader
      subject = entry.message.subject
      to = entry.message.to.map(Address.init)
      cc = entry.message.cc.map(Address.init)
      bcc = entry.message.bcc.map(Address.init)
      queuedAt = entry.queuedAt
      attempts = entry.attemptCount
      failures = entry.failureCount
      error = entry.lastError.map { ErrorInfo(OutboxText.error($0)) }
      lastErrorAt = entry.lastErrorAt
      retryAfter = entry.retryAfter
      sentAt = entry.sentAt
      sentCopyCheck =
        entry.state == .mayHaveBeenSent ? SentCopyCheck(entry.sentCopyEvidence) : nil
    }
  }

  /// A hold on an account's sending: why, and since when.
  struct Hold: Encodable {
    var error: ErrorInfo
    var since: Date
  }

  /// A Sent copy kept on this device only.
  struct KeptSentCopyInfo: Encodable {
    var id: String
    var subject: String?
    var to: [Address]
    var date: Date
    var sentAt: Date
    /// `refused`, `failed` or `sentMailboxGone`.
    var reason: String
    var serverAnswer: String?

    init(_ copy: KeptSentCopy) {
      id = copy.id.description
      subject = copy.subject
      to = copy.to.map(Address.init)
      date = copy.date
      sentAt = copy.sentAt
      reason = copy.reason.rawValue
      serverAnswer = copy.serverAnswer
    }
  }

  /// An account's outbox: the hold, the messages, the Sent copies kept on this device only.
  struct AccountOutbox: Encodable {
    var account: AccountInfo
    var hold: Hold?
    var messages: [OutboxMessage]
    var keptSentCopies: [KeptSentCopyInfo]

    var isEmpty: Bool { hold == nil && messages.isEmpty && keptSentCopies.isEmpty }

    init(_ account: Account, _ engine: MailEngine) async throws {
      self.account = AccountInfo(account)
      hold = try await engine.sentSettings(of: account.id).hold.map {
        Hold(error: ErrorInfo(OutboxText.error($0.failure)), since: $0.since)
      }
      messages = try await engine.outbox(of: account.id).map(OutboxMessage.init)
      keptSentCopies = try await engine.sentCopiesKeptOnDevice(of: account.id).map(
        KeptSentCopyInfo.init)
    }
  }

  /// Why a message came back as a draft.
  struct Returned: Encodable {
    var error: ErrorInfo
    /// The address the server refused, when it refused one.
    var refusedAddress: String?
    var returnedAt: Date
  }

  /// An attachment of a draft.
  struct DraftAttachmentInfo: Encodable {
    var name: String
    var mediaType: String
    var size: Int64
  }

  /// A draft. A message that came back unsent is shown as it was written.
  struct DraftInfo: Encodable {
    var id: String
    /// `new`, `reply`, `replyAll` or `forward`.
    var kind: String
    var subject: String?
    var to: [Address]
    var cc: [Address]
    var bcc: [Address]
    /// Left out for a message that came back unsent, except with `drafts show`: its
    /// attachments are in the message as it was written, which only `drafts show` reads.
    var attachments: [DraftAttachmentInfo]?
    var createdAt: Date
    var savedAt: Date
    var returned: Returned?
    /// With `drafts show`: the text.
    var text: String?
    /// With `drafts show`: `true` when the message that came back cannot be read (its text and
    /// attachments are not shown).
    var messageUnreadable: Bool?

    /// A draft as the store lists it, without reading the message of one that came back
    /// (`drafts list`, `status`): a message that cannot be read never hides its draft.
    init(_ draft: Draft) {
      let content = draft.content
      id = draft.id.description
      kind = content.kind.rawValue
      subject = content.subject
      to = content.to.map(Address.init)
      cc = content.cc.map(Address.init)
      bcc = content.bcc.map(Address.init)
      attachments =
        draft.returned?.file != nil
        ? nil
        : draft.attachments.map {
          DraftAttachmentInfo(name: $0.name, mediaType: $0.mediaType, size: $0.file.size)
        }
      createdAt = draft.createdAt
      savedAt = draft.updatedAt
      returned = draft.returned.map {
        Returned(
          error: ErrorInfo(OutboxText.error($0.reason)), refusedAddress: $0.reason.address,
          returnedAt: $0.returnedAt)
      }
    }

    /// A draft with its text and attachments (`drafts show`): those of a message that came
    /// back are read from the message as it was written. When it cannot be read, the draft
    /// is still shown as the store lists it, with ``messageUnreadable`` set.
    init(showing draft: Draft, _ engine: MailEngine) async throws {
      self.init(draft)
      guard draft.returned?.file != nil else {
        text = draft.content.text
        return
      }
      do {
        guard let held = try await engine.returnedMessageContent(of: draft.id) else {
          text = draft.content.text
          return
        }
        let content = held.content
        subject = content.subject
        to = content.to.map(Address.init)
        cc = content.cc.map(Address.init)
        bcc = content.bcc.map(Address.init)
        attachments = held.attachments.map {
          DraftAttachmentInfo(name: $0.name, mediaType: $0.mediaType, size: $0.size)
        }
        text = content.text
      } catch ComposeError.returnedMessageUnreadable {
        messageUnreadable = true
      }
    }
  }
}

extension JSONOutput.ErrorInfo {
  init(_ error: CLIError) {
    self.init(code: error.code.rawValue, message: error.message.raw)
  }
}
