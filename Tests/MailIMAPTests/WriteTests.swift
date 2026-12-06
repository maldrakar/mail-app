import MailTransportTestSupport
import Testing

@testable import MailIMAP

/// Capabilities of a server that moves in one step and removes chosen messages.
private let writeCapabilities = "IMAP4rev1 LITERAL+ MOVE UIDPLUS"

/// Greets, accepts LOGIN and SELECT INBOX (answered READ-WRITE).
private func selectPrelude(_ session: ServerSession, capabilities: String = writeCapabilities)
  async throws
{
  try await session.greet(capabilities)
  try await session.acceptLogin(capabilities: capabilities)
  let tag = try await session.expect("SELECT \"INBOX\"")
  try await session.send(
    lines: "* 3 EXISTS", "* OK [UIDVALIDITY 42] UIDs valid", "* OK [UIDNEXT 100] next",
    "\(tag) OK [READ-WRITE] done")
}

/// Connects, logs in and selects INBOX read-write.
private func selectInbox(_ server: ScriptedServer) async throws -> IMAPConnection {
  let connection = try await IMAPConnection.connect(
    server.configuration(), transport: PosixTransport(), clock: ManualClock().timeoutClock)
  try await connection.authenticate(.password(username: "alice", password: "secret"))
  let selected = try await connection.select("INBOX")
  #expect(!selected.isReadOnly)
  return connection
}

@Suite(.hangTimeLimit) struct SelectForWritingTests {
  @Test func selectOpensReadWriteAndReportsAReadOnlyAnswer() async throws {
    let server = try await ScriptedServer.start { session in
      try await selectPrelude(session)
      let tag = try await session.expect("SELECT \"Shared\"")
      try await session.send(
        lines: "* 0 EXISTS", "* OK [UIDVALIDITY 7] UIDs valid", "\(tag) OK [READ-ONLY] done")
      // The refused writes send nothing: the next command is this EXAMINE.
      try await session.acceptExamine()
      try await session.drain()
    }
    let connection = try await selectInbox(server)
    let shared = try await connection.select("Shared")
    #expect(
      shared
        == SelectedMailbox(
          path: "Shared", uidValidity: 7, uidNext: nil, highestModSequence: nil, messageCount: 0,
          isReadOnly: true))
    await #expect(throws: IMAPError.mailboxReadOnly("Shared")) {
      try await connection.storeFlags(.add, flags: .seen, uids: [1...2])
    }
    await #expect(throws: IMAPError.mailboxReadOnly("Shared")) {
      try await connection.moveMessages(uids: [1...2], to: "Archive")
    }
    await #expect(throws: IMAPError.mailboxReadOnly("Shared")) {
      try await connection.expunge(uids: [1...2])
    }
    let examined = try await connection.examine("INBOX")
    #expect(examined.isReadOnly)
    // A mailbox opened with EXAMINE is read-only too.
    await #expect(throws: IMAPError.mailboxReadOnly("INBOX")) {
      try await connection.storeFlags(.remove, flags: .seen, uids: [1...2])
    }
    await connection.close()
    try await server.result()
  }

  @Test func writesNeedASelectedMailbox() async throws {
    let server = try await ScriptedServer.start { session in
      try await session.greet(writeCapabilities)
      try await session.acceptLogin(capabilities: writeCapabilities)
      try await session.drain()
    }
    let connection = try await IMAPConnection.connect(
      server.configuration(), transport: PosixTransport(), clock: ManualClock().timeoutClock)
    try await connection.authenticate(.password(username: "alice", password: "secret"))
    await #expect(throws: IMAPError.noMailboxSelected) {
      try await connection.storeFlags(.add, flags: .seen, uids: [1...2])
    }
    await #expect(throws: IMAPError.noMailboxSelected) {
      try await connection.copyMessages(uids: [1...2], to: "Archive")
    }
    await connection.close()
    try await server.result()
  }
}

@Suite(.hangTimeLimit) struct StoreFlagsTests {
  @Test func addsAndRemovesSilentlyWithKeywords() async throws {
    let server = try await ScriptedServer.start { session in
      try await selectPrelude(session)
      var tag = try await session.expect(
        "UID STORE 1:3,7 +FLAGS.SILENT (\\Seen \\Flagged $Forwarded Work)")
      try await session.send(lines: "\(tag) OK stored")
      tag = try await session.expect("UID STORE 5 -FLAGS.SILENT (\\Answered \\Deleted \\Draft)")
      // An unsolicited update of another message does not disturb the command.
      try await session.send(lines: "* 2 FETCH (UID 9 FLAGS (\\Seen))", "\(tag) OK stored")
      try await session.drain()
    }
    let connection = try await selectInbox(server)
    try await connection.storeFlags(
      .add, flags: [.flagged, .seen], keywords: ["Work", "$Forwarded"], uids: [7...7, 1...3])
    try await connection.storeFlags(.remove, flags: [.deleted, .answered, .draft], uids: [5...5])
    await connection.close()
    try await server.result()
  }

  @Test func manyRangesAreSentInSeveralCommands() async throws {
    // 201 single UIDs with gaps: 200 ranges in the first command, one in the second.
    let uids = (0..<201).map { UInt32(1 + 2 * $0) }
    let first = uids.prefix(200).map(String.init).joined(separator: ",")
    let server = try await ScriptedServer.start { session in
      try await selectPrelude(session)
      var tag = try await session.expect("UID STORE \(first) +FLAGS.SILENT (\\Seen)")
      try await session.send(lines: "\(tag) OK stored")
      tag = try await session.expect("UID STORE 401 +FLAGS.SILENT (\\Seen)")
      try await session.send(lines: "\(tag) OK stored")
      try await session.drain()
    }
    let connection = try await selectInbox(server)
    try await connection.storeFlags(.add, flags: .seen, uids: uids.map { $0...$0 })
    await connection.close()
    try await server.result()
  }

  @Test func invalidArgumentsAreRefusedBeforeAnythingIsSent() async throws {
    let server = try await ScriptedServer.start { session in
      try await selectPrelude(session)
      // The first command after the refusals.
      let tag = try await session.expect("UID STORE 1 +FLAGS.SILENT (\\Seen)")
      try await session.send(lines: "\(tag) OK stored")
      try await session.drain()
    }
    let connection = try await selectInbox(server)
    for keyword in ["two words", "\\Seen", "", "a(b"] {
      await #expect(throws: IMAPError.self) {
        try await connection.storeFlags(.add, flags: [], keywords: [keyword], uids: [1...1])
      }
    }
    await #expect(throws: IMAPError.invalidArgument("no flag to store")) {
      try await connection.storeFlags(.add, flags: [], uids: [1...1])
    }
    // `*` would match the highest UID even below the range.
    await #expect(throws: IMAPError.self) {
      try await connection.storeFlags(.add, flags: .seen, uids: [5...UInt32.max])
    }
    await #expect(throws: IMAPError.self) {
      try await connection.storeFlags(.add, flags: .seen, uids: [])
    }
    await #expect(throws: IMAPError.self) {
      try await connection.copyMessages(uids: [0...3], to: "Archive")
    }
    try await connection.storeFlags(.add, flags: .seen, uids: [1...1])
    #expect(IMAPConnection.canSendKeyword("$Forwarded"))
    #expect(!IMAPConnection.canSendKeyword("\\Seen"))
    await connection.close()
    try await server.result()
  }

  @Test func aRefusalIsACommandFailure() async throws {
    let server = try await ScriptedServer.start { session in
      try await selectPrelude(session)
      let tag = try await session.expect("UID STORE 1 +FLAGS.SILENT (\\Seen)")
      try await session.send(lines: "\(tag) NO [OVERQUOTA] over quota")
      try await session.drain()
    }
    let connection = try await selectInbox(server)
    await #expect(
      throws: IMAPError.commandFailed(
        command: "UID STORE",
        response: ServerResponse(status: .no, code: "OVERQUOTA", text: "over quota"))
    ) {
      try await connection.storeFlags(.add, flags: .seen, uids: [1...1])
    }
    await connection.close()
    try await server.result()
  }
}

@Suite(.hangTimeLimit) struct CopyAndMoveTests {
  @Test func copyReadsCOPYUIDFromTheTaggedAnswer() async throws {
    let server = try await ScriptedServer.start { session in
      try await selectPrelude(session)
      var tag = try await session.expect("UID COPY 3:5 \"Archive\"")
      try await session.send(lines: "\(tag) OK [COPYUID 77 3:5 10:12] copied")
      tag = try await session.expect("UID COPY 3,5:6 \"Archive\"")
      // RFC 4315 lets the server list the UIDs in any order; the two lists pair up in the order
      // listed (6 became 20, 3 became 21, 5 became 22), not in ascending UID order.
      try await session.send(lines: "\(tag) OK [COPYUID 77 6,3,5 20,21,22] copied")
      try await session.drain()
    }
    let connection = try await selectInbox(server)
    let first = try await connection.copyMessages(uids: [3...5], to: "Archive")
    #expect(
      first == CopiedUIDs(destinationUIDValidity: 77, destinationUIDs: [3: 10, 4: 11, 5: 12]))
    let second = try await connection.copyMessages(uids: [3...3, 5...6], to: "Archive")
    #expect(
      second == CopiedUIDs(destinationUIDValidity: 77, destinationUIDs: [6: 20, 3: 21, 5: 22]))
    await connection.close()
    try await server.result()
  }

  @Test func moveReadsCOPYUIDFromAnUntaggedAnswer() async throws {
    let server = try await ScriptedServer.start { session in
      try await selectPrelude(session)
      let tag = try await session.expect("UID MOVE 1:2 \"Archive\"")
      try await session.send(
        lines: "* OK [COPYUID 77 1:2 30:31] moved", "* 1 EXPUNGE", "* 1 EXPUNGE",
        "\(tag) OK moved")
      try await session.drain()
    }
    let connection = try await selectInbox(server)
    let moved = try await connection.moveMessages(uids: [1...2], to: "Archive")
    #expect(moved == CopiedUIDs(destinationUIDValidity: 77, destinationUIDs: [1: 30, 2: 31]))
    await connection.close()
    try await server.result()
  }

  @Test func answersThatCannotBeTrustedReportNoUIDs() async throws {
    let answers = [
      "OK copied",  // no UIDPLUS
      "OK [COPYUID 77 3:4 10] copied",  // sets of different sizes
      "OK [COPYUID 77 3,9 10:11] copied",  // a source not requested
      "OK [COPYUID 77 1:5 10:14] copied",  // more than requested
    ]
    let server = try await ScriptedServer.start { session in
      try await selectPrelude(session)
      for answer in answers {
        let tag = try await session.expect("UID COPY 3:4 \"Archive\"")
        try await session.send(lines: "\(tag) \(answer)")
      }
      try await session.drain()
    }
    let connection = try await selectInbox(server)
    for answer in answers {
      let copied = try await connection.copyMessages(uids: [3...4], to: "Archive")
      #expect(copied == nil, "\(answer)")
    }
    await connection.close()
    try await server.result()
  }

  @Test func aMissingTargetIsAnsweredTRYCREATE() async throws {
    let server = try await ScriptedServer.start { session in
      try await selectPrelude(session)
      let tag = try await session.expect("UID MOVE 1 \"Nowhere\"")
      try await session.send(lines: "\(tag) NO [TRYCREATE] Mailbox doesn't exist: Nowhere")
      try await session.drain()
    }
    let connection = try await selectInbox(server)
    await #expect(
      throws: IMAPError.commandFailed(
        command: "UID MOVE",
        response: ServerResponse(
          status: .no, code: "TRYCREATE", text: "Mailbox doesn't exist: Nowhere"))
    ) {
      try await connection.moveMessages(uids: [1...1], to: "Nowhere")
    }
    await connection.close()
    try await server.result()
  }

  @Test func withoutMOVEOrUIDPLUSNothingIsSent() async throws {
    let server = try await ScriptedServer.start { session in
      try await selectPrelude(session, capabilities: "IMAP4rev1 LITERAL+")
      // The first command after the refusals.
      let tag = try await session.expect("UID COPY 1 \"Archive\"")
      try await session.send(lines: "\(tag) OK copied")
      try await session.drain()
    }
    let connection = try await selectInbox(server)
    #expect(await !connection.supportsMove)
    #expect(await !connection.supportsUIDPlus)
    await #expect(throws: IMAPError.self) {
      try await connection.moveMessages(uids: [1...1], to: "Archive")
    }
    await #expect(throws: IMAPError.self) {
      try await connection.expunge(uids: [1...1])
    }
    #expect(try await connection.copyMessages(uids: [1...1], to: "Archive") == nil)
    await connection.close()
    try await server.result()
  }
}

@Suite(.hangTimeLimit) struct ExpungeTests {
  @Test func onlyChosenMessagesAreExpunged() async throws {
    let server = try await ScriptedServer.start { session in
      try await selectPrelude(session)
      let tag = try await session.expect("UID EXPUNGE 4,6:7")
      try await session.send(lines: "* 2 EXPUNGE", "\(tag) OK expunged")
      try await session.drain()
    }
    let connection = try await selectInbox(server)
    try await connection.expunge(uids: [6...7, 4...4])
    await connection.close()
    try await server.result()
  }
}
