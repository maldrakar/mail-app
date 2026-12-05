import ArgumentParser
import Foundation
import MailEngine
import MailModel
import MailStore
import MailSync

// The user's actions on messages (0020): `mark`, `move` and `delete`. Each records the action
// in the store at once and sends it to the server when no other process syncs the data
// directory; while one does, it is left queued for that process.

/// The help shared by the commands' message ids.
private let messageIDsHelp = ArgumentHelp(
  "The messages' ids, as `messages --json` prints them (the ID column of `messages`). Several "
    + "may be given, of several accounts.",
  valueName: "id")

/// How the actions run, the same for every action command.
private let actionDiscussion = """
  The change is made on this device at once and sent to the server now, unless another \
  \(AppIdentity.name) process syncs the data directory (for example a sync with --watch): the \
  change is then left queued for that process, which sends it. When the server cannot be \
  reached, the change stays queued and the next sync (or action on the account) sends it. An \
  action the server refuses is undone here and listed in `status` until dismissed.
  """

// MARK: - mark

struct MarkCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "mark",
    abstract: "Mark messages read or unread, flagged or unflagged.",
    discussion: actionDiscussion)

  /// The change `mark` makes.
  enum Change: String, EnumerableFlag {
    case read, unread, flagged, unflagged

    static func help(for value: Change) -> ArgumentHelp? {
      switch value {
      case .read: "Mark the messages read."
      case .unread: "Mark the messages unread."
      case .flagged: "Flag the messages."
      case .unflagged: "Remove the messages' flag."
      }
    }
  }

  @OptionGroup var global: GlobalOptions

  @Flag var change: Change

  @Argument(help: messageIDsHelp)
  var messages: [String]

  mutating func validate() throws {
    try MessageIDs.validate(messages)
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let action = try await ActionRun.prepare(MessageIDs.parse(messages), context)
    let ids = action.ids
    let change = change
    let result = try await action.run(context) { engine in
      switch change {
      case .read: try await engine.setRead(true, on: ids)
      case .unread: try await engine.setRead(false, on: ids)
      case .flagged: try await engine.setFlagged(true, on: ids)
      case .unflagged: try await engine.setFlagged(false, on: ids)
      }
    }
    let count = MessageIDs.count(ids.count)
    let (name, summary): (String, HumanText) =
      switch change {
      case .read: ("markRead", "Marked \(count) read.")
      case .unread: ("markUnread", "Marked \(count) unread.")
      case .flagged: ("flag", "Flagged \(count).")
      case .unflagged: ("unflag", "Unflagged \(count).")
      }
    return try await action.report(result, name: name, summary: summary, context)
  }
}

// MARK: - move

struct MoveCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "move",
    abstract: "Move messages to another mailbox of their account.",
    discussion: """
      The target is given by its path (--to), looked up in each message's account, or by its \
      role (--role, for example archive), so messages of several accounts can be moved in one \
      call, each within its own account.

      \(actionDiscussion)
      """)

  @OptionGroup var global: GlobalOptions

  @Option(
    help: ArgumentHelp(
      "The target mailbox's path, as `mailboxes` shows it, in each message's account.",
      valueName: "path"))
  var to: String?

  @Option(
    help: ArgumentHelp(
      "Instead of --to: the mailbox with this role in each message's account "
        + "(\(MailboxRole.allCases.filter { $0 != .none }.map(\.rawValue).joined(separator: ", ")))."
    ))
  var role: String?

  @Argument(help: messageIDsHelp)
  var messages: [String]

  mutating func validate() throws {
    try MessageIDs.validate(messages)
    switch (to, role) {
    case (nil, nil): throw ValidationError("Give the target mailbox with --to or --role.")
    case (.some, .some): throw ValidationError("--to and --role do not go together.")
    default: break
    }
    if let role {
      guard let parsed = MailboxRole(rawValue: role), parsed != .none else {
        throw ValidationError("Unknown role \"\(role)\".")
      }
    }
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let action = try await ActionRun.prepare(MessageIDs.parse(messages), context)
    // The target in each account, looked up before anything is recorded.
    var targets: [AccountID: MailboxID] = [:]
    for account in action.accounts {
      let mailboxes = try await action.database.mailboxes(of: account.id)
      if let to {
        guard let found = mailboxes.first(where: { $0.mailbox.path == to }) else {
          throw CLIError(
            .notFound,
            "\(account.emailAddress) has no mailbox \"\(to)\"; list them with "
              + "`\(AppIdentity.name) mailboxes`.")
        }
        targets[account.id] = found.id
      } else if let role, let parsed = MailboxRole(rawValue: role) {
        guard let found = mailboxes.first(where: { $0.mailbox.role == parsed }) else {
          throw CLIError(
            .notFound,
            "\(account.emailAddress) has no \(role) mailbox (yet); run `\(AppIdentity.name) sync`, "
              + "or give the target with --to.")
        }
        targets[account.id] = found.id
      }
    }
    let ids = action.ids
    let chosen = targets
    let result = try await action.run(context) { engine in
      try await engine.move(ids, to: chosen)
    }
    let count = MessageIDs.count(ids.count)
    let summary: HumanText =
      if let to { "Moved \(count) to \(to)." } else {
        "Moved \(count) to the \(role ?? "") mailbox."
      }
    return try await action.report(result, name: "move", summary: summary, context)
  }
}

// MARK: - delete

struct DeleteCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "delete",
    abstract: "Delete messages: move them to their account's Trash.",
    discussion: """
      A message moves to its account's Trash: the mailbox the server marks as Trash, or, when \
      the server marks none, the one chosen with --trash (remembered for the account). Without \
      a Trash the command refuses, and nothing changes: give --trash, or --for-good. A message \
      already in the Trash is removed for good only with --for-good.

      \(actionDiscussion)
      """)

  @OptionGroup var global: GlobalOptions

  @Option(
    help: ArgumentHelp(
      "For an account whose server marks no mailbox as Trash: use the mailbox at this path as "
        + "its Trash, now and later (remembered for the account).",
      valueName: "path"))
  var trash: String?

  @Flag(
    help: ArgumentHelp(
      "Remove the messages for good, wherever they are, without moving them to the Trash. There "
        + "is no way back."))
  var forGood = false

  @Argument(help: messageIDsHelp)
  var messages: [String]

  mutating func validate() throws {
    try MessageIDs.validate(messages)
    if trash != nil, forGood {
      throw ValidationError("--trash and --for-good do not go together.")
    }
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let action = try await ActionRun.prepare(MessageIDs.parse(messages), context)
    if let trash { try await choose(trash, action, context) }
    let ids = action.ids
    let forGood = forGood
    let result = try await action.run(context) { engine in
      if forGood { try await engine.removeForGood(ids) } else { try await engine.delete(ids) }
    }
    let count = MessageIDs.count(ids.count)
    return try await action.report(
      result, name: forGood ? "removeForGood" : "delete",
      summary: forGood ? "Removed \(count) for good." : "Moved \(count) to the Trash.", context)
  }

  /// Makes the mailbox at `path` the Trash of each account of the messages whose server marks
  /// none. Every such account must have it; an account with a marked Trash keeps that one.
  private func choose(_ path: String, _ action: ActionRun, _ context: CommandContext)
    async throws
  {
    var chosen: [(Account, MailboxID)] = []
    for account in action.accounts {
      let mailboxes = try await action.database.mailboxes(of: account.id)
      if let marked = mailboxes.first(where: { $0.mailbox.role == .trash }) {
        context.note(
          "\(account.emailAddress): its server marks \(marked.mailbox.path) as Trash, which is "
            + "used; --trash is not.")
        continue
      }
      guard let found = mailboxes.first(where: { $0.mailbox.path == path }) else {
        throw CLIError(
          .notFound,
          "\(account.emailAddress) has no mailbox \"\(path)\"; list them with "
            + "`\(AppIdentity.name) mailboxes`.")
      }
      chosen.append((account, found.id))
    }
    for (account, mailbox) in chosen {
      do {
        try await action.engine.setChosenTrash(mailbox, for: account.id)
      } catch {
        throw action.explain(error)
      }
      context.note("\(account.emailAddress): \(path) is now its Trash.")
    }
  }
}

// MARK: - Running an action

/// Message ids on the command line.
enum MessageIDs {
  static func validate(_ texts: [String]) throws {
    guard !texts.isEmpty else { throw ValidationError("Give at least one message id.") }
    for text in texts where ShowCommand.reference(text) == nil {
      throw ValidationError("\"\(text)\" is not a message id printed by `messages`.")
    }
  }

  /// The ids, each once, in the order given.
  static func parse(_ texts: [String]) -> [MessageID] {
    var ids: [MessageID] = []
    for text in texts {
      guard let id = ShowCommand.reference(text), !ids.contains(id) else { continue }
      ids.append(id)
    }
    return ids
  }

  /// "1 message", "2 messages".
  static func count(_ count: Int) -> String {
    count == 1 ? "1 message" : "\(count) messages"
  }
}

/// An action about to run: the store, an engine, and the messages' accounts.
///
/// The store is opened without the data directory's lock: the engine takes it itself to send
/// (another command holding it would make the engine leave every action to a syncing process).
struct ActionRun: Sendable {
  let ids: [MessageID]
  let database: MailDatabase
  let engine: MailEngine
  let store: ObservedCredentialStore
  /// The messages' accounts, in the order of the messages given.
  let accounts: [Account]

  /// Finds the messages `ids` and their accounts; fails with `notFound` for an unknown one
  /// before anything is recorded.
  static func prepare(_ ids: [MessageID], _ context: CommandContext) async throws -> ActionRun {
    let database = try await context.openDatabase()
    let all = try await database.accounts()
    var accounts: [Account] = []
    for id in ids {
      guard let message = try await database.message(id) else { throw unknown(id) }
      guard let account = all.first(where: { $0.id == message.accountID }) else {
        throw unknown(id)
      }
      if !accounts.contains(where: { $0.id == account.id }) { accounts.append(account) }
    }
    let store = try context.credentialStore()
    return ActionRun(
      ids: ids, database: database, engine: context.engine(database: database, store: store),
      store: store, accounts: accounts)
  }

  /// A message id the store does not show.
  static func unknown(_ id: MessageID) -> CLIError {
    CLIError(
      .notFound,
      "No message has the id \(id). List messages with `\(AppIdentity.name) messages` (the ID "
        + "column) or `\(AppIdentity.name) messages --json` (id).")
  }

  /// What became of a run: the action's result, and whether SIGINT or SIGTERM cut it short.
  struct Outcome: Sendable {
    var result: ActionResult
    var interrupted: Bool
  }

  /// Runs `action` with this run's engine. SIGINT or SIGTERM cancels it: before it is recorded
  /// the command fails as interrupted; after, the engine stops sending and says what became of
  /// it (what was not sent stays queued).
  func run(
    _ context: CommandContext,
    _ action: @escaping @Sendable (MailEngine) async throws -> ActionResult
  ) async throws -> Outcome {
    let engine = engine
    do {
      let (result, interrupted) = try await Cancellable.run(context) { try await action(engine) }
      return Outcome(result: result, interrupted: interrupted)
    } catch {
      throw explain(error)
    }
  }

  /// An error of the engine's action explained.
  func explain(_ error: any Error) -> CLIError {
    switch error {
    case let error as CLIError:
      return error
    case MailStoreError.messageNotFound(let id):
      return Self.unknown(id)
    case MailStoreError.mailboxNotFound:
      return CLIError(
        .notFound,
        "The target mailbox is no longer on this device (it is gone from the server); nothing "
          + "was changed.")
    case MailStoreError.invalidAction(let reason):
      return CLIError(.failed, "The action cannot be taken: \(reason). Nothing was changed.")
    case let error as MessageDeletionError:
      let email = accounts.first { $0.id == error.account }?.emailAddress ?? "\(error.account)"
      switch error.kind {
      case .noTrash:
        return CLIError(
          .noTrash,
          "\(email) has no Trash: its server marks no mailbox as Trash, and none was chosen, so "
            + "deleting would remove the messages for good. Nothing was changed. Choose the "
            + "account's Trash with --trash PATH (remembered; `\(AppIdentity.name) mailboxes` "
            + "lists the paths), or remove the messages for good with --for-good.")
      case .removalNotConfirmed:
        return CLIError(
          .confirmationNeeded,
          "Messages of \(email) are already in its Trash, where deleting removes them for good. "
            + "Nothing was changed. Pass --for-good to remove them for good (there is no way "
            + "back).")
      }
    case let error as DataDirectoryLockError:
      return CLIError(error)
    default:
      return CLIError.from(error)
    }
  }

  /// Writes what became of the action, and returns the exit status: 1 when the server could
  /// not apply some of it (undone), 130 when interrupted, 0 otherwise (sent, or queued).
  func report(
    _ outcome: Outcome, name: String, summary: HumanText, _ context: CommandContext
  ) async throws -> Int32 {
    let result = outcome.result
    let deliveries = accounts.compactMap { account in
      result.delivery[account.id].map { Delivery(account: account, delivery: $0, store: store) }
    }
    let undone = deliveries.contains { !$0.undone.isEmpty }
    let status =
      outcome.interrupted
      ? ExitStatus.interrupted : (undone ? ExitStatus.failure : ExitStatus.success)
    if context.json {
      context.printDocument(
        JSONOutput.ActionDocument(
          action: name, messages: ids.map(\.description), operations: result.operations.count,
          interrupted: outcome.interrupted, accounts: deliveries.map(\.json)))
      return status
    }
    context.printLine(result.operations.isEmpty ? "Nothing to change." : summary)
    for delivery in deliveries { delivery.print(context) }
    if undone {
      context.note(
        "Undone actions stay listed in `\(AppIdentity.name) status` until dismissed "
          + "(`\(AppIdentity.name) status --dismiss`).")
    }
    if outcome.interrupted {
      context.note("Interrupted: what was not sent stays queued; the next sync sends it.")
    }
    return status
  }
}

/// What became of an action (or a send) in one account, for output.
struct Delivery: Sendable {
  let account: Account
  let delivery: ActionDelivery
  /// Why the queue waits, explained, for ``MailEngine/ActionDelivery/queued(_:)`` with an issue.
  let error: CLIError?

  init(account: Account, delivery: ActionDelivery, store: ObservedCredentialStore) {
    self.account = account
    self.delivery = delivery
    if case .queued(let issue?) = delivery {
      error = store.explain(issue, for: account)
    } else {
      error = nil
    }
  }

  /// The actions the server could not apply, undone.
  var undone: [UndoneAction] {
    if case .sent(let undone) = delivery { return undone }
    return []
  }

  /// `sent`, `queued` or `leftForSyncingProcess`.
  var result: String {
    switch delivery {
    case .sent: "sent"
    case .queued: "queued"
    case .leftForSyncingProcess: "leftForSyncingProcess"
    }
  }

  var json: JSONOutput.AccountDelivery {
    JSONOutput.AccountDelivery(
      account: account.id.description, email: account.emailAddress, result: result,
      error: error.map { JSONOutput.ErrorInfo(code: $0.code.rawValue, message: $0.message.raw) },
      undone: undone.map(JSONOutput.Undone.init))
  }

  /// Writes the account's line, and the actions undone.
  func print(_ context: CommandContext) {
    let email = account.emailAddress
    switch delivery {
    case .sent(let undone) where undone.isEmpty:
      context.printLine("\(email): sent to the server.")
    case .sent(let undone):
      let what = undone.count == 1 ? "1 action" : "\(undone.count) actions"
      context.printLine(
        "\(email): the server could not apply \(what), undone on this device:", style: .red)
      UndoneReport.print(undone, context)
    case .queued(nil):
      context.printLine(
        "\(email): recorded; part of it is still queued, and the next `\(AppIdentity.name) sync` "
          + "completes it (a move is completed once a sync of its target mailbox finds the "
          + "message).")
    case .queued(.some):
      context.printLine(
        "\(email): recorded, not sent yet; the next `\(AppIdentity.name) sync` (or action on this "
          + "account) sends it. \(error?.message ?? "")", style: .yellow)
    case .leftForSyncingProcess:
      context.printLine(
        "\(email): recorded and queued for the syncing process: another \(AppIdentity.name) "
          + "process is syncing this data directory (for example a sync with --watch), and sends "
          + "it.")
    }
  }
}

/// The report of undone actions, for people.
enum UndoneReport {
  /// Writes `entries` as a table, indented.
  static func print(_ entries: [UndoneAction], _ context: CommandContext) {
    var table = Table(columns: [
      .init(header: "MESSAGE", alignRight: true),
      .init(header: "ACTION", flexible: true, minimum: 8),
      .init(header: "WHY"), .init(header: "MAILBOX", flexible: true, minimum: 6),
      .init(header: "DATE"), .init(header: "FROM", flexible: true, minimum: 6),
      .init(header: "SUBJECT", flexible: true, minimum: 8),
    ])
    for entry in entries {
      let sender = entry.from.first.map { $0.name?.isEmpty == false ? $0.name! : $0.address } ?? ""
      table.append([
        Cell(entry.messageID.description), Cell(action(entry.action)), Cell(reason(entry.reason)),
        Cell(entry.mailboxPath), Cell(context.formatDate(entry.receivedDate)), Cell(sender),
        Cell(entry.subject ?? "(no subject)"),
      ])
    }
    context.printTable(table, indent: "  ")
  }

  /// What the user had done, in words.
  static func action(_ action: UndoneAction.Action) -> String {
    switch action {
    case .setFlag(let flags, let value):
      if flags == .seen { return value ? "mark read" : "mark unread" }
      if flags == .flagged { return value ? "flag" : "unflag" }
      let names = JSONOutput.flagNames(flags).joined(separator: ", ")
      return value ? "set \(names)" : "clear \(names)"
    case .move(let path):
      return "move to \(path)"
    case .remove:
      return "remove for good"
    }
  }

  /// Why it was undone, in words.
  static func reason(_ reason: UndoReason) -> String {
    switch reason {
    case .refused: "refused by the server"
    case .failed: "failed"
    case .messageGone: "message gone from the server"
    case .mailboxGone: "mailbox gone from the server"
    case .mailboxReset: "mailbox reset by the server"
    case .targetMailboxGone: "target mailbox gone"
    }
  }
}

/// Work that SIGINT or SIGTERM cancels, and that says itself what became of it when cancelled
/// (an action once recorded, a send): its value is returned with whether it was interrupted.
/// When it throws after an interrupt, the command fails as interrupted.
enum Cancellable {
  static func run<Value: Sendable>(
    _ context: CommandContext, _ work: @escaping @Sendable () async throws -> Value
  ) async throws -> (Value, interrupted: Bool) {
    let interrupts = context.environment.interrupts()
    let task = Task { try await work() }
    let watcher = Task {
      for await _ in interrupts {
        task.cancel()
        return true
      }
      return false
    }
    let value: Value
    do {
      value = try await task.value
    } catch {
      watcher.cancel()
      if await watcher.value || error is CancellationError {
        throw CLIError(.interrupted, "Interrupted.")
      }
      throw error
    }
    watcher.cancel()
    return (value, await watcher.value)
  }
}
