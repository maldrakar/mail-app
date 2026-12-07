import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Testing

@testable import MailSync

// Every suite here has a one-minute time limit. It is a hang guard, not a measure of these
// tests: they run on a manual clock. Swift Testing counts it from the test's start, including
// the time spent waiting for a thread, so it also measures the load of the whole run; that is
// why the Linux CI job runs one test target per process.

/// One pass at a time (`syncOnce`), against the fake server: what the store holds afterwards
/// and which calls the server received.
@Suite(.timeLimit(.minutes(1)))
struct FirstSyncTests {
  @Test func aFirstSyncOfSeveralMailboxesEqualsTheServerInboxFirst() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    let account = try await harness.addAccount(server: server)
    try await harness.syncOnce(account)

    try await expectInSync(harness.database, account.id, server)
    let calls = server.calls
    #expect(
      FakeMailServer.statusPaths(calls) == [
        "INBOX", "Sent", "Drafts", "Archive", "Projects/2026", "Junk", "Trash",
      ])
    let fetches = FakeMailServer.headerFetches(calls)
    #expect(fetches.map(\.path) == ["INBOX", "Sent", "Archive", "Projects/2026"])
    #expect(fetches.first?.uids == [1...25])
    #expect(
      fetches.allSatisfy { $0.options == HeaderFetchOptions(order: .newestFirst, batchSize: 10) })
    #expect(FakeMailServer.changeFetches(calls).isEmpty)
    #expect(server.sessionCount == 1)

    // Roles and hierarchy; a level that holds no messages is not stored.
    let mailboxes = try await harness.database.mailboxes(of: account.id).map(\.mailbox)
    #expect(!mailboxes.contains { $0.path == "Projects" })
    #expect(mailboxes.first { $0.path == "INBOX" }?.role == .inbox)
    #expect(mailboxes.first { $0.path == "Sent" }?.role == .sent)
    #expect(mailboxes.first { $0.path == "Projects/2026" }?.delimiter == "/")
  }

  @Test func syncOrderPutsTheInboxFirstAndTheLargeOrUselessLast() {
    let account = AccountID()
    func mailbox(_ path: String, _ role: MailboxRole) -> Mailbox {
      Mailbox(
        id: MailboxID(rawValue: Int64(path.count)), accountID: account, path: path,
        delimiter: "/", role: role)
    }
    let ordered = AccountSyncer.syncOrder([
      mailbox("[Gmail]/All Mail", .allMail), mailbox("Trash", .trash), mailbox("Zeta", .none),
      mailbox("Junk", .junk), mailbox("Alpha", .none), mailbox("Sent", .sent),
      mailbox("INBOX", .inbox), mailbox("Drafts", .drafts), mailbox("Archive", .archive),
    ])
    #expect(
      ordered.map(\.path) == [
        "INBOX", "Sent", "Drafts", "Archive", "Alpha", "Zeta", "Junk", "Trash", "[Gmail]/All Mail",
      ])
  }
}

// MARK: - Interruption and resume

/// How a pass is interrupted.
enum Interruption: String, CaseIterable, CustomStringConvertible {
  /// The connection drops: a transient error that ends the session.
  case connectionLost
  /// The process stops: the task is cancelled while the call runs (a stream element is then
  /// still delivered, and the engine is in the middle of storing it).
  case processStopped

  var description: String { rawValue }
}

/// Where a pass is interrupted: during the `call`-th call of `operation` (from 0), after its
/// stream delivered `after` elements.
struct InterruptionPoint: CustomStringConvertible {
  var operation: FakeMailServer.Operation
  var call: Int
  var after: Int

  var description: String { "\(operation) call \(call) after \(after)" }
}

/// What happens before the interrupted pass.
enum Scenario: String, CaseIterable, CustomStringConvertible {
  /// Nothing: the interrupted pass is the first sync.
  case firstSync
  /// A complete first sync, then new mail, flag changes and removals on the server.
  case repeatedSync

  var description: String { rawValue }

  func prepare(_ harness: Harness, _ account: Account, _ server: FakeMailServer) async throws {
    switch self {
    case .firstSync: break
    case .repeatedSync:
      try await harness.syncOnce(account)
      changeScenarioServer(server)
    }
  }
}

@Suite(.timeLimit(.minutes(1)))
struct ResumeTests {
  static let operations: [FakeMailServer.Operation] = [
    .openSession, .listMailboxes, .status, .messageUIDs, .fetchChanges, .fetchHeaders,
  ]

  /// Every interruption point of the scenario's pass is tried, for both kinds of interruption:
  /// every call of every operation the pass makes, and for streamed calls every element
  /// boundary (before the first element, between two, after the last). After each, one more
  /// pass must make the store equal to the server without fetching any stored message again.
  @Test(
    arguments: Scenario.allCases,
    [FakeMailServer.ChangeDetection.history, .flagHistory, .comparison]
  )
  func anInterruptedPassResumesToTheSameResultWithoutRefetching(
    scenario: Scenario, detection: FakeMailServer.ChangeDetection
  ) async throws {
    // A first sync does not depend on how changes are found.
    if scenario == .firstSync && detection != .history { return }
    try await checkEveryPoint(scenario, detection, reportsNextUID: true)
  }

  /// The same for a backend that does not report the next UID: the engine derives it from the
  /// UIDs it holds.
  @Test(arguments: Scenario.allCases)
  func anInterruptedPassWithoutNextUIDsResumesToTheSameResult(scenario: Scenario) async throws {
    try await checkEveryPoint(scenario, .history, reportsNextUID: false)
  }

  private func checkEveryPoint(
    _ scenario: Scenario, _ detection: FakeMailServer.ChangeDetection, reportsNextUID: Bool
  ) async throws {
    // The calls of an uninterrupted pass, per operation.
    let reference = try Harness()
    let referenceServer = scenarioServer(detection: detection, reportsNextUID: reportsNextUID)
    let referenceAccount = try await reference.addAccount(server: referenceServer)
    try await scenario.prepare(reference, referenceAccount, referenceServer)
    let mark = referenceServer.calls.count
    try await reference.syncOnce(referenceAccount)
    let passCalls = referenceServer.calls[mark...]

    var tried = 0
    for operation in Self.operations {
      let callCount = passCalls.filter { Self.operation(of: $0) == operation }.count
      let streamed = operation == .fetchHeaders || operation == .fetchChanges
      for call in 0..<callCount {
        var after = 0
        while true {
          let point = InterruptionPoint(operation: operation, call: call, after: after)
          let fired = try await check(
            scenario, detection, reportsNextUID, point, .connectionLost)
          // A point past the stream's end does not interrupt anything: the stream is done.
          guard fired else { break }
          _ = try await check(scenario, detection, reportsNextUID, point, .processStopped)
          tried += 1
          if !streamed { break }
          after += 1
        }
      }
    }
    // 20 to 62 points per case with the scenario server.
    #expect(tried >= 20, "only \(tried) interruption points")
  }

  /// Interrupts a pass at `point`, then runs another; returns whether the interruption fired.
  private func check(
    _ scenario: Scenario, _ detection: FakeMailServer.ChangeDetection, _ reportsNextUID: Bool,
    _ point: InterruptionPoint, _ interruption: Interruption
  ) async throws -> Bool {
    let harness = try Harness()
    let server = scenarioServer(detection: detection, reportsNextUID: reportsNextUID)
    let account = try await harness.addAccount(server: server)
    try await scenario.prepare(harness, account, server)
    switch interruption {
    case .connectionLost:
      server.failNext(
        point.operation, with: transient(), afterElements: point.after, skippingCalls: point.call)
    case .processStopped:
      server.performDuring(point.operation, afterElements: point.after, skippingCalls: point.call) {
        withUnsafeCurrentTask { $0?.cancel() }
      }
    }
    let syncer = try #require(await harness.engine.syncer(account.id))
    let outcome = await Task { try await syncer.syncOnce() }.result
    var fired = true
    if case .success = outcome { fired = false }

    let stored = try await storedUIDs(harness.database, account.id)
    if scenario == .firstSync, interruption == .connectionLost, point.operation == .fetchHeaders,
      point.call == 0, reportsNextUID
    {
      // The inbox's first fetch: whole batches, newest first, are stored as they arrive.
      let expected =
        point.after == 0
        ? MessageUIDSet() : MessageUIDSet([(26 - UInt32(min(point.after * 10, 25)))...25])
      #expect(stored["INBOX"] ?? MessageUIDSet() == expected, "\(point)")
    }

    let mark = server.calls.count
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
    for fetch in FakeMailServer.headerFetches(server.calls[mark...])
    where fetch.options.detail == .full {
      let refetched = fetch.uids.intersection(stored[fetch.path] ?? MessageUIDSet())
      #expect(
        refetched.isEmpty,
        """
        \(scenario) \(detection) next UID \(reportsNextUID) \(point) \(interruption): \
        refetched \(refetched) of \(fetch.path)
        """)
    }
    return fired
  }

  private static func operation(of call: FakeMailServer.Call) -> FakeMailServer.Operation? {
    switch call {
    case .openSession: .openSession
    case .listMailboxes: .listMailboxes
    case .status: .status
    case .messageUIDs: .messageUIDs
    case .fetchHeaders: .fetchHeaders
    case .fetchChanges: .fetchChanges
    case .fetchBody: .fetchBody
    case .changeFlags: .changeFlags
    case .moveMessages: .moveMessages
    case .copyMessages: .copyMessages
    case .removeMessages: .removeMessages
    case .appendMessage: .appendMessage
    case .submit: .submit
    case .checkOutgoingServer: .checkOutgoingServer
    case .close: nil
    }
  }
}

// MARK: - Repeated sync

@Suite(.timeLimit(.minutes(1)))
struct RepeatedSyncTests {
  static let detections: [FakeMailServer.ChangeDetection] = [.history, .flagHistory, .comparison]

  /// A first sync, then `change` on the server, then a second pass; returns the second pass's
  /// calls.
  private func syncTwice(
    _ detection: FakeMailServer.ChangeDetection, change: (FakeMailServer) -> Void
  ) async throws -> (Harness, Account, FakeMailServer, ArraySlice<FakeMailServer.Call>) {
    let harness = try Harness()
    let server = scenarioServer(detection: detection)
    let account = try await harness.addAccount(server: server)
    try await harness.syncOnce(account)
    change(server)
    let mark = server.calls.count
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
    return (harness, account, server, server.calls[mark...])
  }

  @Test(arguments: detections)
  func newMailIsFetchedAboveTheHighestKnownUIDOnly(detection: FakeMailServer.ChangeDetection)
    async throws
  {
    let (_, _, _, calls) = try await syncTwice(detection) { server in
      server.appendMessages(13, to: "INBOX")
    }
    let fetches = FakeMailServer.headerFetches(calls)
    #expect(fetches.map(\.path) == ["INBOX"])
    #expect(fetches.first?.uids == [26...UInt32.max])
    #expect(fetches.first?.options == HeaderFetchOptions(order: .ascending, batchSize: 10))
  }

  @Test(arguments: detections)
  func flagChangesAreAppliedWithoutFetchingHeaders(detection: FakeMailServer.ChangeDetection)
    async throws
  {
    let (_, _, _, calls) = try await syncTwice(detection) { server in
      server.setFlags([.seen, .answered], keywords: ["$Label1"], uid: 4, in: "INBOX")
      server.setFlags([], uid: 20, in: "INBOX")
    }
    #expect(FakeMailServer.headerFetches(calls).isEmpty)
    #expect(FakeMailServer.changeFetches(calls).contains("INBOX"))
  }

  @Test(arguments: detections)
  func removalsAreDeleted(detection: FakeMailServer.ChangeDetection) async throws {
    let (_, _, _, calls) = try await syncTwice(detection) { server in
      server.remove([1...3, 25...25], from: "INBOX")
      server.remove([1...12], from: "Archive")
    }
    #expect(FakeMailServer.headerFetches(calls).isEmpty)
  }

  @Test(arguments: detections)
  func newMailFlagsAndRemovalsTogether(detection: FakeMailServer.ChangeDetection) async throws {
    let (_, _, _, calls) = try await syncTwice(detection, change: changeScenarioServer)
    #expect(FakeMailServer.headerFetches(calls).map(\.path) == ["INBOX", "Archive"])
  }

  /// A mailbox with nothing new costs one status call: no headers, and with a change cursor
  /// not even a change query.
  @Test(arguments: detections)
  func nothingChangedCostsOneStatusPerMailbox(detection: FakeMailServer.ChangeDetection)
    async throws
  {
    let (_, _, _, calls) = try await syncTwice(detection) { _ in }
    #expect(FakeMailServer.headerFetches(calls).isEmpty)
    #expect(!calls.contains { if case .messageUIDs = $0 { true } else { false } })
    #expect(FakeMailServer.statusPaths(calls).count == 7)
    if detection == .comparison {
      // Without a cursor only a comparison can tell: the provider's fallback.
      #expect(
        FakeMailServer.changeFetches(calls).sorted() == [
          "Archive", "INBOX", "Projects/2026", "Sent",
        ])
    } else {
      #expect(FakeMailServer.changeFetches(calls).isEmpty)
      #expect(calls.count == 7 + 3)  // open, list, 7 statuses, close
    }
  }

  /// A server whose change cursor does not move on removals (CONDSTORE without QRESYNC is not
  /// required to move it): the status shows the same cursor and next UID, and only the message
  /// count tells that the mailbox changed. The removal must still reach the store.
  @Test func aRemovalThatLeavesTheChangeCursorAloneIsFound() async throws {
    let harness = try Harness()
    let server = scenarioServer(detection: .flagHistory)
    server.setRemovalsMoveChangeCursor(false)
    let account = try await harness.addAccount(server: server)
    try await harness.syncOnce(account)
    let before = try #require(server.status(of: "INBOX"))
    server.remove([3...3, 17...17], from: "INBOX")
    let after = try #require(server.status(of: "INBOX"))
    #expect(after.changeCursor == before.changeCursor)
    #expect(after.nextUID == before.nextUID)
    #expect(after.messageCount == before.messageCount - 2)
    let mark = server.calls.count
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
    #expect(FakeMailServer.changeFetches(server.calls[mark...]) == ["INBOX"])
  }

  @Test func aMailboxAddedOnTheServerIsSynchronised() async throws {
    _ = try await syncTwice(.history) { server in
      server.addMailbox(FakeMailServer.mailbox("Lists/Swift"))
      server.appendMessages(4, to: "Lists/Swift")
    }
  }

  @Test func aMailboxRemovedOnTheServerIsDeletedWithItsMessages() async throws {
    let (harness, account, _, _) = try await syncTwice(.history) { server in
      server.deleteMailbox("Archive")
    }
    let paths = try await harness.database.mailboxes(of: account.id).map(\.mailbox.path)
    #expect(!paths.contains("Archive"))
    let all = try await harness.database.unifiedMessages(role: .archive, limit: 100)
    #expect(all.messages.isEmpty)
  }

  @Test(arguments: detections)
  func aNewValidityRebuildsTheMailbox(detection: FakeMailServer.ChangeDetection) async throws {
    let (harness, account, server, calls) = try await syncTwice(detection) { server in
      // Renumbering after removals moves every UID, so stale UIDs would show.
      server.remove([2...5], from: "INBOX")
      server.resetValidity(of: "INBOX")
    }
    let inbox = try #require(
      try await harness.database.mailboxes(of: account.id).first { $0.mailbox.path == "INBOX" })
    let state = try await harness.database.syncState(of: inbox.id)
    #expect(state.uidValidity == server.status(of: "INBOX")?.validity.uidValidity)
    #expect(FakeMailServer.headerFetches(calls).map(\.path) == ["INBOX"])
    #expect(FakeMailServer.headerFetches(calls).first?.uids == [1...21])
  }

  @Test func mailArrivingAndRemovedDuringAFirstSyncIsCaughtUpNext() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    let account = try await harness.addAccount(server: server)
    // After the inbox's first batch (UIDs 16-25): a new message, the removal of a stored one
    // (22) and of one not fetched yet (5).
    server.performDuring(.fetchHeaders, afterElements: 1) {
      server.append(FakeMailServer.sampleHeader(500), to: "INBOX")
      server.remove([5...5, 22...22], from: "INBOX")
    }
    try await harness.syncOnce(account)
    let afterFirst = try await storedUIDs(harness.database, account.id)
    #expect(afterFirst["INBOX"] == [1...4, 6...25])
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
  }

  @Test(arguments: detections)
  func changesDuringARepeatedSyncAreCaughtUpNext(detection: FakeMailServer.ChangeDetection)
    async throws
  {
    let harness = try Harness()
    let server = scenarioServer(detection: detection)
    let account = try await harness.addAccount(server: server)
    try await harness.syncOnce(account)
    server.setFlags([.flagged], uid: 2, in: "INBOX")
    server.performDuring(.fetchChanges, afterElements: 1) {
      server.appendMessages(2, to: "INBOX")
      server.remove([8...8], from: "INBOX")
      server.setFlags([.draft], uid: 9, in: "INBOX")
    }
    try await harness.syncOnce(account)
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
  }
}

// MARK: - Headers too large

@Suite(.timeLimit(.minutes(1)))
struct TooLargeTests {
  /// 30 messages, batches of 10 newest first: [21-30], [11-20], [1-10]; UIDs 5 and 7 are too
  /// large, both in the last batch.
  private func setUp(reportsUID: Bool) async throws -> (Harness, Account, FakeMailServer) {
    let harness = try Harness()
    let server = FakeMailServer(mailboxes: [FakeMailServer.mailbox("INBOX", role: .inbox)])
    server.appendMessages(30, to: "INBOX")
    server.makeHeaderTooLarge(uid: 5, in: "INBOX", reportsUID: reportsUID)
    server.makeHeaderTooLarge(uid: 7, in: "INBOX", reportsUID: reportsUID)
    let account = try await harness.addAccount(server: server)
    return (harness, account, server)
  }

  @Test func namedTooLargeHeadersAreStoredMinimalAndEverythingElseInFull() async throws {
    let (harness, account, server) = try await setUp(reportsUID: true)
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server, minimal: ["INBOX": [5, 7]])

    let fetches = FakeMailServer.headerFetches(server.calls)
    // The batch fails at 5 (its oldest too-large message), then at 7, then completes; then
    // the two alone, minimal.
    #expect(
      fetches.map(\.uids) == [
        [1...30], [1...4, 6...10], [1...4, 6...6, 8...10], MessageUIDSet(uids: [5, 7]),
      ])
    #expect(fetches.map(\.options.batchSize) == [10, 10, 10, 10])
    #expect(fetches.last?.options.detail == .minimal)
    // Each too-large error ended its session.
    #expect(server.sessionCount == 3)
  }

  @Test func unnamedTooLargeHeadersAreFoundInBatchesOfOne() async throws {
    let (harness, account, server) = try await setUp(reportsUID: false)
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server, minimal: ["INBOX": [5, 7]])

    let fetches = FakeMailServer.headerFetches(server.calls)
    // [1-10] fails unnamed; in batches of one 10, 9, 8 arrive and 7 is named; back at 10,
    // [1-6] fails unnamed; in batches of one 6 arrives and 5 is named; [1-4] completes; then
    // the two minimal.
    #expect(
      fetches.map(\.uids) == [
        [1...30], [1...10], [1...6], [1...6], [1...4], MessageUIDSet(uids: [5, 7]),
      ])
    #expect(fetches.map(\.options.batchSize) == [10, 1, 10, 1, 10, 10])
    #expect(server.sessionCount == 5)
  }

  @Test func aTooLargeHeaderInNewMailIsStoredMinimal() async throws {
    let harness = try Harness()
    let server = FakeMailServer(mailboxes: [FakeMailServer.mailbox("INBOX", role: .inbox)])
    server.appendMessages(3, to: "INBOX")
    let account = try await harness.addAccount(server: server)
    try await harness.syncOnce(account)
    server.appendMessages(12, to: "INBOX")
    server.makeHeaderTooLarge(uid: 9, in: "INBOX", reportsUID: false)
    server.makeHeaderTooLarge(uid: 15, in: "INBOX", reportsUID: true)
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server, minimal: ["INBOX": [9, 15]])
    #expect(FakeMailServer.headerFetches(server.calls).count <= 8)
  }

  /// A named too-large header (20) is skipped in the first batch, newest first; the fetch of
  /// the rest is cut off after its first batch, before the minimal fetch. The store holds
  /// 15-19 and 21-25, so the lowest stored UID is above 20: the next pass must compute what is
  /// left from the stored UIDs (1-14 and 20), not from the lowest one, and store 20 minimal.
  @Test func aTooLargeHeaderSkippedBeforeAnInterruptionIsFetchedNext() async throws {
    let harness = try Harness()
    let server = FakeMailServer(mailboxes: [FakeMailServer.mailbox("INBOX", role: .inbox)])
    server.appendMessages(25, to: "INBOX")
    server.makeHeaderTooLarge(uid: 20, in: "INBOX", reportsUID: true)
    server.failNext(.fetchHeaders, with: transient(), afterElements: 1, skippingCalls: 1)
    let account = try await harness.addAccount(server: server)
    await #expect(throws: MailProviderError.self) { try await harness.syncOnce(account) }
    #expect(try await storedUIDs(harness.database, account.id)["INBOX"] == [15...19, 21...25])
    #expect(
      FakeMailServer.headerFetches(server.calls).map(\.uids) == [[1...25], [1...19, 21...25]])

    let mark = server.calls.count
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server, minimal: ["INBOX": [20]])
    let fetches = FakeMailServer.headerFetches(server.calls[mark...])
    #expect(fetches.first?.uids == [1...14, 20...20])
    #expect(fetches.last?.uids == [20...20])
    #expect(fetches.last?.options.detail == .minimal)
  }

  /// A minimal header stays stored: the next passes do not try the full one again.
  @Test func storedMinimalHeadersAreNotFetchedAgain() async throws {
    let (harness, account, server) = try await setUp(reportsUID: true)
    try await harness.syncOnce(account)
    let mark = server.calls.count
    try await harness.syncOnce(account)
    #expect(FakeMailServer.headerFetches(server.calls[mark...]).isEmpty)
  }
}

// MARK: - Without a next UID

/// A backend that does not report the next UID: the engine derives it from the UIDs it holds.
@Suite(.timeLimit(.minutes(1)))
struct NoNextUIDTests {
  @Test func aFirstSyncAndLaterChangesReachTheServerState() async throws {
    let harness = try Harness()
    let server = scenarioServer(reportsNextUID: false)
    let account = try await harness.addAccount(server: server)
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
    // The first sync lists the UIDs of each mailbox to find where new mail starts.
    #expect(
      server.calls.filter { if case .messageUIDs = $0 { true } else { false } }.count == 7)

    changeScenarioServer(server)
    var mark = server.calls.count
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
    let inbox = FakeMailServer.headerFetches(server.calls[mark...]).filter { $0.path == "INBOX" }
    #expect(inbox.map(\.uids) == [[26...UInt32.max]])

    // Nothing new: the fetch above the highest UID finds nothing, and nothing is refetched.
    mark = server.calls.count
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
    let again = FakeMailServer.headerFetches(server.calls[mark...]).filter { $0.path == "INBOX" }
    #expect(again.map(\.uids) == [[39...UInt32.max]])
  }

  /// UIDs 26-28 arrive; the fetch delivers 26 and 28 but leaves 27 out, as a provider may leave
  /// out a message that arrived during the call while delivering a later one. The next UID is
  /// not advanced past 27 before 27 is fetched.
  @Test func aMessageLeftOutOfTheNewMailFetchIsNotSkipped() async throws {
    let harness = try Harness()
    let server = FakeMailServer(mailboxes: [FakeMailServer.mailbox("INBOX", role: .inbox)])
    server.setReportsNextUID(false)
    server.appendMessages(25, to: "INBOX")
    let account = try await harness.addAccount(server: server)
    try await harness.syncOnce(account)

    server.appendMessages(3, to: "INBOX")
    server.leaveOutOfNextHeaderFetch([27...27])
    let mark = server.calls.count
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
    #expect(
      FakeMailServer.headerFetches(server.calls[mark...]).map(\.uids) == [
        [26...UInt32.max], [27...27],
      ])
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
  }

  /// Messages removed among the new ones leave gaps below the highest delivered UID; the one
  /// narrow fetch of those gaps finds nothing, and they are never asked for again.
  @Test func gapsAmongNewMailCostOneNarrowFetch() async throws {
    let harness = try Harness()
    let server = FakeMailServer(mailboxes: [FakeMailServer.mailbox("INBOX", role: .inbox)])
    server.setReportsNextUID(false)
    server.appendMessages(5, to: "INBOX")
    let account = try await harness.addAccount(server: server)
    try await harness.syncOnce(account)
    server.appendMessages(5, to: "INBOX")
    server.remove([7...8], from: "INBOX")
    var mark = server.calls.count
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
    #expect(
      FakeMailServer.headerFetches(server.calls[mark...]).map(\.uids) == [
        [6...UInt32.max], [7...8],
      ])
    mark = server.calls.count
    try await harness.syncOnce(account)
    #expect(FakeMailServer.headerFetches(server.calls[mark...]).map(\.uids) == [[11...UInt32.max]])
  }
}
