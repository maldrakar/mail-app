import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import MailTrace
import Synchronization
import Testing

@testable import MailSync

/// The policy of the unit tests: small batches so a few dozen messages make several of them,
/// and short retry delays (the body download's too; tests of its own maximum set it).
extension SyncPolicy {
  static let testing: SyncPolicy = {
    var policy = SyncPolicy(
      batchSize: 10, retryBaseDelay: .seconds(5), retryMaximumDelay: .seconds(60),
      retryJitter: 0.5, periodicInterval: .seconds(300))
    policy.bodyRetryMaximumDelay = .seconds(60)
    // Tests of the check for actions recorded by another process turn it on.
    policy.pendingOperationCheckInterval = nil
    return policy
  }()
}

func makeAccount(_ name: String) -> Account {
  Account(
    displayName: name, emailAddress: "\(name)@example.test", providerKind: .genericIMAP,
    incoming: ServerSettings(
      host: "imap.example.test", port: 993, security: .tls, username: name),
    outgoing: ServerSettings(
      host: "smtp.example.test", port: 465, security: .tls, username: name))
}

/// A recorder of what the engine reports through `reportBug`.
final class BugRecorder: Sendable {
  let reports = Mutex<[String]>([])
  let expected: Bool

  init(expected: Bool) { self.expected = expected }

  var handler: @Sendable (String) -> Void {
    { [self] message in
      reports.withLock { $0.append(message) }
      if !expected { Issue.record("the engine reported a bug: \(message)") }
    }
  }

  var count: Int { reports.withLock { $0.count } }
}

/// The fake server of each account, or a provider of a test's own.
final class ServerDirectory: Sendable {
  private let servers = Mutex<[AccountID: FakeMailServer]>([:])
  private let providers = Mutex<[AccountID: any MailProvider]>([:])

  func set(_ server: FakeMailServer, for account: AccountID) {
    servers.withLock { $0[account] = server }
  }

  /// Makes the engine use `provider` for the account instead of a plain fake one.
  func setProvider(_ provider: any MailProvider, for account: AccountID) {
    providers.withLock { $0[account] = provider }
  }

  func provider(for account: Account) -> any MailProvider {
    if let provider = providers.withLock({ $0[account.id] }) { return provider }
    return FakeMailProvider(server: servers.withLock { $0[account.id]! })
  }
}

/// A gate a task waits at until a test opens it; the test can wait until a task arrived.
final class Gate: Sendable {
  private struct State {
    var entered = false
    var open = false
    var waiting: [CheckedContinuation<Void, Never>] = []
    var arrivals: [CheckedContinuation<Void, Never>] = []
  }

  private let state = Mutex(State())

  /// Waits until the gate is open (at once when it is).
  func enter() async {
    let arrivals = state.withLock { state in
      state.entered = true
      defer { state.arrivals = [] }
      return state.arrivals
    }
    for continuation in arrivals { continuation.resume() }
    await withCheckedContinuation { continuation in
      let open = state.withLock { state -> Bool in
        if state.open { return true }
        state.waiting.append(continuation)
        return false
      }
      if open { continuation.resume() }
    }
  }

  /// Returns once a task has entered the gate.
  func waitUntilEntered() async {
    await withCheckedContinuation { continuation in
      let entered = state.withLock { state -> Bool in
        if state.entered { return true }
        state.arrivals.append(continuation)
        return false
      }
      if entered { continuation.resume() }
    }
  }

  func open() {
    let waiting = state.withLock { state in
      state.open = true
      defer { state.waiting = [] }
      return state.waiting
    }
    for continuation in waiting { continuation.resume() }
  }
}

/// A provider whose first sign-in waits at a gate and is then rejected (a server that delays a
/// failed login); later sign-ins reach the fake server.
final class FirstSignInRejected: MailProvider {
  var filesSentMessagesItself: Bool { FakeMailProvider(server: server).filesSentMessagesItself }

  func submit(
    _ message: OutgoingMessageFile, envelope: SubmissionEnvelope,
    beforeCommitting: @Sendable () async throws -> Void
  ) async -> SubmissionResult {
    await FakeMailProvider(server: server).submit(
      message, envelope: envelope, beforeCommitting: beforeCommitting)
  }

  func checkOutgoingServer() async throws(OutgoingFailure) -> OutgoingServerInfo {
    try await FakeMailProvider(server: server).checkOutgoingServer()
  }

  let gate = Gate()
  private let server: FakeMailServer
  private let attempts = Mutex(0)

  init(server: FakeMailServer) { self.server = server }

  func openSession() async throws -> any MailProviderSession {
    let attempt = attempts.withLock { attempts in
      attempts += 1
      return attempts
    }
    guard attempt > 1 else {
      await gate.enter()
      throw MailProviderError(.authenticationRejected, "old password", sessionEnded: true)
    }
    return try await FakeMailProvider(server: server).openSession()
  }
}

/// A provider that, like a real one, looks for the credential before connecting: without it,
/// it fails with "credentials missing" and the fake server sees no session at all.
final class CredentialCheckingProvider: MailProvider {
  var filesSentMessagesItself: Bool { FakeMailProvider(server: server).filesSentMessagesItself }

  func submit(
    _ message: OutgoingMessageFile, envelope: SubmissionEnvelope,
    beforeCommitting: @Sendable () async throws -> Void
  ) async -> SubmissionResult {
    await FakeMailProvider(server: server).submit(
      message, envelope: envelope, beforeCommitting: beforeCommitting)
  }

  func checkOutgoingServer() async throws(OutgoingFailure) -> OutgoingServerInfo {
    try await FakeMailProvider(server: server).checkOutgoingServer()
  }

  private let server: FakeMailServer
  private let state = Mutex((present: false, checks: 0))

  init(server: FakeMailServer) { self.server = server }

  /// Makes the credential present (as when it arrives from another device).
  func storeCredential() { state.withLock { $0.present = true } }
  /// How many times a session was asked for.
  var checks: Int { state.withLock { $0.checks } }

  func openSession() async throws -> any MailProviderSession {
    let present = state.withLock { state in
      state.checks += 1
      return state.present
    }
    guard present else {
      throw MailProviderError(.credentialsMissing, "no credential", sessionEnded: true)
    }
    return try await FakeMailProvider(server: server).openSession()
  }
}

/// An engine on an in-memory store, a manual clock and one fake server per account.
struct Harness {
  let database: MailDatabase
  let clock = ManualSyncClock()
  let bugs: BugRecorder
  let engine: SyncEngine
  let servers: ServerDirectory

  init(
    policy: SyncPolicy = .testing, random: Double = 0, expectBugs: Bool = false,
    database: MailDatabase? = nil, bodiesDirectory: URL? = nil, tracer: any Tracer = NoTracer()
  ) throws {
    let database = try database ?? MailDatabase.inMemory()
    let bugs = BugRecorder(expected: expectBugs)
    let servers = ServerDirectory()
    self.database = database
    self.bugs = bugs
    self.servers = servers
    engine = SyncEngine(
      database: database, providerFactory: { [servers] in servers.provider(for: $0) },
      clock: clock, random: { random }, policy: policy, reportBug: bugs.handler,
      bodiesDirectory: bodiesDirectory, tracer: tracer)
  }

  /// Stores an account served by `server` and gives it to the engine.
  @discardableResult
  func addAccount(_ name: String = "alice", server: FakeMailServer, id: AccountID = AccountID())
    async throws -> Account
  {
    var account = makeAccount(name)
    account.id = id
    if try await !database.accounts().contains(where: { $0.id == id }) {
      try await database.createAccount(account)
    }
    servers.set(server, for: account.id)
    await engine.add(account)
    return account
  }

  /// Runs one pass over an account without the engine's loop.
  func syncOnce(_ account: Account) async throws {
    let syncer = try #require(await engine.syncer(account.id))
    try await syncer.syncOnce()
  }

  /// Returns the first status that satisfies `predicate`.
  @discardableResult
  func waitUntil(_ predicate: @escaping @Sendable (SyncStatus) -> Bool) async -> SyncStatus {
    for await status in engine.statusUpdates() where predicate(status) { return status }
    return engine.status
  }

  /// Waits until an account has finished `count` passes since the engine started.
  @discardableResult
  func waitForPasses(_ account: Account, _ count: Int) async -> AccountSyncStatus {
    let status = await waitUntil { ($0.accounts[account.id]?.finishedPasses ?? 0) >= count }
    return status.accounts[account.id] ?? AccountSyncStatus()
  }
}

// MARK: Servers

/// The mailboxes of the scenario server: the standard ones, a hierarchy level that holds no
/// messages, and a mailbox below it.
func scenarioServer(
  detection: FakeMailServer.ChangeDetection = .history, reportsNextUID: Bool = true
) -> FakeMailServer {
  let server = FakeMailServer(
    mailboxes: FakeMailServer.standardMailboxes + [
      FakeMailServer.mailbox("Projects", isSelectable: false),
      FakeMailServer.mailbox("Projects/2026"),
    ])
  server.setChangeDetection(detection)
  server.setReportsNextUID(reportsNextUID)
  server.appendMessages(25, to: "INBOX")
  server.appendMessages(7, to: "Sent")
  server.appendMessages(12, to: "Archive")
  server.appendMessages(3, to: "Projects/2026")
  // Some flags, so they are compared too.
  server.setFlags([.seen], uid: 3, in: "INBOX")
  server.setFlags([.seen, .flagged], keywords: ["$Work"], uid: 20, in: "INBOX")
  return server
}

/// What another client does between two syncs: new mail, flag changes and removals.
func changeScenarioServer(_ server: FakeMailServer) {
  for index in 0..<13 { server.append(FakeMailServer.sampleHeader(100 + index), to: "INBOX") }
  server.setFlags([.seen], uid: 1, in: "INBOX")
  server.setFlags([.answered], keywords: ["$Forwarded"], uid: 7, in: "INBOX")
  server.setFlags([], uid: 20, in: "INBOX")
  server.remove([10...12, 24...24], from: "INBOX")
  server.appendMessages(3, to: "Archive")
  server.remove([2...2], from: "Sent")
  server.setFlags([.flagged], uid: 5, in: "Sent")
}

// MARK: Comparing the store with the server

/// What is compared of one message.
struct Snapshot: Hashable, CustomStringConvertible {
  var subject: String?
  var flags: Int
  var keywords: Set<String>

  init(_ header: MessageHeader) {
    subject = header.subject
    flags = header.flags.rawValue
    keywords = header.keywords
  }

  var description: String { "\(subject ?? "-") \(flags) \(keywords.sorted())" }
}

/// Every selectable mailbox of the server with its messages.
func serverContents(_ server: FakeMailServer) -> [String: [UInt32: Snapshot]] {
  var contents: [String: [UInt32: Snapshot]] = [:]
  for mailbox in server.mailboxes where mailbox.isSelectable {
    var messages: [UInt32: Snapshot] = [:]
    for uid in server.uids(in: mailbox.path).ascending {
      if let header = server.header(uid: uid, in: mailbox.path) {
        messages[uid] = Snapshot(header)
      }
    }
    contents[mailbox.path] = messages
  }
  return contents
}

/// Every stored mailbox of an account with its messages.
func storeContents(_ database: MailDatabase, _ account: AccountID) async throws
  -> [String: [UInt32: Snapshot]]
{
  var contents: [String: [UInt32: Snapshot]] = [:]
  for summary in try await database.mailboxes(of: account) {
    let page = try await database.messages(in: summary.id, limit: 1_000_000)
    contents[summary.mailbox.path] = Dictionary(
      page.messages.map { ($0.header.uid, Snapshot($0.header)) }, uniquingKeysWith: { a, _ in a })
  }
  return contents
}

/// The stored UIDs of every mailbox of an account.
func storedUIDs(_ database: MailDatabase, _ account: AccountID) async throws
  -> [String: MessageUIDSet]
{
  var uids: [String: MessageUIDSet] = [:]
  for summary in try await database.mailboxes(of: account) {
    uids[summary.mailbox.path] = MessageUIDSet(try await database.storedUIDRanges(in: summary.id))
  }
  return uids
}

/// Checks that the store holds exactly what the server holds, and that every mailbox's sync
/// state is complete and belongs to the server's validity.
///
/// - Parameter minimal: Messages expected with minimal headers (no subject), by path.
func expectInSync(
  _ database: MailDatabase, _ account: AccountID, _ server: FakeMailServer,
  minimal: [String: Set<UInt32>] = [:], sourceLocation: SourceLocation = #_sourceLocation
) async throws {
  var expected = serverContents(server)
  for (path, uids) in minimal {
    for uid in uids { expected[path]?[uid]?.subject = nil }
  }
  let stored = try await storeContents(database, account)
  #expect(
    stored.keys.sorted() == expected.keys.sorted(), "mailboxes", sourceLocation: sourceLocation)
  for (path, messages) in expected {
    let storedMessages = stored[path] ?? [:]
    #expect(
      storedMessages.keys.sorted() == messages.keys.sorted(), "UIDs of \(path)",
      sourceLocation: sourceLocation)
    for (uid, message) in messages where storedMessages[uid] != message {
      let storedText = storedMessages[uid].map(\.description) ?? "nothing"
      Issue.record(
        Comment(rawValue: "\(path) UID \(uid): stored \(storedText), server \(message)"),
        sourceLocation: sourceLocation)
    }
  }
  for summary in try await database.mailboxes(of: account) {
    let state = try await database.syncState(of: summary.id)
    let status = server.status(of: summary.mailbox.path)
    #expect(state.progressCursor == nil, "\(summary.mailbox.path)", sourceLocation: sourceLocation)
    #expect(
      state.uidValidity == status?.validity.uidValidity, "\(summary.mailbox.path)",
      sourceLocation: sourceLocation)
  }
}

// MARK: Reading the calls

extension FakeMailServer {
  /// The number of sessions opened (or attempted).
  var sessionCount: Int { calls.filter { $0 == .openSession }.count }

  /// The header fetches among `calls`, with their mailbox, UIDs and options.
  static func headerFetches(_ calls: some Sequence<Call>) -> [(
    path: String, uids: MessageUIDSet, options: HeaderFetchOptions
  )] {
    calls.compactMap { call in
      if case .fetchHeaders(let path, let uids, let options) = call {
        return (path, uids, options)
      }
      return nil
    }
  }

  /// The mailboxes whose status was asked, in order.
  static func statusPaths(_ calls: some Sequence<Call>) -> [String] {
    calls.compactMap { call in
      if case .status(let path) = call { return path }
      return nil
    }
  }

  /// The change fetches among `calls`.
  static func changeFetches(_ calls: some Sequence<Call>) -> [String] {
    calls.compactMap { call in
      if case .fetchChanges(let path, _, _) = call { return path }
      return nil
    }
  }
}

func transient(_ detail: String = "the connection dropped") -> MailProviderError {
  MailProviderError(.transient, detail, sessionEnded: true)
}

// MARK: Concurrency

/// A flag one task sets and another reads.
final class Flag: Sendable {
  private let value = Mutex(false)
  func set() { value.withLock { $0 = true } }
  func clear() { value.withLock { $0 = false } }
  var isSet: Bool { value.withLock { $0 } }
}

/// Nothing happens however far the clock moves: the account's task is stopped, or waits for a
/// request only (no timer on the clock), so no session is opened and no pass ends.
///
/// Deterministic: it waits until the task waits (``SyncEngine/waitsForARequestOnly(_:)``), never
/// for time, and a clock without sleepers wakes nothing.
func expectNoActivity(
  _ harness: Harness, _ server: FakeMailServer, sessions: Int, passes: Int, _ account: Account,
  sourceLocation: SourceLocation = #_sourceLocation
) async {
  if await harness.engine.syncer(account.id)?.isRunning == true {
    #expect(
      await harness.engine.waitsForARequestOnly(account.id), "a timer is set",
      sourceLocation: sourceLocation)
  }
  #expect(harness.clock.sleeperDeadlines.isEmpty, sourceLocation: sourceLocation)
  harness.clock.advance(by: .seconds(20 * 3_600))
  #expect(server.sessionCount == sessions, sourceLocation: sourceLocation)
  #expect(
    harness.engine.status.accounts[account.id]?.finishedPasses == passes,
    sourceLocation: sourceLocation)
}
