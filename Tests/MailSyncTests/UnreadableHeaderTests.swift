import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Testing

@testable import MailSync

/// Headers the provider cannot read (any sender can make one: a MIME structure of thousands of
/// parts), and servers that send unreadable data: one message never stops a mailbox, and no
/// server makes the recovery run without bound.
@Suite(.timeLimit(.minutes(1)))
struct UnreadableHeaderTests {
  /// A policy whose recovery budget is `limit`.
  static func policy(limit: Int) -> SyncPolicy {
    var policy = SyncPolicy.testing
    policy.headerRecoveryLimit = limit
    return policy
  }

  /// 30 messages in batches of 10, newest first. UID 7's full header cannot be read and the
  /// error does not name it; UID 5 cannot be read even minimally. Everything else is stored in
  /// full, 7 minimal, 5 is skipped, and the mailbox completes: not failed, not stopped, and
  /// not fetched again by the next pass.
  @Test func oneUnreadableMessageNeverStopsTheMailbox() async throws {
    let harness = try Harness()
    let server = FakeMailServer(mailboxes: [FakeMailServer.mailbox("INBOX", role: .inbox)])
    server.appendMessages(30, to: "INBOX")
    server.makeHeaderUnreadable(uid: 7, in: "INBOX", reportsUID: false)
    server.makeHeaderUnreadable(uid: 5, in: "INBOX", evenMinimal: true)
    let account = try await harness.addAccount(server: server)
    try await harness.syncOnce(account)

    var expected = serverContents(server)["INBOX"] ?? [:]
    expected[5] = nil
    expected[7]?.subject = nil
    #expect(try await storeContents(harness.database, account.id)["INBOX"] == expected)
    let status = try #require(harness.engine.status.accounts[account.id]?.mailbox("INBOX"))
    #expect(status.activity == .idle)
    #expect(status.lastSuccessfulSync != nil)
    let summary = try #require(try await harness.database.mailboxes(of: account.id).first)
    let state = try await harness.database.syncState(of: summary.id)
    #expect(state.progressCursor == nil)
    #expect(state.uidNext == 31)

    let mark = server.calls.count
    try await harness.syncOnce(account)
    #expect(FakeMailServer.headerFetches(server.calls[mark...]).isEmpty)
    #expect(try await storeContents(harness.database, account.id)["INBOX"] == expected)
    #expect(harness.engine.status.accounts[account.id]?.mailbox("INBOX")?.activity == .idle)
  }

  /// A server that sends unreadable data for every message, even for minimal headers: each
  /// error names a message and ends the session. The pass stops after the budget (5 errors,
  /// then one attempt at storing what they named), with the mailbox failed for the pass, not
  /// after one session per message; the next pass costs the same, no more.
  @Test func garbageForEveryMessageCostsABoundedNumberOfSessions() async throws {
    let limit = 5
    let harness = try Harness(policy: Self.policy(limit: limit))
    let server = FakeMailServer(mailboxes: [FakeMailServer.mailbox("INBOX", role: .inbox)])
    for uid in server.appendMessages(60, to: "INBOX") {
      server.makeHeaderUnreadable(uid: uid, in: "INBOX", evenMinimal: true)
    }
    let account = try await harness.addAccount(server: server)
    for pass in 1...2 {
      await #expect {
        try await harness.syncOnce(account)
      } throws: { error in
        (error as? MailProviderError)?.kind == .transient
      }
      #expect(server.sessionCount == pass * (limit + 1), "pass \(pass)")
      guard
        case .failed(let issue) = harness.engine.status.accounts[account.id]?.mailbox("INBOX")?
          .activity
      else {
        Issue.record("INBOX is not failed after pass \(pass)")
        return
      }
      #expect(issue.kind == .transient)
      // Described as what it is, not as a failure of the connection: the budget's errors and
      // the one attempt at the minimal headers.
      #expect(issue.reason == .unreadableHeaders(path: "INBOX", count: limit + 1))
      #expect(try await storedUIDs(harness.database, account.id)["INBOX"] == MessageUIDSet())
    }
  }

  /// A budget of 1 and a server that does not name the culprit (it sends BODYSTRUCTURE before
  /// the UID): the unnamed error is still followed by the attempt in batches of one that names
  /// it, so the first pass stores it minimal along with everything before it, and the second
  /// pass completes the mailbox. (Before, the unnamed error spent the whole budget: every pass
  /// stopped at the same batch, storing nothing more.)
  @Test func aBudgetOfOneStillMakesProgressWhenTheCulpritIsNotNamed() async throws {
    let harness = try Harness(policy: Self.policy(limit: 1))
    let server = FakeMailServer(mailboxes: [FakeMailServer.mailbox("INBOX", role: .inbox)])
    server.appendMessages(30, to: "INBOX")
    server.makeHeaderUnreadable(uid: 7, in: "INBOX", reportsUID: false)
    let account = try await harness.addAccount(server: server)
    var storedPerPass: [Int] = []
    for _ in 1...3 {
      do {
        try await harness.syncOnce(account)
      } catch let error as MailProviderError where error.kind == .transient {}
      storedPerPass.append(
        try await storedUIDs(harness.database, account.id)["INBOX"]?.count ?? 0)
    }
    // Newest first in batches of 10: 30...21 and 20...11, then 10, 9 and 8 in batches of one,
    // and 7 minimal; the second pass fetches 6...1.
    #expect(storedPerPass == [24, 30, 30])
    try await expectInSync(harness.database, account.id, server, minimal: ["INBOX": [7]])
    #expect(harness.engine.status.accounts[account.id]?.mailbox("INBOX")?.activity == .idle)
  }

  /// Eight named unreadable headers (UIDs 3, 6, ..., 24) and a budget of 3 errors per fetch:
  /// each pass stores what it can, the named ones minimal, and fails the mailbox for the pass;
  /// the next pass goes on from what is stored, at the same bounded cost, until everything is
  /// stored.
  @Test func manyUnreadableHeadersAreStoredOverSeveralPasses() async throws {
    let limit = 3
    let harness = try Harness(policy: Self.policy(limit: limit))
    let server = FakeMailServer(mailboxes: [FakeMailServer.mailbox("INBOX", role: .inbox)])
    server.appendMessages(30, to: "INBOX")
    let unreadable = Set(stride(from: UInt32(3), through: 24, by: 3))
    for uid in unreadable { server.makeHeaderUnreadable(uid: uid, in: "INBOX") }
    let account = try await harness.addAccount(server: server)
    var passes = 0
    var stored = 0
    while true {
      passes += 1
      let sessions = server.sessionCount
      var failed = false
      do {
        try await harness.syncOnce(account)
      } catch let error as MailProviderError where error.kind == .transient {
        failed = true
      }
      #expect(server.sessionCount - sessions <= limit + 1, "pass \(passes)")
      let now = try await storedUIDs(harness.database, account.id)["INBOX"]?.count ?? 0
      #expect(now > stored, "pass \(passes) stored nothing more")
      stored = now
      if !failed || passes == 5 { break }
    }
    #expect(passes == 3)
    try await expectInSync(harness.database, account.id, server, minimal: ["INBOX": unreadable])
    #expect(harness.engine.status.accounts[account.id]?.mailbox("INBOX")?.activity == .idle)
  }
}

/// A flood of unreadable headers is worked through at the recovery budget per pass, with passes
/// the base retry delay apart: the backoff grows only for passes that store nothing.
@Suite(.timeLimit(.minutes(1)))
struct UnreadableHeaderFloodTests {
  static let limit = 3
  static let rounds = 4

  /// A mailbox whose every message has an unreadable (named) full header.
  static func floodedServer(evenMinimal: Bool) -> FakeMailServer {
    let server = FakeMailServer(mailboxes: [FakeMailServer.mailbox("INBOX", role: .inbox)])
    for uid in server.appendMessages(limit * rounds, to: "INBOX") {
      server.makeHeaderUnreadable(uid: uid, in: "INBOX", evenMinimal: evenMinimal)
    }
    return server
  }

  /// Runs the engine's loop for `passes` passes and returns, for each, how many messages were
  /// stored after it and how long the account then waited before the next pass. `afterPass`
  /// runs after each pass but the last, before the clock moves to the next.
  static func run(
    _ harness: Harness, _ account: Account, passes: Int, afterPass: () -> Void = {}
  ) async throws -> [(stored: Int, wait: TimeInterval?)] {
    var results: [(stored: Int, wait: TimeInterval?)] = []
    await harness.engine.start()
    for pass in 1...passes {
      let status = await harness.waitForPasses(account, pass)
      let stored = try await storedUIDs(harness.database, account.id)["INBOX"]?.count ?? 0
      let wait = status.nextSync?.timeIntervalSince(harness.clock.now)
      results.append((stored, wait))
      guard pass < passes, let wait else { break }
      afterPass()
      await harness.clock.waitForSleepers()
      harness.clock.advance(by: .seconds(wait))
    }
    await harness.engine.stop()
    return results
  }

  /// Twelve unreadable headers, a budget of 3: each pass stores 3 (minimal) and the next pass
  /// comes after the base delay (5 s), not 5, 10, 20, 40 s; the fifth pass completes the
  /// mailbox and the account waits for the periodic sync.
  @Test func eachPassThatStoresSomethingIsFollowedAfterTheBaseDelay() async throws {
    var policy = SyncPolicy.testing
    policy.headerRecoveryLimit = Self.limit
    let harness = try Harness(policy: policy)
    let server = Self.floodedServer(evenMinimal: false)
    let account = try await harness.addAccount(server: server)
    let results = try await Self.run(harness, account, passes: Self.rounds + 1)
    #expect(results.map(\.stored) == [3, 6, 9, 12, 12])
    #expect(results.map(\.wait) == [5, 5, 5, 5, 300])
    try await expectInSync(
      harness.database, account.id, server, minimal: ["INBOX": Set(1...12)])
    #expect(harness.engine.status.accounts[account.id]?.mailbox("INBOX")?.activity == .idle)
  }

  /// A server whose every header is unreadable even minimally: no pass stores anything, so the
  /// backoff grows as for any failure that may pass (5, 10, 20, 40, then the 60 s maximum).
  @Test func passesThatStoreNothingStillBackOff() async throws {
    var policy = SyncPolicy.testing
    policy.headerRecoveryLimit = Self.limit
    let harness = try Harness(policy: policy)
    let server = Self.floodedServer(evenMinimal: true)
    let account = try await harness.addAccount(server: server)
    let results = try await Self.run(harness, account, passes: 6)
    #expect(results.map(\.stored) == [0, 0, 0, 0, 0, 0])
    #expect(results.map(\.wait) == [5, 10, 20, 40, 60, 60])
    // The per-fetch bound on sessions holds: the budget plus one per pass.
    #expect(server.sessionCount == 6 * (Self.limit + 1))
  }

  /// A server that gives the mailbox a new validity before every pass: each pass deletes the
  /// local copy, stores the same 3 messages again and fails on the budget. Messages stored in a
  /// pass are no progress when the pass deleted the mailbox first: after the first pass (a
  /// first sync, which does advance), the backoff grows as for a pass that stores nothing,
  /// instead of retrying at the base delay for ever.
  @Test func aMailboxRebuiltEveryPassIsNoProgress() async throws {
    var policy = SyncPolicy.testing
    policy.headerRecoveryLimit = Self.limit
    let harness = try Harness(policy: policy)
    let server = Self.floodedServer(evenMinimal: false)
    let account = try await harness.addAccount(server: server)
    let results = try await Self.run(harness, account, passes: 6) {
      server.resetValidity(of: "INBOX")
    }
    #expect(results.map(\.stored) == [3, 3, 3, 3, 3, 3])
    #expect(results.map(\.wait) == [5, 10, 20, 40, 60, 60])
  }

  /// With room for two quick retries a day, the first two passes are followed after the base
  /// delay; the third and fourth, which make progress too, back off (5 s, then 10, 20 s); the
  /// fifth completes the mailbox. A day later quick retries are granted again.
  @Test func quickRetriesAreCappedADay() async throws {
    var policy = SyncPolicy.testing
    policy.headerRecoveryLimit = Self.limit
    policy.headerRecoveryQuickRetriesPerDay = 2
    let harness = try Harness(policy: policy)
    let server = Self.floodedServer(evenMinimal: false)
    let account = try await harness.addAccount(server: server)
    let results = try await Self.run(harness, account, passes: Self.rounds + 1)
    #expect(results.map(\.stored) == [3, 6, 9, 12, 12])
    #expect(results.map(\.wait) == [5, 5, 10, 20, 300])
    try await expectInSync(
      harness.database, account.id, server, minimal: ["INBOX": Set(1...12)])

    // More than 24 hours after the two quick retries: two are granted again, no more.
    harness.clock.advance(by: .seconds(86_400 + 60))
    let syncer = try #require(await harness.engine.syncer(account.id))
    #expect(await syncer.grantsQuickRetry())
    #expect(await syncer.grantsQuickRetry())
    #expect(await !syncer.grantsQuickRetry())
  }
}
