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

/// An in-memory credential store whose writes can be made to fail.
final class ScriptedCredentialStore: CredentialStore {
  private let stored = InMemoryCredentialStore()
  private let failures = Mutex((set: false, delete: false))

  /// Makes storing secrets fail (`true`) or work again.
  func failSetting(_ fail: Bool) { failures.withLock { $0.set = fail } }
  /// Makes deleting secrets fail (`true`) or work again.
  func failDeleting(_ fail: Bool) { failures.withLock { $0.delete = fail } }

  func secret(for account: AccountID) async throws -> AccountSecret? {
    try await stored.secret(for: account)
  }

  func setSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    if failures.withLock({ $0.set }) { throw CredentialStoreError.temporarilyUnavailable("locked") }
    try await stored.setSecret(secret, for: account)
  }

  func deleteSecret(for account: AccountID) async throws {
    if failures.withLock({ $0.delete }) {
      throw CredentialStoreError.temporarilyUnavailable("locked")
    }
    try await stored.deleteSecret(for: account)
  }

  func separateOutgoingSecret(for account: AccountID) async throws -> AccountSecret? {
    try await stored.separateOutgoingSecret(for: account)
  }

  func setSeparateOutgoingSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    if failures.withLock({ $0.set }) { throw CredentialStoreError.temporarilyUnavailable("locked") }
    try await stored.setSeparateOutgoingSecret(secret, for: account)
  }

  func deleteSeparateOutgoingSecret(for account: AccountID) async throws {
    if failures.withLock({ $0.delete }) {
      throw CredentialStoreError.temporarilyUnavailable("locked")
    }
    try await stored.deleteSeparateOutgoingSecret(for: account)
  }
}

final class Flag: Sendable {
  private let value = Mutex(false)
  func set() { value.withLock { $0 = true } }
  var isSet: Bool { value.withLock { $0 } }
}

/// Nothing happens however far the clock moves: the account's task waits for a request only
/// (no timer on the clock), so it signs in no more. Deterministic: it waits until the task
/// waits, never for time, and a clock without sleepers wakes nothing.
func expectNoSignIn(
  _ facade: Facade, _ id: AccountID, signIns: Int,
  sourceLocation: SourceLocation = #_sourceLocation
) async {
  #expect(
    await facade.engine.sync.waitsForARequestOnly(id), "a timer is set",
    sourceLocation: sourceLocation)
  #expect(facade.clock.sleeperDeadlines.isEmpty, sourceLocation: sourceLocation)
  facade.clock.advance(by: .seconds(20 * 3_600))
  #expect(facade.accounts.signIns(id) == signIns, sourceLocation: sourceLocation)
}

/// A facade on an in-memory store with fake servers behind a sign-in check.
struct Facade {
  let database: MailDatabase
  let credentials = ScriptedCredentialStore()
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
    await expectNoSignIn(facade, account.id, signIns: 1)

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

// MARK: - Accounts, secrets and order

@Suite(.timeLimit(.minutes(1)))
struct AccountLifecycleTests {
  /// Adding an account with an identifier in use fails before the existing account's secret
  /// is touched (with iCloud Keychain, losing it would reach every device).
  @Test func addingAnAccountWhoseIdentifierIsInUseKeepsTheExistingSecret() async throws {
    let facade = try Facade()
    let account = makeAccount("alice")
    facade.accounts.add(account.id, server: makeServer(), password: "first")
    try await facade.engine.addAccount(account, secret: .password("first"))
    var impostor = makeAccount("mallory")
    impostor.id = account.id
    await #expect(throws: (any Error).self) {
      try await facade.engine.addAccount(impostor, secret: .password("second"))
    }
    #expect(try await facade.credentials.secret(for: account.id) == .password("first"))
    #expect(try await facade.engine.accounts() == [account])
    try await facade.engine.start()
    #expect(await facade.waitForPasses(account.id, 1).activity == .idle)
    await facade.engine.stop()
  }

  @Test func anAccountWhoseSecretCannotBeStoredIsNotAdded() async throws {
    let facade = try Facade()
    let account = makeAccount("alice")
    facade.accounts.add(account.id, server: makeServer(), password: "pw")
    facade.credentials.failSetting(true)
    await #expect(throws: CredentialStoreError.self) {
      try await facade.engine.addAccount(account, secret: .password("pw"))
    }
    #expect(try await facade.engine.accounts().isEmpty)
    #expect(await facade.engine.sync.accountIDs.isEmpty)
    #expect(facade.engine.status.accounts.isEmpty)

    // It can be added once the credential store works.
    facade.credentials.failSetting(false)
    try await facade.engine.addAccount(account, secret: .password("pw"))
    try await facade.engine.start()
    #expect(await facade.waitForPasses(account.id, 1).activity == .idle)
    await facade.engine.stop()
  }

  /// An update whose secret cannot be stored keeps the new settings and the old secret, and
  /// does not try the old secret again.
  @Test func anUpdateWhoseSecretCannotBeStoredDoesNotRetryTheOldSecret() async throws {
    let facade = try Facade()
    let account = makeAccount("alice")
    facade.accounts.add(account.id, server: makeServer(), password: "right")
    try await facade.engine.addAccount(account, secret: .password("wrong"))
    try await facade.engine.start()
    _ = await facade.waitForPasses(account.id, 1)
    #expect(facade.accounts.signIns(account.id) == 1)

    var renamed = account
    renamed.displayName = "Alice at work"
    facade.credentials.failSetting(true)
    await #expect(throws: CredentialStoreError.self) {
      try await facade.engine.updateAccount(renamed, secret: .password("right"))
    }
    #expect(try await facade.engine.accounts() == [renamed])
    #expect(try await facade.credentials.secret(for: account.id) == .password("wrong"))
    await expectNoSignIn(facade, account.id, signIns: 1)

    facade.credentials.failSetting(false)
    try await facade.engine.updateAccount(renamed, secret: .password("right"))
    #expect(await facade.waitForPasses(account.id, 2).activity == .idle)
    await facade.engine.stop()
  }

  /// When the secret cannot be deleted, the account is gone all the same and stays gone; removing
  /// it again deletes the secret.
  @Test func aSecretThatCannotBeDeletedResurrectsNothing() async throws {
    let facade = try Facade()
    let account = makeAccount("alice")
    facade.accounts.add(account.id, server: makeServer(), password: "pw")
    try await facade.engine.addAccount(account, secret: .password("pw"))
    try await facade.engine.start()
    _ = await facade.waitForPasses(account.id, 1)

    facade.credentials.failDeleting(true)
    await #expect(throws: CredentialStoreError.self) {
      try await facade.engine.removeAccount(account.id)
    }
    #expect(try await facade.engine.accounts().isEmpty)
    #expect(await facade.engine.sync.accountIDs.isEmpty)
    #expect(facade.engine.status.accounts[account.id] == nil)
    await facade.engine.stop()
    try await facade.engine.start()
    #expect(await facade.engine.sync.accountIDs.isEmpty)

    facade.credentials.failDeleting(false)
    try await facade.engine.removeAccount(account.id)
    #expect(try await facade.credentials.secret(for: account.id) == nil)
    await facade.engine.stop()
  }

  /// Removing an account removes its separate outgoing secret with its secret, also after a
  /// failed attempt; the other account keeps both of its own.
  @Test func removingAnAccountRemovesItsSeparateOutgoingSecret() async throws {
    let facade = try Facade()
    let doomed = makeAccount("doomed")
    let kept = makeAccount("kept")
    for (account, password) in [(doomed, "in-a"), (kept, "in-b")] {
      facade.accounts.add(account.id, server: makeServer(), password: password)
      try await facade.engine.addAccount(account, secret: .password(password))
    }
    try await facade.credentials.setSeparateOutgoingSecret(.password("out-a"), for: doomed.id)
    try await facade.credentials.setSeparateOutgoingSecret(.password("out-b"), for: kept.id)

    facade.credentials.failDeleting(true)
    await #expect(throws: CredentialStoreError.self) {
      try await facade.engine.removeAccount(doomed.id)
    }
    facade.credentials.failDeleting(false)
    try await facade.engine.removeAccount(doomed.id)
    #expect(try await facade.credentials.secret(for: doomed.id) == nil)
    #expect(try await facade.credentials.separateOutgoingSecret(for: doomed.id) == nil)
    #expect(try await facade.credentials.outgoingSecret(for: doomed.id) == nil)
    #expect(try await facade.credentials.secret(for: kept.id) == .password("in-b"))
    #expect(try await facade.credentials.outgoingSecret(for: kept.id) == .password("out-b"))
    #expect(try await facade.engine.accounts() == [kept])
  }

  /// A start while a removal waits for the account's session to close does not bring the
  /// account back: once the removal returns, no task, status or row of it is left.
  @Test func aStartWhileARemovalWaitsDoesNotBringTheAccountBack() async throws {
    let facade = try Facade()
    let doomed = makeAccount("doomed")
    let server = makeServer(40)
    server.hangNext(.fetchHeaders, afterElements: 1)
    facade.accounts.add(doomed.id, server: server, password: "pw")
    try await facade.engine.addAccount(doomed, secret: .password("pw"))
    try await facade.engine.start()
    await server.waitForHangingCalls(1)
    server.holdCloses()

    let removing = Task { try await facade.engine.removeAccount(doomed.id) }
    await server.waitForHeldCloses(1)
    let started = Flag()
    let starting = Task {
      try await facade.engine.start()
      started.set()
    }
    // The start waits for the removal, its turn in the engine's lifecycle queue.
    await facade.engine.lifecycle.waitUntilWaiting(1)
    #expect(!started.isSet)
    server.releaseCloses()
    try await removing.value
    try await starting.value

    #expect(await facade.engine.sync.accountIDs.isEmpty)
    #expect(facade.engine.status.accounts[doomed.id] == nil)
    #expect(try await facade.engine.accounts().isEmpty)
    #expect(try await facade.database.mailboxes(of: doomed.id).isEmpty)
    #expect(try await facade.credentials.secret(for: doomed.id) == nil)
    // No task of the account is left, and no timer: the clock wakes nothing.
    #expect(facade.clock.sleeperDeadlines.isEmpty)
    let signIns = facade.accounts.signIns(doomed.id)
    facade.clock.advance(by: .seconds(20 * 3_600))
    #expect(facade.accounts.signIns(doomed.id) == signIns)
    await facade.engine.stop()
  }

  /// An app that stops the engine in the background and starts it in the foreground does not
  /// try a rejected password again on each start.
  @Test func aRejectedPasswordIsNotRetriedByRestarts() async throws {
    let facade = try Facade()
    let account = makeAccount("alice")
    facade.accounts.add(account.id, server: makeServer(), password: "right")
    try await facade.engine.addAccount(account, secret: .password("wrong"))
    try await facade.engine.start()
    _ = await facade.waitForPasses(account.id, 1)
    for _ in 0..<3 {
      await facade.engine.stop()
      try await facade.engine.start()
      _ = await facade.waitUntil {
        if case .needsAttention = $0.accounts[account.id]?.activity { return true }
        return false
      }
      // Woken by the sync of every account, the task waits for a request again.
      await facade.engine.syncNow()
      #expect(await facade.engine.sync.waitsForARequestOnly(account.id))
    }
    #expect(facade.accounts.signIns(account.id) == 1)
    await facade.engine.syncNow(account.id)
    _ = await facade.waitForPasses(account.id, 2)
    #expect(facade.accounts.signIns(account.id) == 2)
    await facade.engine.stop()
  }
}
