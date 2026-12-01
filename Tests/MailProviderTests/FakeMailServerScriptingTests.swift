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
}
