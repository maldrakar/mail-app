import MailModel
import MailProvider
import Testing

@testable import MailProviderIMAP

/// A server that moves in one step and removes chosen messages.
private let fullWrites = "IMAP4rev1 MOVE UIDPLUS"

extension ScriptedConnection {
  /// Answers SELECT of `mailbox` (read-write unless `readOnly`) with `count` messages.
  fileprivate func answerSelect(
    _ mailbox: String = "INBOX", count: Int, uidNext: Int? = nil, validity: Int = 42,
    readOnly: Bool = false
  ) async throws {
    let tag = try await expect("SELECT \"\(mailbox)\"")
    try await send("* \(count) EXISTS", "* OK [UIDVALIDITY \(validity)] UIDs valid")
    if let uidNext { try await send("* OK [UIDNEXT \(uidNext)] next") }
    try await send("\(tag) OK [\(readOnly ? "READ-ONLY" : "READ-WRITE")] done")
  }

  /// Answers one command starting with `command` with `answer` lines; the tag is put before
  /// the last line.
  fileprivate func answer(_ command: String, _ lines: String...) async throws {
    let tag = try await expect(command)
    for line in lines.dropLast() { try await send(line) }
    if let last = lines.last { try await send("\(tag) \(last)") }
  }

  /// Checks that the next command is LOGOUT (so nothing else was sent) and answers it.
  fileprivate func expectLogout() async throws {
    guard let next = await nextCommand() else {
      throw ScriptFailure(description: "connection ended, expected LOGOUT")
    }
    guard next.text == "LOGOUT" else {
      throw ScriptFailure(description: "expected LOGOUT, got \(next.text)")
    }
    try await send("* BYE bye", "\(next.tag) OK done")
  }
}

private let validity = MailboxValidity(uidValidity: 42)

/// The provider's writes against exact server behaviour: what is sent, and how each answer is
/// classified for the layer that will queue changes.
@Suite(.hangTimeLimit)
struct WriteSessionTests {
  @Test func writeSupportFollowsTheServersCapabilities() async throws {
    for (capabilities, expected) in [
      (fullWrites, WriteSupport(move: .singleStep, removesChosenMessages: true)),
      ("IMAP4rev1 UIDPLUS", WriteSupport(move: .copyThenRemove, removesChosenMessages: true)),
      ("IMAP4rev1", WriteSupport(move: .copyThenRemove, removesChosenMessages: false)),
    ] {
      let server = try await ScriptedIMAPServer.start { connection in
        try await connection.signIn(capabilities: capabilities)
        try await connection.expectLogout()
      }
      let session = try await server.provider().openSession()
      #expect(session.writeSupport == expected, "\(capabilities)")
      await session.close()
      try await server.result()
    }
  }

  @Test func aFlagChangeSelectsThenAddsAndRemovesBelowUIDNEXT() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: fullWrites)
      try await connection.answerSelect(count: 4, uidNext: 6)
      try await connection.answer("UID STORE 2:3,5 +FLAGS.SILENT (\\Seen $Done)", "OK stored")
      try await connection.answer("UID STORE 2:3,5 -FLAGS.SILENT (\\Flagged)", "OK stored")
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    // UIDs at or above UIDNEXT are left out: a range up to `*` is never sent.
    try await session.changeFlags(
      in: "inbox", validity: validity, uids: [2...3, 5...UInt32.max],
      FlagEdit(addFlags: .seen, removeFlags: .flagged, addKeywords: ["$Done"]))
    await session.close()
    try await server.result()
  }

  @Test func withoutUIDNEXTTheExistingUIDsAreListedFirst() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: fullWrites)
      try await connection.answerSelect(count: 2)
      try await connection.answer(
        "UID FETCH ", "* 1 FETCH (UID 4)", "* 2 FETCH (UID 9)", "OK done")
      try await connection.answer("UID STORE 4,9 +FLAGS.SILENT (\\Seen)", "OK stored")
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    try await session.changeFlags(
      in: "INBOX", validity: validity, uids: [3...UInt32.max], FlagEdit(addFlags: .seen))
    await session.close()
    try await server.result()
  }

  @Test func requestsThatCannotBeSentSendNothing() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: fullWrites)
      // An empty mailbox: SELECT, then nothing.
      try await connection.answerSelect(count: 0, uidNext: 1)
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    let refused: [FlagEdit] = [
      FlagEdit(addFlags: .seen, removeFlags: [.seen, .flagged]),
      FlagEdit(addKeywords: ["Work"], removeKeywords: ["work"]),
      FlagEdit(addKeywords: ["two words"]),
      FlagEdit(removeKeywords: ["\\Seen"]),
    ]
    for change in refused {
      await #expect {
        try await session.changeFlags(in: "INBOX", validity: validity, uids: [1...1], change)
      } throws: { error in
        (error as? MailProviderError)?.kind == .invalidRequest
      }
    }
    await #expect {
      _ = try await session.moveMessages(
        in: "INBOX", validity: validity, uids: [1...1], to: "inbox")
    } throws: { error in
      (error as? MailProviderError)?.kind == .invalidRequest
    }
    // Nothing to do: no command at all.
    try await session.changeFlags(
      in: "INBOX", validity: validity, uids: [], FlagEdit(addFlags: .seen))
    try await session.changeFlags(in: "INBOX", validity: validity, uids: [1...1], FlagEdit())
    try await session.removeMessages(in: "INBOX", validity: validity, uids: [])
    #expect(
      try await session.copyMessages(in: "INBOX", validity: validity, uids: [], to: "Archive")
        == .notReported)
    // The mailbox is empty: SELECT only.
    try await session.removeMessages(in: "INBOX", validity: validity, uids: .all)
    #expect(session.isUsable)
    await session.close()
    try await server.result()
  }

  @Test func aStaleValidityIsRefusedBeforeAnyWrite() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: fullWrites)
      try await connection.answerSelect(count: 3, uidNext: 4, validity: 43)
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    await #expect {
      _ = try await session.moveMessages(
        in: "INBOX", validity: validity, uids: [1...3], to: "Archive")
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .mailboxReset && error?.sessionEnded == false
    }
    #expect(session.isUsable)
    await session.close()
    try await server.result()
  }

  @Test func aMailboxOpenedReadOnlyIsARefusalByTheServer() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: fullWrites)
      try await connection.answerSelect(count: 3, uidNext: 4, readOnly: true)
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    await #expect {
      try await session.removeMessages(in: "INBOX", validity: validity, uids: [1...3])
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .permanent && error?.reportedByServer == true
        && error?.sessionEnded == false
        && error?.detail.hasPrefix(ErrorClassification.serverErrorPrefix) == true
    }
    await session.close()
    try await server.result()
  }

  @Test func aMoveInOneStepReportsTheNewUIDs() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: fullWrites)
      try await connection.answerSelect(count: 3, uidNext: 4)
      try await connection.answer(
        "UID MOVE 1:3 \"Archive\"", "* OK [COPYUID 9 1:2 20:21] moved", "* 1 EXPUNGE",
        "* 1 EXPUNGE", "OK moved")
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    let result = try await session.moveMessages(
      in: "INBOX", validity: validity, uids: [1...3], to: "Archive")
    #expect(
      result
        == MoveResult(
          newUIDs: .reported(validity: MailboxValidity(uidValidity: 9), uids: [1: 20, 2: 21]),
          sources: .removed))
    await session.close()
    try await server.result()
  }

  @Test func aMoveByCopyRemovesOnlyTheCopiedMessages() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: "IMAP4rev1 UIDPLUS")
      try await connection.answerSelect(count: 4, uidNext: 5)
      // UID 3 was gone: the server copied 1, 2 and 4.
      try await connection.answer("UID COPY 1:4 \"Archive\"", "OK [COPYUID 9 1:2,4 7:9] copied")
      try await connection.answer("UID STORE 1:2,4 +FLAGS.SILENT (\\Deleted)", "OK stored")
      try await connection.answer("UID EXPUNGE 1:2,4", "* 1 EXPUNGE", "OK expunged")
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    let result = try await session.moveMessages(
      in: "INBOX", validity: validity, uids: [1...4], to: "Archive")
    #expect(
      result
        == MoveResult(
          newUIDs: .reported(validity: MailboxValidity(uidValidity: 9), uids: [1: 7, 2: 8, 4: 9]),
          sources: .removed))
    await session.close()
    try await server.result()
  }

  /// A COPYUID that names fewer sources than were asked for, all of which existed: only the
  /// named ones are marked and removed; the other stays untouched in the source.
  @Test func aMoveByCopyRemovesOnlyTheSourcesTheCOPYUIDNames() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: "IMAP4rev1 UIDPLUS")
      try await connection.answerSelect(count: 4, uidNext: 5)
      try await connection.answer("UID COPY 3:4 \"Archive\"", "OK [COPYUID 77 3 10] copied")
      try await connection.answer("UID STORE 3 +FLAGS.SILENT (\\Deleted)", "OK stored")
      try await connection.answer("UID EXPUNGE 3", "* 3 EXPUNGE", "OK expunged")
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    let result = try await session.moveMessages(
      in: "INBOX", validity: validity, uids: [3...4], to: "Archive")
    #expect(
      result
        == MoveResult(
          newUIDs: .reported(validity: MailboxValidity(uidValidity: 77), uids: [3: 10]),
          sources: .removed))
    await session.close()
    try await server.result()
  }

  /// A server with UIDPLUS but no MOVE answers the copy without a COPYUID, or with one that does
  /// not add up (a source never asked for; fewer new UIDs than sources): nothing proves where
  /// any message went, so nothing is marked or removed (record 0020, proof before removal).
  @Test(arguments: [
    "OK copied",
    "OK [COPYUID 77 3,9 10:11] copied",
    "OK [COPYUID 77 3:4 10] copied",
  ])
  func aMoveByCopyWithoutProofLeavesItsSourcesUntouched(copyAnswer: String) async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: "IMAP4rev1 UIDPLUS")
      try await connection.answerSelect(count: 4, uidNext: 5)
      try await connection.answer("UID COPY 3:4 \"Archive\"", copyAnswer)
      // No STORE, no EXPUNGE: the next command is LOGOUT.
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    let result = try await session.moveMessages(
      in: "INBOX", validity: validity, uids: [3...4], to: "Archive")
    #expect(result == MoveResult(newUIDs: .notReported, sources: .untouched))
    #expect(session.isUsable)
    await session.close()
    try await server.result()
  }

  /// Without UIDPLUS a move by copy cannot prove anything (a COPYUID sent anyway is not
  /// relied on) and cannot remove chosen messages: it copies and leaves the sources untouched,
  /// not even marked deleted.
  @Test(arguments: ["OK copied", "OK [COPYUID 9 1:2 5:6] copied"])
  func withoutUIDPLUSAMoveLeavesItsSourcesUntouched(copyAnswer: String) async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: "IMAP4rev1")
      try await connection.answerSelect(count: 2, uidNext: 3)
      try await connection.answer("UID COPY 1:2 \"Archive\"", copyAnswer)
      // No STORE, and never a plain EXPUNGE: the next command is LOGOUT.
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    let result = try await session.moveMessages(
      in: "INBOX", validity: validity, uids: [1...2], to: "Archive")
    #expect(result == MoveResult(newUIDs: .notReported, sources: .untouched))
    await session.close()
    try await server.result()
  }

  @Test func withoutUIDPLUSARemovalMarksAndIsUnsupported() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: "IMAP4rev1")
      try await connection.answerSelect(count: 2, uidNext: 3)
      try await connection.answer("UID STORE 2 +FLAGS.SILENT (\\Deleted)", "OK stored")
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    await #expect {
      try await session.removeMessages(in: "INBOX", validity: validity, uids: [2...2])
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .unsupported && error?.sessionEnded == false
        && error?.reportedByServer == false
    }
    await session.close()
    try await server.result()
  }

  @Test func aRemovalMarksThenExpungesTheChosenMessages() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: fullWrites)
      try await connection.answerSelect(count: 5, uidNext: 6)
      try await connection.answer("UID STORE 2,4 +FLAGS.SILENT (\\Deleted)", "OK stored")
      try await connection.answer("UID EXPUNGE 2,4", "* 2 EXPUNGE", "* 3 EXPUNGE", "OK done")
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    try await session.removeMessages(in: "INBOX", validity: validity, uids: [2...2, 4...4])
    await session.close()
    try await server.result()
  }

  @Test func aCopyOpensTheSourceReadOnly() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: fullWrites)
      try await connection.answerExamine(count: 3)
      try await connection.answer("UID COPY 2 \"Archive\"", "OK [COPYUID 9 2 5] copied")
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    let copied = try await session.copyMessages(
      in: "INBOX", validity: validity, uids: [2...2], to: "Archive")
    #expect(copied == .reported(validity: MailboxValidity(uidValidity: 9), uids: [2: 5]))
    await session.close()
    try await server.result()
  }

  @Test func aMissingTargetIsAMailboxNotFoundNamingTheTarget() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: fullWrites)
      try await connection.answerSelect(count: 1, uidNext: 2)
      try await connection.answer("UID MOVE 1 \"Nowhere\"", "NO [TRYCREATE] Mailbox doesn't exist")
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    await #expect {
      _ = try await session.moveMessages(
        in: "INBOX", validity: validity, uids: [1...1], to: "Nowhere")
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .mailboxNotFound && error?.mailbox == "Nowhere"
        && error?.reportedByServer == true && error?.sessionEnded == false
    }
    #expect(session.isUsable)
    await session.close()
    try await server.result()
  }

  @Test func aMissingSourceIsAMailboxNotFoundNamingTheSource() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: fullWrites)
      try await connection.answer("SELECT \"Gone\"", "NO [NONEXISTENT] Mailbox doesn't exist")
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    await #expect {
      _ = try await session.moveMessages(in: "Gone", validity: validity, uids: [1...1], to: "INBOX")
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .mailboxNotFound && error?.mailbox == "Gone"
        && error?.reportedByServer == true
    }
    await session.close()
    try await server.result()
  }

  @Test(arguments: [
    "NO [OVERQUOTA] Quota exceeded", "NO [NOPERM] Permission denied", "NO Refused",
    "BAD Syntax error",
  ])
  func aRefusalIsPermanent(answer: String) async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: fullWrites)
      try await connection.answerExamine(count: 1)
      try await connection.answer("UID COPY 1 \"Archive\"", answer)
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    await #expect {
      _ = try await session.copyMessages(
        in: "INBOX", validity: validity, uids: [1...1], to: "Archive")
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .permanent && error?.reportedByServer == true
        && error?.sessionEnded == false && error?.mailbox == nil
    }
    #expect(session.isUsable)
    await session.close()
    try await server.result()
  }

  @Test func anExpungeIssuedRefusalMayPass() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: fullWrites)
      try await connection.answerSelect(count: 1, uidNext: 2)
      try await connection.answer(
        "UID STORE 1 +FLAGS.SILENT (\\Seen)", "NO [EXPUNGEISSUED] Some messages were expunged")
      try await connection.expectLogout()
    }
    let session = try await server.provider().openSession()
    await #expect {
      try await session.changeFlags(
        in: "INBOX", validity: validity, uids: [1...1], FlagEdit(addFlags: .seen))
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .transient && error?.reportedByServer == true
        && error?.sessionEnded == false
    }
    await session.close()
    try await server.result()
  }

  @Test func aLostAnswerEndsTheSessionAndMayPass() async throws {
    let server = try await ScriptedIMAPServer.start { connection in
      try await connection.signIn(capabilities: fullWrites)
      try await connection.answerSelect(count: 1, uidNext: 2)
      try await connection.expect("UID MOVE 1 \"Archive\"")
      // The server moved the message, then the connection dropped: returning closes it.
    }
    let session = try await server.provider().openSession()
    await #expect {
      _ = try await session.moveMessages(
        in: "INBOX", validity: validity, uids: [1...1], to: "Archive")
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .transient && error?.sessionEnded == true
        && error?.reportedByServer == false
    }
    #expect(!session.isUsable)
    await session.close()
    try await server.result()
  }
}
