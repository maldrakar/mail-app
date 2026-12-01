import MailModel
import MailProvider
import Testing

@testable import MailProviderIMAP

/// The IMAP provider against exact server behaviour, without a real server. No wall-clock
/// waits: scripts and tests hand over with signals.
@Suite(.timeLimit(.minutes(1)))
struct ScriptedSessionTests {
  /// Drops the connection after two of the five messages of a newest-first batch arrived. The
  /// server answers a batch in ascending order, so those two are the batch's oldest: delivering
  /// them would leave UIDs 3 to 5 behind a resume point below them.
  @Test func aNewestFirstBatchCutOffHalfwayDeliversNothing() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.openInbox(count: 5)
      try await connection.answerUIDListing(count: 5)
      try await connection.expect("UID FETCH 1:5 (UID FLAGS INTERNALDATE RFC822.SIZE)")
      try await connection.sendMinimal(1)
      try await connection.sendMinimal(2)
      // Returning closes the connection.
    }
    let session = try await server.provider().openSession()
    var delivered: [[UInt32]] = []
    await #expect {
      try await session.fetchHeaders(
        in: "INBOX", validity: MailboxValidity(uidValidity: 42), uids: .all,
        options: HeaderFetchOptions(order: .newestFirst, batchSize: 5, detail: .minimal)
      ) { stream in
        for try await batch in stream { delivered.append(batch.map(\.uid)) }
      }
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .transient && error?.sessionEnded == true
    }
    #expect(delivered == [])
    #expect(!session.isUsable)
    try await server.result()
  }

  /// The same cut-off in an ascending fetch: the whole batches before it are delivered, the
  /// partial one is not.
  @Test func anAscendingBatchCutOffHalfwayDeliversOnlyWholeBatches() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.openInbox(count: 5)
      try await connection.answerUIDListing(count: 5)
      let first = try await connection.expect("UID FETCH 1:2 (UID FLAGS INTERNALDATE RFC822.SIZE)")
      try await connection.sendMinimal(1)
      try await connection.sendMinimal(2)
      try await connection.send("\(first) OK done")
      try await connection.expect("UID FETCH 3:4 (UID FLAGS INTERNALDATE RFC822.SIZE)")
      try await connection.sendMinimal(3)
    }
    let session = try await server.provider().openSession()
    var delivered: [[UInt32]] = []
    await #expect {
      try await session.fetchHeaders(
        in: "INBOX", validity: MailboxValidity(uidValidity: 42), uids: .all,
        options: HeaderFetchOptions(order: .ascending, batchSize: 2, detail: .minimal)
      ) { stream in
        for try await batch in stream { delivered.append(batch.map(\.uid)) }
      }
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .transient && error?.sessionEnded == true
    }
    #expect(delivered == [[1, 2]])
    #expect(!session.isUsable)
    try await server.result()
  }

  static let validity = MailboxValidity(uidValidity: 42)

  static func uids(_ batches: [[MessageHeader]]) -> [[UInt32]] {
    batches.map { $0.map(\.uid) }
  }

  /// IMAP does not promise FETCH responses in UID order. A server that answers every UID FETCH
  /// with UIDs 1, 3, 2, 4, whatever was asked (so also with UIDs outside the request), still
  /// gets whole, sorted batches in both orders, and no error.
  @Test func batchesAreSortedWhateverOrderTheServerAnswersIn() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn()
      try await connection.serveInbox(count: 4, answer: { _ in [1, 3, 2, 4] })
    }
    let session = try await server.provider().openSession()
    let expected: [(HeaderFetchOptions.Order, [[UInt32]])] = [
      (.ascending, [[1, 2], [3, 4]]),
      (.newestFirst, [[4, 3], [2, 1]]),
    ]
    for (order, batches) in expected {
      let received = try await session.fetchHeaders(
        in: "INBOX", validity: Self.validity, uids: .all,
        options: HeaderFetchOptions(order: order, batchSize: 2, detail: .minimal)
      ) { try await $0.collect() }
      #expect(Self.uids(received) == batches, "\(order)")
    }
    #expect(session.isUsable)
    await session.close()
    try await server.result()
  }

  /// A server that sends one message's FETCH response twice (and, to every batch, the responses
  /// of the other batches too): each message is delivered once per call, with the later
  /// response's data.
  @Test func aMessageSentTwiceIsDeliveredOnce() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn()
      try await connection.serveInbox(count: 3, answer: { _ in [1, 2, 2, 3] })
    }
    let session = try await server.provider().openSession()
    let expected: [(HeaderFetchOptions.Order, Int, [[UInt32]])] = [
      (.ascending, 3, [[1, 2, 3]]),
      (.ascending, 2, [[1, 2], [3]]),
      (.newestFirst, 3, [[3, 2, 1]]),
      (.newestFirst, 2, [[3, 2], [1]]),
    ]
    for (order, batchSize, batches) in expected {
      let received = try await session.fetchHeaders(
        in: "INBOX", validity: Self.validity, uids: .all,
        options: HeaderFetchOptions(order: order, batchSize: batchSize, detail: .minimal)
      ) { try await $0.collect() }
      #expect(Self.uids(received) == batches, "\(order) \(batchSize)")
      // The second copy of UID 2 carries \Seen, the first none.
      let flags = received.joined().filter { $0.uid == 2 }.map(\.flags)
      #expect(flags == [[.seen]], "\(order) \(batchSize)")
    }
    #expect(session.isUsable)
    await session.close()
    try await server.result()
  }

  /// New mail in a mailbox of thousands: fetching the UIDs above the highest known lists only
  /// those UIDs, never the whole mailbox (`UID FETCH 1:* (UID)`), and leaving an ascending fetch
  /// after its first batch keeps the session usable.
  @Test func newMailAboveAKnownUIDListsOnlyThoseUIDs() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn()
      let commands = try await connection.serveInbox(count: 3_000)
      let items = ScriptedConnection.minimalItems
      let fetch = [
        "EXAMINE \"INBOX\"", "UID FETCH 2991:* \(items)", "UID FETCH 2991:2995 \(items)",
      ]
      let expected =
        fetch + ["UID FETCH 2996:3000 \(items)"] + fetch + ["EXAMINE \"INBOX\"", "LOGOUT"]
      guard commands == expected else {
        throw ScriptFailure(description: "unexpected commands: \(commands)")
      }
    }
    let session = try await server.provider().openSession()
    let above: MessageUIDSet = [2_991...UInt32.max]
    let options = HeaderFetchOptions(order: .ascending, batchSize: 5, detail: .minimal)
    let batches = try await session.fetchHeaders(
      in: "INBOX", validity: Self.validity, uids: above, options: options
    ) { try await $0.collect() }
    #expect(Self.uids(batches) == [Array(2_991...2_995), Array(2_996...3_000)])
    let first = try await session.fetchHeaders(
      in: "INBOX", validity: Self.validity, uids: above, options: options
    ) { stream in
      var iterator = stream.makeAsyncIterator()
      return try await iterator.next()?.map(\.uid)
    }
    #expect(first == Array(2_991...2_995))
    #expect(session.isUsable)
    #expect(try await session.status(of: "INBOX").messageCount == 3_000)
    await session.close()
    try await server.result()
  }

  /// UID 2's ENVELOPE (about 270 KB, over the 128 KiB limit) comes before its UID, as RFC 9051
  /// allows, so the IMAP layer cannot say which message was too large. The documented recipe,
  /// run as the sync engine will run it, still finds it and recovers every other message.
  @Test func aTooLargeHeaderWithoutItsUIDIsFoundByTheRecipe() async throws {
    let script: @Sendable (ScriptedConnection) async throws -> Void = { connection in
      try await connection.signIn()
      try await connection.serveInbox(
        count: 3,
        full: { uid in
          ScriptedConnection.fullResponse(
            uid, recipients: uid == 2 ? 6_000 : 1, envelopeFirst: true)
        })
    }
    let server = try await ScriptedIMAPServer.start(connections: [script, script, script])
    let provider = try await server.provider(maximumResponseSize: 0)
    let requested = MessageUIDSet.all
    var delivered: [UInt32] = []
    var tooLarge = MessageUIDSet()
    var reported: [UInt32?] = []
    var minimal: [UInt32] = []
    var batchSize = 3
    // Bounded, so that a recipe that does not end fails instead of hanging.
    for _ in 0..<5 {
      let session = try await provider.openSession()
      do {
        let remaining = requested.subtracting(MessageUIDSet(uids: delivered))
          .subtracting(tooLarge)
        try await session.fetchHeaders(
          in: "INBOX", validity: Self.validity, uids: remaining,
          options: HeaderFetchOptions(order: .ascending, batchSize: batchSize)
        ) { stream in
          for try await batch in stream { delivered += batch.map(\.uid) }
        }
        let headers = try await session.fetchHeaders(
          in: "INBOX", validity: Self.validity, uids: tooLarge,
          options: HeaderFetchOptions(detail: .minimal)
        ) { try await $0.collect() }
        minimal = headers.joined().map(\.uid)
        await session.close()
        break
      } catch let error as MailProviderError where error.kind == .messageTooLarge {
        #expect(error.sessionEnded && !session.isUsable)
        reported.append(error.uid)
        if let uid = error.uid {
          tooLarge.insert(uid)
          batchSize = 3
        } else {
          batchSize = 1
        }
      }
    }
    // The first error cannot name the message; in batches of one, the second does.
    #expect(reported == [nil, 2])
    #expect(delivered == [1, 3])
    #expect(minimal == [2])
    try await server.result()
  }

  /// `close()` while an operation runs: LOGOUT is in flight when the operation sends its next
  /// command, which the IMAP layer refuses as "another command is running". That is a
  /// consequence of the close, so the operation must report the session-ended error, not a
  /// caller bug.
  @Test func anOperationRacingCloseReportsTheEndedSession() async throws {
    let logoutArrived = Signal()
    let release = Signal()
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.openInbox(count: 2)
      try await connection.answerUIDListing(count: 2)
      let fetch = try await connection.expect("UID FETCH 2 (UID FLAGS INTERNALDATE RFC822.SIZE)")
      try await connection.sendMinimal(2)
      try await connection.send("\(fetch) OK done")
      let logout = try await connection.expect("LOGOUT")
      logoutArrived.fire()
      await release.wait()
      try await connection.send("* BYE logging out", "\(logout) OK done")
    }
    let session = try await server.provider().openSession()
    try await session.fetchHeaders(
      in: "INBOX", validity: MailboxValidity(uidValidity: 42), uids: .all,
      options: HeaderFetchOptions(order: .newestFirst, batchSize: 1, detail: .minimal)
    ) { stream in
      var iterator = stream.makeAsyncIterator()
      let first = try await iterator.next()
      #expect(first?.map(\.uid) == [2])
      let closing = Task { await session.close() }
      await logoutArrived.wait()
      await #expect {
        try await iterator.next()
      } throws: { error in
        let error = error as? MailProviderError
        return error?.kind == .transient && error?.sessionEnded == true
      }
      release.fire()
      await closing.value
    }
    #expect(!session.isUsable)
    try await server.result()
  }

  /// A server that refuses LOGIN because its authentication backend is down must not make the
  /// app ask the user for a new password.
  @Test func aSignInRefusedAsUnavailableIsTransient() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.send("* OK [CAPABILITY IMAP4rev1] scripted server ready")
      let login = try await connection.expect("LOGIN \"alice\" \"secret\"")
      try await connection.send("\(login) NO [UNAVAILABLE] Temporary authentication failure")
      try await connection.expect("LOGOUT")
    }
    await #expect {
      try await server.provider().openSession()
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .transient && error?.sessionEnded == true
        && error?.detail.contains("secret") == false
    }
  }
}
