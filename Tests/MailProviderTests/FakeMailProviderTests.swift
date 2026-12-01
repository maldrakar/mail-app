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

  /// A too-large header in the middle of a newest-first batch: nothing of that batch arrives,
  /// what did arrive is whole batches, and the documented recipe recovers every message.
  @Test func aTooLargeHeaderFailsItsWholeBatchAndTheRecipeRecoversEverything() async throws {
    let server = FakeMailServer()
    server.appendMessages(10, to: "INBOX")
    server.makeHeaderTooLarge(uid: 5, in: "INBOX")
    let provider = FakeMailProvider(server: server)
    let session = try await provider.openSession()
    let validity = try await session.status(of: "INBOX").validity
    var delivered: [UInt32] = []
    var tooLarge: UInt32?
    do {
      try await session.fetchHeaders(
        in: "INBOX", validity: validity, uids: .all, options: HeaderFetchOptions(batchSize: 4)
      ) { stream in
        for try await batch in stream { delivered += batch.map(\.uid) }
      }
      Issue.record("the fetch did not fail")
    } catch let error as MailProviderError {
      #expect(error.kind == .messageTooLarge)
      #expect(error.sessionEnded)
      tooLarge = error.uid
    }
    // Batches are [10-7], [6-3], [2-1]; the second holds UID 5.
    #expect(delivered == [10, 9, 8, 7])
    #expect(tooLarge == 5)
    #expect(!session.isUsable)

    let again = try await provider.openSession()
    let remaining = try await again.messageUIDs(in: "INBOX", validity: validity)
      .subtracting(MessageUIDSet(uids: delivered)).subtracting([5...5])
    try await again.fetchHeaders(
      in: "INBOX", validity: validity, uids: remaining, options: HeaderFetchOptions(batchSize: 4)
    ) { stream in
      for try await batch in stream { delivered += batch.map(\.uid) }
    }
    let minimal = try await again.fetchHeaders(
      in: "INBOX", validity: validity, uids: [5...5],
      options: HeaderFetchOptions(detail: .minimal)
    ) { try await $0.collect() }
    #expect(minimal.flatMap { $0.map(\.uid) } == [5])
    #expect(Set(delivered + [5]) == Set(1...10))
    #expect(again.isUsable)
  }

  /// A failure while a batch is produced (a dropped connection) delivers nothing of that batch.
  @Test func aFailureHalfwayThroughABatchDeliversNothingOfIt() async throws {
    for order in [HeaderFetchOptions.Order.newestFirst, .ascending] {
      let server = FakeMailServer()
      server.appendMessages(10, to: "INBOX")
      server.failNext(
        .fetchHeaders, with: MailProviderError(.transient, "dropped", sessionEnded: true),
        afterElements: 1)
      let session = try await FakeMailProvider(server: server).openSession()
      let validity = try await session.status(of: "INBOX").validity
      var delivered: [[UInt32]] = []
      await #expect {
        try await session.fetchHeaders(
          in: "INBOX", validity: validity, uids: .all,
          options: HeaderFetchOptions(order: order, batchSize: 4)
        ) { stream in
          for try await batch in stream { delivered.append(batch.map(\.uid)) }
        }
      } throws: { error in
        (error as? MailProviderError)?.kind == .transient
      }
      #expect(delivered == (order == .newestFirst ? [[10, 9, 8, 7]] : [[1, 2, 3, 4]]))
      #expect(!session.isUsable)
    }
  }

  /// A too-large header whose error cannot name the message (as when an IMAP server sends the
  /// ENVELOPE before the UID): the documented recipe, with batches of 1, still finds it and
  /// recovers every other message.
  @Test func aTooLargeHeaderWithoutItsUIDIsFoundByTheRecipe() async throws {
    for order in [HeaderFetchOptions.Order.ascending, .newestFirst] {
      let server = FakeMailServer()
      server.appendMessages(10, to: "INBOX")
      server.makeHeaderTooLarge(uid: 5, in: "INBOX", reportsUID: false)
      let provider = FakeMailProvider(server: server)
      var delivered: [UInt32] = []
      var tooLarge = MessageUIDSet()
      var reported: [UInt32?] = []
      var minimal: [UInt32] = []
      var batchSize = 4
      // Bounded, so that a recipe that does not end fails instead of hanging.
      for _ in 0..<5 {
        let session = try await provider.openSession()
        let validity = try await session.status(of: "INBOX").validity
        do {
          let remaining = MessageUIDSet.all.subtracting(MessageUIDSet(uids: delivered))
            .subtracting(tooLarge)
          try await session.fetchHeaders(
            in: "INBOX", validity: validity, uids: remaining,
            options: HeaderFetchOptions(order: order, batchSize: batchSize)
          ) { stream in
            for try await batch in stream { delivered += batch.map(\.uid) }
          }
          let headers = try await session.fetchHeaders(
            in: "INBOX", validity: validity, uids: tooLarge,
            options: HeaderFetchOptions(detail: .minimal)
          ) { try await $0.collect() }
          minimal = headers.joined().map(\.uid)
          break
        } catch let error as MailProviderError where error.kind == .messageTooLarge {
          #expect(error.sessionEnded && !session.isUsable)
          reported.append(error.uid)
          if let uid = error.uid {
            tooLarge.insert(uid)
            batchSize = 4
          } else {
            batchSize = 1
          }
        }
      }
      #expect(reported == [nil, 5], "\(order)")
      #expect(minimal == [5], "\(order)")
      #expect(delivered.sorted() == [1, 2, 3, 4, 6, 7, 8, 9, 10], "\(order)")
      #expect(Set(delivered).count == delivered.count, "\(order)")
    }
  }

  /// Like IMAP, leaving a change or body stream before its end ends the session; leaving a
  /// header fetch between batches does not, in either order.
  @Test func leavingAStreamEarlyEndsTheSessionLikeIMAP() async throws {
    let server = FakeMailServer()
    server.appendMessages(10, to: "INBOX")
    let uid = server.append(
      FakeMailServer.sampleHeader(11), body: Data(repeating: 0x41, count: 40_000), to: "INBOX")
    let provider = FakeMailProvider(server: server)

    func firstOnly<Element>(_ stream: ProviderStream<Element>) async throws {
      var iterator = stream.makeAsyncIterator()
      _ = try await iterator.next()
    }

    var session = try await provider.openSession()
    var status = try await session.status(of: "INBOX")
    try await session.fetchHeaders(
      in: "INBOX", validity: status.validity, uids: .all,
      options: HeaderFetchOptions(order: .newestFirst, batchSize: 2), firstOnly)
    #expect(session.isUsable)

    try await session.fetchHeaders(
      in: "INBOX", validity: status.validity, uids: .all,
      options: HeaderFetchOptions(order: .ascending, batchSize: 2), firstOnly)
    #expect(session.isUsable)

    server.setFlags([.seen], keywords: [], uid: 1, in: "INBOX")
    try await session.fetchChanges(
      in: "INBOX", since: SyncPoint(validity: status.validity, cursor: nil), known: [1...10],
      firstOnly)
    #expect(!session.isUsable)

    session = try await provider.openSession()
    status = try await session.status(of: "INBOX")
    try await session.fetchBody(in: "INBOX", validity: status.validity, uid: uid, firstOnly)
    #expect(!session.isUsable)

    // Read to the end, nothing ends.
    session = try await provider.openSession()
    _ = try await session.fetchBody(in: "INBOX", validity: status.validity, uid: uid) {
      try await $0.collect()
    }
    #expect(session.isUsable)
  }

  /// A cursor ahead of the server's (a server restored from a backup) cannot say what changed;
  /// the full comparison runs instead.
  @Test func aCursorAheadOfTheServerFallsBackToTheFullComparison() async throws {
    let server = FakeMailServer()
    server.appendMessages(5, to: "INBOX")
    let session = try await FakeMailProvider(server: server).openSession()
    let status = try await session.status(of: "INBOX")
    let ahead = ChangeCursor(modSequence: try #require(status.changeCursor?.modSequence) + 1000)
    server.remove([2...2], from: "INBOX")
    let changes = try await session.fetchChanges(
      in: "INBOX", since: SyncPoint(validity: status.validity, cursor: ahead), known: [1...5]
    ) { try await $0.collect() }
    #expect(changes.first == .removed([2...2]))
    let flagged = changes.compactMap { change -> UInt32? in
      if case .flags(let uid, _, _) = change { return uid }
      return nil
    }
    #expect(flagged == [1, 3, 4, 5])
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
