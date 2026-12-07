import Foundation
import MailCredentials
import MailModel
import MailProvider
import MailProviderTestSupport
import MailSync
import Synchronization
import Testing

@testable import MailEngine
@testable import MailStore

/// Outgoing servers by host, each taking one password, and every check they were asked for.
/// A host that is not added refuses connections; a check signs in with the outgoing secret of
/// the credential store it is given, as the IMAP provider does.
final class FakeOutgoingServers: Sendable {
  struct Check: Equatable {
    var account: AccountID
    var server: ServerSettings
    var secret: AccountSecret?
  }

  private struct Host {
    var password: String
    var server: FakeMailServer
  }

  private let hosts = Mutex<[String: Host]>([:])
  private let recorded = Mutex<[Check]>([])

  /// Adds a server at `host` taking `password`; script its check failures on the result.
  @discardableResult
  func add(_ host: String, password: String) -> FakeMailServer {
    let server = FakeMailServer()
    hosts.withLock { $0[host] = Host(password: password, server: server) }
    return server
  }

  var checks: [Check] { recorded.withLock { $0 } }

  var factory: MailEngine.CheckingProviderFactory {
    { [self] account, store in
      OutgoingCheckingProvider(servers: self, account: account, store: store)
    }
  }

  fileprivate func check(_ account: Account, store: any CredentialStore)
    async throws(OutgoingFailure) -> OutgoingServerInfo
  {
    let secret: AccountSecret?
    do {
      secret = try await store.outgoingSecret(for: account.id)
    } catch {
      throw OutgoingFailure(.credentialsMissing, detail: "the outgoing credential: \(error)")
    }
    recorded.withLock {
      $0.append(Check(account: account.id, server: account.outgoing, secret: secret))
    }
    guard let host = hosts.withLock({ $0[account.outgoing.host] }) else {
      throw OutgoingFailure(.noAnswer(.connectFailed), detail: "connection refused")
    }
    guard let secret else {
      throw OutgoingFailure(.credentialsMissing, detail: "no credential")
    }
    guard secret == .password(host.password) else {
      throw OutgoingFailure(
        .authenticationRejected, serverText: "535 5.7.8 Authentication failed",
        detail: "the outgoing server, at AUTH: 535 5.7.8 Authentication failed")
    }
    return try await FakeMailProvider(server: host.server).checkOutgoingServer()
  }
}

/// A provider that only checks outgoing servers.
private struct OutgoingCheckingProvider: MailProvider {
  let servers: FakeOutgoingServers
  let account: Account
  let store: any CredentialStore

  var filesSentMessagesItself: Bool { false }

  func openSession() async throws -> any MailProviderSession {
    throw MailProviderError(
      .permanent, "a check of the outgoing server opens no session", sessionEnded: true)
  }

  func submit(
    _ message: OutgoingMessageFile, envelope: SubmissionEnvelope,
    beforeCommitting: @Sendable () async throws -> Void
  ) async -> SubmissionResult {
    Issue.record("a check of the outgoing server submitted a message")
    let failure = OutgoingFailure(.invalidRequest, detail: "not here")
    return SubmissionResult(outcome: .notSent(failure), server: nil)
  }

  func checkOutgoingServer() async throws(OutgoingFailure) -> OutgoingServerInfo {
    try await servers.check(account, store: store)
  }
}

/// An in-memory credential store that calls `beforeWrite` before each write and can make its
/// writes fail.
final class WatchedCredentialStore: CredentialStore {
  let stored = InMemoryCredentialStore()
  private let hook = Mutex<(@Sendable (String) async -> Void)?>(nil)
  private let failing = Mutex(false)
  private let writes = Mutex<[String]>([])

  /// Runs `hook` with the write's name before each write.
  func beforeWrite(_ hook: (@Sendable (String) async -> Void)?) {
    self.hook.withLock { $0 = hook }
  }

  /// Makes every write fail (`true`) or work again.
  func failWrites(_ fail: Bool) { failing.withLock { $0 = fail } }

  /// The writes so far, by name, failed ones included.
  var writeLog: [String] { writes.withLock { $0 } }

  private func write(_ name: String) async throws {
    writes.withLock { $0.append(name) }
    await hook.withLock({ $0 })?(name)
    if failing.withLock({ $0 }) { throw CredentialStoreError.temporarilyUnavailable("locked") }
  }

  func secret(for account: AccountID) async throws -> AccountSecret? {
    try await stored.secret(for: account)
  }

  func setSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    try await write("setSecret")
    try await stored.setSecret(secret, for: account)
  }

  func deleteSecret(for account: AccountID) async throws {
    try await write("deleteSecret")
    try await stored.deleteSecret(for: account)
  }

  func separateOutgoingSecret(for account: AccountID) async throws -> AccountSecret? {
    try await stored.separateOutgoingSecret(for: account)
  }

  func setSeparateOutgoingSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    try await write("setSeparateOutgoingSecret")
    try await stored.setSeparateOutgoingSecret(secret, for: account)
  }

  func deleteSeparateOutgoingSecret(for account: AccountID) async throws {
    try await write("deleteSeparateOutgoingSecret")
    try await stored.deleteSeparateOutgoingSecret(for: account)
  }
}

/// An engine on an in-memory store with two accounts, `a` and `b`, each with its own incoming
/// password and outgoing server.
private struct OutgoingFixture {
  let database: MailDatabase
  /// Every account the sync made a provider for, the last one per account being the settings
  /// its sync uses.
  let synced: SyncedAccounts
  let credentials = WatchedCredentialStore()
  let servers = FakeOutgoingServers()
  let engine: MailEngine
  let a: Account
  let b: Account

  init() async throws {
    database = try MailDatabase.inMemory()
    let synced = SyncedAccounts()
    self.synced = synced
    engine = MailEngine(
      database: database, credentialStore: credentials,
      providerFactory: { account in
        synced.record(account)
        return FakeMailProvider(server: FakeMailServer())
      },
      clock: ManualSyncClock(), reportBug: { Issue.record("bug: \($0)") })
    a = Self.account("a")
    b = Self.account("b")
    try await engine.addAccount(a, secret: .password("in-a"))
    try await engine.addAccount(b, secret: .password("in-b"))
  }

  static func account(_ name: String) -> Account {
    Account(
      displayName: name, emailAddress: "\(name)@example.test", providerKind: .genericIMAP,
      incoming: ServerSettings(
        host: "imap.example.test", port: 993, security: .tls, username: name),
      outgoing: ServerSettings(
        host: "smtp-\(name).example.test", port: 465, security: .tls, username: name))
  }

  func stored(_ id: AccountID) async throws -> Account {
    try #require(try await database.accounts().first { $0.id == id })
  }

  @discardableResult
  func set(
    _ server: ServerSettings, _ password: OutgoingPassword = .unchanged, for id: AccountID
  ) async throws -> OutgoingServerInfo {
    try await engine.setOutgoingServer(
      server, password: password, for: id, checkingWith: servers.factory)
  }
}

/// The accounts a sync made providers for.
private final class SyncedAccounts: Sendable {
  private let accounts = Mutex<[Account]>([])

  func record(_ account: Account) { accounts.withLock { $0.append(account) } }

  /// The settings the sync of account `id` uses now.
  func last(_ id: AccountID) -> Account? { accounts.withLock { $0.last { $0.id == id } } }
}

private func server(_ host: String, port: Int = 587, security: ConnectionSecurity = .startTLS)
  -> ServerSettings
{
  ServerSettings(host: host, port: port, security: security, username: "user-at-\(host)")
}

@Suite(.timeLimit(.minutes(1)))
struct MailEngineOutgoingTests {
  @Test func aPassedCheckSavesTheSettingsAndTheSizeLimitOfThatAccountOnly() async throws {
    let fixture = try await OutgoingFixture()
    fixture.servers.add("smtp.new.test", password: "in-b")
    let new = server("smtp.new.test")
    let writesBefore = fixture.credentials.writeLog

    let info = try await fixture.set(new, for: fixture.b.id)

    #expect(info == FakeMailServer.defaultOutgoingInfo)
    #expect(try await fixture.stored(fixture.b.id).outgoing == new)
    #expect(try await fixture.stored(fixture.a.id) == fixture.a)
    // Checked with the new settings and the password it sends with (its account's).
    #expect(
      fixture.servers.checks == [
        .init(account: fixture.b.id, server: new, secret: .password("in-b"))
      ])
    let limit = try await fixture.database.sentSettings(of: fixture.b.id).outgoingSizeLimit
    #expect(limit == Int64(FakeMailServer.defaultOutgoingInfo.sizeLimit!))
    #expect(try await fixture.database.sentSettings(of: fixture.a.id).outgoingSizeLimit == nil)
    // Nothing was written to the credential store: the password did not change.
    #expect(fixture.credentials.writeLog == writesBefore)
    #expect(try await fixture.credentials.separateOutgoingSecret(for: fixture.b.id) == nil)
  }

  @Test func aFailedCheckSavesNothingAndKeepsTheReason() async throws {
    let fixture = try await OutgoingFixture()
    let id = fixture.a.id
    let old = server("smtp.old.test")
    fixture.servers.add("smtp.old.test", password: "out-old")
    try await fixture.set(old, .separate(.password("out-old")), for: id)
    let hold = SendFailure(reason: .authenticationRejected, message: "535")
    try await fixture.database.holdSending(of: id, hold, at: Date(timeIntervalSince1970: 0))
    let before = try await fixture.stored(id)
    let sentBefore = try await fixture.database.sentSettings(of: id)
    let writesBefore = fixture.credentials.writeLog

    let host = fixture.servers.add("smtp.new.test", password: "out-new")
    let scripted: [OutgoingFailure] = [
      OutgoingFailure(.noAnswer(.timedOut), detail: "timed out"),
      OutgoingFailure(.noAnswer(.secureConnectionFailed), detail: "certificate"),
      OutgoingFailure(.notOffered(.secureConnectionUpgrade), detail: "no STARTTLS"),
      OutgoingFailure(.notOffered(.signInMethod(offered: ["CRAM-MD5"])), detail: "no AUTH"),
      OutgoingFailure(.refused(temporary: true), serverText: "421 busy", detail: "421 busy"),
      OutgoingFailure(.refused(temporary: false), serverText: "554 no", detail: "554 no"),
      OutgoingFailure(.notConfigured, detail: "OAuth"),
      OutgoingFailure(.credentialUnavailable, detail: "locked"),
    ]
    var cases: [(ServerSettings, OutgoingPassword, OutgoingFailure.Reason)] = scripted.map {
      (server("smtp.new.test"), .separate(.password("out-new")), $0.reason)
    }
    for failure in scripted { host.failOutgoingCheckNext(failure) }
    cases += [
      // A wrong password, a server that cannot be reached, the account's password refused.
      (server("smtp.new.test"), .separate(.password("wrong")), .authenticationRejected),
      (server("smtp.down.test"), .separate(.password("out-new")), .noAnswer(.connectFailed)),
      (server("smtp.new.test"), .sameAsIncoming, .authenticationRejected),
      (server("smtp.new.test"), .unchanged, .authenticationRejected),
    ]

    for (settings, password, reason) in cases {
      await #expect {
        try await fixture.set(settings, password, for: id)
      } throws: { error in
        (error as? OutgoingFailure)?.reason == reason
      }
      #expect(try await fixture.stored(id) == before, "\(reason)")
      #expect(
        try await fixture.credentials.separateOutgoingSecret(for: id) == .password("out-old"),
        "\(reason)")
      #expect(try await fixture.credentials.secret(for: id) == .password("in-a"), "\(reason)")
      #expect(try await fixture.database.sentSettings(of: id) == sentBefore, "\(reason)")
    }
    #expect(fixture.credentials.writeLog == writesBefore)
    #expect(try await fixture.stored(fixture.b.id) == fixture.b)
  }

  @Test func aSeparateSecretIsStoredReplacedAndRemoved() async throws {
    let fixture = try await OutgoingFixture()
    let id = fixture.a.id
    let host = server("smtp.new.test")
    fixture.servers.add("smtp.new.test", password: "out-1")

    try await fixture.set(host, .separate(.password("out-1")), for: id)
    #expect(try await fixture.credentials.separateOutgoingSecret(for: id) == .password("out-1"))
    #expect(try await fixture.credentials.secret(for: id) == .password("in-a"))

    // The same server takes another password now: replaced.
    fixture.servers.add("smtp.new.test", password: "out-2")
    try await fixture.set(host, .separate(.password("out-2")), for: id)
    #expect(try await fixture.credentials.separateOutgoingSecret(for: id) == .password("out-2"))

    // Unchanged: checked with the stored separate secret, which stays.
    try await fixture.set(host, for: id)
    #expect(fixture.servers.checks.last?.secret == .password("out-2"))
    #expect(try await fixture.credentials.separateOutgoingSecret(for: id) == .password("out-2"))

    // Back to the account's password: checked with it, then the separate one is removed.
    fixture.servers.add("smtp.new.test", password: "in-a")
    try await fixture.set(host, .sameAsIncoming, for: id)
    #expect(fixture.servers.checks.last?.secret == .password("in-a"))
    #expect(try await fixture.credentials.separateOutgoingSecret(for: id) == nil)
    #expect(try await fixture.credentials.outgoingSecret(for: id) == .password("in-a"))
    #expect(try await fixture.credentials.secret(for: id) == .password("in-a"))
    #expect(try await fixture.stored(id).outgoing == host)
    // The other account was never touched.
    #expect(try await fixture.credentials.separateOutgoingSecret(for: fixture.b.id) == nil)
    #expect(try await fixture.stored(fixture.b.id) == fixture.b)
  }

  @Test func oneAccountsCheckFailsWhileTheOtherIsSet() async throws {
    let fixture = try await OutgoingFixture()
    let gate = fixture.servers.add("smtp.shared.test", password: "out-shared")
    // a's check gets no answer until it is cancelled, while b's change waits for its turn (the
    // engine runs one account operation at a time).
    gate.hangNext(.checkOutgoingServer)
    let shared = server("smtp.shared.test")

    let failing = Task {
      try await fixture.set(shared, .separate(.password("out-shared")), for: fixture.a.id)
    }
    await gate.waitForHangingCalls(1)
    let succeeding = Task {
      try await fixture.set(shared, .separate(.password("out-shared")), for: fixture.b.id)
    }
    await fixture.engine.lifecycle.waitUntilWaiting(1)
    failing.cancel()
    await #expect {
      try await failing.value
    } throws: { error in
      (error as? OutgoingFailure)?.reason == .noAnswer(.cancelled)
    }
    _ = try await succeeding.value

    #expect(try await fixture.stored(fixture.a.id) == fixture.a)
    #expect(try await fixture.credentials.separateOutgoingSecret(for: fixture.a.id) == nil)
    #expect(try await fixture.stored(fixture.b.id).outgoing == shared)
    #expect(
      try await fixture.credentials.separateOutgoingSecret(for: fixture.b.id)
        == .password("out-shared"))
  }

  /// Between the writes, the store never holds a server with a password not checked against it.
  @Test func theOldServerIsUnsetWhileThePasswordChanges() async throws {
    let fixture = try await OutgoingFixture()
    let id = fixture.a.id
    fixture.servers.add("smtp.new.test", password: "out-new")
    let database = fixture.database
    let seen = Mutex<[ServerSettings]>([])
    fixture.credentials.beforeWrite { _ in
      let outgoing = try? await database.accounts().first { $0.id == id }?.outgoing
      if let outgoing { seen.withLock { $0.append(outgoing) } }
    }

    // Another server and a new password: unset while the password is written.
    try await fixture.set(server("smtp.new.test"), .separate(.password("out-new")), for: id)
    #expect(seen.withLock { $0 } == [ProviderPreset.notSet(username: "a")])
    #expect(try await fixture.stored(id).outgoing == server("smtp.new.test"))

    // The same server with another password: nothing to unset.
    seen.withLock { $0 = [] }
    fixture.servers.add("smtp.new.test", password: "out-newer")
    try await fixture.set(server("smtp.new.test"), .separate(.password("out-newer")), for: id)
    #expect(seen.withLock { $0 } == [server("smtp.new.test")])

    // Back to the account's password on another server: unset while the secret is removed.
    seen.withLock { $0 = [] }
    fixture.servers.add("smtp.other.test", password: "in-a")
    try await fixture.set(server("smtp.other.test"), .sameAsIncoming, for: id)
    #expect(seen.withLock { $0 } == [ProviderPreset.notSet(username: "user-at-smtp.new.test")])
    #expect(try await fixture.stored(id).outgoing == server("smtp.other.test"))
  }

  @Test func aPasswordThatCannotBeStoredRestoresTheSettings() async throws {
    let fixture = try await OutgoingFixture()
    let id = fixture.a.id
    fixture.servers.add("smtp.new.test", password: "out-new")
    fixture.credentials.failWrites(true)

    await #expect(throws: CredentialStoreError.self) {
      try await fixture.set(server("smtp.new.test"), .separate(.password("out-new")), for: id)
    }
    #expect(try await fixture.stored(id) == fixture.a)
    #expect(try await fixture.credentials.separateOutgoingSecret(for: id) == nil)
    #expect(try await fixture.database.sentSettings(of: id).outgoingSizeLimit == nil)

    fixture.servers.add("smtp.incoming-password.test", password: "in-a")
    await #expect(throws: CredentialStoreError.self) {
      try await fixture.set(server("smtp.incoming-password.test"), .sameAsIncoming, for: id)
    }
    #expect(try await fixture.stored(id) == fixture.a)
  }

  /// When a write after the password's fails, the error is thrown and the account's sync is
  /// told what the store holds then: never the old server once the new password is stored.
  @Test func aLateFailureLeavesTheSyncWithWhatTheStoreHolds() async throws {
    let fixture = try await OutgoingFixture()
    let id = fixture.a.id
    fixture.servers.add("smtp.fail.test", password: "out-new")
    fixture.servers.add("smtp.limit.test", password: "out-newer")
    try await fixture.database.writer.write { db in
      try db.execute(
        sql: """
          CREATE TRIGGER failingServer BEFORE UPDATE ON account
          WHEN NEW.outgoingHost = 'smtp.fail.test'
          BEGIN SELECT RAISE(ABORT, 'refused for the test'); END;
          CREATE TRIGGER failingLimit BEFORE UPDATE ON accountSending
          WHEN NEW.outgoingSizeLimit IS NOT OLD.outgoingSizeLimit
          BEGIN SELECT RAISE(ABORT, 'refused for the test'); END
          """)
    }
    #expect(fixture.synced.last(id) == fixture.a)

    // Step 3 fails: the old server was unset and the new password stored.
    await #expect(throws: (any Error).self) {
      try await fixture.set(server("smtp.fail.test"), .separate(.password("out-new")), for: id)
    }
    var stored = try await fixture.stored(id)
    #expect(stored.outgoing == ProviderPreset.notSet(username: "a"))
    #expect(try await fixture.credentials.separateOutgoingSecret(for: id) == .password("out-new"))
    #expect(fixture.synced.last(id) == stored)

    // Step 4 fails: the new settings and password are stored.
    await #expect(throws: (any Error).self) {
      try await fixture.set(
        server("smtp.limit.test"), .separate(.password("out-newer")), for: id)
    }
    stored = try await fixture.stored(id)
    #expect(stored.outgoing == server("smtp.limit.test"))
    #expect(
      try await fixture.credentials.separateOutgoingSecret(for: id) == .password("out-newer"))
    #expect(try await fixture.database.sentSettings(of: id).outgoingSizeLimit == nil)
    #expect(fixture.synced.last(id) == stored)
    // The other account's sync was not touched.
    #expect(fixture.synced.last(fixture.b.id) == fixture.b)
  }

  @Test func aPassedCheckReleasesTheSendingHoldAndRecordsAMissingLimit() async throws {
    let fixture = try await OutgoingFixture()
    let id = fixture.a.id
    let host = fixture.servers.add("smtp.new.test", password: "in-a")
    try await fixture.database.setOutgoingSizeLimit(1_000, for: id)
    let hold = SendFailure(reason: .authenticationRejected, message: "535")
    try await fixture.database.holdSending(of: id, hold, at: Date(timeIntervalSince1970: 0))
    try await fixture.database.holdSending(
      of: fixture.b.id, hold, at: Date(timeIntervalSince1970: 0))
    host.setOutgoingInfo(
      OutgoingServerInfo(sizeLimit: nil, acceptsNonASCIIAddresses: false, accepts8BitContent: true))

    try await fixture.set(server("smtp.new.test"), for: id)

    let settings = try await fixture.database.sentSettings(of: id)
    #expect(settings.hold == nil)
    #expect(settings.outgoingSizeLimit == nil)
    #expect(try await fixture.database.sentSettings(of: fixture.b.id).hold != nil)
  }

  @Test func anAccountThatIsNotStoredIsNotFoundAndNothingIsChecked() async throws {
    let fixture = try await OutgoingFixture()
    fixture.servers.add("smtp.new.test", password: "x")
    let missing = AccountID()
    let writesBefore = fixture.credentials.writeLog
    await #expect(throws: MailStoreError.accountNotFound(missing)) {
      try await fixture.set(server("smtp.new.test"), .separate(.password("x")), for: missing)
    }
    #expect(fixture.servers.checks.isEmpty)
    #expect(fixture.credentials.writeLog == writesBefore)
  }
}
