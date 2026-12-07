import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Synchronization
import Testing

@testable import MailSync

/// The background download of bodies: what it selects, in which order, and the retention
/// period with eviction.
@Suite(.timeLimit(.minutes(1)))
struct BodyQueueTests {
  @Test func theRetentionPeriodIncludesItsBoundaryAndNothingOlder() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = FakeMailServer()
    let atBoundary = server.appendBody(1, received: now - 90 * day)
    let justOutside = server.appendBody(2, received: now - 90 * day - 0.001)
    let recent = server.appendBody(3, received: now - 60)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)

    let downloaded = try await expectBodiesConsistent(
      harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [atBoundary, recent])
    #expect(server.bodyFetchCount(uid: justOutside) == 0)
    let status = try #require(harness.engine.status.accounts[account.id]?.bodies)
    #expect(
      status
        == BodyDownloadStatus(
          isDownloading: false, queuedCount: 0, queuedBytes: 0, downloadedCount: 2,
          downloadedBytes: 600, skippedLargeCount: 0, failedCount: 0, completedRuns: 1))
  }

  @Test func eachAccountHasItsOwnRetentionPeriodUpToKeepingEverything() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    func server() -> FakeMailServer {
      let server = FakeMailServer()
      for (index, age) in [10.0, 60, 200, 1_000].enumerated() {
        server.appendBody(index + 1, received: now - age * day)
      }
      return server
    }
    let servers = (server(), server(), server())
    let month = try await addAccount(harness, "a", server: servers.0, retention: .days(30))
    let everything = try await addAccount(
      harness, "b", server: servers.1, retention: .keepEverything)
    let standard = try await addAccount(harness, "c", server: servers.2)
    for account in [month, everything, standard] { try await harness.syncOnce(account) }

    let byMonth = try await expectBodiesConsistent(harness.database, month, servers.0, folder)
    let byEverything = try await expectBodiesConsistent(
      harness.database, everything, servers.1, folder)
    let byStandard = try await expectBodiesConsistent(
      harness.database, standard, servers.2, folder)
    #expect(byMonth["INBOX"] == [1])
    #expect(byEverything["INBOX"] == [1, 2, 3, 4])
    #expect(byStandard["INBOX"] == [1, 2])
  }

  /// The inbox first, newest first; then the other mailboxes one after the other, each newest
  /// first (every body of one mailbox comes before any of the next, however much older: Sent's
  /// two-day-old body before the newer ones of Drafts and Archive); then junk and trash. Within each group the mailboxes come in the order a pass syncs them.
  @Test func bodiesComeInboxFirstThenOneMailboxAfterAnother() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = FakeMailServer()
    server.appendBody(1, received: now - 5 * day, to: "INBOX")
    server.appendBody(2, received: now - 1 * day, to: "INBOX")
    server.appendBody(3, received: now - 2 * day, to: "Sent")
    server.appendBody(4, received: now - 0.5 * day, to: "Archive")
    server.appendBody(5, received: now - 3 * day, to: "Archive")
    server.appendBody(6, received: now - 0.1 * day, to: "Trash")
    server.appendBody(7, received: now - 4 * day, to: "Junk")
    server.appendBody(8, received: now - 0.2 * day, to: "Drafts")
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)

    let order = server.bodyFetches.map { "\($0.path) \($0.uid)" }
    #expect(
      order == [
        "INBOX 2", "INBOX 1", "Sent 1", "Drafts 1", "Archive 1", "Archive 2", "Junk 1", "Trash 1",
      ])
    try await expectBodiesConsistent(harness.database, account, server, folder)
  }

  /// The mailboxes, of every role and several without one, come in the order of a pass: the
  /// store's order and the pass's agree on the ranks and on these (ASCII) paths.
  @Test func theMailboxesComeInTheOrderOfAPass() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let roles: [(String, MailboxRole)] = [
      ("[Gmail]/All Mail", .allMail), ("Trash", .trash), ("Zeta", .none), ("Junk", .junk),
      ("Alpha", .none), ("Sent", .sent), ("INBOX", .inbox), ("Drafts", .drafts),
      ("Archive", .archive), ("Starred", .flagged), ("Alpha/Beta", .none), ("Incoming", .inbox),
    ]
    let server = FakeMailServer(mailboxes: roles.map { FakeMailServer.mailbox($0.0, role: $0.1) })
    for (index, (path, _)) in roles.enumerated() {
      server.appendBody(index, received: now - Double(index) * day, to: path)
    }
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)

    let mailboxes = try await harness.database.mailboxes(of: account.id).map(\.mailbox)
    #expect(server.bodyFetches.map(\.path) == AccountSyncer.syncOrder(mailboxes).map(\.path))
    #expect(
      server.bodyFetches.map(\.path) == [
        "INBOX", "Incoming", "Sent", "Drafts", "Archive", "Starred", "Alpha", "Alpha/Beta", "Zeta",
        "Junk", "Trash", "[Gmail]/All Mail",
      ])
  }

  @Test func storedBodiesAreNotFetchedAgainNotEvenByANewEngine() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let database = try MailDatabase.inMemory()
    let first = try Harness(database: database, bodiesDirectory: folder.url)
    let now = first.clock.now
    let server = FakeMailServer()
    for index in 1...4 { server.appendBody(index, received: now - Double(index) * day) }
    let account = try await addAccount(first, "alice", server: server)
    try await first.syncOnce(account)
    #expect(server.bodyFetches.count == 4)

    try await first.syncOnce(account)
    let second = try Harness(database: database, bodiesDirectory: folder.url)
    try await addAccount(second, "alice", server: server, id: account.id)
    try await second.syncOnce(account)
    #expect(server.bodyFetches.count == 4)
    try await expectBodiesConsistent(database, account, server, folder)
  }

  /// A body larger than the policy's limit is left for on demand and counted as such; opening
  /// it fetches it, with progress, and stores it.
  @Test func aLargeBodyIsSkippedThenFetchedOnDemand() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    var policy = SyncPolicy.testing
    policy.backgroundBodySizeLimit = 20_000
    let harness = try Harness(policy: policy, bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = FakeMailServer()
    let small = server.appendBody(1, received: now - day)
    let large = server.appendBody(2, received: now - 2 * day, size: 40_000)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)

    #expect(server.bodyFetches.map(\.uid) == [small])
    let status = try #require(harness.engine.status.accounts[account.id]?.bodies)
    #expect(status.skippedLargeCount == 1)
    #expect(status.queuedCount == 0)
    #expect(status.downloadedCount == 1)

    let id = try await messageID(harness.database, account.id, large)
    let progress = ProgressLog()
    let body = try await harness.engine.body(of: id, progress: progress.handler)
    #expect(body.size == 40_000)
    #expect(try body.mappedData() == server.body(uid: large, in: "INBOX"))
    #expect(
      progress.all
        == [16_384, 32_768, 40_000].map { BodyProgress(receivedBytes: $0, expectedBytes: 40_000) })
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [small, large])

    // Stored now: opening it again costs nothing on the server.
    let again = try await harness.engine.body(of: id)
    #expect(again == body)
    #expect(server.bodyFetchCount(uid: large) == 1)
  }

  // MARK: Retention

  /// A shorter period evicts what falls outside it (headers stay), except a body opened
  /// recently, which is kept for the grace period; time passing evicts too; a longer period
  /// downloads again.
  @Test func retentionChangesAndTimeEvictAndDownloadBodies() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    var policy = SyncPolicy.testing
    policy.openedBodyGracePeriod = .seconds(30 * day)
    let harness = try Harness(policy: policy, bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = FakeMailServer()
    let recent = server.appendBody(1, received: now - 5 * day)
    let older = server.appendBody(2, received: now - 20 * day)
    let oldest = server.appendBody(3, received: now - 60 * day)
    var account = try await addAccount(harness, "alice", server: server)
    await harness.engine.start()
    await harness.waitForBodies(account, runs: 1)
    var downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [recent, older, oldest])

    // Shrink to 10 days. Open the oldest first: it stays for the grace period.
    let oldestID = try await messageID(harness.database, account.id, oldest)
    _ = try await harness.engine.body(of: oldestID)
    account.bodyRetention = .days(10)
    try await harness.database.updateAccount(account)
    await harness.engine.apply(account)
    await harness.waitForBodies(account, runs: 2)
    downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [recent, oldest])
    #expect(try await storedUIDs(harness.database, account.id)["INBOX"] == [1...3])

    // 29 days later (periodic passes in between): the recent one is now 34 days old, and the
    // opened one is still inside its grace period.
    harness.clock.advance(by: .seconds(29 * day))
    await harness.waitForBodies(account, runs: 3)
    downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [oldest])

    // Past the grace period.
    harness.clock.advance(by: .seconds(2 * day))
    await harness.waitForBodies(account, runs: 4)
    downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == nil)
    #expect(folder.files.isEmpty)
    #expect(try await storedUIDs(harness.database, account.id)["INBOX"] == [1...3])

    // Keep everything: all of them download again.
    account.bodyRetention = .keepEverything
    try await harness.database.updateAccount(account)
    await harness.engine.apply(account)
    await harness.waitForBodies(account, runs: 5)
    downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [recent, older, oldest])
    await harness.engine.stop()
  }

  // MARK: Several accounts

  /// One account's body download hanging does not keep another's from completing.
  @Test func oneAccountsHangingBodyDoesNotHoldUpAnother() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let hanging = FakeMailServer()
    let working = FakeMailServer()
    for index in 1...3 {
      hanging.appendBody(index, received: now - Double(index) * day)
      working.appendBody(index, received: now - Double(index) * day)
    }
    hanging.hangNext(.fetchBody, afterElements: 0)
    let first = try await addAccount(harness, "first", server: hanging)
    let second = try await addAccount(harness, "second", server: working)
    await harness.engine.start()
    await hanging.waitForHangingCalls(1)
    await harness.waitForBodies(second, runs: 1)
    let downloaded = try await expectBodiesConsistent(harness.database, second, working, folder)
    #expect(downloaded["INBOX"] == [1, 2, 3])
    #expect(harness.engine.status.accounts[first.id]?.bodies.isDownloading == true)
    await harness.engine.stop()
    try await expectBodiesConsistent(harness.database, first, hanging, folder)
  }
}
