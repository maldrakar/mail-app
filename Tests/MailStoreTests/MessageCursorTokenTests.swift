import Foundation
import MailModel
import Testing

@testable import MailStore

@Suite struct MessageCursorTokenTests {
  @Test func aTokenReadBackContinuesThePage() async throws {
    let (store, _, mailboxes) = try await Fixtures.store()
    try await store.writeMessages(
      Fixtures.headers(1...7), to: mailboxes[0].id, syncState: MailboxSyncState())
    let first = try await store.messages(in: mailboxes[0].id, limit: 3)
    let token = try #require(first.nextCursor?.token)
    let cursor = try #require(MessageCursor(token: token))
    #expect(cursor == first.nextCursor)
    let second = try await store.messages(in: mailboxes[0].id, after: cursor, limit: 10)
    #expect(second.messages.map(\.header.uid) == [4, 3, 2, 1])
  }

  @Test func onlyTokensAreAccepted() {
    for text in ["", "1", "1.2.3", "a.b", "1.", ".1", "01.2", "1.+2", " 1.2"] {
      #expect(MessageCursor(token: text) == nil, "\(text)")
    }
    #expect(MessageCursor(token: "-5.7") == MessageCursor(receivedDate: -5, id: 7))
  }
}
