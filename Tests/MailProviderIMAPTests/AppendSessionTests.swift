import Foundation
import MailModel
import MailProvider
import Testing

@testable import MailProviderIMAP

/// A short message written to a new temporary file; returns the file and its size.
private func messageFile() throws -> (URL, Int) {
  let text = "Subject: sent\r\nMessage-ID: <sent@example.test>\r\n\r\nHello\r\n"
  let url = FileManager.default.temporaryDirectory
    .appendingPathComponent("append-session-\(UUID().uuidString).eml")
  try Data(text.utf8).write(to: url)
  return (url, text.utf8.count)
}

extension ScriptedConnection {
  /// Reads an APPEND, checks that its text up to the literal is `command`, asks for the
  /// message, reads it and returns the tag.
  fileprivate func receiveAppend(_ command: String, size: Int) async throws -> String {
    guard let (tag, text) = await nextCommand() else {
      throw ScriptFailure(description: "connection ended, expected APPEND")
    }
    guard text == "\(command) {\(size)}" else {
      throw ScriptFailure(description: "expected \(command) {\(size)}, got \(text)")
    }
    try await send("+ go ahead")
    _ = try await readLiteral(size)
    return tag
  }

  /// Answers LOGOUT, failing when anything else comes first.
  fileprivate func answerLogout() async throws {
    guard let (tag, text) = await nextCommand(), text == "LOGOUT" else {
      throw ScriptFailure(description: "expected LOGOUT")
    }
    try await send("* BYE bye", "\(tag) OK done")
  }
}

/// Adding a message to a mailbox through the provider's session: the identifiers reported or
/// not, and refusals before and after the message. Two accounts on two servers in each test,
/// one failing while the other succeeds.
@Suite(.hangTimeLimit)
struct AppendSessionTests {
  @Test func theNewUIDIsReportedOrNotAndARefusalBeforeTheMessageEndsTheSession() async throws {
    let (file, size) = try messageFile()
    defer { try? FileManager.default.removeItem(at: file) }
    let alice = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: "IMAP4rev1 UIDPLUS")
      let first = try await connection.receiveAppend(
        "APPEND \"Sent\" (\\Seen) \"28-May-2026 20:26:40 +0000\"", size: size)
      try await connection.send("\(first) OK [APPENDUID 7 12] appended")
      let second = try await connection.receiveAppend("APPEND \"Sent\"", size: size)
      try await connection.send("\(second) OK appended")
      try await connection.answerLogout()
    }
    let bob = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn()
      guard let (tag, text) = await connection.nextCommand(), text.hasPrefix("APPEND \"Archive\"")
      else { throw ScriptFailure(description: "expected APPEND") }
      try await connection.send("\(tag) NO [TRYCREATE] no such mailbox")
      // The client gives up on the command and closes the connection.
      if let next = await connection.nextCommand() {
        throw ScriptFailure(description: "expected the connection to close, got \(next.text)")
      }
    }
    let aliceSession = try await alice.provider().openSession()
    let bobSession = try await bob.provider().openSession()

    let reported = try await aliceSession.appendMessage(
      from: file, to: "Sent", flags: [.seen],
      receivedDate: Date(timeIntervalSince1970: 1_780_000_000))
    #expect(reported == .reported(validity: MailboxValidity(uidValidity: 7), uid: 12))
    await #expect {
      try await bobSession.appendMessage(
        from: file, to: "Archive", flags: [], receivedDate: nil)
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .mailboxNotFound && error?.mailbox == "Archive"
        && error?.sessionEnded == true && error?.reportedByServer == true
    }
    let unreported = try await aliceSession.appendMessage(
      from: file, to: "Sent", flags: [], receivedDate: nil)
    #expect(unreported == .notReported)

    await aliceSession.close()
    await bobSession.close()
    try await alice.result()
    try await bob.result()
  }

  @Test func aRefusalAfterTheMessageKeepsTheSession() async throws {
    let (file, size) = try messageFile()
    defer { try? FileManager.default.removeItem(at: file) }
    let alice = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: "IMAP4rev1 UIDPLUS")
      let tag = try await connection.receiveAppend("APPEND \"Sent\"", size: size)
      try await connection.send("\(tag) NO [OVERQUOTA] mailbox full")
      try await connection.answerLogout()
    }
    let bob = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: "IMAP4rev1 UIDPLUS")
      let tag = try await connection.receiveAppend("APPEND \"Sent\"", size: size)
      try await connection.send("\(tag) OK [APPENDUID 3 1] appended")
      try await connection.answerLogout()
    }
    let aliceSession = try await alice.provider().openSession()
    let bobSession = try await bob.provider().openSession()

    await #expect {
      try await aliceSession.appendMessage(from: file, to: "Sent", flags: [], receivedDate: nil)
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .permanent && error?.sessionEnded == false
        && error?.reportedByServer == true
    }
    #expect(
      try await bobSession.appendMessage(from: file, to: "Sent", flags: [], receivedDate: nil)
        == .reported(validity: MailboxValidity(uidValidity: 3), uid: 1))

    await aliceSession.close()
    await bobSession.close()
    try await alice.result()
    try await bob.result()
  }
}
