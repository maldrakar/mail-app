import MailModel
import MailProvider
import MailProviderTestSupport
import Testing

/// The fake's operations that change messages, and its scripted failures between their steps.
@Suite(.timeLimit(.minutes(1)))
struct FakeMailServerWriteTests {
  private static let lostAnswer = MailProviderError(
    .transient, "the connection was closed", sessionEnded: true)

  private func open(_ server: FakeMailServer) async throws -> (
    any MailProviderSession, MailboxValidity
  ) {
    let session = try await FakeMailProvider(server: server).openSession()
    return (session, try await session.status(of: "INBOX").validity)
  }

  @Test func flagsAreAddedAndRemovedWithoutReplacingTheOthers() async throws {
    let server = FakeMailServer()
    server.appendMessages(3, to: "INBOX")
    server.setFlags([.answered], keywords: ["Old"], uid: 2, in: "INBOX")
    let (session, validity) = try await open(server)
    let before = try await session.status(of: "INBOX").changeCursor
    try await session.changeFlags(
      in: "INBOX", validity: validity, uids: [2...9],
      FlagEdit(addFlags: .seen, removeFlags: .answered, addKeywords: ["New"]))
    #expect(server.header(uid: 2, in: "INBOX")?.flags == [.seen])
    #expect(server.header(uid: 2, in: "INBOX")?.keywords == ["Old", "New"])
    #expect(server.header(uid: 3, in: "INBOX")?.flags == [.seen])
    #expect(server.header(uid: 1, in: "INBOX")?.flags == [])
    #expect(try await session.status(of: "INBOX").changeCursor != before)
    await #expect {
      try await session.changeFlags(
        in: "INBOX", validity: validity, uids: [1...1],
        FlagEdit(addFlags: .seen, removeFlags: .seen))
    } throws: { ($0 as? MailProviderError)?.kind == .invalidRequest }
    await #expect {
      try await session.changeFlags(
        in: "INBOX", validity: MailboxValidity(uidValidity: 1), uids: [1...1],
        FlagEdit(addFlags: .seen))
    } throws: { ($0 as? MailProviderError)?.kind == .mailboxReset }
    await session.close()
  }

  @Test(arguments: [
    WriteSupport(move: .singleStep, removesChosenMessages: true),
    WriteSupport(move: .copyThenRemove, removesChosenMessages: true),
  ])
  func aMoveReportsTheNewUIDs(support: WriteSupport) async throws {
    let server = FakeMailServer()
    server.setWriteSupport(support)
    server.appendMessages(3, to: "INBOX")
    server.appendMessages(1, to: "Archive")
    let (session, validity) = try await open(server)
    #expect(session.writeSupport == support)
    let result = try await session.moveMessages(
      in: "INBOX", validity: validity, uids: [1...1, 3...7], to: "Archive")
    let archive = try #require(server.status(of: "Archive"))
    #expect(
      result
        == MoveResult(
          newUIDs: .reported(validity: archive.validity, uids: [1: 2, 3: 3]), sources: .removed))
    #expect(server.uids(in: "Archive") == [1...3])
    #expect(server.uids(in: "INBOX") == [2...2])
    await session.close()
  }

  /// Without a report of the new UIDs (no chosen removals, as without UIDPLUS; or a server set
  /// not to report), a move by copy copies and leaves its sources untouched: not marked, not
  /// removed.
  @Test(arguments: [false, true])
  func aMoveByCopyWithoutAReportLeavesTheSourcesUntouched(removesChosen: Bool) async throws {
    let server = FakeMailServer()
    server.setWriteSupport(
      WriteSupport(move: .copyThenRemove, removesChosenMessages: removesChosen))
    server.setReportsNewUIDs(!removesChosen)
    server.appendMessages(2, to: "INBOX")
    let (session, validity) = try await open(server)
    let result = try await session.moveMessages(
      in: "INBOX", validity: validity, uids: [1...2], to: "Archive")
    #expect(result == MoveResult(newUIDs: .notReported, sources: .untouched))
    #expect(server.uids(in: "Archive") == [1...2])
    #expect(server.uids(in: "INBOX") == [1...2])
    #expect(server.header(uid: 1, in: "INBOX")?.flags == [])
    #expect(server.header(uid: 2, in: "INBOX")?.flags == [])
    await session.close()
  }

  @Test func newUIDsMayGoUnreported() async throws {
    let server = FakeMailServer()
    server.setReportsNewUIDs(false)
    server.appendMessages(2, to: "INBOX")
    let (session, validity) = try await open(server)
    let copied = try await session.copyMessages(
      in: "INBOX", validity: validity, uids: [1...2], to: "Archive")
    #expect(copied == .notReported)
    #expect(server.uids(in: "Archive") == [1...2])
    #expect(server.uids(in: "INBOX") == [1...2])
    await session.close()
  }

  /// As over IMAP, where no COPYUID can name an empty set: copying or moving only messages that
  /// no longer exist reports nothing.
  @Test func copyingNothingReportsNothing() async throws {
    let server = FakeMailServer()
    server.appendMessages(2, to: "INBOX")
    server.appendMessages(1, to: "Archive")
    let (session, validity) = try await open(server)
    let copied = try await session.copyMessages(
      in: "INBOX", validity: validity, uids: [5...6], to: "Archive")
    #expect(copied == .notReported)
    let moved = try await session.moveMessages(
      in: "INBOX", validity: validity, uids: [5...6], to: "Archive")
    #expect(moved == MoveResult(newUIDs: .notReported, sources: .removed))
    #expect(server.uids(in: "Archive") == [1...1])
    #expect(server.uids(in: "INBOX") == [1...2])
    await session.close()
  }

  @Test func aMissingMailboxIsNamed() async throws {
    let server = FakeMailServer()
    server.appendMessages(1, to: "INBOX")
    let (session, validity) = try await open(server)
    await #expect {
      _ = try await session.moveMessages(
        in: "INBOX", validity: validity, uids: [1...1], to: "Nowhere")
    } throws: {
      let error = $0 as? MailProviderError
      return error?.kind == .mailboxNotFound && error?.mailbox == "Nowhere"
    }
    await #expect {
      try await session.removeMessages(in: "Gone", validity: validity, uids: [1...1])
    } throws: {
      let error = $0 as? MailProviderError
      return error?.kind == .mailboxNotFound && error?.mailbox == "Gone"
    }
    #expect(server.uids(in: "INBOX") == [1...1])
    await session.close()
  }

  @Test func aRemovalWithoutChosenRemovalsMarksAndIsUnsupported() async throws {
    let server = FakeMailServer()
    server.setWriteSupport(WriteSupport(move: .copyThenRemove, removesChosenMessages: false))
    server.appendMessages(2, to: "INBOX")
    let (session, validity) = try await open(server)
    await #expect {
      try await session.removeMessages(in: "INBOX", validity: validity, uids: [2...2])
    } throws: {
      let error = $0 as? MailProviderError
      return error?.kind == .unsupported && error?.sessionEnded == false
    }
    #expect(server.uids(in: "INBOX") == [1...2])
    #expect(server.header(uid: 2, in: "INBOX")?.flags == [.deleted])
    #expect(session.isUsable)
    await session.close()
  }

  @Test func aLostAnswerFollowsTheWork() async throws {
    let server = FakeMailServer()
    server.appendMessages(2, to: "INBOX")
    server.loseAnswerNext(.moveMessages)
    let (session, validity) = try await open(server)
    await #expect {
      _ = try await session.moveMessages(
        in: "INBOX", validity: validity, uids: [1...2], to: "Archive")
    } throws: {
      let error = $0 as? MailProviderError
      return error?.kind == .transient && error?.sessionEnded == true
    }
    // The move happened; the session ended.
    #expect(server.uids(in: "INBOX").isEmpty)
    #expect(server.uids(in: "Archive") == [1...2])
    #expect(!session.isUsable)
    #expect(
      server.calls.contains(.moveMessages("INBOX", uids: [1...2], to: "Archive")))
  }

  /// A move by copy fails after each of its steps in turn: what the server holds shows which
  /// steps took effect.
  @Test(arguments: 0...3)
  func aMoveByCopyFailsBetweenItsSteps(steps: Int) async throws {
    let server = FakeMailServer()
    server.setWriteSupport(WriteSupport(move: .copyThenRemove, removesChosenMessages: true))
    server.appendMessages(2, to: "INBOX")
    server.failNext(.moveMessages, with: Self.lostAnswer, afterElements: steps)
    let (session, validity) = try await open(server)
    await #expect(throws: MailProviderError.self) {
      _ = try await session.moveMessages(
        in: "INBOX", validity: validity, uids: [1...2], to: "Archive")
    }
    #expect(server.uids(in: "Archive") == (steps >= 1 ? [1...2] : []))
    let marked = server.header(uid: 1, in: "INBOX")?.flags.contains(.deleted) == true
    #expect(marked == (steps == 2))
    #expect(server.uids(in: "INBOX") == (steps >= 3 ? [] : [1...2]))
  }

  @Test(arguments: 0...2)
  func aRemovalFailsBetweenItsSteps(steps: Int) async throws {
    let server = FakeMailServer()
    server.appendMessages(2, to: "INBOX")
    server.failNext(.removeMessages, with: Self.lostAnswer, afterElements: steps)
    let (session, validity) = try await open(server)
    await #expect(throws: MailProviderError.self) {
      try await session.removeMessages(in: "INBOX", validity: validity, uids: [1...1])
    }
    let marked = server.header(uid: 1, in: "INBOX")?.flags.contains(.deleted) == true
    #expect(marked == (steps == 1))
    #expect(server.uids(in: "INBOX") == (steps >= 2 ? [2...2] : [1...2]))
  }

  @Test func emptyRequestsAreNotCalls() async throws {
    let server = FakeMailServer()
    let (session, validity) = try await open(server)
    try await session.changeFlags(
      in: "INBOX", validity: validity, uids: [], FlagEdit(addFlags: .seen))
    try await session.removeMessages(in: "INBOX", validity: validity, uids: [])
    #expect(server.calls == [.openSession, .status("INBOX")])
    await session.close()
  }
}
