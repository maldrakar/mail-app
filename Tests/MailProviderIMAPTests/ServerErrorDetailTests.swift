import MailModel
import MailProvider
import Testing

@testable import MailProviderIMAP

/// The detail of a failure says whether the server reported an error (NO, BAD, BYE), with its
/// text, or the connection failed, so a consumer can word it: a server error is not "could not
/// reach the host". The kinds stay as classified (a server error may be `transient`).
@Suite(.timeLimit(.minutes(1)))
struct ServerErrorDetailTests {
  static let prefix = "the server reported an error"

  /// Signs in, then runs `answer` for the EXAMINE of INBOX the test's `status` call sends.
  static func failingStatus(
    _ answer: @escaping @Sendable (ScriptedConnection, String) async throws -> Void
  ) async throws -> (MailProviderError?, ScriptedIMAPServer) {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn()
      let tag = try await connection.expect("EXAMINE \"INBOX\"")
      try await answer(connection, tag)
    }
    let session = try await server.provider().openSession()
    var failure: MailProviderError?
    do {
      _ = try await session.status(of: "INBOX")
    } catch {
      failure = error as? MailProviderError
    }
    await session.close()
    return (failure, server)
  }

  /// Dovecot ends the session with BYE when a FETCH fails on its side.
  @Test func aByeDuringAFetchIsTheServersError() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.openInbox(count: 3)
      try await connection.answerUIDListing(count: 3)
      try await connection.expect("UID FETCH 1:3 (UID FLAGS INTERNALDATE RFC822.SIZE)")
      try await connection.sendMinimal(1)
      try await connection.send("* BYE FETCH failed: Internal error occurred. Refer to server log")
    }
    let session = try await server.provider().openSession()
    await #expect {
      try await session.fetchHeaders(
        in: "INBOX", validity: MailboxValidity(uidValidity: 42), uids: .all,
        options: HeaderFetchOptions(order: .ascending, batchSize: 5, detail: .minimal)
      ) { stream in
        for try await _ in stream {}
      }
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .transient && error?.sessionEnded == true
        && error?.detail
          == "\(Self.prefix) and ended the session (BYE): FETCH failed: Internal error "
          + "occurred. Refer to server log"
    }
    await session.close()
    try await server.result()
  }

  @Test func aNoIsTheServersError() async throws {
    let (failure, server) = try await Self.failingStatus { connection, tag in
      try await connection.send("\(tag) NO [SERVERBUG] Internal error occurred")
      _ = await connection.nextCommand()  // LOGOUT
    }
    #expect(failure?.kind == .transient)
    #expect(failure?.sessionEnded == false)
    #expect(
      failure?.detail
        == "\(Self.prefix): EXAMINE failed: NO [SERVERBUG] Internal error occurred")
    try await server.result()
  }

  @Test func aBadIsTheServersError() async throws {
    let (failure, server) = try await Self.failingStatus { connection, tag in
      try await connection.send("\(tag) BAD Unknown command")
      _ = await connection.nextCommand()  // LOGOUT
    }
    #expect(failure?.kind == .permanent)
    #expect(failure?.detail == "\(Self.prefix): EXAMINE failed: BAD Unknown command")
    try await server.result()
  }

  /// The connection dropped without a BYE: not the server's error.
  @Test func aDroppedConnectionIsNotTheServersError() async throws {
    let (failure, server) = try await Self.failingStatus { _, _ in
      // Returning closes the connection.
    }
    #expect(failure?.kind == .transient)
    #expect(failure?.sessionEnded == true)
    #expect(failure?.detail == "the connection was closed")
    try await server.result()
  }

  /// A server that refuses the connection with BYE in its greeting.
  @Test func aByeInsteadOfTheGreetingIsTheServersError() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.send("* BYE Too many connections from your IP")
    }
    await #expect {
      _ = try await server.provider().openSession()
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .transient
        && error?.detail
          == "\(Self.prefix) and ended the session (BYE): Too many connections from your IP"
    }
    try await server.result()
  }

  /// A server's error text that echoes the password is redacted, in a session too.
  @Test func theServersTextIsRedacted() async throws {
    let (failure, server) = try await Self.failingStatus { connection, tag in
      try await connection.send("\(tag) NO cannot open mailbox for alice:secret")
      _ = await connection.nextCommand()  // LOGOUT
    }
    #expect(
      failure?.detail
        == "\(Self.prefix): EXAMINE failed: NO cannot open mailbox for alice:<redacted>")
    try await server.result()
  }
}
