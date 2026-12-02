import MailModel
import MailProvider
import Testing

@testable import MailProviderIMAP

/// The IMAP provider against exact server behaviour, without a real server. No wall-clock
/// waits: scripts and tests hand over with signals.
@Suite(.hangTimeLimit)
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

  /// Another client expunged a message while a header batch was fetched, and the server
  /// refuses the fetch with `NO [EXPUNGEISSUED]` (RFC 2180, RFC 9051), as Dovecot does: a
  /// failure that may pass (the next pass lists the UIDs again), not a permanent one that would
  /// stop the mailbox. Nothing of the batch is delivered, and the session goes on.
  @Test func aFetchRefusedAfterAnotherClientExpungedIsTransient() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.openInbox(count: 3)
      try await connection.answerUIDListing(count: 3)
      let tag = try await connection.expect("UID FETCH 1:3 (UID FLAGS INTERNALDATE RFC822.SIZE)")
      try await connection.sendMinimal(1)
      try await connection.send(
        "\(tag) NO [EXPUNGEISSUED] Some of the requested messages no longer exist")
      _ = await connection.nextCommand()  // LOGOUT
    }
    let session = try await server.provider().openSession()
    var delivered: [[UInt32]] = []
    await #expect {
      try await session.fetchHeaders(
        in: "INBOX", validity: Self.validity, uids: .all,
        options: HeaderFetchOptions(order: .ascending, batchSize: 5, detail: .minimal)
      ) { stream in
        for try await batch in stream { delivered.append(batch.map(\.uid)) }
      }
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .transient && error?.sessionEnded == false
    }
    #expect(delivered == [])
    #expect(session.isUsable)
    await session.close()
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
        "EXAMINE \"INBOX\"", "UID FETCH 2991:* (UID)", "UID FETCH 2991:2995 \(items)",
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

  /// UID 2's ENVELOPE (over the 128 KiB limit: ``ScriptedConnection/oversizedEnvelope``) comes
  /// before its UID, as RFC 9051 allows, so the IMAP layer cannot say which message was too
  /// large. The documented recipe, run as the sync engine will run it, still finds it and
  /// recovers every other message.
  @Test func aTooLargeHeaderWithoutItsUIDIsFoundByTheRecipe() async throws {
    let script: @Sendable (ScriptedConnection) async throws -> Void = { connection in
      try await connection.signIn()
      try await connection.serveInbox(
        count: 3,
        full: { uid in
          ScriptedConnection.fullResponse(
            uid, envelopeFirst: true,
            envelope: uid == 2 ? ScriptedConnection.oversizedEnvelope : nil)
        })
    }
    let server = try await ScriptedIMAPServer.start(connections: [script, script, script])
    let recovery = try await Self.recover(
      try await server.provider(maximumResponseSize: 0), batchSize: 3)
    // The first error cannot name the message; in batches of one, the second does.
    #expect(recovery.reported == [nil, 2])
    #expect(recovery.delivered == [1, 3])
    #expect(recovery.minimal == [2])
    try await server.result()
  }

  /// What ``recover(_:order:batchSize:)`` saw.
  struct Recovery {
    var delivered: [UInt32] = []
    var reported: [UInt32?] = []
    var minimal: [UInt32] = []
  }

  /// Fetches every header of INBOX with the documented recovery recipe for too-large headers,
  /// as the sync engine will run it: a new session after every too-large error, which ends it.
  /// Bounded, so that a recipe that does not end fails instead of hanging.
  static func recover(
    _ provider: IMAPProvider, order: HeaderFetchOptions.Order = .ascending, batchSize: Int
  ) async throws -> Recovery {
    var recovery = Recovery()
    var tooLarge = MessageUIDSet()
    var size = batchSize
    for _ in 0..<5 {
      let session = try await provider.openSession()
      do {
        let remaining = MessageUIDSet.all.subtracting(MessageUIDSet(uids: recovery.delivered))
          .subtracting(tooLarge)
        try await session.fetchHeaders(
          in: "INBOX", validity: validity, uids: remaining,
          options: HeaderFetchOptions(order: order, batchSize: size)
        ) { stream in
          for try await batch in stream { recovery.delivered += batch.map(\.uid) }
        }
        let headers = try await session.fetchHeaders(
          in: "INBOX", validity: validity, uids: tooLarge,
          options: HeaderFetchOptions(detail: .minimal)
        ) { try await $0.collect() }
        recovery.minimal = headers.joined().map(\.uid)
        await session.close()
        return recovery
      } catch let error as MailProviderError where error.kind == .messageTooLarge {
        #expect(error.sessionEnded && !session.isUsable)
        recovery.reported.append(error.uid)
        if let uid = error.uid {
          tooLarge.insert(uid)
          size = batchSize
        } else {
          size = 1
        }
      }
    }
    Issue.record("the recovery did not end")
    return recovery
  }

  /// A sparse mailbox (odd UIDs only, so a batch of 300 has 300 ranges) whose UID 5 is too
  /// large. Once UID 5 is excluded, no batch command may cover it, though the batch around it
  /// has more ranges than one command takes: otherwise UID 5 fails again outside its batch, the
  /// error cannot name it, and the rest is fetched one message per command.
  @Test func anExcludedTooLargeMessageIsNotFetchedAgain() async throws {
    let log = CommandLog()
    let odd = Array(stride(from: 1, through: 999, by: 2))
    let script: @Sendable (ScriptedConnection) async throws -> Void = { connection in
      try await connection.signIn()
      try await connection.serveInbox(
        uids: odd,
        full: { uid in
          ScriptedConnection.fullResponse(
            uid, envelope: uid == 5 ? ScriptedConnection.oversizedEnvelope : nil)
        },
        log: log)
    }
    let server = try await ScriptedIMAPServer.start(connections: [script, script])
    let recovery = try await Self.recover(
      try await server.provider(maximumResponseSize: 0), batchSize: 300)
    #expect(recovery.reported == [5])
    #expect(recovery.delivered == odd.filter { $0 != 5 }.map(UInt32.init))
    #expect(recovery.minimal == [5])
    let fullFetches = log.all.filter { $0.hasSuffix(ScriptedConnection.fullItems) }
    // The first batch (fails), then the two batches of the rest.
    #expect(fullFetches.count == 3, "\(fullFetches.count) full header fetches")
    #expect(fullFetches.last == "UID FETCH 603:999 \(ScriptedConnection.fullItems)")
    try await server.result()
  }

  /// A server with ESEARCH and 12,001 messages (every tenth UID missing): the one-line ESEARCH
  /// answer for every UID could be 132,523 bytes at its worst case (11 bytes per UID and 512
  /// for the rest of the line), over the 128 KiB limit. The listing is split into ESEARCH
  /// commands over UID pieces whose answers fit, and listing and fetching work.
  @Test func aMailboxTooLargeForAOneLineListingStillSyncs() async throws {
    let log = CommandLog()
    let existing = (1...13_334).filter { $0 % 10 != 0 }
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: "IMAP4rev1 ESEARCH")
      try await connection.serveInbox(uids: existing, log: log)
    }
    let session = try await server.provider(maximumResponseSize: 0).openSession()
    let all = try await session.messageUIDs(in: "INBOX", validity: Self.validity)
    #expect(all == MessageUIDSet(uids: existing.map(UInt32.init)))
    let first = try await session.fetchHeaders(
      in: "INBOX", validity: Self.validity, uids: .all,
      options: HeaderFetchOptions(order: .newestFirst, batchSize: 500, detail: .minimal)
    ) { stream in
      var iterator = stream.makeAsyncIterator()
      return try await iterator.next()?.map(\.uid)
    }
    let newest = existing.suffix(500).map(UInt32.init)
    #expect(first == newest.reversed())
    // New mail: twenty UIDs fit one line.
    let above = try await session.fetchHeaders(
      in: "INBOX", validity: Self.validity, uids: [13_315...13_334],
      options: HeaderFetchOptions(detail: .minimal)
    ) { try await $0.collect() }
    #expect(Self.uids(above) == [existing.suffix(18).reversed().map(UInt32.init)])
    #expect(session.isUsable)
    await session.close()
    try await server.result()
    let items = ScriptedConnection.minimalItems
    // Pieces of at most (131,072 - 512) / 11 = 11,869 UIDs below UIDNEXT 13335.
    let listing = ["1:11869", "11870:*"].map { "UID SEARCH RETURN (ALL) UID \($0)" }
    let open = "EXAMINE \"INBOX\""
    let uids: [String] = [open] + listing
    let headers: [String] = [open] + listing + ["UID FETCH \(newest[0]):13334 \(items)"]
    let newMail: [String] = [
      open, "UID SEARCH RETURN (ALL) UID 13315:13334", "UID FETCH 13315:13334 \(items)",
    ]
    #expect(log.all == uids + headers + newMail + ["LOGOUT"])
  }

  /// Safety net: a server that answers a listing with more than the limit (an ESEARCH answer
  /// for a mailbox of 3 messages, here with a correlator literal over the 128 KiB limit) fails
  /// the listing as `permanent`, never as `messageTooLarge`, whatever the batch size: the
  /// recovery recipe must not loop on it. The same for every call that lists UIDs. (A UID list
  /// over the limit takes the same path, the IMAP layer's `responseTooLarge` naming no message,
  /// but costs a debug build about 0.7 s of CPU per listing to parse up to the limit.)
  @Test func aListingTooLargeIsPermanentNotATooLargeMessage() async throws {
    let script: @Sendable (ScriptedConnection) async throws -> Void = { connection in
      try await connection.signIn(capabilities: "IMAP4rev1 ESEARCH")
      try await connection.answerExamine(count: 3)
      let tag = try await connection.expect("UID SEARCH RETURN (ALL) ")
      // The client closes the connection while this arrives.
      try? await connection.send(
        "* ESEARCH (TAG \(ScriptedConnection.oversizedLiteral)) UID ALL 1:3", "\(tag) OK done")
    }
    let server = try await ScriptedIMAPServer.start(connections: [script, script, script])
    let provider = try await server.provider(maximumResponseSize: 0)
    func isPermanent(_ error: any Error) -> Bool {
      let error = error as? MailProviderError
      return error?.kind == .permanent && error?.sessionEnded == true && error?.uid == nil
        && error?.detail.contains("list of UIDs exceeds the response size limit") == true
    }
    let headers = try await provider.openSession()
    await #expect {
      try await headers.fetchHeaders(
        in: "INBOX", validity: Self.validity, uids: .all,
        options: HeaderFetchOptions(batchSize: 1)
      ) { _ in }
    } throws: { isPermanent($0) }
    let uids = try await provider.openSession()
    await #expect {
      try await uids.messageUIDs(in: "INBOX", validity: Self.validity)
    } throws: { isPermanent($0) }
    let changes = try await provider.openSession()
    await #expect {
      try await changes.fetchChanges(
        in: "INBOX", since: SyncPoint(validity: Self.validity, cursor: nil), known: [1...3]
      ) { _ in }
    } throws: { isPermanent($0) }
    try await server.result()
  }

  /// A dense mailbox of 1,000 messages, resumed after its newest batch was delivered: the
  /// listing asks for UIDs only (never for headers, which are fetched once, by the batches),
  /// and only among the requested ones: one small response per message without ESEARCH, one
  /// line with it.
  @Test func aResumedFetchListsUIDsOnly() async throws {
    let log = CommandLog()
    let dense = Array(1...1_000)
    let plain: @Sendable (ScriptedConnection) async throws -> Void = { connection in
      try await connection.signIn()
      try await connection.serveInbox(uids: dense, log: log)
    }
    let esearch: @Sendable (ScriptedConnection) async throws -> Void = { connection in
      try await connection.signIn(capabilities: "IMAP4rev1 ESEARCH")
      try await connection.serveInbox(uids: dense, log: log)
    }
    let server = try await ScriptedIMAPServer.start(connections: [plain, esearch])
    let provider = try await server.provider()
    let remaining = MessageUIDSet.all.subtracting([901...1_000])
    for _ in 0..<2 {
      let session = try await provider.openSession()
      let first = try await session.fetchHeaders(
        in: "INBOX", validity: Self.validity, uids: remaining,
        options: HeaderFetchOptions(order: .newestFirst, batchSize: 100, detail: .minimal)
      ) { stream in
        var iterator = stream.makeAsyncIterator()
        return try await iterator.next()?.map(\.uid)
      }
      #expect(first == Array((801...900).reversed()))
      await session.close()
    }
    try await server.result()
    let batch = "UID FETCH 801:900 \(ScriptedConnection.minimalItems)"
    #expect(
      log.all == [
        "EXAMINE \"INBOX\"", "UID FETCH 1:900,1001:* (UID)", batch, "LOGOUT",
        "EXAMINE \"INBOX\"", "UID SEARCH RETURN (ALL) UID 1:900,1001:*", batch, "LOGOUT",
      ])
  }

  /// Whether `error` is a too-large response reported as `permanent` (never `messageTooLarge`,
  /// whose recovery recipe would loop on it), ending the session and naming `operation`.
  static func isPermanentTooLarge(_ error: any Error, during operation: String) -> Bool {
    let error = error as? MailProviderError
    return error?.kind == .permanent && error?.sessionEnded == true && error?.uid == nil
      && error?.detail.hasSuffix("while \(operation)") == true
  }

  /// A response too large while opening a mailbox for its status (a FLAGS line listing
  /// ``ScriptedConnection/oversizedFlags``) is not about a message's header: `permanent`.
  @Test func aTooLargeStatusResponseIsPermanent() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn()
      let tag = try await connection.expect("EXAMINE \"INBOX\"")
      // The client closes the connection while this arrives.
      try? await connection.send(
        "* FLAGS (\(ScriptedConnection.oversizedFlags))", "* 3 EXISTS",
        "* OK [UIDVALIDITY 42] UIDs valid",
        "\(tag) OK [READ-ONLY] done")
    }
    let session = try await server.provider(maximumResponseSize: 0).openSession()
    await #expect {
      try await session.status(of: "INBOX")
    } throws: { Self.isPermanentTooLarge($0, during: "fetching the status of INBOX") }
    #expect(!session.isUsable)
    try await server.result()
  }

  /// A response too large in a change stream (a message's FLAGS listing
  /// ``ScriptedConnection/oversizedFlags``, in the fallback that reads the flags of every known
  /// message) is not about a message's header: `permanent`.
  @Test func aTooLargeResponseInAChangeStreamIsPermanent() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.openInbox(count: 3)
      let listing = try await connection.expect("UID FETCH 1:3 (UID)")
      try await connection.send(
        "* 1 FETCH (UID 1)", "* 2 FETCH (UID 2)", "* 3 FETCH (UID 3)", "\(listing) OK done")
      let tag = try await connection.expect("UID FETCH 1:3 \(ScriptedConnection.minimalItems)")
      try? await connection.send(
        ScriptedConnection.minimalResponse(1, flags: ScriptedConnection.oversizedFlags),
        "\(tag) OK done")
    }
    let session = try await server.provider(maximumResponseSize: 0).openSession()
    var received: [MessageChange] = []
    await #expect {
      try await session.fetchChanges(
        in: "INBOX", since: SyncPoint(validity: Self.validity, cursor: nil), known: [1...3]
      ) { stream in
        for try await change in stream { received.append(change) }
      }
    } throws: { Self.isPermanentTooLarge($0, during: "fetching changes in INBOX") }
    #expect(received == [])
    #expect(!session.isUsable)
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
