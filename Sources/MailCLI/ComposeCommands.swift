import ArgumentParser
import Foundation
import MailContent
import MailEngine
import MailModel
import MailStore
import MailSync
import Synchronization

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
      "A recipient, or several separated by commas, each one address alone or after a name "
        + "(\"Bob <bob@example.com>, carol@example.com\"; quote a name with a comma: "
        + "'\"Smith, Carol\" <carol@example.com>'); repeat for more.", valueName: "address"))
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
    return try await run.composing(account, attaching: files, context) {
      try await engine.createDraft(for: id, to: to, cc: cc, bcc: bcc, subject: subject, text: text)
    }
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

  /// Refused when given: a reply is sent from its original's account (0026).
  @Option(help: .hidden) var from: String?

  mutating func validate() throws {
    guard ShowCommand.reference(message) != nil else {
      throw ValidationError("\"\(message)\" is not a message id printed by `messages`.")
    }
    if from != nil { throw ResponseAccount.refusal("A reply") }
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
    return try await run.composing(account, attaching: files, context) {
      try await engine.createReply(to: original, all: all, text: text)
    } adjust: { draft in
      let content = draft.content
      let to = Recipients.adding(added.to, to: content.to)
      let cc = Recipients.adding(added.cc, to: content.cc)
      let bcc = Recipients.adding(added.bcc, to: content.bcc)
      guard !(to.isEmpty && cc.isEmpty && bcc.isEmpty) else {
        // The draft is discarded as for any failure before the message is queued.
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

  /// Refused when given: a forward is sent from its original's account (0026).
  @Option(help: .hidden) var from: String?

  mutating func validate() throws {
    guard ShowCommand.reference(message) != nil else {
      throw ValidationError("\"\(message)\" is not a message id printed by `messages`.")
    }
    if from != nil { throw ResponseAccount.refusal("A forward") }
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
    return try await run.composing(account, attaching: files, context) {
      try await engine.createForward(of: original, text: text)
    } adjust: { draft in
      try await engine.updateDraft(
        draft.id, to: to, cc: cc, bcc: bcc, subject: draft.content.subject,
        text: draft.content.text)
    }
  }
}

/// The rule that keeps a reply or forward in its original's account (0026).
enum ResponseAccount {
  /// The usage error for `--from` given to `reply` or `forward` (`what`: "A reply", say).
  static func refusal(_ what: String) -> ValidationError {
    ValidationError(
      "\(what) is sent from the account that holds the original message, so --from cannot be "
        + "given. Nothing was sent.")
  }
}

// MARK: - Input

/// Recipients given on the command line.
///
/// Read strictly, as typed: every comma-separated entry must be exactly one address the
/// message can be written with, either alone (`bob@example.com`) or after a name
/// (`Bob <bob@example.com>`, `"Smith, Carol" <carol@example.com>`). Anything else is a usage
/// error naming the option and the entry, before anything is recorded: a recipient the user
/// named is never left out. Empty entries (a trailing comma) name nobody and are skipped.
enum Recipients {
  static func parse(_ values: [String], option: String) throws -> [EmailAddress] {
    var addresses: [EmailAddress] = []
    for value in values {
      guard !value.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" })
      else {
        throw CLIError.usage("\(option) must be a single line.")
      }
      let found = try entries(of: value, option: option).compactMap {
        try address(in: $0, option: option)
      }
      guard !found.isEmpty else {
        throw CLIError.usage("\(option) \"\(value)\" holds no email address.")
      }
      addresses += found
    }
    return addresses
  }

  /// `value` cut at its commas, except those in quotes or angle brackets.
  static func entries(of value: String, option: String) throws -> [String] {
    var entries: [String] = []
    var current = ""
    var quoted = false
    var escaped = false
    var angled = false
    for character in value {
      if escaped {
        escaped = false
      } else if quoted {
        if character == "\\" { escaped = true } else if character == "\"" { quoted = false }
      } else if angled {
        if character == ">" { angled = false }
      } else if character == "\"" {
        quoted = true
      } else if character == "<" {
        angled = true
      } else if character == "," {
        entries.append(current)
        current = ""
        continue
      } else if character == ":" || character == ";" {
        throw CLIError.usage(
          "\(option) \"\(value)\": a group (\"Name: a@b, c@d;\") cannot be given; list its "
            + "addresses, and put a name with a colon in quotes.")
      }
      current.append(character)
    }
    guard !quoted, !escaped else {
      throw CLIError.usage("\(option) \"\(value)\" has a quote that is not closed.")
    }
    guard !angled else {
      throw CLIError.usage("\(option) \"\(value)\" has a \"<\" that is not closed.")
    }
    entries.append(current)
    return entries
  }

  /// The one address of an entry, or `nil` for an empty entry.
  static func address(in entry: String, option: String) throws -> EmailAddress? {
    let text = entry.trimmingCharacters(in: .whitespaces)
    guard !text.isEmpty else { return nil }
    func refused(_ why: String) -> CLIError {
      CLIError.usage("\(option) \"\(text)\" \(why)")
    }
    var name: String?
    var spec: String
    if let open = Self.unquotedIndex(of: "<", in: text) {
      guard let close = text[open...].firstIndex(of: ">") else {
        throw refused("has a \"<\" that is not closed.")
      }
      guard text[text.index(after: close)...].allSatisfy(\.isWhitespace) else {
        throw refused("has text after its address: separate addresses with commas.")
      }
      guard Self.unquotedIndex(of: ">", in: String(text[..<open])) == nil else {
        throw refused("is not one email address.")
      }
      spec = text[text.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
      guard !spec.isEmpty else { throw refused("has no address between < and >.") }
      name = Self.unquoted(text[..<open].trimmingCharacters(in: .whitespaces))
      if name?.isEmpty == true { name = nil }
    } else {
      spec = text
      guard spec.contains("@") else {
        throw refused("has no email address: write one, or \"Name <address>\".")
      }
      guard Self.unquotedIndex(where: { $0.isWhitespace }, in: spec) == nil else {
        throw refused(
          "is not one email address: separate addresses with commas, and write a name as "
            + "\"Name <address>\".")
      }
    }
    // Taken exactly as typed. The engine puts quotes around a local part that needs them
    // before writing the message; that would make another address of what the user typed
    // (`bob@@example.com`, `.bob@example.com`, two addresses in one pair of angle brackets, a
    // source route `<@host:bob@example.com>`), so such an entry is refused. Then as the writer
    // would check it.
    let address = EmailAddress(name: name, address: spec)
    guard MessageResponses.writable(address).address == spec else {
      throw refused(
        "is not one email address as written; a local part that needs them goes in double "
          + "quotes (\"bob..smith\"@example.com).")
    }
    guard Self.isWritable(address) else {
      throw refused("is not an email address a message can be sent to.")
    }
    return address
  }

  /// Whether the message writer takes `address` as a recipient.
  static func isWritable(_ address: EmailAddress) -> Bool {
    let probe = EmailAddress(address: "probe@example.invalid")
    let message = OutgoingMessage(from: probe, to: [address], date: Date(timeIntervalSince1970: 0))
    var sink = DataMessageSink()
    var random = SystemRandomNumberGenerator()
    return (try? MessageWriter().write(message, to: &sink, random: &random)) != nil
  }

  /// The first index of `character` in `text` outside quotes.
  static func unquotedIndex(of character: Character, in text: String) -> String.Index? {
    unquotedIndex(where: { $0 == character }, in: text)
  }

  static func unquotedIndex(where matches: (Character) -> Bool, in text: String)
    -> String.Index?
  {
    var quoted = false
    var escaped = false
    for index in text.indices {
      let character = text[index]
      if escaped {
        escaped = false
      } else if quoted {
        if character == "\\" { escaped = true } else if character == "\"" { quoted = false }
      } else if character == "\"" {
        quoted = true
      } else if matches(character) {
        return index
      }
    }
    return nil
  }

  /// A display name without its quotes, and with the characters they escaped as they are.
  static func unquoted(_ text: String) -> String {
    var result = ""
    var quoted = false
    var escaped = false
    for character in text {
      if escaped {
        result.append(character)
        escaped = false
      } else if quoted && character == "\\" {
        escaped = true
      } else if character == "\"" {
        quoted.toggle()
      } else {
        result.append(character)
      }
    }
    return result.trimmingCharacters(in: .whitespaces)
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
      guard let text = String(validating: data, as: UTF8.self) else {
        throw CLIError.usage("\(file) is not UTF-8 text. Nothing was sent.")
      }
      return text
    }
    if context.terminal.inputIsTerminal {
      context.note("Type the message's text; end it with Ctrl-D on a line of its own.")
    }
    // Read as bytes and checked, as a file is: bytes that are not UTF-8 are refused, never
    // sent replaced.
    guard let text = String(validating: context.environment.input.readAllBytes(), as: UTF8.self)
    else {
      throw CLIError.usage("The text on standard input is not UTF-8. Nothing was sent.")
    }
    return text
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

  /// Runs a change of the outbox, the drafts or the Sent settings for `account`: SIGINT or
  /// SIGTERM cancels it, and the command fails as interrupted unless the call returned.
  /// Errors are explained. (A send says what became of the message instead: see
  /// ``composing(_:attaching:_:create:adjust:)`` and ``sendingDraft(_:of:_:)``.)
  func sending<Value: Sendable>(
    _ account: Account?, _ context: CommandContext,
    _ work: @escaping @Sendable () async throws -> Value
  ) async throws -> (Value, interrupted: Bool) {
    do {
      return try await Cancellable.run(context, work)
    } catch let error as CLIError where error.code == .interrupted {
      throw CLIError(
        .interrupted,
        "Interrupted. What was recorded before stays recorded, and what it queued is sent by "
          + "the next `\(AppIdentity.name) sync`; `\(AppIdentity.name) outbox list` shows where "
          + "the outbox stands.")
    } catch {
      throw explain(error, account: account)
    }
  }

  /// Makes a draft (`create`, then `adjust`), attaches `files` and sends it, then says what
  /// became of the message and returns the exit status. When anything fails before the
  /// message is queued, the draft is discarded: this client cannot edit drafts, so nothing is
  /// left half done. SIGINT or SIGTERM cancels the send; what became of the message is then
  /// read from the store (``afterInterrupt(of:_:_:keepsDraft:)``).
  func composing(
    _ account: Account, attaching files: [URL], _ context: CommandContext,
    create: @escaping @Sendable () async throws -> Draft,
    adjust: @escaping @Sendable (Draft) async throws -> Draft = { $0 }
  ) async throws -> Int32 {
    let progress = SendProgress()
    let engine = engine
    do {
      let (result, interrupted) = try await Cancellable.run(context) {
        try await Self.compose(engine, attaching: files, progress, create: create, adjust: adjust)
      }
      return report(
        SendReport(result, account: account, accounts: accounts, interrupted: interrupted),
        context)
    } catch let error as CLIError where error.code == .interrupted {
      return try await afterInterrupt(of: account, progress, context)
    } catch {
      throw explain(error, account: account)
    }
  }

  /// The steps of ``composing(_:attaching:_:create:adjust:)``: the draft is made, adjusted,
  /// given its attachments and sent; `progress` learns the message's entry once it is queued.
  /// When any step fails, the draft is discarded unless its message was queued, and `progress`
  /// says which.
  static func compose(
    _ engine: MailEngine, attaching files: [URL], _ progress: SendProgress,
    create: @escaping @Sendable () async throws -> Draft,
    adjust: @escaping @Sendable (Draft) async throws -> Draft
  ) async throws -> SendResult {
    let created = try await create()
    progress.made(created)
    do {
      let draft = try await adjust(created)
      progress.made(draft)
      for file in files { try await engine.addAttachment(file, to: draft.id) }
      return try await engine.sendDraft(draft.id, onQueued: { progress.queued($0) })
    } catch {
      progress.settled(queued: await discardUnlessQueued(created.id, engine))
      throw error
    }
  }

  /// Sends a stored draft (`drafts send`) and says what became of it, as
  /// ``composing(_:attaching:_:create:adjust:)`` does. The draft is the user's: when the send
  /// fails or is interrupted before the message is queued, it is kept.
  func sendingDraft(_ draft: Draft, of account: Account, _ context: CommandContext)
    async throws -> Int32
  {
    let progress = SendProgress()
    progress.made(draft)
    let engine = engine
    let id = draft.id
    do {
      let (result, interrupted) = try await Cancellable.run(context) {
        try await engine.sendDraft(id, onQueued: { progress.queued($0) })
      }
      return report(
        SendReport(result, account: account, accounts: accounts, interrupted: interrupted),
        context)
    } catch let error as CLIError where error.code == .interrupted {
      progress.settled(queued: await Self.isQueued(id, engine))
      return try await afterInterrupt(of: account, progress, context, keepsDraft: true)
    } catch {
      throw explain(error, account: account)
    }
  }

  /// What a send cut short by SIGINT or SIGTERM left, as the store holds it now, said as a
  /// send's outcome is: nothing queued (the command fails as interrupted); or its message (the
  /// outbox entry the engine said it was queued as) in the outbox with its state, returned as
  /// a draft, or sent; or, when the store cannot tell which of these it came to, that it
  /// cannot be told and how to find out. Never that a message will be sent when it may already
  /// have been, and never another message's fate.
  func afterInterrupt(
    of account: Account, _ progress: SendProgress, _ context: CommandContext,
    keepsDraft: Bool = false
  ) async throws -> Int32 {
    if let queued = progress.message {
      let outcome = await outcome(ofInterrupted: queued.entry)
      return report(
        SendReport(
          interrupted: queued.entry, messageID: queued.messageID, outcome: outcome,
          account: account, accounts: accounts), context)
    }
    guard progress.draft != nil, progress.draftQueued != false else {
      throw CLIError(
        .interrupted,
        keepsDraft
          ? "Interrupted before the draft was queued: nothing was sent, and the draft is kept."
          : "Interrupted before the message was queued: nothing was sent.")
    }
    // The draft is gone (or the store could not say whether it is), but the engine did not
    // name the message it became: what became of it cannot be told.
    return report(
      SendReport(
        interrupted: nil, messageID: nil, outcome: nil, account: account, accounts: accounts,
        queued: progress.draftQueued == true),
      context)
  }

  /// What became of an outbox message whose send was cut short, by its entry
  /// (``MailEngine/MailEngine/sendOutcome(of:)``); `nil` when it cannot be told: the entry left
  /// the outbox otherwise than sent or returned here, or the store could not be read.
  func outcome(ofInterrupted entry: OutboxEntryID) async -> SendOutcome? {
    switch try? await engine.sendOutcome(of: entry) {
    case nil, .noLongerInOutbox?: nil
    case let outcome?: outcome
    }
  }

  /// Discards a draft unless its message was queued (which deletes the draft), also when the
  /// task was cancelled. Returns whether it was queued, or `nil` when the store could not say.
  static func discardUnlessQueued(_ id: DraftID, _ engine: MailEngine) async -> Bool? {
    await Task {
      do {
        guard try await engine.draft(id) != nil else { return true }
      } catch {
        return nil
      }
      try? await engine.discardDraft(id)
      return false
    }.value
  }

  /// Whether a draft's message was queued (the draft is gone), also when the task was
  /// cancelled; `nil` when the store could not say.
  static func isQueued(_ id: DraftID, _ engine: MailEngine) async -> Bool? {
    await Task {
      do {
        return try await engine.draft(id) == nil
      } catch {
        return nil
      }
    }.value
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
    case .responseCannotChangeAccount(let id, let kind):
      let what = kind == .forward ? "a forward" : "a reply"
      return CLIError(
        .notAllowed,
        "Draft \(id) is \(what): it is sent from the account that holds the original message, "
          + "so it cannot move to another account. Nothing was changed.")
    case .endOfDataNotRefused, .outgoingFileOfAnotherAccount:
      return CLIError(.failed, "\(error)")
    }
  }

  /// Writes what became of a message sent (or sent again), and returns the exit status.
  func report(_ report: SendReport, _ context: CommandContext) -> Int32 {
    if context.json {
      var info = report.json
      info.interrupted = report.interrupted
      context.printDocument(info)
    } else {
      report.print(context)
    }
    return report.status
  }
}

/// What a send has done so far, for saying what became of it when it is cut short.
final class SendProgress: Sendable {
  private struct State {
    var draft: Draft?
    var message: QueuedMessage?
    var draftQueued: Bool?
  }

  private let state = Mutex(State())

  /// The draft made (and adjusted) to be sent, once there is one.
  var draft: Draft? { state.withLock { $0.draft } }
  /// The message the draft was queued as, as the engine named it once it was queued.
  var message: QueuedMessage? { state.withLock { $0.message } }
  /// After a failure: whether the draft was queued (it is gone); `nil` when not known.
  var draftQueued: Bool? { state.withLock { $0.draftQueued } }

  func made(_ draft: Draft) { state.withLock { $0.draft = draft } }

  func queued(_ message: QueuedMessage) { state.withLock { $0.message = message } }

  func settled(queued: Bool?) { state.withLock { $0.draftQueued = queued } }
}

// MARK: - Reporting a send

/// What became of one message sent, for output.
struct SendReport: Sendable {
  /// The kind of outcome: the JSON's `result`.
  enum Result: String, Sendable {
    case sent, queued, waiting, held, mayHaveBeenSent, beingSent, returned
    case leftForSyncingProcess, noLongerInOutbox
    /// Cut short by SIGINT or SIGTERM after it was queued, and the store cannot tell whether
    /// it was sent.
    case unknown
  }

  let account: Account?
  let accountID: AccountID?
  /// The outbox entry's number, when known (also once it left the outbox).
  let entryID: OutboxEntryID?
  /// The Message-ID, when known.
  let messageID: String?
  let result: Result
  /// The entry as the outbox holds it, while it is there.
  let entry: OutboxEntry?
  /// The draft it came back as.
  let draft: Draft?
  /// Whether SIGINT or SIGTERM cut the send short.
  let interrupted: Bool
  /// Whether the message is known to have been queued: `false` only when an interrupted send
  /// could not tell whether its draft was queued at all (``Result/unknown``).
  let queued: Bool

  /// - Parameters:
  ///   - outcome: What became of it; `nil` when it cannot be told.
  ///   - account: The message's account, when the caller knows it; else it is read from the
  ///     outbox entry or the draft.
  ///   - queued: Whether the message is known to have been queued.
  init(
    entry entryID: OutboxEntryID?, messageID: String?, outcome: SendOutcome?,
    account known: Account?, accounts: [Account], interrupted: Bool, queued: Bool = true
  ) {
    self.entryID = entryID
    self.messageID = messageID
    self.interrupted = interrupted
    self.queued = queued
    var entry: OutboxEntry?
    var draft: Draft?
    switch outcome {
    case nil: result = .unknown
    case .sent?: result = .sent
    case .returned(let returned)?:
      result = .returned
      draft = returned
    case .noLongerInOutbox?: result = .noLongerInOutbox
    case .leftForSyncingProcess(let found)?:
      result = .leftForSyncingProcess
      entry = found
    case .inOutbox(let found)?:
      entry = found
      // Cut short while the server's answer to the whole message was awaited: it may have
      // been sent (the next sync records it so).
      result =
        interrupted && found.state == .awaitingAnswer ? .mayHaveBeenSent : OutboxText.result(found)
    }
    self.entry = entry
    self.draft = draft
    accountID = entry?.accountID ?? draft?.accountID ?? known?.id
    account = accountID.flatMap { id in accounts.first { $0.id == id } } ?? known
  }

  init(_ send: SendResult, account: Account?, accounts: [Account], interrupted: Bool = false) {
    self.init(
      entry: send.entry, messageID: send.messageID, outcome: send.outcome, account: account,
      accounts: accounts, interrupted: interrupted)
  }

  /// What a send cut short left (``ComposeRun/afterInterrupt(of:_:_:keepsDraft:)``): its
  /// message's entry and Message-ID when it was queued, and what became of it (`nil` when it
  /// cannot be told); `queued` is `false` when not even whether it was queued can be told.
  init(
    interrupted entry: OutboxEntryID?, messageID: String?, outcome: SendOutcome?,
    account: Account?, accounts: [Account], queued: Bool = true
  ) {
    self.init(
      entry: entry, messageID: messageID, outcome: outcome, account: account,
      accounts: accounts, interrupted: true, queued: queued)
  }

  /// 0 when the message was sent or will be (it waits for the network or another process),
  /// 1 when the server refused it for good (returned as a draft), 2 when the user must act
  /// (sending is held; it may have been sent). Cut short by SIGINT or SIGTERM and not sent
  /// (or not known to be): 130.
  var status: Int32 {
    switch result {
    case .queued, .waiting, .beingSent, .leftForSyncingProcess:
      interrupted ? ExitStatus.interrupted : ExitStatus.success
    case .sent, .noLongerInOutbox: ExitStatus.success
    case .returned: ExitStatus.failure
    case .held, .mayHaveBeenSent: ExitStatus.needsAttention
    case .unknown: ExitStatus.interrupted
    }
  }

  /// Why it is not sent, explained.
  var error: CLIError? {
    if let failure = draft?.returned?.reason { return OutboxText.error(failure) }
    if result == .unknown {
      return CLIError(
        .interrupted,
        queued
          ? "Interrupted after it was queued; whether it was sent cannot be told here."
          : "Interrupted; whether it was queued, and so whether it was sent, cannot be told here.")
    }
    guard let entry else { return nil }
    if let hold = entry.accountHold { return OutboxText.error(hold.failure) }
    if let failure = entry.lastError { return OutboxText.error(failure) }
    guard interrupted else { return nil }
    switch entry.state {
    case .queued, .sending:
      return CLIError(.interrupted, "Interrupted before it was sent.")
    case .awaitingAnswer:
      return CLIError(
        .interrupted, "Interrupted while the server's answer to the whole message was awaited.")
    default:
      return nil
    }
  }

  var json: JSONOutput.SendInfo {
    JSONOutput.SendInfo(
      account: accountID?.description, email: account?.emailAddress, messageId: messageID,
      result: result.rawValue,
      // After an interrupt, also once it left the outbox: which message the line is about.
      entry: (entry?.id ?? (interrupted ? entryID : nil))?.description,
      state: entry?.state.rawValue,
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
    let id = entry?.id.description ?? entryID?.description ?? "?"
    switch result {
    case .sent:
      var line: HumanText = who + ": sent \(messageID ?? "(outbox message \(id))")."
      if interrupted {
        line =
          line + " The interrupt came after the server had accepted it; a copy for the Sent "
          + "mailbox not filed yet is filed by a later `\(name) sync`."
      }
      context.printLine(line)
    case .queued where interrupted:
      context.printLine(
        who + ": interrupted before it was sent: in the outbox as message \(id), not sent yet; "
          + "the next `\(name) sync` sends it.", style: .yellow)
    case .queued:
      context.printLine(
        who + ": in the outbox as message \(id), not sent yet; the next `\(name) sync` sends it.")
    case .beingSent where interrupted:
      context.printLine(
        who + ": interrupted while it was being sent, before the server was given the whole "
          + "message: not sent, in the outbox as message \(id); the next `\(name) sync` sends it "
          + "(`\(name) outbox list` shows it).", style: .yellow)
    case .beingSent:
      context.printLine(
        who + ": outbox message \(id) is being sent by another \(name) process; "
          + "`\(name) outbox list` shows what becomes of it.")
    case .unknown where !queued:
      context.printLine(
        who + ": interrupted, and whether the message was queued, and so whether it was sent, "
          + "cannot be told here. Run `\(name) drafts list`: if its draft is still listed there, "
          + "it was not queued and nothing was sent. If not, run `\(name) outbox list`: a message "
          + "still listed there is not sent yet; one no longer listed was sent (after the next "
          + "`\(name) sync` it is in the Sent mailbox), or another \(name) process discarded it. "
          + "Check before sending it again.", style: .red)
    case .unknown:
      let queued: HumanText = entryID.map { " as outbox message \($0.description)" } ?? ""
      context.printLine(
        who + ": interrupted after the message was queued" + queued + ", and whether it was "
          + "sent cannot be told here. Run `\(name) outbox list`: a message still listed there "
          + "is not sent yet; one no longer listed was sent (after the next `\(name) sync` it is "
          + "in the Sent mailbox), or another \(name) process discarded it or returned it as a "
          + "draft (`\(name) drafts list`). Check before sending it again.", style: .red)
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
    case .mayHaveBeenSent where entry?.state == .awaitingAnswer:
      context.printLine(
        who + ": may have been sent (outbox message \(id)): " + why + " The next `\(name) sync` "
          + "records it so; then, if it arrived, run `\(name) outbox mark-sent \(id)`; if not, "
          + "`\(name) outbox send-again \(id)` (it may then arrive twice).", style: .red)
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
    case .leftForSyncingProcess where entry?.accountHold != nil:
      // No sync sends it while the account's sending is held: only the user's act does.
      // `account set-outgoing` (and `sync --account`) take the data directory's lock, so they
      // answer `busy` until the other process ends; `outbox retry --account` releases the hold
      // without it and leaves the message to that process.
      let email = account?.emailAddress ?? ""
      context.printLine(
        who + ": in the outbox as message \(id), not sent: another \(name) process holds this "
          + "data directory now, and sending from this account waits for you. " + why
          + " Once that process has ended (stop a `\(name) sync --watch`), fix it with "
          + "`\(name) account set-outgoing \(email)`, then send with `\(name) outbox retry "
          + "--account \(email)`. If nothing needs fixing, `\(name) outbox retry --account "
          + "\(email)` releases the hold now, and a `\(name) sync --watch` that is running sends "
          + "it.", style: .yellow)
    case .leftForSyncingProcess:
      // A sync holding the account's sign-in for the user (in its memory, which this process
      // cannot read) may not send it: a one-pass sync's last look sends nothing of that account.
      // A later sync, a new process, sends the outbox before it signs in to read mail.
      context.printLine(
        who + ": in the outbox as message \(id), not sent yet: another \(name) process holds "
          + "this data directory now. A `\(name) sync` that is running sends it, though maybe "
          + "not while this account needs attention there (a rejected password, say); otherwise "
          + "the next `\(name) sync` or send does.")
    case .noLongerInOutbox:
      context.printLine(
        who + ": outbox message \(id) left the outbox meanwhile (another \(name) process sent "
          + "or discarded it); the Sent mailbox shows \(messageID ?? "it") if it was sent.")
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
    /// The Message-ID header, with its angle brackets (left out when an interrupted send
    /// cannot tell it).
    var messageId: String?
    /// `sent`, `queued`, `waiting`, `held`, `mayHaveBeenSent`, `beingSent`, `returned`,
    /// `leftForSyncingProcess`, `noLongerInOutbox` or `unknown`.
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
