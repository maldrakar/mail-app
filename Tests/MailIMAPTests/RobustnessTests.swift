import Foundation
import MailModel
import Testing

@testable import MailIMAP

private let qresyncCapabilities = "IMAP4rev1 LITERAL+ ENABLE CONDSTORE QRESYNC"

/// Greets with QRESYNC, accepts LOGIN, ENABLE QRESYNC and EXAMINE INBOX.
private func qresyncPrelude(_ session: ServerSession) async throws {
  try await session.greet(qresyncCapabilities)
  try await session.acceptLogin(capabilities: qresyncCapabilities)
  let enable = try await session.expect("ENABLE QRESYNC")
  try await session.send(lines: "* ENABLED QRESYNC", "\(enable) OK enabled")
  try await session.acceptExamine()
}

/// A FETCH response with the header data except FLAGS (and UID when `uid` is nil).
private func headerDataWithoutFlags(sequence: Int, uid: Int?) -> String {
  "* \(sequence) FETCH (" + (uid.map { "UID \($0) " } ?? "")
    + "INTERNALDATE \"28-May-2026 12:00:00 +0000\" RFC822.SIZE 100 ENVELOPE "
    + envelope(recipients: 1) + " " + headerTail + ")\r\n"
}

private func collectHeaders(_ connection: IMAPConnection) async throws -> [MessageHeader] {
  try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
    var all: [MessageHeader] = []
    for try await header in stream { all.append(header.header) }
    return all
  }
}

@Suite(.timeLimit(.minutes(1))) struct StreamMisuseTests {
  /// Two tasks reading one stream used to trap inside swift-nio ("only allow a single
  /// Iterator"); the second is now refused and the first finishes normally.
  @Test func aSecondReaderOfOneStreamIsRefused() async throws {
    let release = Gate()
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 1:* ", prefix: true)
      await release.wait()
      try await session.send(
        (1...3).map { headerResponse(sequence: $0, uid: $0, envelope: envelope(recipients: 1)) }
          .joined() + "\(tag) OK done\r\n")
      try await session.acceptExamine()
      try await session.drain()
    }
    let connection = try await openInbox(server)
    let count = try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
      try await withThrowingTaskGroup(of: Int.self) { group in
        group.addTask {
          var count = 0
          for try await _ in stream { count += 1 }
          return count
        }
        // Wait until the first reader is waiting for the server, which has sent nothing yet.
        await connection.untilReadingStream()
        await #expect(throws: IMAPError.streamReadConcurrently) {
          for try await _ in stream {}
        }
        release.open()
        return try await group.next() ?? 0
      }
    }
    #expect(count == 3)
    _ = try await connection.examine("INBOX")
    await connection.close()
    try await server.result()
  }
}

@Suite(.timeLimit(.minutes(1))) struct RefusedCallsChangeNothingTests {
  @Test func anExamineRefusedDuringAStreamKeepsTheSelection() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 1:* ", prefix: true)
      try await session.send(lines: "\(tag) OK done")
      try await session.drain()
    }
    let connection = try await openInbox(server)
    try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
      await #expect(throws: IMAPError.commandInProgress) { try await connection.examine("Other") }
      #expect(await connection.selectedMailbox?.path == "INBOX")
      for try await _ in stream {}
    }
    #expect(await connection.selectedMailbox?.path == "INBOX")
    await connection.close()
    try await server.result()
  }

  @Test func aFirstExamineRefusedWhileListRunsStillEnablesQResyncLater() async throws {
    let listReceived = Gate()
    let answerList = Gate()
    let server = try await ScriptedServer.start { session in
      try await session.greet(qresyncCapabilities)
      try await session.acceptLogin(capabilities: qresyncCapabilities)
      let list = try await session.expect("LIST ", prefix: true)
      listReceived.open()
      await answerList.wait()
      try await session.send(lines: "* LIST () \"/\" INBOX", "\(list) OK done")
      let enable = try await session.expect("ENABLE QRESYNC")
      try await session.send(lines: "* ENABLED QRESYNC", "\(enable) OK enabled")
      try await session.acceptExamine()
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(server.configuration())
    try await connection.authenticate(.password(username: "alice", password: "secret"))
    let listing = Task { try await connection.listMailboxes() }
    await listReceived.wait()
    await #expect(throws: IMAPError.commandInProgress) { try await connection.examine("INBOX") }
    answerList.open()
    _ = try await listing.value
    _ = try await connection.examine("INBOX")
    #expect(await connection.reportsVanished)
    await connection.close()
    try await server.result()
  }

  @Test func logoutDuringAStreamIsRefusedAndLeavesTheStreamRunning() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 1:* ", prefix: true)
      try await session.send(
        headerResponse(sequence: 1, uid: 1, envelope: envelope(recipients: 1))
          + "\(tag) OK done\r\n")
      let logout = try await session.expect("LOGOUT")
      try await session.send(lines: "* BYE bye", "\(logout) OK done")
      try await session.drain()
    }
    let connection = try await openInbox(server)
    let count = try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
      await #expect(throws: IMAPError.commandInProgress) { try await connection.logout() }
      var count = 0
      for try await _ in stream { count += 1 }
      return count
    }
    #expect(count == 1)
    try await connection.logout()
    await #expect(throws: IMAPError.connectionUnavailable(reason: "logged out")) {
      try await connection.examine("INBOX")
    }
    try await server.result()
  }
}

@Suite(.timeLimit(.minutes(1))) struct ArgumentTests {
  @Test func aModSequenceAboveInt64MaxIsRefused() async throws {
    let server = try await ScriptedServer.start { session in
      try await qresyncPrelude(session)
      try await session.acceptExamine()
      try await session.drain()
    }
    let connection = try await openInbox(server)
    await #expect(throws: IMAPError.self) {
      try await connection.fetchChanges(since: UInt64(Int64.max) + 1) { stream in
        for try await _ in stream {}
      }
    }
    await #expect {
      try await connection.fetchChanges(since: .max) { _ in }
    } throws: { error in
      guard case IMAPError.invalidArgument = error else { return false }
      return true
    }
    // Nothing was sent; the connection is fine.
    _ = try await connection.examine("INBOX")
    await connection.close()
    try await server.result()
  }

  @Test(arguments: [UInt32(0), UInt32.max]) func aBodyUIDThatIsNotOneMessageIsRefused(uid: UInt32)
    async throws
  {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      try await session.acceptExamine()
      try await session.drain()
    }
    let connection = try await openInbox(server)
    await #expect {
      try await connection.fetchBody(uid: uid) { _ in }
    } throws: { error in
      guard case IMAPError.invalidArgument = error else { return false }
      return true
    }
    _ = try await connection.examine("INBOX")
    await connection.close()
    try await server.result()
  }

  static let wrongBodies: [String] = [
    "* 1 FETCH (UID 9 BODY[] {5}\r\nhello)\r\n",  // another message's body
    "* 1 FETCH (BODY[] {5}\r\nhello UID 9)\r\n",  // its UID after the body
    "* 1 FETCH (BODY[] {5}\r\nhello)\r\n",  // no UID at all
  ]

  @Test(arguments: wrongBodies) func aBodyForAnotherUIDIsAProtocolViolation(response: String)
    async throws
  {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 5 (UID BODY.PEEK[])")
      try? await session.send(response + "\(tag) OK done\r\n")
      try? await session.drain()
    }
    let connection = try await openInbox(server)
    await #expect {
      try await connection.fetchBody(uid: 5) { stream in
        for try await _ in stream {}
      }
    } throws: { error in
      guard case IMAPError.protocolViolation = error else { return false }
      return true
    }
    await connection.close()  // already closed after the violation; not when this test fails
    try await server.result()
  }

  @Test func anUnsolicitedFetchDuringABodyFetchIsIgnored() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 5 (UID BODY.PEEK[])")
      try await session.send(
        "* 2 FETCH (UID 9 FLAGS (\\Seen))\r\n* 1 FETCH (UID 5 BODY[] {5}\r\nhello)\r\n"
          + "\(tag) OK done\r\n")
      try await session.drain()
    }
    let connection = try await openInbox(server)
    let body = try await connection.fetchBody(uid: 5) { stream in
      var data = Data()
      for try await chunk in stream { data += chunk }
      return data
    }
    #expect(body == Data("hello".utf8))
    await connection.close()
    try await server.result()
  }
}

@Suite(.timeLimit(.minutes(1))) struct SplitFetchResponseTests {
  private func fetch(_ responses: String) async throws -> [MessageHeader] {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 1:* ", prefix: true)
      try await session.send(responses + "\(tag) OK done\r\n")
      try await session.drain()
    }
    let connection = try await openInbox(server)
    let headers: [MessageHeader]
    do {
      headers = try await collectHeaders(connection)
    } catch {
      await connection.close()
      try? await server.result()
      throw error
    }
    await connection.close()
    try await server.result()
    return headers
  }

  @Test func flagsFirstThenTheRest() async throws {
    let headers = try await fetch(
      "* 1 FETCH (UID 7 FLAGS (\\Seen))\r\n" + headerDataWithoutFlags(sequence: 1, uid: 7))
    #expect(headers.map(\.uid) == [7])
    #expect(headers.first?.flags == [.seen])
    #expect(headers.first?.subject == "Hi")
  }

  @Test func theRestFirstThenFlagsWithoutUID() async throws {
    let headers = try await fetch(
      headerDataWithoutFlags(sequence: 1, uid: 7) + "* 1 FETCH (FLAGS (\\Flagged))\r\n")
    #expect(headers.map(\.uid) == [7])
    #expect(headers.first?.flags == [.flagged])
  }

  @Test func interleavedWithAnotherMessage() async throws {
    let headers = try await fetch(
      "* 1 FETCH (UID 1 FLAGS (\\Seen))\r\n"
        + headerResponse(sequence: 2, uid: 2, envelope: envelope(recipients: 1))
        + headerDataWithoutFlags(sequence: 1, uid: 1))
    #expect(headers.map(\.uid) == [2, 1])
  }

  @Test func unsolicitedFlagUpdatesAreIgnored() async throws {
    let headers = try await fetch(
      "* 5 FETCH (UID 50 FLAGS ())\r\n* 6 FETCH (FLAGS (\\Seen))\r\n"
        + headerResponse(sequence: 1, uid: 1, envelope: envelope(recipients: 1))
        + "* 1 FETCH (UID 1 FLAGS (\\Deleted))\r\n")
    #expect(headers.map(\.uid) == [1])
  }

  /// An error about that message's data, naming it (the provider recovers from it per message),
  /// not a protocol violation of the whole fetch.
  @Test func anIncompleteMessageAtTheEndIsUnreadableDataNamingIt() async throws {
    await #expect(
      throws: IMAPError.unreadableMessageData(
        uid: 3, detail: "its FETCH data is incomplete at the end of the command")
    ) {
      _ = try await fetch(
        headerResponse(sequence: 1, uid: 1, envelope: envelope(recipients: 1))
          + "* 2 FETCH (UID 3 FLAGS () INTERNALDATE \"28-May-2026 12:00:00 +0000\" ENVELOPE "
          + envelope(recipients: 1) + ")\r\n")
    }
  }

  /// A BODYSTRUCTURE the parser cannot read (a non-numeric size here) still counts as arrived:
  /// the message is delivered without a structure, and the command ends normally.
  @Test func anUnparseableBodyStructureIsDeliveredWithoutAStructure() async throws {
    let server = try await ScriptedServer.start { session in
      try await prelude(session)
      let tag = try await session.expect("UID FETCH 1:* ", prefix: true)
      try await session.send(
        headerResponse(sequence: 1, uid: 1, envelope: envelope(recipients: 1))
          + "* 2 FETCH (UID 2 FLAGS () INTERNALDATE \"28-May-2026 12:00:00 +0000\" RFC822.SIZE 100 "
          + "ENVELOPE " + envelope(recipients: 1) + " " + Self.unparseableStructure + " "
          + "BODY[HEADER.FIELDS (REFERENCES)] {2}\r\n\r\n)\r\n"
          + headerResponse(sequence: 3, uid: 3, envelope: envelope(recipients: 1))
          + "\(tag) OK done\r\n")
      let next = try await session.expect("UID FETCH 1:* (UID)")
      try await session.send(lines: "* 1 FETCH (UID 1)", "* 2 FETCH (UID 2)", "\(next) OK done")
      try await session.drain()
    }
    let connection = try await openInbox(server)
    let headers = try await collectHeaders(connection)
    #expect(headers.map(\.uid) == [1, 2, 3])
    #expect(headers.map { $0.bodyStructure != nil } == [true, false, true])
    let odd = try #require(headers.dropFirst().first)
    #expect(odd.flags == [])
    #expect(odd.size == 100)
    #expect(odd.subject == "Hi")
    #expect(odd.to.map(\.address) == ["r0@example.test"])
    #expect(try await connection.allUIDs() == [1...2])
    await connection.close()
    try await server.result()
  }

  @Test func anUnparseableBodyStructureInASplitResponse() async throws {
    let headers = try await fetch(
      "* 1 FETCH (UID 7 FLAGS (\\Seen))\r\n"
        + "* 1 FETCH (UID 7 INTERNALDATE \"28-May-2026 12:00:00 +0000\" RFC822.SIZE 100 ENVELOPE "
        + envelope(recipients: 1) + " " + Self.unparseableStructure + " "
        + "BODY[HEADER.FIELDS (REFERENCES)] {2}\r\n\r\n)\r\n")
    #expect(headers.map(\.uid) == [7])
    #expect(headers.first?.flags == [.seen])
    #expect(headers.first?.subject == "Hi")
    #expect(headers.first?.bodyStructure == nil)
  }

  /// An EXPUNGE between two parts of a message moves its sequence number down, so a later part
  /// without a UID is merged by the new number; the expunged message's own partial data no longer
  /// matches any number.
  @Test func anExpungeRenumbersMessagesWaitingForTheirRest() async throws {
    let headers = try await fetch(
      "* 1 FETCH (UID 5 FLAGS ())\r\n"
        + "* 2 FETCH (UID 7 FLAGS (\\Seen))\r\n"
        + "* 1 EXPUNGE\r\n"
        + headerDataWithoutFlags(sequence: 1, uid: nil))
    #expect(headers.map(\.uid) == [7])
    #expect(headers.first?.flags == [.seen])
    #expect(headers.first?.subject == "Hi")
  }

  /// A BODYSTRUCTURE whose size is not a number, which the parser reports as invalid.
  private static let unparseableStructure =
    "BODYSTRUCTURE (\"TEXT\" \"PLAIN\" (\"CHARSET\" \"utf-8\") NIL NIL \"7BIT\" \"notanumber\" 1 "
    + "NIL NIL NIL NIL)"
}
