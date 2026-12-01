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
      try await connection.expect("UID FETCH 1:* (UID FLAGS INTERNALDATE RFC822.SIZE)")
      try await connection.sendMinimal(1)
      try await connection.sendMinimal(2)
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
