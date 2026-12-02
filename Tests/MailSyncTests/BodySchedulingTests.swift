import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Synchronization
import Testing

@testable import MailSync

/// How the body download shares the account with the header sync and with on-demand fetches,
/// and how it handles each kind of failure.
@Suite(.timeLimit(.minutes(1)))
struct BodySchedulingTests {
  private func server(now: Date, count: Int = 6) -> FakeMailServer {
    let server = FakeMailServer()
    for index in 1...count { server.appendBody(index, received: now - Double(index) * 3_600) }
    return server
  }

  /// The calls from the `n`th body fetch on, up to the next body fetch.
  private func callsAfterBodyFetch(_ n: Int, _ server: FakeMailServer) -> [FakeMailServer.Call] {
    let calls = server.calls
    let fetches = calls.indices.filter {
      if case .fetchBody = calls[$0] { return true }
      return false
    }
    guard fetches.count > n else { return [] }
    return Array(calls[(fetches[n - 1] + 1)..<fetches[n]])
  }

  // MARK: Not starving the header sync

  /// "Sync now" during a long body download gets its pass after the body being fetched.
  @Test func syncNowGetsThroughWithinOneBody() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now)
    let provider = GatedBodyProvider(server: server, gating: [2])
    let account = makeAccount("alice")
    try await harness.database.createAccount(account)
    harness.servers.setProvider(provider, for: account.id)
    await harness.engine.add(account)
    await harness.engine.start()
    await provider.gates[2]!.waitUntilEntered()
    await harness.engine.syncNow(account.id)
    provider.gates[2]!.open()
    await harness.waitUntil {
      ($0.accounts[account.id]?.finishedPasses ?? 0) >= 2
        && $0.accounts[account.id]?.bodies.downloadedCount == 6
    }
    // Between the second and the third body: a whole pass (sign-in, listing, status checks).
    let between = callsAfterBodyFetch(2, server)
    #expect(between.contains(.listMailboxes))
    #expect(FakeMailServer.statusPaths(between).contains("INBOX"))
    #expect(server.bodyFetches.count == 6)
    await harness.engine.stop()
  }

  /// The periodic header sync is due while bodies are still downloading: it runs after the
  /// body being fetched, not after the queue.
  @Test func thePeriodicSyncGetsThroughWithinOneBody() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now)
    let provider = GatedBodyProvider(server: server, gating: [3])
    let account = makeAccount("alice")
    try await harness.database.createAccount(account)
    harness.servers.setProvider(provider, for: account.id)
    await harness.engine.add(account)
    let start = harness.clock.now
    await harness.engine.start()
    await provider.gates[3]!.waitUntilEntered()
    harness.clock.advance(by: .seconds(300))
    provider.gates[3]!.open()
    let status = await harness.waitUntil {
      ($0.accounts[account.id]?.finishedPasses ?? 0) >= 2
        && $0.accounts[account.id]?.bodies.downloadedCount == 6
    }
    let between = callsAfterBodyFetch(3, server)
    #expect(between.contains(.listMailboxes))
    // A pass's success counts from the end of its header sync.
    #expect(status.accounts[account.id]?.lastSuccessfulSync == start + 300)
    #expect(server.bodyFetches.count == 6)
    await harness.engine.stop()
  }

  // MARK: On demand

  /// An on-demand fetch does not wait for the background download, which pauses until it is
  /// done.
  @Test func onDemandGoesFirstAndPausesTheBackgroundDownload() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = server(now: now, count: 3)
    let old = server.appendBody(9, received: now - 400 * day)
    let provider = GatedBodyProvider(server: server, gating: [1, 2])
    let account = makeAccount("alice")
    try await harness.database.createAccount(account)
    harness.servers.setProvider(provider, for: account.id)
    await harness.engine.add(account)
    await harness.engine.start()
    await provider.gates[1]!.waitUntilEntered()

    // Headers are stored: open the old message while the background body waits.
    let id = try await messageID(harness.database, account.id, old)
    let engine = harness.engine
    let opened = Task { try await engine.body(of: id) }
    // Started while the background body still waits at its gate.
    await provider.gates[2]!.waitUntilEntered()

    // The background body finishes, then the download pauses.
    provider.gates[1]!.open()
    let first = try await messageID(harness.database, account.id, 1)
    let stored = await yieldUntil {
      (try? await harness.database.bodyRecord(of: first))?.state == .downloaded
    }
    #expect(stored)
    let started = await yieldUntil(limit: 500) { provider.fetchesStarted > 2 }
    #expect(!started, "the background download waits for the on-demand fetch")

    provider.gates[2]!.open()
    let body = try await opened.value
    #expect(try body.mappedData() == server.body(uid: old, in: "INBOX"))
    await harness.waitUntil { $0.accounts[account.id]?.bodies.downloadedCount == 4 }
    #expect(server.bodyFetches.map(\.uid) == [1, old, 2, 3])
    await harness.engine.stop()
  }

  @Test func concurrentRequestsForOneBodyShareOneDownload() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = FakeMailServer()
    let old = server.appendBody(1, received: now - 400 * day, size: 40_000)
    let provider = GatedBodyProvider(server: server, gating: [1])
    let account = makeAccount("alice")
    try await harness.database.createAccount(account)
    harness.servers.setProvider(provider, for: account.id)
    await harness.engine.add(account)
    try await harness.syncOnce(account)
    let id = try await messageID(harness.database, account.id, old)
    let syncer = try #require(await harness.engine.syncer(account.id))

    let engine = harness.engine
    let progress = (ProgressLog(), ProgressLog())
    let first = Task { try await engine.body(of: id, progress: progress.0.handler) }
    await provider.gates[1]!.waitUntilEntered()
    let second = Task { try await engine.body(of: id, progress: progress.1.handler) }
    #expect(await yieldUntil { await syncer.onDemand[id]?.waiters.count == 2 })
    provider.gates[1]!.open()
    let (a, b) = (try await first.value, try await second.value)
    #expect(a == b)
    #expect(try a.mappedData() == server.body(uid: old, in: "INBOX"))
    #expect(server.bodyFetchCount(uid: old) == 1)
    #expect(progress.0.all.last?.receivedBytes == 40_000)
    #expect(progress.1.all.last?.receivedBytes == 40_000)
    // One session for the sync pass, one for the on-demand fetch, closed after it.
    #expect(server.sessionCount == 2)
    #expect(server.calls.last == .close)
  }

  /// A cancelled caller stops waiting at once; the download goes on for the other caller, and
  /// stops when nobody waits any more.
  @Test func cancellingEveryCallerCancelsTheDownload() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = FakeMailServer()
    let old = server.appendBody(1, received: now - 400 * day, size: 40_000)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    let id = try await messageID(harness.database, account.id, old)
    let syncer = try #require(await harness.engine.syncer(account.id))

    server.hangNext(.fetchBody, afterElements: 1)
    let engine = harness.engine
    let first = Task { try await engine.body(of: id) }
    await server.waitForHangingCalls(1)
    let second = Task { try await engine.body(of: id) }
    #expect(await yieldUntil { await syncer.onDemand[id]?.waiters.count == 2 })
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(server.hangingCalls == 1, "the other caller still waits")
    second.cancel()
    await #expect(throws: CancellationError.self) { try await second.value }
    #expect(await yieldUntil { server.hangingCalls == 0 })
    #expect(await yieldUntil { await syncer.onDemandRunning == 0 })
    #expect(folder.temporaryFiles.isEmpty)

    // A new request starts afresh.
    let body = try await engine.body(of: id)
    #expect(try body.mappedData() == server.body(uid: old, in: "INBOX"))
  }

  @Test func withoutAConnectionOnDemandFailsAtOnceAsNotAvailableOffline() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = FakeMailServer()
    let old = server.appendBody(1, received: now - 400 * day)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    let id = try await messageID(harness.database, account.id, old)

    let offline = MailProviderError(.transient, "no network", sessionEnded: true)
    server.failNext(.openSession, with: offline)
    await #expect(
      throws: BodyFetchError(
        .notAvailableOffline, issue: SyncIssue(kind: .transient, detail: "no network"))
    ) { try await harness.engine.body(of: id) }
    server.failNext(.fetchBody, with: transient(), afterElements: 0)
    await #expect(throws: BodyFetchError.self) { try await harness.engine.body(of: id) }
    #expect(folder.temporaryFiles.isEmpty)
    let body = try await harness.engine.body(of: id)
    #expect(try body.mappedData() == server.body(uid: old, in: "INBOX"))
  }

  @Test func aRejectedSignInOnDemandHoldsTheAccount() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = FakeMailServer()
    let old = server.appendBody(1, received: now - 400 * day)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    let id = try await messageID(harness.database, account.id, old)

    let rejected = MailProviderError(.authenticationRejected, "wrong password", sessionEnded: true)
    server.failNext(.openSession, with: rejected)
    let issue = SyncIssue(kind: .authenticationRejected, detail: "wrong password")
    await #expect(throws: BodyFetchError(.needsAttention, issue: issue)) {
      try await harness.engine.body(of: id)
    }
    let sessions = server.sessionCount
    await #expect(throws: BodyFetchError(.needsAttention, issue: issue)) {
      try await harness.engine.body(of: id)
    }
    #expect(server.sessionCount == sessions, "no second sign-in")
    await harness.engine.syncNow(account.id)
    let body = try await harness.engine.body(of: id)
    #expect(body.size == 300)
  }

  @Test func aMessageGoneFromTheServerIsDeletedOnDemand() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = FakeMailServer()
    let old = server.appendBody(1, received: now - 400 * day)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    let id = try await messageID(harness.database, account.id, old)
    server.remove([old...old], from: "INBOX")
    await #expect(throws: BodyFetchError.self) { try await harness.engine.body(of: id) }
    #expect(try await harness.database.bodyRecord(of: id) == nil)
    await #expect(throws: BodyFetchError(.messageNotFound)) {
      try await harness.engine.body(of: id)
    }
  }

  // MARK: Failures in the background download

  /// The server says a message is gone while its body is queued: it is deleted locally, and
  /// asked for once.
  @Test func aBodyGoneFromTheServerIsDeletedLocally() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now, count: 3)
    server.performDuring(.fetchBody) { server.remove([2...2], from: "INBOX") }
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    #expect(server.bodyFetches.map(\.uid) == [1, 2, 3])
    #expect(try await storedUIDs(harness.database, account.id)["INBOX"] == [1...1, 3...3])
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 3])
  }

  /// A body the server refuses is given up on (no retry by later passes); on demand still
  /// tries it.
  @Test func aRefusedBodyIsAskedForOnceInTheBackground() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now, count: 3)
    server.failNext(
      .fetchBody, with: MailProviderError(.permanent, "refused", sessionEnded: false))
    let account = try await addAccount(harness, "alice", server: server)
    await harness.engine.start()
    let first = await harness.waitForPasses(account, 1)
    #expect(first.activity == .idle)
    #expect(first.bodies.failedCount == 1)
    #expect(first.bodies.downloadedCount == 2)
    for passes in 2...3 {
      await harness.engine.syncNow(account.id)
      await harness.waitForPasses(account, passes)
    }
    #expect(server.bodyFetchCount(uid: 1) == 1)
    #expect(server.sessionCount == 3)
    let id = try await messageID(harness.database, account.id, 1)
    _ = try await harness.engine.body(of: id)
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2, 3])
    await harness.engine.stop()
  }

  /// A body whose download keeps failing in a way that may pass is retried with the usual
  /// backoff, then given up on, so it cannot hold up the others forever.
  @Test func aBodyThatKeepsFailingIsRetriedWithBackoffThenGivenUpOn() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now, count: 3)
    for _ in 0..<3 { server.failNext(.fetchBody, with: transient(), afterElements: 0) }
    let account = try await addAccount(harness, "alice", server: server)
    await harness.engine.start()
    var now = harness.clock.now
    for (pass, delay) in [(1, 5.0), (2, 10)] {
      let status = await harness.waitForPasses(account, pass)
      #expect(
        status.activity
          == .waitingToRetry(
            until: now + delay, issue: SyncIssue(kind: .transient, detail: "the connection dropped")
          ))
      #expect(server.sessionCount == pass)
      await harness.clock.waitForSleepers(1)
      now += delay
      harness.clock.advance(to: now)
    }
    let third = await harness.waitForPasses(account, 3)
    // The third failure gives the body up; the pass is still incomplete (retried in 20 s).
    #expect(
      third.activity
        == .waitingToRetry(
          until: now + 20, issue: SyncIssue(kind: .transient, detail: "the connection dropped")))
    await harness.clock.waitForSleepers(1)
    harness.clock.advance(to: now + 20)
    let fourth = await harness.waitForPasses(account, 4)
    #expect(fourth.activity == .idle)
    #expect(fourth.bodies.failedCount == 1)
    #expect(server.bodyFetchCount(uid: 1) == 3)
    #expect(server.sessionCount == 4)
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [2, 3])
    await harness.engine.stop()
  }

  /// A server that ends the session on every body: the download stops for the pass after a
  /// few sessions, so it never reconnects in a loop; each body is asked for once.
  @Test func aServerEndingTheSessionOnEveryBodyIsNotReconnectedToInALoop() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now, count: 8)
    for _ in 0..<8 {
      server.failNext(
        .fetchBody, with: MailProviderError(.permanent, "protocol error", sessionEnded: true))
    }
    let account = try await addAccount(harness, "alice", server: server)
    await harness.engine.start()
    let first = await harness.waitForPasses(account, 1)
    #expect(first.activity == .idle)
    #expect(server.bodyFetches.count == 5)
    #expect(server.sessionCount == 5)
    await harness.engine.syncNow(account.id)
    let second = await harness.waitForPasses(account, 2)
    #expect(second.bodies.failedCount == 8)
    #expect(server.bodyFetches.count == 8)
    #expect(server.sessionCount == 8)
    await harness.engine.syncNow(account.id)
    await harness.waitForPasses(account, 3)
    #expect(server.bodyFetches.count == 8)
    await harness.engine.stop()
  }

  @Test func aSignInRejectedDuringTheBodyDownloadHoldsTheAccount() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now, count: 3)
    server.failNext(
      .fetchBody, with: MailProviderError(.permanent, "protocol error", sessionEnded: true))
    server.failNext(
      .openSession,
      with: MailProviderError(.authenticationRejected, "wrong password", sessionEnded: true),
      skippingCalls: 1)
    let account = try await addAccount(harness, "alice", server: server)
    await harness.engine.start()
    let status = await harness.waitForPasses(account, 1)
    #expect(
      status.activity
        == .needsAttention(SyncIssue(kind: .authenticationRejected, detail: "wrong password")))
    await harness.engine.stop()
  }

  @Test func aSessionUsedWronglyIsReportedAndStopsTheDownloadForThePass() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(expectBugs: true, bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now, count: 3)
    server.failNext(
      .fetchBody, with: MailProviderError(.invalidRequest, "busy", sessionEnded: false))
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    #expect(harness.bugs.count == 1)
    #expect(server.bodyFetches.count == 1)
    try await harness.syncOnce(account)
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2, 3])
  }

  /// The server reports the mailbox reset while a body is fetched: its local copy is deleted
  /// and synchronised again by the next pass.
  @Test func aMailboxResetDuringTheBodyDownloadResetsTheMailbox() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now, count: 3)
    server.performDuring(.fetchBody, afterElements: 1) { server.resetValidity(of: "INBOX") }
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    #expect(folder.files.isEmpty)
    #expect(try await storedUIDs(harness.database, account.id)["INBOX"] == MessageUIDSet())
    try await harness.syncOnce(account)
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2, 3])
  }
}
