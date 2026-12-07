import Foundation
import MailCredentials
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import MailSync
import Synchronization
import Testing

@testable import MailCLI

/// Output captured in memory, text and bytes alike; a test can wait until some text has been
/// written.
final class CapturedOutput: TextOutput, ByteOutput {
  private struct State {
    var data = Data()
    var waiters: [(needle: String, continuation: CheckedContinuation<Void, Never>)] = []
  }

  private let state = Mutex(State())
  private let writeHook = Mutex<(@Sendable () -> Void)?>(nil)

  /// Runs `hook` on each write, before it is captured, in the writing code.
  func onWrite(_ hook: (@Sendable () -> Void)?) {
    writeHook.withLock { $0 = hook }
  }

  var text: String { String(decoding: bytes, as: UTF8.self) }

  /// Every byte written.
  var bytes: Data { state.withLock { $0.data } }

  func write(_ text: String) {
    append(Data(text.utf8))
  }

  func write(bytes: UnsafeRawBufferPointer) throws {
    append(Data(bytes))
  }

  private func append(_ data: Data) {
    writeHook.withLock { $0 }?()
    let ready = state.withLock { state in
      state.data += data
      guard !state.waiters.isEmpty else { return [CheckedContinuation<Void, Never>]() }
      let all = String(decoding: state.data, as: UTF8.self)
      let ready = state.waiters.filter { all.contains($0.needle) }.map(\.continuation)
      state.waiters.removeAll { all.contains($0.needle) }
      return ready
    }
    for continuation in ready { continuation.resume() }
  }

  /// Returns once `needle` has been written.
  func waitFor(_ needle: String) async {
    await withCheckedContinuation { continuation in
      let done = state.withLock { state in
        if String(decoding: state.data, as: UTF8.self).contains(needle) { return true }
        state.waiters.append((needle, continuation))
        return false
      }
      if done { continuation.resume() }
    }
  }
}

/// Standard input with fixed content, answers to prompts, and a typed secret.
final class ScriptedInput: TextInput {
  private struct State {
    var all: String
    /// Raw bytes for ``readAllBytes()``, in place of `all`.
    var bytes: Data?
    var lines: [String]
    var secret: String?
  }

  private let state: Mutex<State>
  /// Where the prompt of ``readSecret(prompt:)`` is shown, as a terminal shows it.
  private let prompts: CapturedOutput?

  init(
    all: String = "", bytes: Data? = nil, lines: [String] = [], secret: String? = nil,
    prompts: CapturedOutput? = nil
  ) {
    state = Mutex(State(all: all, bytes: bytes, lines: lines, secret: secret))
    self.prompts = prompts
  }

  func readAll() -> String {
    state.withLock { state in
      defer { state.all = "" }
      return state.all
    }
  }

  func readAllBytes() -> Data {
    state.withLock { state in
      defer {
        state.all = ""
        state.bytes = nil
      }
      return state.bytes ?? Data(state.all.utf8)
    }
  }

  func readLine() -> String? {
    state.withLock { $0.lines.isEmpty ? nil : $0.lines.removeFirst() }
  }

  func readSecret(prompt: String) -> String? {
    prompts?.write(prompt)
    return state.withLock { $0.secret }
  }
}

/// A provider that signs in like a real one: with the secret in the credential store it was
/// given, which must be the fake server's password.
struct FakeSigningInProvider: MailProvider {
  var filesSentMessagesItself: Bool {
    server.map { FakeMailProvider(server: $0).filesSentMessagesItself } ?? false
  }

  func submit(
    _ message: OutgoingMessageFile, envelope: SubmissionEnvelope,
    beforeCommitting: @Sendable () async throws -> Void
  ) async -> SubmissionResult {
    guard let server else {
      let failure = OutgoingFailure(.noAnswer(.connectFailed), detail: "connection refused")
      return SubmissionResult(outcome: .notSent(failure), server: nil)
    }
    return await FakeMailProvider(server: server).submit(
      message, envelope: envelope, beforeCommitting: beforeCommitting)
  }

  /// Signs in as the IMAP provider does: with the separate outgoing secret when one is stored,
  /// otherwise the account's, which must be the outgoing password.
  func checkOutgoingServer() async throws(OutgoingFailure) -> OutgoingServerInfo {
    if let outgoingFailure { throw outgoingFailure }
    guard let server else {
      throw OutgoingFailure(.noAnswer(.connectFailed), detail: "connection refused")
    }
    let stored: AccountSecret?
    do {
      stored = try await credentials.outgoingSecret(for: accountID)
    } catch let error as CredentialStoreError {
      if case .temporarilyUnavailable = error {
        throw OutgoingFailure(.credentialUnavailable, detail: "\(error)")
      }
      throw OutgoingFailure(.credentialsMissing, detail: "\(error)")
    } catch {
      throw OutgoingFailure(.credentialsMissing, detail: "\(error)")
    }
    guard let secret = stored else {
      throw OutgoingFailure(.credentialsMissing, detail: "no credential")
    }
    guard secret == .password(outgoingPassword) || secret == .appPassword(outgoingPassword)
    else {
      throw OutgoingFailure(
        .authenticationRejected, serverText: "535 5.7.8 Authentication failed",
        detail: "the outgoing server, at AUTH: 535 5.7.8 Authentication failed")
    }
    return try await FakeMailProvider(server: server).checkOutgoingServer()
  }

  let server: FakeMailServer?
  let password: String
  let credentials: any CredentialStore
  let accountID: AccountID
  let failure: MailProviderError?
  /// The password the outgoing server takes.
  var outgoingPassword = ""
  /// The failure of a check of the outgoing server, scripted by its host.
  var outgoingFailure: OutgoingFailure? = nil

  func openSession() async throws -> any MailProviderSession {
    if let failure { throw failure }
    guard let server else {
      throw MailProviderError(.transient, "connection refused", sessionEnded: true)
    }
    let stored: AccountSecret?
    do {
      stored = try await credentials.secret(for: accountID)
    } catch let error as CredentialStoreError {
      // As the IMAP provider classifies it: indistinguishable by kind from a network failure.
      throw MailProviderError(.transient, "\(error)", sessionEnded: true)
    }
    guard let secret = stored else {
      throw MailProviderError(.credentialsMissing, "no credential", sessionEnded: true)
    }
    guard secret == .password(password) || secret == .appPassword(password) else {
      throw MailProviderError(
        .authenticationRejected, "[AUTHENTICATIONFAILED] Authentication failed.",
        sessionEnded: true)
    }
    return try await FakeMailProvider(server: server).openSession()
  }
}

/// A store whose reads of secrets fail with `failure`, and whose checks for a separate outgoing
/// secret fail with `presenceFailure` (as a Keychain may refuse access to a secret but still say
/// whether there is one); the rest goes to `base`.
struct FailingReadsStore: CredentialStore {
  let base: any CredentialStore
  let failure: CredentialStoreError?
  var presenceFailure: CredentialStoreError?

  func secret(for account: AccountID) async throws -> AccountSecret? {
    if let failure { throw failure }
    return try await base.secret(for: account)
  }

  func setSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    try await base.setSecret(secret, for: account)
  }

  func deleteSecret(for account: AccountID) async throws {
    try await base.deleteSecret(for: account)
  }

  func separateOutgoingSecret(for account: AccountID) async throws -> AccountSecret? {
    if let failure { throw failure }
    return try await base.separateOutgoingSecret(for: account)
  }

  func hasSeparateOutgoingSecret(for account: AccountID) async throws -> Bool {
    if let presenceFailure { throw presenceFailure }
    return try await base.hasSeparateOutgoingSecret(for: account)
  }

  func setSeparateOutgoingSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    try await base.setSeparateOutgoingSecret(secret, for: account)
  }

  func deleteSeparateOutgoingSecret(for account: AccountID) async throws {
    try await base.deleteSeparateOutgoingSecret(for: account)
  }
}

/// A command-line client wired to fake servers (by email address), an in-memory credential
/// store, a temporary data directory, a manual clock and scripted signals.
///
/// The harness keeps a connection to its database open from its first command on, as a
/// long-running app would. Commands run one after another in this process, and the sync engine
/// may release a command's database a moment after the command has returned (a task of its own
/// ends after `stop()`); without another connection open, that release closes the last one,
/// and SQLite then locks the file for its final checkpoint while the next command opens it.
/// That command would wait on the manual clock, which nothing advances.
final class Harness: Sendable {
  struct Result {
    var status: Int32
    var output: String
    var errors: String
    /// Standard output's bytes, exactly as written.
    var outputBytes = Data()
  }

  private struct Server {
    var server: FakeMailServer
    var password: String
    /// The outgoing server's password when it differs from `password`.
    var outgoingPassword: String?
  }

  let directory: URL
  let credentials = InMemoryCredentialStore()
  let clock = ManualSyncClock()
  private let servers = Mutex<[String: Server]>([:])
  /// Failures to throw when opening a session, by host.
  private let hostFailures = Mutex<[String: MailProviderError]>([:])
  /// Failures to throw when checking an outgoing server, by its host.
  private let outgoingFailures = Mutex<[String: OutgoingFailure]>([:])
  /// A failure to throw when a command reads a secret from the credential store.
  private let readFailure = Mutex<CredentialStoreError?>(nil)
  /// A failure to throw when a command checks whether a separate outgoing secret is stored.
  private let presenceFailure = Mutex<CredentialStoreError?>(nil)
  private let busyTimeout = Mutex<TimeInterval>(MailDatabase.busyTimeout)
  /// Run when a command asks for the credential store (after it listed the accounts).
  private let credentialStoreHook = Mutex<(@Sendable () -> Void)?>(nil)
  private struct Interrupts {
    var listeners: [UUID: AsyncStream<Int32>.Continuation] = [:]
    /// Interrupts sent while nothing listened: the process ignored them.
    var dropped = 0
  }
  private let interrupts = Mutex(Interrupts())
  /// Whether the harness keeps its database open (see the type's documentation).
  private let keepsDatabaseOpen: Bool
  private let keptDatabase = Mutex<MailDatabase?>(nil)

  /// - Parameter keepsDatabaseOpen: Pass `false` when the first command must find no data
  ///   directory (it is then created by the command, not by the harness).
  init(keepsDatabaseOpen: Bool = true) throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "mail-cli-tests-\(UUID().uuidString)", isDirectory: true)
    self.keepsDatabaseOpen = keepsDatabaseOpen
  }

  deinit {
    keptDatabase.withLock { $0 = nil }
    try? FileManager.default.removeItem(at: directory)
  }

  var dataDirectory: URL { directory.appendingPathComponent("data", isDirectory: true) }

  /// A fake server for `email`, signing in with `password`.
  @discardableResult
  func addServer(
    _ email: String, password: String, server: FakeMailServer = FakeMailServer()
  ) -> FakeMailServer {
    servers.withLock { $0[email] = Server(server: server, password: password) }
    return server
  }

  /// Makes every session to `host` fail with `error`; `nil` lets them succeed again.
  func failConnections(to host: String, with error: MailProviderError?) {
    hostFailures.withLock { $0[host] = error }
  }

  /// Makes the outgoing server of `email` take `password` instead of the account's (`nil`: the
  /// account's again).
  func setOutgoingPassword(_ email: String, _ password: String?) {
    servers.withLock { $0[email]?.outgoingPassword = password }
  }

  /// Makes every check of the outgoing server at `host` fail with `failure`; `nil` lets them
  /// pass again.
  func failOutgoing(to host: String, with failure: OutgoingFailure?) {
    outgoingFailures.withLock { $0[host] = failure }
  }

  /// Makes every read of a secret by a command fail, as a Keychain that refuses access does.
  func failSecretReads(with error: CredentialStoreError?) {
    readFailure.withLock { $0 = error }
  }

  /// Makes every check by a command for a separate outgoing secret fail.
  func failSecretPresenceChecks(with error: CredentialStoreError?) {
    presenceFailure.withLock { $0 = error }
  }

  /// Runs `hook` whenever a command asks for the credential store.
  /// How long the commands' writes wait for another process's write (SQLite's busy timeout).
  func setBusyTimeout(_ seconds: TimeInterval) {
    busyTimeout.withLock { $0 = seconds }
  }

  func onCredentialStore(_ hook: (@Sendable () -> Void)?) {
    credentialStoreHook.withLock { $0 = hook }
  }

  /// The database file.
  var databaseFile: URL { dataDirectory.appendingPathComponent(AppIdentity.databaseFileName) }

  /// Sends an interrupting signal to the running command: to every stream of interrupts it
  /// listens to. When it listens to none, the signal is lost, as the process ignores the
  /// signals once it listened to them (see ``Signals/interrupts()``); returns whether a stream
  /// received it.
  @discardableResult
  func interrupt() -> Bool {
    let listeners = interrupts.withLock { state in
      if state.listeners.isEmpty { state.dropped += 1 }
      return Array(state.listeners.values)
    }
    for listener in listeners { listener.yield(2) }
    return !listeners.isEmpty
  }

  /// How many interrupts were sent while no command listened.
  var droppedInterrupts: Int { interrupts.withLock { $0.dropped } }

  /// A new stream of interrupts, as the process's signal handling gives each caller: one that
  /// an earlier command stopped listening to does not end the next command's.
  private func interruptStream() -> AsyncStream<Int32> {
    let (stream, continuation) = AsyncStream<Int32>.makeStream()
    let id = UUID()
    continuation.onTermination = { [weak self] _ in
      self?.interrupts.withLock { _ = $0.listeners.removeValue(forKey: id) }
    }
    interrupts.withLock { $0.listeners[id] = continuation }
    return stream
  }

  func environment(
    terminal: TerminalInfo = .none, input: any TextInput = ScriptedInput(),
    output: CapturedOutput, errors: CapturedOutput,
    timeZone: TimeZone = TimeZone(identifier: "UTC")!
  ) -> CLIEnvironment {
    var environment = CLIEnvironment(
      output: output, rawOutput: output, errorOutput: errors, input: input, terminal: terminal,
      variables: [:], homeDirectory: directory, timeZone: timeZone,
      credentialStore: { [self] _ in
        credentialStoreHook.withLock { $0 }?()
        let failure = readFailure.withLock { $0 }
        let presenceFailure = presenceFailure.withLock { $0 }
        guard failure != nil || presenceFailure != nil else { return credentials }
        return FailingReadsStore(
          base: credentials, failure: failure, presenceFailure: presenceFailure)
      },
      makeProvider: { [self] account, store in
        let entry = servers.withLock { $0[account.emailAddress] }
        return FakeSigningInProvider(
          server: entry?.server, password: entry?.password ?? "", credentials: store,
          accountID: account.id,
          failure: hostFailures.withLock { $0[account.incoming.host] },
          outgoingPassword: entry.map { $0.outgoingPassword ?? $0.password } ?? "",
          outgoingFailure: outgoingFailures.withLock { $0[account.outgoing.host] })
      },
      clock: clock, reportBug: { Issue.record("engine bug: \($0)") },
      interrupts: { [self] in interruptStream() })
    environment.databaseBusyTimeout = busyTimeout.withLock { $0 }
    return environment
  }

  /// Runs the client with `arguments` and `--data-dir` pointing at the test's directory.
  func run(
    _ arguments: [String], stdin: String = "", stdinBytes: Data? = nil,
    terminal: TerminalInfo = .none, input: (any TextInput)? = nil,
    output: CapturedOutput = CapturedOutput(),
    errors: CapturedOutput = CapturedOutput(), dataDirectoryOption: Bool = true
  ) async -> Result {
    let environment = environment(
      terminal: terminal, input: input ?? ScriptedInput(all: stdin, bytes: stdinBytes),
      output: output,
      errors: errors)
    if dataDirectoryOption, keepsDatabaseOpen, keptDatabase.withLock({ $0 }) == nil {
      // Before the first command, so no other connection is open (or closing) yet.
      do {
        let database = try DataDirectory.openDatabase(
          in: dataDirectory, busyTimeout: MailDatabase.busyTimeout)
        keptDatabase.withLock { $0 = database }
      } catch {
        Issue.record("the harness could not open its database: \(error)")
      }
    }
    let status = await MailCLI.run(
      arguments + (dataDirectoryOption ? ["--data-dir", dataDirectory.path] : []),
      environment: environment)
    return Result(
      status: status, output: output.text, errors: errors.text, outputBytes: output.bytes)
  }

  /// Adds an account for `email` on a generic IMAP server through `account add`.
  @discardableResult
  func addAccount(
    _ email: String, password: String, server: FakeMailServer = FakeMailServer(),
    extra: [String] = []
  ) async throws -> FakeMailServer {
    addServer(email, password: password, server: server)
    let result = await run(
      ["account", "add", "--email", email, "--host", "imap.example.test", "--password-stdin"]
        + extra, stdin: password + "\n")
    try #require(result.status == 0, "account add failed: \(result.errors)")
    return server
  }

  /// Every byte of the files in the data directory (the database and the stored bodies).
  func databaseBytes() throws -> Data {
    var data = Data()
    let files = FileManager.default.enumerator(
      at: dataDirectory, includingPropertiesForKeys: [.isRegularFileKey])
    while let file = files?.nextObject() as? URL {
      guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
        continue
      }
      data += try Data(contentsOf: file)
    }
    return data
  }
}

/// Parses a JSON document printed by the client.
func json(_ text: String) throws -> [String: Any] {
  let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
  return try #require(object as? [String: Any])
}

/// The permission bits in file attributes (an NSNumber on Darwin, possibly another integer type
/// elsewhere).
func permissions(_ attributes: [FileAttributeKey: Any]) -> Int? {
  switch attributes[.posixPermissions] {
  case let value as Int: value & 0o777
  case let value as UInt16: Int(value) & 0o777
  case let value as NSNumber: value.intValue & 0o777
  default: nil
  }
}

/// The identifier of an account in the client's JSON.
func accountID(_ account: [String: Any]) throws -> AccountID {
  let text = try #require(account["id"] as? String)
  return AccountID(rawValue: try #require(UUID(uuidString: text)))
}

/// Parses JSON lines printed by the client.
func jsonLines(_ text: String) throws -> [[String: Any]] {
  try text.split(separator: "\n").map { try json(String($0)) }
}

/// A header with the given subject, sender and date (minutes after a fixed time).
func header(_ subject: String, from: String = "Sender", minute: Int, seen: Bool = false)
  -> MessageHeader
{
  MessageHeader(
    uid: 1, messageIDHeader: "<\(UUID().uuidString)@example.test>", subject: subject,
    from: [EmailAddress(name: from, address: "sender@example.test")],
    to: [EmailAddress(address: "alice@example.test")],
    receivedDate: Date(timeIntervalSince1970: 1_780_000_000 + TimeInterval(minute * 60)),
    size: 100, flags: seen ? [.seen] : [])
}
