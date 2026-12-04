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
      AccountSetPasswordCommand.self, AccountSetRetentionCommand.self,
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
  /// "host:port, TLS".
  static func serverLabel(_ account: Account) -> String {
    let security =
      switch account.incoming.security {
      case .tls: "TLS"
      case .startTLS: "STARTTLS"
      case .none: "no encryption"
      }
    return "\(account.incoming.host):\(account.incoming.port), \(security)"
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
    var accounts: [JSONOutput.AccountInfo]
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let accounts = try await context.openDatabase().accounts()
    if context.json {
      context.printDocument(Document(accounts: accounts.map(JSONOutput.AccountInfo.init)))
      return ExitStatus.success
    }
    guard !accounts.isEmpty else {
      context.note("No accounts. Add one with `\(AppIdentity.name) account add`.")
      return ExitStatus.success
    }
    var table = Table(columns: [
      .init(header: "ID"), .init(header: "EMAIL", flexible: true),
      .init(header: "NAME", flexible: true), .init(header: "PROVIDER"),
      .init(header: "SERVER", flexible: true), .init(header: "BODIES KEPT"),
    ])
    for account in accounts {
      table.append([
        Cell(String(account.id.description.prefix(8))), Cell(account.emailAddress),
        Cell(account.displayName), Cell(account.providerKind.rawValue),
        Cell(AccountChecks.serverLabel(account)),
        Cell(BodyText.retention(account.bodyRetention)),
      ])
    }
    context.printTable(table)
    return ExitStatus.success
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

  struct Document: Encodable {
    var removed: JSONOutput.AccountInfo
  }

  func execute(_ context: CommandContext) async throws -> Int32 {
    let (database, lock) = try await context.openDatabaseForWriting()
    defer { withExtendedLifetime(lock) {} }
    let target = try AccountSelection.resolve(account, in: try await database.accounts())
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
    try await context.engine(database: database, store: store).removeAccount(target.id)
    if context.json {
      context.printDocument(Document(removed: JSONOutput.AccountInfo(target)))
    } else {
      context.printLine("Removed \(target.emailAddress).")
    }
    return ExitStatus.success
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
