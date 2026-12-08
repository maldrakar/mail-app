import Foundation
import MailContent
import MailCredentials
import MailEngine
import MailModel
import MailProvider
import MailProviderIMAP
import MailStore
import MailSync

/// Somewhere text goes: standard output, standard error, or a buffer in tests.
public protocol TextOutput: Sendable {
  /// Writes `text` as is (no newline is added).
  func write(_ text: String)
}

/// Somewhere bytes go unchanged: standard output for a raw message, or a buffer in tests.
public protocol ByteOutput: Sendable {
  /// Writes `bytes` exactly as they are. The buffer is reused once this returns.
  ///
  /// - Throws: When the bytes cannot be written.
  func write(bytes: UnsafeRawBufferPointer) throws
}

/// Where input comes from: standard input and the terminal, or a script in tests.
public protocol TextInput: Sendable {
  /// Reads everything up to the end of the input.
  func readAll() -> String
  /// Reads everything up to the end of the input, as bytes: for text that must be checked
  /// to be UTF-8 rather than read with replacement characters.
  func readAllBytes() -> Data
  /// Reads one line without its line ending, or `nil` at the end of the input.
  func readLine() -> String?
  /// Prints `prompt` and reads one line without echoing it (a password), or `nil` when that is
  /// not possible or the input ended.
  func readSecret(prompt: String) -> String?
}

/// What is known about the terminal the client runs in.
public struct TerminalInfo: Sendable, Hashable {
  /// Whether standard output is a terminal (then output is formatted for people: live
  /// progress, truncation to the width).
  public var outputIsTerminal: Bool
  /// Whether standard input is a terminal (then missing values can be asked for).
  public var inputIsTerminal: Bool
  /// The width to fit human output in, in columns, or `nil` for no limit (output to a pipe).
  public var width: Int?
  /// Whether output may use colours (a terminal, `NO_COLOR` unset, `TERM` not `dumb`).
  public var colors: Bool
  /// Whether the terminal can move the cursor (for live progress).
  public var cursorControl: Bool

  /// Creates a value.
  public init(
    outputIsTerminal: Bool, inputIsTerminal: Bool, width: Int?, colors: Bool,
    cursorControl: Bool
  ) {
    self.outputIsTerminal = outputIsTerminal
    self.inputIsTerminal = inputIsTerminal
    self.width = width
    self.colors = colors
    self.cursorControl = cursorControl
  }

  /// What output may do, from whether the streams are terminals, the terminal's width (when
  /// known), and the environment: `NO_COLOR` (set and not empty) turns colours off, `TERM`
  /// unset or `dumb` turns colours and cursor movement off, and `COLUMNS` gives the width when
  /// the terminal does not.
  public init(
    outputIsTerminal: Bool, inputIsTerminal: Bool, windowWidth: Int?, variables: [String: String]
  ) {
    let term = variables["TERM"] ?? ""
    let noColor = !(variables["NO_COLOR"] ?? "").isEmpty
    let capable = outputIsTerminal && !term.isEmpty && term != "dumb"
    let columns = variables["COLUMNS"].flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }
    self.init(
      outputIsTerminal: outputIsTerminal, inputIsTerminal: inputIsTerminal,
      width: outputIsTerminal ? (windowWidth ?? columns ?? 80) : nil,
      colors: capable && !noColor, cursorControl: capable)
  }

  /// Not a terminal: plain output, no width limit, no prompts.
  public static let none = TerminalInfo(
    outputIsTerminal: false, inputIsTerminal: false, width: nil, colors: false,
    cursorControl: false)
}

/// Everything the commands use from the outside world. ``CLIEnvironment/live()`` is the real
/// one; tests build their own with captured output, an in-memory credential store and fake
/// providers.
public struct CLIEnvironment: Sendable {
  /// Makes an account's provider, signing in with the secret in the given credential store.
  public typealias ProviderFactory = @Sendable (Account, any CredentialStore) -> any MailProvider

  /// Standard output.
  public var output: any TextOutput
  /// Standard output for bytes that are not text: a raw message (`show`). The same stream as
  /// ``output``.
  public var rawOutput: any ByteOutput
  /// Standard error: diagnostics, prompts and errors.
  public var errorOutput: any TextOutput
  /// Standard input and the terminal.
  public var input: any TextInput
  /// The terminal.
  public var terminal: TerminalInfo
  /// The environment variables.
  public var variables: [String: String]
  /// The user's home directory.
  public var homeDirectory: URL
  /// The time zone dates are shown in.
  public var timeZone: TimeZone
  /// Opens the credential store for a data directory. Throws ``CLIError`` when the platform
  /// has none.
  public var credentialStore: @Sendable (_ dataDirectory: URL) throws -> any CredentialStore
  /// Makes providers.
  public var makeProvider: ProviderFactory
  /// The time source of the sync engine.
  public var clock: any SyncClock
  /// Called when the sync engine finds a bug of its own.
  public var reportBug: @Sendable (String) -> Void
  /// A stream of the interrupting signals received (SIGINT, SIGTERM) from the moment it is
  /// called. Commands that run until interrupted call it once.
  public var interrupts: @Sendable () -> AsyncStream<Int32>
  /// How long, in seconds, a write to the database waits while another process writes
  /// (SQLite's busy timeout): ``MailStore/MailDatabase/busyTimeout``. Tests shorten it.
  public var databaseBusyTimeout: TimeInterval = MailDatabase.busyTimeout
  /// Decodes the charsets the built-in tables lack, in bodies and in stored headers: the
  /// system's on Apple platforms, none elsewhere yet.
  public var additionalCharsets: (any CharsetDecoder)? = AdditionalCharsets.live

  /// Creates an environment.
  public init(
    output: any TextOutput, rawOutput: any ByteOutput, errorOutput: any TextOutput,
    input: any TextInput,
    terminal: TerminalInfo, variables: [String: String], homeDirectory: URL,
    timeZone: TimeZone, credentialStore: @escaping @Sendable (URL) throws -> any CredentialStore,
    makeProvider: @escaping ProviderFactory, clock: any SyncClock,
    reportBug: @escaping @Sendable (String) -> Void,
    interrupts: @escaping @Sendable () -> AsyncStream<Int32>
  ) {
    self.output = output
    self.rawOutput = rawOutput
    self.errorOutput = errorOutput
    self.input = input
    self.terminal = terminal
    self.variables = variables
    self.homeDirectory = homeDirectory
    self.timeZone = timeZone
    self.credentialStore = credentialStore
    self.makeProvider = makeProvider
    self.clock = clock
    self.reportBug = reportBug
    self.interrupts = interrupts
  }
}

extension CLIEnvironment {
  /// The real environment: the process's standard streams, terminal and environment, the
  /// Keychain (on Apple platforms), IMAP providers, the system clock and signals.
  public static func live() -> CLIEnvironment {
    let variables = ProcessInfo.processInfo.environment
    let errorOutput = FileOutput.standardError
    #if MAIL_APP_TEST_CREDENTIALS
      let imapOptions = TestTrustRoots.imapOptions(variables: variables) {
        errorOutput.write($0)
      }
    #else
      let imapOptions = IMAPProvider.Options()
    #endif
    return CLIEnvironment(
      output: FileOutput.standardOutput, rawOutput: FileOutput.standardOutput,
      errorOutput: errorOutput,
      input: StandardInput(prompts: errorOutput),
      terminal: Terminal.current(variables: variables), variables: variables,
      homeDirectory: FileManager.default.homeDirectoryForCurrentUser, timeZone: .current,
      credentialStore: { directory in
        try CredentialStores.live(dataDirectory: directory, variables: variables) {
          errorOutput.write($0)
        }
      },
      makeProvider: { account, store in
        MailEngine.imapProviderFactory(credentialStore: store, options: imapOptions)(account)
      },
      clock: SystemSyncClock(),
      reportBug: {
        errorOutput.write("\(AppIdentity.name): internal error: \(TextWidth.sanitize($0))\n")
      },
      interrupts: { Signals.interrupts() })
  }
}
