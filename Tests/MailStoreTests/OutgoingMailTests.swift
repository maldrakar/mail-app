import Foundation
import GRDB
import MailModel
import Synchronization
import Testing

@testable import MailStore

@Suite struct OutgoingMailTests {
  private let start = SendingWorld.start

  private func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

  // MARK: Files

  /// An outgoing file and the rows that name it are made and let go together: a failed record
  /// deletes the file at once, a crash leaves it for clean-up, a record that committed keeps it,
  /// and a file a write still holds is never collected.
  @Test func outgoingFilesNeverOutliveOrPrecedeTheirRows() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let bodies = world.bodies
    let account = world.first.id
    let kept = try await world.queue(world.second, "Other account", bcc: true)
    struct Failed: Error {}

    // Recording fails: the file is deleted at once.
    await #expect(throws: Failed.self) {
      try await bodies.storeOutgoingFiles([.data(Data("x".utf8))], of: account) { _ in
        throw Failed()
      }
    }
    #expect(world.filesOnDisk(world.first).isEmpty)

    // The process dies before recording: the file stays until clean-up, which deletes it.
    await #expect(throws: SimulatedCrash.self) {
      try await bodies.storeOutgoingFiles([.data(Data("x".utf8))], of: account) { _ in
        throw SimulatedCrash()
      }
    }
    #expect(world.filesOnDisk(world.first).count == 1)
    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.first).isEmpty)

    // The rows were committed before a failure: the file is kept.
    let message = SendingWorld.message(from: world.first, subject: "Committed")
    await #expect(throws: Failed.self) {
      try await bodies.storeOutgoingFiles([.data(SendingWorld.bytes("Committed"))], of: account) {
        files in
        try await store.queueOutgoing(message, file: files[0], of: account, at: start)
        throw Failed()
      }
    }
    let committed = try #require(await store.outbox(of: account).first)
    #expect(try world.contents(committed.file, of: world.first) == SendingWorld.bytes("Committed"))
    try await world.expectNoOrphans()

    // Clean-up while a write holds its file (not named yet) leaves it alone.
    let held = try await bodies.storeOutgoingFiles([.data(Data("held".utf8))], of: account) {
      files in
      try await bodies.collectOutgoingFiles(account: account)
      return try await store.queueOutgoing(
        SendingWorld.message(from: world.first, subject: "Held"), file: files[0], of: account,
        at: start)
    }
    #expect(try await store.outboxEntry(held) != nil)
    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.first).count == 2)

    // Discarded: its file goes; the other account's files stay.
    try await store.discardOutboxEntry(committed.id)
    try await store.discardOutboxEntry(held)
    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.first).isEmpty)
    #expect(world.filesOnDisk(world.second).count == 2)
    #expect(try await store.outboxEntry(kept) != nil)

    // A file that is not the store's, and a link with an outgoing file's name, in the
    // account's directory: the file is left alone, the link deleted itself.
    let folder = bodies.accountDirectory(world.first.id)
    let stranger = folder.appending(path: "notes.txt")
    try Data("mine".utf8).write(to: stranger)
    let target = world.directory.appending(path: "target")
    try Data("target".utf8).write(to: target)
    let link = folder.appending(path: String(repeating: "a", count: 32) + ".outgoing")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    try await bodies.collectOutgoingFiles(account: world.first.id)
    #expect(FileManager.default.fileExists(atPath: stranger.path))
    #expect(FileManager.default.fileExists(atPath: target.path))
    #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == nil)
  }

  /// The collector reads the rows again once it holds a file's lock: a write that names the
  /// file after the collector's first read of the rows, before its lock, keeps the file.
  @Test func aFileNamedBeforeTheCollectorLocksItIsKept() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let bodies = world.bodies
    let other = try await world.queue(world.second, "Other", bcc: true)
    // An unnamed file in each account, left by a write that died before recording.
    let left = Mutex<[AccountID: OutgoingFile]>([:])
    for account in [world.first.id, world.second.id] {
      await #expect(throws: SimulatedCrash.self) {
        try await bodies.storeOutgoingFiles([.data(SendingWorld.bytes("Late"))], of: account) {
          files in
          left.withLock { $0[account] = files[0] }
          throw SimulatedCrash()
        }
      }
    }
    let file = try #require(left.withLock { $0[world.first.id] })
    let message = SendingWorld.message(from: world.first, subject: "Late")
    let queued = Mutex<OutboxEntryID?>(nil)
    let reached = Mutex<[String]>([])
    let start = start
    bodies.setOutgoingCollectionHook { name in
      reached.withLock { $0.append(name) }
      guard name == file.name else { return }
      let id = try? await store.queueOutgoing(message, file: file, of: file.account, at: start)
      queued.withLock { $0 = id }
    }
    try await bodies.collectOutgoingFiles(account: world.first.id)
    try await bodies.collectOutgoingFiles(account: world.second.id)
    bodies.setOutgoingCollectionHook(nil)

    let entry = try #require(queued.withLock { $0 })
    let theirs = try #require(left.withLock { $0[world.second.id] })
    #expect(reached.withLock { $0 } == [file.name, theirs.name])
    #expect(try await store.outboxEntry(entry)?.file == file)
    #expect(try world.contents(file, of: world.first) == SendingWorld.bytes("Late"))
    // The other account's unnamed file is collected; its entry's files stay.
    #expect(!world.filesOnDisk(world.second).contains(theirs.name))
    #expect(world.filesOnDisk(world.second).count == 2)
    #expect(try await store.outboxEntry(other) != nil)
    try await world.expectNoOrphans()
  }

  /// An outgoing file is used only in the account it was written for: queued or attached in
  /// another account, it is refused, nothing changes, and the write deletes it at once.
  @Test func anOutgoingFileIsUsedOnlyInItsOwnAccount() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let bodies = world.bodies
    let first = world.first.id
    let second = world.second.id
    let theirs = try #require(
      await store.outboxEntry(world.queue(world.second, "Theirs", bcc: true)))
    #expect(theirs.file.account == second && theirs.sentCopyFile?.account == second)
    let draft = try await store.createDraft(DraftContent(subject: "Mine"), for: first, at: start)
    let message = SendingWorld.message(from: world.first, subject: "Mixed up")
    let theirFiles = world.filesOnDisk(world.second)
    let before = try await world.snapshot()
    let start = start

    let refused = Mutex<[String]>([])
    func expectRefused(
      _ use: @escaping @Sendable (_ mine: OutgoingFile, _ other: OutgoingFile) async throws -> Void
    ) async {
      let error = await #expect(throws: OutgoingMailError.self) {
        try await bodies.storeOutgoingFiles([.data(Data("mine".utf8))], of: first) { mine in
          try await bodies.storeOutgoingFiles([.data(Data("other".utf8))], of: second) { other in
            refused.withLock { $0.append(other[0].name) }
            try await use(mine[0], other[0])
          }
        }
      }
      let name = refused.withLock { $0.last }
      #expect(error == .outgoingFileOfAnotherAccount(name: name ?? ""))
    }
    // Another account's file as the message, as its Sent copy, as a draft's attachment.
    await expectRefused { _, other in
      _ = try await store.queueOutgoing(message, file: other, of: first, at: start)
    }
    await expectRefused { mine, other in
      _ = try await store.queueOutgoing(
        message, file: mine, sentCopyFile: other, of: first, at: start)
    }
    await expectRefused { _, other in
      _ = try await store.addDraftAttachment(
        other, name: "x", mediaType: "text/plain", to: draft, at: start)
    }
    #expect(refused.withLock { $0 }.count == 3)
    #expect(try await world.snapshot() == before)
    #expect(world.filesOnDisk(world.first).isEmpty)
    #expect(world.filesOnDisk(world.second) == theirFiles)
    try await world.expectNoOrphans()
  }

  /// A draft's attachment is a copy of the user's file in the store; removing it, or the
  /// draft, lets go of the copy; sending the draft deletes it in the same transaction.
  @Test func draftsKeepTheirAttachmentsAsCopies() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let bodies = world.bodies
    let draft = try await store.createDraft(
      DraftContent(
        kind: .reply, inReplyTo: "<1@example.org>", references: ["<1@example.org>"],
        to: [EmailAddress(address: "friend@example.org")], subject: "Re: Plans", text: "Yes."),
      for: world.first.id, at: start)
    let otherDraft = try await store.createDraft(
      DraftContent(subject: "Elsewhere"), for: world.second.id, at: at(1))

    try FileManager.default.createDirectory(at: world.directory, withIntermediateDirectories: true)
    let original = world.directory.appending(path: "picture.png")
    let bytes = Data((0..<200_000).map { UInt8($0 % 251) })
    try bytes.write(to: original)
    let attachment = try await bodies.storeOutgoingFiles([.copy(of: original)], of: world.first.id)
    { files in
      try await store.addDraftAttachment(
        files[0], name: "picture.png", mediaType: "image/png", to: draft, at: at(2))
    }
    let second = try await bodies.storeOutgoingFiles([.data(Data("b".utf8))], of: world.first.id) {
      files in
      try await store.addDraftAttachment(
        files[0], name: "b.txt", mediaType: "text/plain", to: draft, at: at(3))
    }
    try FileManager.default.removeItem(at: original)
    var stored = try #require(await store.draft(draft))
    #expect(stored.attachments.map(\.id) == [attachment, second])
    #expect(stored.attachments.first?.file.size == 200_000)
    #expect(try world.contents(stored.attachments[0].file, of: world.first) == bytes)
    #expect(stored.updatedAt == at(3) && stored.createdAt == start && stored.returned == nil)
    #expect(stored.content.kind == .reply && stored.content.text == "Yes.")
    try await world.expectNoOrphans()

    // An attachment for a draft that is not stored is never kept.
    await #expect(throws: OutgoingMailError.draftNotFound(DraftID(rawValue: 999))) {
      try await bodies.storeOutgoingFiles([.data(Data("c".utf8))], of: world.first.id) { files in
        try await store.addDraftAttachment(
          files[0], name: "c", mediaType: "text/plain", to: DraftID(rawValue: 999), at: start)
      }
    }
    #expect(world.filesOnDisk(world.first).count == 2)

    try await store.removeDraftAttachment(second, at: at(4))
    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.first).count == 1)

    var content = stored.content
    content.text = "Yes, see you."
    try await store.updateDraft(draft, content, at: at(5))
    stored = try #require(await store.draft(draft))
    #expect(stored.content.text == "Yes, see you." && stored.updatedAt == at(5))
    #expect(try await store.drafts(of: world.first.id).map(\.id) == [draft])
    #expect(try await store.drafts(of: world.second.id).map(\.id) == [otherDraft])

    // Sent: the draft goes in the same transaction as the message is queued.
    await #expect(throws: MailStoreError.invalidAction("a draft is sent from its own account")) {
      try await world.queue(world.first, "Re: Plans", replacing: otherDraft)
    }
    #expect(try await store.draft(otherDraft) != nil)
    let entry = try await world.queue(world.first, "Re: Plans", replacing: draft)
    #expect(try await store.draft(draft) == nil)
    #expect(try await store.outboxEntry(entry) != nil)
    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.first).count == 1)

    // Deleting a draft lets go of its attachments.
    let third = try await store.createDraft(DraftContent(), for: world.second.id, at: start)
    try await bodies.storeOutgoingFiles([.data(Data("d".utf8))], of: world.second.id) { files in
      try await store.addDraftAttachment(
        files[0], name: "d", mediaType: "text/plain", to: third, at: start)
    }
    #expect(world.filesOnDisk(world.second).count == 1)
    try await store.deleteDraft(third)
    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.second).isEmpty)
    #expect(try await store.drafts(of: world.second.id).map(\.id) == [otherDraft])
  }

  /// Drafts can be observed.
  @Test func draftsAreObserved() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let scheduler = DeliverySignallingScheduler()
    var deliveries = scheduler.deliveries.makeAsyncIterator()
    var values = world.store.observeDrafts(of: world.first.id, scheduling: scheduler)
      .makeAsyncIterator()
    #expect(try await values.next()?.isEmpty == true)
    _ = await deliveries.next()

    let draft = try await world.store.createDraft(
      DraftContent(subject: "Observed"), for: world.first.id, at: start)
    _ = await deliveries.next()
    // An unchanged list is not delivered again.
    try await world.store.createDraft(DraftContent(), for: world.second.id, at: start)
    #expect(try await values.next()?.map(\.id) == [draft])
    try await world.store.deleteDraft(draft)
    #expect(try await values.next()?.isEmpty == true)
    var current = world.store.observeDrafts(of: world.second.id).makeAsyncIterator()
    #expect(try await current.next()?.count == 1)
  }

  // MARK: Returned messages

  /// A refused message comes back as a draft in one transaction, with the refused address, the
  /// message as it was written (Bcc included), and its header fields; the sent file is let go.
  @Test func aRefusedMessageReturnsAsADraftWithItsReason() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let id = try await world.entry(in: .sending, of: world.first, "Refused", bcc: true)
    let other = try await world.entry(in: .sending, of: world.second, "Other", bcc: true)
    let entry = try #require(await store.outboxEntry(id))
    let copyFile = try #require(entry.sentCopyFile)
    let refused = SendFailure(
      reason: .recipientRefused, message: "550 5.1.1 No such user", address: "friend@example.org")

    let draft = try await store.returnToDrafts(id, reason: refused, at: at(30))
    #expect(try await store.outboxEntry(id) == nil)
    let returned = try #require(await store.draft(draft))
    #expect(returned.accountID == world.first.id)
    #expect(returned.returned?.reason == refused)
    #expect(returned.returned?.reason.address == "friend@example.org")
    #expect(returned.returned?.returnedAt == at(30))
    #expect(returned.returned?.file == copyFile)
    #expect(returned.returned?.messageIDHeader == entry.message.messageIDHeader)
    #expect(returned.content.subject == "Refused" && returned.content.to == entry.message.to)
    #expect(returned.content.bcc == entry.message.bcc)
    #expect(returned.content.references == entry.message.references)
    // The attempt in flight learns it at its next step and abandons.
    await #expect(throws: OutgoingMailError.outboxEntryNotFound(id)) {
      try await store.markEndOfData(id)
    }

    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.first) == [copyFile.name])
    #expect(
      try world.contents(copyFile, of: world.first) == SendingWorld.bytes("Refused", bcc: true))

    // The recipient limit, as the reason of another return.
    let limited = try await world.entry(in: .waiting, of: world.first, "Many")
    let limit = SendFailure(
      reason: .recipientLimit, message: "452 4.5.3 Too many recipients", acceptedRecipients: 100,
      limit: 100)
    let second = try await store.returnToDrafts(limited, reason: limit, at: at(40))
    #expect(try await store.draft(second)?.returned?.reason.acceptedRecipients == 100)

    // Edited: the message as it was written is let go, the reason kept.
    try await store.updateDraft(
      draft, returned.content, at: at(50), releasingReturnedFile: true)
    #expect(try await store.draft(draft)?.returned?.file == nil)
    #expect(try await store.draft(draft)?.returned?.reason == refused)
    try await world.expectNoOrphans()
    #expect(!world.filesOnDisk(world.first).contains(copyFile.name))
    #expect(try await store.outboxEntry(other)?.state == .sending)
  }

  // MARK: Sent copies

  /// A Sent copy is a local message in Sent without a UID, its body the copy's file, with an
  /// append queued; the server's UID proves it and lets go of the file.
  @Test func aSentCopyIsStoredLocallyAndAppended() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let sent = try world.sent(world.first)
    let id = try await world.entry(in: .awaitingAnswer, of: world.first, "Copied", bcc: true)
    let copyFile = try #require(await store.outboxEntry(id)?.sentCopyFile)
    let other = try await world.entry(in: .awaitingAnswer, of: world.second, "Other")

    await #expect(throws: MailStoreError.invalidAction("a Sent copy is filed in its own account")) {
      try await store.recordSent(id, at: at(1), copy: .append(to: world.sent(world.second)))
    }
    let copy = try #require(await store.recordSent(id, at: at(1), copy: .append(to: sent)))
    #expect(try await store.outboxEntry(id) == nil)
    let message = try #require(await store.message(copy))
    #expect(message.mailboxID == sent && message.uid == nil)
    #expect(message.header.subject == "Copied" && message.header.flags.contains(.seen))
    #expect(message.header.bcc == [EmailAddress(address: "hidden@example.org")])
    let operations = try await store.pendingOperations(of: world.first.id)
    #expect(operations.count == 1)
    let append = try #require(operations.first)
    #expect(append.kind == .append && append.messageID == copy && append.uid == nil)
    #expect(append.mailboxID == sent)
    #expect(try await store.pendingOperations(of: world.second.id).isEmpty)

    // Its body is the copy's file, Bcc header included.
    let body = try #require(await world.bodies.storedBody(copy, openedAt: nil))
    #expect(try Data(contentsOf: body.fileURL) == SendingWorld.bytes("Copied", bcc: true))
    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.first) == [copyFile.name])

    // The user reads it and flags it while the append waits; the flag waits behind it.
    try await store.record(.setFlag(.flagged, true), on: [copy])
    let proven = StoredUID(uid: 7, uidValidity: 42)
    #expect(try await store.completeOperation(append.id, revision: append.revision, newUID: proven))
    let stored = try #require(await store.message(copy))
    #expect(stored.uid == 7 && stored.mailboxID == sent)
    let flag = try #require(await store.pendingOperations(of: world.first.id).first)
    #expect(flag.uid == proven && flag.messageID == copy)
    // The server holds it now: the file is let go.
    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.first).isEmpty)
    #expect(try await world.bodies.storedBody(copy, openedAt: nil) == nil)
    #expect(try await store.outboxEntry(other)?.state == .awaitingAnswer)
  }

  /// A Sent copy the server refuses for good stays in Sent on this device only, marked and
  /// listed, its later actions undone; it can be retried or discarded, nothing else.
  @Test func aRefusedSentCopyIsKeptOnTheDeviceAndListed() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let sent = try world.sent(world.first)
    let archive = try world.mailbox("Archive", of: world.first)
    let id = try await world.entry(in: .awaitingAnswer, of: world.first, "Refused copy")
    let copy = try #require(await store.recordSent(id, at: at(1), copy: .append(to: sent)))
    let otherID = try await world.entry(in: .awaitingAnswer, of: world.second, "Other")
    let otherCopy = try #require(
      await store.recordSent(otherID, at: at(1), copy: .append(to: world.sent(world.second))))

    // The user flags it and moves it to the archive while the append waits.
    try await store.record(.setFlag(.flagged, true), on: [copy])
    try await store.record(.move(to: archive), on: [copy])
    let append = try #require(await store.pendingOperations(of: world.first.id).first)
    #expect(append.kind == .append)

    let undone = try await store.keepSentCopyOnDevice(
      append.id, serverAnswer: "554 Mailbox full", at: at(2))
    #expect(undone.count == 2)
    #expect(try await store.pendingOperations(of: world.first.id).isEmpty)
    let message = try #require(await store.message(copy))
    #expect(message.mailboxID == sent && message.uid == nil)
    #expect(!message.header.flags.contains(.flagged))
    let undoneActions = try await store.undoneActions(of: world.first.id)
    #expect(undoneActions.count == 2 && undoneActions.allSatisfy { $0.reason == .refused })
    var kept = try await store.sentCopiesKeptOnDevice(of: world.first.id)
    let keptCopy = try await world.sentCopyID(of: copy)
    #expect(kept.map(\.id) == [keptCopy] && kept.map(\.messageID) == [copy])
    #expect(kept.first?.reason == .refused && kept.first?.serverAnswer == "554 Mailbox full")
    #expect(kept.first?.keptAt == at(2) && kept.first?.sentAt == at(1))
    #expect(kept.first?.subject == "Refused copy" && kept.first?.mailboxID == sent)
    #expect(kept.first?.file.account == world.first.id && kept.first?.accountID == world.first.id)
    #expect(try await store.sentCopiesKeptOnDevice(of: world.second.id).isEmpty)
    // Its body is still the file on this device.
    #expect(try await world.bodies.storedBody(copy, openedAt: nil) != nil)

    await #expect(throws: MailStoreError.invalidAction(MailDatabase.keptSentCopyRefusal)) {
      try await store.record(.remove, on: [copy])
    }

    // Retried: a new append; refused again by the queue's own drop: kept again.
    let otherKept = try await world.sentCopyID(of: otherCopy)
    await #expect(throws: OutgoingMailError.sentCopyNotKept(otherKept)) {
      try await store.retrySentCopy(otherKept)
    }
    let retry = try await store.retrySentCopy(keptCopy)
    #expect(try await store.sentCopiesKeptOnDevice(of: world.first.id).isEmpty)
    #expect(try await store.pendingOperations(of: world.first.id).map(\.id) == [retry])
    #expect(try await store.dropOperation(retry, reason: .refused).isEmpty)
    kept = try await store.sentCopiesKeptOnDevice(of: world.first.id)
    #expect(kept.map(\.messageID) == [copy] && kept.first?.reason == .refused)
    #expect(kept.first?.serverAnswer == nil && kept.first?.keptAt == nil)
    #expect(try await store.undoneActions(of: world.first.id).count == 2)

    // Discarded by the user: gone, with its file.
    try await store.discardKeptSentCopy(keptCopy)
    #expect(try await store.message(copy) == nil)
    await #expect(throws: OutgoingMailError.sentCopyNotKept(keptCopy)) {
      try await store.discardKeptSentCopy(keptCopy)
    }
    await #expect(throws: OutgoingMailError.sentCopyNotKept(otherKept)) {
      try await store.discardKeptSentCopy(otherKept)
    }
    try await world.expectNoOrphans()
    #expect(world.filesOnDisk(world.first).isEmpty)
    #expect(world.filesOnDisk(world.second).count == 1)
    #expect(try await store.message(otherCopy)?.uid == nil)
  }

  // MARK: Removing an account

  /// An account with unsent mail is removed only with the user's consent to discard it; then
  /// its outbox, drafts and files go, and the other account's stay.
  @Test func removingAnAccountWithUnsentMailNeedsConsent() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let unsent = try await world.entry(in: .waiting, of: world.first, "Unsent", bcc: true)
    try await world.entry(in: .mayHaveBeenSent, of: world.first, "Maybe")
    try await world.entry(in: .sentCopyWaiting, of: world.first, "Sent")
    let draft = try await store.createDraft(
      DraftContent(subject: "D"), for: world.first.id, at: start)
    try await world.bodies.storeOutgoingFiles([.data(Data("a".utf8))], of: world.first.id) {
      files in
      try await store.addDraftAttachment(
        files[0], name: "a", mediaType: "text/plain", to: draft, at: start)
    }
    let otherEntry = try await world.entry(in: .queued, of: world.second, "Theirs", bcc: true)
    let otherDraft = try await store.createDraft(
      DraftContent(subject: "Theirs"), for: world.second.id, at: start)
    let otherFiles = world.filesOnDisk(world.second)
    #expect(try await store.unsentMailCount(of: world.first.id) == 2)
    let before = try await world.snapshot()

    await #expect(throws: OutgoingMailError.unsentMail(world.first.id, count: 2)) {
      try await store.deleteAccount(world.first.id)
    }
    await #expect(throws: OutgoingMailError.unsentMail(world.first.id, count: 2)) {
      try await store.deleteAccount(world.first.id, discardingUnsentMail: false)
    }
    #expect(try await world.snapshot() == before)
    #expect(try await store.accounts().count == 2)
    #expect(try await store.outboxEntry(unsent) != nil)

    try await store.deleteAccount(world.first.id, discardingUnsentMail: true)
    try world.bodies.removeAccount(world.first.id)
    #expect(try await store.accounts().map(\.id) == [world.second.id])
    #expect(try await store.outbox(of: world.first.id).isEmpty)
    #expect(try await store.drafts(of: world.first.id).isEmpty)
    #expect(
      !FileManager.default.fileExists(atPath: world.bodies.accountDirectory(world.first.id).path))
    #expect(try await store.outbox(of: world.second.id).map(\.id) == [otherEntry])
    #expect(try await store.drafts(of: world.second.id).map(\.id) == [otherDraft])
    #expect(world.filesOnDisk(world.second) == otherFiles && otherFiles.count == 2)
    try await world.expectNoOrphans()

    // Mail that is sent and waits only for its Sent copy is no unsent mail.
    try await store.discardOutboxEntry(otherEntry)
    try await world.entry(in: .sentCopyWaiting, of: world.second, "Sent")
    try await store.deleteAccount(world.second.id)
    #expect(try await store.accounts().isEmpty)
  }

  // MARK: Sent settings

  /// Sent settings default to none stored and round-trip per account; a chosen Sent is
  /// forgotten with its mailbox.
  @Test func sentSettingsRoundTripPerAccount() async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let sent = try world.sent(world.first)
    let archive = try world.mailbox("Archive", of: world.first)
    var settings = try await store.sentSettings(of: world.first.id)
    #expect(settings == SentSettings(markedMailbox: sent))
    #expect(settings.copyMode == nil && settings.sentMailbox == sent)

    try await store.setSentMailbox(archive, for: world.first.id)
    try await store.setSentCopyMode(.append, for: world.first.id)
    try await store.setOutgoingSizeLimit(25_000_000, for: world.first.id)
    settings = try await store.sentSettings(of: world.first.id)
    #expect(
      settings
        == SentSettings(
          markedMailbox: sent, chosenMailbox: archive, copyMode: .append,
          outgoingSizeLimit: 25_000_000))
    // The server's mark comes first.
    #expect(settings.sentMailbox == sent)
    #expect(
      try await store.sentSettings(of: world.second.id)
        == SentSettings(markedMailbox: world.sent(world.second)))

    try await store.setSentCopyMode(.providerFiles, for: world.first.id)
    #expect(try await store.sentSettings(of: world.first.id).copyMode == .providerFiles)
    try await store.setSentCopyMode(nil, for: world.first.id)
    #expect(try await store.sentSettings(of: world.first.id).copyMode == nil)
    try await store.setOutgoingSizeLimit(nil, for: world.first.id)
    #expect(try await store.sentSettings(of: world.first.id).outgoingSizeLimit == nil)

    await #expect(
      throws: MailStoreError.invalidAction("an account's Sent is one of its own mailboxes")
    ) {
      try await store.setSentMailbox(world.sent(world.second), for: world.first.id)
    }
    let missing = AccountID(rawValue: UUID())
    await #expect(throws: MailStoreError.accountNotFound(missing)) {
      try await store.sentSettings(of: missing)
    }

    // Without a mailbox marked as Sent, the chosen one is the Sent; gone with its mailbox.
    try await store.upsertMailboxes(
      [
        MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
        MailboxDescriptor(path: "Archive", delimiter: "/", role: .archive),
      ], for: world.first.id)
    settings = try await store.sentSettings(of: world.first.id)
    #expect(settings.markedMailbox == nil && settings.sentMailbox == archive)
    try await store.upsertMailboxes(
      [MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox)], for: world.first.id)
    #expect(try await store.sentSettings(of: world.first.id).sentMailbox == nil)
  }
}
