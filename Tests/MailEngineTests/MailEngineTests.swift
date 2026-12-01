import Foundation
import MailCredentials
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import MailSync
import Synchronization
import Testing

@testable import MailEngine

@Suite struct MailEngineVersionTests {
  @Test func versionIsSemantic() {
    let parts = MailEngine.version.split(separator: ".", omittingEmptySubsequences: false)
    #expect(parts.count == 3)
    #expect(parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) })
  }

  @Test func versionIsPreRelease() {
    #expect(MailEngine.version.hasPrefix("0."))
  }
}

/// A provider that signs in like a real one: with the secret in the credential store, which
/// must be the server's password.
struct SigningInProvider: MailProvider {
  let server: FakeMailServer
  let accountID: AccountID
  let credentials: any CredentialStore
  let password: String
  let signIns: SignInCounter

  func openSession() async throws -> any MailProviderSession {
    signIns.count()
    guard let secret = try await credentials.secret(for: accountID) else {
      throw MailProviderError(
        .credentialsMissing, "no credential for \(accountID)", sessionEnded: true)
    }
    guard secret == .password(password) else {
      throw MailProviderError(
        .authenticationRejected, "the server rejected the credentials", sessionEnded: true)
    }
    return try await FakeMailProvider(server: server).openSession()
  }
}

final class SignInCounter: Sendable {
  private let value = Mutex(0)
  func count() { value.withLock { $0 += 1 } }
  var attempts: Int { value.withLock { $0 } }
}

/// Fake servers, passwords and sign-in counters by account.
final class FakeAccounts: Sendable {
  private struct Entry {
    var server: FakeMailServer
    var password: String
    var signIns = SignInCounter()
  }

  private let entries = Mutex<[AccountID: Entry]>([:])

  func add(_ id: AccountID, server: FakeMailServer, password: String) {
    entries.withLock { $0[id] = Entry(server: server, password: password) }
  }

  func signIns(_ id: AccountID) -> Int { entries.withLock { $0[id]?.signIns.attempts ?? 0 } }

  func factory(_ credentials: any CredentialStore) -> SyncEngine.ProviderFactory {
    { [self] account in
      let entry = entries.withLock { $0[account.id]! }
      return SigningInProvider(
        server: entry.server, accountID: account.id, credentials: credentials,
        password: entry.password, signIns: entry.signIns)
    }
  }
}

private func makeAccount(_ name: String) -> Account {
  Account(
    displayName: name, emailAddress: "\(name)@example.test", providerKind: .genericIMAP,
    incoming: ServerSettings(host: "imap.example.test", port: 993, security: .tls, username: name),
    outgoing: ServerSettings(host: "smtp.example.test", port: 465, security: .tls, username: name))
}

private func makeServer(_ count: Int = 23) -> FakeMailServer {
  let server = FakeMailServer()
  server.appendMessages(count, to: "INBOX")
  server.appendMessages(4, to: "Sent")
  return server
}

/// A facade on an in-memory store with fake servers behind a sign-in check.
struct Facade {
  let database: MailDatabase
  let credentials = InMemoryCredentialStore()
  let clock = ManualSyncClock()
  let accounts = FakeAccounts()
  let engine: MailEngine

  init() throws {
    database = try MailDatabase.inMemory()
    engine = MailEngine(
      database: database, credentialStore: credentials,
      providerFactory: accounts.factory(credentials), clock: clock, random: { 0 },
      policy: SyncPolicy(batchSize: 10), reportBug: { Issue.record("bug: \($0)") })
  }

  func waitUntil(_ predicate: @escaping @Sendable (SyncStatus) -> Bool) async -> SyncStatus {
    for await status in engine.statusUpdates() where predicate(status) { return status }
    return engine.status
  }

  @discardableResult
  func waitForPasses(_ id: AccountID, _ count: Int) async -> AccountSyncStatus {
    let status = await waitUntil { ($0.accounts[id]?.finishedPasses ?? 0) >= count }
    return status.accounts[id] ?? AccountSyncStatus()
  }

  func storedCount(_ id: AccountID) async throws -> Int {
    try await database.mailboxes(of: id).reduce(0) { $0 + $1.totalCount }
  }
}

@Suite(.timeLimit(.minutes(1)))
struct MailEngineTests {
  @Test func anAddedAccountSyncsAndItsSecretStaysInTheCredentialStore() async throws {
    let facade = try Facade()
    let account = makeAccount("alice")
    facade.accounts.add(account.id, server: makeServer(), password: "correct horse")
    try await facade.engine.addAccount(account, secret: .password("correct horse"))
    try await facade.engine.start()
    let status = await facade.waitForPasses(account.id, 1)
    #expect(status.activity == .idle)
    #expect(try await facade.storedCount(account.id) == 27)
    #expect(try await facade.engine.accounts() == [account])
    #expect(try await facade.credentials.secret(for: account.id) == .password("correct horse"))
    #expect(!String(describing: facade.engine.status).contains("correct horse"))
    await facade.engine.stop()
  }

  /// A wrong password is tried once: providers lock accounts after repeated failed sign-ins.
  /// New credentials clear "needs attention".
  @Test func aRejectedPasswordWaitsForNewCredentials() async throws {
    let facade = try Facade()
    let account = makeAccount("alice")
    facade.accounts.add(account.id, server: makeServer(), password: "right-pw-5678")
    try await facade.engine.addAccount(account, secret: .password("wrong-pw-1234"))
    try await facade.engine.start()
    let failed = await facade.waitForPasses(account.id, 1)
    #expect(
      failed.activity
        == .needsAttention(
          SyncIssue(kind: .authenticationRejected, detail: "the server rejected the credentials")))
    #expect(!String(describing: facade.engine.status).contains("wrong-pw-1234"))
    #expect(!String(describing: facade.engine.status).contains("right-pw-5678"))
    #expect(facade.clock.sleeperDeadlines.isEmpty)
    for _ in 0..<20 {
      facade.clock.advance(by: .seconds(3_600))
      await Task.yield()
    }
    #expect(facade.accounts.signIns(account.id) == 1)

    try await facade.engine.updateAccount(account, secret: .password("right-pw-5678"))
    let synced = await facade.waitForPasses(account.id, 2)
    #expect(synced.activity == .idle)
    #expect(facade.accounts.signIns(account.id) == 2)
    #expect(try await facade.storedCount(account.id) == 27)
    await facade.engine.stop()
  }

  /// Settings can arrive on a device before the credential (0012).
  @Test func anAccountWithoutCredentialsNeedsAttentionUntilTheyArrive() async throws {
    let facade = try Facade()
    let account = makeAccount("alice")
    facade.accounts.add(account.id, server: makeServer(), password: "pw")
    try await facade.database.createAccount(account)
    try await facade.engine.start()
    let failed = await facade.waitForPasses(account.id, 1)
    guard case .needsAttention(let issue) = failed.activity else {
      Issue.record("expected needs attention, got \(failed.activity)")
      return
    }
    #expect(issue.kind == .credentialsMissing)
    try await facade.engine.updateAccount(account, secret: .password("pw"))
    let synced = await facade.waitForPasses(account.id, 2)
    #expect(synced.activity == .idle)
    await facade.engine.stop()
  }

  /// Removing an account mid-sync stops it promptly and leaves no rows and no secret; the
  /// other account is not disturbed.
  @Test func removingAnAccountDuringItsSyncLeavesNothingBehind() async throws {
    let facade = try Facade()
    let doomed = makeAccount("doomed")
    let kept = makeAccount("kept")
    let doomedServer = makeServer(40)
    doomedServer.hangNext(.fetchHeaders, afterElements: 2)
    facade.accounts.add(doomed.id, server: doomedServer, password: "a")
    facade.accounts.add(kept.id, server: makeServer(), password: "b")
    try await facade.engine.addAccount(doomed, secret: .password("a"))
    try await facade.engine.start()
    await doomedServer.waitForHangingCalls(1)
    // Added while the other one syncs.
    try await facade.engine.addAccount(kept, secret: .password("b"))
    #expect(try await facade.storedCount(doomed.id) == 20)

    try await facade.engine.removeAccount(doomed.id)
    #expect(doomedServer.hangingCalls == 0)
    #expect(try await facade.database.mailboxes(of: doomed.id).isEmpty)
    #expect(try await facade.engine.accounts() == [kept])
    #expect(try await facade.credentials.secret(for: doomed.id) == nil)
    #expect(facade.engine.status.accounts[doomed.id] == nil)

    _ = await facade.waitForPasses(kept.id, 1)
    let inbox = try await facade.database.unifiedMessages(role: .inbox, limit: 1_000)
    #expect(inbox.messages.count == 23)
    #expect(inbox.messages.allSatisfy { $0.accountID == kept.id })
    await facade.engine.stop()
  }
}
