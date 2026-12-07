import ArgumentParser
import Foundation
import MailCredentials
import MailEngine
import MailModel
import MailProvider
import MailStore
import MailSync

/// The command-line client: parses the arguments, runs the command and returns the exit status.
/// `main` only calls ``run(_:environment:)`` with the live environment.
public enum MailCLI {
  /// Runs the client with `arguments` (without the program name).
  ///
  /// - Returns: The exit status (see ``ExitStatus``).
  public static func run(_ arguments: [String], environment: CLIEnvironment) async -> Int32 {
    let wantsJSON = arguments.contains("--json")
    let parsed: any ParsableCommand
    do {
      parsed = try RootCommand.parseAsRoot(arguments)
    } catch {
      return finishParsing(error, json: wantsJSON, environment: environment)
    }
    guard let command = parsed as? any RunnableCommand else {
      // `help`, or a command group without a subcommand: their `run` asks for help.
      var other = parsed
      do {
        try other.run()
        return ExitStatus.success
      } catch {
        return finishParsing(error, json: wantsJSON, environment: environment)
      }
    }
    let context = CommandContext(environment: environment, global: command.global)
    do {
      return try await command.execute(context)
    } catch {
      let failure = CLIError.from(error)
      report(failure, json: command.global.json, environment: environment)
      return failure.exitStatus
    }
  }

  /// Prints help, the version, or a usage error, and returns the exit status.
  private static func finishParsing(_ error: any Error, json: Bool, environment: CLIEnvironment)
    -> Int32
  {
    let status = RootCommand.exitCode(for: error).rawValue
    let message = RootCommand.fullMessage(for: error, columns: environment.terminal.width)
    if status == 0 {
      environment.output.write(message + "\n")
      return ExitStatus.success
    }
    let failure = CLIError(
      .usage, HumanText(parserMessage: message), exitStatus: ExitStatus.usage)
    report(failure, json: json, environment: environment)
    return failure.exitStatus
  }

  /// The one place errors are written. In human mode the message is shown as ``HumanText``
  /// shows it, so no value from a server or a stranger can put control characters or a line
  /// break on the terminal; in JSON mode the encoder escapes them.
  static func report(_ error: CLIError, json: Bool, environment: CLIEnvironment) {
    if json {
      environment.errorOutput.write(JSONOutput.error(error))
      return
    }
    let message = error.message.shown
    if error.code == .usage {
      environment.errorOutput.write(message + "\n")
    } else {
      environment.errorOutput.write("\(AppIdentity.name): error: \(message)\n")
    }
  }
}

/// The options every command takes.
struct GlobalOptions: ParsableArguments {
  @Flag(help: "Print JSON instead of text; errors go to standard error as JSON.")
  var json = false

  @Option(
    help: ArgumentHelp(
      "The directory that holds the database (default: the platform's data directory).",
      valueName: "path"))
  var dataDir: String?
}

/// A command that does something (as opposed to a group of commands).
protocol RunnableCommand: ParsableCommand {
  var global: GlobalOptions { get }
  /// Runs the command and returns the exit status; errors are reported by the caller.
  func execute(_ context: CommandContext) async throws -> Int32
}

struct RootCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: AppIdentity.name,
    abstract:
      "A mail client for the terminal: sync IMAP accounts, list and read their mail, and act on it.",
    discussion: """
      Every command takes --json (machine-readable output) and --data-dir. Exit status: \
      0 success (an action recorded and queued included, and a message in the outbox that \
      waits to be sent), 1 failure (an action the server could not apply included, and a \
      message the server refused for good), 2 needs attention (for example a rejected \
      password, or a message that may have been sent), 3 verify found a mismatch, 64 usage \
      error, 130 interrupted.
      """,
    version: AppIdentity.versionLine,
    subcommands: [
      AccountCommand.self, SyncCommand.self, StatusCommand.self, MailboxesCommand.self,
      MessagesCommand.self, ShowCommand.self, AttachmentCommand.self, MarkCommand.self,
      MoveCommand.self, DeleteCommand.self, VerifyCommand.self, SendCommand.self,
      ReplyCommand.self, ForwardCommand.self, OutboxCommand.self, DraftsCommand.self,
    ])
}

/// What a running command works with.
struct CommandContext: Sendable {
  let environment: CLIEnvironment
  let json: Bool
  let dataDirectory: URL

  init(environment: CLIEnvironment, global: GlobalOptions) {
    self.environment = environment
    json = global.json
    dataDirectory = DataDirectory.resolve(
      global.dataDir, home: environment.homeDirectory, variables: environment.variables)
  }

  var terminal: TerminalInfo { environment.terminal }
  /// Whether human output may use colours.
  var colors: Bool { !json && terminal.colors }

  // Output. Human output is written only through these functions, which take ``HumanText`` or
  // a ``Table`` (whose cells are sanitised), never a plain string: text from outside cannot
  // reach the terminal with a control character or a line break in it.

  /// Writes a JSON document (the encoder escapes every control character).
  func printDocument(_ value: some Encodable) {
    environment.output.write(JSONOutput.document(value))
  }

  /// Writes one JSON line of a stream.
  func printJSONLine(_ value: some Encodable) {
    environment.output.write(JSONOutput.line(value))
  }

  /// Writes a line for people, styled when colours are on.
  func printLine(_ text: HumanText = "", style: Style? = nil) {
    let shown = text.rendered(colors: colors)
    environment.output.write((style?.apply(shown, enabled: colors) ?? shown) + "\n")
  }

  /// Writes a table, fitted to the terminal's width.
  func printTable(_ table: Table, indent: String = "") {
    environment.output.write(
      table.render(width: terminal.width, indent: indent, colors: colors))
  }

  /// Draws `table` (a live view) over the `previousLines` lines drawn last, on a terminal that
  /// can move the cursor. These cursor movements are the only ones the client writes.
  func redraw(_ table: Table, over previousLines: Int) {
    var text = ""
    if previousLines > 0 { text += "\r\u{1B}[\(previousLines)A" }
    for line in table.render(width: terminal.width.map { $0 - 1 }, colors: colors)
      .split(separator: "\n", omittingEmptySubsequences: false).dropLast()
    {
      text += "\u{1B}[2K" + line + "\n"
    }
    environment.output.write(text)
  }

  /// A note for people on standard error (never in JSON mode, where only errors go there).
  func note(_ text: HumanText) {
    guard !json else { return }
    environment.errorOutput.write(text.shown + "\n")
  }

  /// Opens the database to read it; works while another process writes.
  func openDatabase() async throws -> MailDatabase {
    try DataDirectory.openDatabase(
      in: dataDirectory, busyTimeout: environment.databaseBusyTimeout)
  }

  /// Opens the database to change it; fails at once when another process is changing it.
  /// Keep the lock until the command ends.
  func openDatabaseForWriting() async throws -> (MailDatabase, DataDirectoryLock) {
    try DataDirectory.openDatabaseForWriting(
      in: dataDirectory, busyTimeout: environment.databaseBusyTimeout)
  }

  /// Takes the data directory's lock, for a command that opened the database with
  /// ``openDatabase()``; fails at once when another process is changing it. Keep the lock until
  /// the command ends.
  func lockDataDirectory() throws -> DataDirectoryLock {
    try DataDirectory.lock(dataDirectory)
  }

  func credentialStore() throws -> ObservedCredentialStore {
    ObservedCredentialStore(
      try environment.credentialStore(dataDirectory), name: CredentialStores.displayName)
  }

  func provider(for account: Account, store: any CredentialStore) -> any MailProvider {
    environment.makeProvider(account, store)
  }

  /// Where message bodies are stored: the data directory, in which the engine keeps them in a
  /// directory of its own (`MailBodies.noindex`, owner-only).
  var bodiesDirectory: URL { dataDirectory }

  /// An engine over `database` whose providers sign in with `store`, storing message bodies in
  /// ``bodiesDirectory``.
  func engine(
    database: MailDatabase, store: any CredentialStore, policy: SyncPolicy = SyncPolicy()
  ) -> MailEngine {
    let environment = environment
    return MailEngine(
      database: database, credentialStore: store,
      providerFactory: { environment.makeProvider($0, store) }, clock: environment.clock,
      policy: policy, reportBug: environment.reportBug, bodiesDirectory: bodiesDirectory)
  }

  /// An engine that only reads the store (counts of bodies): it is never started and fetches
  /// nothing, so it needs no credential store.
  func localEngine(database: MailDatabase) -> MailEngine {
    engine(database: database, store: NoCredentialStore())
  }

  /// Formats dates for people: `2026-12-01 14:05` in the environment's time zone.
  func formatDate(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = environment.timeZone
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.string(from: date)
  }

  /// Asks for a value on the terminal; fails when there is no terminal to ask on.
  func ask(_ question: HumanText, missing option: String) throws -> String {
    guard terminal.inputIsTerminal, !json else {
      throw CLIError.usage("Missing \(option).")
    }
    environment.errorOutput.write(question.shown)
    guard let answer = environment.input.readLine()?.trimmingCharacters(in: .whitespaces),
      !answer.isEmpty
    else { throw CLIError.usage("Missing \(option).") }
    return answer
  }
}

/// The credential store of an engine that never signs in (``CommandContext/localEngine(database:)``).
private struct NoCredentialStore: CredentialStore {
  func secret(for account: AccountID) async throws -> AccountSecret? { nil }

  func setSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    throw CLIError(.failed, "This command does not store passwords.")
  }

  func deleteSecret(for account: AccountID) async throws {
    throw CLIError(.failed, "This command does not delete passwords.")
  }

  func separateOutgoingSecret(for account: AccountID) async throws -> AccountSecret? { nil }

  func setSeparateOutgoingSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    throw CLIError(.failed, "This command does not store passwords.")
  }

  func deleteSeparateOutgoingSecret(for account: AccountID) async throws {
    throw CLIError(.failed, "This command does not delete passwords.")
  }

  func hasSeparateOutgoingSecret(for account: AccountID) async throws -> Bool { false }
}

/// Finding the accounts a command is about.
enum AccountSelection {
  /// The account `query` names: its identifier or a unique prefix of it (at least 4
  /// characters), its address, or its name.
  static func resolve(_ query: String, in accounts: [Account]) throws -> Account {
    let needle = query.lowercased()
    var matches = accounts.filter {
      $0.id.description.lowercased() == needle || $0.emailAddress.lowercased() == needle
    }
    if matches.isEmpty, needle.count >= 4 {
      matches = accounts.filter { $0.id.description.lowercased().hasPrefix(needle) }
    }
    if matches.isEmpty {
      matches = accounts.filter { $0.displayName == query }
    }
    switch matches.count {
    case 1:
      return matches[0]
    case 0:
      throw CLIError(
        .notFound,
        "No account matches \"\(query)\". List them with `\(AppIdentity.name) account list`.")
    default:
      let ids = matches.map { $0.id.description }.joined(separator: ", ")
      throw CLIError(
        .ambiguous, "Several accounts match \"\(query)\" (\(ids)); use the account ID.")
    }
  }

  /// The accounts selected by an optional `--account`, or every account.
  static func select(_ query: String?, from accounts: [Account]) throws -> [Account] {
    guard let query else { return accounts }
    return [try resolve(query, in: accounts)]
  }

  /// A short label for an account in human output.
  static func label(_ account: Account) -> String {
    account.emailAddress
  }
}

/// Reading a password safely: from standard input or a no-echo prompt, never from an argument
/// or an environment variable.
enum PasswordInput {
  /// The longest password the no-echo prompt reads, in bytes. A typed password this long or
  /// longer may have been cut, so it is refused (`--password-stdin` has no limit).
  static let maximumTypedLength = 4_095

  static func read(
    _ context: CommandContext, fromStandardInput: Bool, prompt: HumanText
  ) throws -> String {
    var password: String
    if fromStandardInput {
      password = context.environment.input.readAll()
      // One final line ending: LF or CRLF.
      var scalars = Array(password.unicodeScalars)
      if scalars.last == "\n" {
        scalars.removeLast()
        if scalars.last == "\r" { scalars.removeLast() }
      }
      password = String(String.UnicodeScalarView(scalars))
    } else {
      guard context.terminal.inputIsTerminal else {
        throw CLIError.usage(
          "No terminal to ask for the password on. Pass it on standard input with "
            + "--password-stdin.")
      }
      guard let typed = context.environment.input.readSecret(prompt: prompt.shown)
      else {
        throw CLIError.usage(
          "Could not read the password from the terminal. Pass it on standard input with "
            + "--password-stdin.")
      }
      guard typed.utf8.count < maximumTypedLength else {
        throw CLIError.usage(
          "The password is too long to type at the prompt (\(maximumTypedLength) bytes or "
            + "more). Pass it on standard input with --password-stdin.")
      }
      password = typed
    }
    guard !password.isEmpty else { throw CLIError.usage("The password is empty.") }
    guard !password.unicodeScalars.contains(where: { ["\n", "\r", "\0"].contains($0) }) else {
      throw CLIError.usage(
        "The password must be a single line without carriage returns or NUL characters.")
    }
    return password
  }
}
