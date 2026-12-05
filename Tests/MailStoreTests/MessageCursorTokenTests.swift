import Foundation
import MailModel
import Testing

@testable import MailStore

@Suite struct MessageCursorTokenTests {
  @Test func aTokenReadBackContinuesThePage() async throws {
    let (store, _, mailboxes) = try await Fixtures.store()
    try await store.writeMessages(
      Fixtures.headers(1...7), to: mailboxes[0].id, syncState: MailboxSyncState(uidValidity: 1))
    let first = try await store.messages(in: mailboxes[0].id, limit: 3)
    let token = try #require(first.nextCursor?.token)
    let cursor = try #require(MessageCursor(token: token))
    #expect(cursor == first.nextCursor)
    let second = try await store.messages(in: mailboxes[0].id, after: cursor, limit: 10)
    #expect(second.messages.map(\.header.uid) == [4, 3, 2, 1])
  }

  @Test func theCursorAfterAMessageContinuesAfterIt() async throws {
    let (store, _, mailboxes) = try await Fixtures.store()
    try await store.writeMessages(
      Fixtures.headers(1...7), to: mailboxes[0].id, syncState: MailboxSyncState(uidValidity: 1))
    let first = try await store.messages(in: mailboxes[0].id, limit: 3)
    let last = try #require(first.messages.last)
    #expect(MessageCursor(after: last) == first.nextCursor)
    let middle = try #require(first.messages.first)
    let rest = try await store.messages(
      in: mailboxes[0].id, after: MessageCursor(after: middle), limit: 10)
    #expect(rest.messages.map(\.header.uid) == [6, 5, 4, 3, 2, 1])
    // A date with a fraction of a millisecond, as read back from the store.
    let odd = Fixtures.header(
      uid: 8, received: Fixtures.baseDate.addingTimeInterval(8 * 60 + 0.123_456_7))
    try await store.writeMessages(
      [odd], to: mailboxes[0].id, syncState: MailboxSyncState(uidValidity: 1))
    let newest = try #require(
      try await store.messages(in: mailboxes[0].id, limit: 1).messages.first)
    #expect(newest.header.uid == 8)
    let after = try await store.messages(
      in: mailboxes[0].id, after: MessageCursor(after: newest), limit: 1)
    #expect(after.messages.map(\.header.uid) == [7])
  }

  @Test func onlyTokensAreAccepted() {
    for text in ["", "1", "1.2.3", "a.b", "1.", ".1", "01.2", "1.+2", " 1.2"] {
      #expect(MessageCursor(token: text) == nil, "\(text)")
    }
    #expect(MessageCursor(token: "-5.7") == MessageCursor(receivedDate: -5, id: 7))
  }
}
