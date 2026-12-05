import Foundation
import MailCredentials
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import MailSync
import Testing

@testable import MailEngine

/// Message bodies through the facade.
@Suite(.timeLimit(.minutes(1)))
struct MailEngineBodyTests {
  private static let day: TimeInterval = 86_400

  /// A facade with a bodies directory of its own, on `database`.
  private struct BodyFacade {
    let database: MailDatabase
    let credentials = InMemoryCredentialStore()
    let clock = ManualSyncClock()
    let accounts = FakeAccounts()
    let container: URL
    let engine: MailEngine

    init(database: MailDatabase? = nil, container: URL? = nil, bodies: Bool = true) throws {
      let database = try database ?? MailDatabase.inMemory()
      let container =
        container
        ?? FileManager.default.temporaryDirectory.appendingPathComponent(
          "MailEngineBodies-\(UUID().uuidString)")
      self.database = database
      self.container = container
      engine = MailEngine(
        database: database, credentialStore: credentials,
        providerFactory: accounts.factory(credentials), clock: clock, random: { 0 },
        policy: SyncPolicy(batchSize: 10), reportBug: { Issue.record("bug: \($0)") },
        bodiesDirectory: bodies ? container.appendingPathComponent("Bodies") : nil)
    }

    var bodies: URL { container.appendingPathComponent("Bodies") }
    var store: URL { bodies.appendingPathComponent("MailBodies.noindex") }

    func accountFiles(_ id: AccountID) -> [String] {
      let folder = store.appendingPathComponent(id.rawValue.uuidString.lowercased())
      return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    /// Waits until the background download went through its queue `count` times.
    func waitForBodies(_ id: AccountID, runs count: Int) async {
      for await status in engine.statusUpdates()
      where (status.accounts[id]?.bodies.completedRuns ?? 0) >= count { return }
    }

    func waitForPasses(_ id: AccountID, _ count: Int) async {
      for await status in engine.statusUpdates()
      where (status.accounts[id]?.finishedPasses ?? 0) >= count { return }
    }

    func messageID(_ id: AccountID, uid: UInt32) async throws -> MessageID {
      let inbox = try #require(
        try await database.mailboxes(of: id).first { $0.mailbox.path == "INBOX" })
      let page = try await database.messages(in: inbox.id, limit: 100)
      return try #require(page.messages.first { $0.header.uid == uid }).id
    }
  }

  private func makeAccount(_ name: String) -> Account {
    let server = ServerSettings(
      host: "imap.example.test", port: 993, security: .tls, username: name)
    return Account(
      displayName: name, emailAddress: "\(name)@example.test", providerKind: .genericIMAP,
      incoming: server, outgoing: server)
  }

  /// A server with bodies received `ages` days before `now`, UIDs from 1 in that order.
  private func makeServer(now: Date, ages: [Double]) -> FakeMailServer {
    let server = FakeMailServer()
    for (index, age) in ages.enumerated() {
      let body = Data("Subject: \(index)\r\n\r\nBody \(index), ünïcödé.\r\n".utf8)
      server.append(
        MessageHeader(
          uid: 1, subject: "\(index)", receivedDate: now - age * Self.day,
          size: Int64(body.count)),
        body: body, to: "INBOX")
    }
    return server
  }

  /// Opening a message works before sync starts (a new engine on an existing store): the
  /// account is taken from the store.
  @Test func aBodyCanBeOpenedBeforeSyncStarts() async throws {
    let first = try BodyFacade()
    defer { try? FileManager.default.removeItem(at: first.container) }
    let account = makeAccount("alice")
    let server = makeServer(now: first.clock.now, ages: [400])
    first.accounts.add(account.id, server: server, password: "pw")
    try await first.engine.addAccount(account, secret: .password("pw"))
    try await first.engine.start()
    await first.waitForBodies(account.id, runs: 1)
    await first.engine.stop()
    #expect(first.accountFiles(account.id).isEmpty, "outside the retention period")

    let second = try BodyFacade(database: first.database, container: first.container)
    second.accounts.add(account.id, server: server, password: "pw")
    try await second.credentials.setSecret(.password("pw"), for: account.id)
    let id = try await second.messageID(account.id, uid: 1)
    let body = try await second.engine.body(of: id)
    #expect(try body.mappedData() == server.body(uid: 1, in: "INBOX"))
    #expect(second.accountFiles(account.id) == ["\(id.rawValue).eml"])
  }

  @Test func theRetentionPeriodIsStoredAndApplied() async throws {
    let facade = try BodyFacade()
    defer { try? FileManager.default.removeItem(at: facade.container) }
    let account = makeAccount("alice")
    facade.accounts.add(
      account.id, server: makeServer(now: facade.clock.now, ages: [5, 60]), password: "pw")
    try await facade.engine.addAccount(account, secret: .password("pw"))
    try await facade.engine.start()
    await facade.waitForBodies(account.id, runs: 1)
    #expect(facade.accountFiles(account.id).count == 2)

    try await facade.engine.setBodyRetention(.days(30), for: account.id)
    #expect(try await facade.database.account(account.id)?.bodyRetention == .days(30))
    await facade.waitForBodies(account.id, runs: 2)
    let recent = try await facade.messageID(account.id, uid: 1)
    #expect(facade.accountFiles(account.id) == ["\(recent.rawValue).eml"])

    try await facade.engine.setBodyRetention(.keepEverything, for: account.id)
    #expect(try await facade.database.account(account.id)?.bodyRetention == .keepEverything)
    await facade.waitForBodies(account.id, runs: 3)
    #expect(facade.accountFiles(account.id).count == 2)

    let unknown = AccountID()
    await #expect(throws: MailStoreError.accountNotFound(unknown)) {
      try await facade.engine.setBodyRetention(.days(7), for: unknown)
    }
    await facade.engine.stop()
  }

  /// The counts come from the store, also in an engine that does not sync, with the account's
  /// retention period.
  @Test func bodyCountsAreReadFromTheStore() async throws {
    let first = try BodyFacade()
    defer { try? FileManager.default.removeItem(at: first.container) }
    let account = makeAccount("alice")
    let server = makeServer(now: first.clock.now, ages: [1, 2, 400])
    first.accounts.add(account.id, server: server, password: "pw")
    try await first.engine.addAccount(account, secret: .password("pw"))
    try await first.engine.start()
    await first.waitForBodies(account.id, runs: 1)
    await first.engine.stop()
    let sizes = (1...2).compactMap { server.body(uid: UInt32($0), in: "INBOX")?.count }
    let oldSize = Int64(try #require(server.body(uid: 3, in: "INBOX")).count)

    let second = try BodyFacade(database: first.database, container: first.container)
    var counts = try await second.engine.bodyDownloadStatus(of: account.id)
    #expect(counts.downloadedCount == 2)
    #expect(counts.downloadedBytes == Int64(sizes.reduce(0, +)))
    #expect(counts.queuedCount == 0)
    #expect(!counts.isDownloading && counts.completedRuns == 0)

    try await second.engine.setBodyRetention(.keepEverything, for: account.id)
    counts = try await second.engine.bodyDownloadStatus(of: account.id)
    #expect(counts.queuedCount == 1)
    #expect(counts.queuedBytes == oldSize)
    #expect(counts.downloadedCount == 2)

    let unknown = AccountID()
    await #expect(throws: MailStoreError.accountNotFound(unknown)) {
      _ = try await second.engine.bodyDownloadStatus(of: unknown)
    }
  }

  @Test func removingAnAccountDeletesItsBodies() async throws {
    let facade = try BodyFacade()
    defer { try? FileManager.default.removeItem(at: facade.container) }
    let account = makeAccount("alice")
    facade.accounts.add(
      account.id, server: makeServer(now: facade.clock.now, ages: [1, 2]), password: "pw")
    try await facade.engine.addAccount(account, secret: .password("pw"))
    try await facade.engine.start()
    await facade.waitForBodies(account.id, runs: 1)
    #expect(facade.accountFiles(account.id).count == 2)
    try await facade.engine.removeAccount(account.id)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: facade.store.path)
        == [".mail-bodies-store"])
    await facade.engine.stop()
  }

  @Test func withoutABodiesDirectoryNoBodyIsStoredOrReturned() async throws {
    let facade = try BodyFacade(bodies: false)
    let account = makeAccount("alice")
    facade.accounts.add(
      account.id, server: makeServer(now: facade.clock.now, ages: [1]), password: "pw")
    try await facade.engine.addAccount(account, secret: .password("pw"))
    try await facade.engine.start()
    await facade.waitForPasses(account.id, 1)
    #expect(!FileManager.default.fileExists(atPath: facade.container.path))
    let id = try await facade.messageID(account.id, uid: 1)
    await #expect(throws: BodyFetchError(.notConfigured)) {
      try await facade.engine.body(of: id)
    }
    await facade.engine.stop()
  }
}
