import ArgumentParser
import Foundation
import MailEngine
import MailModel
import MailStore
import MailSync

// The user's actions on messages (0020): `mark`, `move` and `delete`. Each records the action
// in the store at once and sends it to the server when no other process holds the data
// directory; while one does, it is left queued: a sync that runs sends it, otherwise the next
// sync, action or `status --send` does.

/// The help shared by the commands' message ids.
private let messageIDsHelp = ArgumentHelp(
  "The messages' ids, as `messages --json` prints them (the ID column of `messages`). Several "
    + "may be given, of several accounts.",
  valueName: "id")

/// How the actions run, the same for every action command.
private let actionDiscussion = """
  The change is made on this device at once and sent to the server now, unless another \
  \(AppIdentity.name) process holds the data directory (for example a sync with --watch, or \
  `account add`): the change is then left queued. A sync that is running sends it; otherwise \
  the next sync, action on the account or `status --send` does. When the server cannot be \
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
      the server marks none, the one chosen with --trash (remembered for the account). Where \
      the Trash cannot take a message (it is already in its Trash, or its account has no \
      Trash), deleting removes it for good: the command then refuses, and nothing changes, \
      unless --for-good confirms it. With --for-good, those messages are removed for good, and \
      every other message of the call still moves to its Trash.

      \(actionDiscussion)
      """)

  @OptionGroup var global: GlobalOptions

  @Option(
    help: ArgumentHelp(
      "For an account whose server marks no mailbox as Trash: use the mailbox at this path as "
        + "its Trash, now and later (remembered for the account once the call goes ahead).",
      valueName: "path"))
  var trash: String?

  @Flag(
    help: ArgumentHelp(
      "Confirm removing for good the messages the Trash cannot take: those already in their "
        + "Trash, and those of an account without a Trash. There is no way back. The other "
        + "messages still move to their Trash."))
  var forGood = false

  @Argument(help: messageIDsHelp)
  var messages: [String]

  mutating func validate() throws {
    try MessageIDs.validate(messages)
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let action = try await ActionRun.prepare(MessageIDs.parse(messages), context)
    let plan = try await DeletePlan(action, trashPath: trash, context)
    if !forGood, let refusal = plan.refusal() { throw refusal }
    let restore = try await plan.storeChoices(action, context)
    // Messages of accounts with a Trash: moved there, or removed for good when already there
    // (confirmed by --for-good). Messages of accounts without one: removed for good.
    let withTrash = action.ids.filter { plan.place[$0] != .noTrash }
    let withoutTrash = action.ids.filter { plan.place[$0] == .noTrash }
    let forGood = forGood
    let engine = action.engine
    let split: Split
    let interrupted: Bool
    do {
      (split, interrupted) = try await Cancellable.run(context) {
        try await Self.delete(withTrash, removing: withoutTrash, forGood: forGood, engine)
      }
    } catch {
      await restore()
      throw action.explain(error)
    }
    var operations: [PendingOperationID] = []
    var delivery: [AccountID: ActionDelivery] = [:]
    for result in [split.toTrash, split.removed].compactMap({ $0 }) {
      operations += result.operations
      delivery.merge(result.delivery) { _, new in new }
    }
    // The second part's messages, when it did not complete.
    let failedPart = split.removed == nil ? withoutTrash : []
    let done = action.ids.filter { !failedPart.contains($0) }
    var counts: [AccountID: DeleteCounts] = [:]
    for id in done {
      guard let account = action.messages[id]?.accountID else { continue }
      if plan.place[id] == .toTrash {
        counts[account, default: DeleteCounts()].movedToTrash += 1
      } else {
        counts[account, default: DeleteCounts()].removedForGood += 1
      }
    }
    let moved = done.filter { plan.place[$0] == .toTrash }.count
    let removed = done.count - moved
    let summary: HumanText =
      if removed == 0 {
        "Moved \(MessageIDs.count(moved)) to the Trash."
      } else if moved == 0 {
        "Removed \(MessageIDs.count(removed)) for good."
      } else {
        "Deleted \(MessageIDs.count(done.count)): \(moved) moved to the Trash, \(removed) "
          + "removed for good."
      }
    var failure = split.failure.map { action.explain($0) }
    // An error that does not prove the engine recorded nothing may have come after it recorded
    // the second part.
    let failedPartMayBeRecorded = split.failure.map { !ActionRun.recordedNothing($0) } ?? false
    if split.interrupted {
      failure = CLIError(
        .interrupted,
        "Interrupted before \(DeletePlan.named(failedPart)) could be removed for good; "
          + "\(failedPart.count == 1 ? "it was" : "they were") not changed.")
    }
    return try await action.report(
      ActionRun.Outcome(
        result: ActionResult(operations: operations, delivery: delivery),
        interrupted: interrupted || split.interrupted, failure: failure,
        failedPart: failure == nil ? [] : failedPart,
        failedPartMayBeRecorded: failedPartMayBeRecorded),
      name: "delete", summary: summary, counts: counts, context)
  }

  /// What the two parts of a delete came to: the messages of accounts with a Trash, and those
  /// removed for good in accounts without one.
  struct Split: Sendable {
    var toTrash: ActionResult?
    var removed: ActionResult?
    /// SIGINT or SIGTERM came between the two parts: the second was not recorded.
    var interrupted = false
    /// Why the second part failed, after the first was recorded. The second part may have been
    /// recorded all the same, unless ``ActionRun/recordedNothing(_:)`` says otherwise.
    var failure: (any Error & Sendable)?
  }

  /// Records and sends the delete in two engine calls, as the engine has no single call for
  /// both: `withTrash` with ``MailEngine/delete(_:confirmingRemoval:)``, then `removing` (the
  /// messages of accounts without a Trash) with ``MailEngine/removeForGood(_:)``. The plan was
  /// checked against the store before either.
  static func delete(
    _ withTrash: [MessageID], removing: [MessageID], forGood: Bool, _ engine: MailEngine
  ) async throws -> Split {
    var split = Split()
    if !withTrash.isEmpty {
      split.toTrash = try await engine.delete(withTrash, confirmingRemoval: forGood)
    }
    guard !removing.isEmpty else { return split }
    if split.toTrash == nil {
      split.removed = try await engine.removeForGood(removing)
    } else if Task.isCancelled {
      split.interrupted = true
    } else {
      do {
        split.removed = try await engine.removeForGood(removing)
      } catch {
        split.failure = error
      }
    }
    return split
  }
}

/// What a delete does to each message, read from the store before anything is recorded.
struct DeletePlan: Sendable {
  enum Place: Sendable, Equatable {
    /// Moves to its account's Trash.
    case toTrash
    /// Already in its account's Trash: removed for good.
    case inTrash
    /// Its account has no Trash: removed for good.
    case noTrash
  }

  private(set) var place: [MessageID: Place] = [:]
  /// The Trash to choose (from --trash) for accounts whose server marks none.
  private(set) var choices: [(account: Account, mailbox: MailboxID)] = []
  private let ids: [MessageID]
  private let accounts: [Account]
  private let messages: [MessageID: Message]
  private let trashPath: String?

  init(_ action: ActionRun, trashPath: String?, _ context: CommandContext) async throws {
    ids = action.ids
    accounts = action.accounts
    messages = action.messages
    self.trashPath = trashPath
    var trashes: [AccountID: MailboxID] = [:]
    for account in action.accounts {
      let mailboxes = try await action.database.mailboxes(of: account.id)
      if let marked = mailboxes.first(where: { $0.mailbox.role == .trash }) {
        trashes[account.id] = marked.id
        if trashPath != nil {
          context.note(
            "\(account.emailAddress): its server marks \(marked.mailbox.path) as Trash, which is "
              + "used; --trash is not.")
        }
      } else if let trashPath {
        guard let found = mailboxes.first(where: { $0.mailbox.path == trashPath }) else {
          throw CLIError(
            .notFound,
            "\(account.emailAddress) has no mailbox \"\(trashPath)\"; list them with "
              + "`\(AppIdentity.name) mailboxes`.")
        }
        // The store refuses it too; refused here, before anything is recorded.
        guard found.mailbox.mayBeChosenAsTrash else {
          throw CLIError.usage(
            "\(trashPath) is the inbox of \(account.emailAddress), which cannot be its Trash. "
              + "Nothing was changed. Choose another mailbox with --trash PATH (list them with "
              + "`\(AppIdentity.name) mailboxes`).")
        }
        trashes[account.id] = found.id
        choices.append((account, found.id))
      } else if let chosen = try await action.database.chosenTrash(of: account.id),
        mailboxes.contains(where: { $0.id == chosen })
      {
        trashes[account.id] = chosen
      }
    }
    for id in action.ids {
      guard let message = action.messages[id] else { continue }
      place[id] =
        switch trashes[message.accountID] {
        case nil: .noTrash
        case message.mailboxID: .inTrash
        default: .toTrash
        }
    }
  }

  /// "message 4", "messages 4, 5".
  static func named(_ ids: [MessageID]) -> String {
    (ids.count == 1 ? "message " : "messages ") + ids.map(\.description).joined(separator: ", ")
  }

  /// Why the delete is refused without --for-good: it would remove messages for good. Names
  /// them, and what --for-good does with the others.
  func refusal() -> CLIError? {
    let removed = ids.filter { place[$0] != .toTrash }
    guard !removed.isEmpty else { return nil }
    var reasons: [HumanText] = []
    for account in accounts {
      let mine = removed.filter { messages[$0]?.accountID == account.id }
      let none = mine.filter { place[$0] == .noTrash }
      let there = mine.filter { place[$0] == .inTrash }
      if !none.isEmpty {
        reasons.append(
          "\(Self.named(none)) of \(account.emailAddress), which has no Trash (its server "
            + "marks none, and none was chosen)")
      }
      if !there.isEmpty {
        reasons.append("\(Self.named(there)), already in the Trash of \(account.emailAddress)")
      }
    }
    let others = ids.filter { place[$0] == .toTrash }
    let noTrash = removed.contains { place[$0] == .noTrash }
    var text: HumanText = "Deleting would remove for good "
    for (index, reason) in reasons.enumerated() {
      text = text + (index == 0 ? "" : "; ") + reason
    }
    let pronoun = removed.count == 1 ? "it" : "them"
    text =
      text + ". Nothing was changed. Pass --for-good to remove \(pronoun) for good (there is "
      + "no way back)"
    text =
      text
      + (others.isEmpty
        ? "."
        : "; with it, \(Self.named(others)) still \(others.count == 1 ? "moves" : "move") to "
          + "the Trash.")
    if noTrash {
      text =
        text
        + " Or choose the Trash of an account without one with --trash PATH (remembered for "
        + "the account; `\(AppIdentity.name) mailboxes` lists the paths)."
    }
    return CLIError(noTrash ? .noTrash : .confirmationNeeded, text)
  }

  /// Stores the Trash chosen with --trash, once the call goes ahead. Returns what puts the
  /// earlier choices back, for a call that then records nothing.
  func storeChoices(_ action: ActionRun, _ context: CommandContext) async throws
    -> @Sendable () async -> Void
  {
    let engine = action.engine
    var earlier: [(AccountID, MailboxID?)] = []
    for (account, mailbox) in choices {
      do {
        let previous = try await engine.chosenTrash(of: account.id)
        try await engine.setChosenTrash(mailbox, for: account.id)
        earlier.append((account.id, previous))
      } catch {
        for (id, previous) in earlier { try? await engine.setChosenTrash(previous, for: id) }
        throw action.explain(error)
      }
    }
    for (account, _) in choices {
      context.note("\(account.emailAddress): \(trashPath ?? "") is now its Trash.")
    }
    let restore = earlier
    return {
      for (id, previous) in restore { try? await engine.setChosenTrash(previous, for: id) }
    }
  }
}

/// How many messages of an account a delete moved to the Trash and removed for good.
struct DeleteCounts: Sendable {
  var movedToTrash = 0
  var removedForGood = 0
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
  /// The messages as the store shows them before the action.
  let messages: [MessageID: Message]

  /// Finds the messages `ids` and their accounts; fails with `notFound` for an unknown one
  /// before anything is recorded.
  static func prepare(_ ids: [MessageID], _ context: CommandContext) async throws -> ActionRun {
    let database = try await context.openDatabase()
    let all = try await database.accounts()
    var accounts: [Account] = []
    var messages: [MessageID: Message] = [:]
    for id in ids {
      guard let message = try await database.message(id) else { throw unknown(id) }
      guard let account = all.first(where: { $0.id == message.accountID }) else {
        throw unknown(id)
      }
      messages[id] = message
      if !accounts.contains(where: { $0.id == account.id }) { accounts.append(account) }
    }
    let store = try context.credentialStore()
    return ActionRun(
      ids: ids, database: database, engine: context.engine(database: database, store: store),
      store: store, accounts: accounts, messages: messages)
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
    /// Why part of the call failed, after another part was recorded (a delete in two parts).
    var failure: CLIError? = nil
    /// The messages of the call that part concerns.
    var failedPart: [MessageID] = []
    /// Whether that part may have been recorded all the same: its failure does not prove that
    /// nothing of it was (``ActionRun/recordedNothing(_:)``).
    var failedPartMayBeRecorded = false

    /// The messages of the part that failed, when nothing of it was recorded.
    var notRecorded: [MessageID]? {
      failure == nil || failedPart.isEmpty || failedPartMayBeRecorded ? nil : failedPart
    }

    /// The messages of the part that failed, when they may or may not have been recorded.
    var mayBeRecorded: [MessageID]? {
      failure == nil || failedPart.isEmpty || !failedPartMayBeRecorded ? nil : failedPart
    }

    /// The line on standard error for the part that failed: "Not recorded: message 7. ..."
    /// or "May or may not have been recorded: message 7. ...".
    var failureNote: HumanText? {
      guard let failure else { return nil }
      let what: HumanText =
        failedPartMayBeRecorded ? "May or may not have been recorded" : "Not recorded"
      return "\(what): \(DeletePlan.named(failedPart)). \(failure.message)"
    }
  }

  /// Whether `error`, thrown by an engine's action, proves that it recorded nothing: the engine
  /// throws these before it records, or in the transaction that records. `CancellationError`
  /// too: once an action is recorded, cancelling it does not make it throw. Others (an unusable
  /// lock file, a failed read of the store) may come after it recorded.
  static func recordedNothing(_ error: any Error) -> Bool {
    switch error {
    case MailStoreError.messageNotFound, MailStoreError.mailboxNotFound,
      MailStoreError.invalidAction, is MessageDeletionError, is CancellationError:
      true
    default:
      false
    }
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
    // The delete checks these against the store first; the engine finds them only when the
    // store changed meanwhile (another process synced).
    case let error as MessageDeletionError:
      let email = accounts.first { $0.id == error.account }?.emailAddress ?? "\(error.account)"
      switch error.kind {
      case .noTrash:
        return CLIError(
          .noTrash,
          "\(email) has no Trash any more (its server's mailboxes changed meanwhile), so "
            + "deleting would remove its messages for good. Nothing was changed. Run the "
            + "command again to see which messages that concerns.")
      case .removalNotConfirmed:
        return CLIError(
          .confirmationNeeded,
          "Messages of \(email) are in its Trash now (moved there meanwhile), where deleting "
            + "removes them for good. Nothing was changed. Run the command again to see which "
            + "messages that concerns.")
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
    _ outcome: Outcome, name: String, summary: HumanText,
    counts: [AccountID: DeleteCounts] = [:], _ context: CommandContext
  ) async throws -> Int32 {
    let result = outcome.result
    let deliveries = accounts.compactMap { account in
      result.delivery[account.id].map {
        Delivery(account: account, delivery: $0, store: store, counts: counts[account.id])
      }
    }
    let undone = deliveries.contains { !$0.undone.isEmpty }
    let status =
      outcome.interrupted
      ? ExitStatus.interrupted
      : (undone || outcome.failure != nil ? ExitStatus.failure : ExitStatus.success)
    if context.json {
      context.printDocument(
        JSONOutput.ActionDocument(
          action: name, messages: ids.map(\.description), operations: result.operations.count,
          interrupted: outcome.interrupted, accounts: deliveries.map(\.json),
          error: outcome.failure.map {
            JSONOutput.ErrorInfo(code: $0.code.rawValue, message: $0.message.raw)
          },
          notRecorded: outcome.notRecorded?.map(\.description),
          mayBeRecorded: outcome.mayBeRecorded?.map(\.description)))
      return status
    }
    context.printLine(result.operations.isEmpty ? "Nothing to change." : summary)
    for delivery in deliveries { delivery.print(context) }
    if let note = outcome.failureNote {
      // An error, beside what was recorded: on standard error.
      context.note(note)
    }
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
  /// An action just recorded, or a send of the queue (`status --send`).
  enum Kind: Sendable {
    case action, send
  }

  let account: Account
  let delivery: ActionDelivery
  /// Why the queue waits, explained, for ``MailEngine/ActionDelivery/queued(_:)`` with an issue.
  let error: CLIError?
  /// For a delete: what it did to the account's messages.
  let counts: DeleteCounts?
  let kind: Kind

  init(
    account: Account, delivery: ActionDelivery, store: ObservedCredentialStore,
    counts: DeleteCounts? = nil, kind: Kind = .action
  ) {
    self.account = account
    self.delivery = delivery
    self.counts = counts
    self.kind = kind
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
      undone: undone.map(JSONOutput.Undone.init), movedToTrash: counts?.movedToTrash,
      removedForGood: counts?.removedForGood)
  }

  /// Writes the account's line, and the actions undone.
  func print(_ context: CommandContext) {
    var who: HumanText = "\(account.emailAddress)"
    if let counts {
      var parts: [String] = []
      if counts.movedToTrash > 0 { parts.append("\(counts.movedToTrash) moved to the Trash") }
      if counts.removedForGood > 0 { parts.append("\(counts.removedForGood) removed for good") }
      who = who + " (\(parts.joined(separator: ", ")))"
    }
    let sync = "`\(AppIdentity.name) sync`"
    switch (delivery, kind) {
    case (.sent(let undone), .action) where undone.isEmpty:
      context.printLine(who + ": sent to the server.")
    case (.sent(let undone), .send) where undone.isEmpty:
      context.printLine(who + ": the queue was sent to the server.")
    case (.sent(let undone), _):
      let what = undone.count == 1 ? "1 action" : "\(undone.count) actions"
      context.printLine(
        who + ": the server could not apply \(what), undone on this device:", style: .red)
      UndoneReport.print(undone, context)
    case (.queued(nil), .action):
      context.printLine(
        who + ": recorded; part of it is still queued, and the next \(sync) completes it (a move "
          + "is completed once a sync of its target mailbox finds the message).")
    case (.queued(nil), .send):
      context.printLine(
        who + ": sent; part of the queue waits for the next \(sync) (a move is completed once a "
          + "sync of its target mailbox finds the message).")
    case (.queued(.some), .action):
      context.printLine(
        who + ": recorded, not sent yet; the next \(sync) (or action on this account) sends it. "
          + "\(error?.message ?? "")", style: .yellow)
    case (.queued(.some), .send):
      context.printLine(
        who + ": the queue could not be sent and waits for the next \(sync) (or action on this "
          + "account). \(error?.message ?? "")", style: .yellow)
    case (.leftForSyncingProcess, .action):
      context.printLine(
        who + ": recorded, not sent yet: another \(AppIdentity.name) process holds this data "
          + "directory now. A sync that is running (for example with --watch) sends it; if none "
          + "is, the next \(sync), action on this account or `\(AppIdentity.name) status --send` "
          + "does.")
    case (.leftForSyncingProcess, .send):
      context.printLine(
        who + ": the queue was not sent: another \(AppIdentity.name) process holds this data "
          + "directory now. A sync of this account that is running sends it; if none is, the "
          + "next \(sync) does, or `\(AppIdentity.name) status --send` once that process has "
          + "ended.")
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
