import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Testing

@testable import MailSync

/// Nothing happens however far the clock moves: no session is opened and no pass ends.
private func expectNoActivity(
  _ harness: Harness, _ server: FakeMailServer, sessions: Int, passes: Int, _ account: Account,
  sourceLocation: SourceLocation = #_sourceLocation
) async {
  for _ in 0..<20 {
    harness.clock.advance(by: .seconds(3_600))
    await Task.yield()
  }
  #expect(server.sessionCount == sessions, sourceLocation: sourceLocation)
  #expect(
    harness.engine.status.accounts[account.id]?.finishedPasses == passes,
    sourceLocation: sourceLocation)
}

// MARK: - Lifecycle operations overlapping

/// Lifecycle operations take effect one at a time, in call order, even while one of them waits
/// for a session to close (a slow sign-out, held by the fake).
@Suite(.timeLimit(.minutes(1)))
struct LifecycleTests {
  /// Starts the engine and waits until the account's first pass hangs in a header fetch, then
  /// holds every close: stopping the account now waits for its session to close.
  private func hangingEngine() async throws -> (Harness, Account, FakeMailServer) {
    let harness = try Harness()
    let server = scenarioServer()
    server.hangNext(.fetchHeaders, afterElements: 1)
    let account = try await harness.addAccount(server: server)
    await harness.engine.start()
    await server.waitForHangingCalls(1)
    server.holdCloses()
    return (harness, account, server)
  }

  @Test func aStartWhileAStopWaitsLeavesTheEngineRunning() async throws {
    let (harness, account, server) = try await hangingEngine()
    let stopping = Task { await harness.engine.stop() }
    await server.waitForHeldCloses(1)
    let started = Flag()
    let starting = Task {
      await harness.engine.start()
      started.set()
    }
    // The start waits for the stop; it cannot be seen waiting, so it gets every chance to run.
    await yieldUntil { started.isSet }
    server.releaseCloses()
    await stopping.value
    await starting.value

    let syncer = try #require(await harness.engine.syncer(account.id))
    #expect(await syncer.isRunning, "the start was lost")
    guard await syncer.isRunning else { return }
    let status = await harness.waitForPasses(account, 1)
    #expect(status.activity == .idle)
    try await expectInSync(harness.database, account.id, server)
    await harness.engine.stop()
  }

  @Test func aStopAfterAStartWhileAStopWaitsLeavesTheEngineStopped() async throws {
    let (harness, account, server) = try await hangingEngine()
    let firstStop = Task { await harness.engine.stop() }
    await server.waitForHeldCloses(1)
    let started = Flag()
    let starting = Task {
      await harness.engine.start()
      started.set()
    }
    await yieldUntil { started.isSet }
    let stopped = Flag()
    let secondStop = Task {
      await harness.engine.stop()
      stopped.set()
    }
    await yieldUntil { stopped.isSet }
    server.releaseCloses()
    await firstStop.value
    await starting.value
    await secondStop.value

    let syncer = try #require(await harness.engine.syncer(account.id))
    #expect(await !syncer.isRunning)
    #expect(harness.engine.status.accounts[account.id]?.activity == .stopped)
    #expect(harness.clock.sleeperDeadlines.isEmpty)
    let passes = harness.engine.status.accounts[account.id]?.finishedPasses ?? 0
    await expectNoActivity(
      harness, server, sessions: server.sessionCount, passes: passes, account)
  }

  /// A remove waiting for the account's session to close, and an add of the same account
  /// called meanwhile: the add takes effect after the remove, so the account syncs with a
  /// status, rather than the remove's cleanup deleting the status of the account added again.
  @Test func anAddWhileARemoveWaitsTakesEffectAfterIt() async throws {
    let (harness, account, server) = try await hangingEngine()
    // The next session hangs while being opened, so only the engine changes the status.
    server.hangNext(.openSession)
    let removing = Task { await harness.engine.remove(account.id) }
    await server.waitForHeldCloses(1)
    let added = Flag()
    let adding = Task {
      await harness.engine.add(account)
      added.set()
    }
    // Without ordering, the add runs now and its pass reaches the hanging sign-in.
    await yieldUntil { added.isSet && server.hangingCalls == 1 }
    server.releaseCloses()
    await removing.value
    await adding.value

    #expect(await harness.engine.accountIDs == [account.id])
    #expect(harness.engine.status.accounts[account.id] != nil, "the status of a synced account")
    await server.waitForHangingCalls(1)
    #expect(
      harness.engine.status.accounts[account.id]?.activity == .syncing(completed: 0, total: 0))
    await harness.engine.stop()
    #expect(harness.engine.status.accounts[account.id]?.activity == .stopped)
  }

  /// After a remove returns, nothing of the account is left, even when a start ran meanwhile.
  @Test func aStartWhileARemoveWaitsDoesNotBringTheAccountBack() async throws {
    let (harness, account, server) = try await hangingEngine()
    let removing = Task { await harness.engine.remove(account.id) }
    await server.waitForHeldCloses(1)
    let started = Flag()
    let starting = Task {
      await harness.engine.start()
      started.set()
    }
    await yieldUntil { started.isSet }
    server.releaseCloses()
    await removing.value
    await starting.value

    #expect(await harness.engine.accountIDs.isEmpty)
    #expect(harness.engine.status.accounts[account.id] == nil)
    let sessions = server.sessionCount
    for _ in 0..<20 {
      harness.clock.advance(by: .seconds(3_600))
      await Task.yield()
    }
    #expect(server.sessionCount == sessions)
    await harness.engine.stop()
  }
}

// MARK: - Failures held until the account is named

@Suite(.timeLimit(.minutes(1)))
struct HeldFailureTests {
  /// A rejected sign-in, missing credentials or an untrusted certificate are retried neither by
  /// a restart nor by a sync of every account (providers lock accounts after repeated failed
  /// sign-ins), only by a sync naming the account or an update.
  @Test(arguments: [
    MailProviderError.Kind.authenticationRejected, .credentialsMissing, .secureConnectionFailed,
  ])
  func aHeldFailureSurvivesStopAndStartUntilTheAccountIsNamed(kind: MailProviderError.Kind)
    async throws
  {
    let harness = try Harness()
    let server = scenarioServer()
    for _ in 0..<2 {
      server.failNext(.openSession, with: MailProviderError(kind, "refused", sessionEnded: true))
    }
    let account = try await harness.addAccount(server: server)
    let issue = SyncIssue(kind: kind, detail: "refused")
    await harness.engine.start()
    #expect(await harness.waitForPasses(account, 1).activity == .needsAttention(issue))
    #expect(server.sessionCount == 1)

    for _ in 0..<3 {
      await harness.engine.stop()
      #expect(harness.engine.status.accounts[account.id]?.activity == .stopped)
      await harness.engine.start()
      _ = await harness.waitUntil { $0.accounts[account.id]?.activity == .needsAttention(issue) }
      await expectNoActivity(harness, server, sessions: 1, passes: 1, account)
    }

    // A sync of every account leaves it waiting.
    await harness.engine.syncNow()
    await expectNoActivity(harness, server, sessions: 1, passes: 1, account)

    // Named, it is tried once more (and fails again).
    await harness.engine.syncNow(account.id)
    #expect(await harness.waitForPasses(account, 2).activity == .needsAttention(issue))
    #expect(server.sessionCount == 2)
    await harness.engine.stop()
    await harness.engine.start()
    _ = await harness.waitUntil { $0.accounts[account.id]?.activity == .needsAttention(issue) }
    await expectNoActivity(harness, server, sessions: 2, passes: 2, account)

    // An update retries it; the server accepts now.
    await harness.engine.update(account)
    #expect(await harness.waitForPasses(account, 3).activity == .idle)
    #expect(server.sessionCount == 3)
    try await expectInSync(harness.database, account.id, server)
    await harness.engine.stop()
  }

  /// A sync naming the account while the engine is stopped makes the next start retry it.
  @Test func aSyncNamingTheAccountWhileStoppedIsServedByTheNextStart() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    server.failNext(
      .openSession, with: MailProviderError(.authenticationRejected, "no", sessionEnded: true))
    let account = try await harness.addAccount(server: server)
    await harness.engine.start()
    _ = await harness.waitForPasses(account, 1)
    await harness.engine.stop()
    await harness.engine.syncNow(account.id)
    await harness.engine.start()
    #expect(await harness.waitForPasses(account, 2).activity == .idle)
    #expect(server.sessionCount == 2)
    await harness.engine.stop()
  }
}

// MARK: - A failing mailbox among others

@Suite(.timeLimit(.minutes(1)))
struct MailboxIsolationTests {
  private let timeout = MailProviderError(.transient, "timed out", sessionEnded: true)
  private var issue: SyncIssue { SyncIssue(kind: .transient, detail: "timed out") }

  /// Sent times out in every pass (its status is the second asked for). The other mailboxes
  /// complete in the same pass, on a new session; the account retries with growing delays, two
  /// sessions per pass, and Sent syncs once the server answers.
  @Test func aMailboxThatAlwaysTimesOutDoesNotHoldUpTheOthers() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    server.failNext(.status, with: timeout, skippingCalls: 1)
    let account = try await harness.addAccount(server: server)
    var now = harness.clock.now
    await harness.engine.start()

    let first = await harness.waitForPasses(account, 1)
    #expect(first.activity == .waitingToRetry(until: now + 5, issue: issue))
    #expect(first.mailbox("Sent")?.activity == .failed(issue))
    #expect(first.mailbox("Sent")?.lastSuccessfulSync == nil)
    #expect(first.mailboxes.filter { $0.path != "Sent" }.allSatisfy { $0.activity == .idle })
    #expect(server.sessionCount == 2)
    var expected = serverContents(server)
    expected["Sent"] = [:]
    #expect(try await storeContents(harness.database, account.id) == expected)

    let delays: [TimeInterval] = [5, 10, 20, 40]
    for pass in 2...4 {
      server.failNext(.status, with: timeout, skippingCalls: 1)
      await harness.clock.waitForSleepers(1)
      #expect(harness.clock.sleeperDeadlines == [now + delays[pass - 2]])
      now += delays[pass - 2]
      harness.clock.advance(to: now)
      let status = await harness.waitForPasses(account, pass)
      #expect(status.activity == .waitingToRetry(until: now + delays[pass - 1], issue: issue))
      #expect(server.sessionCount == 2 * pass)
      #expect(FakeMailServer.statusPaths(server.calls).filter { $0 == "Sent" }.count == pass)
    }

    await harness.clock.waitForSleepers(1)
    now += delays[3]
    harness.clock.advance(to: now)
    let recovered = await harness.waitForPasses(account, 5)
    #expect(recovered.activity == .idle)
    #expect(recovered.mailbox("Sent")?.activity == .idle)
    #expect(server.sessionCount == 9)
    try await expectInSync(harness.database, account.id, server)
    await harness.engine.stop()
  }

  /// When every mailbox times out, the pass ends after the policy's limit of mailboxes in a
  /// row, one session each, and the delays grow as for any failure that may pass.
  @Test func whenEveryMailboxTimesOutThePassEndsAfterTheLimit() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    let limit = SyncPolicy.testing.consecutiveMailboxFailureLimit
    #expect(limit == 3)
    for _ in 0..<limit { server.failNext(.status, with: timeout) }
    let account = try await harness.addAccount(server: server)
    var now = harness.clock.now
    await harness.engine.start()

    let first = await harness.waitForPasses(account, 1)
    #expect(first.activity == .waitingToRetry(until: now + 5, issue: issue))
    #expect(server.sessionCount == limit)
    #expect(FakeMailServer.statusPaths(server.calls) == ["INBOX", "Sent", "Drafts"])
    #expect(first.mailbox("Drafts")?.activity == .failed(issue))
    #expect(first.mailbox("Archive")?.activity == .idle)
    #expect(try await harness.database.mailboxes(of: account.id).allSatisfy { $0.totalCount == 0 })

    for _ in 0..<limit { server.failNext(.status, with: timeout) }
    await harness.clock.waitForSleepers(1)
    #expect(harness.clock.sleeperDeadlines == [now + 5])
    now += 5
    harness.clock.advance(to: now)
    let second = await harness.waitForPasses(account, 2)
    #expect(second.activity == .waitingToRetry(until: now + 10, issue: issue))
    #expect(server.sessionCount == 2 * limit)
    await harness.engine.stop()
  }

  /// A mailbox fails, then opening the next session fails: the server went away, and the
  /// pass ends at once rather than trying every mailbox.
  @Test func aFailedSignInAfterAMailboxFailureEndsThePass() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    server.failNext(.status, with: timeout, skippingCalls: 1)
    server.failNext(.openSession, with: transient("connection refused"), skippingCalls: 1)
    let account = try await harness.addAccount(server: server)
    let start = harness.clock.now
    await harness.engine.start()
    let status = await harness.waitForPasses(account, 1)
    #expect(
      status.activity
        == .waitingToRetry(
          until: start + 5, issue: SyncIssue(kind: .transient, detail: "connection refused")))
    #expect(server.sessionCount == 2)
    #expect(FakeMailServer.statusPaths(server.calls) == ["INBOX", "Sent"])
    #expect(status.mailbox("INBOX")?.lastSuccessfulSync == start)
    #expect(status.mailbox("Sent")?.activity == .failed(issue))
    await harness.engine.stop()
  }
}
