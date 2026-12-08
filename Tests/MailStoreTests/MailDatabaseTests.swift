import Foundation
import GRDB
import MailModel
import Testing

@testable import MailStore

@Suite struct AccountTests {
  @Test func accountRoundTripsAndUpdates() async throws {
    let store = try MailDatabase.inMemory()
    var account = Fixtures.account()
    try await store.createAccount(account)
    #expect(try await store.accounts() == [account])
    #expect(account.bodyRetention == .days(90))

    account.displayName = "Renamed"
    account.bodyRetention = .keepEverything
    account.incoming.port = 143
    try await store.updateAccount(account)
    #expect(try await store.accounts() == [account])

    let stranger = AccountID()
    await #expect(throws: MailStoreError.accountNotFound(stranger)) {
      _ = try await store.upsertMailboxes([], for: stranger)
    }
  }

  @Test func updatingAMissingAccountThrows() async throws {
    let store = try MailDatabase.inMemory()
    let account = Fixtures.account()
    await #expect(throws: MailStoreError.accountNotFound(account.id)) {
      try await store.updateAccount(account)
    }
  }

  @Test func accountsWithSameMailboxesAndUIDsStaySeparate() async throws {
    let store = try MailDatabase.inMemory()
    let work = Fixtures.account("Work")
    let home = Fixtures.account("Home")
    try await store.createAccount(work)
    try await store.createAccount(home)
    let list = [
      MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
      MailboxDescriptor(path: "Sent", delimiter: "/", role: .sent),
    ]
    let workBoxes = try await store.upsertMailboxes(list, for: work.id)
    let homeBoxes = try await store.upsertMailboxes(list, for: home.id)
    #expect(Set(workBoxes.map(\.id)).isDisjoint(with: homeBoxes.map(\.id)))

    let workInbox = try #require(workBoxes.first { $0.role == .inbox })
    let homeInbox = try #require(homeBoxes.first { $0.role == .inbox })
    try await store.writeMessages(
      Fixtures.headers(1...10), to: workInbox.id, syncState: MailboxSyncState(uidValidity: 1))
    try await store.writeMessages(
      Fixtures.headers(5...12), to: homeInbox.id, syncState: MailboxSyncState(uidValidity: 2))

    let workPage = try await store.messages(in: workInbox.id, limit: 100)
    let homePage = try await store.messages(in: homeInbox.id, limit: 100)
    #expect(workPage.messages.map(\.header.uid) == Array((1...10).reversed()))
    #expect(homePage.messages.map(\.header.uid) == Array((5...12).reversed()))
    #expect(workPage.messages.allSatisfy { $0.accountID == work.id })
    #expect(homePage.messages.allSatisfy { $0.accountID == home.id })
    #expect(try await store.syncState(of: workInbox.id).uidValidity == 1)
    #expect(try await store.syncState(of: homeInbox.id).uidValidity == 2)

    try await store.deleteAccount(work.id)
    #expect(try await store.accounts() == [home])
    #expect(try await store.mailboxes(of: work.id).isEmpty)
    #expect(try await store.mailboxes(of: home.id).map(\.mailbox) == homeBoxes)
    #expect(try await store.messages(in: homeInbox.id, limit: 100) == homePage)
    let orphans = try await store.writer.read { db in
      try Int.fetchOne(
        db, sql: "SELECT COUNT(*) FROM message WHERE mailboxId = ?",
        arguments: [workInbox.id.rawValue])
    }
    #expect(orphans == 0)
  }
}

@Suite struct MessageWriteTests {
  @Test func batchAndSyncStateAreAtomic() async throws {
    let (store, _, boxes) = try await Fixtures.store()
    let inbox = boxes[0].id
    let firstState = MailboxSyncState(
      uidValidity: 7, uidNext: 11, highestModSequence: 100, progressCursor: "10")
    try await store.writeMessages(Fixtures.headers(1...10), to: inbox, syncState: firstState)

    // UID 0 violates the schema's check constraint halfway through the batch.
    var failing = Fixtures.headers(11...20)
    failing.insert(Fixtures.header(uid: 0), at: 5)
    let newState = MailboxSyncState(
      uidValidity: 7, uidNext: 21, highestModSequence: 200, progressCursor: "20")
    await #expect(throws: DatabaseError.self) {
      try await store.writeMessages(failing, to: inbox, syncState: newState)
    }

    #expect(try await store.syncState(of: inbox) == firstState)
    #expect(try await store.storedUIDRanges(in: inbox) == [1...10])
  }

  @Test func writingToAMissingMailboxThrows() async throws {
    let (store, _, _) = try await Fixtures.store()
    let missing = MailboxID(rawValue: 999)
    await #expect(throws: MailStoreError.mailboxNotFound(missing)) {
      try await store.writeMessages(
        Fixtures.headers(1...2), to: missing, syncState: MailboxSyncState(uidValidity: 1))
    }
    await #expect(throws: MailStoreError.mailboxNotFound(missing)) {
      try await store.removeMessages(uids: [1], in: missing)
    }
  }

  @Test func upsertOfTheSameUIDUpdates() async throws {
    let (store, _, boxes) = try await Fixtures.store()
    let inbox = boxes[0].id
    try await store.writeMessages(
      [Fixtures.header(uid: 3, subject: "Old")], to: inbox,
      syncState: MailboxSyncState(uidValidity: 1))
    let before = try await store.messages(in: inbox, limit: 10).messages
    try await store.writeMessages(
      [Fixtures.header(uid: 3, flags: .seen, subject: "New")], to: inbox,
      syncState: MailboxSyncState(uidValidity: 1))
    let after = try await store.messages(in: inbox, limit: 10).messages

    #expect(after.count == 1)
    #expect(after[0].id == before[0].id)
    #expect(after[0].header.subject == "New")
    #expect(after[0].header.flags == .seen)
  }

  @Test func headerFieldsRoundTrip() async throws {
    let (store, account, boxes) = try await Fixtures.store()
    let header = MessageHeader(
      uid: 42,
      messageIDHeader: "<a@b>",
      inReplyTo: "<parent@b>",
      references: ["<root@b>", "<parent@b>"],
      subject: "Hello",
      from: [EmailAddress(name: "Ann", address: "ann@example.com")],
      to: [EmailAddress(address: "bob@example.com"), EmailAddress(address: "cy@example.com")],
      cc: [EmailAddress(name: "Dee", address: "dee@example.com")],
      bcc: [EmailAddress(address: "eve@example.com")],
      replyTo: [EmailAddress(address: "list@example.com")],
      sentDate: Fixtures.baseDate,
      receivedDate: Fixtures.baseDate.addingTimeInterval(5),
      size: 12_345,
      flags: [.seen, .answered, .flagged, .deleted, .draft],
      keywords: ["$Forwarded", "Work"],
      bodyStructure: Data([1, 2, 3])
    )
    try await store.writeMessages(
      [header], to: boxes[0].id, syncState: MailboxSyncState(uidValidity: 1))
    let message = try #require(try await store.messages(in: boxes[0].id, limit: 1).messages.first)
    #expect(message.header == header)
    #expect(message.accountID == account.id)
    #expect(message.mailboxID == boxes[0].id)
    #expect(message.bodyState == .notDownloaded)
  }

  @Test func flagChanges() async throws {
    let (store, _, boxes) = try await Fixtures.store()
    let inbox = boxes[0].id
    try await store.writeMessages(
      Fixtures.headers(1...4), to: inbox,
      syncState: MailboxSyncState(uidValidity: 7, uidNext: 5, highestModSequence: 50))

    try await store.applyFlagChanges(
      [
        FlagChange(uids: [1, 2, 3], operation: .add, flags: [.seen], keywords: ["Work"]),
        FlagChange(uids: [2], operation: .add, flags: [.flagged]),
        FlagChange(uids: [3], operation: .remove, flags: [.seen], keywords: ["Work"]),
        FlagChange(uids: [4], operation: .replace, flags: [.answered], keywords: ["$Junk"]),
        FlagChange(uids: [99], operation: .add, flags: [.seen]),
      ],
      in: inbox,
      syncState: MailboxSyncStateUpdate(highestModSequence: 55))

    let byUID = Dictionary(
      uniqueKeysWithValues: try await store.messages(in: inbox, limit: 10).messages.map {
        ($0.header.uid, $0.header)
      })
    #expect(byUID[1]?.flags == [.seen])
    #expect(byUID[1]?.keywords == ["Work"])
    #expect(byUID[2]?.flags == [.seen, .flagged])
    #expect(byUID[3]?.flags == [])
    #expect(byUID[3]?.keywords == [])
    #expect(byUID[4]?.flags == [.answered])
    #expect(byUID[4]?.keywords == ["$Junk"])
    #expect(
      try await store.syncState(of: inbox)
        == MailboxSyncState(uidValidity: 7, uidNext: 5, highestModSequence: 55))

    try await store.applyFlagChanges(
      [FlagChange(uids: [1, 2], operation: .replace, flags: [])], in: inbox)
    let cleared = try await store.messages(in: inbox, limit: 10).messages.filter {
      $0.header.uid <= 2
    }
    #expect(cleared.allSatisfy { $0.header.flags.isEmpty && $0.header.keywords.isEmpty })
  }

  @Test func removalByUIDSetAndStoredRanges() async throws {
    let (store, _, boxes) = try await Fixtures.store()
    let inbox = boxes[0].id
    try await store.writeMessages(
      Fixtures.headers(1...20), to: inbox, syncState: MailboxSyncState(uidValidity: 3))
    try await store.removeMessages(
      uids: [3, 4, 10, 15, 16, 17, 20, 50], in: inbox,
      syncState: MailboxSyncStateUpdate(uidNext: 21))

    #expect(
      try await store.storedUIDRanges(in: inbox) == [1...2, 5...9, 11...14, 18...19])
    #expect(try await store.syncState(of: inbox) == MailboxSyncState(uidValidity: 3, uidNext: 21))
    #expect(try await store.storedUIDRanges(in: boxes[0].id).map(\.count).reduce(0, +) == 13)
  }

  @Test func flagChangeKeepsUntouchedSyncStateFields() async throws {
    let (store, _, boxes) = try await Fixtures.store()
    let inbox = boxes[0].id
    let stored = MailboxSyncState(
      uidValidity: 7, uidNext: 11, highestModSequence: 100, progressCursor: "resume-here")
    try await store.writeMessages(Fixtures.headers(1...10), to: inbox, syncState: stored)

    // An empty update changes nothing.
    try await store.applyFlagChanges(
      [FlagChange(uids: [1], operation: .add, flags: .seen)], in: inbox)
    #expect(try await store.syncState(of: inbox) == stored)

    try await store.applyFlagChanges(
      [FlagChange(uids: [2], operation: .add, flags: .seen)], in: inbox,
      syncState: MailboxSyncStateUpdate(highestModSequence: 120))
    var expected = stored
    expected.highestModSequence = 120
    #expect(try await store.syncState(of: inbox) == expected)

    try await store.applyFlagChanges(
      [], in: inbox, syncState: MailboxSyncStateUpdate(progressCursor: .set("next")))
    expected.progressCursor = "next"
    #expect(try await store.syncState(of: inbox) == expected)

    try await store.applyFlagChanges(
      [], in: inbox, syncState: MailboxSyncStateUpdate(uidNext: 12, progressCursor: .clear))
    expected.uidNext = 12
    expected.progressCursor = nil
    #expect(try await store.syncState(of: inbox) == expected)

    let missing = MailboxID(rawValue: 999)
    await #expect(throws: MailStoreError.mailboxNotFound(missing)) {
      try await store.applyFlagChanges(
        [], in: missing, syncState: MailboxSyncStateUpdate(highestModSequence: 1))
    }
  }

  @Test func removalKeepsUntouchedSyncStateFields() async throws {
    let (store, _, boxes) = try await Fixtures.store()
    let inbox = boxes[0].id
    let stored = MailboxSyncState(
      uidValidity: 7, uidNext: 11, highestModSequence: 100, progressCursor: "resume-here")
    try await store.writeMessages(Fixtures.headers(1...10), to: inbox, syncState: stored)

    try await store.removeMessages(uids: [1], in: inbox)
    #expect(try await store.syncState(of: inbox) == stored)

    try await store.removeMessages(
      uids: [2], in: inbox, syncState: MailboxSyncStateUpdate(highestModSequence: 130))
    var expected = stored
    expected.highestModSequence = 130
    #expect(try await store.syncState(of: inbox) == expected)

    try await store.removeMessages(
      uidRanges: [3...4], in: inbox, syncState: MailboxSyncStateUpdate(uidNext: 15))
    expected.uidNext = 15
    #expect(try await store.syncState(of: inbox) == expected)
    #expect(try await store.storedUIDRanges(in: inbox) == [5...10])
  }

  @Test func removalByUIDRanges() async throws {
    let (store, _, boxes) = try await Fixtures.store(mailboxes: [
      MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
      MailboxDescriptor(path: "Archive", delimiter: "/", role: .archive),
    ])
    let inbox = try #require(boxes.first { $0.role == .inbox }).id
    let archive = try #require(boxes.first { $0.role == .archive }).id
    try await store.writeMessages(
      Fixtures.headers(1...30), to: inbox, syncState: MailboxSyncState(uidValidity: 1))
    try await store.writeMessages(
      Fixtures.headers(1...30), to: archive, syncState: MailboxSyncState(uidValidity: 2))

    // Single-UID, overlapping and out-of-range ranges, in no particular order.
    try await store.removeMessages(
      uidRanges: [20...24, 3...5, 10...10, 22...26, 29...100_000], in: inbox)

    #expect(
      try await store.storedUIDRanges(in: inbox) == [1...2, 6...9, 11...19, 27...28])
    #expect(try await store.storedUIDRanges(in: archive) == [1...30])

    // The whole UID space in one statement.
    try await store.removeMessages(uidRanges: [1...UInt32.max], in: inbox)
    #expect(try await store.storedUIDRanges(in: inbox).isEmpty)
    #expect(try await store.storedUIDRanges(in: archive) == [1...30])

    let missing = MailboxID(rawValue: 999)
    await #expect(throws: MailStoreError.mailboxNotFound(missing)) {
      try await store.removeMessages(uidRanges: [1...2], in: missing)
    }
  }

  @Test func removalOfManyUIDs() async throws {
    let (store, _, boxes) = try await Fixtures.store()
    let inbox = boxes[0].id
    try await store.writeMessages(
      Fixtures.headers(1...1_200), to: inbox, syncState: MailboxSyncState(uidValidity: 1))
    try await store.removeMessages(uids: Array(1...1_100), in: inbox)
    #expect(try await store.storedUIDRanges(in: inbox) == [1_101...1_200])
  }

  @Test func resetDropsMessagesAndSyncState() async throws {
    let (store, _, boxes) = try await Fixtures.store(mailboxes: [
      MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
      MailboxDescriptor(path: "Archive", delimiter: "/", role: .archive),
    ])
    let archive = try #require(boxes.first { $0.role == .archive }).id
    let inbox = try #require(boxes.first { $0.role == .inbox }).id
    try await store.writeMessages(
      Fixtures.headers(1...5), to: inbox,
      syncState: MailboxSyncState(uidValidity: 1, uidNext: 6))
    try await store.writeMessages(
      Fixtures.headers(1...5), to: archive, syncState: MailboxSyncState(uidValidity: 3))

    try await store.resetMailbox(inbox)

    #expect(try await store.syncState(of: inbox) == MailboxSyncState())
    #expect(try await store.storedUIDRanges(in: inbox).isEmpty)
    #expect(try await store.storedUIDRanges(in: archive) == [1...5])
    #expect(try await store.syncState(of: archive).uidValidity == 3)
    #expect(try await store.mailboxes(of: boxes[0].accountID).count == 2)
  }

  /// A listing that matches what is stored writes no row (a write would count as a change of
  /// `mailbox` for every observation that reads it); a changed delimiter or role is written.
  /// The result is the stored mailboxes either way.
  @Test func mailboxListUpsertWritesOnlyChangedMailboxes() async throws {
    // In the order of the result, by path.
    var listing = [
      MailboxDescriptor(path: "Flat", delimiter: nil),
      MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
      MailboxDescriptor(path: "Sent", delimiter: "/", role: .sent),
    ]
    let (store, account, boxes) = try await Fixtures.store(mailboxes: listing)
    #expect(boxes.map(\.path) == listing.map(\.path))
    /// Lists `listing` and returns the result and how many rows the write changed.
    func relist() async throws -> ([Mailbox], Int) {
      let before = try await store.writer.write { $0.totalChangesCount }
      let result = try await store.upsertMailboxes(listing, for: account.id)
      let after = try await store.writer.write { $0.totalChangesCount }
      return (result, after - before)
    }

    var (result, changed) = try await relist()
    #expect(changed == 0)
    #expect(result == boxes)

    listing[2] = MailboxDescriptor(path: "Sent", delimiter: ".", role: .sent)
    (result, changed) = try await relist()
    #expect(changed == 1)
    var expected = boxes
    expected[2].delimiter = "."
    #expect(result == expected)

    listing[0] = MailboxDescriptor(path: "Flat", delimiter: nil, role: .archive)
    (result, changed) = try await relist()
    #expect(changed == 1)
    expected[0].role = .archive
    #expect(result == expected)

    listing[0] = MailboxDescriptor(path: "Flat", delimiter: "/", role: .archive)
    (result, changed) = try await relist()
    #expect(changed == 1)
    expected[0].delimiter = "/"
    #expect(result == expected)

    (result, changed) = try await relist()
    #expect(changed == 0)
    #expect(result == expected)
  }

  @Test func mailboxListUpsertRemovesVanishedMailboxes() async throws {
    let (store, account, boxes) = try await Fixtures.store(mailboxes: [
      MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
      MailboxDescriptor(path: "Old", delimiter: "/"),
    ])
    let inbox = try #require(boxes.first { $0.path == "INBOX" })
    let old = try #require(boxes.first { $0.path == "Old" })
    try await store.writeMessages(
      Fixtures.headers(1...3), to: inbox.id, syncState: MailboxSyncState(uidValidity: 9))
    try await store.writeMessages(
      Fixtures.headers(1...3), to: old.id, syncState: MailboxSyncState(uidValidity: 1))

    let updated = try await store.upsertMailboxes(
      [
        MailboxDescriptor(path: "INBOX", delimiter: ".", role: .inbox),
        MailboxDescriptor(path: "New", delimiter: ".", role: .archive),
      ],
      for: account.id)

    #expect(updated.map(\.path) == ["INBOX", "New"])
    let newInbox = try #require(updated.first { $0.path == "INBOX" })
    #expect(newInbox.id == inbox.id)
    #expect(newInbox.delimiter == ".")
    #expect(try await store.syncState(of: inbox.id).uidValidity == 9)
    #expect(try await store.storedUIDRanges(in: inbox.id) == [1...3])
    await #expect(throws: MailStoreError.mailboxNotFound(old.id)) {
      _ = try await store.syncState(of: old.id)
    }
    let orphans = try await store.writer.read { db in
      try Int.fetchOne(
        db, sql: "SELECT COUNT(*) FROM message WHERE mailboxId = ?", arguments: [old.id.rawValue])
    }
    #expect(orphans == 0)
  }

  @Test func countsFollowFlagChangesAndRemovals() async throws {
    let (store, account, boxes) = try await Fixtures.store()
    let inbox = boxes[0].id
    try await store.writeMessages(
      Fixtures.headers(1...10), to: inbox, syncState: MailboxSyncState(uidValidity: 1))
    try await store.writeMessages(
      Fixtures.headers(11...15, flags: .seen), to: inbox,
      syncState: MailboxSyncState(uidValidity: 1))

    func counts() async throws -> (Int, Int) {
      let summary = try #require(try await store.mailboxes(of: account.id).first)
      return (summary.totalCount, summary.unreadCount)
    }
    #expect(try await counts() == (15, 10))

    try await store.applyFlagChanges(
      [FlagChange(uids: [1, 2, 3], operation: .add, flags: .seen)], in: inbox)
    #expect(try await counts() == (15, 7))

    try await store.applyFlagChanges(
      [FlagChange(uids: [11], operation: .remove, flags: .seen)], in: inbox)
    #expect(try await counts() == (15, 8))

    try await store.removeMessages(uids: [4, 5, 12], in: inbox)
    #expect(try await counts() == (12, 6))
  }
}

@Suite struct PagingTests {
  @Test func pagesVisitEveryMessageOnceNewestFirstWithEqualDates() async throws {
    let (store, _, boxes) = try await Fixtures.store()
    let inbox = boxes[0].id
    // Groups of seven messages share each date, so pages split groups of equal dates.
    let headers = (1...100).map { uid in
      Fixtures.header(
        uid: UInt32(uid), received: Fixtures.baseDate.addingTimeInterval(Double(uid / 7) * 60))
    }
    try await store.writeMessages(
      headers.shuffled(), to: inbox, syncState: MailboxSyncState(uidValidity: 1))

    var seen: [Message] = []
    var cursor: MessageCursor?
    var pageCount = 0
    repeat {
      let page = try await store.messages(in: inbox, after: cursor, limit: 9)
      seen += page.messages
      cursor = page.nextCursor
      pageCount += 1
    } while cursor != nil

    #expect(pageCount == 12)
    #expect(seen.count == 100)
    #expect(Set(seen.map(\.header.uid)).count == 100)
    let keys = seen.map { ($0.header.receivedDate, $0.id.rawValue) }
    #expect(zip(keys, keys.dropFirst()).allSatisfy { $0.0 > $1.0 || ($0.0 == $1.0 && $0.1 > $1.1) })
  }

  @Test func pagingIsStableWhenNewMailArrives() async throws {
    let (store, _, boxes) = try await Fixtures.store()
    let inbox = boxes[0].id
    try await store.writeMessages(
      Fixtures.headers(1...20), to: inbox, syncState: MailboxSyncState(uidValidity: 1))
    let first = try await store.messages(in: inbox, limit: 10)
    try await store.writeMessages(
      Fixtures.headers(21...25), to: inbox, syncState: MailboxSyncState(uidValidity: 1))
    let second = try await store.messages(in: inbox, after: first.nextCursor, limit: 10)
    #expect(second.messages.map(\.header.uid) == Array((1...10).reversed()))
    #expect(second.nextCursor == nil)
  }

  @Test func unifiedInboxAcrossAccountsIsNewestFirst() async throws {
    let store = try MailDatabase.inMemory()
    let work = Fixtures.account("Work")
    let home = Fixtures.account("Home")
    try await store.createAccount(work)
    try await store.createAccount(home)
    let list = [
      MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
      MailboxDescriptor(path: "Sent", delimiter: "/", role: .sent),
    ]
    let workBoxes = try await store.upsertMailboxes(list, for: work.id)
    let homeBoxes = try await store.upsertMailboxes(list, for: home.id)
    let date = Fixtures.baseDate
    // Work has odd minutes, home even ones, and the sent mailboxes have newer mail that must
    // not show up.
    try await store.writeMessages(
      (1...5).map { Fixtures.header(uid: UInt32($0), received: date + Double(2 * $0 - 1) * 60) },
      to: workBoxes[0].id, syncState: MailboxSyncState(uidValidity: 1))
    try await store.writeMessages(
      (1...5).map { Fixtures.header(uid: UInt32($0), received: date + Double(2 * $0) * 60) },
      to: homeBoxes[0].id, syncState: MailboxSyncState(uidValidity: 1))
    try await store.writeMessages(
      [Fixtures.header(uid: 1, received: date + 3_600)], to: workBoxes[1].id,
      syncState: MailboxSyncState(uidValidity: 1))

    let first = try await store.unifiedMessages(role: .inbox, limit: 4)
    let second = try await store.unifiedMessages(role: .inbox, after: first.nextCursor, limit: 10)
    let all = first.messages + second.messages
    #expect(second.nextCursor == nil)
    #expect(all.count == 10)
    #expect(all.map(\.header.receivedDate) == (1...10).reversed().map { date + Double($0) * 60 })
    #expect(
      all.map(\.accountID) == (1...10).reversed().map { $0.isMultiple(of: 2) ? home.id : work.id })
  }
}

@Suite(.timeLimit(.minutes(1))) struct ObservationTests {
  @Test func messagePageObservationIgnoresOtherMailboxes() async throws {
    let (store, _, boxes) = try await Fixtures.store(mailboxes: [
      MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
      MailboxDescriptor(path: "Other", delimiter: "/"),
    ])
    let inbox = try #require(boxes.first { $0.role == .inbox }).id
    let other = try #require(boxes.first { $0.path == "Other" }).id
    try await store.writeMessages(
      [Fixtures.header(uid: 1)], to: inbox, syncState: .init(uidValidity: 1))

    var iterator = store.observeMessages(in: inbox, limit: 10).makeAsyncIterator()
    let initial = try await iterator.next()
    #expect(initial?.messages.map(\.header.uid) == [1])

    // A change to another mailbox must not produce a value: the next value has to be the one
    // after the inbox write.
    try await store.writeMessages(
      [Fixtures.header(uid: 7)], to: other, syncState: .init(uidValidity: 1))
    try await store.writeMessages(
      [Fixtures.header(uid: 2)], to: inbox, syncState: .init(uidValidity: 1))
    let next = try await iterator.next()
    #expect(next?.messages.map(\.header.uid) == [2, 1])
  }

  @Test func mailboxListObservationFollowsCountsAndList() async throws {
    let (store, account, boxes) = try await Fixtures.store()
    let inbox = boxes[0].id
    let otherAccount = Fixtures.account("Other")
    try await store.createAccount(otherAccount)
    let otherInbox = try await store.upsertMailboxes(
      [MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox)], for: otherAccount.id)[0]

    var iterator = store.observeMailboxes(of: account.id).makeAsyncIterator()
    let initial = try await iterator.next()
    #expect(initial?.map(\.unreadCount) == [0])

    try await store.writeMessages(
      Fixtures.headers(1...3), to: otherInbox.id, syncState: .init(uidValidity: 1))
    try await store.writeMessages(
      Fixtures.headers(1...3), to: inbox, syncState: .init(uidValidity: 1))
    let afterWrite = try await iterator.next()
    #expect(afterWrite?.map(\.unreadCount) == [3])

    try await store.upsertMailboxes(
      [
        MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
        MailboxDescriptor(path: "Sent", delimiter: "/", role: .sent),
      ], for: account.id)
    let afterList = try await iterator.next()
    #expect(afterList?.map(\.mailbox.path) == ["INBOX", "Sent"])
  }

  @Test func slowMessagePageConsumerGetsTheNewestPageOnly() async throws {
    let (store, _, boxes) = try await Fixtures.store()
    let inbox = boxes[0].id
    let scheduler = DeliverySignallingScheduler()
    var deliveries = scheduler.deliveries.makeAsyncIterator()
    var pages = store.observeMessages(in: inbox, after: nil, limit: 100, scheduling: scheduler)
      .makeAsyncIterator()
    #expect(try await pages.next()?.messages.isEmpty == true)
    _ = await deliveries.next()

    // The consumer does not read during five writes. Waiting for each delivery makes sure every
    // intermediate page has reached the sequence's buffer before the consumer reads again.
    for uid: UInt32 in 1...5 {
      try await store.writeMessages(
        [Fixtures.header(uid: uid)], to: inbox, syncState: .init(uidValidity: 1))
      _ = await deliveries.next()
    }
    #expect(try await pages.next()?.messages.map(\.header.uid) == [5, 4, 3, 2, 1])

    // No older page is left queued: the next value is the one after the next write.
    try await store.writeMessages(
      [Fixtures.header(uid: 6)], to: inbox, syncState: .init(uidValidity: 1))
    #expect(try await pages.next()?.messages.map(\.header.uid) == [6, 5, 4, 3, 2, 1])
  }

  @Test func slowMailboxListConsumerGetsTheNewestListOnly() async throws {
    let (store, account, boxes) = try await Fixtures.store()
    let inbox = boxes[0].id
    let scheduler = DeliverySignallingScheduler()
    var deliveries = scheduler.deliveries.makeAsyncIterator()
    var lists = store.observeMailboxes(of: account.id, scheduling: scheduler).makeAsyncIterator()
    #expect(try await lists.next()?.map(\.totalCount) == [0])
    _ = await deliveries.next()

    for uid: UInt32 in 1...5 {
      try await store.writeMessages(
        [Fixtures.header(uid: uid)], to: inbox, syncState: .init(uidValidity: 1))
      _ = await deliveries.next()
    }
    #expect(try await lists.next()?.map(\.totalCount) == [5])

    try await store.writeMessages(
      [Fixtures.header(uid: 6)], to: inbox, syncState: .init(uidValidity: 1))
    #expect(try await lists.next()?.map(\.totalCount) == [6])
  }
}

/// A scheduler that delivers each observed value immediately, on the thread that produced it,
/// and then signals on ``deliveries``: once a signal is received, the value is in the
/// observation's buffer. This makes buffering tests deterministic without sleeping.
final class DeliverySignallingScheduler: ValueObservationScheduler {
  let deliveries: AsyncStream<Void>
  private let continuation: AsyncStream<Void>.Continuation

  init() {
    (deliveries, continuation) = AsyncStream.makeStream(of: Void.self)
  }

  func immediateInitialValue() -> Bool { false }

  func schedule(_ action: @escaping @Sendable () -> Void) {
    action()
    continuation.yield()
  }
}

@Suite struct OnDiskTests {
  @Test func reopenKeepsDataAndUsesWAL() async throws {
    let directory = Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "nested/mail.sqlite")
    let account = Fixtures.account()
    let state = MailboxSyncState(
      uidValidity: 4, uidNext: 6, highestModSequence: UInt64(Int64.max) + 1, progressCursor: "x")

    let inbox: MailboxID
    do {
      let store = try MailDatabase.open(at: url)
      try await store.createAccount(account)
      inbox = try await store.upsertMailboxes(
        [MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox)], for: account.id)[0].id
      try await store.writeMessages(Fixtures.headers(1...5), to: inbox, syncState: state)
    }

    let store = try MailDatabase.open(at: url)
    #expect(store.writer is DatabasePool)
    let journalMode = try await store.writer.read { db in
      try String.fetchOne(db, sql: "PRAGMA journal_mode")
    }
    #expect(journalMode == "wal")
    #expect(try await store.accounts() == [account])
    #expect(try await store.syncState(of: inbox) == state)
    #expect(try await store.storedUIDRanges(in: inbox) == [1...5])
  }
}

@Suite struct ScaleTests {
  @Test func fiftyThousandHeadersInBatchesOfFiveHundred() async throws {
    let directory = Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try MailDatabase.open(at: directory.appending(path: "mail.sqlite"))
    let account = Fixtures.account()
    try await store.createAccount(account)
    let inbox = try await store.upsertMailboxes(
      [MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox)], for: account.id)[0].id

    let total: UInt32 = 50_000
    let batchSize: UInt32 = 500
    let clock = ContinuousClock()
    let writeTime = try await clock.measure {
      for start in stride(from: 1, through: total, by: Int(batchSize)) {
        let uids = start...(start + batchSize - 1)
        let headers = uids.map { uid in
          Fixtures.header(uid: uid, flags: uid.isMultiple(of: 3) ? [] : .seen)
        }
        try await store.writeMessages(
          headers, to: inbox,
          syncState: MailboxSyncState(uidValidity: 1, progressCursor: String(uids.upperBound)))
      }
    }

    var page = MessagePage(messages: [], nextCursor: nil)
    let pageTime = try await clock.measure {
      page = try await store.messages(in: inbox, limit: 50)
    }
    var unified = MessagePage(messages: [], nextCursor: nil)
    let unifiedTime = try await clock.measure {
      unified = try await store.unifiedMessages(role: .inbox, after: page.nextCursor, limit: 50)
    }
    var summaries: [MailboxSummary] = []
    let countTime = try await clock.measure {
      summaries = try await store.mailboxes(of: account.id)
    }

    print(
      """
      [scale] wrote \(total) headers in batches of \(batchSize): \(writeTime)
      [scale] first page of 50: \(pageTime)
      [scale] second unified inbox page of 50: \(unifiedTime)
      [scale] mailbox list with counts: \(countTime)
      """)

    #expect(page.messages.map(\.header.uid) == Array((total - 49...total).reversed()))
    #expect(unified.messages.first?.header.uid == total - 50)
    #expect(summaries.first?.totalCount == Int(total))
    #expect(summaries.first?.unreadCount == Int(total) / 3)
    // Generous bounds: a slow CI machine must not fail them, a pathological regression must.
    #expect(writeTime < .seconds(60))
    #expect(pageTime < .seconds(2))
    #expect(unifiedTime < .seconds(2))
    #expect(countTime < .seconds(2))
  }
}
