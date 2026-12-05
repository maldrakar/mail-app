import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Testing

@testable import MailSync

// MARK: - Support

/// A server with the standard mailboxes: three messages in the inbox (`<m1…3@example.test>`),
/// two in the archive.
private func operationServer(
  move: WriteSupport.Move = .singleStep, removesChosenMessages: Bool = true,
  mailboxes: [ProviderMailbox] = FakeMailServer.standardMailboxes
) -> FakeMailServer {
  let server = FakeMailServer(mailboxes: mailboxes)
  server.setWriteSupport(WriteSupport(move: move, removesChosenMessages: removesChosenMessages))
  server.appendMessages(3, to: "INBOX")
  if mailboxes.contains(where: { $0.path == "Archive" }) {
    server.append(FakeMailServer.sampleHeader(10), to: "Archive")
    server.append(FakeMailServer.sampleHeader(11), to: "Archive")
  }
  return server
}

/// An account of `harness` on `server`, synchronised once.
private func syncedAccount(
  _ harness: Harness, _ server: FakeMailServer, name: String = "alice", id: AccountID = AccountID()
) async throws -> Account {
  let account = try await harness.addAccount(name, server: server, id: id)
  try await harness.syncOnce(account)
  return account
}

private func mailboxID(_ database: MailDatabase, _ account: Account, _ path: String)
  async throws -> MailboxID
{
  try #require(try await database.mailboxes(of: account.id).first { $0.mailbox.path == path }).id
}

/// The stored message with `uid` in the mailbox at `path`.
private func stored(_ database: MailDatabase, _ account: Account, _ path: String, uid: UInt32)
  async throws -> Message
{
  let mailbox = try await mailboxID(database, account, path)
  let page = try await database.messages(in: mailbox, limit: 1000)
  return try #require(page.messages.first { $0.uid == uid }, "no UID \(uid) in \(path)")
}

/// The stored rows of the mailbox at `path`, moved rows without a UID there included, whose
/// Message-ID is that of ``FakeMailServer/sampleHeader(_:)`` with `index`.
private func rows(_ database: MailDatabase, _ account: Account, _ path: String, of index: Int)
  async throws -> [MessageID]
{
  let mailbox = try await mailboxID(database, account, path)
  return try await database.messages(in: mailbox, limit: 1000).messages
    .filter { $0.header.messageIDHeader == "<m\(index)@example.test>" }.map(\.id)
}

/// The Message-IDs of the messages the server holds in `path`, by UID.
private func messageIDs(_ server: FakeMailServer, _ path: String) -> [UInt32: String] {
  var result: [UInt32: String] = [:]
  for uid in server.uids(in: path).ascending {
    result[uid] = server.header(uid: uid, in: path)?.messageIDHeader ?? "-"
  }
  return result
}

/// The calls that change messages, in order.
private func writes(_ server: FakeMailServer) -> [FakeMailServer.Call] {
  server.calls.filter { call in
    switch call {
    case .changeFlags, .moveMessages, .copyMessages, .removeMessages: true
    default: false
    }
  }
}

private func moves(_ server: FakeMailServer) -> Int {
  server.calls.filter { if case .moveMessages = $0 { true } else { false } }.count
}

private func removals(_ server: FakeMailServer, in path: String) -> [MessageUIDSet] {
  server.calls.compactMap { call in
    if case .removeMessages(let mailbox, let uids) = call, mailbox == path { return uids }
    return nil
  }
}

/// Nothing is queued any more and nothing was undone.
private func expectAllSent(
  _ database: MailDatabase, _ account: Account, sourceLocation: SourceLocation = #_sourceLocation
) async throws {
  #expect(
    try await database.pendingOperations(of: account.id).isEmpty, "the queue",
    sourceLocation: sourceLocation)
  #expect(
    try await database.undoneActions(of: account.id).isEmpty, "undone actions",
    sourceLocation: sourceLocation)
}

private func refused(_ detail: String = "the server said no") -> MailProviderError {
  MailProviderError(.permanent, detail, sessionEnded: false, reportedByServer: true)
}

/// A folder for an on-disk store, removed by the test.
private struct StoreFolder {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent(
    "MailSyncOperations-\(UUID().uuidString)", isDirectory: true)

  init() throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  }

  var database: URL { url.appendingPathComponent("mail.sqlite") }

  func remove() { try? FileManager.default.removeItem(at: url) }
}

// MARK: - Sending

@Suite(.timeLimit(.minutes(1)))
struct OperationSendingTests {
  /// A pass that runs after the action and before it is sent shows the action, not the
  /// server's older state, and the action is still sent afterwards.
  @Test func aPassBetweenActionAndSendDoesNotUndoTheAction() async throws {
    let harness = try Harness()
    let server = operationServer()
    let account = try await syncedAccount(harness, server)
    let first = try await stored(harness.database, account, "INBOX", uid: 1)
    let second = try await stored(harness.database, account, "INBOX", uid: 2)
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.setFlag(.seen, true), on: [first.id])
    try await harness.database.record(.move(to: archive), on: [second.id])
    // Another client changes the message meanwhile.
    server.setFlags([.flagged], uid: 1, in: "INBOX")

    let syncer = try #require(await harness.engine.syncer(account.id))
    try await syncer.pass()
    #expect(writes(server).isEmpty)
    #expect(try await harness.database.message(first.id)?.header.flags == [.seen, .flagged])
    let moved = try #require(try await harness.database.message(second.id))
    #expect(moved.mailboxID == archive)
    #expect(moved.uid == nil)

    try await harness.syncOnce(account)
    #expect(server.header(uid: 1, in: "INBOX")?.flags == [.seen, .flagged])
    #expect(messageIDs(server, "Archive").values.sorted().contains("<m2@example.test>"))
    try await expectAllSent(harness.database, account)
    try await expectInSync(harness.database, account.id, server)
  }

  /// Flags go out as one addition or one removal of the flag acted on: another client's flag
  /// on the same message survives.
  @Test func flagsAreSentAsAdditionsAndRemovalsNeverAWholeSet() async throws {
    let harness = try Harness()
    let server = operationServer()
    server.setFlags([.flagged], uid: 3, in: "INBOX")
    let account = try await syncedAccount(harness, server)
    let first = try await stored(harness.database, account, "INBOX", uid: 1)
    let third = try await stored(harness.database, account, "INBOX", uid: 3)
    try await harness.database.record(.setFlag(.seen, true), on: [first.id])
    try await harness.database.record(.setFlag(.flagged, false), on: [third.id])
    server.setFlags([.answered], uid: 1, in: "INBOX")
    server.setFlags([.flagged, .answered], uid: 3, in: "INBOX")

    try await harness.syncOnce(account)
    #expect(
      writes(server) == [
        .changeFlags("INBOX", uids: MessageUIDSet(uids: [1]), FlagEdit(addFlags: .seen)),
        .changeFlags("INBOX", uids: MessageUIDSet(uids: [3]), FlagEdit(removeFlags: .flagged)),
      ])
    #expect(server.header(uid: 1, in: "INBOX")?.flags == [.seen, .answered])
    #expect(server.header(uid: 3, in: "INBOX")?.flags == [.answered])
    try await expectAllSent(harness.database, account)
    try await expectInSync(harness.database, account.id, server)
  }

  /// Read, then unread again before anything is sent: the merged last action (unread) is sent,
  /// although the server already has it.
  @Test func theMergedLastActionIsSentEvenWhenItMatchesTheServer() async throws {
    let harness = try Harness()
    let server = operationServer()
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: 1)
    try await harness.database.record(.setFlag(.seen, true), on: [message.id])
    try await harness.database.record(.setFlag(.seen, false), on: [message.id])
    #expect(try await harness.database.pendingOperations(of: account.id).count == 1)

    try await harness.syncOnce(account)
    #expect(
      writes(server) == [
        .changeFlags("INBOX", uids: MessageUIDSet(uids: [1]), FlagEdit(removeFlags: .seen))
      ])
    try await expectAllSent(harness.database, account)
  }

  /// The server refuses a flag change and a move: both are undone locally and reported.
  @Test func aRefusalIsUndoneAndReported() async throws {
    let harness = try Harness()
    let server = operationServer()
    let account = try await syncedAccount(harness, server)
    let first = try await stored(harness.database, account, "INBOX", uid: 1)
    let second = try await stored(harness.database, account, "INBOX", uid: 2)
    let archive = try await mailboxID(harness.database, account, "Archive")
    let inbox = try await mailboxID(harness.database, account, "INBOX")
    try await harness.database.record(.setFlag(.flagged, true), on: [first.id])
    try await harness.database.record(.move(to: archive), on: [second.id])
    server.failNext(.changeFlags, with: refused())
    server.failNext(.moveMessages, with: refused("over quota"))

    try await harness.syncOnce(account)
    #expect(try await harness.database.pendingOperations(of: account.id).isEmpty)
    let undone = try await harness.database.undoneActions(of: account.id)
    #expect(undone.map(\.reason) == [.refused, .refused])
    #expect(undone.map(\.action) == [.setFlag(.flagged, true), .move(toPath: "Archive")])
    #expect(try await harness.database.message(first.id)?.header.flags == [])
    let back = try #require(try await harness.database.message(second.id))
    #expect(back.mailboxID == inbox)
    #expect(back.uid == 2)
    #expect(server.header(uid: 2, in: "INBOX") != nil)
    try await expectInSync(harness.database, account.id, server)
  }

  /// A message deleted by another client before the action was sent: its row is deleted and
  /// the action reported, for a flag change (which the server ignores) and for a move.
  @Test func aMessageDeletedElsewhereLosesItsRowAndIsReported() async throws {
    let harness = try Harness()
    let server = operationServer()
    let account = try await syncedAccount(harness, server)
    let first = try await stored(harness.database, account, "INBOX", uid: 1)
    let second = try await stored(harness.database, account, "INBOX", uid: 2)
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.setFlag(.seen, true), on: [first.id])
    try await harness.database.record(.move(to: archive), on: [second.id])
    server.remove(MessageUIDSet(uids: [1, 2]), from: "INBOX")

    try await harness.syncOnce(account)
    #expect(try await harness.database.pendingOperations(of: account.id).isEmpty)
    let undone = try await harness.database.undoneActions(of: account.id)
    #expect(undone.map(\.reason) == [.messageGone, .messageGone])
    #expect(Set(undone.map(\.messageID)) == [first.id, second.id])
    #expect(try await harness.database.message(first.id) == nil)
    #expect(try await harness.database.message(second.id) == nil)
    try await expectInSync(harness.database, account.id, server)
  }

  /// A source mailbox gone, a target mailbox gone, a source or target reset: each is reported
  /// with its reason and the store repaired as 0020 says.
  enum MailboxEvent: String, CaseIterable, Sendable {
    case sourceGone, targetGone, sourceReset, targetReset
  }

  @Test(arguments: MailboxEvent.allCases)
  func aMailboxGoneOrResetIsReportedAndRepaired(_ event: MailboxEvent) async throws {
    let harness = try Harness()
    let server = operationServer()
    let account = try await syncedAccount(harness, server)
    let inbox = try await mailboxID(harness.database, account, "INBOX")
    let archive = try await mailboxID(harness.database, account, "Archive")
    let message: Message
    let expected: UndoReason
    switch event {
    case .sourceGone:
      message = try await stored(harness.database, account, "Archive", uid: 1)
      try await harness.database.record(.setFlag(.seen, true), on: [message.id])
      server.deleteMailbox("Archive")
      expected = .mailboxGone
    case .targetGone:
      message = try await stored(harness.database, account, "INBOX", uid: 2)
      try await harness.database.record(.move(to: archive), on: [message.id])
      server.deleteMailbox("Archive")
      expected = .targetMailboxGone
    case .sourceReset:
      message = try await stored(harness.database, account, "INBOX", uid: 1)
      try await harness.database.record(.setFlag(.seen, true), on: [message.id])
      server.resetValidity(of: "INBOX")
      expected = .mailboxReset
    case .targetReset:
      // The move went through without a named UID, then the target was rebuilt before its
      // sync could find the message.
      message = try await stored(harness.database, account, "INBOX", uid: 2)
      try await harness.database.record(.move(to: archive), on: [message.id])
      server.setReportsNewUIDs(false)
      server.performDuring(.moveMessages, afterElements: 1) { server.resetValidity(of: "Archive") }
      expected = .mailboxReset
    }

    try await harness.syncOnce(account)
    #expect(try await harness.database.pendingOperations(of: account.id).isEmpty)
    let undone = try await harness.database.undoneActions(of: account.id)
    #expect(undone.map(\.reason) == [expected])
    #expect(undone.map(\.messageID) == [message.id])
    let row = try await harness.database.message(message.id)
    switch event {
    case .targetGone:
      // Back where it was.
      #expect(row?.mailboxID == inbox)
      #expect(row?.uid == 2)
    case .sourceGone, .sourceReset, .targetReset:
      // The row is deleted; a rebuilt mailbox's full fetch brings the message back.
      #expect(row == nil)
    }
    if event == .targetReset {
      #expect(messageIDs(server, "Archive").values.contains("<m2@example.test>"))
    }
    try await expectInSync(harness.database, account.id, server)
  }

  /// Delete moves to the Trash, deletes in the Trash remove for good (marked deleted only,
  /// when the server cannot remove chosen messages), and without a Trash the core refuses.
  @Test(arguments: [true, false])
  func deleteMovesToTrashAndRemovesInTrash(removesChosenMessages: Bool) async throws {
    let harness = try Harness()
    let server = operationServer(removesChosenMessages: removesChosenMessages)
    server.append(FakeMailServer.sampleHeader(20), to: "Trash")
    let account = try await syncedAccount(harness, server)
    let inboxMessage = try await stored(harness.database, account, "INBOX", uid: 1)
    let trashMessage = try await stored(harness.database, account, "Trash", uid: 1)
    let trash = try await mailboxID(harness.database, account, "Trash")

    // In the Trash, only once confirmed; refused, nothing is recorded.
    await #expect(throws: MessageDeletionError(.removalNotConfirmed, account: account.id)) {
      try await harness.engine.delete([inboxMessage.id, trashMessage.id])
    }
    #expect(try await harness.database.pendingOperations(of: account.id).isEmpty)
    let operations = try await harness.engine.delete(
      [inboxMessage.id, trashMessage.id], confirmingRemoval: true)
    #expect(operations.count == 2)
    let queue = try await harness.database.pendingOperations(of: account.id)
    #expect(queue.map(\.kind) == [.move(to: trash), .remove])
    #expect(try await harness.database.message(trashMessage.id) == nil)

    try await harness.syncOnce(account)
    try await expectAllSent(harness.database, account)
    #expect(removals(server, in: "Trash") == [MessageUIDSet(uids: [1])])
    if removesChosenMessages {
      #expect(messageIDs(server, "Trash").values.sorted() == ["<m1@example.test>"])
      #expect(try await harness.database.message(inboxMessage.id)?.mailboxID == trash)
      try await expectInSync(harness.database, account.id, server)
    } else {
      // Marked deleted, not expunged: it stays on the server, hidden locally. The move went by
      // copy without proof, so its source stays too until the copy is found.
      #expect(server.header(uid: 1, in: "Trash")?.flags.contains(.deleted) == true)
    }
  }

  /// Eight messages of one mailbox marked read at once: one flag change and one look for all of
  /// them. The one another client deleted meanwhile is reported; the others are done.
  @Test func marksInOneMailboxGoInOneRequest() async throws {
    let harness = try Harness()
    let server = operationServer()
    for index in 4...8 { server.append(FakeMailServer.sampleHeader(index), to: "INBOX") }
    let account = try await syncedAccount(harness, server)
    var messages: [MessageID] = []
    for uid: UInt32 in 1...8 {
      messages.append(try await stored(harness.database, account, "INBOX", uid: uid).id)
    }
    try await harness.database.record(.setFlag(.seen, true), on: messages)
    server.remove(MessageUIDSet(uids: [5]), from: "INBOX")
    let before = server.calls.count

    let syncer = try #require(await harness.engine.syncer(account.id))
    try await syncer.sendPendingOperations()
    let calls = server.calls.dropFirst(before)
    #expect(
      calls.filter { if case .changeFlags = $0 { true } else { false } } == [
        .changeFlags("INBOX", uids: MessageUIDSet(uids: 1...8), FlagEdit(addFlags: .seen))
      ])
    #expect(calls.filter { if case .fetchHeaders = $0 { true } else { false } }.count == 1)
    #expect(try await harness.database.pendingOperations(of: account.id).isEmpty)
    let undone = try await harness.database.undoneActions(of: account.id)
    #expect(undone.map(\.reason) == [.messageGone])
    #expect(undone.map(\.messageID) == [messages[4]])
    #expect(try await harness.database.message(messages[4]) == nil)
    for uid in server.uids(in: "INBOX").ascending {
      #expect(server.header(uid: uid, in: "INBOX")?.flags == [.seen])
    }
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
  }

  /// A batch the server refuses without saying for which message is sent again one by one, so
  /// that the refusal is not charged to the messages it does not concern.
  @Test func aRefusedBatchIsSentAgainOneByOne() async throws {
    let harness = try Harness()
    let server = operationServer()
    let account = try await syncedAccount(harness, server)
    var messages: [MessageID] = []
    for uid: UInt32 in 1...3 {
      messages.append(try await stored(harness.database, account, "INBOX", uid: uid).id)
    }
    try await harness.database.record(.setFlag(.flagged, true), on: messages)
    server.failNext(.changeFlags, with: refused())

    try await harness.syncOnce(account)
    #expect(
      writes(server) == [
        .changeFlags("INBOX", uids: MessageUIDSet(uids: 1...3), FlagEdit(addFlags: .flagged))
      ]
        + (1...3).map {
          .changeFlags("INBOX", uids: MessageUIDSet(uids: [$0]), FlagEdit(addFlags: .flagged))
        })
    try await expectAllSent(harness.database, account)
    try await expectInSync(harness.database, account.id, server)
  }

  /// A batch takes only the operations right behind its first: one that cannot join it ends
  /// it, so that a later operation on the same message is never sent before it.
  @Test func aBatchNeverPassesAnEarlierOperationOnItsMessage() async throws {
    let harness = try Harness()
    let server = operationServer()
    let account = try await syncedAccount(harness, server)
    var messages: [MessageID] = []
    for uid: UInt32 in 1...3 {
      messages.append(try await stored(harness.database, account, "INBOX", uid: uid).id)
    }
    try await harness.database.record(.setFlag(.seen, true), on: [messages[0]])
    try await harness.database.record(.setFlag(.flagged, true), on: [messages[1]])
    try await harness.database.record(.setFlag(.seen, true), on: [messages[1]])
    try await harness.database.record(.setFlag(.seen, true), on: [messages[2]])

    let syncer = try #require(await harness.engine.syncer(account.id))
    try await syncer.sendPendingOperations()
    #expect(
      writes(server) == [
        .changeFlags("INBOX", uids: MessageUIDSet(uids: [1]), FlagEdit(addFlags: .seen)),
        .changeFlags("INBOX", uids: MessageUIDSet(uids: [2]), FlagEdit(addFlags: .flagged)),
        .changeFlags("INBOX", uids: MessageUIDSet(uids: [2, 3]), FlagEdit(addFlags: .seen)),
      ])
    try await expectAllSent(harness.database, account)
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
  }

  /// A batch of copies the server refuses left the target as it was: one by one, each move
  /// starts again at once rather than waiting for the target's sync.
  @Test func aRefusedBatchOfCopiesStartsEachMoveAgain() async throws {
    let harness = try Harness()
    let server = operationServer(move: .copyThenRemove)
    let account = try await syncedAccount(harness, server)
    let moved = [
      try await stored(harness.database, account, "INBOX", uid: 1).id,
      try await stored(harness.database, account, "INBOX", uid: 2).id,
    ]
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: moved)
    server.failNext(.copyMessages, with: refused())

    let syncer = try #require(await harness.engine.syncer(account.id))
    try await syncer.sendPendingOperations()
    #expect(
      writes(server) == [
        .copyMessages("INBOX", uids: MessageUIDSet(uids: [1, 2]), to: "Archive"),
        .copyMessages("INBOX", uids: MessageUIDSet(uids: [1]), to: "Archive"),
        .removeMessages("INBOX", uids: MessageUIDSet(uids: [1])),
        .copyMessages("INBOX", uids: MessageUIDSet(uids: [2]), to: "Archive"),
        .removeMessages("INBOX", uids: MessageUIDSet(uids: [2])),
      ])
    try await expectAllSent(harness.database, account)
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
  }

  /// Moves to one mailbox, and removals for good, of messages of one mailbox each go in one
  /// request, every move with its own new UID.
  @Test(arguments: [WriteSupport.Move.singleStep, .copyThenRemove])
  func movesAndRemovalsInOneMailboxGoInOneRequest(_ move: WriteSupport.Move) async throws {
    let harness = try Harness()
    let server = operationServer(move: move)
    server.append(FakeMailServer.sampleHeader(4), to: "INBOX")
    server.append(FakeMailServer.sampleHeader(12), to: "Archive")
    let account = try await syncedAccount(harness, server)
    let moved = [
      try await stored(harness.database, account, "INBOX", uid: 1).id,
      try await stored(harness.database, account, "INBOX", uid: 2).id,
    ]
    let removed = [
      try await stored(harness.database, account, "Archive", uid: 1).id,
      try await stored(harness.database, account, "Archive", uid: 2).id,
    ]
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: moved)
    try await harness.database.record(.remove, on: removed)

    try await harness.syncOnce(account)
    try await expectAllSent(harness.database, account)
    let both = MessageUIDSet(uids: [1, 2])
    switch move {
    case .singleStep:
      #expect(
        writes(server) == [
          .moveMessages("INBOX", uids: both, to: "Archive"),
          .removeMessages("Archive", uids: both),
        ])
    case .copyThenRemove:
      #expect(
        writes(server) == [
          .copyMessages("INBOX", uids: both, to: "Archive"), .removeMessages("INBOX", uids: both),
          .removeMessages("Archive", uids: both),
        ])
    }
    #expect(try await harness.database.message(moved[0])?.uid == 4)
    #expect(try await harness.database.message(moved[1])?.uid == 5)
    try await expectInSync(harness.database, account.id, server)
  }

  @Test func deleteWithoutATrashIsRefused() async throws {
    let harness = try Harness()
    let server = operationServer(mailboxes: [
      FakeMailServer.mailbox("INBOX", role: .inbox), FakeMailServer.mailbox("Archive"),
    ])
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: 1)
    await #expect(throws: MessageDeletionError(.noTrash, account: account.id)) {
      try await harness.engine.delete([message.id], confirmingRemoval: true)
    }
    #expect(try await harness.database.pendingOperations(of: account.id).isEmpty)
    #expect(try await harness.database.message(message.id) != nil)
  }

  /// Without a mailbox marked as Trash, the mailbox the user chose is the Trash; a mailbox
  /// marked as Trash wins over the choice.
  @Test func deleteUsesTheChosenTrashOnlyWithoutAMarkedOne() async throws {
    let harness = try Harness()
    let server = operationServer(mailboxes: [
      FakeMailServer.mailbox("INBOX", role: .inbox), FakeMailServer.mailbox("Archive"),
      FakeMailServer.mailbox("Bin"),
    ])
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: 1)
    let bin = try await mailboxID(harness.database, account, "Bin")
    try await harness.database.setChosenTrash(bin, for: account.id)
    try await harness.engine.delete([message.id])
    #expect(try await harness.database.message(message.id)?.mailboxID == bin)

    server.addMailbox(FakeMailServer.mailbox("Trash", role: .trash))
    try await harness.syncOnce(account)
    let trash = try await mailboxID(harness.database, account, "Trash")
    let other = try await stored(harness.database, account, "INBOX", uid: 2)
    try await harness.engine.delete([other.id])
    #expect(try await harness.database.message(other.id)?.mailboxID == trash)
    #expect(try await harness.database.chosenTrash(of: account.id) == bin)
  }
}

// MARK: - Moves

@Suite(.timeLimit(.minutes(1)))
struct OperationMoveTests {
  struct CrashPoint: Sendable, CustomTestStringConvertible {
    var move: WriteSupport.Move
    var step: AccountSyncer.OperationStep
    var testDescription: String { "\(move) \(step)" }
  }

  static let crashPoints: [CrashPoint] =
    [.progressSaved, .answered].map { CrashPoint(move: .singleStep, step: $0) }
    + [.progressSaved, .answered, .copyRecorded, .sourceRemoved].map {
      CrashPoint(move: .copyThenRemove, step: $0)
    }

  /// The process dies after each step of a move. A new engine on the same store, against the
  /// same server, ends with the message moved exactly once, nothing queued and nothing lost.
  @Test(arguments: crashPoints)
  func aCrashAfterEachStepOfAMoveResumesWithoutLoss(_ point: CrashPoint) async throws {
    let folder = try StoreFolder()
    defer { folder.remove() }
    let server = operationServer(move: point.move)
    let id = AccountID()
    let messageID: MessageID
    do {
      let first = try Harness(database: MailDatabase.open(at: folder.database))
      let account = try await syncedAccount(first, server, id: id)
      messageID = try await stored(first.database, account, "INBOX", uid: 2).id
      let archive = try await mailboxID(first.database, account, "Archive")
      try await first.database.record(.move(to: archive), on: [messageID])
      let syncer = try #require(await first.engine.syncer(id))
      await syncer.setOperationHook { step in
        if step == point.step { throw SimulatedCrash() }
      }
      await #expect(throws: SimulatedCrash.self) { try await first.syncOnce(account) }
    }

    let second = try Harness(database: MailDatabase.open(at: folder.database))
    let account = try await second.addAccount(server: server, id: id)
    try await second.syncOnce(account)
    #expect(server.uids(in: "INBOX") == MessageUIDSet(uids: [1, 3]))
    let archived = messageIDs(server, "Archive")
    #expect(archived.values.filter { $0 == "<m2@example.test>" }.count == 1)
    let moved = try #require(try await second.database.message(messageID))
    #expect(moved.mailboxID == (try await mailboxID(second.database, account, "Archive")))
    #expect(moved.uid.map { archived[$0] } == "<m2@example.test>")
    try await expectAllSent(second.database, account)
    try await expectInSync(second.database, account.id, server)
  }

  /// The answer to a move is lost before the server did anything: the message is still in the
  /// source, so the move is sent again.
  @Test func aLostAnswerWithTheMessageInTheSourceRepeatsTheMove() async throws {
    let harness = try Harness()
    let server = operationServer()
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: 2)
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: [message.id])
    server.failNext(.moveMessages, with: transient("no answer"))

    try await harness.syncOnce(account)
    #expect(moves(server) == 1)
    #expect(server.header(uid: 2, in: "INBOX") != nil)
    #expect(try await harness.database.pendingOperations(of: account.id).count == 1)

    try await harness.syncOnce(account)
    #expect(moves(server) == 2)
    #expect(server.header(uid: 2, in: "INBOX") == nil)
    #expect(messageIDs(server, "Archive").values.filter { $0 == "<m2@example.test>" }.count == 1)
    try await expectAllSent(harness.database, account)
    try await expectInSync(harness.database, account.id, server)
  }

  /// The answer to a move is lost after the server moved the message: it is gone from the
  /// source, and the target's sync finds it (above the recorded next UID) without moving it
  /// again. When the target's sync sees it before the source was looked at, it holds the message
  /// back (shown once, as the moved row), and finds it again from the recorded next UID, below
  /// its new-mail floor, once the source decided.
  @Test(arguments: [true, false])
  func aLostAnswerWithTheMessageGoneIsResolvedByTheTargetsSync(sentAgainFirst: Bool)
    async throws
  {
    let harness = try Harness()
    let server = operationServer()
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: 2)
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: [message.id])
    server.loseAnswerNext(.moveMessages)
    if sentAgainFirst {
      // The sender looks at the source before the target's sync: the message waits for it.
      let syncer = try #require(await harness.engine.syncer(account.id))
      try await syncer.sendPendingOperations()
      await syncer.sendNow()
      try await syncer.sendPendingOperations()
      let queue = try await harness.database.pendingOperations(of: account.id)
      #expect(queue.count == 1)
    }

    try await harness.syncOnce(account)
    if !sentAgainFirst {
      #expect(try await harness.database.pendingOperations(of: account.id).count == 1)
      #expect(try await rows(harness.database, account, "Archive", of: 2) == [message.id])
      #expect(try await harness.database.syncState(of: archive).uidNext == 4)
      try await harness.syncOnce(account)
    }
    #expect(moves(server) == 1)
    let moved = try #require(try await harness.database.message(message.id))
    #expect(moved.mailboxID == archive)
    #expect(moved.uid == 3)
    try await expectAllSent(harness.database, account)
    try await expectInSync(harness.database, account.id, server)
  }

  /// The target already held a message with the same Message-ID, which the store had not seen
  /// yet: only the copy at or above the next UID recorded before sending is taken for the
  /// moved message; the older one stays a message of its own.
  @Test(arguments: [true, false])
  func ofTwoCopiesWithOneMessageIDOnlyTheOneAboveTheRecordedNextIsTaken(answerLost: Bool)
    async throws
  {
    let harness = try Harness()
    let server = operationServer()
    let account = try await syncedAccount(harness, server)
    let older = server.append(FakeMailServer.sampleHeader(2), to: "Archive")
    let message = try await stored(harness.database, account, "INBOX", uid: 2)
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: [message.id])
    if answerLost {
      server.loseAnswerNext(.moveMessages)
    } else {
      server.setReportsNewUIDs(false)
    }

    try await harness.syncOnce(account)
    if answerLost {
      // The source decides first.
      try await harness.syncOnce(account)
    }
    let moved = try #require(try await harness.database.message(message.id))
    #expect(moved.uid == older + 1)
    let olderRow = try await stored(harness.database, account, "Archive", uid: older)
    #expect(olderRow.id != message.id)
    #expect(messageIDs(server, "Archive").values.filter { $0 == "<m2@example.test>" }.count == 2)
    try await expectAllSent(harness.database, account)
    try await expectInSync(harness.database, account.id, server)
  }

  /// How the server leaves the new UIDs of moves unsaid.
  enum Unnamed: String, CaseIterable, Sendable {
    /// It does not name them.
    case noNewUIDs
    /// The answer is lost after the server moved the messages.
    case answerLost
  }

  /// Two messages with one Message-ID (but another subject and size) moved to one mailbox,
  /// recorded in the other order than their UIDs, without named new UIDs: each row ends at its
  /// own message's copy, never at the other's (two moves with one match key are never sent in
  /// one batch, which shares one bound).
  @Test(arguments: [WriteSupport.Move.singleStep, .copyThenRemove], Unnamed.allCases)
  func twoMovesWithOneMessageIDKeepTheirOwnCopies(
    _ move: WriteSupport.Move, _ unnamed: Unnamed
  ) async throws {
    let harness = try Harness()
    let server = operationServer(move: move)
    var first = FakeMailServer.sampleHeader(4)
    first.messageIDHeader = "<dup@example.test>"
    first.subject = "First copy"
    var second = first
    second.subject = "Second copy"
    second.size = 200
    #expect(server.append(first, to: "INBOX") == 4)
    #expect(server.append(second, to: "INBOX") == 5)
    let account = try await syncedAccount(harness, server)
    let rowA = try await stored(harness.database, account, "INBOX", uid: 4).id
    let rowB = try await stored(harness.database, account, "INBOX", uid: 5).id
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: [rowB])
    try await harness.database.record(.move(to: archive), on: [rowA])
    switch unnamed {
    case .noNewUIDs: server.setReportsNewUIDs(false)
    case .answerLost:
      server.loseAnswerNext(move == .singleStep ? .moveMessages : .copyMessages)
    }

    for _ in 0..<4 {
      try await harness.syncOnce(account)
      if try await harness.database.pendingOperations(of: account.id).isEmpty { break }
    }
    try await expectAllSent(harness.database, account)
    // The server's message at each row's UID is the row's own (a row stored again from the
    // other's copy would carry that copy's subject, so the subject is not read from the row).
    for (row, subject) in [(rowA, first.subject), (rowB, second.subject)] {
      let message = try #require(try await harness.database.message(row))
      let uid = try #require(message.uid)
      #expect(message.mailboxID == archive)
      #expect(server.header(uid: uid, in: "Archive")?.subject == subject)
    }
    try await expectInSync(harness.database, account.id, server)
  }

  /// A move by copy whose copy is not proven never removes the source: another client deletes
  /// the copy, the target's sync does not find it, and the copy is sent again; the source is
  /// removed only once the target's sync found the new copy.
  @Test func nothingIsExpungedWithoutProof() async throws {
    let harness = try Harness()
    let server = operationServer(move: .copyThenRemove)
    server.setReportsNewUIDs(false)
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: 2)
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: [message.id])
    server.performDuring(.copyMessages, afterElements: 1) {
      server.remove(MessageUIDSet(uids: [3]), from: "Archive")
    }

    try await harness.syncOnce(account)
    #expect(removals(server, in: "INBOX").isEmpty)
    #expect(server.header(uid: 2, in: "INBOX") != nil)
    // Copied a second time.
    #expect(messageIDs(server, "Archive")[4] == "<m2@example.test>")
    #expect(try await harness.database.pendingOperations(of: account.id).count == 1)

    try await harness.syncOnce(account)
    #expect(removals(server, in: "INBOX") == [MessageUIDSet(uids: [2])])
    #expect(server.header(uid: 2, in: "INBOX") == nil)
    #expect(try await harness.database.message(message.id)?.uid == 4)
    try await expectAllSent(harness.database, account)
    try await expectInSync(harness.database, account.id, server)
  }

  /// Move, flag, move: the flag and the second move wait behind the first move, are sent in
  /// order once it is done, and a refusal of the first move drops all three, newest first.
  @Test(arguments: [true, false])
  func aChainWaitsBehindTheMoveAndIsDroppedAsAWhole(refused: Bool) async throws {
    let harness = try Harness()
    let server = operationServer()
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: 2)
    let inbox = try await mailboxID(harness.database, account, "INBOX")
    let archive = try await mailboxID(harness.database, account, "Archive")
    let junk = try await mailboxID(harness.database, account, "Junk")
    let first = try await harness.database.record(.move(to: archive), on: [message.id])
    try await harness.database.record(.setFlag(.flagged, true), on: [message.id])
    try await harness.database.record(.move(to: junk), on: [message.id])
    let queue = try await harness.database.pendingOperations(of: account.id)
    #expect(queue.count == 3)
    #expect(queue.dropFirst().allSatisfy { $0.uid == nil })
    // The first attempt fails in a way that may pass: nothing behind it is sent.
    server.failNext(.moveMessages, with: transient())
    try await harness.syncOnce(account)
    #expect(writes(server).count == 1)

    if refused { server.failNext(.moveMessages, with: MailOperationTests.refusal) }
    try await harness.syncOnce(account)
    #expect(try await harness.database.pendingOperations(of: account.id).isEmpty)
    if refused {
      let undone = try await harness.database.undoneActions(of: account.id)
      #expect(
        undone.map(\.action) == [
          .move(toPath: "Junk"), .setFlag(.flagged, true), .move(toPath: "Archive"),
        ])
      #expect(undone.allSatisfy { $0.droppedOperationID == first[0] && $0.reason == .refused })
      let back = try #require(try await harness.database.message(message.id))
      #expect(back.mailboxID == inbox)
      #expect(back.uid == 2)
      #expect(back.header.flags == [])
    } else {
      try await expectAllSent(harness.database, account)
      let moved = try #require(try await harness.database.message(message.id))
      #expect(moved.mailboxID == junk)
      let uid = try #require(moved.uid)
      #expect(server.header(uid: uid, in: "Junk")?.flags == [.flagged])
      #expect(
        writes(server).dropFirst() == [
          .moveMessages("INBOX", uids: MessageUIDSet(uids: [2]), to: "Archive"),
          .changeFlags("Archive", uids: MessageUIDSet(uids: [3]), FlagEdit(addFlags: .flagged)),
          .moveMessages("Archive", uids: MessageUIDSet(uids: [3]), to: "Junk"),
        ])
    }
    try await expectInSync(harness.database, account.id, server)
  }

  enum Unmatched: String, CaseIterable, Sendable {
    /// The moved message has neither a Message-ID, a subject nor a date.
    case noMatchKey
    /// Every copy in the target can only be read minimally.
    case copyReadMinimally
  }

  /// A move by copy whose copy the target's sync cannot match, on a server that does not name
  /// the new UID, is sent at most once more (counted across restarts of the process), then
  /// undone and reported, the source left alone; one whose message cannot be matched at all is
  /// not sent again.
  @Test(arguments: Unmatched.allCases)
  func aCopyThatCannotBeMatchedIsSentAgainAtMostOnce(_ unmatched: Unmatched) async throws {
    let folder = try StoreFolder()
    defer { folder.remove() }
    let server = operationServer(move: .copyThenRemove)
    server.setReportsNewUIDs(false)
    var header = FakeMailServer.sampleHeader(4)
    if unmatched == .noMatchKey {
      header.messageIDHeader = nil
      header.subject = nil
    }
    let uid = server.append(header, to: "INBOX")
    if unmatched == .copyReadMinimally {
      for copy: UInt32 in 3...6 { server.makeHeaderUnreadable(uid: copy, in: "Archive") }
    }
    let id = AccountID()
    let messageID: MessageID
    do {
      let harness = try Harness(database: MailDatabase.open(at: folder.database))
      let account = try await syncedAccount(harness, server, id: id)
      messageID = try await stored(harness.database, account, "INBOX", uid: uid).id
      let archive = try await mailboxID(harness.database, account, "Archive")
      try await harness.database.record(.move(to: archive), on: [messageID])
    }
    for _ in 0..<4 {
      let harness = try Harness(database: MailDatabase.open(at: folder.database))
      try await harness.syncOnce(try await harness.addAccount(server: server, id: id))
    }

    let harness = try Harness(database: MailDatabase.open(at: folder.database))
    let account = try await harness.addAccount(server: server, id: id)
    let copies = server.uids(in: "Archive").count - 2
    #expect(copies == (unmatched == .noMatchKey ? 1 : 2))
    #expect(try await harness.database.pendingOperations(of: id).isEmpty)
    let undone = try await harness.database.undoneActions(of: id)
    #expect(undone.map(\.reason) == [.failed])
    let back = try #require(try await harness.database.message(messageID))
    #expect(back.mailboxID == (try await mailboxID(harness.database, account, "INBOX")))
    #expect(back.uid == uid)
    #expect(removals(server, in: "INBOX").isEmpty)
    #expect(server.header(uid: uid, in: "INBOX") != nil)
    try await expectInSync(
      harness.database, id, server,
      minimal: unmatched == .copyReadMinimally ? ["Archive": [3, 4]] : [:])
  }

  /// A copy proven in the target while its source still has to be removed is shown once, as
  /// the moved row: the target's sync holds it back, whether the server named its UID or the
  /// sync matched it, in that sync and in the next ones.
  @Test(arguments: [true, false])
  func aProvenCopyIsShownOnceUntilItsSourceIsRemoved(reportsNewUIDs: Bool) async throws {
    let harness = try Harness()
    let server = operationServer(move: .copyThenRemove)
    server.setReportsNewUIDs(reportsNewUIDs)
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: 2)
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: [message.id])
    server.failNext(.removeMessages, with: transient())

    try await harness.syncOnce(account)
    #expect(server.header(uid: 3, in: "Archive")?.messageIDHeader == "<m2@example.test>")
    #expect(server.header(uid: 2, in: "INBOX") != nil)
    #expect(try await harness.database.pendingOperations(of: account.id).count == 1)
    #expect(try await rows(harness.database, account, "Archive", of: 2) == [message.id])

    server.failNext(.removeMessages, with: transient())
    try await harness.syncOnce(account)
    #expect(try await rows(harness.database, account, "Archive", of: 2) == [message.id])

    try await harness.syncOnce(account)
    try await expectAllSent(harness.database, account)
    #expect(try await harness.database.message(message.id)?.uid == 3)
    try await expectInSync(harness.database, account.id, server)
  }

  /// A copy an earlier version stored as a row of its own beside the moved row: without actions
  /// of its own, the next sync of the target deletes it; with one, the move waits for that
  /// action, and the moved row takes the UID afterwards.
  @Test(arguments: [false, true])
  func aCopyStoredBesideTheMovedRowIsSettled(actedOn: Bool) async throws {
    let harness = try Harness()
    let server = operationServer(move: .copyThenRemove)
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: 2)
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: [message.id])
    server.failNext(.removeMessages, with: transient())
    try await harness.syncOnce(account)
    let copy = try #require(server.header(uid: 3, in: "Archive"))
    try await harness.database.writeMessages(
      [copy], to: archive, syncState: try await harness.database.syncState(of: archive))
    let duplicate = try await stored(harness.database, account, "Archive", uid: 3)
    #expect(duplicate.id != message.id)

    if actedOn {
      try await harness.database.record(.setFlag(.flagged, true), on: [duplicate.id])
      try await harness.syncOnce(account)
      #expect(server.header(uid: 2, in: "INBOX") == nil)
      #expect(server.header(uid: 3, in: "Archive")?.flags == [.flagged])
      // The UID was taken while the source was removed: the move waited.
      let queue = try await harness.database.pendingOperations(of: account.id)
      #expect(queue.map(\.kind) == [.move(to: archive)])
    } else {
      server.failNext(.removeMessages, with: transient())
      try await harness.syncOnce(account)
      #expect(try await harness.database.message(duplicate.id) == nil)
      #expect(try await rows(harness.database, account, "Archive", of: 2) == [message.id])
    }

    try await harness.syncOnce(account)
    try await expectAllSent(harness.database, account)
    #expect(try await harness.database.message(duplicate.id) == nil)
    #expect(try await harness.database.message(message.id)?.uid == 3)
    #expect(try await rows(harness.database, account, "Archive", of: 2) == [message.id])
    if !actedOn {
      try await expectInSync(harness.database, account.id, server)
    }
  }

  /// The target is rebuilt (a new validity, another message under the copy's UID) after the
  /// copy was proven and before the source is removed: the proof is void, so the move is
  /// dropped and reported, the source left alone, and nothing is shown under a wrong UID.
  @Test func aCopyProvenBeforeTheTargetWasRebuiltIsNotTaken() async throws {
    let harness = try Harness()
    let server = operationServer(move: .copyThenRemove)
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: 2)
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: [message.id])
    server.failNext(.removeMessages, with: transient())
    try await harness.syncOnce(account)
    #expect(try await harness.database.pendingOperations(of: account.id).count == 1)

    server.remove(MessageUIDSet(uids: [1]), from: "Archive")
    server.resetValidity(of: "Archive")
    server.append(FakeMailServer.sampleHeader(30), to: "Archive")
    #expect(
      messageIDs(server, "Archive") == [
        1: "<m11@example.test>", 2: "<m2@example.test>", 3: "<m30@example.test>",
      ])
    // A pass stores the rebuilt target before the source removal is tried again.
    let syncer = try #require(await harness.engine.syncer(account.id))
    try await syncer.pass()

    try await harness.syncOnce(account)
    #expect(try await harness.database.pendingOperations(of: account.id).isEmpty)
    let undone = try await harness.database.undoneActions(of: account.id)
    #expect(undone.map(\.reason) == [.mailboxReset])
    #expect(server.header(uid: 2, in: "INBOX")?.messageIDHeader == "<m2@example.test>")
    try await expectInSync(harness.database, account.id, server)
  }

  /// A move in one step whose outcome is not known, and a message with the same Message-ID that
  /// another client put in the target meanwhile: the target's sync does not take that message
  /// for the moved one. The source still holds the message, so it is moved again, and the other
  /// message is shown as a message of its own.
  @Test func aMatchBeforeTheSourceDecidedIsHeldBack() async throws {
    let harness = try Harness()
    let server = operationServer()
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: 2)
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: [message.id])
    server.failNext(.moveMessages, with: transient())
    let syncer = try #require(await harness.engine.syncer(account.id))
    await syncer.setOperationHook { step in
      if step == .progressSaved && server.uids(in: "Archive").count == 2 {
        server.append(FakeMailServer.sampleHeader(2), to: "Archive")
      }
    }

    try await harness.syncOnce(account)
    #expect(try await harness.database.pendingOperations(of: account.id).count == 1)
    #expect(try await rows(harness.database, account, "Archive", of: 2) == [message.id])
    #expect(try await harness.database.message(message.id)?.uid == nil)

    try await harness.syncOnce(account)
    try await expectAllSent(harness.database, account)
    #expect(moves(server) == 2)
    #expect(try await harness.database.message(message.id)?.uid == 4)
    let other = try await stored(harness.database, account, "Archive", uid: 3)
    #expect(other.id != message.id)
    try await expectInSync(harness.database, account.id, server)
  }

  /// The same, on a server that does not name the new UID: the move sent again reads a new
  /// bound, so the other message, held back while the source decided, is not taken for the
  /// moved one; the moved row ends at the moved message's UID.
  @Test func aMoveSentAgainAfterTheSourceDecidedReadsANewBound() async throws {
    let harness = try Harness()
    let server = operationServer()
    server.setReportsNewUIDs(false)
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: 2)
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: [message.id])
    server.failNext(.moveMessages, with: transient())
    let syncer = try #require(await harness.engine.syncer(account.id))
    await syncer.setOperationHook { step in
      if step == .progressSaved && server.uids(in: "Archive").count == 2 {
        server.append(FakeMailServer.sampleHeader(2), to: "Archive")
      }
    }

    try await harness.syncOnce(account)
    #expect(try await rows(harness.database, account, "Archive", of: 2) == [message.id])

    try await harness.syncOnce(account)
    try await expectAllSent(harness.database, account)
    #expect(moves(server) == 2)
    #expect(try await harness.database.message(message.id)?.uid == 4)
    let other = try await stored(harness.database, account, "Archive", uid: 3)
    #expect(other.id != message.id)
    try await expectInSync(harness.database, account.id, server)
  }

  /// How a move holding back a message of its target is dropped.
  enum HeldMoveDrop: String, CaseIterable, Sendable {
    /// The sender looks at the source and finds it reset.
    case sourceResetSeenBySender
    /// A pass finds the source reset.
    case sourceResetSeenByPass
    /// The server refuses the look at the source.
    case lookAtSourceRefused
    /// A pass finds the source mailbox gone.
    case sourceGone
  }

  /// A move in one step whose answer was lost after the server moved the message: the
  /// target's sync holds the copy back until the source decides. When the move is dropped
  /// instead, by the sender or by a pass, the copy is fetched again and shown in the target.
  @Test(arguments: HeldMoveDrop.allCases)
  func aMatchHeldBackIsShownWhenTheMoveIsDropped(_ drop: HeldMoveDrop) async throws {
    let harness = try Harness()
    let server = operationServer()
    let account = try await syncedAccount(harness, server)
    // INBOX cannot disappear: that case moves from the archive to the inbox.
    let (sourcePath, targetPath, uid, index) =
      drop == .sourceGone ? ("Archive", "INBOX", UInt32(1), 10) : ("INBOX", "Archive", 2, 2)
    let message = try await stored(harness.database, account, sourcePath, uid: uid)
    let target = try await mailboxID(harness.database, account, targetPath)
    try await harness.database.record(.move(to: target), on: [message.id])
    server.loseAnswerNext(.moveMessages)
    let syncer = try #require(await harness.engine.syncer(account.id))
    try await syncer.sendPendingOperations()
    try await syncer.pass()
    #expect(try await rows(harness.database, account, targetPath, of: index) == [message.id])

    switch drop {
    case .sourceResetSeenBySender:
      server.resetValidity(of: sourcePath)
      try await syncer.sendPendingOperations()
    case .sourceResetSeenByPass:
      server.resetValidity(of: sourcePath)
      try await syncer.pass()
    case .lookAtSourceRefused:
      server.failNext(.fetchHeaders, with: refused())
      try await syncer.sendPendingOperations()
    case .sourceGone:
      server.deleteMailbox(sourcePath)
      try await syncer.pass()
    }
    #expect(try await harness.database.pendingOperations(of: account.id).isEmpty)

    try await harness.syncOnce(account)
    try await harness.syncOnce(account)
    let copies = messageIDs(server, targetPath).filter { $0.value == "<m\(index)@example.test>" }
    #expect(copies.count == 1)
    let copy = try #require(copies.keys.first)
    let shown = try await stored(harness.database, account, targetPath, uid: copy)
    #expect(shown.header.messageIDHeader == "<m\(index)@example.test>")
    // A refused move is undone: its row goes back to the source under the UID the server moved
    // away, and the re-fetch of that UID, which finds nothing, removes it.
    try await expectInSync(harness.database, account.id, server)
    if drop == .lookAtSourceRefused {
      #expect(try await harness.database.message(message.id) == nil)
    }
  }

  /// A move in one step whose answer was lost stays `sent` across two syncs of its target, the
  /// second of which brings a second message with the same Message-ID: the move keeps holding
  /// the first, and the second is shown at once. When the move is dropped, the first is fetched
  /// again and shown too.
  @Test func aMoveStillSentKeepsHoldingItsFirstMatch() async throws {
    let harness = try Harness()
    let server = operationServer()
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: 2)
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: [message.id])
    server.loseAnswerNext(.moveMessages)
    let syncer = try #require(await harness.engine.syncer(account.id))
    try await syncer.sendPendingOperations()
    try await syncer.pass()
    #expect(try await rows(harness.database, account, "Archive", of: 2) == [message.id])
    let second = server.append(FakeMailServer.sampleHeader(2), to: "Archive")
    try await syncer.pass()
    let rowsAfter = try await rows(harness.database, account, "Archive", of: 2)
    #expect(rowsAfter.count == 2 && rowsAfter.contains(message.id))
    #expect(try await stored(harness.database, account, "Archive", uid: second).id != message.id)

    server.failNext(.fetchHeaders, with: refused())
    try await syncer.sendPendingOperations()
    #expect(try await harness.database.pendingOperations(of: account.id).isEmpty)
    try await harness.syncOnce(account)
    let copies = messageIDs(server, "Archive").filter { $0.value == "<m2@example.test>" }
    #expect(copies.count == 2)
    for uid in copies.keys {
      _ = try await stored(harness.database, account, "Archive", uid: uid)
    }
    try await expectInSync(harness.database, account.id, server)
  }

  /// A move by copy whose copy is proven, and whose source mailbox disappears before the
  /// source is removed: the move is dropped, and the copy, held back until then, is fetched
  /// again and shown in the target.
  @Test func aProvenCopyIsShownWhenItsSourceMailboxDisappears() async throws {
    let harness = try Harness()
    let server = operationServer(move: .copyThenRemove)
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "Archive", uid: 1)
    let inbox = try await mailboxID(harness.database, account, "INBOX")
    try await harness.database.record(.move(to: inbox), on: [message.id])
    server.failNext(.removeMessages, with: transient())
    try await harness.syncOnce(account)
    #expect(server.header(uid: 4, in: "INBOX")?.messageIDHeader == "<m10@example.test>")
    #expect(try await rows(harness.database, account, "INBOX", of: 10) == [message.id])

    // A pass finds it gone before the source removal is tried again.
    server.deleteMailbox("Archive")
    let syncer = try #require(await harness.engine.syncer(account.id))
    try await syncer.pass()
    try await harness.syncOnce(account)
    #expect(try await harness.database.pendingOperations(of: account.id).isEmpty)
    #expect(
      try await harness.database.undoneActions(of: account.id).map(\.reason) == [.mailboxGone])
    let copy = try await stored(harness.database, account, "INBOX", uid: 4)
    #expect(copy.header.messageIDHeader == "<m10@example.test>")
    try await expectInSync(harness.database, account.id, server)
  }

  /// A move the target's sync resolves lets the operations behind it go in the same pass.
  @Test func operationsBehindAMoveResolvedByTheTargetsSyncGoAtOnce() async throws {
    let harness = try Harness()
    let server = operationServer()
    server.setReportsNewUIDs(false)
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: 2)
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: [message.id])
    try await harness.database.record(.setFlag(.flagged, true), on: [message.id])

    try await harness.syncOnce(account)
    try await expectAllSent(harness.database, account)
    #expect(server.header(uid: 3, in: "Archive")?.flags == [.flagged])
    try await expectInSync(harness.database, account.id, server)
  }

  /// The copy is proven, and the server refuses to remove the source: the move is done all the
  /// same (not undone), and the original, still in the source, is shown there again.
  @Test func aRefusedSourceRemovalAfterAProvenCopyCompletesTheMove() async throws {
    let harness = try Harness()
    let server = operationServer(move: .copyThenRemove)
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: 2)
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: [message.id])
    server.failNext(.removeMessages, with: refused())

    try await harness.syncOnce(account)
    try await expectAllSent(harness.database, account)
    let moved = try #require(try await harness.database.message(message.id))
    #expect(moved.mailboxID == archive)
    #expect(moved.uid == 3)
    let original = try await stored(harness.database, account, "INBOX", uid: 2)
    #expect(original.id != message.id)
    try await expectInSync(harness.database, account.id, server)
  }

  /// A message without a Message-ID is matched in the target by its subject, date and size,
  /// at or above the recorded next UID only.
  @Test func aMessageWithoutAMessageIDIsMatchedBySubjectDateAndSize() async throws {
    let harness = try Harness()
    let server = operationServer()
    server.setReportsNewUIDs(false)
    var header = FakeMailServer.sampleHeader(4)
    header.messageIDHeader = nil
    let uid = server.append(header, to: "INBOX")
    let older = server.append(header, to: "Archive")
    let account = try await syncedAccount(harness, server)
    let message = try await stored(harness.database, account, "INBOX", uid: uid)
    let archive = try await mailboxID(harness.database, account, "Archive")
    try await harness.database.record(.move(to: archive), on: [message.id])

    try await harness.syncOnce(account)
    try await expectAllSent(harness.database, account)
    #expect(try await harness.database.message(message.id)?.uid == older + 1)
    #expect(try await stored(harness.database, account, "Archive", uid: older).id != message.id)
    try await expectInSync(harness.database, account.id, server)
  }
}

enum MailOperationTests {
  static let refusal = MailProviderError(
    .permanent, "the server said no", sessionEnded: false, reportedByServer: true)
}

// MARK: - The loop

@Suite(.timeLimit(.minutes(1)))
struct OperationLoopTests {
  /// Two accounts at once: one account's send hangs; the other's queue is sent in order all
  /// the same, as soon as the actions are recorded.
  @Test func oneAccountsStuckOperationDoesNotHoldAnothersQueue() async throws {
    let harness = try Harness()
    let stuck = operationServer()
    let other = operationServer()
    let first = try await harness.addAccount("alice", server: stuck)
    let second = try await harness.addAccount("bob", server: other)
    await harness.engine.start()
    _ = await harness.waitForPasses(first, 1)
    _ = await harness.waitForPasses(second, 1)

    stuck.hangNext(.changeFlags)
    let stuckMessage = try await stored(harness.database, first, "INBOX", uid: 1)
    try await harness.engine.record(.setFlag(.seen, true), on: [stuckMessage.id])
    await stuck.waitForHangingCalls()

    let archive = try await mailboxID(harness.database, second, "Archive")
    let one = try await stored(harness.database, second, "INBOX", uid: 1)
    let two = try await stored(harness.database, second, "INBOX", uid: 2)
    let three = try await stored(harness.database, second, "INBOX", uid: 3)
    try await harness.engine.record(.setFlag(.seen, true), on: [one.id])
    try await harness.engine.record(.move(to: archive), on: [three.id])
    try await harness.engine.record(.setFlag(.flagged, true), on: [two.id])
    await harness.waitUntil { _ in writes(other).count == 3 }
    let database = harness.database
    let secondID = second.id
    await harness.waitUntil { status in
      status.accounts[secondID]?.operations.pendingCount == 0
    }
    #expect(try await database.pendingOperations(of: second.id).isEmpty)
    #expect(
      writes(other) == [
        .changeFlags("INBOX", uids: MessageUIDSet(uids: [1]), FlagEdit(addFlags: .seen)),
        .moveMessages("INBOX", uids: MessageUIDSet(uids: [3]), to: "Archive"),
        .changeFlags("INBOX", uids: MessageUIDSet(uids: [2]), FlagEdit(addFlags: .flagged)),
      ])
    #expect(stuck.hangingCalls == 1)
    #expect(try await database.pendingOperations(of: first.id).count == 1)
    #expect(harness.engine.status.accounts[secondID]?.finishedPasses == 1)
    await harness.engine.stop()
    #expect(try await database.pendingOperations(of: first.id).count == 1)
  }

  /// A failure that may pass keeps the operation and tries again after the usual backoff,
  /// without a pass.
  @Test func aFailureThatMayPassRetriesWithTheUsualBackoff() async throws {
    let harness = try Harness()
    let server = operationServer()
    let account = try await harness.addAccount(server: server)
    await harness.engine.start()
    _ = await harness.waitForPasses(account, 1)
    let syncer = try #require(await harness.engine.syncer(account.id))
    _ = await syncer.waitUntilWaiting()
    let start = harness.clock.now

    server.failNext(.changeFlags, with: transient())
    let message = try await stored(harness.database, account, "INBOX", uid: 1)
    try await harness.engine.record(.setFlag(.seen, true), on: [message.id])
    let id = account.id
    let failed = await harness.waitUntil { $0.accounts[id]?.operations.issue != nil }
    let retryAt = start.addingTimeInterval(5)
    #expect(failed.accounts[id]?.operations.nextAttempt == retryAt)
    #expect(failed.accounts[id]?.operations.pendingCount == 1)
    #expect(await syncer.waitUntilWaiting() == retryAt)

    harness.clock.advance(to: retryAt)
    let sent = await harness.waitUntil {
      $0.accounts[id]?.operations == PendingOperationsStatus()
    }
    #expect(sent.accounts[id]?.finishedPasses == 1)
    #expect(server.header(uid: 1, in: "INBOX")?.flags == [.seen])
    await harness.engine.stop()
  }

  /// A failure that needs the user keeps the operation and waits: the account is held, and
  /// nothing more is tried.
  @Test func aFailureThatNeedsTheUserWaits() async throws {
    let harness = try Harness()
    let server = operationServer()
    let account = try await harness.addAccount(server: server)
    await harness.engine.start()
    _ = await harness.waitForPasses(account, 1)

    server.failNext(
      .changeFlags,
      with: MailProviderError(.authenticationRejected, "password changed", sessionEnded: true))
    let message = try await stored(harness.database, account, "INBOX", uid: 1)
    try await harness.engine.record(.setFlag(.seen, true), on: [message.id])
    let id = account.id
    let status = await harness.waitUntil {
      if case .needsAttention = $0.accounts[id]?.activity { true } else { false }
    }
    #expect(
      status.accounts[id]?.activity
        == .needsAttention(SyncIssue(kind: .authenticationRejected, detail: "password changed")))
    #expect(try await harness.database.pendingOperations(of: id).count == 1)
    let sessions = server.sessionCount
    await expectNoActivity(harness, server, sessions: sessions, passes: 1, account)
    #expect(try await harness.database.pendingOperations(of: id).count == 1)
    await harness.engine.stop()
  }

  /// Actions recorded by another process (straight into the store) are found by the check of
  /// the queue while the account waits, and sent; a check that finds nothing new opens no
  /// session.
  @Test func actionsRecordedByAnotherProcessAreFoundAndSent() async throws {
    var policy = SyncPolicy.testing
    policy.pendingOperationCheckInterval = .seconds(5)
    let harness = try Harness(policy: policy)
    let server = operationServer()
    let account = try await harness.addAccount(server: server)
    await harness.engine.start()
    _ = await harness.waitForPasses(account, 1)
    let syncer = try #require(await harness.engine.syncer(account.id))
    let start = harness.clock.now
    #expect(await syncer.waitUntilWaiting() == start.addingTimeInterval(5))
    #expect(server.sessionCount == 1)

    // Nothing new: no session.
    harness.clock.advance(by: .seconds(5))
    await harness.clock.waitForSleepers()
    #expect(await syncer.waitUntilWaiting() == start.addingTimeInterval(10))
    #expect(server.sessionCount == 1)

    let message = try await stored(harness.database, account, "INBOX", uid: 1)
    try await harness.database.record(.setFlag(.seen, true), on: [message.id])
    harness.clock.advance(by: .seconds(5))
    await harness.waitUntil { _ in server.header(uid: 1, in: "INBOX")?.flags == [.seen] }
    let id = account.id
    #expect(harness.engine.status.accounts[id]?.finishedPasses == 1)
    #expect(server.sessionCount == 2)
    await harness.engine.stop()
    #expect(try await harness.database.pendingOperations(of: id).isEmpty)
  }

  /// An action another process records just as a run of the queue ends, after the run's last
  /// look at the queue, is not taken for one the run has seen: the next check finds and sends
  /// it.
  @Test func anActionRecordedAsARunOfTheQueueEndsIsFoundByTheNextCheck() async throws {
    var policy = SyncPolicy.testing
    policy.pendingOperationCheckInterval = .seconds(5)
    let harness = try Harness(policy: policy)
    let server = operationServer()
    let account = try await harness.addAccount(server: server)
    await harness.engine.start()
    _ = await harness.waitForPasses(account, 1)
    let syncer = try #require(await harness.engine.syncer(account.id))
    let start = harness.clock.now
    #expect(await syncer.waitUntilWaiting() == start.addingTimeInterval(5))

    let first = try await stored(harness.database, account, "INBOX", uid: 1)
    let second = try await stored(harness.database, account, "INBOX", uid: 2)
    let database = harness.database
    await syncer.setQueueRunHook {
      await syncer.setQueueRunHook(nil)
      _ = try? await database.record(.setFlag(.seen, true), on: [second.id])
    }
    try await harness.database.record(.setFlag(.seen, true), on: [first.id])
    // The check finds the first action and sends it; the loop then waits for the next check.
    harness.clock.advance(by: .seconds(5))
    await harness.clock.waitForSleepers()
    #expect(await syncer.waitUntilWaiting() == start.addingTimeInterval(10))
    #expect(server.header(uid: 1, in: "INBOX")?.flags == [.seen])
    let id = account.id
    #expect(try await harness.database.pendingOperations(of: id).count == 1)
    #expect(server.header(uid: 2, in: "INBOX")?.flags == [])

    harness.clock.advance(by: .seconds(5))
    await harness.clock.waitForSleepers()
    // The next check finds the second action and sends it.
    #expect(await syncer.waitUntilWaiting() == start.addingTimeInterval(15))
    #expect(server.header(uid: 2, in: "INBOX")?.flags == [.seen])
    #expect(try await harness.database.pendingOperations(of: id).isEmpty)
    await harness.engine.stop()
  }
}
