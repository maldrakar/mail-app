import Foundation
import MailCredentials
import MailEngine
import MailModel
import MailProvider
import MailProviderIMAP
import MailStore
import MailSync
import Synchronization
import Testing

/// The engine against the real test server through the IMAP provider, run by
/// `scripts/integration.sh`. Skipped when its environment variables are absent.
///
/// Serialized: tests change the server's mailboxes and one kills its IMAP sessions. Each test
/// uses its own engine and store, so each first syncs every mailbox of the accounts it uses
/// (including those earlier suites left behind), and compares every one with the server.
@Suite(
  .serialized, .timeLimit(.minutes(5)),
  .enabled(if: EngineTestServer.isAvailable, "needs the MAIL_TEST_* environment"))
struct EngineServerTests {
  private var server: EngineTestServer { EngineTestServer.current! }

  /// An engine on a store file of its own, with observed IMAP providers.
  private struct Setup {
    let engine: MailEngine
    let credentials: InMemoryCredentialStore
    let observers: [AccountID: ProviderObserver]
    let storeURL: URL
  }

  private static let policy = SyncPolicy(
    batchSize: 200, retryBaseDelay: .milliseconds(200), retryMaximumDelay: .seconds(2),
    periodicInterval: .seconds(3_600))

  private func setUp(
    _ accounts: [(Account, String)], storeURL: URL? = nil,
    credentials: InMemoryCredentialStore? = nil
  ) async throws -> Setup {
    let url =
      storeURL
      ?? FileManager.default.temporaryDirectory.appendingPathComponent(
        "engine-\(UUID().uuidString)/mail.sqlite")
    let database = try MailDatabase.open(at: url)
    let credentials = credentials ?? InMemoryCredentialStore()
    var observers: [AccountID: ProviderObserver] = [:]
    for (account, _) in accounts { observers[account.id] = ProviderObserver() }
    let imap = MailEngine.imapProviderFactory(
      credentialStore: credentials,
      options: IMAPProvider.Options(
        connectTimeout: .seconds(10), commandInactivityTimeout: .seconds(30)))
    let watched = observers
    let engine = MailEngine(
      database: database, credentialStore: credentials,
      providerFactory: { account in
        ObservedProvider(base: imap(account), observer: watched[account.id]!)
      },
      policy: Self.policy)
    for (account, password) in accounts {
      if try await database.accounts().contains(where: { $0.id == account.id }) {
        try await credentials.setSecret(.password(password), for: account.id)
      } else {
        try await engine.addAccount(account, secret: .password(password))
      }
    }
    return Setup(engine: engine, credentials: credentials, observers: observers, storeURL: url)
  }

  private func waitUntil(
    _ engine: MailEngine, _ predicate: @escaping @Sendable (SyncStatus) -> Bool
  ) async -> SyncStatus {
    for await status in engine.statusUpdates() where predicate(status) { return status }
    return engine.status
  }

  @discardableResult
  private func waitForPasses(_ engine: MailEngine, _ account: AccountID, _ count: Int) async
    -> AccountSyncStatus
  {
    let status = await waitUntil(engine) { ($0.accounts[account]?.finishedPasses ?? 0) >= count }
    return status.accounts[account] ?? AccountSyncStatus()
  }

  /// Every mailbox with messages on the server is stored with exactly its UIDs, and nothing
  /// else is stored. For the mailboxes in `withFlags`, flags and keywords are compared too.
  private func expectMatchesServer(
    _ engine: MailEngine, _ account: AccountID, _ user: EngineTestServer.User,
    withFlags: Set<String> = [], sourceLocation: SourceLocation = #_sourceLocation
  ) async throws {
    let contents = try server.contents(of: user)
    let summaries = try await engine.database.mailboxes(of: account)
    let stored = Set(summaries.map(\.mailbox.path))
    for (path, messages) in contents where !messages.isEmpty {
      #expect(stored.contains(path), "\(path) is not stored", sourceLocation: sourceLocation)
    }
    for summary in summaries {
      let path = summary.mailbox.path
      // Absent from the fetch: the mailbox holds no messages.
      let expected = contents[path] ?? [:]
      let uids = MessageUIDSet(try await engine.database.storedUIDRanges(in: summary.id))
      #expect(
        uids == MessageUIDSet(uids: expected.keys), "UIDs of \(path)",
        sourceLocation: sourceLocation)
      #expect(summary.totalCount == expected.count, "\(path)", sourceLocation: sourceLocation)
      let state = try await engine.database.syncState(of: summary.id)
      #expect(state.progressCursor == nil, "\(path)", sourceLocation: sourceLocation)
      guard withFlags.contains(path) else { continue }
      let page = try await engine.database.messages(in: summary.id, limit: 1_000_000)
      for message in page.messages {
        let onServer = expected[message.header.uid]
        #expect(
          onServer?.flags == message.header.flags && onServer?.keywords == message.header.keywords,
          "flags of \(path) UID \(message.header.uid)", sourceLocation: sourceLocation)
      }
    }
  }

  // MARK: Tests

  @Test func twoAccountsFirstSyncAtOnce() async throws {
    let aliceBox = EngineTestServer.uniqueMailbox("EngineBig")
    let bobBox = EngineTestServer.uniqueMailbox("EngineBig")
    try server.writeMessages(to: aliceBox, of: server.alice, count: 3_000)
    try server.writeMessages(to: bobBox, of: server.bob, count: 2_000)
    let alice = server.account(server.alice)
    let bob = server.account(server.bob)
    let setup = try await setUp([(alice, server.alice.password), (bob, server.bob.password)])
    let started = ContinuousClock.now
    try await setup.engine.start()
    let status = await waitUntil(setup.engine) {
      ($0.accounts[alice.id]?.finishedPasses ?? 0) >= 1
        && ($0.accounts[bob.id]?.finishedPasses ?? 0) >= 1
    }
    let elapsed = ContinuousClock.now - started
    #expect(status.accounts[alice.id]?.activity == .idle)
    #expect(status.accounts[bob.id]?.activity == .idle)
    var total = 0
    for id in [alice.id, bob.id] {
      total += try await setup.engine.database.mailboxes(of: id).reduce(0) { $0 + $1.totalCount }
    }
    let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    print(
      "TIMING engine first sync: \(total) messages of two accounts at once in "
        + String(format: "%.2f s, %.0f messages per second", seconds, Double(total) / seconds))
    try await expectMatchesServer(setup.engine, alice.id, server.alice, withFlags: [aliceBox])
    try await expectMatchesServer(setup.engine, bob.id, server.bob, withFlags: [bobBox])
    // The first sync fetched newest first, in batches.
    let first = setup.observers[alice.id]!.requests.first { $0.mailbox == aliceBox }
    #expect(first?.uids == [1...3_000])
    await setup.engine.stop()
  }

  @Test func newMailFlagChangesAndExpungesAreSyncedNextTime() async throws {
    let mailbox = EngineTestServer.uniqueMailbox("EngineRepeat")
    try server.writeMessages(to: mailbox, of: server.alice, count: 50)
    let alice = server.account(server.alice)
    let setup = try await setUp([(alice, server.alice.password)])
    try await setup.engine.start()
    #expect(await waitForPasses(setup.engine, alice.id, 1).activity == .idle)
    try await expectMatchesServer(setup.engine, alice.id, server.alice, withFlags: [mailbox])

    // As another client would, between two syncs.
    try server.deliver(to: mailbox, of: server.alice, subject: "New one")
    try server.deliver(to: mailbox, of: server.alice, subject: "New two")
    try server.doveadm([
      "flags", "add", "-u", server.alice.name, "\\Flagged $Work", "mailbox", mailbox, "uid", "1:3",
    ])
    try server.doveadm([
      "flags", "add", "-u", server.alice.name, "\\Seen", "mailbox", mailbox, "uid", "4",
    ])
    try server.doveadm(["expunge", "-u", server.alice.name, "mailbox", mailbox, "uid", "10:12"])
    let mark = setup.observers[alice.id]!.requests.count

    await setup.engine.syncNow(alice.id)
    #expect(await waitForPasses(setup.engine, alice.id, 2).activity == .idle)
    try await expectMatchesServer(setup.engine, alice.id, server.alice, withFlags: [mailbox])
    // Only the new mail was fetched: the UIDs above the highest known.
    let requests = setup.observers[alice.id]!.requests[mark...]
    #expect(requests.map(\.mailbox) == [mailbox])
    #expect(requests.first?.uids == [51...UInt32.max])
    await setup.engine.stop()
  }

  @Test func aNewUIDValidityResetsTheMailbox() async throws {
    let mailbox = EngineTestServer.uniqueMailbox("EngineReset")
    try server.writeMessages(to: mailbox, of: server.alice, count: 20)
    let alice = server.account(server.alice)
    let setup = try await setUp([(alice, server.alice.password)])
    try await setup.engine.start()
    await waitForPasses(setup.engine, alice.id, 1)
    let old = try server.uidValidity(of: mailbox, of: server.alice)
    try server.doveadm([
      "mailbox", "update", "-u", server.alice.name, "--uid-validity", String(old + 1_000), mailbox,
    ])
    await setup.engine.syncNow(alice.id)
    #expect(await waitForPasses(setup.engine, alice.id, 2).activity == .idle)
    try await expectMatchesServer(setup.engine, alice.id, server.alice, withFlags: [mailbox])
    let summary = try #require(
      try await setup.engine.database.mailboxes(of: alice.id).first { $0.mailbox.path == mailbox })
    #expect(try await setup.engine.database.syncState(of: summary.id).uidValidity == old + 1_000)
    await setup.engine.stop()
  }

  /// The server's session processes are killed in the middle of a first sync: the engine
  /// retries on a new connection and resumes without fetching what it stored.
  @Test func aServerKilledMidSyncIsResumedOnANewConnection() async throws {
    let mailbox = EngineTestServer.uniqueMailbox("EngineKill")
    try server.writeMessages(to: mailbox, of: server.alice, count: 4_000)
    let alice = server.account(server.alice)
    let setup = try await setUp([(alice, server.alice.password)])
    let observer = setup.observers[alice.id]!
    let server = self.server
    let killedAfter = Mutex(MessageUIDSet())
    observer.setTrigger(
      .init(mailbox: mailbox, afterBatches: 5) {
        killedAfter.withLock { $0 = observer.delivered(in: mailbox) }
        server.killIMAPSessions()
      })
    let updates = setup.engine.statusUpdates(bufferingPolicy: .unbounded)
    try await setup.engine.start()
    let done = await waitUntil(setup.engine) { $0.accounts[alice.id]?.activity == .idle }
    #expect(done.accounts[alice.id]?.finishedPasses == 2)
    try await expectMatchesServer(setup.engine, alice.id, server.alice)

    let storedBeforeKill = killedAfter.withLock { $0 }
    #expect(storedBeforeKill.count == 1_000)
    let requests = observer.requests.filter { $0.mailbox == mailbox }
    #expect(requests.count == 2)
    #expect(requests.last.map { $0.uids.intersection(storedBeforeKill).isEmpty } == true)
    // The killed connection; a new one for the mailboxes after this one in the same pass (Junk
    // and Trash at least: a failure in one mailbox does not end the pass); and the retry.
    #expect(observer.sessions == 3)
    var retried = false
    for await status in updates {
      if case .waitingToRetry(_, let issue) = status.accounts[alice.id]?.activity {
        #expect(issue.kind == .transient)
        retried = true
      }
      if status.accounts[alice.id]?.activity == .idle { break }
    }
    #expect(retried)
    await setup.engine.stop()
  }

  /// The process stops in the middle of a first sync (its task is cancelled while a batch is
  /// handed over); a new engine on the same store file finishes the job.
  @Test func aSyncStoppedMidwayIsResumedByTheNextEngine() async throws {
    let mailbox = EngineTestServer.uniqueMailbox("EngineStop")
    try server.writeMessages(to: mailbox, of: server.alice, count: 3_000)
    let alice = server.account(server.alice)
    let first = try await setUp([(alice, server.alice.password)])
    first.observers[alice.id]!.setTrigger(
      .init(mailbox: mailbox, afterBatches: 4) { withUnsafeCurrentTask { $0?.cancel() } })
    let updates = first.engine.statusUpdates(bufferingPolicy: .unbounded)
    try await first.engine.start()
    // Stopped again after having synced (it is also stopped before it starts).
    var started = false
    for await status in updates {
      let activity = status.accounts[alice.id]?.activity
      if activity != .stopped { started = true }
      if started && activity == .stopped { break }
    }
    await first.engine.stop()
    let summary = try #require(
      try await first.engine.database.mailboxes(of: alice.id).first { $0.mailbox.path == mailbox })
    let stored = MessageUIDSet(try await first.engine.database.storedUIDRanges(in: summary.id))
    #expect(stored.count >= 800 && stored.count < 3_000)
    #expect(try await first.engine.database.syncState(of: summary.id).progressCursor != nil)

    let second = try await setUp([(alice, server.alice.password)], storeURL: first.storeURL)
    try await second.engine.start()
    #expect(await waitForPasses(second.engine, alice.id, 1).activity == .idle)
    try await expectMatchesServer(second.engine, alice.id, server.alice)
    for request in second.observers[alice.id]!.requests where request.mailbox == mailbox {
      #expect(request.uids.intersection(stored).isEmpty)
    }
    await second.engine.stop()
  }

  @Test func aWrongPasswordNeedsAttentionWhileTheOtherAccountCompletes() async throws {
    let alice = server.account(server.alice)
    let bob = server.account(server.bob)
    let setup = try await setUp([(alice, server.alice.password), (bob, "not-the-password")])
    try await setup.engine.start()
    let status = await waitUntil(setup.engine) {
      ($0.accounts[alice.id]?.finishedPasses ?? 0) >= 1
        && ($0.accounts[bob.id]?.finishedPasses ?? 0) >= 1
    }
    #expect(status.accounts[alice.id]?.activity == .idle)
    guard case .needsAttention(let issue) = status.accounts[bob.id]?.activity else {
      Issue.record("bob: \(String(describing: status.accounts[bob.id]?.activity))")
      return
    }
    #expect(issue.kind == .authenticationRejected)
    #expect(!issue.detail.contains("not-the-password"))
    try await expectMatchesServer(setup.engine, alice.id, server.alice)

    // Many retry delays later, still a single sign-in attempt.
    try await Task.sleep(for: .seconds(2))
    #expect(setup.observers[bob.id]!.sessions == 1)
    #expect(setup.engine.status.accounts[bob.id]?.finishedPasses == 1)

    try await setup.engine.updateAccount(bob, secret: .password(server.bob.password))
    #expect(await waitForPasses(setup.engine, bob.id, 2).activity == .idle)
    try await expectMatchesServer(setup.engine, bob.id, server.bob)
    await setup.engine.stop()
  }

  /// A message whose `Date:` header has a 15-digit year used to crash the process on every
  /// sync (an arithmetic overflow), stopping every account. It is stored without a sent date,
  /// with its neighbours, and the other account syncs as usual.
  @Test func aMessageWithAHostileDateIsStoredAndTheOtherAccountSyncs() async throws {
    let aliceBox = EngineTestServer.uniqueMailbox("EngineHostile")
    let bobBox = EngineTestServer.uniqueMailbox("EngineHostile")
    var messages = (1...5).map { EngineTestServer.message($0, subject: "\(aliceBox) \($0)") }
    messages[2] = Array(
      ("From: Mallory <mallory@example.test>\r\nTo: Alice <alice@example.test>\r\n"
        + "Subject: Hostile date\r\nDate: Mon, 1 Jan 100000000000000 00:00:00 +0000\r\n"
        + "Message-ID: <hostile-\(UUID().uuidString)@example.test>\r\n\r\nBody.\r\n").utf8)
    try server.writeMessages(to: aliceBox, of: server.alice, contents: messages)
    try server.writeMessages(to: bobBox, of: server.bob, count: 3)
    let alice = server.account(server.alice)
    let bob = server.account(server.bob)
    let setup = try await setUp([(alice, server.alice.password), (bob, server.bob.password)])
    try await setup.engine.start()
    let status = await waitUntil(setup.engine) {
      ($0.accounts[alice.id]?.finishedPasses ?? 0) >= 1
        && ($0.accounts[bob.id]?.finishedPasses ?? 0) >= 1
    }
    #expect(status.accounts[alice.id]?.activity == .idle)
    #expect(status.accounts[bob.id]?.activity == .idle)
    try await expectMatchesServer(setup.engine, alice.id, server.alice, withFlags: [aliceBox])
    try await expectMatchesServer(setup.engine, bob.id, server.bob, withFlags: [bobBox])
    let summary = try #require(
      try await setup.engine.database.mailboxes(of: alice.id).first { $0.mailbox.path == aliceBox })
    let stored = try await setup.engine.database.messages(in: summary.id, limit: 100).messages
      .map(\.header)
    #expect(stored.count == 5)
    let hostile = try #require(stored.first { $0.uid == 3 })
    #expect(hostile.subject == "Hostile date")
    #expect(hostile.sentDate == nil)
    #expect(hostile.from.map(\.address) == ["mallory@example.test"])
    #expect(stored.filter { $0.uid != 3 }.allSatisfy { $0.sentDate != nil })
    await setup.engine.stop()
  }

  /// A message of 8,000 MIME parts, which anyone can send: Dovecot's BODYSTRUCTURE for it is
  /// several hundred kilobytes, more than swift-nio-imap can parse (it gives up beyond 200,000
  /// bytes). It used to stop its mailbox for good, with nothing stored, on every pass. Now it
  /// is stored with a minimal header, its neighbours in full, and the mailbox completes.
  @Test func aMessageOfThousandsOfPartsIsStoredMinimalAndTheMailboxCompletes() async throws {
    let mailbox = EngineTestServer.uniqueMailbox("EngineParts")
    var messages = (1...5).map { EngineTestServer.message($0, subject: "\(mailbox) \($0)") }
    let parts = String(repeating: "--b\r\n\r\nx\r\n", count: 8_000)
    messages[2] = Array(
      ("From: Mallory <mallory@example.test>\r\nTo: Alice <alice@example.test>\r\n"
        + "Subject: Thousands of parts\r\nMessage-ID: <parts-\(UUID().uuidString)@example.test>\r\n"
        + "MIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=b\r\n\r\n"
        + parts + "--b--\r\n").utf8)
    try server.writeMessages(to: mailbox, of: server.alice, contents: messages)
    defer { _ = try? server.doveadm(["mailbox", "delete", "-u", server.alice.name, mailbox]) }
    let structure = try server.doveadm([
      "-f", "flow", "fetch", "-u", server.alice.name, "imap.bodystructure", "mailbox", mailbox,
      "uid",
      "3",
    ])
    #expect(
      structure.utf8.count > 250_000, "the BODYSTRUCTURE is only \(structure.utf8.count) bytes")

    let alice = server.account(server.alice)
    let setup = try await setUp([(alice, server.alice.password)])
    try await setup.engine.start()
    let status = await waitForPasses(setup.engine, alice.id, 1)
    #expect(status.activity == .idle)
    #expect(status.mailbox(mailbox)?.activity == .idle)
    try await expectMatchesServer(setup.engine, alice.id, server.alice, withFlags: [mailbox])
    let summary = try #require(
      try await setup.engine.database.mailboxes(of: alice.id).first { $0.mailbox.path == mailbox })
    let stored = try await setup.engine.database.messages(in: summary.id, limit: 100).messages
      .map(\.header)
    #expect(stored.count == 5)
    let hostile = try #require(stored.first { $0.uid == 3 })
    #expect(hostile.subject == nil)
    #expect(hostile.bodyStructure == nil)
    #expect(stored.filter { $0.uid != 3 }.allSatisfy { $0.subject == "\(mailbox) \($0.uid)" })
    await setup.engine.stop()
  }
}
