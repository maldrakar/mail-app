import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import Testing

/// The fake provider must honour the provider contract, since the sync engine's tests rely on it.
@Suite(.timeLimit(.minutes(1)))
struct FakeMailProviderTests {
  @Test func firstSyncStreamsNewestFirstInBatches() async throws {
    let server = FakeMailServer()
    server.appendMessages(100, to: "INBOX")
    let session = try await FakeMailProvider(server: server).openSession()
    let mailboxes = try await session.listMailboxes()
    #expect(mailboxes.first { $0.role == .inbox }?.path == "INBOX")
    let status = try await session.status(of: "inbox")
    #expect(status.messageCount == 100)
    #expect(status.nextUID == 101)
    let options = HeaderFetchOptions(order: .newestFirst, batchSize: 30)
    let batches = try await session.fetchHeaders(
      in: "INBOX", validity: status.validity, uids: .all, options: options
    ) { try await $0.collect() }
    #expect(batches.map(\.count) == [30, 30, 30, 10])
    #expect(batches.flatMap { $0.map(\.uid) } == Array((1...100).reversed()))
    #expect(batches[0][0].subject == "Message 100")
    #expect(
      server.calls == [
        .openSession, .listMailboxes, .status("inbox"),
        .fetchHeaders("INBOX", uids: .all, options: options),
      ])
    await session.close()
    #expect(!session.isUsable)
  }

  @Test func changesSinceACursorAndTheFallbackAgree() async throws {
    for cursors in [true, false] {
      let server = FakeMailServer(supportsChangeCursors: cursors)
      server.appendMessages(10, to: "INBOX")
      let session = try await FakeMailProvider(server: server).openSession()
      let before = try await session.status(of: "INBOX")
      #expect((before.changeCursor != nil) == cursors)
      server.setFlags([.seen, .flagged], keywords: ["$Work"], uid: 2, in: "INBOX")
      server.remove([4...5], from: "INBOX")
      server.appendMessages(1, to: "INBOX")  // new mail is not a change of known messages
      let changes = try await session.fetchChanges(
        in: "INBOX", since: before.syncPoint, known: [1...10]
      ) { try await $0.collect() }
      #expect(changes.first == .removed([4...5]))
      #expect(changes.contains(.flags(uid: 2, flags: [.seen, .flagged], keywords: ["$Work"])))
      let reported = Set(
        changes.compactMap { change -> UInt32? in
          if case .flags(let uid, _, _) = change { return uid }
          return nil
        })
      // With a cursor only the changed message; without, every known message still there.
      #expect(reported == (cursors ? [2] : [1, 2, 3, 6, 7, 8, 9, 10]))
    }
  }

  @Test func aNewValidityIsReportedAsReset() async throws {
    let server = FakeMailServer()
    server.appendMessages(3, to: "INBOX")
    let session = try await FakeMailProvider(server: server).openSession()
    let before = try await session.status(of: "INBOX")
    server.resetValidity(of: "INBOX")
    await #expect {
      try await session.fetchChanges(in: "INBOX", since: before.syncPoint, known: [1...3]) { _ in }
    } throws: { error in
      (error as? MailProviderError)?.kind == .mailboxReset
    }
    #expect(session.isUsable)
    let after = try await session.status(of: "INBOX")
    #expect(after.validity != before.validity)
  }

  @Test func aScriptedFailureEndsTheStreamAndTheSession() async throws {
    let server = FakeMailServer()
    server.appendMessages(10, to: "INBOX")
    server.failNext(
      .fetchHeaders, with: MailProviderError(.transient, "dropped", sessionEnded: true),
      afterElements: 1)
    let provider = FakeMailProvider(server: server)
    let session = try await provider.openSession()
    let status = try await session.status(of: "INBOX")
    var received: [[MessageHeader]] = []
    await #expect {
      try await session.fetchHeaders(
        in: "INBOX", validity: status.validity, uids: .all,
        options: HeaderFetchOptions(batchSize: 4)
      ) { stream in
        for try await batch in stream { received.append(batch) }
      }
    } throws: { error in
      (error as? MailProviderError)?.kind == .transient
    }
    #expect(received.map(\.count) == [4])
    #expect(!session.isUsable)
    await #expect {
      try await session.status(of: "INBOX")
    } throws: { error in
      (error as? MailProviderError)?.sessionEnded == true
    }
    // A new session works.
    let again = try await provider.openSession()
    #expect(try await again.status(of: "INBOX").messageCount == 10)
  }

  @Test func oneOperationAtATime() async throws {
    let server = FakeMailServer()
    server.appendMessages(3, to: "INBOX")
    let session = try await FakeMailProvider(server: server).openSession()
    let status = try await session.status(of: "INBOX")
    _ = try await session.fetchHeaders(
      in: "INBOX", validity: status.validity, uids: .all, options: HeaderFetchOptions()
    ) { _ in
      await #expect {
        try await session.status(of: "INBOX")
      } throws: { error in
        (error as? MailProviderError)?.kind == .invalidRequest
      }
    }
    #expect(session.isUsable)
  }

  @Test func bodiesStreamInChunksAndAMissingMessageIsReported() async throws {
    let server = FakeMailServer()
    let big = Data(repeating: 0x41, count: 40_000)
    let uid = server.append(FakeMailServer.sampleHeader(1), body: big, to: "INBOX")
    let session = try await FakeMailProvider(server: server).openSession()
    let status = try await session.status(of: "INBOX")
    let chunks = try await session.fetchBody(in: "INBOX", validity: status.validity, uid: uid) {
      try await $0.collect()
    }
    #expect(chunks.count == 3)
    #expect(Data(chunks.joined()) == big)
    await #expect {
      try await session.fetchBody(in: "INBOX", validity: status.validity, uid: 99) {
        try await $0.collect()
      }
    } throws: { error in
      (error as? MailProviderError)?.kind == .messageNotFound
    }
    #expect(session.isUsable)
  }

  @Test func openingASessionCanFail() async throws {
    let server = FakeMailServer()
    server.failNext(
      .openSession,
      with: MailProviderError(.authenticationRejected, "wrong password", sessionEnded: true))
    await #expect {
      try await FakeMailProvider(server: server).openSession()
    } throws: { error in
      (error as? MailProviderError)?.kind == .authenticationRejected
    }
    _ = try await FakeMailProvider(server: server).openSession()
  }
}
