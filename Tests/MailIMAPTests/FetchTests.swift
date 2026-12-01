import Foundation
import MailModel
import NIOCore
import Testing

@testable import MailIMAP

/// An ENVELOPE with `count` To recipients (about 45 bytes each).
func envelope(subject: String = "\"Hi\"", recipients count: Int) -> String {
  let to = (0..<count).map { "(\"Recipient \($0)\" NIL \"r\($0)\" \"example.test\")" }.joined()
  return
    "(\"Thu, 28 May 2026 12:00:00 +0000\" \(subject) ((NIL NIL \"a\" \"x.test\")) NIL NIL (\(to)) NIL NIL NIL \"<m@x>\")"
}

/// A complete FETCH response for the header fetch.
func headerResponse(sequence: Int, uid: Int, envelope: String, extra: String = "") -> String {
  "* \(sequence) FETCH (UID \(uid) FLAGS (\\Seen) INTERNALDATE \"28-May-2026 12:00:00 +0000\" "
    + "RFC822.SIZE 100 ENVELOPE \(envelope) "
    + headerTail + "\(extra))\r\n"
}

/// BODYSTRUCTURE and the References section, as a server sends them for the header fetch.
let headerTail =
  "BODYSTRUCTURE (\"TEXT\" \"PLAIN\" NIL NIL NIL \"7BIT\" 1 1 NIL NIL NIL NIL) "
  + "BODY[HEADER.FIELDS (REFERENCES)] {2}\r\n\r\n"

@Suite(.timeLimit(.minutes(1))) struct HeaderFetchTests {
  @Test func headersAreMappedIncludingNILGroupsLiteralsAndStructure() async throws {
    let first =
      "* 1 FETCH (UID 7 FLAGS (\\Seen $Forwarded \\Recent \\Flagged) "
      + "INTERNALDATE \"28-May-2026 12:00:00 +0300\" RFC822.SIZE 1234 "
      + "ENVELOPE (\"Thu, 28 May 2026 12:00:00 +0300\" \"=?utf-8?B?0J/RgNC40LLQtdGC?= world\" "
      + "((\"=?koi8-r?B?79Teo9Q=?=\" NIL \"ivan\" \"example.ru\")) "
      + "NIL ((\"Ivan\" NIL \"ivan\" \"example.ru\")) "
      + "((NIL NIL \"team\" NIL)(NIL NIL \"a\" \"x.test\")(\"B\" NIL \"b\" \"x.test\")(NIL NIL NIL NIL)"
      + "(\"Carol\" NIL \"carol\" \"x.test\")) "
      + "NIL NIL \"<parent@x>\" \"<msg@x>\") "
      + "BODYSTRUCTURE ((\"TEXT\" \"PLAIN\" (\"CHARSET\" \"utf-8\") NIL NIL \"7BIT\" 12 1 NIL NIL NIL NIL)"
      + "(\"APPLICATION\" \"PDF\" (\"NAME\" \"a.pdf\") NIL NIL \"BASE64\" 100 NIL "
      + "(\"ATTACHMENT\" (\"FILENAME\" \"a.pdf\")) NIL NIL) \"MIXED\" (\"BOUNDARY\" \"b\") NIL NIL NIL) "
      + "BODY[HEADER.FIELDS (REFERENCES)] "
      + literal("References: <root@x>\r\n <parent@x>\r\n\r\n") + ")\r\n"
    let unsolicited = "* 2 FETCH (UID 8 FLAGS (\\Seen))\r\n"
    let second =
      "* 3 FETCH (UID 9 FLAGS () INTERNALDATE \"01-Jan-2026 00:00:00 +0000\" RFC822.SIZE 5 "
      + "ENVELOPE (NIL " + literal("Тема \"с кавычками\"") + " NIL NIL NIL NIL NIL NIL NIL NIL) "
      + "BODYSTRUCTURE (\"TEXT\" \"PLAIN\" NIL NIL NIL \"7BIT\" 5 1 NIL NIL NIL NIL) "
      + "BODY[HEADER.FIELDS (REFERENCES)] {2}\r\n\r\n)\r\n"
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect(
        "UID FETCH 1:* (UID FLAGS INTERNALDATE RFC822.SIZE ENVELOPE BODYSTRUCTURE BODY.PEEK[HEADER.FIELDS (\"References\")])"
      )
      try await session.send(first + unsolicited + second + "\(tag) OK Fetch completed\r\n")
      try await session.drain()
    }
    let connection = try await openInbox(server)
    let headers = try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
      var all: [FetchedHeader] = []
      for try await header in stream { all.append(header) }
      return all
    }
    #expect(headers.map(\.header.uid) == [7, 9])
    let header = headers[0].header
    #expect(header.subject == "Привет world")
    #expect(header.from == [EmailAddress(name: "Отчёт", address: "ivan@example.ru")])
    #expect(header.replyTo == [EmailAddress(name: "Ivan", address: "ivan@example.ru")])
    #expect(header.to.map(\.address) == ["a@x.test", "b@x.test", "carol@x.test"])
    #expect(header.to[1].name == "B")
    #expect(header.cc.isEmpty)
    #expect(header.inReplyTo == "<parent@x>")
    #expect(header.messageIDHeader == "<msg@x>")
    #expect(header.references == ["<root@x>", "<parent@x>"])
    #expect(header.flags == [.seen, .flagged])
    #expect(header.keywords == ["$Forwarded"])
    #expect(header.size == 1234)
    #expect(header.receivedDate == Date(timeIntervalSince1970: 1_779_958_800))
    #expect(header.sentDate == header.receivedDate)
    let structure = try #require(header.bodyStructure.flatMap { MIMEStructure(encoded: $0) })
    #expect(structure.root.type == "multipart" && structure.root.subtype == "mixed")
    #expect(structure.root.parameters == [.init(name: "boundary", value: "b")])
    #expect(structure.root.parts?.count == 2)
    #expect(structure.root.parts?[0].parameters == [.init(name: "charset", value: "utf-8")])
    #expect(structure.root.parts?[1].disposition == "attachment")
    #expect(
      structure.root.parts?[1].dispositionParameters == [.init(name: "filename", value: "a.pdf")])
    #expect(structure.root.parts?[1].encoding == "base64")

    let bare = headers[1].header
    #expect(bare.subject == "Тема \"с кавычками\"")
    #expect(bare.from.isEmpty && bare.messageIDHeader == nil && bare.sentDate == nil)
    #expect(bare.references.isEmpty)
    #expect(bare.flags.isEmpty)
    await connection.close()
    try await server.result()
  }

  @Test func longEnvelopeLinesFitTheDefaultLimit() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 1:5 ", prefix: true)
      // 400 recipients is about 18 KB; 5,000 is over 220 KB, both within the 1 MiB default.
      try await session.send(
        headerResponse(sequence: 1, uid: 1, envelope: envelope(recipients: 400))
          + headerResponse(sequence: 2, uid: 2, envelope: envelope(recipients: 5_000))
          + "\(tag) OK done\r\n")
      try await session.drain()
    }
    let connection = try await openInbox(server)
    let counts = try await connection.fetchHeaders(uids: [1...5]) { stream in
      var counts: [Int] = []
      for try await header in stream { counts.append(header.header.to.count) }
      return counts
    }
    #expect(counts == [400, 5_000])
    await connection.close()
    try await server.result()
  }

  @Test func anOversizedResponseThrowsAfterTheMessagesBeforeIt() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 1:9 ", prefix: true)
      // The client closes the connection in the middle of this.
      try? await session.send(
        headerResponse(sequence: 1, uid: 1, envelope: envelope(recipients: 3))
          + headerResponse(sequence: 2, uid: 2, envelope: envelope(recipients: 6_000))
          + headerResponse(sequence: 3, uid: 3, envelope: envelope(recipients: 3))
          + "\(tag) OK done\r\n")
      try? await session.drain()
    }
    // 128 KiB, the smallest limit; the second message's envelope is about 280 KB (the codec
    // checks the limit after each network read, so it lets through up to one read more).
    let connection = try await openInbox(server, maximumResponseSize: 0)
    var received: [UInt32] = []
    await #expect(throws: IMAPError.responseTooLarge(limit: 131_072, uid: 2)) {
      try await connection.fetchHeaders(uids: [1...9]) { stream in
        for try await header in stream { received.append(header.header.uid) }
      }
    }
    #expect(received == [1])
    await #expect(throws: IMAPError.self) { try await connection.examine("INBOX") }
    try await server.result()
  }

  @Test func anOversizedLiteralInsideAnEnvelopeIsAlsoTooLarge() async throws {
    let subject = literal(String(repeating: "x", count: 200_000))
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 4 ", prefix: true)
      try? await session.send(
        headerResponse(sequence: 1, uid: 4, envelope: envelope(subject: subject, recipients: 1))
          + "\(tag) OK done\r\n")
      try? await session.drain()
    }
    let connection = try await openInbox(server, maximumResponseSize: 0)
    await #expect(throws: IMAPError.responseTooLarge(limit: 131_072, uid: 4)) {
      try await connection.fetchHeaders(uids: [4...4]) { stream in
        for try await _ in stream {}
      }
    }
    try await server.result()
  }

  @Test func minimalItemsFetchNoEnvelope() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 2 (UID FLAGS INTERNALDATE RFC822.SIZE)")
      try await session.send(
        lines:
          "* 1 FETCH (UID 2 FLAGS (\\Draft) INTERNALDATE \"28-May-2026 12:00:00 +0000\" RFC822.SIZE 9)",
        "\(tag) OK done")
      try await session.drain()
    }
    let connection = try await openInbox(server)
    let headers = try await connection.fetchHeaders(uids: [2...2], items: .minimal) { stream in
      var all: [MessageHeader] = []
      for try await header in stream { all.append(header.header) }
      return all
    }
    #expect(headers.count == 1)
    #expect(headers.first?.flags == [.draft])
    #expect(headers.first?.subject == nil)
    await connection.close()
    try await server.result()
  }

  @Test func aConnectionCutMidFetchThrowsInsteadOfEnding() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      _ = try await session.expect("UID FETCH 1:* ", prefix: true)
      try await session.send(
        headerResponse(sequence: 1, uid: 1, envelope: envelope(recipients: 1))
          + headerResponse(sequence: 2, uid: 2, envelope: envelope(recipients: 1))
          + "* 3 FETCH (UID 3 FLAGS (\\Seen) INTERNALDATE")
      // The script ends here: the connection closes in the middle of the third response.
    }
    let connection = try await openInbox(server)
    var received: [UInt32] = []
    await #expect(throws: IMAPError.connectionClosed(nil)) {
      try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
        for try await header in stream { received.append(header.header.uid) }
      }
    }
    #expect(received == [1, 2])
    await #expect(throws: IMAPError.self) { try await connection.examine("INBOX") }
    try await server.result()
  }

  @Test func aCutBetweenResponsesAlsoThrows() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      _ = try await session.expect("UID FETCH 1:* ", prefix: true)
      try await session.send(headerResponse(sequence: 1, uid: 1, envelope: envelope(recipients: 1)))
      try await session.send(lines: "* BYE shutting down")
    }
    let connection = try await openInbox(server)
    var received = 0
    await #expect(throws: IMAPError.connectionClosed("shutting down")) {
      try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
        for try await _ in stream { received += 1 }
      }
    }
    #expect(received == 1)
    try await server.result()
  }

  @Test func aNOAnswerEndsTheStreamWithAnErrorAndKeepsTheConnection() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 1:* ", prefix: true)
      try await session.send(
        headerResponse(sequence: 1, uid: 1, envelope: envelope(recipients: 1))
          + "\(tag) NO Some messages could not be FETCHed\r\n")
      try await session.acceptExamine()
      try await session.drain()
    }
    let connection = try await openInbox(server)
    var received = 0
    await #expect(throws: IMAPError.self) {
      try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
        for try await _ in stream { received += 1 }
      }
    }
    #expect(received == 1)
    _ = try await connection.examine("INBOX")
    await connection.close()
    try await server.result()
  }

  @Test func aSecondCommandDuringAStreamIsRefused() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 1 ", prefix: true)
      try await session.send(
        headerResponse(sequence: 1, uid: 1, envelope: envelope(recipients: 1))
          + "\(tag) OK done\r\n")
      try await session.acceptExamine()
      try await session.drain()
    }
    let connection = try await openInbox(server)
    try await connection.fetchHeaders(uids: [1...1]) { stream in
      await #expect(throws: IMAPError.commandInProgress) { try await connection.examine("INBOX") }
      for try await _ in stream {}
    }
    _ = try await connection.examine("INBOX")
    await connection.close()
    try await server.result()
  }

  @Test func leavingAStreamEarlyClosesTheConnection() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      _ = try await session.expect("UID FETCH 1:* ", prefix: true)
      // The client closes the connection in the middle of this.
      for uid in 1...50 {
        let response = headerResponse(sequence: uid, uid: uid, envelope: envelope(recipients: 1))
        try? await session.send(response)
      }
      try await session.drain()
    }
    let connection = try await openInbox(server)
    let first = try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
      for try await header in stream { return header.header.uid }
      return 0
    }
    #expect(first == 1)
    await #expect(
      throws: IMAPError.connectionUnavailable(reason: "a streamed result was left before its end")
    ) { try await connection.examine("INBOX") }
    try await server.result()
  }
}

@Suite(.timeLimit(.minutes(1))) struct TimeoutAndCancellationTests {
  /// The inactivity timeout runs on a hand-advanced clock: it fires exactly when the test moves
  /// the clock past it, never because the machine was slow.
  @Test func aSilentServerTimesOutDuringACommand() async throws {
    let secondSent = Gate()
    let sendSecond = Gate()
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      _ = try await session.expect("UID FETCH 1:* ", prefix: true)
      try await session.send(headerResponse(sequence: 1, uid: 1, envelope: envelope(recipients: 1)))
      await sendSecond.wait()
      try await session.send(headerResponse(sequence: 2, uid: 2, envelope: envelope(recipients: 1)))
      secondSent.open()
      try await session.drain()  // and never answer
    }
    let clock = ManualClock()
    let connection = try await openInbox(server, clock: clock, inactivity: .seconds(30))
    var received: [UInt32] = []
    await #expect(throws: IMAPError.inactivityTimeout) {
      try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
        var iterator = stream.makeAsyncIterator()
        received.append(try #require(try await iterator.next()).header.uid)
        // Not yet: 29 of 30 seconds of silence.
        clock.advance(by: .seconds(29))
        await connection.checkTimeout()
        sendSecond.open()
        await secondSent.wait()
        // The second message arrives, so the connection is alive; the silence starts again.
        received.append(try #require(try await iterator.next()).header.uid)
        clock.advance(by: .seconds(29))
        await connection.checkTimeout()
        clock.advance(by: .seconds(2))
        await connection.checkTimeout()
        _ = try await iterator.next()
        Issue.record("the stream went on after the timeout")
      }
    }
    #expect(received == [1, 2])
    await #expect(
      throws: IMAPError.connectionUnavailable(reason: "the server did not answer in time")
    ) {
      try await connection.examine("INBOX")
    }
    try await server.result()
  }

  @Test func anIdleConnectionDoesNotTimeOut() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      try await session.acceptExamine()
      try await session.drain()
    }
    let clock = ManualClock()
    let connection = try await openInbox(server, clock: clock, inactivity: .seconds(30))
    clock.advance(by: .seconds(3_600))
    await connection.checkTimeout()
    _ = try await connection.examine("INBOX")
    await connection.close()
    try await server.result()
  }

  /// Real time here: the connect deadline must fire on its own. The test waits for it; the only
  /// time bound is generous.
  @Test func aServerThatNeverGreetsTimesOut() async throws {
    let server = try await ScriptedServer.start { session in
      try await session.drain()
    }
    let clock = ContinuousClock()
    let start = clock.now
    await #expect(throws: IMAPError.connectTimeout) {
      try await IMAPConnection.connect(server.configuration(connect: .milliseconds(300)))
    }
    #expect(clock.now - start >= .milliseconds(300))
    try await server.result()
  }

  /// `connectTimeout` is one deadline for connecting, the TLS handshake and the greeting: a
  /// server that keeps sending bytes without ever finishing its greeting does not extend it.
  /// (Before, the greeting was under an inactivity timeout that every byte reset, so this
  /// connect ended only when the server gave up and closed.)
  @Test func aTricklingGreetingDoesNotExtendTheConnectDeadline() async throws {
    let server = try await ScriptedServer.start { session in
      for byte in Array("* OK [CAPABILITY IMAP4rev1] slow".utf8).cycled(times: 20) {
        guard (try? await session.send([byte])) != nil else { return }
        try? await Task.sleep(for: .milliseconds(100))
      }
    }
    await #expect(throws: IMAPError.connectTimeout) {
      try await IMAPConnection.connect(server.configuration(connect: .seconds(1)))
    }
    server.stop()
  }

  @Test func aRefusedConnectionIsAConnectError() async throws {
    // Bind and close a server to get a port nobody listens on.
    let server = try await ScriptedServer.start { _ in }
    server.stop()
    let configuration = server.configuration()
    try? await server.result()
    await #expect(throws: IMAPError.self) { try await IMAPConnection.connect(configuration) }
  }

  /// SwiftNIO's connect ignores task cancellation; `connect` must not wait for it.
  @Test(.timeLimit(.minutes(1))) func cancellingAConnectReturnsAtOnce() async throws {
    let transport = StuckTransport()
    let configuration = IMAPConfiguration(
      host: "127.0.0.1", port: 1, security: .plaintextLoopbackOnlyForTesting)
    let task = Task {
      try await IMAPConnection.connect(configuration, transport: transport)
    }
    await transport.started.wait()
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    transport.release.open()
  }

  @Test func cancellingAFetchThrowsPromptlyAndClosesTheConnection() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      _ = try await session.expect("UID FETCH 1:* ", prefix: true)
      try await session.send(headerResponse(sequence: 1, uid: 1, envelope: envelope(recipients: 1)))
      try await session.drain()  // the rest never comes
    }
    let connection = try await openInbox(server)
    let firstHeader = Gate()
    let task = Task {
      try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
        for try await _ in stream { firstHeader.open() }
      }
    }
    await firstHeader.wait()
    task.cancel()
    // Nothing else would ever end this fetch: returning at all shows the cancellation worked.
    await #expect(throws: CancellationError.self) { try await task.value }
    await #expect(
      throws: IMAPError.connectionUnavailable(reason: "a command was cancelled")
    ) { try await connection.examine("INBOX") }
    try await server.result()
  }

  @Test func cancellationBeforeACommandLeavesTheConnectionUsable() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      try await session.acceptExamine()
      try await session.drain()
    }
    let connection = try await openInbox(server)
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await connection.examine("INBOX")
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    _ = try await connection.examine("INBOX")
    await connection.close()
    try await server.result()
  }
}

/// A transport whose connect never finishes by itself and ignores cancellation, like a TCP
/// connect to a host that drops packets.
struct StuckTransport: IMAPTransport {
  let started = Gate()
  let release = Gate()

  func connect(
    _ configuration: IMAPConfiguration,
    installPipeline: @escaping @Sendable (any Channel) throws -> PipelineHandles
  ) async throws -> PipelineHandles {
    started.open()
    // An unstructured task does not inherit cancellation. It ends when the test releases it,
    // or after 20 s, so that a `connect` that waits for it fails instead of hanging.
    await Task { [release] in
      await withTaskGroup(of: Void.self) { group in
        group.addTask { await release.wait() }
        group.addTask { try? await Task.sleep(for: .seconds(20)) }
        await group.next()
        group.cancelAll()
      }
    }.value
    throw IMAPError.connectFailed("the stuck connect ended")
  }
}

extension Array {
  /// The elements repeated `times` times.
  func cycled(times: Int) -> [Element] {
    (0..<times).flatMap { _ in self }
  }
}

@Suite(.timeLimit(.minutes(1))) struct BodyAndBackPressureTests {
  @Test func aBodyIsStreamedInChunks() async throws {
    let content = String(repeating: "0123456789abcdef", count: 40_000)  // 640,000 bytes
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 5 (UID BODY.PEEK[])")
      try await session.send("* 1 FETCH (UID 5 BODY[] \(literal(content)))\r\n\(tag) OK done\r\n")
      let missing = try await session.expect("UID FETCH 6 (UID BODY.PEEK[])")
      try await session.send(lines: "\(missing) OK done")
      try await session.drain()
    }
    let connection = try await openInbox(server)
    let (bytes, chunks) = try await connection.fetchBody(uid: 5) { stream in
      var bytes = Data()
      var chunks = 0
      for try await chunk in stream {
        bytes += chunk
        chunks += 1
      }
      return (bytes, chunks)
    }
    #expect(bytes == Data(content.utf8))
    #expect(chunks > 1)
    await #expect(throws: IMAPError.messageNotFound(uid: 6)) {
      try await connection.fetchBody(uid: 6) { stream in
        for try await _ in stream {}
      }
    }
    await connection.close()
    try await server.result()
  }

  @Test func aSlowConsumerDoesNotMakeTheClientBuffer() async throws {
    let total = 64 * 1024 * 1024
    let chunk = [UInt8](repeating: UInt8(ascii: "x"), count: 64 * 1024)
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 1 (UID BODY.PEEK[])")
      try await session.send("* 1 FETCH (UID 1 BODY[] {\(total)}\r\n")
      for _ in 0..<(total / chunk.count) { try await session.send(chunk) }
      try await session.send(")\r\n\(tag) OK done\r\n")
      try await session.drain()
    }
    let clock = ManualClock()
    let connection = try await openInbox(server, clock: clock, inactivity: .seconds(30))
    let received = try await connection.fetchBody(uid: 1) { stream in
      var iterator = stream.makeAsyncIterator()
      var received = try await iterator.next()?.count ?? 0
      // Stop reading. The client's buffer fills to its high watermark and it stops reading the
      // socket; wait for that (however long the machine takes), plus some time for anything
      // that should not happen to show.
      while !(await connection.isReadingPaused()) { try await Task.sleep(for: .milliseconds(10)) }
      try await Task.sleep(for: .milliseconds(300))
      // Time paused by back-pressure does not count against the inactivity timeout.
      clock.advance(by: .seconds(3_600))
      await connection.checkTimeout()
      // What the client read from the socket stays bounded (16 elements of at most 64 KiB, plus
      // what was in flight). The scripted server's own writer is not checked: on a loaded
      // machine swift-nio's async writer queues writes before it learns that the socket is full,
      // so its count says nothing about the client.
      let clientBytes = connection.bytesReceived
      #expect(clientBytes < 4 * 1024 * 1024, "client read \(clientBytes) bytes while paused")
      while let next = try await iterator.next() { received += next.count }
      return received
    }
    #expect(received == total)
    await connection.close()
    try await server.result()
  }

  @Test func aConnectionCutMidBodyThrows() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      _ = try await session.expect("UID FETCH 1 (UID BODY.PEEK[])")
      try await session.send(
        "* 1 FETCH (UID 1 BODY[] {100000}\r\n" + String(repeating: "y", count: 5_000))
    }
    let connection = try await openInbox(server)
    var received = 0
    await #expect(throws: IMAPError.connectionClosed(nil)) {
      try await connection.fetchBody(uid: 1) { stream in
        for try await chunk in stream { received += chunk.count }
      }
    }
    #expect(received == 5_000)
    try await server.result()
  }
}

@Suite(.timeLimit(.minutes(1))) struct ChangeTests {
  static let capabilities = "IMAP4rev1 LITERAL+ ENABLE CONDSTORE QRESYNC ESEARCH"

  private func preludeWithQResync(_ session: ServerSession) async throws {
    try await session.greet(Self.capabilities)
    try await session.acceptLogin(capabilities: Self.capabilities)
    let enable = try await session.expect("ENABLE QRESYNC")
    try await session.send(lines: "* ENABLED QRESYNC", "\(enable) OK enabled")
    try await session.acceptExamine()
  }

  @Test func flagChangesAndVanishedUIDsAreStreamed() async throws {
    let server = try await ScriptedServer.start { session in
      try await preludeWithQResync(session)
      let tag = try await session.expect("UID FETCH 1:* (UID FLAGS) (CHANGEDSINCE 400 VANISHED)")
      try await session.send(
        lines: "* VANISHED (EARLIER) 3:5,9",
        "* 1 FETCH (UID 1 FLAGS (\\Seen \\Flagged) MODSEQ (450))",
        "* 2 FETCH (UID 2 FLAGS () MODSEQ (460))", "\(tag) OK done")
      try await session.drain()
    }
    let connection = try await openInbox(server)
    let changes = try await connection.fetchChanges(since: 400) { stream in
      var all: [MailboxChange] = []
      for try await change in stream { all.append(change) }
      return all
    }
    #expect(
      changes == [
        .vanished([3...5, 9...9]),
        .flags(uid: 1, flags: [.seen, .flagged], keywords: [], modSequence: 450),
        .flags(uid: 2, flags: [], keywords: [], modSequence: 460),
      ])
    await connection.close()
    try await server.result()
  }

  @Test func allUIDsUsesESearch() async throws {
    let server = try await ScriptedServer.start { session in
      try await preludeWithQResync(session)
      let tag = try await session.expect("UID SEARCH RETURN (ALL) ALL")
      try await session.send(
        lines: "* ESEARCH (TAG \"\(tag)\") UID ALL 1:3,7,9:12", "\(tag) OK done")
      let empty = try await session.expect("UID SEARCH RETURN (ALL) ALL")
      try await session.send(lines: "* ESEARCH (TAG \"\(empty)\") UID", "\(empty) OK done")
      try await session.drain()
    }
    let connection = try await openInbox(server)
    #expect(try await connection.allUIDs() == [1...3, 7...7, 9...12])
    #expect(try await connection.allUIDs() == [])
    await connection.close()
    try await server.result()
  }

  @Test func allUIDsFallsBackToFetchingUIDs() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 1:* (UID)")
      try await session.send(
        lines: "* 1 FETCH (UID 1)", "* 2 FETCH (UID 2)", "* 3 FETCH (UID 4)", "\(tag) OK done")
      try await session.drain()
    }
    let connection = try await openInbox(server)
    #expect(try await connection.allUIDs() == [1...2, 4...4])
    await connection.close()
    try await server.result()
  }

  /// A listing of some UIDs asks only for those, and keeps only those: IMAP's `N:*` also
  /// matches the highest UID when it is below N.
  @Test func uidsInRangesListOnlyThoseRanges() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session, capabilities: "IMAP4rev1 ESEARCH")
      let tag = try await session.expect("UID SEARCH RETURN (ALL) UID 5:*")
      try await session.send(lines: "* ESEARCH (TAG \"\(tag)\") UID ALL 5:7,9", "\(tag) OK done")
      let above = try await session.expect("UID SEARCH RETURN (ALL) UID 10:*")
      try await session.send(lines: "* ESEARCH (TAG \"\(above)\") UID ALL 9", "\(above) OK done")
      let ranges = try await session.expect("UID SEARCH RETURN (ALL) UID 1:2,6")
      try await session.send(
        lines: "* ESEARCH (TAG \"\(ranges)\") UID ALL 1:2,6", "\(ranges) OK done")
      try await session.drain()
    }
    let connection = try await openInbox(server)
    #expect(try await connection.uids(in: [5...UInt32.max]) == [5...7, 9...9])
    #expect(try await connection.uids(in: [10...UInt32.max]) == [])
    #expect(try await connection.uids(in: [6...6, 1...2]) == [1...2, 6...6])
    await #expect(
      throws: IMAPError.invalidArgument("UID ranges must be non-empty and start at 1 or above")
    ) {
      try await connection.uids(in: [])
    }
    await connection.close()
    try await server.result()
  }

  /// With ESEARCH, but a mailbox whose one-line answer could exceed the 128 KiB limit (20,000
  /// messages at 11 bytes each): the listing arrives as one small response per message instead.
  /// A listing of two UIDs in the same mailbox still uses the single line.
  @Test func aListingThatCouldExceedTheLimitFetchesUIDs() async throws {
    let server = try await ScriptedServer.start { session in
      try await session.greet("IMAP4rev1 ESEARCH")
      try await session.acceptLogin(capabilities: "IMAP4rev1 ESEARCH")
      try await session.acceptExamine(exists: 20_000)
      let tag = try await session.expect("UID FETCH 1:* (UID)")
      try await session.send(
        lines: "* 1 FETCH (UID 1)", "* 2 FETCH (UID 3)", "* 3 FETCH (UID 2)", "\(tag) OK done")
      // Two UIDs requested: the single line fits.
      let ranged = try await session.expect("UID SEARCH RETURN (ALL) UID 2:3")
      try await session.send(lines: "* ESEARCH (TAG \"\(ranged)\") UID ALL 3", "\(ranged) OK done")
      try await session.drain()
    }
    let connection = try await openInbox(server, maximumResponseSize: 0)
    #expect(try await connection.allUIDs() == [1...3])
    #expect(try await connection.uids(in: [2...3]) == [3...3])
    await connection.close()
    try await server.result()
  }

  /// The single-line form only when its worst case fits: 11 bytes per UID it could hold.
  @Test func theListingFormIsChosenByItsWorstCaseSize() {
    let mebibyte = 1 << 20
    func search(_ count: Int, _ requested: [ClosedRange<UInt32>], limit: Int = mebibyte)
      -> Bool
    {
      IMAPConnection.listsUIDsWithSearch(
        hasESearch: true, messageCount: count, requested: requested, limit: limit)
    }
    // 50,000 messages, resuming after a batch: at most 50,000 UIDs, 550 KB at worst.
    #expect(search(50_000, [1...49_500, 50_001...UInt32.max]))
    // At the 128 KiB minimum limit it could not fit: one response per message instead.
    #expect(!search(50_000, [1...49_500, 50_001...UInt32.max], limit: 128 * 1024))
    // 200,000 messages, all of them: 2.2 MB at worst.
    #expect(!search(200_000, [1...UInt32.max]))
    // New mail in the same mailbox: `N:*` could match every message, so one response per
    // message, which costs only as many responses as there are new messages.
    #expect(!search(200_000, [199_991...UInt32.max]))
    // A bounded request counts only its own UIDs.
    #expect(search(200_000, [199_991...200_090]))
    #expect(
      !IMAPConnection.listsUIDsWithSearch(
        hasESearch: false, messageCount: 10, requested: [1...10], limit: mebibyte))
  }

  @Test func changesNeedCondStore() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      try await session.drain()
    }
    let connection = try await openInbox(server)
    await #expect(throws: IMAPError.self) {
      try await connection.fetchChanges(since: 1) { stream in
        for try await _ in stream {}
      }
    }
    await connection.close()
    try await server.result()
  }
}
