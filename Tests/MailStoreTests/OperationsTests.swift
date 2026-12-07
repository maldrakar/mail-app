import Foundation
import GRDB
import MailModel
import Testing

@testable import MailStore

/// The user's actions (0020): applied locally and queued in one transaction, kept by every sync
/// write, and undone, with everything after them, when dropped.
@Suite struct OperationsTests {
  /// A store with INBOX (UIDs 1 to 4 at validity 7), Archive (UIDs 1 and 2 at validity 9) and
  /// an empty Trash, all unread and unflagged.
  private struct Setup {
    var store: MailDatabase
    var account: Account
    var inbox: Mailbox
    var archive: Mailbox
    var trash: Mailbox
    /// The inbox's messages by UID.
    var ids: [UInt32: MessageID]

    func id(_ uid: UInt32) -> MessageID { ids[uid]! }
  }

  /// What a message's row holds, also while it is hidden.
  private struct Stored: Equatable {
    var mailbox: MailboxID
    var uid: UInt32?
    var uidValidity: UInt32?
    var subject: String?
    var flags: MessageFlags
    var isRemoved: Bool
  }

  private static func setUp() async throws -> Setup {
    let (store, account, boxes) = try await Fixtures.store(mailboxes: [
      MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
      MailboxDescriptor(path: "Archive", delimiter: "/", role: .archive),
      MailboxDescriptor(path: "Trash", delimiter: "/", role: .trash),
    ])
    func box(_ path: String) -> Mailbox { boxes.first { $0.path == path }! }
    let inbox = box("INBOX")
    try await store.writeMessages(
      Fixtures.headers(1...4), to: inbox.id, syncState: MailboxSyncState(uidValidity: 7, uidNext: 5)
    )
    try await store.writeMessages(
      Fixtures.headers(1...2), to: box("Archive").id,
      syncState: MailboxSyncState(uidValidity: 9, uidNext: 3))
    let page = try await store.messages(in: inbox.id, limit: 10)
    return Setup(
      store: store, account: account, inbox: inbox, archive: box("Archive"), trash: box("Trash"),
      ids: Dictionary(uniqueKeysWithValues: page.messages.map { ($0.header.uid, $0.id) }))
  }

  private static func stored(_ store: MailDatabase, _ id: MessageID) async throws -> Stored? {
    try await store.writer.read { db in
      try Row.fetchOne(db, sql: "SELECT * FROM message WHERE id = ?", arguments: [id.rawValue])
        .map { row in
          var flags: MessageFlags = []
          for (column, flag) in Rows.flagColumns where row[column] as Bool {
            flags.insert(flag)
          }
          return Stored(
            mailbox: MailboxID(rawValue: row["mailboxId"]),
            uid: (row["uid"] as Int64?).map { UInt32($0) },
            uidValidity: (row["uidValidity"] as Int64?).map { UInt32($0) },
            subject: row["subject"], flags: flags, isRemoved: row["isRemoved"])
        }
    }
  }

  private static func shown(_ store: MailDatabase, in mailbox: MailboxID) async throws
    -> [MessageID]
  {
    try await store.messages(in: mailbox, limit: 100).messages.map(\.id)
  }

  private static func summary(_ setup: Setup, _ mailbox: Mailbox) async throws -> MailboxSummary {
    try #require(
      try await setup.store.mailboxes(of: setup.account.id).first { $0.id == mailbox.id })
  }

  // MARK: - The schema

  @Test func aMessageMayHaveNoUIDAndAUIDIsStoredOnlyWithItsValidity() async throws {
    let s = try await Self.setUp()
    // Two moved messages in one mailbox, both without a UID there.
    try await s.store.record(.move(to: s.archive.id), on: [s.id(1), s.id(2)])
    for uid: UInt32 in [1, 2] {
      let moved = try #require(try await Self.stored(s.store, s.id(uid)))
      #expect(moved.mailbox == s.archive.id && moved.uid == nil && moved.uidValidity == nil)
      #expect(try await s.store.message(s.id(uid))?.uid == nil)
    }
    #expect(try await Self.stored(s.store, s.id(3))?.uidValidity == 7)
    #expect(try await s.store.message(s.id(3))?.uid == 3)

    try await s.store.writer.write { db in
      #expect(throws: DatabaseError.self) {
        try db.execute(
          sql: "UPDATE message SET uidValidity = NULL WHERE id = ?", arguments: [s.id(3).rawValue])
      }
      #expect(throws: DatabaseError.self) {
        try db.execute(
          sql: "UPDATE message SET uidValidity = 7 WHERE id = ?", arguments: [s.id(1).rawValue])
      }
    }
    // Headers without the validity their UIDs belong to are refused, sync state included.
    await #expect(throws: MailStoreError.validityMissing(s.inbox.id)) {
      try await s.store.writeMessages(
        [Fixtures.header(uid: 9)], to: s.inbox.id, syncState: MailboxSyncState(uidNext: 10))
    }
    #expect(try await s.store.syncState(of: s.inbox.id).uidValidity == 7)
  }

  // MARK: - Recording

  @Test func recordingChangesTheRowAndQueuesTheOperationAtomically() async throws {
    let s = try await Self.setUp()
    let queued = try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    #expect(try await Self.stored(s.store, s.id(1))?.flags == .seen)
    #expect(
      try await s.store.pendingOperations(of: s.account.id) == [
        PendingOperation(
          id: try #require(queued.first), accountID: s.account.id, messageID: s.id(1),
          kind: .setFlag(.seen, value: true, previousValue: false), mailboxID: s.inbox.id,
          uid: StoredUID(uid: 1, uidValidity: 7), revision: 0, progress: nil)
      ])

    // A failure on a later message leaves the earlier ones unchanged and nothing queued.
    let unknown = MessageID(rawValue: 999_999)
    await #expect(throws: MailStoreError.messageNotFound(unknown)) {
      try await s.store.record(.setFlag(.flagged, true), on: [s.id(2), unknown])
    }
    await #expect(throws: MailStoreError.messageNotFound(unknown)) {
      try await s.store.record(.move(to: s.archive.id), on: [s.id(3), unknown])
    }
    await #expect(throws: MailStoreError.messageNotFound(unknown)) {
      try await s.store.record(.remove, on: [s.id(4), unknown])
    }
    #expect(try await Self.stored(s.store, s.id(2))?.flags == [])
    #expect(try await Self.stored(s.store, s.id(3))?.mailbox == s.inbox.id)
    #expect(try await Self.stored(s.store, s.id(4))?.isRemoved == false)
    #expect(try await s.store.pendingOperations(of: s.account.id).map(\.id) == queued)

    // Actions that cannot apply change nothing either.
    await #expect(throws: MailStoreError.self) {
      try await s.store.record(.setFlag(.deleted, true), on: [s.id(2)])
    }
    await #expect(throws: MailStoreError.mailboxNotFound(MailboxID(rawValue: 999))) {
      try await s.store.record(.move(to: MailboxID(rawValue: 999)), on: [s.id(2)])
    }
    #expect(try await s.store.pendingOperations(of: s.account.id).map(\.id) == queued)

    // A move and a removal, each with what it changed recorded.
    let move = try await s.store.record(.move(to: s.archive.id), on: [s.id(2)])
    let remove = try await s.store.record(.remove, on: [s.id(3)])
    #expect(
      try await Self.stored(s.store, s.id(2))
        == Stored(
          mailbox: s.archive.id, uid: nil, uidValidity: nil, subject: "Message 2", flags: [],
          isRemoved: false))
    #expect(try await Self.stored(s.store, s.id(3))?.isRemoved == true)
    #expect(try await s.store.message(s.id(3)) == nil)
    let pending = try await s.store.pendingOperations(of: s.account.id)
    try #require(pending.map(\.id) == queued + move + remove)
    #expect(pending[1].kind == .move(to: s.archive.id) && pending[1].mailboxID == s.inbox.id)
    #expect(pending[1].uid == StoredUID(uid: 2, uidValidity: 7))
    #expect(pending[2].kind == .remove && pending[2].uid == StoredUID(uid: 3, uidValidity: 7))
    // Moving a message where it already is queues nothing.
    #expect(try await s.store.record(.move(to: s.archive.id), on: [s.id(2)]) == [])
  }

  @Test func flagActionsOnOneFlagOfOneMessageMergeIntoTheLast() async throws {
    let s = try await Self.setUp()
    let first = try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    let second = try await s.store.record(.setFlag(.seen, false), on: [s.id(1)])
    let third = try await s.store.record(.setFlag([.seen, .flagged], true), on: [s.id(1)])
    let other = try await s.store.record(.setFlag(.seen, true), on: [s.id(2)])
    #expect(second == first && third.first == first.first && third.count == 2)

    let pending = try await s.store.pendingOperations(of: s.account.id)
    try #require(pending.map(\.id) == third + other)
    #expect(pending[0].kind == .setFlag(.seen, value: true, previousValue: false))
    #expect(pending[0].revision == 2)
    #expect(pending[1].kind == .setFlag(.flagged, value: true, previousValue: false))
    #expect(pending[1].revision == 0)
    #expect(try await Self.stored(s.store, s.id(1))?.flags == [.seen, .flagged])
  }

  // MARK: - Sync writes

  @Test func writingHeadersKeepsPendingChanges() async throws {
    let s = try await Self.setUp()
    try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    try await s.store.record(.move(to: s.archive.id), on: [s.id(2)])
    try await s.store.record(.setFlag(.flagged, true), on: [s.id(2)])
    try await s.store.record(.remove, on: [s.id(3)])
    let pending = try await s.store.pendingOperations(of: s.account.id)

    // The server still reports every message as before the actions.
    try await s.store.writeMessages(
      [
        Fixtures.header(uid: 1), Fixtures.header(uid: 2, flags: .answered, subject: "Edited"),
        Fixtures.header(uid: 3),
      ], to: s.inbox.id, syncState: MailboxSyncState(uidValidity: 7, uidNext: 5))

    #expect(try await Self.stored(s.store, s.id(1))?.flags == .seen)
    // The moved message is updated where it is, not stored a second time in the inbox.
    #expect(
      try await Self.stored(s.store, s.id(2))
        == Stored(
          mailbox: s.archive.id, uid: nil, uidValidity: nil, subject: "Edited",
          flags: [.answered, .flagged], isRemoved: false))
    #expect(try await Self.stored(s.store, s.id(3))?.isRemoved == true)
    #expect(try await Self.shown(s.store, in: s.inbox.id) == [s.id(4), s.id(1)])
    #expect(try await s.store.pendingOperations(of: s.account.id) == pending)
  }

  @Test func flagChangesKeepPendingChanges() async throws {
    let s = try await Self.setUp()
    try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    try await s.store.record(.move(to: s.archive.id), on: [s.id(2)])
    try await s.store.record(.setFlag(.flagged, true), on: [s.id(2)])

    try await s.store.applyFlagChanges(
      [FlagChange(uids: [1, 2, 3], operation: .replace, flags: .answered)], in: s.inbox.id)

    #expect(try await Self.stored(s.store, s.id(1))?.flags == [.seen, .answered])
    // Applied to the moved message, with its own pending flag on top.
    let moved = try #require(try await Self.stored(s.store, s.id(2)))
    #expect(moved.flags == [.answered, .flagged] && moved.mailbox == s.archive.id)
    #expect(try await Self.stored(s.store, s.id(3))?.flags == .answered)
    #expect(try await s.store.pendingOperations(of: s.account.id).count == 3)
  }

  /// After every sync write the pending flag operations are applied again: the query reads the
  /// queue and looks each message up by its key, so a write to a large mailbox with nothing
  /// pending costs nothing per message of the mailbox.
  @Test func reapplyingPendingFlagsReadsTheQueueNotTheMailbox() async throws {
    let s = try await Self.setUp()
    let plan = try await s.store.writer.read { db in
      try Row.fetchAll(
        db, sql: "EXPLAIN QUERY PLAN \(MailDatabase.pendingFlagsQuery)",
        arguments: [s.inbox.id.rawValue, s.inbox.id.rawValue]
      ).map { $0["detail"] as String }
    }
    // The queue is the outer loop; each message is found by its key, never by its mailbox.
    let pendingOperation = try #require(plan.firstIndex { $0.contains("pendingOperation") })
    let message = try #require(plan.firstIndex { $0.contains(" message ") })
    #expect(pendingOperation < message, "\(plan)")
    #expect(plan[message].contains("INTEGER PRIMARY KEY"), "\(plan)")
    #expect(!plan.contains { $0.contains("message_") }, "\(plan)")

    // With nothing pending, a sync write leaves the server's flags as they are.
    try await s.store.writeMessages(
      [Fixtures.header(uid: 1, flags: .seen), Fixtures.header(uid: 2)], to: s.inbox.id,
      syncState: MailboxSyncState(uidValidity: 7, uidNext: 5))
    #expect(try await Self.stored(s.store, s.id(1))?.flags == .seen)
    #expect(try await Self.stored(s.store, s.id(2))?.flags == [])
  }

  /// A sync write applies again the pending flags of its mailbox's messages and of the ones a
  /// pending move took out of it, and only those: another mailbox's are applied again by that
  /// mailbox's writes.
  @Test func reapplyingPendingFlagsTakesTheMailboxsMessagesOnly() async throws {
    let s = try await Self.setUp()
    let archived = try #require(try await Self.shown(s.store, in: s.archive.id).first)
    try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    try await s.store.record(.move(to: s.archive.id), on: [s.id(2)])
    try await s.store.record(.setFlag(.flagged, true), on: [s.id(2)])
    try await s.store.record(.setFlag(.seen, true), on: [archived])
    // Rows changed under the queue, as a stale write could leave them.
    try await s.store.writer.write { db in
      try db.execute(
        sql: "UPDATE message SET isSeen = 0, isFlagged = 0 WHERE id IN (?, ?, ?)",
        arguments: [s.id(1).rawValue, s.id(2).rawValue, archived.rawValue])
    }

    try await s.store.writeMessages(
      [Fixtures.header(uid: 3)], to: s.inbox.id,
      syncState: MailboxSyncState(uidValidity: 7, uidNext: 5))
    #expect(try await Self.stored(s.store, s.id(1))?.flags == .seen)
    #expect(try await Self.stored(s.store, s.id(2))?.flags == .flagged)
    #expect(try await Self.stored(s.store, archived)?.flags == [])

    try await s.store.applyFlagChanges(
      [FlagChange(uids: [1], operation: .add, flags: .answered)], in: s.archive.id)
    #expect(try await Self.stored(s.store, archived)?.flags == .seen)
    #expect(try await s.store.pendingOperations(of: s.account.id).count == 4)
  }

  @Test func removalsKeepPendingChangesOrSettleThem() async throws {
    let s = try await Self.setUp()
    try await s.store.record(.move(to: s.archive.id), on: [s.id(2)])
    try await s.store.record(.remove, on: [s.id(3), s.id(4)])
    let move = try #require(try await s.store.pendingOperations(of: s.account.id).first)

    // The UID a pending move left behind vanishes: the moved message is untouched and its
    // move stays queued. Messages removed for good are gone as asked, nothing undone.
    try await s.store.removeMessages(uids: [2, 3], in: s.inbox.id)
    try await s.store.removeMessages(uidRanges: [4...4], in: s.inbox.id)
    #expect(try await Self.stored(s.store, s.id(2))?.mailbox == s.archive.id)
    #expect(try await Self.stored(s.store, s.id(3)) == nil)
    #expect(try await Self.stored(s.store, s.id(4)) == nil)
    #expect(try await s.store.pendingOperations(of: s.account.id) == [move])
    #expect(try await s.store.undoneActions(of: s.account.id) == [])

    // A message gone from the server takes its pending change with it, reported.
    try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    try await s.store.removeMessages(uids: [1], in: s.inbox.id)
    #expect(try await Self.stored(s.store, s.id(1)) == nil)
    #expect(try await s.store.pendingOperations(of: s.account.id) == [move])
    #expect(try await s.store.undoneActions(of: s.account.id).map(\.reason) == [.messageGone])
  }

  @Test func resetKeepsMessagesMovedInAndDropsWhatItVoids() async throws {
    let s = try await Self.setUp()
    try await s.store.record(.move(to: s.trash.id), on: [s.id(1)])
    try await s.store.record(.setFlag(.flagged, true), on: [s.id(1)])
    let archived = try #require(try await Self.shown(s.store, in: s.archive.id).first)
    try await s.store.record(.setFlag(.seen, true), on: [archived])

    // Resetting the target keeps the moved message, its change and its operations.
    try await s.store.resetMailbox(s.trash.id, syncState: MailboxSyncState(uidValidity: 3))
    #expect(try await Self.stored(s.store, s.id(1))?.flags == .flagged)
    #expect(try await s.store.pendingOperations(of: s.account.id).count == 3)

    // A reset voids the UIDs operations recorded in the mailbox: they are dropped, reported,
    // and the rows deleted (the reset's full fetch brings them back).
    try await s.store.resetMailbox(s.archive.id, syncState: MailboxSyncState(uidValidity: 10))
    #expect(try await Self.stored(s.store, archived) == nil)
    try await s.store.resetMailbox(s.inbox.id, syncState: MailboxSyncState(uidValidity: 8))
    #expect(try await Self.stored(s.store, s.id(1)) == nil)
    #expect(try await s.store.pendingOperations(of: s.account.id) == [])
    let undone = try await s.store.undoneActions(of: s.account.id)
    #expect(undone.map(\.messageID) == [archived, s.id(1), s.id(1)])
    #expect(undone.allSatisfy { $0.reason == .mailboxReset })
    #expect(
      undone.map(\.action) == [
        .setFlag(.seen, true), .setFlag(.flagged, true), .move(toPath: "Trash"),
      ])
  }

  @Test func resetKeepsARowAlreadyAtTheNewValidity() async throws {
    let s = try await Self.setUp()
    // A move into the never-synced Trash completed before the Trash's first sync.
    let move = try await s.store.record(.move(to: s.trash.id), on: [s.id(1)])
    try await s.store.completeOperation(
      move[0], revision: 0, newUID: StoredUID(uid: 5, uidValidity: 3))

    try await s.store.resetMailbox(s.trash.id, syncState: MailboxSyncState(uidValidity: 3))
    let kept = try #require(try await Self.stored(s.store, s.id(1)))
    #expect(kept.mailbox == s.trash.id && kept.uid == 5 && kept.uidValidity == 3)
    try await s.store.resetMailbox(s.trash.id, syncState: MailboxSyncState(uidValidity: 4))
    #expect(try await Self.stored(s.store, s.id(1)) == nil)
  }

  @Test func removingOneMessageTheServerNoLongerHasChecksItIsStillWhereItWasFetched() async throws {
    let s = try await Self.setUp()
    func uid(_ uid: UInt32, _ validity: UInt32 = 7) -> StoredUID {
      StoredUID(uid: uid, uidValidity: validity)
    }
    // A pending move: the UID it left behind vanishes, the move resolves it.
    let move = try await s.store.record(.move(to: s.archive.id), on: [s.id(1)])
    #expect(try await s.store.removeMessage(s.id(1), in: s.inbox.id, uid: uid(1)) == false)
    #expect(try await Self.stored(s.store, s.id(1))?.mailbox == s.archive.id)
    #expect(try await s.store.pendingOperations(of: s.account.id).map(\.id) == move)
    // The move completed: the message has its UID in the archive now.
    try await s.store.completeOperation(move[0], revision: 0, newUID: uid(3, 9))
    #expect(try await s.store.removeMessage(s.id(1), in: s.inbox.id, uid: uid(1)) == false)
    #expect(try await Self.stored(s.store, s.id(1))?.uid == 3)
    // A UID of another validity, or of another mailbox, names something else.
    #expect(try await s.store.removeMessage(s.id(2), in: s.inbox.id, uid: uid(2, 6)) == false)
    #expect(try await s.store.removeMessage(s.id(2), in: s.archive.id, uid: uid(2, 9)) == false)
    #expect(try await Self.stored(s.store, s.id(2)) != nil)
    #expect(try await s.store.undoneActions(of: s.account.id) == [])

    // Still there: deleted, a pending change dropped and reported, nothing to fetch again.
    try await s.store.record(.setFlag(.seen, true), on: [s.id(2)])
    #expect(try await s.store.removeMessage(s.id(2), in: s.inbox.id, uid: uid(2)))
    #expect(try await Self.stored(s.store, s.id(2)) == nil)
    let undone = try await s.store.undoneActions(of: s.account.id)
    #expect(undone.map(\.action) == [.setFlag(.seen, true)])
    #expect(undone.map(\.reason) == [.messageGone])
    #expect(try await s.store.refetchRequests(of: s.account.id) == [])
    // A message removed for good is gone as asked.
    try await s.store.record(.remove, on: [s.id(3)])
    #expect(try await s.store.removeMessage(s.id(3), in: s.inbox.id, uid: uid(3)))
    #expect(try await Self.stored(s.store, s.id(3)) == nil)
    #expect(try await s.store.undoneActions(of: s.account.id).count == 1)
    #expect(try await s.store.pendingOperations(of: s.account.id) == [])
  }

  @Test func aMailboxGoneFromTheServerTakesARemovalAsDone() async throws {
    let s = try await Self.setUp()
    let archived = try await Self.shown(s.store, in: s.archive.id)
    try #require(archived.count == 2)
    try await s.store.record(.remove, on: [archived[0]])
    try await s.store.record(.setFlag(.seen, true), on: [archived[1]])

    try await s.store.upsertMailboxes(
      [
        MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
        MailboxDescriptor(path: "Trash", delimiter: "/", role: .trash),
      ], for: s.account.id)
    #expect(try await s.store.pendingOperations(of: s.account.id) == [])
    // Only the flag change is reported undone.
    let undone = try await s.store.undoneActions(of: s.account.id)
    #expect(undone.map(\.messageID) == [archived[1]])
    #expect(undone.map(\.reason) == [.mailboxGone])
  }

  // MARK: - Dropping

  @Test func droppingRestoresTheRecordedFlags() async throws {
    let s = try await Self.setUp()
    try await s.store.applyFlagChanges(
      [FlagChange(uids: [2], operation: .add, flags: .flagged)], in: s.inbox.id)
    try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    try await s.store.record(.setFlag(.seen, false), on: [s.id(1)])
    try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    try await s.store.record(.setFlag(.flagged, false), on: [s.id(2)])

    for operation in try await s.store.pendingOperations(of: s.account.id) {
      let undone = try await s.store.dropOperation(operation.id, reason: .refused)
      #expect(undone.map(\.operationID) == [operation.id])
    }
    #expect(try await Self.stored(s.store, s.id(1))?.flags == [])
    #expect(try await Self.stored(s.store, s.id(2))?.flags == .flagged)
    #expect(try await s.store.pendingOperations(of: s.account.id) == [])
    // Dropping what is no longer queued does nothing.
    #expect(
      try await s.store.dropOperation(PendingOperationID(rawValue: 1), reason: .refused) == [])
  }

  @Test func droppingAMovePutsTheMessageBackInItsSource() async throws {
    let s = try await Self.setUp()
    let move = try await s.store.record(.move(to: s.archive.id), on: [s.id(2)])
    try await s.store.dropOperation(move[0], reason: .refused)
    #expect(
      try await Self.stored(s.store, s.id(2))
        == Stored(
          mailbox: s.inbox.id, uid: 2, uidValidity: 7, subject: "Message 2", flags: [],
          isRemoved: false))
    #expect(try await Self.shown(s.store, in: s.inbox.id).count == 4)

    // A move whose target mailbox is gone goes back too.
    try await s.store.record(.move(to: s.trash.id), on: [s.id(3)])
    try await s.store.upsertMailboxes(
      [
        MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
        MailboxDescriptor(path: "Archive", delimiter: "/", role: .archive),
      ], for: s.account.id)
    #expect(try await Self.stored(s.store, s.id(3))?.mailbox == s.inbox.id)
    #expect(try await Self.stored(s.store, s.id(3))?.uid == 3)
    let undone = try await s.store.undoneActions(of: s.account.id)
    #expect(undone.map(\.reason) == [.refused, .targetMailboxGone])
    #expect(undone.map(\.action) == [.move(toPath: "Archive"), .move(toPath: "Trash")])
  }

  @Test func droppingAMoveDeletesTheMessageWhenItsPlaceInTheSourceIsGone() async throws {
    let s = try await Self.setUp()
    // Its UID in the source was given to another message.
    let move = try await s.store.record(.move(to: s.archive.id), on: [s.id(2)])
    let archived = try #require(try await Self.shown(s.store, in: s.archive.id).last)
    let back = try await s.store.record(.move(to: s.inbox.id), on: [archived])
    try await s.store.completeOperation(
      back[0], revision: 0, newUID: StoredUID(uid: 2, uidValidity: 7))
    try await s.store.dropOperation(move[0], reason: .refused)
    #expect(try await Self.stored(s.store, s.id(2)) == nil)
    #expect(try await Self.stored(s.store, archived)?.uid == 2)

    // Its source has another validity since (as a first write of a new validity stores it).
    let other = try await s.store.record(.move(to: s.archive.id), on: [s.id(3)])
    try await s.store.writeMessages([], to: s.inbox.id, syncState: MailboxSyncState(uidValidity: 8))
    try await s.store.dropOperation(other[0], reason: .refused)
    #expect(try await Self.stored(s.store, s.id(3)) == nil)

    let undone = try await s.store.undoneActions(of: s.account.id)
    #expect(undone.map(\.messageID) == [s.id(2), s.id(3)])
    #expect(undone.allSatisfy { $0.reason == .refused && $0.action == .move(toPath: "Archive") })
    #expect(try await s.store.pendingOperations(of: s.account.id) == [])
  }

  @Test func undoneActionsAreObserved() async throws {
    let s = try await Self.setUp()
    var updates = s.store.observeUndoneActions(of: s.account.id).makeAsyncIterator()
    #expect(try await updates.next() == [])

    let seen = try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    try await s.store.dropOperation(seen[0], reason: .refused)
    let listed = try #require(try await updates.next())
    #expect(listed.map(\.operationID) == seen)
    try await s.store.removeUndoneActions(listed.map(\.id))
    #expect(try await updates.next() == [])
  }

  @Test func droppingForAMessageGoneFromTheServerDeletesItsRow() async throws {
    let s = try await Self.setUp()
    let queued = try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    let undone = try await s.store.dropOperation(queued[0], reason: .messageGone)
    #expect(undone.map(\.reason) == [.messageGone])
    #expect(try await Self.stored(s.store, s.id(1)) == nil)
    #expect(try await s.store.message(s.id(1)) == nil)
    #expect(try await s.store.pendingOperations(of: s.account.id) == [])
  }

  @Test func droppingDropsEveryLaterOperationOnTheMessageNewestFirst() async throws {
    let s = try await Self.setUp()
    let seen = try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    let move = try await s.store.record(.move(to: s.archive.id), on: [s.id(1)])
    let flagged = try await s.store.record(.setFlag(.flagged, true), on: [s.id(1)])
    let remove = try await s.store.record(.remove, on: [s.id(1)])
    let unrelated = try await s.store.record(.setFlag(.seen, true), on: [s.id(2)])
    // Queued behind the move, without a UID in the archive yet.
    let queuedUIDs = try await s.store.pendingOperations(of: s.account.id).map(\.uid)
    #expect(Array(queuedUIDs.dropFirst(2).prefix(2)) == [nil, nil])

    let undone = try await s.store.dropOperation(move[0], reason: .refused)
    #expect(undone.map(\.operationID) == remove + flagged + move)
    #expect(undone.allSatisfy { $0.droppedOperationID == move[0] })
    #expect(try await s.store.pendingOperations(of: s.account.id).map(\.id) == seen + unrelated)
    #expect(
      try await Self.stored(s.store, s.id(1))
        == Stored(
          mailbox: s.inbox.id, uid: 1, uidValidity: 7, subject: "Message 1", flags: .seen,
          isRemoved: false))
  }

  @Test func droppingRecordsEachUndoneActionWithItsMessage() async throws {
    let s = try await Self.setUp()
    let move = try await s.store.record(.move(to: s.archive.id), on: [s.id(1)])
    let seen = try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    let returned = try await s.store.dropOperation(move[0], reason: .messageGone)

    let listed = try await s.store.undoneActions(of: s.account.id)
    try #require(listed.count == 2)
    #expect(listed == returned)
    let sender = [EmailAddress(name: "Sender", address: "sender@example.com")]
    let received = Fixtures.baseDate.addingTimeInterval(60)
    #expect(
      listed == [
        UndoneAction(
          id: listed[0].id, accountID: s.account.id, operationID: seen[0],
          droppedOperationID: move[0], messageID: s.id(1), action: .setFlag(.seen, true),
          reason: .messageGone, mailboxPath: "Archive", subject: "Message 1", from: sender,
          receivedDate: received),
        UndoneAction(
          id: listed[1].id, accountID: s.account.id, operationID: move[0],
          droppedOperationID: move[0], messageID: s.id(1), action: .move(toPath: "Archive"),
          reason: .messageGone, mailboxPath: "INBOX", subject: "Message 1", from: sender,
          receivedDate: received),
      ])
    #expect(listed[0].id < listed[1].id)

    try await s.store.removeUndoneActions([listed[0].id])
    #expect(try await s.store.undoneActions(of: s.account.id) == [listed[1]])
    // The report and the queue go with their account.
    try await s.store.record(.setFlag(.seen, true), on: [s.id(2)])
    try await s.store.deleteAccount(s.account.id)
    #expect(try await s.store.undoneActions(of: s.account.id) == [])
  }

  @Test func droppingMarksTheMessagesForATargetedRefetch() async throws {
    let s = try await Self.setUp()
    let seen = try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    let move = try await s.store.record(.move(to: s.archive.id), on: [s.id(2)])
    let gone = try await s.store.record(.setFlag(.flagged, true), on: [s.id(3)])
    try await s.store.dropOperation(seen[0], reason: .refused)
    try await s.store.dropOperation(move[0], reason: .failed)
    try await s.store.dropOperation(gone[0], reason: .messageGone)

    // Not the message the server reported gone.
    let requests = try await s.store.refetchRequests(of: s.account.id)
    #expect(
      requests
        == [1, 2].map {
          RefetchRequest(mailboxID: s.inbox.id, uid: StoredUID(uid: $0, uidValidity: 7))
        })
    try #require(!requests.isEmpty)
    try await s.store.removeRefetchRequests([requests[0]])
    #expect(try await s.store.refetchRequests(of: s.account.id) == Array(requests.dropFirst()))
    // A reset's full fetch covers them.
    try await s.store.resetMailbox(s.inbox.id, syncState: MailboxSyncState(uidValidity: 8))
    #expect(try await s.store.refetchRequests(of: s.account.id) == [])
  }

  /// A dropped move asks for the message it held back in its target, at the validity it was
  /// held at, whichever path drops it; a completed move does not.
  @Test func droppingAMoveAsksForTheMessageItHeldBack() async throws {
    let s = try await Self.setUp()
    let refused = try await s.store.record(.move(to: s.archive.id), on: [s.id(1)])
    let reset = try await s.store.record(.move(to: s.archive.id), on: [s.id(2)])
    let stale = try await s.store.record(.move(to: s.archive.id), on: [s.id(3)])
    let done = try await s.store.record(.move(to: s.archive.id), on: [s.id(4)])
    try await s.store.setProgress("a", holding: StoredUID(uid: 5, uidValidity: 9), of: refused[0])
    try await s.store.setProgress("b", holding: StoredUID(uid: 6, uidValidity: 9), of: reset[0])
    // Held at a validity the archive no longer has.
    try await s.store.setProgress("c", holding: StoredUID(uid: 7, uidValidity: 8), of: stale[0])
    try await s.store.setProgress("d", holding: StoredUID(uid: 8, uidValidity: 9), of: done[0])

    try await s.store.dropOperation(refused[0], reason: .refused)
    try await s.store.dropOperation(stale[0], reason: .refused)
    try await s.store.completeOperation(
      done[0], revision: 0, newUID: StoredUID(uid: 8, uidValidity: 9))
    // A reset of the source drops the move within the sync write.
    try await s.store.resetMailbox(s.inbox.id, syncState: MailboxSyncState(uidValidity: 70))
    #expect(try await s.store.pendingOperations(of: s.account.id).isEmpty)
    let held = try await s.store.refetchRequests(of: s.account.id).filter {
      $0.mailboxID == s.archive.id
    }
    #expect(
      held
        == [5, 6].map {
          RefetchRequest(mailboxID: s.archive.id, uid: StoredUID(uid: $0, uidValidity: 9))
        })
  }

  /// The row of a proven copy is deleted only while nobody acted on it, checked in the
  /// deletion's own transaction.
  @Test func aRowIsRemovedOnlyWithoutOperations() async throws {
    let s = try await Self.setUp()
    try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    #expect(
      try await s.store.removeMessageWithoutOperations(
        StoredUID(uid: 1, uidValidity: 7), in: s.inbox.id) == false)
    #expect(try await Self.stored(s.store, s.id(1)) != nil)
    // Another validity names another message.
    #expect(
      try await s.store.removeMessageWithoutOperations(
        StoredUID(uid: 2, uidValidity: 6), in: s.inbox.id) == false)
    #expect(
      try await s.store.removeMessageWithoutOperations(
        StoredUID(uid: 2, uidValidity: 7), in: s.inbox.id))
    #expect(try await Self.stored(s.store, s.id(2)) == nil)
  }

  @Test func theChosenTrashIsOneOfTheAccountsMailboxesAndIsForgottenWithIt() async throws {
    let s = try await Self.setUp()
    #expect(try await s.store.chosenTrash(of: s.account.id) == nil)
    try await s.store.setChosenTrash(s.archive.id, for: s.account.id)
    #expect(try await s.store.chosenTrash(of: s.account.id) == s.archive.id)

    let other = Fixtures.account("Other")
    try await s.store.createAccount(other)
    let otherBoxes = try await s.store.upsertMailboxes(
      [MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox)], for: other.id)
    await #expect(
      throws: MailStoreError.invalidAction("an account's Trash is one of its own mailboxes")
    ) {
      try await s.store.setChosenTrash(otherBoxes[0].id, for: s.account.id)
    }
    await #expect(throws: MailStoreError.mailboxNotFound(MailboxID(rawValue: 999))) {
      try await s.store.setChosenTrash(MailboxID(rawValue: 999), for: s.account.id)
    }
    let unknown = AccountID()
    await #expect(throws: MailStoreError.accountNotFound(unknown)) {
      try await s.store.setChosenTrash(nil, for: unknown)
    }
    await #expect(throws: MailStoreError.accountNotFound(unknown)) {
      try await s.store.chosenTrash(of: unknown)
    }
    #expect(try await s.store.chosenTrash(of: s.account.id) == s.archive.id)

    // The mailbox is gone from the server.
    try await s.store.upsertMailboxes(
      [
        MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
        MailboxDescriptor(path: "Trash", delimiter: "/", role: .trash),
      ], for: s.account.id)
    #expect(try await s.store.chosenTrash(of: s.account.id) == nil)
    try await s.store.setChosenTrash(s.trash.id, for: s.account.id)
    try await s.store.setChosenTrash(nil, for: s.account.id)
    #expect(try await s.store.chosenTrash(of: s.account.id) == nil)
  }

  /// What a delete's plan was given: the message's Trash.
  private struct Planned: Error, Equatable {
    var trash: MailboxID?
  }

  /// The inbox is never an account's Trash: the store refuses to choose it, and an inbox that
  /// an earlier version stored as the Trash counts as no choice, so the user is asked again.
  @Test func theInboxIsNeverTheChosenTrash() async throws {
    let (store, account, boxes) = try await Fixtures.store(mailboxes: [
      MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
      MailboxDescriptor(path: "Archive", delimiter: "/", role: .archive),
    ])
    let inbox = try #require(boxes.first { $0.path == "INBOX" })
    let archive = try #require(boxes.first { $0.path == "Archive" })
    #expect(!inbox.mayBeChosenAsTrash)
    #expect(archive.mayBeChosenAsTrash)
    try await store.writeMessages(
      Fixtures.headers(1...1), to: inbox.id,
      syncState: MailboxSyncState(uidValidity: 7, uidNext: 2))
    let message = try #require(try await store.messages(in: inbox.id, limit: 1).messages.first)

    try await store.setChosenTrash(archive.id, for: account.id)
    await #expect(throws: MailStoreError.invalidAction(Mailbox.inboxAsTrashRefusal)) {
      try await store.setChosenTrash(inbox.id, for: account.id)
    }
    #expect(try await store.chosenTrash(of: account.id) == archive.id)
    await #expect(throws: Planned(trash: archive.id)) {
      try await store.record(on: [message.id]) { throw Planned(trash: $0.trash) }
    }

    // Stored by an earlier version, which let the inbox through.
    try await store.writer.write { db in
      try db.execute(
        sql: "UPDATE account SET trashMailboxId = ? WHERE id = ?",
        arguments: [inbox.id.rawValue, account.id.rawValue.uuidString])
    }
    #expect(try await store.chosenTrash(of: account.id) == nil)
    await #expect(throws: Planned(trash: nil)) {
      try await store.record(on: [message.id]) { throw Planned(trash: $0.trash) }
    }
  }

  // MARK: - Completing

  @Test func completingAMoveGivesTheMessageItsNewUID() async throws {
    let s = try await Self.setUp()
    let move = try await s.store.record(.move(to: s.archive.id), on: [s.id(1)])
    let seen = try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    // The archive's sync stored the server's copy before the move was resolved.
    try await s.store.writeMessages(
      [Fixtures.header(uid: 3)], to: s.archive.id,
      syncState: MailboxSyncState(uidValidity: 9, uidNext: 4))
    let copy = try #require(
      try await s.store.messages(in: s.archive.id, limit: 10).messages.first { $0.uid == 3 })

    #expect(
      try await s.store.completeOperation(
        move[0], revision: 0, newUID: StoredUID(uid: 3, uidValidity: 9)))
    #expect(try await Self.stored(s.store, copy.id) == nil)
    let moved = try #require(try await Self.stored(s.store, s.id(1)))
    #expect(moved.mailbox == s.archive.id && moved.uid == 3 && moved.uidValidity == 9)
    #expect(moved.flags == .seen)
    let pending = try await s.store.pendingOperations(of: s.account.id)
    #expect(pending.map(\.id) == seen)
    #expect(pending.first?.uid == StoredUID(uid: 3, uidValidity: 9))

    // A later action merged since the send keeps the operation queued.
    try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    #expect(try await s.store.completeOperation(seen[0], revision: 0) == false)
    #expect(try await s.store.completeOperation(seen[0], revision: 1))
    let remove = try await s.store.record(.remove, on: [s.id(2)])
    #expect(try await s.store.completeOperation(remove[0], revision: 0))
    #expect(try await Self.stored(s.store, s.id(2)) == nil)
    #expect(try await s.store.pendingOperations(of: s.account.id) == [])
  }

  // MARK: - Counts

  @Test func countsAndStoredRangesFollowTheServerAndUnreadFollowsTheLocalState() async throws {
    let s = try await Self.setUp()
    try await s.store.record(.move(to: s.archive.id), on: [s.id(2)])
    try await s.store.record(.setFlag(.seen, true), on: [s.id(1)])
    try await s.store.record(.remove, on: [s.id(3)])

    let inbox = try await Self.summary(s, s.inbox)
    #expect(inbox.totalCount == 2 && inbox.unreadCount == 1 && inbox.identifiedCount == 4)
    #expect(try await s.store.storedUIDRanges(in: s.inbox.id) == [1...4])
    let archive = try await Self.summary(s, s.archive)
    #expect(archive.totalCount == 3 && archive.unreadCount == 3 && archive.identifiedCount == 2)
    #expect(try await s.store.storedUIDRanges(in: s.archive.id) == [1...2])
  }
}
