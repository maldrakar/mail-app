import ArgumentParser
import Foundation
import MailCredentials
import MailEngine
import MailModel
import MailProvider
import MailStore

struct AccountCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "account",
    abstract: "Add, list and remove mail accounts.",
    subcommands: [
      AccountAddCommand.self, AccountListCommand.self, AccountRemoveCommand.self,
      AccountSetPasswordCommand.self, AccountSetOutgoingCommand.self,
      AccountSetRetentionCommand.self, AccountSetSentCommand.self,
    ])
}

// MARK: - add

struct AccountAddCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "add",
    abstract: "Add an IMAP account, after checking that it can sign in.",
    discussion: """
      Missing values are asked for on a terminal. With --provider (or an address of a known \
      provider) the server settings are filled in; otherwise give --host. The password is \
      read from a prompt that does not echo it, or from standard input with \
      --password-stdin; never from an argument. It is stored in the Keychain only.

      Gmail, iCloud, Yandex, Mail.ru and Fastmail need an app password, not the account's \
      password.
      """)

  @OptionGroup var global: GlobalOptions

  @Option(help: "The account's email address.")
  var email: String?

  @Option(help: "The name shown for the account (default: the address).")
  var name: String?

  @Option(
    help: ArgumentHelp(
      "A provider preset: \(ProviderPreset.all.map(\.name).joined(separator: ", ")), or "
        + "imap for any other server (default: from the address).",
      valueName: "preset"))
  var provider: String?

  @Option(help: "The IMAP server's host name.")
  var host: String?

  @Option(help: "The IMAP server's port (default: 993 with TLS, 143 otherwise).")
  var port: Int?

  @Option(
    help: ArgumentHelp(
      "How the connection is secured: tls (default), or none (only for a server on this "
        + "computer). STARTTLS is not supported yet.", valueName: "mode"))
  var security: String?

  @Option(help: "The user name to sign in with (default: the address).")
  var username: String?

  @Flag(help: "Read the password from standard input (one line).")
  var passwordStdin = false

  func execute(_ context: CommandContext) async throws -> Int32 {
    // Fail early where there is no credential store, before asking for anything.
    let store = try context.credentialStore()
    let email = try email ?? context.ask("Email address: ", missing: "--email")
    guard email.contains("@") else {
      throw CLIError.usage("\"\(email)\" is not an email address.")
    }

    var preset: ProviderPreset?
    if let provider {
      if provider.lowercased() != "imap" {
        guard let named = ProviderPreset.named(provider) else {
          let names = (ProviderPreset.all.map(\.name) + ["imap"]).joined(separator: ", ")
          throw CLIError.usage("Unknown provider \"\(provider)\"; use one of \(names).")
        }
        preset = named
      }
    } else if host == nil {
      preset = ProviderPreset.matching(email: email)
    }

    let securityMode = try security.map(Self.parseSecurity) ?? .tls
    let incomingHost: String
    if let host {
      incomingHost = host
    } else if let preset {
      incomingHost = preset.incomingHost
    } else {
      incomingHost = try context.ask("IMAP server host name: ", missing: "--host")
    }
    let incomingPort = port ?? (securityMode == .tls ? 993 : 143)
    guard (1...65_535).contains(incomingPort) else {
      throw CLIError.usage("The port must be between 1 and 65535.")
    }
    if securityMode == .none, !Self.isLoopback(incomingHost) {
      throw CLIError.usage(
        "--security none sends the password unencrypted; it is allowed only for a server on "
          + "this computer (localhost).")
    }
    let user = username ?? email
    let account = Account(
      displayName: name ?? email, emailAddress: email,
      providerKind: preset?.kind ?? .genericIMAP,
      incoming: ServerSettings(
        host: incomingHost, port: incomingPort, security: securityMode, username: user),
      // Not used before sending arrives (stage 3). A preset's documented settings, or none
      // (an empty host) for another server: they are not guessed.
      outgoing: preset?.outgoing(username: user) ?? ProviderPreset.notSet(username: user))

    let (database, lock) = try await context.openDatabaseForWriting()
    defer { withExtendedLifetime(lock) {} }
    let existing = try await database.accounts()
    if let duplicate = existing.first(where: {
      $0.emailAddress.lowercased() == email.lowercased()
        && $0.incoming.host.lowercased() == incomingHost.lowercased()
        && $0.incoming.username == user
    }) {
      throw CLIError(
        .alreadyExists,
        "\(email) on \(incomingHost) is already added (account \(duplicate.id)). Change its "
          + "password with `\(AppIdentity.name) account set-password`.")
    }

    let password = try PasswordInput.read(
      context, fromStandardInput: passwordStdin,
      prompt: "\(preset?.usesAppPassword == true ? "App password" : "Password") for \(email): ")
    let secret = preset?.secret(password) ?? .password(password)

    let mailboxes = try await AccountChecks.checkSignIn(
      account, secret: secret, preset: preset, context: context)
    try await context.engine(database: database, store: store).addAccount(account, secret: secret)

    if context.json {
      context.printDocument(
        AddedAccount(account: JSONOutput.AccountInfo(account), mailboxes: mailboxes))
    } else {
      context.printLine(
        "Added \(email) (\(preset?.title ?? "IMAP"), "
          + "\(AccountChecks.serverLabel(account))): \(mailboxes) mailboxes found.")
      context.printLine("Account ID: \(account.id)")
      context.printLine("Run `\(AppIdentity.name) sync` to download its mail.")
    }
    return ExitStatus.success
  }

  struct AddedAccount: Encodable {
    var account: JSONOutput.AccountInfo
    var mailboxes: Int
  }

  static func parseSecurity(_ text: String) throws -> ConnectionSecurity {
    switch text.lowercased() {
    case "tls", "ssl": return .tls
    case "starttls":
      // The IMAP connection does not upgrade with STARTTLS yet; storing the setting would make
      // the account connect in plain text or fail at every sync.
      throw CLIError.usage("STARTTLS is not supported yet; use TLS on port 993 (--security tls).")
    case "none", "plain": return .none
    default:
      throw CLIError.usage(
        "Unknown security mode \"\(text)\"; use tls or none.")
    }
  }

  static func isLoopback(_ host: String) -> Bool {
    ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
  }
}

/// Checks shared by the account commands.
enum AccountChecks {
  /// "host:port, TLS", of the incoming server.
  static func serverLabel(_ account: Account) -> String {
    serverLabel(account.incoming)
  }

  /// "host:port, TLS".
  static func serverLabel(_ server: ServerSettings) -> String {
    let security =
      switch server.security {
      case .tls: "TLS"
      case .startTLS: "STARTTLS"
      case .none: "no encryption"
      }
    return "\(server.host):\(server.port), \(security)"
  }

  /// "host:port, TLS" of the outgoing server, or "not set".
  static func outgoingLabel(_ account: Account) -> String {
    account.outgoing.host.isEmpty ? "not set" : serverLabel(account.outgoing)
  }

  /// Signs in once with `secret` without storing it anywhere, and returns the number of
  /// mailboxes the server lists. Failures are explained without the secret: the provider
  /// removes it (and its encoded forms) from every error it reports.
  static func checkSignIn(
    _ account: Account, secret: AccountSecret, preset: ProviderPreset?,
    context: CommandContext
  ) async throws -> Int {
    context.note("Signing in to \(account.incoming.host):\(account.incoming.port)...")
    let probe = InMemoryCredentialStore([account.id: secret])
    do {
      let mailboxes = try await MailEngine.checkSignIn(context.provider(for: account, store: probe))
      return mailboxes.filter(\.isSelectable).count
    } catch let error as MailProviderError {
      throw CLIError.provider(
        error, server: "\(account.incoming.host):\(account.incoming.port)",
        hint: preset?.commandLineSignInHint)
    }
  }

  /// The preset of an account's provider kind.
  static func preset(of account: Account) -> ProviderPreset? {
    ProviderPreset.all.first { $0.kind == account.providerKind }
  }
}

extension ProviderPreset {
  /// The sign-in hint as this client gives it: the user name clause names `--username`.
  var commandLineSignInHint: String? {
    hint(userName: userNameHint.map { "\($0); try --username." })
  }
}

// MARK: - list

struct AccountListCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "list", abstract: "List the accounts.")

  @OptionGroup var global: GlobalOptions

  struct Document: Encodable {
    var accounts: [JSONOutput.OutgoingAccountInfo]
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let database = try await context.openDatabase()
    let accounts = try await database.accounts()
    // Whether each account has a separate outgoing password: unknown (`nil`) where there is no
    // credential store or it cannot be read; the list is shown all the same.
    let store = try? context.credentialStore()
    var separate: [AccountID: Bool] = [:]
    for account in accounts {
      separate[account.id] = try? await store?.hasSeparateOutgoingSecret(for: account.id)
    }
    let engine = context.localEngine(database: database)
    var sent: [AccountID: JSONOutput.SentInfo] = [:]
    for account in accounts {
      sent[account.id] = try await JSONOutput.SentInfo(account, engine, database)
    }
    if context.json {
      context.printDocument(
        Document(
          accounts: accounts.map {
            JSONOutput.OutgoingAccountInfo(
              $0, separateOutgoingPassword: separate[$0.id], sent: sent[$0.id])
          }))
      return ExitStatus.success
    }
    guard !accounts.isEmpty else {
      context.note("No accounts. Add one with `\(AppIdentity.name) account add`.")
      return ExitStatus.success
    }
    var table = Table(columns: [
      .init(header: "ID"), .init(header: "EMAIL", flexible: true),
      .init(header: "NAME", flexible: true), .init(header: "PROVIDER"),
      .init(header: "SERVER", flexible: true), .init(header: "OUTGOING", flexible: true),
      .init(header: "BODIES KEPT"), .init(header: "SENT COPIES", flexible: true),
    ])
    for account in accounts {
      var outgoing = AccountChecks.outgoingLabel(account)
      switch separate[account.id] {
      case true?: outgoing += " (separate password)"
      case false?: break
      case nil: outgoing += " (separate password: unknown)"
      }
      table.append([
        Cell(String(account.id.description.prefix(8))), Cell(account.emailAddress),
        Cell(account.displayName), Cell(account.providerKind.rawValue),
        Cell(AccountChecks.serverLabel(account)), Cell(outgoing),
        Cell(BodyText.retention(account.bodyRetention)),
        Cell(sent[account.id].map(SentText.label) ?? ""),
      ])
    }
    context.printTable(table)
    return ExitStatus.success
  }
}

extension JSONOutput {
  /// An account object with whether the account has a separate outgoing password: `true` or
  /// `false`, left out when the credential store could not tell. Never the password. With
  /// `account list`, also its Sent settings (`sent`).
  struct OutgoingAccountInfo: Encodable {
    var account: AccountInfo
    var separateOutgoingPassword: Bool?
    var sent: SentInfo?

    init(_ account: Account, separateOutgoingPassword: Bool?, sent: SentInfo? = nil) {
      self.account = AccountInfo(account)
      self.separateOutgoingPassword = separateOutgoingPassword
      self.sent = sent
    }

    private enum CodingKeys: String, CodingKey {
      case separateOutgoingPassword, sent
    }

    func encode(to encoder: any Encoder) throws {
      // The account object's fields and these, in one object.
      try account.encode(to: encoder)
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encodeIfPresent(separateOutgoingPassword, forKey: .separateOutgoingPassword)
      try container.encodeIfPresent(sent, forKey: .sent)
    }
  }

  /// An account's Sent settings: where copies of the messages it sends go.
  struct SentInfo: Encodable {
    /// The Sent mailbox's path; left out when there is none.
    var mailbox: String?
    /// `server` when the server marks it as Sent, `chosen` when it was chosen with
    /// `account set-sent --mailbox`; left out when there is none.
    var mailboxFrom: String?
    /// How copies are made now: `append` (this client puts a copy in the Sent mailbox),
    /// `providerFiles` (the provider files sent messages itself) or `none`.
    var copies: String
    /// Whether `copies` is the provider's default (no choice made with `--copies`).
    var copiesDefault: Bool

    init(_ account: Account, _ engine: MailEngine, _ database: MailDatabase) async throws {
      let settings = try await engine.sentSettings(of: account.id)
      let mailboxes = try await database.mailboxes(of: account.id)
      if let id = settings.sentMailbox, let found = mailboxes.first(where: { $0.id == id }) {
        mailbox = found.mailbox.path
        mailboxFrom = settings.markedMailbox == id ? "server" : "chosen"
      }
      copies = try await engine.sentCopyMode(of: account.id).rawValue
      copiesDefault = settings.copyMode == nil
    }
  }
}

// MARK: - remove

struct AccountRemoveCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "remove",
    abstract: "Remove an account: its downloaded mail, its settings and its stored password.",
    discussion: "Nothing changes on the server.")

  @OptionGroup var global: GlobalOptions

  @Argument(help: "The account: its ID (or a prefix of it), address or name.")
  var account: String

  @Flag(help: "Do not ask for confirmation (needed when not on a terminal).")
  var yes = false

  @Flag(
    help: ArgumentHelp(
      "Confirm discarding the account's unsent mail: the messages in its outbox that were "
        + "not sent (or may not have been). Without it, an account with unsent mail is not "
        + "removed."))
  var discardUnsent = false

  struct Document: Encodable {
    var removed: JSONOutput.AccountInfo
    /// The unsent messages discarded with it.
    var discardedUnsent: Int
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let (database, lock) = try await context.openDatabaseForWriting()
    defer { withExtendedLifetime(lock) {} }
    let target = try AccountSelection.resolve(account, in: try await database.accounts())
    let unsent = try await database.outbox(of: target.id).filter(\.state.isUnsent).count
    if unsent > 0, !discardUnsent { throw Self.refusal(target, count: unsent) }
    if !yes {
      let answer = try context.ask(
        "Remove \(target.emailAddress) and its downloaded mail from this "
          + "computer? [y/N] ", missing: "--yes (confirmation)")
      guard ["y", "yes"].contains(answer.lowercased()) else {
        context.note("Nothing removed.")
        return ExitStatus.failure
      }
    }
    let store: any CredentialStore
    do {
      store = try context.credentialStore()
    } catch let error as CLIError where error.code == .platformUnsupported {
      // No credential store here, so no secret was ever stored here.
      store = InMemoryCredentialStore()
    }
    do {
      try await context.engine(database: database, store: store).removeAccount(
        target.id, discardingUnsentMail: discardUnsent)
    } catch OutgoingMailError.unsentMail(_, let count) {
      // Queued meanwhile by another process.
      throw Self.refusal(target, count: count)
    }
    if context.json {
      context.printDocument(
        Document(
          removed: JSONOutput.AccountInfo(target), discardedUnsent: discardUnsent ? unsent : 0))
    } else {
      context.printLine("Removed \(target.emailAddress).")
      if discardUnsent, unsent > 0 {
        context.printLine(
          "Discarded \(unsent) unsent message\(unsent == 1 ? "" : "s") of its outbox.")
      }
    }
    return ExitStatus.success
  }

  static func refusal(_ account: Account, count: Int) -> CLIError {
    let messages = count == 1 ? "1 unsent message" : "\(count) unsent messages"
    return CLIError(
      .unsentMail,
      "\(account.emailAddress) has \(messages) in its outbox (not sent, or perhaps not); "
        + "removing it would discard \(count == 1 ? "it" : "them"). Nothing was removed. See "
        + "\(count == 1 ? "it" : "them") with `\(AppIdentity.name) outbox list --account "
        + "\(account.emailAddress)`; pass --discard-unsent to remove the account all the same.")
  }
}

// MARK: - set-password

struct AccountSetPasswordCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "set-password",
    abstract: "Replace an account's stored password, after checking that it can sign in.")

  @OptionGroup var global: GlobalOptions

  @Argument(help: "The account: its ID (or a prefix of it), address or name.")
  var account: String

  @Flag(help: "Read the password from standard input (one line).")
  var passwordStdin = false

  struct Document: Encodable {
    var account: JSONOutput.AccountInfo
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let store = try context.credentialStore()
    let (database, lock) = try await context.openDatabaseForWriting()
    defer { withExtendedLifetime(lock) {} }
    let target = try AccountSelection.resolve(account, in: try await database.accounts())
    let preset = AccountChecks.preset(of: target)
    let password = try PasswordInput.read(
      context, fromStandardInput: passwordStdin,
      prompt:
        "\(preset?.usesAppPassword == true ? "App password" : "Password") for "
        + "\(target.emailAddress): ")
    let secret = preset?.secret(password) ?? .password(password)
    _ = try await AccountChecks.checkSignIn(
      target, secret: secret, preset: preset, context: context)
    try await context.engine(database: database, store: store).updateAccount(
      target, secret: secret)
    if context.json {
      context.printDocument(Document(account: JSONOutput.AccountInfo(target)))
    } else {
      context.printLine("Password of \(target.emailAddress) updated.")
    }
    return ExitStatus.success
  }
}

// MARK: - set-outgoing

struct AccountSetOutgoingCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "set-outgoing",
    abstract: "Set an account's outgoing (SMTP) server, after checking that it can sign in.",
    discussion: """
      Signs in to the outgoing server once to check the settings; nothing is sent, and \
      nothing is saved unless the check passes. Values not given are kept from the account's \
      outgoing server (the user name, when there is none, from the incoming server). The \
      port defaults to 465 with tls and to 587 with starttls or none.

      The account sends with its password (the one it reads mail with) unless it has a \
      separate outgoing password. --password-stdin sets one, read from standard input, never \
      from an argument, and stored in the Keychain only; --same-password removes it, so that \
      the account's password is used again. Without either, the password stays as it is.
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: "The account: its ID (or a prefix of it), address or name.")
  var account: String

  @Option(help: "The outgoing (SMTP) server's host name.")
  var host: String?

  @Option(help: "The outgoing server's port (default: 465 with tls, 587 otherwise).")
  var port: Int?

  @Option(
    help: ArgumentHelp(
      "How the connection is secured: tls (TLS from the start, as on port 465), starttls (as "
        + "on port 587), or none (only for a server on this computer).", valueName: "mode"))
  var security: String?

  @Option(help: "The user name to sign in with.")
  var username: String?

  @Flag(help: "Read a separate password for the outgoing server from standard input (one line).")
  var passwordStdin = false

  @Flag(
    help: ArgumentHelp(
      "Send with the account's password (the one it reads mail with), removing a separate "
        + "outgoing password."))
  var samePassword = false

  struct Document: Encodable {
    var account: JSONOutput.OutgoingAccountInfo
    /// The largest message the server takes, in bytes, when it said.
    var sizeLimit: Int?
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    if passwordStdin && samePassword {
      throw CLIError.usage("--password-stdin and --same-password do not go together.")
    }
    let mode = try security.map(Self.parseSecurity)
    if let port, !(1...65_535).contains(port) {
      throw CLIError.usage("The port must be between 1 and 65535.")
    }
    if let host, host.isEmpty { throw CLIError.usage("The host name is empty.") }
    let store = try context.credentialStore()
    let (database, lock) = try await context.openDatabaseForWriting()
    defer { withExtendedLifetime(lock) {} }
    var target = try AccountSelection.resolve(account, in: try await database.accounts())
    let current = target.outgoing
    let isSet = !current.host.isEmpty

    let securityMode = mode ?? (isSet ? current.security : .tls)
    let serverHost: String
    if let host {
      serverHost = host
    } else if isSet {
      serverHost = current.host
    } else {
      serverHost = try context.ask("Outgoing (SMTP) server host name: ", missing: "--host")
    }
    let server = ServerSettings(
      host: serverHost,
      port: port ?? (mode == nil && isSet ? current.port : Self.defaultPort(securityMode)),
      security: securityMode,
      username: username
        ?? (current.username.isEmpty ? target.incoming.username : current.username))
    if server.security == .none, !AccountAddCommand.isLoopback(server.host) {
      throw CLIError.usage(
        "--security none sends the password unencrypted; it is allowed only for a server on "
          + "this computer (localhost).")
    }

    let preset = AccountChecks.preset(of: target)
    let password: OutgoingPassword
    if passwordStdin {
      let text = try PasswordInput.read(
        context, fromStandardInput: true,
        prompt: "Outgoing password for \(target.emailAddress): ")
      password = .separate(preset?.secret(text) ?? .password(text))
    } else if samePassword {
      password = .sameAsIncoming
    } else {
      password = .unchanged
    }

    context.note("Signing in to \(server.host):\(server.port) (nothing is sent)...")
    let engine = context.engine(database: database, store: store)
    let environment = context.environment
    let info: OutgoingServerInfo
    do {
      info = try await engine.setOutgoingServer(
        server, password: password, for: target.id,
        checkingWith: { environment.makeProvider($0, $1) })
    } catch let failure as OutgoingFailure {
      throw store.explain(failure, for: target, server: server)
    }
    target.outgoing = server

    let separate: Bool?
    switch password {
    case .separate: separate = true
    case .sameAsIncoming: separate = false
    case .unchanged: separate = try? await store.hasSeparateOutgoingSecret(for: target.id)
    }
    let sizeLimit = info.sizeLimit.flatMap { $0 > 0 ? $0 : nil }
    if context.json {
      context.printDocument(
        Document(
          account: JSONOutput.OutgoingAccountInfo(target, separateOutgoingPassword: separate),
          sizeLimit: sizeLimit))
    } else {
      context.printLine(
        "Outgoing server of \(target.emailAddress) set: \(AccountChecks.serverLabel(server)), "
          + "user \(server.username).")
      switch separate {
      case true?: context.printLine("It sends with its separate outgoing password.")
      case false?: context.printLine("It sends with the account's password.")
      case nil: break
      }
      if let sizeLimit {
        context.printLine("The server takes messages up to \(BodyText.size(Int64(sizeLimit))).")
      }
    }
    return ExitStatus.success
  }

  static func parseSecurity(_ text: String) throws -> ConnectionSecurity {
    switch text.lowercased() {
    case "tls", "ssl": return .tls
    case "starttls": return .startTLS
    case "none", "plain": return .none
    default:
      throw CLIError.usage("Unknown security mode \"\(text)\"; use tls, starttls or none.")
    }
  }

  static func defaultPort(_ security: ConnectionSecurity) -> Int {
    security == .tls ? 465 : 587
  }
}

extension CLIError {
  /// A failure of the outgoing server reached at `server` ("host:port") explained. Nothing in
  /// it holds a secret: the provider removes them from what it reports. `hint` is added to a
  /// rejected password.
  static func outgoing(_ failure: OutgoingFailure, server: String, hint: String? = nil)
    -> CLIError
  {
    let detail = failure.detail
    switch failure.reason {
    case .authenticationRejected:
      var message: HumanText =
        "Sign-in to \(server) failed: the server rejected the user name or password."
      if let hint { message = message + " \(hint)" }
      return CLIError(.authenticationRejected, message)
    case .credentialsMissing:
      return CLIError(
        .credentialsMissing,
        "No password is stored to send with (\(detail)). Give a separate one with "
          + "`\(AppIdentity.name) account set-outgoing --password-stdin`, or set the account's "
          + "with `\(AppIdentity.name) account set-password`.")
    case .credentialUnavailable:
      return CLIError(
        .credentialStore,
        "Could not read the password to send with: \(detail). " + CredentialStores.accessHint)
    case .notConfigured:
      return CLIError(.unsupported, "The outgoing server cannot be used as set: \(detail).")
    case .notOffered(.secureConnectionUpgrade):
      return CLIError(
        .unsupported,
        "\(server) does not offer STARTTLS, which --security starttls needs; nothing was sent "
          + "unencrypted. Try --security tls with the server's TLS port (usually 465).")
    case .notOffered(.signInMethod(let offered)):
      let methods = offered.isEmpty ? "none" : offered.joined(separator: ", ")
      return CLIError(
        .unsupported,
        "\(server) offers no way of signing in that works with a password (it offers: "
          + "\(methods)).")
    case .notOffered:
      return CLIError(.unsupported, "\(server) does not support what is needed: \(detail).")
    case .noAnswer(.secureConnectionFailed):
      return CLIError(
        .certificate,
        "A secure connection to \(server) could not be established: the server's certificate "
          + "is not trusted or names another server, or the port does not take this security "
          + "mode (\(detail)).")
    case .noAnswer(.cancelled):
      return CLIError(.interrupted, "Interrupted.")
    case .noAnswer:
      return CLIError(
        .network,
        "Could not reach \(server): \(detail). Check the host name, the port and the network "
          + "connection.")
    case .refused(temporary: true), .recipientRefused(_, temporary: true), .recipientLimit:
      return CLIError(
        .network,
        "\(server) was reached, but refused for now: \(detail). This is usually temporary; try "
          + "again later.")
    case .refused, .recipientRefused, .tooLarge, .invalidRequest, .stoppedBeforeCommitting:
      return CLIError(.server, "\(server) refused the request: \(detail).")
    }
  }
}

// MARK: - set-retention

struct AccountSetRetentionCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "set-retention",
    abstract: "Set how many days of an account's message bodies are kept on this device.",
    discussion: """
      Bodies of messages received in the last DAYS days are downloaded in the background by \
      `sync` (90 by default); with `all`, every body is. Older bodies are fetched when they \
      are shown. Headers are always kept. The next sync applies the change: it downloads \
      what a longer period adds, and deletes the bodies a shorter one leaves out (except \
      those shown in the last 30 days).
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: "The account: its ID (or a prefix of it), address or name.")
  var account: String

  @Argument(help: ArgumentHelp("A number of days (at least 1), or all.", valueName: "days|all"))
  var period: String

  mutating func validate() throws {
    guard Self.parse(period) != nil else {
      throw ValidationError("\"\(period)\" is not a number of days (at least 1) or all.")
    }
  }

  static func parse(_ text: String) -> BodyRetention? {
    if text.lowercased() == "all" { return .keepEverything }
    guard let days = Int(text), (1...100_000).contains(days) else { return nil }
    return .days(days)
  }

  struct Document: Encodable {
    var account: JSONOutput.AccountInfo
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    guard let retention = Self.parse(period) else { throw CLIError.usage("Not a period.") }
    let (database, lock) = try await context.openDatabaseForWriting()
    defer { withExtendedLifetime(lock) {} }
    var target = try AccountSelection.resolve(account, in: try await database.accounts())
    try await context.localEngine(database: database).setBodyRetention(retention, for: target.id)
    target.bodyRetention = retention
    if context.json {
      context.printDocument(Document(account: JSONOutput.AccountInfo(target)))
    } else {
      let kept: HumanText =
        switch retention {
        case .days: "of the last \(BodyText.retention(retention))"
        case .keepEverything: "of every message"
        }
      context.printLine(
        "\(target.emailAddress) keeps message bodies \(kept); the next sync applies it.")
    }
    return ExitStatus.success
  }
}

// MARK: - set-sent

struct AccountSetSentCommand: RunnableCommand {
  static let configuration = CommandConfiguration(
    commandName: "set-sent",
    abstract: "Set where copies of the messages an account sends go.",
    discussion: """
      --copies chooses how a copy of each message sent is kept: append (this client puts it \
      in the Sent mailbox), provider (the provider files sent messages itself, as Gmail does: \
      nothing is appended, so there is no second copy), none (no copy), or default (the \
      provider's way: provider for providers that file sent messages themselves, append \
      otherwise).

      --mailbox chooses the Sent mailbox, for a server that marks none as Sent (the server's \
      mark wins while there is one); --default-mailbox clears the choice. Sent messages whose \
      copy waited for a Sent mailbox are filed there now, sent as an action is.
      """)

  @OptionGroup var global: GlobalOptions

  @Argument(help: "The account: its ID (or a prefix of it), address or name.")
  var account: String

  @Option(
    help: ArgumentHelp(
      "Use the mailbox at this path as the Sent mailbox, as `mailboxes` shows it.",
      valueName: "path"))
  var mailbox: String?

  @Flag(help: "Clear the Sent mailbox chosen with --mailbox.")
  var defaultMailbox = false

  @Option(
    help: ArgumentHelp(
      "How copies are kept: append, provider, none, or default.", valueName: "mode"))
  var copies: String?

  mutating func validate() throws {
    guard mailbox != nil || defaultMailbox || copies != nil else {
      throw ValidationError("Give --mailbox, --default-mailbox or --copies.")
    }
    guard !(mailbox != nil && defaultMailbox) else {
      throw ValidationError("--mailbox and --default-mailbox do not go together.")
    }
    if let copies, Self.parse(copies) == nil {
      throw ValidationError(
        "Unknown copy mode \"\(copies)\"; use append, provider, none or default.")
    }
  }

  /// The mode `text` names; `.some(nil)` for the provider's default, `nil` for none.
  static func parse(_ text: String) -> SentCopyMode?? {
    switch text.lowercased() {
    case "append": .some(.append)
    case "provider", "providerfiles": .some(.providerFiles)
    case "none": .some(SentCopyMode.none)
    case "default": .some(nil)
    default: nil
    }
  }

  struct Document: Encodable {
    var account: JSONOutput.OutgoingAccountInfo
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    // Filing the copies that waited takes the data directory's lock itself, as an action
    // does: no lock here.
    let run = try await ComposeRun.prepare(context)
    let target = try AccountSelection.resolve(account, in: run.accounts)
    var chosen: MailboxID?
    if let mailbox {
      let mailboxes = try await run.database.mailboxes(of: target.id)
      guard let found = mailboxes.first(where: { $0.mailbox.path == mailbox }) else {
        throw CLIError(
          .notFound,
          "\(target.emailAddress) has no mailbox \"\(mailbox)\"; list them with "
            + "`\(AppIdentity.name) mailboxes`.")
      }
      chosen = found.id
    }
    let mode = copies.flatMap(Self.parse)
    let engine = run.engine
    let clearMailbox = defaultMailbox
    let id = target.id
    let choice = chosen
    _ = try await run.sending(target, context) {
      if let mode { try await engine.setSentCopyMode(mode, for: id) }
      if let choice {
        try await engine.setSentMailbox(choice, for: id)
      } else if clearMailbox {
        try await engine.setSentMailbox(nil, for: id)
      }
    }
    let sent = try await JSONOutput.SentInfo(target, engine, run.database)
    if context.json {
      context.printDocument(
        Document(
          account: JSONOutput.OutgoingAccountInfo(
            target, separateOutgoingPassword: nil, sent: sent)))
    } else {
      context.printLine("\(target.emailAddress): " + SentText.sentence(sent))
      let settings = try await engine.sentSettings(of: id)
      if let chosen, let marked = settings.markedMailbox, marked != chosen {
        context.note(
          "Its server marks another mailbox as Sent, which is used while it does; "
            + "\(mailbox ?? "") is used once it no longer does.")
      }
    }
    return ExitStatus.success
  }
}

/// An account's Sent settings in words.
enum SentText {
  /// For the table of `account list`: "append to Sent", "provider files them", "none".
  static func label(_ sent: JSONOutput.SentInfo) -> String {
    var text: String
    switch SentCopyMode(rawValue: sent.copies) {
    case .append?: text = sent.mailbox.map { "append to \($0)" } ?? "append (no Sent mailbox)"
    case .providerFiles?: text = "provider files them"
    case SentCopyMode.none?, nil: text = "none"
    }
    if sent.mailboxFrom == "chosen", sent.copies == SentCopyMode.append.rawValue {
      text += " (chosen)"
    }
    return text
  }

  /// "this client appends a copy of each message it sends to Sent."
  static func sentence(_ sent: JSONOutput.SentInfo) -> HumanText {
    let how: HumanText
    switch SentCopyMode(rawValue: sent.copies) {
    case .append?:
      if let mailbox = sent.mailbox {
        how = "this client appends a copy of each message it sends to \(mailbox)"
      } else {
        how =
          "this client appends a copy of each message it sends to the Sent mailbox, once there "
          + "is one (none is marked or chosen yet)"
      }
    case .providerFiles?: how = "the provider files a copy of each message sent itself"
    case SentCopyMode.none?, nil: how = "no copy of the messages it sends is kept"
    }
    return how + (sent.copiesDefault ? " (the provider's default)." : ".")
  }
}
