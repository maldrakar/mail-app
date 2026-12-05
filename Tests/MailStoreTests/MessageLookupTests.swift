import Foundation
import MailModel
import Testing

@testable import MailStore

/// One message by its identifier, and the stored bodies counted per mailbox.
@Suite struct MessageLookupTests {
  @Test func aMessageIsFoundByItsIdentifierUntilItIsDeleted() async throws {
    let (store, account, mailboxes) = try await Fixtures.store()
    let inbox = mailboxes[0].id
    try await store.writeMessages(
      Fixtures.headers(1...3), to: inbox, syncState: MailboxSyncState(uidValidity: 1))
    let page = try await store.messages(in: inbox, limit: 10)
    let second = try #require(page.messages.first { $0.header.uid == 2 })

    let found = try #require(try await store.message(second.id))
    #expect(found == second)
    #expect(found.accountID == account.id)
    #expect(found.mailboxID == inbox)
    #expect(found.header.subject == "Message 2")

    #expect(
      try await store.removeMessage(second.id, in: inbox, uid: StoredUID(uid: 2, uidValidity: 1)))
    #expect(try await store.message(second.id) == nil)
    #expect(try await store.message(MessageID(rawValue: 999_999)) == nil)
  }

  @Test func storedBodiesAreCountedPerMailboxOfOneAccount() async throws {
    let (store, account, mailboxes) = try await Fixtures.store(mailboxes: [
      MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
      MailboxDescriptor(path: "Sent", delimiter: "/", role: .sent),
      MailboxDescriptor(path: "Empty", delimiter: "/"),
    ])
    let other = Fixtures.account("Other")
    try await store.createAccount(other)
    let otherInbox = try #require(
      try await store.upsertMailboxes(
        [MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox)], for: other.id
      ).first)
    let (inbox, sent) = (mailboxes[0].id, mailboxes[1].id)
    for mailbox in [inbox, sent, otherInbox.id] {
      try await store.writeMessages(
        Fixtures.headers(1...3), to: mailbox, syncState: MailboxSyncState(uidValidity: 1))
    }
    #expect(try await store.storedBodyTotals(of: account.id).isEmpty)

    func ids(_ mailbox: MailboxID) async throws -> [MessageID] {
      try await store.messages(in: mailbox, limit: 10).messages.map(\.id)
    }
    let now = Fixtures.baseDate
    for (id, size) in zip(try await ids(inbox), [100, 250] as [Int64]) {
      #expect(try await store.recordBodyStored(id, size: size, downloadedAt: now, openedAt: nil))
    }
    let sentFirst = try #require(try await ids(sent).first)
    #expect(try await store.recordBodyStored(sentFirst, size: 7, downloadedAt: now, openedAt: nil))
    let otherFirst = try #require(try await ids(otherInbox.id).first)
    #expect(
      try await store.recordBodyStored(otherFirst, size: 1_000, downloadedAt: now, openedAt: nil))

    #expect(
      try await store.storedBodyTotals(of: account.id) == [
        inbox: StoredBodyTotals(count: 2, bytes: 350), sent: StoredBodyTotals(count: 1, bytes: 7),
      ])
    #expect(
      try await store.storedBodyTotals(of: other.id) == [
        otherInbox.id: StoredBodyTotals(count: 1, bytes: 1_000)
      ])

    // Deleted messages no longer count.
    #expect(
      try await store.removeMessage(sentFirst, in: sent, uid: StoredUID(uid: 3, uidValidity: 1)))
    #expect(try await store.storedBodyTotals(of: account.id)[sent] == nil)
  }
}
