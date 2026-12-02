import MailModel
import MailProvider
import Testing

@testable import MailProviderIMAP

/// A message whose FETCH response the IMAP parser cannot read (any sender can make one: a MIME
/// structure of thousands of parts) is reported as one message's header that cannot be taken in
/// full, like a header too large, so the documented recipe recovers every other message and
/// stores that one with a minimal header. No wall-clock waits.
///
/// ``anUnparseableHeaderEndsTheSessionAndNamesItsMessage()`` reproduces this with the real
/// shape, ``thousandsOfParts``; the other tests need only data the parser cannot read inside a
/// message's FETCH response, which takes the same path, and use the cheapest such data,
/// ``ScriptedConnection/unreadableEnvelope``.
@Suite(.hangTimeLimit)
struct UnreadableHeaderTests {
  static let validity = MailboxValidity(uidValidity: 42)

  /// A multipart BODYSTRUCTURE of 7,000 parts (273,010 bytes, within the 1 MiB limit), which
  /// swift-nio-imap cannot parse: as `MailIMAPTests`' `HostileStructureTests.thousandsOfParts`,
  /// just past the size where it stops.
  static let thousandsOfParts =
    "(" + String(repeating: "(\"TEXT\" \"PLAIN\" NIL NIL NIL \"7BIT\" 1 1)", count: 7_000)
    + " \"MIXED\")"

  /// UID 3 of five, in one batch of five. With `envelopeFirst`, its unreadable ENVELOPE comes
  /// before its UID, so the first error cannot name it; in batches of one, the next does.
  @Test(arguments: [false, true])
  func anUnparseableHeaderInABatchIsRecoveredByTheRecipe(envelopeFirst: Bool) async throws {
    let script: @Sendable (ScriptedConnection) async throws -> Void = { connection in
      try await connection.signIn()
      try await connection.serveInbox(
        count: 5,
        full: { uid in
          ScriptedConnection.fullResponse(
            uid, envelopeFirst: envelopeFirst,
            envelope: uid == 3 ? ScriptedConnection.unreadableEnvelope : nil)
        })
    }
    // One connection per session the recipe opens: the first error ends one, and so does the
    // second when the first could not name the message.
    let server = try await ScriptedIMAPServer.start(
      connections: Array(repeating: script, count: envelopeFirst ? 3 : 2))
    let recovery = try await ScriptedSessionTests.recover(
      try await server.provider(), batchSize: 5)
    #expect(recovery.reported == (envelopeFirst ? [nil, 3] : [3]))
    #expect(recovery.delivered == [1, 2, 4, 5])
    #expect(recovery.minimal == [3])
    try await server.result()
  }

  /// The first error of the recipe above, in detail: what the stream delivered, the kind, the
  /// UID, the ended session, and a detail that says what happened where.
  @Test func anUnparseableHeaderEndsTheSessionAndNamesItsMessage() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn()
      try await connection.serveInbox(
        count: 5,
        full: { uid in
          ScriptedConnection.fullResponse(uid, structure: uid == 3 ? Self.thousandsOfParts : nil)
        })
    }
    let session = try await server.provider().openSession()
    var delivered: [UInt32] = []
    await #expect {
      try await session.fetchHeaders(
        in: "INBOX", validity: Self.validity, uids: .all,
        options: HeaderFetchOptions(order: .ascending, batchSize: 2)
      ) { stream in
        for try await batch in stream { delivered += batch.map(\.uid) }
      }
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .messageTooLarge && error?.uid == 3 && error?.sessionEnded == true
        && error?.detail.contains("unparseable") == true
        && error?.detail.hasSuffix("while fetching headers in INBOX") == true
    }
    // The batch before it; nothing of its own batch (3 and 4).
    #expect(delivered == [1, 2])
    #expect(!session.isUsable)
    try await server.result()
  }

  /// A server that sends unreadable data for every message, full and minimal. Each error still
  /// names one message and ends the session, so a caller's cap on such errors bounds the work
  /// (the sync engine's is tested in `MailSyncTests`); the minimal fetch reporting it tells
  /// that the message cannot be read at all. Unreadable data outside any message's FETCH
  /// response concerns no message: `permanent`, never a kind whose recipe retries.
  @Test func garbageForEveryMessageNamesEachAndGarbageElsewhereIsPermanent() async throws {
    let garbage: @Sendable (ScriptedConnection) async throws -> Void = { connection in
      try await connection.signIn()
      try await connection.serveInbox(
        uids: [1, 2, 3],
        full: { uid in
          ScriptedConnection.fullResponse(uid, envelope: ScriptedConnection.unreadableEnvelope)
        },
        minimal: { uid in
          "* \(uid) FETCH (UID \(uid) FLAGS () INTERNALDATE \"garbage\" RFC822.SIZE 100)"
        })
    }
    let outside: @Sendable (ScriptedConnection) async throws -> Void = { connection in
      try await connection.openInbox(count: 3)
      try await connection.answerUIDListing(count: 3)
      let tag = try await connection.expect("UID FETCH 1:3 \(ScriptedConnection.fullItems)")
      try? await connection.send(")))) garbage", "\(tag) OK done")
    }
    let server = try await ScriptedIMAPServer.start(connections: [garbage, garbage, outside])
    let provider = try await server.provider()
    for detail in [HeaderFetchOptions.Detail.full, .minimal] {
      let session = try await provider.openSession()
      await #expect {
        try await session.fetchHeaders(
          in: "INBOX", validity: Self.validity, uids: .all,
          options: HeaderFetchOptions(order: .newestFirst, batchSize: 3, detail: detail)
        ) { stream in
          for try await _ in stream {}
        }
      } throws: { error in
        let error = error as? MailProviderError
        // The server answers in ascending order: UID 1 comes first.
        return error?.kind == .messageTooLarge && error?.uid == 1 && error?.sessionEnded == true
      }
      #expect(!session.isUsable, "\(detail)")
    }
    let session = try await provider.openSession()
    await #expect {
      try await session.fetchHeaders(
        in: "INBOX", validity: Self.validity, uids: .all, options: HeaderFetchOptions(batchSize: 3)
      ) { stream in
        for try await _ in stream {}
      }
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .permanent && error?.uid == nil && error?.sessionEnded == true
    }
    try await server.result()
  }
}
