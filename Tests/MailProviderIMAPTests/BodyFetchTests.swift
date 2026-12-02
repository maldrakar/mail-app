import Foundation
import MailModel
import MailProvider
import Testing

@testable import MailProviderIMAP

/// What a body fetch delivers, and how it fails, against the IMAP layer's response size limit.
/// No wall-clock waits.
@Suite(.timeLimit(.minutes(1)))
struct BodyFetchTests {
  static let validity = MailboxValidity(uidValidity: 42)
  /// The smallest response size limit (128 KiB), which the tests use unless they say otherwise.
  static let limit = 128 * 1024

  /// Fetches the body of UID 5 from a server that answers its `UID FETCH` with `response` (the
  /// lines up to the tagged answer, which follows when `completes`).
  static func fetchBody(
    answering response: [String], completes: Bool, maximumResponseSize: Int = 0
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
    let session = try await server.provider(maximumResponseSize: maximumResponseSize)
      .openSession()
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

  /// A body sent as a quoted string (which the parser must hold whole) larger than the limit:
  /// the message's body cannot be taken, `messageTooLarge` naming it, and the session ends.
  /// Asking again gets the same answer, so a consumer gives the body up rather than retry it.
  @Test func aQuotedBodyOverTheLimitIsTooLargeForThatMessage() async throws {
    let quoted = String(repeating: "x", count: 4 * Self.limit)
    let result = try await Self.fetchBody(
      answering: ["* 5 FETCH (UID 5 BODY[] \"\(quoted)\")"], completes: false)
    #expect(result.body == nil)
    #expect(result.error?.kind == .messageTooLarge)
    #expect(result.error?.uid == 5)
    #expect(result.error?.sessionEnded == true)
    #expect(result.error?.detail.hasSuffix("while fetching the body of UID 5 in INBOX") == true)
    #expect(!result.usable)
  }

  /// Another element of the body's FETCH response over the limit (a BODYSTRUCTURE of about
  /// 330 KB the server added): the same, `messageTooLarge` naming the message.
  @Test func anOversizedElementInTheBodysResponseIsTooLargeForThatMessage() async throws {
    let structure = UnreadableHeaderTests.thousandsOfParts
    let result = try await Self.fetchBody(
      answering: ["* 5 FETCH (UID 5 BODYSTRUCTURE \(structure) BODY[] {5}", "hello)"],
      completes: false)
    #expect(result.error?.kind == .messageTooLarge)
    #expect(result.error?.uid == 5)
    #expect(result.error?.sessionEnded == true)
    #expect(!result.usable)
  }

  /// An oversized element in an unsolicited FETCH response of another message: not about this
  /// body, so `permanent` as before.
  @Test func anOversizedElementOfAnotherMessageIsNotAboutTheBody() async throws {
    let structure = UnreadableHeaderTests.thousandsOfParts
    let result = try await Self.fetchBody(
      answering: ["* 2 FETCH (UID 2 BODYSTRUCTURE \(structure))"], completes: false)
    #expect(result.error?.kind == .permanent)
    #expect(result.error?.uid == nil)
    #expect(result.error?.sessionEnded == true)
  }

  /// Data the parser cannot read in the body's response (within the limit, here 1 MiB): a
  /// protocol violation, `permanent`, as before; only a response too large gives the body up.
  @Test func unreadableDataInTheBodysResponseStaysAProtocolViolation() async throws {
    let structure = UnreadableHeaderTests.thousandsOfParts
    let result = try await Self.fetchBody(
      answering: ["* 5 FETCH (UID 5 BODYSTRUCTURE \(structure) BODY[] {5}", "hello)"],
      completes: false, maximumResponseSize: 1024 * 1024)
    #expect(result.error?.kind == .permanent)
    #expect(result.error?.detail.contains("unparseable") == true)
    #expect(result.error?.sessionEnded == true)
  }
}
