import Foundation
import MailModel
import MailProvider
import Testing

@testable import MailProviderIMAP

/// What a body fetch delivers, and how it fails, against the IMAP layer's response size limit.
/// No wall-clock waits.
@Suite(.hangTimeLimit)
struct BodyFetchTests {
  static let validity = MailboxValidity(uidValidity: 42)
  /// The smallest response size limit (128 KiB), which the tests use unless they say otherwise.
  static let limit = 128 * 1024

  /// Fetches the body of UID 5 from a server that answers its `UID FETCH` with `response` (the
  /// lines up to the tagged answer, which follows when `completes`).
  static func fetchBody(
    answering response: [String], completes: Bool
  ) async throws -> (
    body: Data?, error: MailProviderError?, usable: Bool
  ) {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.openInbox(count: 5)
      let tag = try await connection.expect("UID FETCH 5 (UID BODY.PEEK[])")
      for line in response { try await connection.send(line) }
      guard completes else { return }
      try await connection.send("\(tag) OK done")
      _ = await connection.nextCommand()  // LOGOUT
    }
    let session = try await server.provider(maximumResponseSize: 0).openSession()
    var body: Data?
    var failure: MailProviderError?
    do {
      body = try await session.fetchBody(in: "INBOX", validity: Self.validity, uid: 5) { stream in
        var bytes = Data()
        for try await chunk in stream { bytes += chunk }
        return bytes
      }
    } catch {
      failure = error as? MailProviderError
    }
    let usable = session.isUsable
    await session.close()
    try await server.result()
    return (body, failure, usable)
  }

  /// The body is a streamed literal: the response size limit does not apply to it, so a body
  /// of any size (here more than twice the limit) arrives whole.
  @Test func aBodyLargerThanTheResponseLimitArrivesWhole() async throws {
    let content = String(repeating: "0123456789abcde\n", count: 3 * Self.limit / 16)
    let result = try await Self.fetchBody(
      answering: ["* 5 FETCH (UID 5 BODY[] {\(content.utf8.count)}", content + ")"],
      completes: true)
    #expect(result.error == nil)
    #expect(result.body == Data(content.utf8))
    #expect(result.usable)
  }

  /// A body sent as a quoted string (which the parser must hold whole) larger than the limit
  /// (by ``ScriptedConnection/overTheSmallestLimit``): the message's body cannot be taken,
  /// `messageTooLarge` naming it, and the session ends. Asking again gets the same answer, so a
  /// consumer gives the body up rather than retry it.
  @Test func aQuotedBodyOverTheLimitIsTooLargeForThatMessage() async throws {
    let quoted = String(repeating: "x", count: ScriptedConnection.overTheSmallestLimit)
    let result = try await Self.fetchBody(
      answering: ["* 5 FETCH (UID 5 BODY[] \"\(quoted)\")"], completes: false)
    #expect(result.body == nil)
    #expect(result.error?.kind == .messageTooLarge)
    #expect(result.error?.uid == 5)
    #expect(result.error?.sessionEnded == true)
    #expect(result.error?.detail.hasSuffix("while fetching the body of UID 5 in INBOX") == true)
    #expect(!result.usable)
  }

  /// Another element of the body's FETCH response over the limit, after its UID (an ENVELOPE
  /// the server added, whose subject is a literal over the limit): the same, `messageTooLarge`
  /// naming the message.
  @Test func anOversizedElementInTheBodysResponseIsTooLargeForThatMessage() async throws {
    let envelope = ScriptedConnection.oversizedEnvelope
    let result = try await Self.fetchBody(
      answering: ["* 5 FETCH (UID 5 ENVELOPE \(envelope) BODY[] {5}\r\nhello)"],
      completes: false)
    #expect(result.error?.kind == .messageTooLarge)
    #expect(result.error?.uid == 5)
    #expect(result.error?.sessionEnded == true)
    #expect(!result.usable)
  }

  /// An oversized element in an unsolicited FETCH response of another message: not about this
  /// body, so `permanent` as before.
  @Test func anOversizedElementOfAnotherMessageIsNotAboutTheBody() async throws {
    let envelope = ScriptedConnection.oversizedEnvelope
    let result = try await Self.fetchBody(
      answering: ["* 2 FETCH (UID 2 ENVELOPE \(envelope))"], completes: false)
    Self.expectNotBlamedOnTheBody(result)
  }

  /// A response over the limit that is not known to be the body's own: `permanent` naming no
  /// message, with the session ended (one attempt against the body, retried later), as body
  /// fetches classified every such response before they could give a body up.
  static func expectNotBlamedOnTheBody(
    _ result: (body: Data?, error: MailProviderError?, usable: Bool),
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(result.error?.kind == .permanent, sourceLocation: sourceLocation)
    #expect(result.error?.uid == nil, sourceLocation: sourceLocation)
    #expect(result.error?.sessionEnded == true, sourceLocation: sourceLocation)
    #expect(
      result.error?.detail.contains("a response element exceeded") == true,
      "\(String(describing: result.error))", sourceLocation: sourceLocation)
    #expect(!result.usable, sourceLocation: sourceLocation)
  }

  /// An unsolicited FETCH response of another message whose oversized element (a keyword list
  /// over the limit, which cannot be a literal) comes before its UID: the IMAP layer cannot tell
  /// whose it is, so it is not blamed on the body: `permanent` with the session ended, retried
  /// later, never given up.
  @Test func anOversizedElementBeforeAnotherMessagesUIDIsNotAboutTheBody() async throws {
    let keywords = ScriptedConnection.oversizedFlags
    let result = try await Self.fetchBody(
      answering: ["* 2 FETCH (FLAGS (\(keywords)) UID 2)"], completes: false)
    Self.expectNotBlamedOnTheBody(result)
  }

  /// An unsolicited `VANISHED` over the limit (8,937 ranges of ten-digit UIDs, 196,613 bytes),
  /// outside any FETCH response: not about the body either.
  @Test func anOversizedResponseOutsideAFetchIsNotAboutTheBody() async throws {
    let count = ScriptedConnection.overTheSmallestLimit / 22 + 1
    let uids = (0..<count).map { "\(1_000_000_001 + 3 * $0):\(1_000_000_002 + 3 * $0)" }
      .joined(separator: ",")
    let result = try await Self.fetchBody(answering: ["* VANISHED \(uids)"], completes: false)
    Self.expectNotBlamedOnTheBody(result)
  }

  /// The body's own response with the oversized element before its UID: the IMAP layer has no
  /// UID yet and cannot tell it from another message's response, so the body is not given up
  /// but retried (`permanent`, one attempt): the safe side. With the UID first it is given up
  /// (``anOversizedElementInTheBodysResponseIsTooLargeForThatMessage()``).
  @Test func anOversizedElementBeforeTheBodysOwnUIDIsRetried() async throws {
    let envelope = ScriptedConnection.oversizedEnvelope
    let result = try await Self.fetchBody(
      answering: ["* 5 FETCH (ENVELOPE \(envelope) UID 5 BODY[] {5}\r\nhello)"],
      completes: false)
    Self.expectNotBlamedOnTheBody(result)
  }

  /// Data the parser cannot read in the body's response (within the limit): a protocol
  /// violation, `permanent`, as before; only a response too large gives the body up.
  @Test func unreadableDataInTheBodysResponseStaysAProtocolViolation() async throws {
    let envelope = ScriptedConnection.unreadableEnvelope
    let result = try await Self.fetchBody(
      answering: ["* 5 FETCH (UID 5 ENVELOPE \(envelope) BODY[] {5}\r\nhello)"],
      completes: false)
    #expect(result.error?.kind == .permanent)
    #expect(result.error?.detail.contains("unparseable") == true)
    #expect(result.error?.sessionEnded == true)
  }
}
