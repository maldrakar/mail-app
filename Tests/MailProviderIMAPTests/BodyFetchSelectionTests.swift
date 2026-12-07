import Foundation
import MailModel
import MailProvider
import Testing

@testable import MailProviderIMAP

/// Which command opens the mailbox of a body fetch: consecutive body fetches in the mailbox
/// already selected send NOOP (which brings the session's view up to date) instead of opening it
/// again, which can cost the server a scan of the whole mailbox. No wall-clock waits.
@Suite(.hangTimeLimit)
struct BodyFetchSelectionTests {
  static let inbox = MailboxValidity(uidValidity: 42)
  static let archive = MailboxValidity(uidValidity: 7)

  /// Answers `UID FETCH <uid> (UID BODY.PEEK[])` with a five-byte body.
  static func answerBody(_ connection: ScriptedConnection, uid: Int) async throws {
    let tag = try await connection.expect("UID FETCH \(uid) (UID BODY.PEEK[])")
    try await connection.send(
      "* \(uid) FETCH (UID \(uid) BODY[] {5}", "body\(uid))", "\(tag) OK done")
  }

  static func fetch(
    _ session: any MailProviderSession, _ mailbox: String, _ validity: MailboxValidity, uid: UInt32
  ) async throws -> String {
    try await session.fetchBody(in: mailbox, validity: validity, uid: uid) { stream in
      var bytes = Data()
      for try await chunk in stream { bytes += chunk }
      return String(decoding: bytes, as: UTF8.self)
    }
  }

  @Test func bodyFetchesInTheSelectedMailboxRefreshItWithNoopInsteadOfOpeningItAgain()
    async throws
  {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.openInbox(count: 5)
      try await Self.answerBody(connection, uid: 5)
      // Already selected: NOOP, whose answer brings news of the mailbox.
      var tag = try await connection.expect("NOOP")
      try await connection.send("* 6 EXISTS", "\(tag) OK done")
      try await Self.answerBody(connection, uid: 4)
      // Another mailbox is opened.
      let archive = try #require(await connection.nextCommand())
      guard archive.text.hasPrefix("EXAMINE"), archive.text.contains("Archive") else {
        throw ScriptFailure(description: "expected EXAMINE Archive, got \(archive.text)")
      }
      try await connection.send(
        "* 3 EXISTS", "* OK [UIDVALIDITY 7] UIDs valid", "\(archive.tag) OK [READ-ONLY] done")
      try await Self.answerBody(connection, uid: 3)
      // Back to the inbox: opened again, as it is not the selected mailbox any more.
      try await connection.answerExamine(count: 6)
      try await Self.answerBody(connection, uid: 2)
      // The server closed the mailbox while answering NOOP: opened again.
      tag = try await connection.expect("NOOP")
      try await connection.send("* OK [CLOSED] mailbox closed", "\(tag) OK done")
      try await connection.answerExamine(count: 6)
      try await Self.answerBody(connection, uid: 1)
      // Another validity than the selection's: opened again, which finds the mailbox reset.
      try await connection.answerExamine(count: 6)
      _ = await connection.nextCommand()  // LOGOUT
    }
    let session = try await server.provider().openSession()
    #expect(try await Self.fetch(session, "INBOX", Self.inbox, uid: 5) == "body5")
    #expect(try await Self.fetch(session, "INBOX", Self.inbox, uid: 4) == "body4")
    #expect(try await Self.fetch(session, "Archive", Self.archive, uid: 3) == "body3")
    #expect(try await Self.fetch(session, "INBOX", Self.inbox, uid: 2) == "body2")
    #expect(try await Self.fetch(session, "INBOX", Self.inbox, uid: 1) == "body1")
    await #expect {
      _ = try await Self.fetch(session, "INBOX", MailboxValidity(uidValidity: 43), uid: 1)
    } throws: { error in
      (error as? MailProviderError)?.kind == .mailboxReset
    }
    #expect(session.isUsable)
    await session.close()
    try await server.result()
  }

  /// A NOOP announcing another UIDVALIDITY for the selected mailbox: it is opened again, and the
  /// fetch is refused as for a mailbox reset, before anything else is sent.
  @Test func aNoopAnnouncingAnotherValidityOpensTheMailboxAgain() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.openInbox(count: 5)
      try await Self.answerBody(connection, uid: 5)
      let tag = try await connection.expect("NOOP")
      try await connection.send("* OK [UIDVALIDITY 43] UIDs changed", "\(tag) OK done")
      let examine = try await connection.expect("EXAMINE \"INBOX\"")
      try await connection.send(
        "* 1 EXISTS", "* OK [UIDVALIDITY 43] UIDs valid", "\(examine) OK [READ-ONLY] done")
      _ = await connection.nextCommand()  // LOGOUT
    }
    let session = try await server.provider().openSession()
    #expect(try await Self.fetch(session, "INBOX", Self.inbox, uid: 5) == "body5")
    await #expect {
      _ = try await Self.fetch(session, "INBOX", Self.inbox, uid: 4)
    } throws: { error in
      (error as? MailProviderError)?.kind == .mailboxReset
    }
    await session.close()
    try await server.result()
  }
}
