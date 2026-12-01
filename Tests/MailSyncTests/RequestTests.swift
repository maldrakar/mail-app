import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Synchronization
import Testing

@testable import MailSync

// MARK: - Requests arriving during a pass

@Suite(.timeLimit(.minutes(1)))
struct NamedRequestTests {
  /// The first sign-in (with the old password) is still running when the user fixes the
  /// credentials (an update) or syncs the account by name; the server then rejects that
  /// sign-in. The request must not be lost: the account is not held, and another pass signs in
  /// with what the account has now.
  @Test(arguments: [true, false])
  func aNamedRequestDuringARejectedSignInIsServedByAnotherPass(byUpdate: Bool) async throws {
    let harness = try Harness()
    let server = scenarioServer()
    let provider = FirstSignInRejected(server: server)
    let id = AccountID()
    harness.servers.setProvider(provider, for: id)
    let account = try await harness.addAccount(server: server, id: id)
    await harness.engine.start()
    await provider.gate.waitUntilEntered()
    if byUpdate {
      await harness.engine.update(account)
    } else {
      await harness.engine.syncNow(account.id)
    }
    provider.gate.open()

    _ = await harness.waitForPasses(account, 1)
    let syncer = try #require(await harness.engine.syncer(account.id))
    #expect(await syncer.heldIssue == nil, "the request was swallowed: the account is held")
    guard await syncer.heldIssue == nil else { return }
    let status = await harness.waitForPasses(account, 2)
    #expect(status.activity == .idle)
    #expect(server.sessionCount == 1)
    try await expectInSync(harness.database, account.id, server)
    await harness.engine.stop()
  }

  /// A sync of every account during that sign-in is not a named request: the rejection holds
  /// the account, and nothing more is tried.
  @Test func aSyncOfEveryAccountDuringARejectedSignInDoesNotRetryIt() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    let provider = FirstSignInRejected(server: server)
    let id = AccountID()
    harness.servers.setProvider(provider, for: id)
    let account = try await harness.addAccount(server: server, id: id)
    await harness.engine.start()
    await provider.gate.waitUntilEntered()
    await harness.engine.syncNow()
    provider.gate.open()
    let status = await harness.waitForPasses(account, 1)
    #expect(
      status.activity
        == .needsAttention(SyncIssue(kind: .authenticationRejected, detail: "old password")))
    for _ in 0..<20 {
      harness.clock.advance(by: .seconds(3_600))
      await Task.yield()
    }
    #expect(server.sessionCount == 0)
    #expect(harness.engine.status.accounts[account.id]?.finishedPasses == 1)
    await harness.engine.stop()
  }
}

// MARK: - Missing credentials

@Suite(.timeLimit(.minutes(1)))
struct MissingCredentialTests {
  /// The secret may arrive from another device without the user acting: missing credentials
  /// are checked again on each periodic interval, sync of every account and start, without a
  /// connection (the provider finds the secret missing first), and the account syncs once it
  /// arrives, without being named.
  @Test func missingCredentialsAreCheckedAgainWithoutConnectingUntilTheyArrive() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    let provider = CredentialCheckingProvider(server: server)
    let id = AccountID()
    harness.servers.setProvider(provider, for: id)
    let account = try await harness.addAccount(server: server, id: id)
    let issue = SyncIssue(kind: .credentialsMissing, detail: "no credential")
    var now = harness.clock.now
    await harness.engine.start()

    let first = await harness.waitForPasses(account, 1)
    #expect(first.activity == .needsAttention(issue))
    #expect(first.nextSync == now + 300)
    #expect(provider.checks == 1)
    #expect(server.sessionCount == 0)
    guard first.nextSync != nil else { return }

    // The periodic interval.
    await harness.clock.waitForSleepers(1)
    #expect(harness.clock.sleeperDeadlines == [now + 300])
    now += 300
    harness.clock.advance(to: now)
    #expect(await harness.waitForPasses(account, 2).activity == .needsAttention(issue))
    #expect(provider.checks == 2)

    // A sync of every account.
    await harness.engine.syncNow()
    #expect(await harness.waitForPasses(account, 3).activity == .needsAttention(issue))
    #expect(provider.checks == 3)

    // A restart.
    await harness.engine.stop()
    await harness.engine.start()
    #expect(await harness.waitForPasses(account, 4).activity == .needsAttention(issue))
    #expect(provider.checks == 4)
    #expect(server.sessionCount == 0, "no connection while the credential is missing")

    // It arrives; the next periodic check syncs.
    provider.storeCredential()
    await harness.clock.waitForSleepers(1)
    harness.clock.advance(by: .seconds(300))
    #expect(await harness.waitForPasses(account, 5).activity == .idle)
    #expect(provider.checks == 5)
    #expect(server.sessionCount == 1)
    try await expectInSync(harness.database, account.id, server)
    await harness.engine.stop()
  }
}

// MARK: - Sessions per pass

@Suite(.timeLimit(.minutes(1)))
struct PassFailureCapTests {
  /// A server that refuses every other mailbox never makes three fail in a row, but each
  /// failure costs a new session: the pass ends after the policy's total of failures.
  @Test func aPassEndsAfterTheTotalOfMailboxFailures() async throws {
    let harness = try Harness()
    let boxes = (1...12).map { FakeMailServer.mailbox("Box\($0 < 10 ? "0" : "")\($0)") }
    let server = FakeMailServer(mailboxes: [FakeMailServer.mailbox("INBOX", role: .inbox)] + boxes)
    let timeout = MailProviderError(.transient, "timed out", sessionEnded: true)
    // Status calls 1, 3, 5, ... fail: Box01, Box03, Box05, ...
    for _ in 0..<6 { server.failNext(.status, with: timeout, skippingCalls: 1) }
    let limit = SyncPolicy.testing.mailboxFailuresPerPassLimit
    #expect(limit == 5)
    let account = try await harness.addAccount(server: server)
    let start = harness.clock.now
    await harness.engine.start()

    let status = await harness.waitForPasses(account, 1)
    #expect(
      status.activity
        == .waitingToRetry(
          until: start + 5, issue: SyncIssue(kind: .transient, detail: "timed out")))
    // The first session, and one after each failure but the last.
    #expect(server.sessionCount == limit)
    #expect(FakeMailServer.statusPaths(server.calls).count == 2 * limit)
    #expect(
      status.mailbox("Box09")?.activity
        == .failed(SyncIssue(kind: .transient, detail: "timed out")))
    #expect(status.mailbox("Box10")?.lastSuccessfulSync == nil)
    await harness.engine.stop()
  }
}

// MARK: - The lifecycle queue

/// Entries recorded by concurrent tasks.
private final class Recorder: Sendable {
  private let entries = Mutex<[String]>([])
  func add(_ entry: String) { entries.withLock { $0.append(entry) } }
  var all: [String] { entries.withLock { $0 } }
}

@Suite(.timeLimit(.minutes(1)))
struct LifecycleQueueTests {
  /// Starts `index`'s operation in a task and returns once it waits for its turn.
  private func enqueue(
    _ queue: LifecycleQueue, _ index: Int, _ recorder: Recorder, waitingBefore: Int,
    throwing: Bool = false
  ) async -> Task<Void, any Error> {
    let task = Task {
      try await queue.run {
        recorder.add("\(index) start")
        // Suspends inside the operation: nothing else of the queue may run meanwhile.
        for _ in 0..<5 { await Task.yield() }
        recorder.add("\(index) end")
        if throwing { throw CancellationError() }
      }
    }
    await yieldUntil { queue.waitingCount == waitingBefore + 1 }
    return task
  }

  /// Holds the queue with an operation waiting at a gate; returns its task.
  private func holdQueue(_ queue: LifecycleQueue, _ gate: Gate, _ recorder: Recorder) async
    -> Task<Void, Never>
  {
    let task = Task {
      await queue.run {
        recorder.add("1 start")
        await gate.enter()
        recorder.add("1 end")
      }
    }
    await gate.waitUntilEntered()
    return task
  }

  @Test func operationsRunOneAtATimeInTheOrderTheyAsked() async throws {
    let queue = LifecycleQueue()
    let gate = Gate()
    let recorder = Recorder()
    let first = await holdQueue(queue, gate, recorder)
    var others: [Task<Void, any Error>] = []
    for index in 2...5 {
      others.append(await enqueue(queue, index, recorder, waitingBefore: index - 2))
    }
    #expect(queue.waitingCount == 4)
    #expect(recorder.all == ["1 start"])
    gate.open()
    await first.value
    for task in others { try await task.value }
    #expect(recorder.all == (1...5).flatMap { ["\($0) start", "\($0) end"] })
    #expect(queue.waitingCount == 0)
  }

  @Test func aThrowingOperationReleasesTheQueue() async throws {
    let queue = LifecycleQueue()
    let gate = Gate()
    let recorder = Recorder()
    let first = await holdQueue(queue, gate, recorder)
    let throwing = await enqueue(queue, 2, recorder, waitingBefore: 0, throwing: true)
    let after = await enqueue(queue, 3, recorder, waitingBefore: 1)
    gate.open()
    await first.value
    await #expect(throws: CancellationError.self) { try await throwing.value }
    try await after.value
    #expect(recorder.all == ["1 start", "1 end", "2 start", "2 end", "3 start", "3 end"])
    // Free again: an operation runs at once.
    await queue.run { recorder.add("4") }
    #expect(recorder.all.last == "4")
  }

  /// Waiting for a turn is not cancellable: a cancelled operation still runs in its turn, and
  /// those behind it run after it.
  @Test func aCancelledWaiterStillTakesItsTurnAndDoesNotBlockThoseBehindIt() async throws {
    let queue = LifecycleQueue()
    let gate = Gate()
    let recorder = Recorder()
    let first = await holdQueue(queue, gate, recorder)
    let cancelled = await enqueue(queue, 2, recorder, waitingBefore: 0)
    let behind = await enqueue(queue, 3, recorder, waitingBefore: 1)
    cancelled.cancel()
    #expect(queue.waitingCount == 2)
    gate.open()
    await first.value
    try await cancelled.value
    try await behind.value
    #expect(recorder.all == ["1 start", "1 end", "2 start", "2 end", "3 start", "3 end"])
  }
}
