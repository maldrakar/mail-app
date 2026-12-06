import Foundation
import MailModel
import Testing

@testable import MailStore

/// A Sent copy the server does not hold yet outlives its mailbox: it is kept on this device only,
/// listed, with its file, until the user retries or discards it, or removes its account.
@Suite struct SentCopyMailboxTests {
  private let start = SendingWorld.start

  private func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

  private static let inbox = MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox)
  private static let archive = MailboxDescriptor(path: "Archive", delimiter: "/", role: .archive)
  private static let sentItems = MailboxDescriptor(path: "Sent Items", delimiter: "/", role: .sent)

  /// A copy kept after the server refused it, then its Sent renamed on the server: still kept,
  /// as gone with its mailbox, its answer and file kept; retried into the new Sent.
  @Test func aKeptSentCopyOutlivesItsRenamedMailbox() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    var kept: [SentCopyID] = []
    for account in [world.first, world.second] {
      let copy = try await world.sentCopy(of: account, "Kept")
      let append = try await world.append(of: copy, in: account)
      try await store.keepSentCopyOnDevice(append.id, serverAnswer: "554 Mailbox full", at: at(1))
      kept.append(try await world.sentCopyID(of: copy))
    }
    let files = world.filesOnDisk(world.first)
    #expect(files.count == 1)

    let mailboxes = try await store.upsertMailboxes(
      [Self.inbox, Self.sentItems, Self.archive], for: world.first.id)
    let sentItems = try #require(mailboxes.first { $0.path == "Sent Items" }).id
    let copies = try await store.sentCopiesKeptOnDevice(of: world.first.id)
    #expect(copies.map(\.id) == [kept[0]])
    let copy = try #require(copies.first)
    #expect(copy.reason == .sentMailboxGone && copy.serverAnswer == "554 Mailbox full")
    #expect(copy.keptAt == at(1) && copy.messageID == nil && copy.mailboxID == nil)
    #expect(copy.subject == "Kept" && copy.sentAt == start && copy.accountID == world.first.id)
    #expect(copy.file.account == world.first.id && files == [copy.file.name])
    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.first) == files)
    let theirs = try await store.sentCopiesKeptOnDevice(of: world.second.id)
    #expect(theirs.map(\.id) == [kept[1]] && theirs.first?.reason == .refused)
    #expect(theirs.first?.mailboxID == (try world.sent(world.second)))

    // Retried: a new local message in the current Sent, its body the kept file, appended.
    let retry = try await store.retrySentCopy(kept[0])
    #expect(try await store.sentCopiesKeptOnDevice(of: world.first.id).isEmpty)
    let append = try #require(await store.pendingOperations(of: world.first.id).first)
    #expect(append.id == retry && append.kind == .append && append.mailboxID == sentItems)
    let message = try #require(await store.message(append.messageID))
    #expect(message.mailboxID == sentItems && message.uid == nil)
    #expect(message.header.subject == "Kept" && message.header.flags.contains(.seen))
    #expect(message.header.receivedDate == start)
    let body = try #require(await world.bodies.storedBody(append.messageID, openedAt: nil))
    #expect(try Data(contentsOf: body.fileURL) == SendingWorld.bytes("Kept"))

    // The server holds it now: the copy and its file are let go.
    let proven = StoredUID(uid: 3, uidValidity: 9)
    #expect(try await store.completeOperation(append.id, revision: append.revision, newUID: proven))
    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.first).isEmpty)
    #expect(world.filesOnDisk(world.second).count == 1)
    #expect(try await store.sentCopiesKeptOnDevice(of: world.second.id).map(\.id) == [kept[1]])
  }

  /// A copy whose append waits when its Sent goes from the server: kept, listed and observed,
  /// nothing reported undone; with no Sent mailbox it cannot be retried until one is chosen.
  @Test func aSentCopyWhoseAppendWaitsOutlivesItsMailbox() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let copy = try await world.sentCopy(of: world.first, "Waiting")
    let theirs = try await world.sentCopy(of: world.second, "Theirs")
    let id = try await world.sentCopyID(of: copy)
    let scheduler = DeliverySignallingScheduler()
    var values = store.observeSentCopiesKeptOnDevice(of: world.first.id, scheduling: scheduler)
      .makeAsyncIterator()
    #expect(try await values.next()?.isEmpty == true)

    try await store.upsertMailboxes([Self.inbox, Self.archive], for: world.first.id)
    let observed = try #require(try await values.next())
    #expect(observed.map(\.id) == [id] && observed.first?.reason == .sentMailboxGone)
    #expect(observed.first?.serverAnswer == nil && observed.first?.keptAt == nil)
    #expect(observed.first?.messageID == nil && observed.first?.subject == "Waiting")
    #expect(try await store.sentCopiesKeptOnDevice(of: world.first.id) == observed)
    #expect(try await store.message(copy) == nil)
    #expect(try await store.pendingOperations(of: world.first.id).isEmpty)
    #expect(try await store.undoneActions(of: world.first.id).isEmpty)
    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.first).count == 1)

    // No Sent mailbox: the retry is refused and nothing changes.
    let before = try await world.snapshot()
    await #expect(throws: OutgoingMailError.noSentMailbox(world.first.id)) {
      try await store.retrySentCopy(id)
    }
    #expect(try await world.snapshot() == before)

    // The user chooses the archive as Sent: the retry files the copy there.
    let archive = try world.mailbox("Archive", of: world.first)
    try await store.setSentMailbox(archive, for: world.first.id)
    let retry = try await store.retrySentCopy(id)
    let append = try #require(await store.pendingOperations(of: world.first.id).first)
    #expect(append.id == retry && append.kind == .append && append.mailboxID == archive)
    #expect(try await store.message(append.messageID)?.mailboxID == archive)
    #expect(try await values.next()?.isEmpty == true)
    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.first).count == 1)

    // The other account's copy did not move.
    #expect(try await store.message(theirs)?.mailboxID == (try world.sent(world.second)))
    #expect(
      try await world.append(of: theirs, in: world.second).mailboxID
        == (try world.sent(world.second)))
    #expect(try await store.sentCopiesKeptOnDevice(of: world.second.id).isEmpty)
  }

  /// A copy the user moved to the archive (and flagged) while its append waits, then its Sent
  /// goes: the copy is kept; the actions on its local message are undone and reported, and the
  /// message deleted, since the server never held it; the retry files it in the current Sent.
  @Test func aSentCopyMovedWhileItsAppendWaitsIsKeptWhenItsMailboxGoes() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let copy = try await world.sentCopy(of: world.first, "Moved")
    let theirs = try await world.sentCopy(of: world.second, "Theirs moved")
    for (account, message) in [(world.first, copy), (world.second, theirs)] {
      try await store.record(.setFlag(.flagged, true), on: [message])
      try await store.record(.move(to: world.mailbox("Archive", of: account)), on: [message])
    }
    let id = try await world.sentCopyID(of: copy)

    let mailboxes = try await store.upsertMailboxes(
      [Self.inbox, Self.sentItems, Self.archive], for: world.first.id)
    let sentItems = try #require(mailboxes.first { $0.path == "Sent Items" }).id
    #expect(try await store.message(copy) == nil)
    #expect(try await store.pendingOperations(of: world.first.id).isEmpty)
    let undone = try await store.undoneActions(of: world.first.id)
    #expect(undone.count == 2)
    #expect(undone.allSatisfy { $0.reason == .mailboxGone && $0.messageID == copy })
    #expect(undone.contains { $0.action == .move(toPath: "Archive") })
    let kept = try await store.sentCopiesKeptOnDevice(of: world.first.id)
    #expect(kept.map(\.id) == [id] && kept.first?.reason == .sentMailboxGone)
    #expect(kept.first?.messageID == nil && kept.first?.mailboxID == nil)
    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.first).count == 1)

    let retry = try await store.retrySentCopy(id)
    let append = try #require(await store.pendingOperations(of: world.first.id).first)
    #expect(append.id == retry && append.kind == .append && append.mailboxID == sentItems)
    let message = try #require(await store.message(append.messageID))
    #expect(message.mailboxID == sentItems && !message.header.flags.contains(.flagged))

    // The other account's copy stays where the user moved it, its actions queued.
    #expect(
      try await store.message(theirs)?.mailboxID == (try world.mailbox("Archive", of: world.second))
    )
    #expect(try await store.pendingOperations(of: world.second.id).count == 3)
    #expect(try await store.undoneActions(of: world.second.id).isEmpty)
    #expect(try await store.sentCopiesKeptOnDevice(of: world.second.id).isEmpty)
  }

  /// Removing an account removes its kept copies, with or without a local message, and their
  /// files; the other account's kept copy stays. A copy whose local message goes any other way
  /// is kept too.
  @Test func removingAnAccountRemovesItsKeptSentCopiesWithTheirFiles() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    for account in [world.first, world.second] {
      let refused = try await world.sentCopy(of: account, "Refused")
      try await store.keepSentCopyOnDevice(
        world.append(of: refused, in: account).id, serverAnswer: "554", at: start)
    }
    // A copy whose message the server reports gone while a flag waits behind its append.
    let lost = try await world.sentCopy(of: world.first, "Lost")
    try await store.record(.setFlag(.flagged, true), on: [lost])
    let flag = try #require(
      await store.pendingOperations(of: world.first.id).first { $0.kind != .append })
    try await store.dropOperation(flag.id, reason: .messageGone)
    #expect(try await store.message(lost) == nil)
    let kept = try await store.sentCopiesKeptOnDevice(of: world.first.id)
    #expect(kept.map(\.reason) == [.refused, .sentMailboxGone])
    #expect(kept.map(\.subject) == ["Refused", "Lost"] && kept.last?.messageID == nil)
    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.first).count == 2)
    let theirs = try await store.sentCopiesKeptOnDevice(of: world.second.id)
    let theirFiles = world.filesOnDisk(world.second)

    // Kept copies are no unsent mail: the account goes without asking.
    try await store.deleteAccount(world.first.id)
    try world.bodies.removeAccount(world.first.id)
    let left = try await store.writer.read { db in
      try Int.fetchOne(
        db, sql: "SELECT count(*) FROM sentCopy WHERE accountId = ?",
        arguments: [world.first.id.rawValue.uuidString])
    }
    #expect(left == 0)
    #expect(
      !FileManager.default.fileExists(atPath: world.bodies.accountDirectory(world.first.id).path))
    #expect(try await store.sentCopiesKeptOnDevice(of: world.second.id) == theirs)
    #expect(theirs.count == 1 && world.filesOnDisk(world.second) == theirFiles)
    #expect(theirFiles == [theirs[0].file.name])
    try await world.expectNoOrphans()
  }
}
