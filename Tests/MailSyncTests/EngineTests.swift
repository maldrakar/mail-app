import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Synchronization
import Testing

@testable import MailSync

private let periodic: TimeInterval = 300

// MARK: - Failures and retries

@Suite(.timeLimit(.minutes(1)))
struct RetryTests {
  @Test func retryDelaysGrowExponentiallyUpToTheMaximumWithinTheJitterBounds() {
    let policy = SyncPolicy(
      retryBaseDelay: .seconds(5), retryMaximumDelay: .seconds(60), retryJitter: 0.5)
    let nominal: [TimeInterval] = [5, 10, 20, 40, 60, 60, 60]
    for (index, value) in nominal.enumerated() {
      let attempt = index + 1
      #expect(policy.retryDelay(attempt: attempt, random: 0) == value)
      #expect(policy.retryDelay(attempt: attempt, random: 0.5) == value * 0.75)
      let shortest = policy.retryDelay(attempt: attempt, random: 0.999_999)
      #expect(shortest > value * 0.5 && shortest < value)
    }
    #expect(policy.retryDelay(attempt: 1_000_000, random: 0) == 60)
    #expect(policy.retryDelay(attempt: 1, random: 7) == 2.5, "random values are clamped")
    #expect(SyncPolicy(retryJitter: 3).retryJitter == 0.9, "a delay never shrinks to nothing")
  }

  /// Transient failures are retried forever on a new session, after 5, 10, 20, 40, 60, 60
  /// seconds; nothing happens before a deadline; success resets the delay.
  @Test func transientFailuresAreRetriedWithBackoffOnANewSession() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    let issue = SyncIssue(kind: .transient, detail: "server unavailable")
    for _ in 0..<6 { server.failNext(.openSession, with: transient("server unavailable")) }
    let account = try await harness.addAccount(server: server)
    await harness.engine.start()

    var now = harness.clock.now
    for (index, delay) in [5.0, 10, 20, 40, 60, 60].enumerated() {
      let status = await harness.waitForPasses(account, index + 1)
      #expect(status.activity == .waitingToRetry(until: now + delay, issue: issue))
      #expect(server.sessionCount == index + 1)
      await harness.clock.waitForSleepers(1)
      #expect(harness.clock.sleeperDeadlines == [now + delay])
      harness.clock.advance(by: .seconds(delay - 0.001))
      #expect(harness.clock.sleeperDeadlines == [now + delay], "still waiting just before")
      #expect(server.sessionCount == index + 1)
      now += delay
      harness.clock.advance(to: now)
    }
    let recovered = await harness.waitForPasses(account, 7)
    #expect(recovered.activity == .idle)
    #expect(recovered.lastSuccessfulSync == now)
    #expect(recovered.nextSync == now + periodic)
    #expect(server.sessionCount == 7)
    try await expectInSync(harness.database, account.id, server)

    // After a success, the next failure waits the base delay again.
    server.failNext(.status, with: transient("server unavailable"))
    await harness.clock.waitForSleepers(1)
    now += periodic
    harness.clock.advance(to: now)
    let again = await harness.waitForPasses(account, 8)
    #expect(again.activity == .waitingToRetry(until: now + 5, issue: issue))
    await harness.engine.stop()
  }

  @Test func theRandomSourceShortensRetryDelaysWithinTheJitter() async throws {
    let harness = try Harness(random: 0.8)
    let server = scenarioServer()
    server.failNext(.listMailboxes, with: transient())
    let account = try await harness.addAccount(server: server)
    let start = harness.clock.now
    await harness.engine.start()
    let status = await harness.waitForPasses(account, 1)
    guard case .waitingToRetry(let until, _) = status.activity else {
      Issue.record("not waiting: \(status.activity)")
      return
    }
    #expect(until == start + 5 * (1 - 0.5 * 0.8))
    await harness.engine.stop()
  }

  /// A failure that the user must resolve stops the account: no timer, no retry however long
  /// the engine runs; an explicit sync tries once more. (Missing credentials are checked again
  /// periodically: see HeldFailureTests.)
  @Test(
    arguments: [
      MailProviderError.Kind.authenticationRejected, .secureConnectionFailed,
      .unsupported, .permanent,
    ], [FakeMailServer.Operation.openSession, .listMailboxes])
  func accountFailuresStopTheAccountUntilToldTo(
    kind: MailProviderError.Kind, operation: FakeMailServer.Operation
  ) async throws {
    let harness = try Harness()
    let server = scenarioServer()
    server.failNext(operation, with: MailProviderError(kind, "refused", sessionEnded: true))
    let account = try await harness.addAccount(server: server)
    await harness.engine.start()
    let status = await harness.waitForPasses(account, 1)
    #expect(status.activity == .needsAttention(SyncIssue(kind: kind, detail: "refused")))
    #expect(status.nextSync == nil)
    try await expectNoActivity(harness, server, sessions: 1, passes: 1, account)

    await harness.engine.syncNow(account.id)
    let after = await harness.waitForPasses(account, 2)
    #expect(after.activity == .idle)
    #expect(server.sessionCount == 2)
    try await expectInSync(harness.database, account.id, server)
    await harness.engine.stop()
  }

  @Test func aSessionUsedWronglyIsReportedAsABugAndStopsTheAccount() async throws {
    let harness = try Harness(expectBugs: true)
    let server = scenarioServer()
    server.failNext(
      .listMailboxes, with: MailProviderError(.invalidRequest, "busy", sessionEnded: false))
    let account = try await harness.addAccount(server: server)
    await harness.engine.start()
    let status = await harness.waitForPasses(account, 1)
    #expect(status.activity == .needsAttention(SyncIssue(kind: .invalidRequest, detail: "busy")))
    #expect(harness.bugs.count == 1)
    try await expectNoActivity(harness, server, sessions: 1, passes: 1, account)
    await harness.engine.stop()
  }

  /// A mailbox the server refuses stops alone: the others sync, the next periodic pass skips
  /// it, an explicit sync tries it again.
  @Test(arguments: [MailProviderError.Kind.permanent, .unsupported, .invalidRequest])
  func aMailboxFailureStopsOnlyThatMailboxUntilToldTo(kind: MailProviderError.Kind)
    async throws
  {
    let harness = try Harness(expectBugs: kind == .invalidRequest)
    let server = scenarioServer()
    // Sent is the second mailbox.
    server.failNext(
      .status, with: MailProviderError(kind, "refused", sessionEnded: false), skippingCalls: 1)
    let account = try await harness.addAccount(server: server)
    await harness.engine.start()
    let first = await harness.waitForPasses(account, 1)
    #expect(first.activity == .idle)
    let issue = SyncIssue(kind: kind, detail: "refused")
    #expect(first.mailbox("Sent")?.activity == .needsAttention(issue))
    #expect(first.mailbox("Sent")?.lastSuccessfulSync == nil)
    #expect(first.mailbox("INBOX")?.lastSuccessfulSync != nil)
    #expect(harness.bugs.count == (kind == .invalidRequest ? 1 : 0))
    let stored = try await storeContents(harness.database, account.id)
    #expect(stored["Sent"]?.isEmpty == true)
    #expect(stored["Archive"]?.count == 12)

    await harness.clock.waitForSleepers(1)
    harness.clock.advance(by: .seconds(periodic))
    let second = await harness.waitForPasses(account, 2)
    #expect(second.mailbox("Sent")?.activity == .needsAttention(issue))
    #expect(FakeMailServer.statusPaths(server.calls).filter { $0 == "Sent" }.count == 1)

    await harness.engine.syncNow(account.id)
    let third = await harness.waitForPasses(account, 3)
    #expect(third.mailbox("Sent")?.activity == .idle)
    try await expectInSync(harness.database, account.id, server)
    await harness.engine.stop()
  }

  /// Nothing happens however far the clock moves: no timer is set, no session is opened, no
  /// pass ends.
  private func expectNoActivity(
    _ harness: Harness, _ server: FakeMailServer, sessions: Int, passes: Int, _ account: Account,
    sourceLocation: SourceLocation = #_sourceLocation
  ) async throws {
    #expect(harness.clock.sleeperDeadlines.isEmpty, sourceLocation: sourceLocation)
    for _ in 0..<20 {
      harness.clock.advance(by: .seconds(3_600))
      await Task.yield()
    }
    #expect(server.sessionCount == sessions, sourceLocation: sourceLocation)
    #expect(
      harness.engine.status.accounts[account.id]?.finishedPasses == passes,
      sourceLocation: sourceLocation)
  }
}

// MARK: - Mailbox-level kinds

@Suite(.timeLimit(.minutes(1)))
struct MailboxFailureTests {
  @Test func aMailboxNotFoundRelistsAndSyncsItWhenItStillExists() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    server.failNext(
      .status, with: MailProviderError(.mailboxNotFound, "no Sent", sessionEnded: false),
      skippingCalls: 1)
    let account = try await harness.addAccount(server: server)
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
    #expect(server.calls.filter { $0 == .listMailboxes }.count == 2)
  }

  @Test func aMailboxDeletedDuringASyncIsDeletedLocally() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    let account = try await harness.addAccount(server: server)
    try await harness.syncOnce(account)
    server.appendMessages(1, to: "Sent")
    server.performDuring(.status, skippingCalls: 1) { server.deleteMailbox("Sent") }
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
    #expect(harness.engine.status.accounts[account.id]?.mailbox("Sent") == nil)
  }

  @Test func aResetReportedMidSyncRebuildsTheMailboxInTheSamePass() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    let account = try await harness.addAccount(server: server)
    try await harness.syncOnce(account)
    server.setFlags([.flagged], uid: 1, in: "INBOX")
    server.failNext(
      .fetchChanges, with: MailProviderError(.mailboxReset, "cursor too old", sessionEnded: false))
    let mark = server.calls.count
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
    #expect(FakeMailServer.headerFetches(server.calls[mark...]).map(\.uids) == [[1...25]])
  }

  @Test func repeatedResetsAreBoundedPerPass() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    for _ in 0..<5 {
      server.failNext(
        .fetchHeaders, with: MailProviderError(.mailboxReset, "rebuilt", sessionEnded: false))
    }
    let account = try await harness.addAccount(server: server)
    try await harness.syncOnce(account)
    let inboxFetches = FakeMailServer.headerFetches(server.calls).filter { $0.path == "INBOX" }
    #expect(inboxFetches.count == AccountSyncer.mailboxAttemptsPerPass)
    let status = harness.engine.status.accounts[account.id]
    #expect(
      status?.mailbox("INBOX")?.activity
        == .failed(SyncIssue(kind: .mailboxReset, detail: "rebuilt")))
    #expect(status?.mailbox("Sent")?.lastSuccessfulSync != nil)
    // The next pass tries again (two more resets, then it succeeds).
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
  }

  @Test func aMessageNotFoundIsDeletedLocally() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    let account = try await harness.addAccount(server: server)
    try await harness.syncOnce(account)
    server.remove([3...3], from: "INBOX")
    server.failNext(
      .fetchChanges,
      with: MailProviderError(.messageNotFound, "gone", uid: 3, sessionEnded: false))
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
  }
}

// MARK: - Several accounts

@Suite(.timeLimit(.minutes(1)))
struct MultipleAccountTests {
  @Test(
    arguments: [
      MailProviderError.Kind.transient, .authenticationRejected, .credentialsMissing,
      .secureConnectionFailed, .unsupported, .permanent,
    ])
  func oneAccountFailingDoesNotStopAnother(kind: MailProviderError.Kind) async throws {
    let harness = try Harness()
    let failing = scenarioServer()
    for _ in 0..<20 {
      failing.failNext(.openSession, with: MailProviderError(kind, "failed", sessionEnded: true))
    }
    let healthy = scenarioServer()
    let bad = try await harness.addAccount("bad", server: failing)
    let good = try await harness.addAccount("good", server: healthy)
    await harness.engine.start()
    let status = await harness.waitUntil {
      ($0.accounts[bad.id]?.finishedPasses ?? 0) >= 1
        && ($0.accounts[good.id]?.finishedPasses ?? 0) >= 1
    }
    #expect(status.accounts[good.id]?.activity == .idle)
    try await expectInSync(harness.database, good.id, healthy)
    let badActivity = status.accounts[bad.id]?.activity
    if kind == .transient {
      #expect(
        badActivity
          == .waitingToRetry(
            until: harness.clock.now + 5, issue: SyncIssue(kind: kind, detail: "failed")))
    } else {
      #expect(badActivity == .needsAttention(SyncIssue(kind: kind, detail: "failed")))
    }
    #expect(try await harness.database.mailboxes(of: bad.id).isEmpty)
    await harness.engine.stop()
  }

  /// A server that stops answering mid-sync holds up only its own account; accounts can be
  /// added meanwhile, and removing the hanging one is prompt.
  @Test func aHangingAccountBlocksNoOtherAndCanBeRemoved() async throws {
    let harness = try Harness()
    let hanging = scenarioServer()
    hanging.hangNext(.fetchHeaders, afterElements: 1)
    let healthy = scenarioServer()
    let stuck = try await harness.addAccount("stuck", server: hanging)
    let good = try await harness.addAccount("good", server: healthy)
    await harness.engine.start()
    await hanging.waitForHangingCalls(1)
    let status = await harness.waitForPasses(good, 1)
    #expect(status.activity == .idle)
    try await expectInSync(harness.database, good.id, healthy)
    #expect(harness.engine.status.accounts[stuck.id]?.activity == .syncing(completed: 0, total: 7))

    // Added while the other hangs.
    let later = scenarioServer()
    let added = try await harness.addAccount("later", server: later)
    _ = await harness.waitForPasses(added, 1)
    try await expectInSync(harness.database, added.id, later)

    await harness.engine.remove(stuck.id)
    #expect(hanging.hangingCalls == 0)
    #expect(harness.engine.status.accounts[stuck.id] == nil)
    #expect(await !harness.engine.accountIDs.contains(stuck.id))
    // Its first batch was stored before it hung; the store stays consistent for deletion.
    let stored = try await storedUIDs(harness.database, stuck.id)
    #expect(stored["INBOX"] == [16...25])
    await harness.engine.stop()
  }
}

// MARK: - Stopping

@Suite(.timeLimit(.minutes(1)))
struct StopTests {
  @Test func stoppingMidSyncLeavesAConsistentStoreAndTheNextStartResumes() async throws {
    let database = try MailDatabase.inMemory()
    let first = try Harness(database: database)
    let server = scenarioServer()
    server.hangNext(.fetchHeaders, afterElements: 2)
    let account = try await first.addAccount(server: server)
    await first.engine.start()
    await server.waitForHangingCalls(1)
    await first.engine.stop()
    #expect(first.engine.status.accounts[account.id]?.activity == .stopped)
    #expect(server.hangingCalls == 0)

    let stored = try await storedUIDs(database, account.id)
    #expect(stored["INBOX"] == [6...25])
    let inbox = try #require(
      try await database.mailboxes(of: account.id).first { $0.mailbox.path == "INBOX" })
    #expect(try await database.syncState(of: inbox.id).progressCursor != nil)

    // A new engine on the same store, as after a restart of the app.
    let second = try Harness(database: database)
    try await second.addAccount(server: server, id: account.id)
    let mark = server.calls.count
    await second.engine.start()
    _ = await second.waitForPasses(account, 1)
    try await expectInSync(database, account.id, server)
    let refetched = FakeMailServer.headerFetches(server.calls[mark...]).filter {
      !$0.uids.intersection(stored[$0.path] ?? MessageUIDSet()).isEmpty
    }
    #expect(refetched.isEmpty)
    await second.engine.stop()
  }

  @Test func aStoppedEngineStartsAgain() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    server.hangNext(.fetchHeaders, afterElements: 1)
    let account = try await harness.addAccount(server: server)
    await harness.engine.start()
    await server.waitForHangingCalls(1)
    await harness.engine.stop()
    await harness.engine.start()
    let status = await harness.waitForPasses(account, 1)
    #expect(status.activity == .idle)
    try await expectInSync(harness.database, account.id, server)
    await harness.engine.stop()
  }

  @Test func stoppingWhileIdleOrWaitingIsPrompt() async throws {
    let harness = try Harness()
    let idle = scenarioServer()
    let waiting = scenarioServer()
    waiting.failNext(.openSession, with: transient())
    let one = try await harness.addAccount("one", server: idle)
    let two = try await harness.addAccount("two", server: waiting)
    await harness.engine.start()
    _ = await harness.waitUntil {
      ($0.accounts[one.id]?.finishedPasses ?? 0) >= 1
        && ($0.accounts[two.id]?.finishedPasses ?? 0) >= 1
    }
    await harness.engine.stop()
    #expect(harness.engine.status.accounts[one.id]?.activity == .stopped)
    #expect(harness.engine.status.accounts[two.id]?.activity == .stopped)
    #expect(harness.clock.sleeperDeadlines.isEmpty)
  }
}

// MARK: - Status

@Suite(.timeLimit(.minutes(1)))
struct StatusTests {
  private enum Phase: Equatable {
    case stopped, syncing, waiting, idle, attention
  }

  private func phase(_ activity: AccountSyncStatus.Activity) -> Phase {
    switch activity {
    case .stopped: .stopped
    case .syncing: .syncing
    case .waitingToRetry: .waiting
    case .idle: .idle
    case .needsAttention: .attention
    }
  }

  @Test func theStatusStreamReportsEveryTransition() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    server.failNext(.openSession, with: transient("down"))
    let updates = harness.engine.statusUpdates(bufferingPolicy: .unbounded)
    let account = try await harness.addAccount(server: server)
    let start = harness.clock.now
    await harness.engine.start()
    _ = await harness.waitForPasses(account, 1)
    await harness.clock.waitForSleepers(1)
    harness.clock.advance(by: .seconds(5))
    let synced = await harness.waitForPasses(account, 2)
    #expect(synced.lastSuccessfulSync == start + 5)
    #expect(synced.nextSync == start + 5 + periodic)
    #expect(synced.mailboxes.map(\.path).first == "INBOX")
    #expect(
      synced.mailboxes.allSatisfy { $0.activity == .idle && $0.lastSuccessfulSync == start + 5 })

    server.failNext(
      .openSession,
      with: MailProviderError(.authenticationRejected, "bad password", sessionEnded: true))
    await harness.engine.syncNow(account.id)
    _ = await harness.waitForPasses(account, 3)
    await harness.engine.stop()

    var phases: [Phase] = []
    var inboxProgress: [MailboxSyncStatus.Activity] = []
    for await status in updates {
      guard let entry = status.accounts[account.id] else { continue }
      let current = phase(entry.activity)
      if phases.last != current { phases.append(current) }
      if let inbox = entry.mailbox("INBOX")?.activity, inboxProgress.last != inbox {
        inboxProgress.append(inbox)
      }
      if phases.count > 1 && current == .stopped { break }
    }
    #expect(
      phases == [.stopped, .syncing, .waiting, .syncing, .idle, .syncing, .attention, .stopped])
    #expect(
      inboxProgress == [
        .idle, .syncing(stored: 0, total: 25), .syncing(stored: 10, total: 25),
        .syncing(stored: 20, total: 25), .syncing(stored: 25, total: 25), .idle,
      ])
    let final = harness.engine.status.accounts[account.id]
    #expect(final?.lastSuccessfulSync == start + 5)
  }
}
