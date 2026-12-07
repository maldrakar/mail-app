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
// The time limit is a hang guard, not a measure of these tests: they run on a manual clock.
// Swift Testing counts it from the test's start, including the time spent waiting for a
// thread, so it also measures the load of the whole run; that is why the Linux CI job runs one
// test target per process.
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

  private func gatedAccount(_ harness: Harness, _ provider: any MailProvider) async throws
    -> Account
  {
    let account = makeAccount("alice")
    try await harness.database.createAccount(account)
    harness.servers.setProvider(provider, for: account.id)
    await harness.engine.add(account)
    return account
  }

  // MARK: Headers first

  /// A pass is reported finished when its headers are: the background download that follows
  /// shows only in the body status.
  @Test func aPassIsFinishedWhileItsBodiesStillDownload() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now)
    let provider = GatedBodyProvider(server: server, gating: [1])
    let account = try await gatedAccount(harness, provider)
    await harness.engine.start()
    await provider.gates[1]!.waitUntilEntered()
    let status = await harness.waitUntil {
      $0.accounts[account.id]?.finishedPasses == 1
        && $0.accounts[account.id]?.bodies.isDownloading == true
    }
    let alice = try #require(status.accounts[account.id])
    #expect(alice.activity == .idle)
    #expect(alice.lastSuccessfulSync == harness.clock.now)
    #expect(alice.bodies.downloadedCount == 0)
    provider.gates[1]!.open()
    let done = await harness.waitForBodies(account, runs: 1)
    #expect(done.bodies.downloadedCount == 6)
    #expect(done.finishedPasses == 1)
    await harness.engine.stop()
  }

  // MARK: Not starving the header sync

  /// "Sync now" during a long body download gets its pass after the body being fetched.
  @Test func syncNowGetsThroughWithinOneBody() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now)
    let provider = GatedBodyProvider(server: server, gating: [2])
    let account = try await gatedAccount(harness, provider)
    await harness.engine.start()
    await provider.gates[2]!.waitUntilEntered()
    await harness.engine.syncNow(account.id)
    provider.gates[2]!.open()
    await harness.waitUntil {
      ($0.accounts[account.id]?.finishedPasses ?? 0) >= 2
        && ($0.accounts[account.id]?.bodies.completedRuns ?? 0) >= 1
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
    let account = try await gatedAccount(harness, provider)
    let start = harness.clock.now
    await harness.engine.start()
    await provider.gates[3]!.waitUntilEntered()
    harness.clock.advance(by: .seconds(300))
    provider.gates[3]!.open()
    let status = await harness.waitUntil {
      ($0.accounts[account.id]?.finishedPasses ?? 0) >= 2
        && ($0.accounts[account.id]?.bodies.completedRuns ?? 0) >= 1
    }
    let between = callsAfterBodyFetch(3, server)
    #expect(between.contains(.listMailboxes))
    #expect(status.accounts[account.id]?.lastSuccessfulSync == start + 300)
    #expect(server.bodyFetches.count == 6)
    await harness.engine.stop()
  }

  /// A pass that is due while an on-demand fetch runs is not held up by it: only the
  /// background download waits for on-demand fetches.
  @Test func aPassDueDuringAnOnDemandFetchRuns() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = server(now: now, count: 2)
    let old = server.appendBody(9, received: now - 400 * day)
    let provider = GatedBodyProvider(server: server, gating: [1, 2])
    let account = try await gatedAccount(harness, provider)
    await harness.engine.start()
    await provider.gates[1]!.waitUntilEntered()
    let id = try await messageID(harness.database, account.id, old)
    let engine = harness.engine
    let opened = Task { try await engine.body(of: id) }
    await provider.gates[2]!.waitUntilEntered()
    // The background body ends; the download gives way to the on-demand fetch.
    provider.gates[1]!.open()
    await harness.waitUntil {
      $0.accounts[account.id]?.bodies.downloadedCount == 1
        && $0.accounts[account.id]?.bodies.isDownloading == false
    }
    await harness.clock.waitForSleepers(1)
    harness.clock.advance(by: .seconds(300))
    await harness.waitForPasses(account, 2)
    #expect(provider.fetchesStarted == 2, "the on-demand fetch still waits")

    provider.gates[2]!.open()
    _ = try await opened.value
    await harness.waitUntil { $0.accounts[account.id]?.bodies.downloadedCount == 3 }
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
    let account = try await gatedAccount(harness, provider)
    await harness.engine.start()
    await provider.gates[1]!.waitUntilEntered()

    // Headers are stored: open the old message while the background body waits.
    let id = try await messageID(harness.database, account.id, old)
    let engine = harness.engine
    let opened = Task { try await engine.body(of: id) }
    // Started while the background body still waits at its gate.
    await provider.gates[2]!.waitUntilEntered()

    // The background body finishes, then the download pauses: it ends its run without
    // starting another body.
    provider.gates[1]!.open()
    await harness.waitUntil {
      $0.accounts[account.id]?.bodies.downloadedCount == 1
        && $0.accounts[account.id]?.bodies.isDownloading == false
    }
    #expect(provider.fetchesStarted == 2, "the background download waits for the on-demand one")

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
    let account = try await gatedAccount(harness, provider)
    try await harness.syncOnce(account)
    let id = try await messageID(harness.database, account.id, old)
    let syncer = try #require(await harness.engine.syncer(account.id))

    let engine = harness.engine
    let progress = (ProgressLog(), ProgressLog())
    let first = Task { try await engine.body(of: id, progress: progress.0.handler) }
    await provider.gates[1]!.waitUntilEntered()
    let second = Task { try await engine.body(of: id, progress: progress.1.handler) }
    await syncer.waitForOnDemand { $0.onDemand[id]?.waiters.count == 2 }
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
    await syncer.waitForOnDemand { $0.onDemand[id]?.waiters.count == 2 }
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(server.hangingCalls == 1, "the other caller still waits")
    second.cancel()
    await #expect(throws: CancellationError.self) { try await second.value }
    // The fetch ended (its hanging call with it).
    await syncer.waitForOnDemand { $0.onDemandRunning == 0 }
    #expect(server.hangingCalls == 0)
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

  /// A full device on demand is reported as such, at every step of the write, and nothing of
  /// the body is left.
  @Test(arguments: BodyStore.WritePoint.allCases.filter { $0 != .afterRecord })
  func aFullDeviceOnDemandIsReportedAsOutOfSpace(_ point: BodyStore.WritePoint) async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = FakeMailServer()
    server.appendBody(1, received: now - day)
    let old = server.appendBody(2, received: now - 400 * day, size: 40_000)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    let id = try await messageID(harness.database, account.id, old)
    let store = try #require(await harness.engine.bodyStore)
    store.setTestHook { at, _ in
      if at == point { throw BodyFileError("writing a body file", ENOSPC) }
    }
    await #expect(
      throws: BodyFetchError(.outOfSpace, detail: "writing a body file failed (error \(ENOSPC))")
    ) { try await harness.engine.body(of: id) }
    #expect(folder.temporaryFiles.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: folder.file(account.id, id).path))
    #expect(try await harness.database.bodyRecord(of: id)?.state == .notDownloaded)
    store.setTestHook(nil)
    let body = try await harness.engine.body(of: id)
    #expect(try body.mappedData() == server.body(uid: old, in: "INBOX"))
  }

  /// A store directory that is not the store's makes on-demand fetches fail as a storage
  /// failure, without touching it.
  @Test func anUnusableStoreOnDemandIsAStorageFailure() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = FakeMailServer()
    server.appendBody(1, received: now - day)
    let old = server.appendBody(2, received: now - 400 * day)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    let id = try await messageID(harness.database, account.id, old)
    try FileManager.default.removeItem(
      at: folder.store.appendingPathComponent(BodyStore.markerName))
    await #expect(
      throws: BodyFetchError(
        .storageFailed, detail: "the bodies store has no marker: the directory is not the store's")
    ) { try await harness.engine.body(of: id) }
    #expect(folder.files.count == 1)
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

  /// An account held by a pass (its password was rejected) is not signed in to on demand.
  @Test func anAccountHeldByAPassIsNotSignedInToOnDemand() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = FakeMailServer()
    let old = server.appendBody(1, received: now - 400 * day)
    let provider = GatedSignInProvider(server: server, gating: [], rejecting: [2])
    let account = try await gatedAccount(harness, provider)
    try await harness.syncOnce(account)
    let id = try await messageID(harness.database, account.id, old)
    await harness.engine.start()
    let held = await harness.waitForPasses(account, 1)
    let issue = SyncIssue(kind: .authenticationRejected, detail: "wrong password")
    #expect(held.activity == .needsAttention(issue))
    for _ in 0..<3 {
      await #expect(throws: BodyFetchError(.needsAttention, issue: issue)) {
        try await harness.engine.body(of: id)
      }
    }
    #expect(provider.openings == 2)
    await harness.engine.stop()
  }

  /// New credentials arriving while an on-demand sign-in is being refused are not undone by
  /// that refusal: the account is not held, and the next fetch signs in with them.
  @Test func credentialsUpdatedDuringARefusedOnDemandSignInAreKept() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = FakeMailServer()
    let old = server.appendBody(1, received: now - 400 * day)
    let provider = GatedSignInProvider(server: server, gating: [2], rejecting: [2])
    let account = try await gatedAccount(harness, provider)
    try await harness.syncOnce(account)
    let id = try await messageID(harness.database, account.id, old)
    let syncer = try #require(await harness.engine.syncer(account.id))

    let engine = harness.engine
    let opened = Task { try await engine.body(of: id) }
    await provider.gates[2]!.waitUntilEntered()
    await harness.engine.update(account)
    provider.gates[2]!.open()
    let issue = SyncIssue(kind: .authenticationRejected, detail: "wrong password")
    await #expect(throws: BodyFetchError(.needsAttention, issue: issue)) {
      try await opened.value
    }
    #expect(await syncer.heldIssue == nil)
    let body = try await engine.body(of: id)
    #expect(try body.mappedData() == server.body(uid: old, in: "INBOX"))
    #expect(provider.openings == 3)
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

  /// A body whose response the provider cannot take (`messageTooLarge`, for IMAP an element of
  /// the FETCH response over its size limit): asking again gets the same answer, so it is given
  /// up for good at once, and the run goes on with the next body on a new session; later runs
  /// never ask for it again (it used to be retried every cool-down, for ever). On demand still
  /// tries it.
  ///
  /// This pins the engine's side only: the fake injects `messageTooLarge` directly, so the test
  /// passes whatever the IMAP provider reports. That the provider maps a response too large to
  /// `messageTooLarge` only when it is the body's own is proven in `BodyFetchTests`
  /// (`MailProviderIMAPTests`): `aQuotedBodyOverTheLimitIsTooLargeForThatMessage` and
  /// `anOversizedElementInTheBodysResponseIsTooLargeForThatMessage` for the mapping, and the
  /// tests of oversized responses not known to be the body's (another message's, a `VANISHED`,
  /// an element before the body's own UID), which stay `permanent`.
  @Test func aBodyWhoseResponseCannotBeTakenIsGivenUpAtOnce() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let start = harness.clock.now
    let server = server(now: start, count: 3)
    // UID 1 cannot be taken by the background download, then is served (on demand).
    let provider = FailingBodyProvider(server: server, clock: harness.clock) { _, uid, attempt in
      uid == 1 && attempt == 1
        ? MailProviderError(.messageTooLarge, "response too large", uid: 1, sessionEnded: true)
        : nil
    }
    let account = try await gatedAccount(harness, provider)
    await harness.engine.start()
    let first = await harness.waitForBodies(account, runs: 1)
    #expect(provider.fetches(uid: 1) == 1)
    #expect(first.bodies.downloadedCount == 2)
    #expect(first.bodies.failedCount == 1)
    let id = try await messageID(harness.database, account.id, 1)
    #expect(try await harness.database.bodyRecord(of: id)?.failure == "messageTooLarge")
    // Past the cool-down, and over later runs: never asked for again in the background.
    harness.clock.advance(by: SyncPolicy.testing.bodyCoolDown + .seconds(1))
    for runs in 2...3 {
      await harness.engine.syncNow(account.id)
      await harness.waitForBodies(account, runs: runs)
    }
    #expect(provider.fetches(uid: 1) == 1)
    #expect(harness.engine.status.accounts[account.id]?.bodies.failedCount == 1)
    let body = try await harness.engine.body(of: id)
    #expect(try body.mappedData() == server.body(uid: 1, in: "INBOX"))
    #expect(try await harness.database.bodyRecord(of: id)?.failure == nil)
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2, 3])
    await harness.engine.stop()
  }

  /// A body the server refuses for the message itself (the mailbox serves the others): set
  /// aside at first, with its mailbox skipped for the run; refused again after the mailbox
  /// served another body, it is given up for good, and later passes do not ask for it. On
  /// demand still tries it.
  @Test func aBodyRefusedForTheMessageIsGivenUpAfterTheMailboxServedAnother() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now, count: 3)
    // UID 1 is refused by the background download (twice), then served (on demand).
    let provider = FailingBodyProvider(server: server, clock: harness.clock) { _, uid, attempt in
      uid == 1 && attempt <= 2
        ? MailProviderError(.permanent, "NO refused", sessionEnded: false) : nil
    }
    let account = try await gatedAccount(harness, provider)
    await harness.engine.start()
    // The first run: UID 1 refused, its mailbox skipped for the rest of the run.
    let first = await harness.waitForBodies(account, runs: 1)
    #expect(provider.fetches(uid: 1) == 1)
    #expect(provider.fetches(uid: 2) == 0)
    #expect(first.bodies.downloadedCount == 0)
    #expect(first.bodies.failedCount == 1, "set aside")
    let refused = try await messageID(harness.database, account.id, 1)
    #expect(try await harness.database.bodyRecord(of: refused)?.failure == nil, "not for good")

    // The next run: UID 2 comes, so the mailbox works; UID 1 is asked for again and refused
    // again: given up for good (the mailbox skipped again).
    await harness.engine.syncNow(account.id)
    let second = await harness.waitForBodies(account, runs: 2)
    #expect(provider.fetches(uid: 1) == 2)
    #expect(provider.fetches(uid: 3) == 0)
    #expect(second.bodies.downloadedCount == 1)
    #expect(second.bodies.failedCount == 1)
    #expect(try await harness.database.bodyRecord(of: refused)?.failure == "permanent")
    for runs in 3...4 {
      await harness.engine.syncNow(account.id)
      await harness.waitForBodies(account, runs: runs)
    }
    #expect(provider.fetches(uid: 1) == 2, "never asked for again in the background")
    #expect(harness.engine.status.accounts[account.id]?.bodies.downloadedCount == 2)
    let body = try await harness.engine.body(of: refused)
    #expect(try body.mappedData() == server.body(uid: 1, in: "INBOX"))
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2, 3])
    await harness.engine.stop()
  }

  /// A mailbox that refuses every body (locked, say): one refused fetch per run, the other
  /// mailboxes go on, and no body is given up for good; once the mailbox works again (after
  /// the cool-down), its bodies all come.
  @Test func aMailboxRefusingEveryBodyNeverGivesOneUp() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let start = harness.clock.now
    let server = server(now: start, count: 3)
    server.appendBody(7, received: start - 3_600, to: "Archive")
    server.appendBody(8, received: start - 7_200, to: "Archive")
    let locked = Flag()
    locked.set()
    let provider = FailingBodyProvider(server: server, clock: harness.clock) { path, _, _ in
      path == "INBOX" && locked.isSet
        ? MailProviderError(.permanent, "NO Mailbox is locked", sessionEnded: false) : nil
    }
    let account = try await gatedAccount(harness, provider)
    await harness.engine.start()
    var status = await harness.waitForBodies(account, runs: 1)
    #expect(status.bodies.downloadedCount == 2, "the other mailbox goes on")
    for runs in 2...5 {
      // One refused fetch per run, until every body of the mailbox is set aside.
      #expect(provider.fetchTimes().count == 2 + min(runs - 1, 3), "before run \(runs)")
      await harness.engine.syncNow(account.id)
      status = await harness.waitForBodies(account, runs: runs)
    }
    #expect((1...3).map { provider.fetches(uid: $0) } == [1, 1, 1])
    #expect(status.bodies.failedCount == 3)
    for uid in UInt32(1)...3 {
      let id = try await messageID(harness.database, account.id, uid)
      #expect(try await harness.database.bodyRecord(of: id)?.failure == nil, "UID \(uid)")
    }

    // Unlocked; after the cool-down, the first body comes, which brings the others back.
    locked.clear()
    await harness.clock.waitForSleepers(1)
    harness.clock.advance(to: start + 86_400 + 300)
    status = await harness.waitUntil {
      $0.accounts[account.id]?.bodies.downloadedCount == 5
        && $0.accounts[account.id]?.bodies.isDownloading == false
    }.accounts[account.id]!
    #expect(status.bodies.failedCount == 0)
    #expect((1...3).map { provider.fetches(uid: $0) } == [2, 2, 2])
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2, 3])
    await harness.engine.stop()
  }

  /// A body whose download keeps failing after part of it arrived is retried with the usual
  /// backoff; after the policy's attempts it is set aside for the cool-down (the others go
  /// on), then tried again: nothing gives a body up for good because the connection failed.
  @Test func aBodyThatKeepsFailingIsSetAsideThenTriedAgain() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    var policy = SyncPolicy.testing
    policy.bodyCoolDown = .seconds(86_400)
    let harness = try Harness(policy: policy, bodiesDirectory: folder.url)
    let start = harness.clock.now
    let server = FakeMailServer()
    server.appendBody(1, received: start - 3_600, size: 40_000)
    server.appendBody(2, received: start - 7_200)
    server.appendBody(3, received: start - 10_800)
    for _ in 0..<3 { server.failNext(.fetchBody, with: transient(), afterElements: 1) }
    let account = try await addAccount(harness, "alice", server: server)
    await harness.engine.start()
    var now = start
    for (attempt, delay) in [(1, 5.0), (2, 10)] {
      await harness.clock.waitForSleepers(1)
      #expect(harness.clock.sleeperDeadlines == [now + delay], "attempt \(attempt)")
      #expect(server.bodyFetchCount(uid: 1) == attempt)
      #expect(server.sessionCount == attempt)
      now += delay
      harness.clock.advance(to: now)
    }
    // The third failure sets the body aside; the download goes on with the others after the
    // next delay.
    await harness.clock.waitForSleepers(1)
    #expect(harness.clock.sleeperDeadlines == [now + 20])
    now += 20
    harness.clock.advance(to: now)
    let first = await harness.waitForBodies(account, runs: 1)
    #expect(first.bodies.failedCount == 1)
    #expect(first.bodies.downloadedCount == 2)
    #expect(first.finishedPasses == 1)
    #expect(server.bodyFetchCount(uid: 1) == 3)

    // A day later, it is tried again, and comes.
    await harness.clock.waitForSleepers(1)
    harness.clock.advance(to: start + 15 + 86_400)
    let second = await harness.waitForBodies(account, runs: 2)
    #expect(second.bodies.failedCount == 0)
    #expect(second.bodies.downloadedCount == 3)
    #expect(server.bodyFetchCount(uid: 1) == 4)
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2, 3])
    await harness.engine.stop()
  }

  /// Advances the clock from sleeper to sleeper (the account's waits) up to `end`.
  private func runClock(_ harness: Harness, until end: Date) async {
    while true {
      await harness.clock.waitForSleepers(1)
      guard let next = harness.clock.sleeperDeadlines.min(), next <= end else { return }
      harness.clock.advance(to: next)
    }
  }

  /// A body on which the server always drops the connection before any byte (the reviewer's
  /// scenario), over six hours: it never blocks the others, which all come in the first run;
  /// it is asked for once per pass, set aside after the policy's five failures (each counted
  /// because the pass before had succeeded), tried again after the cool-down, and the download
  /// opens one session of its own in all.
  @Test func aBodyAlwaysDroppingTheConnectionDoesNotBlockTheOthers() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    var policy = SyncPolicy.testing
    policy.bodyCoolDown = .seconds(7_200)
    let harness = try Harness(policy: policy, bodiesDirectory: folder.url)
    let start = harness.clock.now
    let server = server(now: start, count: 4)
    let provider = FailingBodyProvider(server: server, clock: harness.clock) { _, uid, _ in
      uid == 1 ? MailProviderError(.transient, "connection reset", sessionEnded: true) : nil
    }
    let account = try await gatedAccount(harness, provider)
    await harness.engine.start()
    let first = await harness.waitForBodies(account, runs: 1)
    #expect(first.bodies.downloadedCount == 3, "the others, in the first run")
    #expect(first.bodies.failedCount == 0)
    #expect(provider.fetches(uid: 1) == 1)

    await runClock(harness, until: start + 6 * 3_600)
    let status = try #require(harness.engine.status.accounts[account.id])
    // Five passes, set aside for two hours, five more, and so on.
    let periods: [Double] = [0, 28, 56].flatMap { first in
      (first..<first + 5).map { Double($0) * 300 }
    }
    #expect(provider.fetchTimes(uid: 1) == periods.map { start + $0 })
    #expect(status.finishedPasses == 73)
    #expect(status.bodies.downloadedCount == 3)
    #expect(status.bodies.failedCount == 1, "set aside since 5 hours")
    #expect(server.sessionCount == status.finishedPasses + 1, "one for the download")
    let id = try await messageID(harness.database, account.id, 1)
    #expect(try await harness.database.bodyRecord(of: id)?.failure == nil, "not for good")
    await harness.engine.stop()
  }

  /// An outage (no pass succeeds, no body comes) sets no body aside, however long: the
  /// failures before the first byte count only with evidence that the connection works.
  @Test func anOutageSetsNoBodyAside() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let start = harness.clock.now
    let server = server(now: start, count: 2)
    let down = Flag()
    down.set()
    let dropped = MailProviderError(.transient, "connection reset", sessionEnded: true)
    // The headers mostly come (a pass gets through the mailboxes but fails one): the download
    // runs after each pass, and every body fails before its first byte.
    let provider = FailingBodyProvider(
      server: server, clock: harness.clock, failure: { _, _, _ in down.isSet ? dropped : nil },
      statusFailure: { path in path == "Sent" && down.isSet ? dropped : nil })
    let account = try await gatedAccount(harness, provider)
    await harness.engine.start()
    await runClock(harness, until: start + 3_600)
    var status = try #require(harness.engine.status.accounts[account.id])
    #expect(status.finishedPasses > 20)
    #expect(provider.fetches(uid: 1) == status.finishedPasses)
    #expect(provider.fetches(uid: 2) == status.finishedPasses)
    #expect(status.bodies.failedCount == 0)
    #expect(status.bodies.downloadedCount == 0)

    down.clear()
    await runClock(harness, until: start + 3_600 + 120)
    status = await harness.waitForBodies(account, runs: 1)
    #expect(status.bodies.downloadedCount == 2)
    #expect(status.bodies.failedCount == 0)
    await harness.engine.stop()
  }

  /// Every body drops the connection before its first byte, so runs end failed and are tried
  /// again within the period: the successful pass before counts one failure against each body,
  /// not one per run, so the bodies are set aside only after five passes.
  @Test func aPassVouchesForOneFailurePerBody() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let start = harness.clock.now
    let server = server(now: start, count: 6)
    let provider = FailingBodyProvider(server: server, clock: harness.clock) { _, _, _ in
      MailProviderError(.transient, "connection reset", sessionEnded: true)
    }
    let account = try await gatedAccount(harness, provider)
    await harness.engine.start()
    await runClock(harness, until: start + 299)
    var status = try #require(harness.engine.status.accounts[account.id])
    // Runs at 0, 5, 15, 35, 75, 135, 195 and 255 s, each losing five sessions.
    #expect(provider.fetchTimes(uid: 1).count == 8)
    #expect(provider.fetchTimes().count == 40)
    #expect(status.bodies.failedCount == 0)
    await runClock(harness, until: start + 4 * 300 - 1)
    status = try #require(harness.engine.status.accounts[account.id])
    #expect(status.finishedPasses == 4)
    #expect(status.bodies.failedCount == 0)
    // The fifth pass's run (after the backoff, under a minute).
    await runClock(harness, until: start + 4 * 300 + 59)
    status = try #require(harness.engine.status.accounts[account.id])
    #expect(status.bodies.failedCount == 5, "the fifth pass; the sixth body was never asked for")
    #expect(provider.fetches(uid: 6) == 0)
    await harness.engine.stop()
  }

  /// A body download that keeps failing backs off across passes: the delay goes on growing to
  /// the policy's maximum instead of starting again at every pass (every 300 s here), so
  /// sessions stay few; the body coming at last resets it.
  @Test func theBodyBackoffGrowsAcrossPasses() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    var policy = SyncPolicy.testing
    policy.retryMaximumDelay = .seconds(900)
    policy.bodyAttemptLimit = 1_000
    let harness = try Harness(policy: policy, bodiesDirectory: folder.url)
    let start = harness.clock.now
    let server = server(now: start, count: 1)
    // The connection drops after part of the body, 15 times.
    for _ in 0..<15 { server.failNext(.fetchBody, with: transient(), afterElements: 1) }
    let provider = FailingBodyProvider(server: server, clock: harness.clock) { _, _, _ in nil }
    let account = try await gatedAccount(harness, provider)
    await harness.engine.start()
    await runClock(harness, until: start + 8_000)
    let status = try #require(harness.engine.status.accounts[account.id])
    // Delays 5, 10, 20, ... up to 900, across the passes; the 16th run gets the body.
    let offsets: [Double] = [
      0, 5, 15, 35, 75, 155, 315, 635, 1_275, 2_175, 3_075, 3_975, 4_875, 5_775, 6_675, 7_575,
    ]
    #expect(provider.fetchTimes(uid: 1) == offsets.map { start + $0 })
    #expect(status.bodies.downloadedCount == 1)
    #expect(status.finishedPasses == 27)
    // Each pass opens a session; each run after the first (on the first pass's session) one
    // more.
    #expect(server.sessionCount == status.finishedPasses + offsets.count - 1)

    // The body that came reset the backoff: a new message's body failing once is tried again
    // after the first delay, not the maximum.
    let uid = server.appendBody(2, received: start + 8_000)
    server.failNext(.fetchBody, with: transient(), afterElements: 1)
    await runClock(harness, until: start + 8_100 + 5)
    #expect(provider.fetchTimes(uid: uid) == [start + 8_100, start + 8_105])
    let last = try #require(harness.engine.status.accounts[account.id])
    #expect(last.bodies.downloadedCount == 2)
    await harness.engine.stop()
  }

  /// A server that accepts sign-ins and drops every body fetch before its first byte, with the
  /// default delays and the shortest jitter: each run loses five sessions, and the runs back
  /// off to the body download's own maximum (4 hours, less half for the jitter), not the
  /// pass's 15 minutes. So the first day costs 23 runs (115 sessions) and the next 12 (60),
  /// where it used to cost about 200 runs (nearly 1,000 sessions) every day.
  @Test func bodiesFailingWithoutProgressCostFewSessionsADay() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let defaults = SyncPolicy()
    var policy = SyncPolicy.testing
    policy.retryMaximumDelay = defaults.retryMaximumDelay
    policy.bodyRetryMaximumDelay = defaults.bodyRetryMaximumDelay
    let harness = try Harness(
      policy: policy, random: 0.999_999, bodiesDirectory: folder.url)
    let start = harness.clock.now
    let server = server(now: start, count: 400)
    let provider = FailingBodyProvider(server: server, clock: harness.clock) { _, _, _ in
      MailProviderError(.transient, "connection reset", sessionEnded: true)
    }
    let account = try await gatedAccount(harness, provider)
    await harness.engine.start()
    await runClock(harness, until: start + 2 * 86_400 - 1)
    let fetches = provider.fetchTimes()
    let day = 86_400.0
    let firstDay = fetches.filter { $0 < start + day }.count
    let secondDay = fetches.filter { $0 >= start + day }.count
    #expect(firstDay == 23 * 5)
    #expect(secondDay == 12 * 5)
    let status = try #require(harness.engine.status.accounts[account.id])
    #expect(status.finishedPasses == 2 * 288)
    #expect(status.bodies.downloadedCount == 0)
    // Every fetch lost its session; only the first run started on a pass's session.
    #expect(server.sessionCount == status.finishedPasses + fetches.count - 1)
    await harness.engine.stop()
  }

  /// Every body fetch hangs for two minutes before the connection drops (a server that stops
  /// answering, until the inactivity timeout), so a run reaches the next pass before it loses
  /// its five sessions and gives way. That is no progress either: it backs off, and the first
  /// day costs at most the 115 sessions above, not two or three every five minutes (about 700).
  @Test func runsThatGiveWayWithoutProgressBackOffToo() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let defaults = SyncPolicy()
    var policy = SyncPolicy.testing
    policy.retryMaximumDelay = defaults.retryMaximumDelay
    policy.bodyRetryMaximumDelay = defaults.bodyRetryMaximumDelay
    let harness = try Harness(
      policy: policy, random: 0.999_999, bodiesDirectory: folder.url)
    let start = harness.clock.now
    let server = server(now: start, count: 400)
    let clock = harness.clock
    let provider = FailingBodyProvider(server: server, clock: clock) { _, _, _ in
      clock.advance(by: .seconds(120))
      return MailProviderError(.transient, "timed out", sessionEnded: true)
    }
    let account = try await gatedAccount(harness, provider)
    await harness.engine.start()
    await runClock(harness, until: start + 86_400)
    let fetches = provider.fetchTimes().filter { $0 < start + 86_400 }
    #expect(fetches.count > 0)
    #expect(fetches.count <= 23 * 5)
    #expect(harness.engine.status.accounts[account.id]?.bodies.downloadedCount == 0)
    await harness.engine.stop()
  }

  /// Every body fetch drops the connection before its first byte until the download's backoff
  /// is hours long; then the server recovers, and a body opened on demand arrives. That proves
  /// bodies can be fetched: the backoff is reset and the background download goes on at once,
  /// without the clock moving, instead of waiting out the hours left (up to the 4-hour maximum).
  @Test func aBodyFetchedOnDemandEndsTheDownloadsBackoff() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    var policy = SyncPolicy.testing
    policy.bodyRetryMaximumDelay = SyncPolicy().bodyRetryMaximumDelay
    // No body is set aside meanwhile: every one is wanted when the server recovers.
    policy.bodyNoByteFailureLimit = 1_000
    let harness = try Harness(policy: policy, random: 0.999_999, bodiesDirectory: folder.url)
    let start = harness.clock.now
    let count = 20
    let server = server(now: start, count: count)
    let recovered = Flag()
    let provider = FailingBodyProvider(server: server, clock: harness.clock) { _, _, _ in
      recovered.isSet
        ? nil : MailProviderError(.transient, "connection reset", sessionEnded: true)
    }
    let account = try await gatedAccount(harness, provider)
    await harness.engine.start()
    await runClock(harness, until: start + 4 * 3_600)
    let syncer = try #require(await harness.engine.syncer(account.id))
    let retryAt = try #require(await syncer.bodyRetryAt)
    #expect(await syncer.bodyRetryAttempt >= 10, "the backoff is long")
    #expect(retryAt.timeIntervalSince(harness.clock.now) > 1_800)
    #expect(harness.engine.status.accounts[account.id]?.bodies.downloadedCount == 0)

    recovered.set()
    let now = harness.clock.now
    let id = try await messageID(harness.database, account.id, 1)
    let body = try await harness.engine.body(of: id)
    #expect(try body.mappedData() == server.body(uid: 1, in: "INBOX"))
    #expect(await syncer.bodyRetryAt == nil)
    // The on-demand fetch woke the task: it downloads the rest, then waits again.
    _ = await syncer.waitUntilWaiting()
    #expect(harness.clock.now == now)
    #expect(harness.engine.status.accounts[account.id]?.bodies.downloadedCount == count)
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == Set(1...UInt32(count)))
    await harness.engine.stop()
  }

  /// A server that ends the session on every body (a protocol violation): the download stops
  /// for the pass after a few sessions, so it never reconnects in a loop; each body is asked
  /// for at most once per pass, and none is given up for good.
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
    let first = await harness.waitUntil {
      $0.accounts[account.id]?.bodies.isDownloading == false && server.bodyFetches.count == 5
    }
    #expect(first.accounts[account.id]?.activity == .idle)
    #expect(first.accounts[account.id]?.bodies.failedCount == 0)
    #expect(first.accounts[account.id]?.bodies.completedRuns == 0)
    #expect(server.bodyFetches.map(\.uid) == [1, 2, 3, 4, 5])
    #expect(server.sessionCount == 5)

    // The next pass: three more fail (each once), the others come.
    await harness.engine.syncNow(account.id)
    let second = await harness.waitForBodies(account, runs: 1)
    #expect(second.bodies.downloadedCount == 5)
    #expect(second.bodies.failedCount == 0)
    #expect(server.bodyFetches.count == 13)
    #expect(server.sessionCount == 9)
    await harness.engine.syncNow(account.id)
    let third = await harness.waitForBodies(account, runs: 2)
    #expect(third.bodies.downloadedCount == 8)
    #expect(server.bodyFetches.count == 16)
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == Set(1...8))
    await harness.engine.stop()
  }

  /// A body that breaks the session every time is set aside after the policy's attempts (one
  /// per pass), for the cool-down, then tried again: never given up for good.
  @Test func aBodyBreakingTheSessionIsSetAsideThenTriedAgain() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let start = harness.clock.now
    let server = server(now: start, count: 1)
    for _ in 0..<3 {
      server.failNext(
        .fetchBody, with: MailProviderError(.permanent, "protocol error", sessionEnded: true))
    }
    let account = try await addAccount(harness, "alice", server: server)
    await harness.engine.start()
    var status = await harness.waitForBodies(account, runs: 1)
    #expect(status.bodies.downloadedCount == 0)
    #expect(status.bodies.failedCount == 0)
    for runs in 2...4 {
      await harness.engine.syncNow(account.id)
      status = await harness.waitForBodies(account, runs: runs)
    }
    // Three attempts (one per pass), then set aside: the fourth pass does not ask for it.
    #expect(server.bodyFetchCount(uid: 1) == 3)
    #expect(status.bodies.failedCount == 1)
    let id = try await messageID(harness.database, account.id, 1)
    #expect(try await harness.database.bodyRecord(of: id)?.failure == nil, "not for good")

    await harness.clock.waitForSleepers(1)
    harness.clock.advance(to: start + 86_400 + 1)
    status = await harness.waitForBodies(account, runs: 5)
    #expect(status.bodies.failedCount == 0)
    #expect(status.bodies.downloadedCount == 1)
    #expect(server.bodyFetchCount(uid: 1) == 4)
    await harness.engine.stop()
  }

  /// Opening a session for the body download fails for a reason that is about no body (here,
  /// a permanent failure): the download stops for the pass, and the body it was about to fetch
  /// is left as it was: neither given up nor counted an attempt (with one attempt allowed, an
  /// attempt would set it aside).
  @Test(arguments: [true, false])
  func aSessionThatCannotBeOpenedSaysNothingAboutTheBody(_ sessionEnded: Bool) async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    var policy = SyncPolicy.testing
    policy.bodyAttemptLimit = 1
    let harness = try Harness(policy: policy, bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now, count: 2)
    // The first body: the connection drops before it starts (not an attempt); the download
    // goes on with the second body, and cannot open a session for it.
    server.failNext(.fetchBody, with: transient(), afterElements: 0)
    server.failNext(
      .openSession,
      with: MailProviderError(.permanent, "invalid settings", sessionEnded: sessionEnded),
      skippingCalls: 1)
    let account = try await addAccount(harness, "alice", server: server)
    let start = harness.clock.now
    await harness.engine.start()
    await harness.clock.waitForSleepers(1)
    #expect(harness.clock.sleeperDeadlines == [start + 300], "stopped until the next pass")
    let first = try #require(harness.engine.status.accounts[account.id])
    #expect(first.bodies.isDownloading == false)
    #expect(first.bodies.failedCount == 0)
    #expect(first.bodies.completedRuns == 0)
    #expect(server.bodyFetches.count == 1)
    #expect(server.sessionCount == 2)
    for uid in UInt32(1)...2 {
      let id = try await messageID(harness.database, account.id, uid)
      #expect(try await harness.database.bodyRecord(of: id)?.failure == nil)
    }
    await harness.engine.syncNow(account.id)
    let done = await harness.waitForBodies(account, runs: 1)
    #expect(done.bodies.downloadedCount == 2)
    #expect(done.bodies.failedCount == 0)
    await harness.engine.stop()
  }

  /// A server that lacks something the body download needs: the download stops for the pass at
  /// the first body, which only counts an attempt.
  @Test func anUnsupportedBodyFetchStopsTheDownloadForThePass() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now, count: 3)
    server.failNext(
      .fetchBody, with: MailProviderError(.unsupported, "no such extension", sessionEnded: false))
    let account = try await addAccount(harness, "alice", server: server)
    await harness.engine.start()
    let first = await harness.waitUntil {
      $0.accounts[account.id]?.bodies.isDownloading == false && server.bodyFetches.count == 1
    }
    #expect(first.accounts[account.id]?.bodies.failedCount == 0)
    #expect(first.accounts[account.id]?.bodies.downloadedCount == 0)
    await harness.engine.syncNow(account.id)
    let done = await harness.waitForBodies(account, runs: 1)
    #expect(done.bodies.downloadedCount == 3)
    #expect(server.bodyFetches.count == 4)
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
    let issue = SyncIssue(kind: .authenticationRejected, detail: "wrong password")
    let status = await harness.waitUntil {
      $0.accounts[account.id]?.activity == .needsAttention(issue)
    }
    #expect(status.accounts[account.id]?.finishedPasses == 1)
    #expect(await harness.engine.syncer(account.id)?.heldIssue == issue)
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

  // MARK: Tidying without a connection

  /// An account held for its password still evicts bodies, when its retention shrinks and as
  /// time passes; it signs in to nothing meanwhile.
  @Test func aHeldAccountStillEvictsBodies() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = FakeMailServer()
    server.appendBody(1, received: now - 5 * day)
    server.appendBody(2, received: now - 20 * day)
    let provider = GatedSignInProvider(server: server, gating: [], rejecting: [2])
    var account = try await gatedAccount(harness, provider)
    let id = account.id
    await harness.engine.start()
    await harness.waitForBodies(account, runs: 1)
    #expect(folder.files.count == 2)
    await harness.engine.syncNow(account.id)
    let issue = SyncIssue(kind: .authenticationRejected, detail: "wrong password")
    await harness.waitUntil { $0.accounts[id]?.activity == .needsAttention(issue) }

    account.bodyRetention = .days(10)
    try await harness.database.updateAccount(account)
    await harness.engine.apply(account)
    await harness.waitUntil { $0.accounts[id]?.bodies.downloadedCount == 1 }
    #expect(folder.files.count == 1)

    // Six days later the other one is outside the period too.
    await harness.clock.waitForSleepers(1)
    harness.clock.advance(by: .seconds(6 * day))
    await harness.waitUntil { $0.accounts[id]?.bodies.downloadedCount == 0 }
    #expect(folder.files.isEmpty)
    #expect(provider.openings == 2)
    #expect(try await storedUIDs(harness.database, account.id)["INBOX"] == [1...2])
    await harness.engine.stop()
  }

  /// An account that cannot reach its server (no network) still evicts bodies, when its
  /// retention shrinks and as time passes.
  @Test func anOfflineAccountStillEvictsBodies() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = FakeMailServer()
    server.appendBody(1, received: now - 5 * day)
    server.appendBody(2, received: now - 20 * day)
    let provider = GatedSignInProvider(
      server: server, gating: [], rejecting: Set(2...1_000), failure: transient("no network"))
    var account = try await gatedAccount(harness, provider)
    let id = account.id
    await harness.engine.start()
    await harness.waitForBodies(account, runs: 1)
    #expect(folder.files.count == 2)
    await harness.engine.syncNow(account.id)
    await harness.waitUntil { status in
      if case .waitingToRetry = status.accounts[id]?.activity { return true }
      return false
    }

    account.bodyRetention = .days(10)
    try await harness.database.updateAccount(account)
    await harness.engine.apply(account)
    await harness.waitUntil { $0.accounts[id]?.bodies.downloadedCount == 1 }
    #expect(folder.files.count == 1)

    // Six days later the other one is outside the period too.
    await harness.clock.waitForSleepers(1)
    harness.clock.advance(by: .seconds(6 * day))
    await harness.waitUntil { $0.accounts[id]?.bodies.downloadedCount == 0 }
    #expect(folder.files.isEmpty)
    #expect(server.bodyFetches.count == 2)
    #expect(try await storedUIDs(harness.database, account.id)["INBOX"] == [1...2])
    await harness.engine.stop()
  }
}
