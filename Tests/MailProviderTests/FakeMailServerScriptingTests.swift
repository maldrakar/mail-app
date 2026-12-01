import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import Synchronization
import Testing

/// The fake's change-detection modes and scripted events, which the sync engine's tests use.
@Suite(.timeLimit(.minutes(1)))
struct FakeMailServerScriptingTests {
  /// The three strategies report the same removals and the same changed flags; only the
  /// comparison also reports unchanged flags (as the IMAP fallback does).
  @Test(arguments: [FakeMailServer.ChangeDetection.history, .flagHistory, .comparison])
  func everyChangeDetectionReportsTheSameChanges(detection: FakeMailServer.ChangeDetection)
    async throws
  {
    let server = FakeMailServer()
    server.setChangeDetection(detection)
    server.appendMessages(6, to: "INBOX")
    let session = try await FakeMailProvider(server: server).openSession()
    let before = try await session.status(of: "INBOX")
    #expect((before.changeCursor == nil) == (detection == .comparison))
    server.setFlags([.answered], uid: 1, in: "INBOX")
    server.remove([3...4], from: "INBOX")
    let changes = try await session.fetchChanges(
      in: "INBOX", since: before.syncPoint, known: [1...6]
    ) { try await $0.collect() }
    #expect(changes.first == .removed([3...4]))
    #expect(changes.contains(.flags(uid: 1, flags: [.answered], keywords: [])))
    // The removal, then the flags of 1 only, or of all four remaining messages.
    #expect(changes.count == (detection == .comparison ? 5 : 2))
    await session.close()
  }

  @Test func scriptedEventsCanSkipCalls() async throws {
    let server = FakeMailServer()
    server.failNext(
      .status, with: MailProviderError(.permanent, "no", sessionEnded: false), skippingCalls: 1)
    let session = try await FakeMailProvider(server: server).openSession()
    _ = try await session.status(of: "INBOX")
    await #expect(throws: MailProviderError.self) { try await session.status(of: "Sent") }
    _ = try await session.status(of: "Drafts")
    await session.close()
  }

  @Test func anActionRunsDuringAStreamAndTheStreamGoesOn() async throws {
    let server = FakeMailServer()
    server.appendMessages(30, to: "INBOX")
    let ran = Mutex(false)
    server.performDuring(.fetchHeaders, afterElements: 1) {
      ran.withLock { $0 = true }
      server.remove([5...5], from: "INBOX")
    }
    let session = try await FakeMailProvider(server: server).openSession()
    let status = try await session.status(of: "INBOX")
    let batches = try await session.fetchHeaders(
      in: "INBOX", validity: status.validity, uids: .all,
      options: HeaderFetchOptions(batchSize: 10)
    ) { try await $0.collect() }
    #expect(ran.withLock { $0 })
    let delivered: [UInt32] = batches.flatMap { $0.map(\.uid) }
    let expected: [UInt32] = (1...30).reversed().filter { $0 != 5 }
    #expect(delivered == expected)
    #expect(session.isUsable)
    await session.close()
  }

  @Test func aHangingCallEndsWithCancellationAndEndsTheSession() async throws {
    let server = FakeMailServer()
    server.appendMessages(30, to: "INBOX")
    server.hangNext(.fetchHeaders, afterElements: 1)
    let session = try await FakeMailProvider(server: server).openSession()
    let status = try await session.status(of: "INBOX")
    let task = Task {
      try await session.fetchHeaders(
        in: "INBOX", validity: status.validity, uids: .all,
        options: HeaderFetchOptions(batchSize: 10)
      ) { stream in
        var count = 0
        for try await batch in stream { count += batch.count }
        return count
      }
    }
    await server.waitForHangingCalls(1)
    #expect(server.hangingCalls == 1)
    task.cancel()
    let result = await task.result
    guard case .failure(let error as MailProviderError) = result else {
      Issue.record("the hanging call did not fail: \(result)")
      return
    }
    #expect(error.kind == .cancelled)
    #expect(error.sessionEnded)
    #expect(server.hangingCalls == 0)
    #expect(!session.isUsable)
  }

  /// Without moving the change cursor on removals (CONDSTORE without QRESYNC), only the
  /// message count shows a removal; changes since the cursor still report it.
  @Test func removalsCanLeaveTheChangeCursorAlone() async throws {
    let server = FakeMailServer()
    server.setChangeDetection(.flagHistory)
    server.setRemovalsMoveChangeCursor(false)
    server.appendMessages(6, to: "INBOX")
    let session = try await FakeMailProvider(server: server).openSession()
    let before = try await session.status(of: "INBOX")
    server.remove([2...3], from: "INBOX")
    let after = try await session.status(of: "INBOX")
    #expect(after.changeCursor == before.changeCursor)
    #expect(after.nextUID == before.nextUID)
    #expect(after.messageCount == 4)
    let changes = try await session.fetchChanges(
      in: "INBOX", since: before.syncPoint, known: [1...6]
    ) { try await $0.collect() }
    #expect(changes == [.removed([2...3])])
    // Flag changes still move it.
    server.setFlags([.seen], uid: 1, in: "INBOX")
    #expect(try await session.status(of: "INBOX").changeCursor != before.changeCursor)
    await session.close()
  }

  @Test func theNextUIDCanBeLeftOutOfTheStatus() async throws {
    let server = FakeMailServer()
    server.appendMessages(3, to: "INBOX")
    let session = try await FakeMailProvider(server: server).openSession()
    #expect(try await session.status(of: "INBOX").nextUID == 4)
    server.setReportsNextUID(false)
    let status = try await session.status(of: "INBOX")
    #expect(status.nextUID == nil)
    #expect(status.messageCount == 3)
    await session.close()
  }

  /// A message left out of the next header fetch that requests it, as one that arrived during
  /// the call may be; later fetches deliver it.
  @Test func aMessageCanBeLeftOutOfTheNextHeaderFetch() async throws {
    let server = FakeMailServer()
    server.appendMessages(5, to: "INBOX")
    server.leaveOutOfNextHeaderFetch([3...3])
    let session = try await FakeMailProvider(server: server).openSession()
    let status = try await session.status(of: "INBOX")
    func fetch(_ uids: MessageUIDSet) async throws -> [UInt32] {
      try await session.fetchHeaders(
        in: "INBOX", validity: status.validity, uids: uids,
        options: HeaderFetchOptions(order: .ascending, batchSize: 2)
      ) { try await $0.collect().flatMap { $0.map(\.uid) } }
    }
    #expect(try await fetch([1...2]) == [1, 2], "a fetch that does not request it")
    #expect(try await fetch(.all) == [1, 2, 4, 5])
    #expect(try await fetch(.all) == [1, 2, 3, 4, 5])
    await session.close()
  }

  @Test func closesCanBeHeldUntilReleased() async throws {
    let server = FakeMailServer()
    let session = try await FakeMailProvider(server: server).openSession()
    server.holdCloses()
    let closed = Mutex(false)
    let closing = Task {
      await session.close()
      closed.withLock { $0 = true }
    }
    await server.waitForHeldCloses(1)
    #expect(server.heldCloses == 1)
    #expect(server.calls.last == .close)
    #expect(!closed.withLock { $0 })
    closing.cancel()
    #expect(server.heldCloses == 1, "cancelling the closing task does not end the wait")
    server.releaseCloses()
    await closing.value
    #expect(closed.withLock { $0 })
    #expect(!session.isUsable)
    #expect(server.heldCloses == 0)
    // Released: closes finish at once again.
    let other = try await FakeMailProvider(server: server).openSession()
    await other.close()
    #expect(!other.isUsable)
  }
}
