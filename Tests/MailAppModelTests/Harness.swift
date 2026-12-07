import Foundation
import GRDB
import MailCredentials
import MailModel
import MailProvider
import MailProviderTestSupport
import MailSync
import Observation
import Synchronization
import Testing

@testable import MailAppModel

/// Fake servers by host name, each accepting one password, and a credential store that records
/// what it holds: an environment for the app's models without a network or a Keychain.
final class Servers: Sendable {
  private struct Entry {
    var server: FakeMailServer
    var password: String
    /// The password its outgoing server accepts; the incoming one when `nil`.
    var outgoingPassword: String?
    var answers = true
  }

  private let entries = Mutex<[String: Entry]>([:])
  let credentials = RecordingCredentialStore()
  /// Every sign-in passes it before it reaches a server: closed, it holds them.
  let signIns = Gate()
  /// The clock sync runs on: time moves only when a test moves it.
  let clock = ManualSyncClock()

  /// Adds a server at `host` that accepts `password` (as a password or an app password).
  @discardableResult
  func add(_ host: String, password: String) -> FakeMailServer {
    let server = FakeMailServer()
    entries.withLock { $0[host] = Entry(server: server, password: password) }
    return server
  }

  /// Makes the server at `host` accept `password` only, as after a password change elsewhere.
  func setPassword(_ password: String, at host: String) {
    entries.withLock { $0[host]?.password = password }
  }

  /// Makes the outgoing server at `host` accept `password` only (the incoming one keeps its
  /// own).
  func setOutgoingPassword(_ password: String, at host: String) {
    entries.withLock { $0[host]?.outgoingPassword = password }
  }

  /// Makes the server at `host` answer (`true`) or not, as when this Mac goes offline: while
  /// it does not, every sign-in there fails as one that reaches no server.
  func setAnswering(_ answering: Bool, at host: String) {
    entries.withLock { $0[host]?.answers = answering }
  }

  /// The environment on `store`, reaching these servers, with sync on the manual clock. With
  /// `syncing`, opening the model starts sync.
  func environment(
    _ store: MailAppEnvironment.StoreLocation = .inMemory, syncing: Bool = false
  ) -> MailAppEnvironment {
    var environment = MailAppEnvironment(store: store, credentialStore: credentials) {
      [self] account, credentials in
      CheckingProvider(
        host: account.incoming.host, outgoingHost: account.outgoing.host, servers: self,
        accountID: account.id, credentials: credentials, gate: signIns)
    }
    environment.clock = clock
    environment.syncPolicy = SyncPolicy(batchSize: 10)
    environment.reportBug = { Issue.record("sync bug: \($0)") }
    environment.startsSync = syncing
    return environment
  }

  /// The server at `host` and the password it accepts, looked up at each sign-in; `nil` while
  /// none answers there.
  fileprivate func entry(_ host: String) -> (server: FakeMailServer, password: String)? {
    entries.withLock { entries in
      entries[host].flatMap { $0.answers ? ($0.server, $0.password) : nil }
    }
  }

  /// The server at `host` and the password its outgoing server accepts; `nil` while none
  /// answers there.
  fileprivate func outgoingEntry(_ host: String) -> (server: FakeMailServer, password: String)? {
    entries.withLock { entries in
      entries[host].flatMap {
        $0.answers ? ($0.server, $0.outgoingPassword ?? $0.password) : nil
      }
    }
  }

  /// The server at `host`, answering or not.
  fileprivate func server(_ host: String) -> FakeMailServer? {
    entries.withLock { $0[host]?.server }
  }
}

/// A provider that signs in with the account's secret from its credential store, as the IMAP
/// provider does, and is refused unless it is the server's password. Without a server, nothing
/// answers at that host. Its outgoing server is the fake server at the outgoing host, which
/// takes the separate outgoing secret when one is stored, else the account's.
struct CheckingProvider: MailProvider {
  var filesSentMessagesItself: Bool {
    servers.server(outgoingHost).map { FakeMailProvider(server: $0).filesSentMessagesItself }
      ?? false
  }

  func submit(
    _ message: OutgoingMessageFile, envelope: SubmissionEnvelope,
    beforeCommitting: @Sendable () async throws -> Void
  ) async -> SubmissionResult {
    do throws(OutgoingFailure) {
      let server = try await signedInOutgoing()
      return await FakeMailProvider(server: server).submit(
        message, envelope: envelope, beforeCommitting: beforeCommitting)
    } catch {
      return SubmissionResult(outcome: .notSent(error), server: nil)
    }
  }

  func checkOutgoingServer() async throws(OutgoingFailure) -> OutgoingServerInfo {
    let server = try await signedInOutgoing()
    return try await FakeMailProvider(server: server).checkOutgoingServer()
  }

  /// The outgoing server, once it accepted the secret the account sends with.
  private func signedInOutgoing() async throws(OutgoingFailure) -> FakeMailServer {
    guard !outgoingHost.isEmpty else {
      throw OutgoingFailure(.notConfigured, detail: "no outgoing server is set")
    }
    guard let (server, password) = servers.outgoingEntry(outgoingHost) else {
      throw OutgoingFailure(.noAnswer(.connectFailed), detail: "no server answers at this name")
    }
    let secret: AccountSecret?
    do {
      if let separate = try await credentials.separateOutgoingSecret(for: accountID) {
        secret = separate
      } else {
        secret = try await credentials.secret(for: accountID)
      }
    } catch {
      throw OutgoingFailure(.credentialUnavailable, detail: "\(error)")
    }
    guard secret == .password(password) || secret == .appPassword(password) else {
      throw OutgoingFailure(
        .authenticationRejected, serverText: "535 authentication failed",
        detail: "the server rejected the credentials")
    }
    return server
  }

  let host: String
  let outgoingHost: String
  let servers: Servers
  let accountID: AccountID
  let credentials: any CredentialStore
  let gate: Gate

  func openSession() async throws -> any MailProviderSession {
    await gate.pass()
    guard let (server, password) = servers.entry(host) else {
      throw MailProviderError(.transient, "no server answers at this name", sessionEnded: true)
    }
    let secret = try await credentials.secret(for: accountID)
    guard secret == .password(password) || secret == .appPassword(password) else {
      throw MailProviderError(
        .authenticationRejected, "the server rejected the credentials", sessionEnded: true,
        reportedByServer: true)
    }
    return try await FakeMailProvider(server: server).openSession()
  }
}

/// An in-memory credential store that tells what it holds, and whose writes can be made to fail.
final class RecordingCredentialStore: CredentialStore {
  private let state = Mutex(
    (
      secrets: [AccountID: AccountSecret](), outgoing: [AccountID: AccountSecret](),
      failsWrites: false
    ))
  /// Every write of a secret passes it first: closed, it holds them.
  let writes = Gate()

  /// Every stored account's secret.
  var secrets: [AccountID: AccountSecret] { state.withLock { $0.secrets } }
  /// Every stored separate outgoing secret.
  var outgoingSecrets: [AccountID: AccountSecret] { state.withLock { $0.outgoing } }

  /// Makes storing secrets fail (`true`) or work again.
  func failWrites(_ fail: Bool) { state.withLock { $0.failsWrites = fail } }

  func secret(for account: AccountID) async throws -> AccountSecret? {
    state.withLock { $0.secrets[account] }
  }

  func setSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    await writes.pass()
    try state.withLock { state in
      if state.failsWrites { throw CredentialStoreError.failed("writes fail in this test") }
      state.secrets[account] = secret
    }
  }

  func deleteSecret(for account: AccountID) async throws {
    state.withLock {
      $0.secrets[account] = nil
      $0.outgoing[account] = nil
    }
  }

  func separateOutgoingSecret(for account: AccountID) async throws -> AccountSecret? {
    state.withLock { $0.outgoing[account] }
  }

  func setSeparateOutgoingSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    await writes.pass()
    try state.withLock { state in
      if state.failsWrites { throw CredentialStoreError.failed("writes fail in this test") }
      state.outgoing[account] = secret
    }
  }

  func deleteSeparateOutgoingSecret(for account: AccountID) async throws {
    state.withLock { $0.outgoing[account] = nil }
  }
}

/// Holds whoever passes it while it is closed, until it is opened; counts who arrived. Waiting
/// ignores cancellation, as a sign-in that does not notice it would.
final class Gate: Sendable {
  private struct State {
    var isClosed = false
    var arrivals = 0
    var waiting: [CheckedContinuation<Void, Never>] = []
  }

  private let state = Mutex(State())

  /// How many have arrived at the gate so far.
  var arrivals: Int { state.withLock { $0.arrivals } }

  func close() { state.withLock { $0.isClosed = true } }

  /// Opens the gate and lets everyone held through.
  func open() {
    let waiting = state.withLock { state in
      state.isClosed = false
      defer { state.waiting = [] }
      return state.waiting
    }
    for continuation in waiting { continuation.resume() }
  }

  func pass() async {
    await withCheckedContinuation { continuation in
      let passes = state.withLock { state in
        state.arrivals += 1
        if state.isClosed { state.waiting.append(continuation) }
        return !state.isClosed
      }
      if passes { continuation.resume() }
    }
  }

  /// Returns once `count` have arrived, letting other tasks run meanwhile.
  func waitForArrivals(_ count: Int) async {
    while arrivals < count { await Task.yield() }
  }
}

/// The permission bits of a file (an NSNumber on Darwin, possibly another integer type
/// elsewhere).
func permissions(atPath path: String) throws -> Int? {
  switch try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] {
  case let value as Int: value & 0o777
  case let value as UInt16: Int(value) & 0o777
  case let value as NSNumber: value.intValue & 0o777
  default: nil
  }
}

/// A temporary data directory, removed by ``remove()``.
struct TemporaryDirectory {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent(
    "MailAppModelTests-\(UUID().uuidString)", isDirectory: true)

  func remove() { try? FileManager.default.removeItem(at: url) }
}

/// A flag set once, readable from any thread.
final class Flag: Sendable {
  private let value = Mutex(false)
  func set() { value.withLock { $0 = true } }
  var isSet: Bool { value.withLock { $0 } }
}

/// Another connection (as another process would hold it) inside a write transaction on a
/// database file until ``release()``.
///
/// The transaction is held open on the other connection's own writer queue (GRDB runs a
/// write's closure there, not on a thread of Swift's cooperative pool), which waits for the
/// release there. Nothing else blocks a thread: the test is told asynchronously when the
/// transaction began, and when it ended.
final class WriteHolder: Sendable {
  /// Waited for on the other connection's writer queue only.
  private let finish: DispatchSemaphore
  /// A statement run in the transaction before it is committed; none: rolled back.
  private let committing = FinalStatement()
  /// The task holding the write; it ends once the transaction has ended.
  private let holding: Task<Void, Never>

  init(_ url: URL) async throws {
    var configuration = Configuration()
    configuration.busyMode = .timeout(60)
    let other = try DatabasePool(path: url.path, configuration: configuration)
    let finish = DispatchSemaphore(value: 0)
    self.finish = finish
    let committing = self.committing
    let (began, beginning) = AsyncStream<Bool>.makeStream()
    holding = Task {
      let began = Flag()
      try? await other.writeWithoutTransaction { db in
        // An empty write-ahead log, as after a checkpoint: opening the database then needs the
        // write lock too.
        try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        try db.execute(sql: "BEGIN IMMEDIATE")
        began.set()
        beginning.yield(true)
        finish.wait()
        if let statement = committing.statement.withLock({ $0 }) {
          try db.execute(sql: statement)
          try db.execute(sql: "COMMIT")
        } else {
          try db.execute(sql: "ROLLBACK")
        }
      }
      if !began.isSet { beginning.yield(false) }
    }
    var result = false
    for await value in began {
      result = value
      break
    }
    try #require(result, "the other connection could not begin a write transaction")
  }

  /// Ends the other connection's transaction, and returns once it has ended.
  func release() async {
    finish.signal()
    await holding.value
  }

  /// Runs `statement` in the other connection's transaction and commits it, as another
  /// process's write would; returns once the transaction has ended.
  func release(committing statement: String) async {
    committing.statement.withLock { $0 = statement }
    await release()
  }

  private final class FinalStatement: Sendable {
    let statement = Mutex<String?>(nil)
  }
}

/// How many turns of the main actor ``until(idleTurns:sourceLocation:_:)`` waits by default
/// with nothing its condition reads changing. A turn costs about 8 microseconds on an idle main
/// actor, so this is some seconds; more on a loaded run, where every turn takes longer, as does
/// the work being waited for. A wait that should end takes a few hundred turns.
let untilIdleTurns = 500_000

/// Returns once `condition` holds, checking it again only when an observed property it reads
/// changes (no clock). While nothing it reads changes, it gives the main actor up a turn at a
/// time; after `idleTurns` such turns in a row it records an issue at the caller and returns,
/// as it does when cancelled (the suite's time limit).
@MainActor
func until(
  idleTurns: Int = untilIdleTurns, sourceLocation: SourceLocation = #_sourceLocation,
  _ condition: @escaping @MainActor () -> Bool
) async {
  while !condition() {
    let changed = Flag()
    // Called once, at the first change of anything `condition` read.
    withObservationTracking {
      _ = condition()
    } onChange: {
      changed.set()
    }
    var turns = 0
    while !changed.isSet {
      if Task.isCancelled {
        Issue.record("the awaited condition never held (cancelled)", sourceLocation: sourceLocation)
        return
      }
      if turns == idleTurns {
        Issue.record(
          "the awaited condition did not hold, nothing it reads changing for \(idleTurns) turns",
          sourceLocation: sourceLocation)
        return
      }
      turns += 1
      await Task.yield()
    }
  }
}
