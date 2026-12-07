import ArgumentParser
import Foundation
import MailContent
import MailEngine
import MailModel
import MailStore
import MailSync

// Composing and sending (0026): `send`, `reply` and `forward`. Each writes the message, puts it
// in its account's outbox, and sends it at once when no other process holds the data
// directory (as an action is sent, 0024); while one does, the message is left in the outbox,
// for a sync that runs or the next send or sync. A message that cannot be sent now stays in
// the outbox (`outbox list`), or comes back as a draft when the server refused it for good
// (`drafts list`).

/// How sending runs, the same for every command that sends.
let sendDiscussion = """
  The message is written and put in the account's outbox, then sent at once, unless another \
  \(AppIdentity.name) process holds the data directory (for example a sync with --watch): it \
  is then left in the outbox, and a sync that is running sends it; otherwise the next sync or \
  send does. When the server cannot be reached, the message waits in the outbox and is tried \
  again by the next sync (exit status 0: it is recorded and will be sent). When the server \
  refuses it for good (an unknown recipient, say), it comes back as a draft, listed by \
  `drafts list` (exit status 1). When sending from the account is held until you act (a \
  rejected password), or the message may have been sent (the connection broke after the \
  server had it), the exit status is 2 and the line says what to do.
  """

/// The options of the commands that write a message's text and attachments.
struct MessageInputOptions: ParsableArguments {
  @Option(
    help: ArgumentHelp(
      "Read the message's text from this file (UTF-8) instead of standard input.",
      valueName: "path"))
  var bodyFile: String?

  @Option(
    name: .customLong("attach"),
    help: ArgumentHelp(
      "Attach the file at this path (repeat for more); its name and media type come from the "
        + "file name.", valueName: "path"))
  var attachments: [String] = []
}

/// The recipient options: repeatable, each a comma-separated list of addresses.
struct RecipientOptions: ParsableArguments {
  @Option(
    help: ArgumentHelp(
      "A recipient, or several separated by commas, as in a To field "
        + "(\"Bob <bob@example.com>, carol@example.com\"); repeat for more.", valueName: "address"
    ))
  var to: [String] = []

  @Option(help: ArgumentHelp("A copy recipient (Cc), as --to.", valueName: "address"))
  var cc: [String] = []

  @Option(
    help: ArgumentHelp(
      "A blind copy recipient (Bcc), as --to: not shown to the others.", valueName: "address"))
  var bcc: [String] = []

  var isEmpty: Bool { to.isEmpty && cc.isEmpty && bcc.isEmpty }

  /// The addresses, parsed; a usage error for one that is not an address.
  func parsed() throws -> (to: [EmailAddress], cc: [EmailAddress], bcc: [EmailAddress]) {
    (
      try Recipients.parse(to, option: "--to"), try Recipients.parse(cc, option: "--cc"),
      try Recipients.parse(bcc, option: "--bcc")
    )
  }
}

// MARK: - send

struct SendCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "send",
    abstract: "Write a new message and send it.",
    discussion: """
      The text is read from standard input (end it with Ctrl-D on a terminal), or from \
      --body-file. The message is sent from --from, which may be left out when there is one \
      account.

      \(sendDiscussion)
      """)

  @OptionGroup var global: GlobalOptions

  @Option(help: "The account to send from: its ID (or a prefix of it), address or name.")
  var from: String?

  @OptionGroup var recipients: RecipientOptions

  @Option(help: "The subject.")
  var subject: String?

  @OptionGroup var input: MessageInputOptions

  mutating func validate() throws {
    guard !recipients.isEmpty else {
      throw ValidationError("Give at least one recipient with --to, --cc or --bcc.")
    }
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let (to, cc, bcc) = try recipients.parsed()
    if let subject, subject.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" }) {
      throw CLIError.usage("The subject must be a single line.")
    }
    let files = try Attachments.resolve(input.attachments, context)
    let run = try await ComposeRun.prepare(context)
    let account = try run.sender(from)
    let text = try MessageText.read(input.bodyFile, context)
    let engine = run.engine
    let subject = subject
    let id = account.id
    let (result, interrupted) = try await run.sending(account, context) {
      try await engine.send(
        from: id, to: to, cc: cc, bcc: bcc, subject: subject, text: text,
        attachments: files.map { OutgoingAttachment(file: $0) })
    }
    return run.report(result, of: account, interrupted: interrupted, context)
  }
}

// MARK: - reply

struct ReplyCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "reply",
    abstract: "Reply to a message, from its account.",
    discussion: """
      The reply goes to the message's Reply-To or From (with --all, also to its To and Cc, \
      your own address left out), with "Re: " before its subject, in its thread, and with the \
      original quoted below your text. Your text is read from standard input, or from \
      --body-file. --to, --cc and --bcc add recipients to those. A message whose sender \
      cannot be written as an address gives a reply without a recipient: give one with --to.

      \(sendDiscussion)
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: "The message's id, as `messages` prints it.")
  var message: String

  @Flag(help: "Reply to everyone the message went to, not only to its sender.")
  var all = false

  @OptionGroup var recipients: RecipientOptions

  @OptionGroup var input: MessageInputOptions

  mutating func validate() throws {
    guard ShowCommand.reference(message) != nil else {
      throw ValidationError("\"\(message)\" is not a message id printed by `messages`.")
    }
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    guard let original = ShowCommand.reference(message) else { throw CLIError.usage("No id.") }
    let added = try recipients.parsed()
    let files = try Attachments.resolve(input.attachments, context)
    let run = try await ComposeRun.prepare(context)
    let account = try await run.account(of: original)
    let text = try MessageText.read(input.bodyFile, context)
    let engine = run.engine
    let all = all
    let (result, interrupted) = try await run.sending(account, context) {
      try await ComposeRun.sendDraft(engine, attaching: files) {
        let draft = try await engine.createReply(to: original, all: all, text: text)
        let content = draft.content
        let to = Recipients.adding(added.to, to: content.to)
        let cc = Recipients.adding(added.cc, to: content.cc)
        let bcc = Recipients.adding(added.bcc, to: content.bcc)
        guard !(to.isEmpty && cc.isEmpty && bcc.isEmpty) else {
          await ComposeRun.discard(draft.id, engine)
          throw CLIError(
            .noRecipients,
            "Message \(original) has no sender that can be written as an address, so the reply "
              + "has no recipient. Nothing was sent. Give one with --to.")
        }
        guard to != content.to || cc != content.cc || bcc != content.bcc else { return draft }
        return try await engine.updateDraft(
          draft.id, to: to, cc: cc, bcc: bcc, subject: content.subject, text: content.text)
      }
    }
    return run.report(result, of: account, interrupted: interrupted, context)
  }
}

// MARK: - forward

struct ForwardCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "forward",
    abstract: "Forward a message, with its attachments, from its account.",
    discussion: """
      The message goes to --to, --cc and --bcc, with "Fwd: " before its subject, your text \
      (from standard input, or from --body-file) above the original's header and text, and \
      every attachment of the original.

      \(sendDiscussion)
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: "The message's id, as `messages` prints it.")
  var message: String

  @OptionGroup var recipients: RecipientOptions

  @OptionGroup var input: MessageInputOptions

  mutating func validate() throws {
    guard ShowCommand.reference(message) != nil else {
      throw ValidationError("\"\(message)\" is not a message id printed by `messages`.")
    }
    guard !recipients.isEmpty else {
      throw ValidationError("Give at least one recipient with --to, --cc or --bcc.")
    }
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    guard let original = ShowCommand.reference(message) else { throw CLIError.usage("No id.") }
    let (to, cc, bcc) = try recipients.parsed()
    let files = try Attachments.resolve(input.attachments, context)
    let run = try await ComposeRun.prepare(context)
    let account = try await run.account(of: original)
    let text = try MessageText.read(input.bodyFile, context)
    let engine = run.engine
    let (result, interrupted) = try await run.sending(account, context) {
      try await ComposeRun.sendDraft(engine, attaching: files) {
        let draft = try await engine.createForward(of: original, text: text)
        return try await engine.updateDraft(
          draft.id, to: to, cc: cc, bcc: bcc, subject: draft.content.subject,
          text: draft.content.text)
      }
    }
    return run.report(result, of: account, interrupted: interrupted, context)
  }
}

// MARK: - Input

/// Recipients given on the command line.
enum Recipients {
  /// The addresses of `values`, each a comma-separated list as in a To field (display names,
  /// quoted or not, and `<angle>` addresses allowed).
  static func parse(_ values: [String], option: String) throws -> [EmailAddress] {
    var addresses: [EmailAddress] = []
    for value in values {
      guard !value.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" })
      else {
        throw CLIError.usage("\(option) must be a single line.")
      }
      guard !value.trimmingCharacters(in: .whitespaces).isEmpty else {
        throw CLIError.usage("\(option) is empty.")
      }
      // Read as the header field would be, by the same parser that reads received mail.
      let parsed = MessageParser().parse(Data("To: \(value)\r\n\r\n".utf8)).to
      guard !parsed.isEmpty else {
        throw CLIError.usage("\"\(value)\" (\(option)) is not an email address.")
      }
      for address in parsed {
        let parts = address.address.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
          throw CLIError.usage("\"\(address.address)\" (\(option)) is not an email address.")
        }
        addresses.append(address)
      }
    }
    return addresses
  }

  /// `list` with `added` after it, each address once (compared without regard to case).
  static func adding(_ added: [EmailAddress], to list: [EmailAddress]) -> [EmailAddress] {
    var result = list
    for address in added
    where !result.contains(where: { $0.address.lowercased() == address.address.lowercased() }) {
      result.append(address)
    }
    return result
  }

  /// "bob@example.com, carol@example.com".
  static func label(_ addresses: [EmailAddress]) -> String {
    addresses.map(\.address).joined(separator: ", ")
  }
}

/// A message's text, from standard input or a file.
enum MessageText {
  static func read(_ file: String?, _ context: CommandContext) throws -> String {
    if let file {
      let url = ShowCommand.resolve(file, context)
      guard let data = FileManager.default.contents(atPath: url.path) else {
        throw CLIError(.notFound, "Cannot read the text from \(file): no readable file there.")
      }
      guard let text = String(data: data, encoding: .utf8) else {
        throw CLIError.usage("\(file) is not UTF-8 text.")
      }
      return text
    }
    if context.terminal.inputIsTerminal {
      context.note("Type the message's text; end it with Ctrl-D on a line of its own.")
    }
    return context.environment.input.readAll()
  }
}

/// Files to attach.
enum Attachments {
  /// The paths resolved, each checked to be a readable regular file (after following symbolic
  /// links) before anything is written.
  static func resolve(_ paths: [String], _ context: CommandContext) throws -> [URL] {
    try paths.map { path in
      let url = ShowCommand.resolve(path, context)
      let target = url.resolvingSymlinksInPath()
      var isDirectory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory),
        !isDirectory.boolValue, FileManager.default.isReadableFile(atPath: target.path)
      else {
        throw CLIError(.notFound, "Cannot attach \(path): it is not a readable file.")
      }
      return url
    }
  }
}

// MARK: - Running a send

/// A command that sends or acts on the outbox: the store, an engine, and the accounts.
///
/// The store is opened without the data directory's lock: the engine takes it itself to send
/// (another command holding it would make the engine leave every message to a syncing
/// process).
struct ComposeRun: Sendable {
  let database: MailDatabase
  let engine: MailEngine
  let store: ObservedCredentialStore
  let accounts: [Account]

  static func prepare(_ context: CommandContext) async throws -> ComposeRun {
    let database = try await context.openDatabase()
    let accounts = try await database.accounts()
    let store = try context.credentialStore()
    return ComposeRun(
      database: database, engine: context.engine(database: database, store: store), store: store,
      accounts: accounts)
  }

  /// The account to send a new message from: `query`, or the only one.
  func sender(_ query: String?) throws -> Account {
    if let query { return try AccountSelection.resolve(query, in: accounts) }
    switch accounts.count {
    case 0:
      throw CLIError(
        .notFound, "No accounts. Add one with `\(AppIdentity.name) account add`.")
    case 1:
      return accounts[0]
    default:
      throw CLIError.usage(
        "There are \(accounts.count) accounts: give the one to send from with --from.")
    }
  }

  /// The account of a stored message.
  func account(of message: MessageID) async throws -> Account {
    guard let stored = try await database.message(message),
      let account = accounts.first(where: { $0.id == stored.accountID })
    else { throw ActionRun.unknown(message) }
    return account
  }

  func account(_ id: AccountID) -> Account? {
    accounts.first { $0.id == id }
  }

  /// Runs a send (or anything that composes) for `account`: SIGINT or SIGTERM cancels it;
  /// before the message is queued the command fails as interrupted, after it the engine says
  /// what became of it. Errors are explained.
  func sending<Value: Sendable>(
    _ account: Account?, _ context: CommandContext,
    _ work: @escaping @Sendable () async throws -> Value
  ) async throws -> (Value, interrupted: Bool) {
    do {
      return try await Cancellable.run(context, work)
    } catch let error as CLIError where error.code == .interrupted {
      // The engine may have queued the message before the interrupt came.
      throw CLIError(
        .interrupted,
        "Interrupted. A message queued before is in the outbox (`\(AppIdentity.name) outbox "
          + "list` shows it); the next `\(AppIdentity.name) sync` sends it.")
    } catch {
      throw explain(error, account: account)
    }
  }

  /// Makes a draft with `make`, attaches `files` to it and sends it. When anything fails
  /// before the message is queued, the draft is discarded: this client cannot edit drafts, so
  /// nothing is left half done.
  static func sendDraft(
    _ engine: MailEngine, attaching files: [URL],
    _ make: @escaping @Sendable () async throws -> Draft
  ) async throws -> SendResult {
    let draft = try await make()
    do {
      for file in files { try await engine.addAttachment(file, to: draft.id) }
      return try await engine.sendDraft(draft.id)
    } catch {
      // Once queued the draft is gone and this does nothing.
      await discard(draft.id, engine)
      throw error
    }
  }

  /// Discards a draft, also when the task was cancelled.
  static func discard(_ id: DraftID, _ engine: MailEngine) async {
    await Task { try? await engine.discardDraft(id) }.value
  }

  /// An error of composing, sending, or acting on the outbox or the drafts, explained.
  func explain(_ error: any Error, account: Account?) -> CLIError {
    let sync = "`\(AppIdentity.name) sync`"
    switch error {
    case let error as CLIError:
      return error
    case let error as ComposeError:
      switch error {
      case .noRecipients:
        return CLIError(
          .noRecipients, "The message has no recipient. Nothing was sent. Give one with --to.")
      case .tooLarge:
        return CLIError(.tooLarge, "\(error.description) Nothing was sent.")
      case .attachmentNotAFile:
        return CLIError(.notFound, "\(error.description)")
      case .returnedMessageUnreadable:
        return CLIError(.store, "\(error.description)")
      case .noMessageStorage:
        return CLIError(.failed, "\(error.description)")
      }
    case let error as MessageWriterError:
      return Self.explain(error)
    case let error as OutgoingMailError:
      return explain(error)
    case let error as BodyFetchError:
      guard let account else { return CLIError(.failed, "\(error.detail ?? "\(error.kind)")") }
      return CLIError.body(error, account: account, store: store)
    case let error as AttachmentSaveError:
      return CLIError(
        .store, "An attachment of the message could not be copied: \(error). Nothing was sent.")
    case let error as DataDirectoryLockError:
      return CLIError(error)
    case MailStoreError.accountNotFound:
      return CLIError(
        .notFound,
        "The account no longer exists; list them with `\(AppIdentity.name) account list`.")
    case MailStoreError.mailboxNotFound:
      return CLIError(
        .notFound, "The mailbox is no longer on this device; run \(sync) and try again.")
    case MailStoreError.invalidAction(let reason):
      return CLIError(.failed, "This cannot be done: \(reason). Nothing was changed.")
    default:
      return CLIError.from(error)
    }
  }

  static func explain(_ error: MessageWriterError) -> CLIError {
    switch error {
    case .invalidAddress(let field, let address):
      return CLIError.usage(
        "\"\(address)\" in \(field) cannot be written as an email address. Nothing was sent.")
    case .lineBreakInHeader(let field):
      return CLIError.usage("\(field) must be a single line. Nothing was sent.")
    case .headerTooLong(let field):
      return CLIError.usage("\(field) is too long to be written. Nothing was sent.")
    case .attachmentNotAFile(let index), .attachmentUnreadable(let index, _):
      return CLIError(
        .notFound, "Attachment \(index + 1) cannot be read: it is not a readable file.")
    case .fileNotWritten(let code):
      return CLIError(.store, "The message could not be written on this device (error \(code)).")
    default:
      return CLIError(.failed, "The message cannot be written: \(error). Nothing was sent.")
    }
  }

  func explain(_ error: OutgoingMailError) -> CLIError {
    let name = AppIdentity.name
    switch error {
    case .outboxEntryNotFound(let id):
      return CLIError(
        .notFound,
        "No message in the outbox has the id \(id) (it may have been sent, returned or "
          + "discarded meanwhile). List them with `\(name) outbox list`.")
    case .transitionNotAllowed(let id, let state, let transition):
      return CLIError(
        .notAllowed,
        "Outbox message \(id) cannot be \(OutboxText.verb(transition)) now: it "
          + "\(OutboxText.stateWords(state)). Nothing was changed.")
    case .unsentMail(let id, let count):
      let email = account(id)?.emailAddress ?? id.description
      return CLIError(
        .unsentMail,
        "\(email) has \(count) unsent message\(count == 1 ? "" : "s") in its outbox. Nothing "
          + "was changed.")
    case .draftNotFound(let id):
      return CLIError(
        .notFound, "No draft has the id \(id). List them with `\(name) drafts list`.")
    case .draftAttachmentNotFound:
      return CLIError(.notFound, "The draft's attachment is no longer stored.")
    case .sentCopyNotKept(let id):
      return CLIError(
        .notFound,
        "No Sent copy kept on this device has the id \(id). List them with `\(name) outbox "
          + "list`.")
    case .noSentMailbox(let id):
      let email = account(id)?.emailAddress ?? id.description
      return CLIError(
        .notFound,
        "\(email) has no Sent mailbox: its server marks none and none was chosen. Choose one "
          + "with `\(name) account set-sent \(email) --mailbox PATH`, then try again.")
    case .draftChanged(let id):
      return CLIError(
        .failed, "Draft \(id) kept changing while it was being sent; nothing was sent. Try again.")
    case .endOfDataNotRefused, .outgoingFileOfAnotherAccount:
      return CLIError(.failed, "\(error)")
    }
  }

  /// Writes what became of a message sent (or sent again), and returns the exit status.
  func report(
    _ result: SendResult, of account: Account?, interrupted: Bool, _ context: CommandContext
  ) -> Int32 {
    let report = SendReport(result, account: account, accounts: accounts)
    let status = interrupted ? ExitStatus.interrupted : report.status
    if context.json {
      var info = report.json
      info.interrupted = interrupted
      context.printDocument(info)
    } else {
      report.print(context)
      if interrupted {
        context.note("Interrupted: the message stays in the outbox; the next sync sends it.")
      }
    }
    return status
  }
}

// MARK: - Reporting a send

/// What became of one message sent, for output.
struct SendReport: Sendable {
  /// The kind of outcome: the JSON's `result`.
  enum Result: String, Sendable {
    case sent, queued, waiting, held, mayHaveBeenSent, beingSent, returned
    case leftForSyncingProcess, noLongerInOutbox
  }

  let account: Account?
  let accountID: AccountID?
  let send: SendResult
  let result: Result
  /// The entry as the outbox holds it, while it is there.
  let entry: OutboxEntry?
  /// The draft it came back as.
  let draft: Draft?

  /// - Parameter account: The message's account, when the caller knows it; else it is read
  ///   from the outbox entry or the draft.
  init(_ send: SendResult, account known: Account?, accounts: [Account]) {
    self.send = send
    var entry: OutboxEntry?
    var draft: Draft?
    switch send.outcome {
    case .sent: result = .sent
    case .returned(let returned):
      result = .returned
      draft = returned
    case .noLongerInOutbox: result = .noLongerInOutbox
    case .leftForSyncingProcess(let found):
      result = .leftForSyncingProcess
      entry = found
    case .inOutbox(let found):
      entry = found
      result = OutboxText.result(found)
    }
    self.entry = entry
    self.draft = draft
    accountID = entry?.accountID ?? draft?.accountID ?? known?.id
    account = accountID.flatMap { id in accounts.first { $0.id == id } } ?? known
  }

  /// 0 when the message was sent or will be (it waits for the network or another process),
  /// 1 when the server refused it for good (returned as a draft), 2 when the user must act
  /// (sending is held; it may have been sent).
  var status: Int32 {
    switch result {
    case .sent, .queued, .waiting, .beingSent, .leftForSyncingProcess, .noLongerInOutbox:
      ExitStatus.success
    case .returned: ExitStatus.failure
    case .held, .mayHaveBeenSent: ExitStatus.needsAttention
    }
  }

  /// Why it is not sent, explained.
  var error: CLIError? {
    if let failure = draft?.returned?.reason { return OutboxText.error(failure) }
    guard let entry else { return nil }
    if let hold = entry.accountHold { return OutboxText.error(hold.failure) }
    return entry.lastError.map(OutboxText.error)
  }

  var json: JSONOutput.SendInfo {
    JSONOutput.SendInfo(
      account: accountID?.description, email: account?.emailAddress, messageId: send.messageID,
      result: result.rawValue,
      entry: entry.map { $0.id.description }, state: entry?.state.rawValue,
      draft: draft.map { $0.id.description },
      error: error.map { JSONOutput.ErrorInfo(code: $0.code.rawValue, message: $0.message.raw) },
      refusedAddress: draft?.returned?.reason.address,
      retryAfter: result == .waiting ? entry?.retryAfter : nil)
  }

  /// One line for the message.
  func print(_ context: CommandContext) {
    let name = AppIdentity.name
    let who: HumanText = "\(account?.emailAddress ?? "Message")"
    let why = error.map { OutboxText.sentence($0.message) } ?? ""
    let id = entry?.id.description ?? send.entry.description
    switch result {
    case .sent:
      context.printLine(who + ": sent \(send.messageID).")
    case .queued:
      context.printLine(
        who + ": in the outbox as message \(id), not sent yet; the next `\(name) sync` sends it.")
    case .beingSent:
      context.printLine(
        who + ": outbox message \(id) is being sent by another \(name) process; "
          + "`\(name) outbox list` shows what becomes of it.")
    case .waiting:
      var when: HumanText = "the next `\(name) sync` tries again"
      if let retry = entry?.retryAfter {
        when = "the next `\(name) sync` from \(context.formatDate(retry)) tries again"
      }
      context.printLine(
        who + ": not sent yet, waiting in the outbox as message \(id): " + why + " " + when
          + " (or now: `\(name) outbox send-again \(id)`).", style: .yellow)
    case .held:
      let email = account?.emailAddress ?? ""
      context.printLine(
        who + ": not sent, held in the outbox as message \(id): sending from this account waits "
          + "for you. " + why + " Fix it (`\(name) account set-outgoing \(email)`), then send "
          + "with `\(name) outbox retry --account \(email)`.", style: .red)
    case .mayHaveBeenSent:
      context.printLine(
        who + ": may have been sent (outbox message \(id)): " + why + " If it arrived, run "
          + "`\(name) outbox mark-sent \(id)`; if not, `\(name) outbox send-again \(id)` (it may "
          + "then arrive twice).", style: .red)
    case .returned:
      let number = draft?.id.description ?? ""
      context.printLine(
        who + ": not sent, returned as draft \(number): " + why + " See it with "
          + "`\(name) drafts show \(number)`; discard it with `\(name) drafts discard \(number)` "
          + "and send anew.", style: .red)
    case .leftForSyncingProcess:
      context.printLine(
        who + ": in the outbox as message \(id), not sent yet: another \(name) process holds "
          + "this data directory now. A sync that is running sends it; if none is, the next "
          + "`\(name) sync` or send does.")
    case .noLongerInOutbox:
      context.printLine(
        who + ": outbox message \(id) left the outbox meanwhile (another \(name) process sent "
          + "or discarded it); the Sent mailbox shows \(send.messageID) if it was sent.")
    }
  }
}

extension JSONOutput {
  /// What became of a message sent (`send`, `reply`, `forward`, `drafts send`,
  /// `outbox send-again`, `outbox retry`).
  struct SendInfo: Encodable {
    /// The account's identifier and address (left out when the message left the outbox and
    /// its account is not known).
    var account: String?
    var email: String?
    /// The Message-ID header, with its angle brackets.
    var messageId: String
    /// `sent`, `queued`, `waiting`, `held`, `mayHaveBeenSent`, `beingSent`, `returned`,
    /// `leftForSyncingProcess` or `noLongerInOutbox`.
    var result: String
    /// The outbox entry's id and state, while it is in the outbox.
    var entry: String?
    var state: String?
    /// With `returned`: the draft it came back as.
    var draft: String?
    /// Why it is not sent.
    var error: ErrorInfo?
    /// With `returned`: the address the server refused, when it refused one.
    var refusedAddress: String?
    /// With `waiting`: when it is tried again by itself.
    var retryAfter: Date?
    /// Whether SIGINT or SIGTERM cut the send short (one message sent).
    var interrupted: Bool?
  }
}
