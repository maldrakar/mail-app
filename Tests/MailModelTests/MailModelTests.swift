import Foundation
import Testing

@testable import MailModel

@Suite struct MailModelTests {
  @Test func bodyRetentionDefaultsToNinetyDays() {
    let server = ServerSettings(host: "h", port: 993, security: .tls, username: "u")
    let account = Account(
      displayName: "A", emailAddress: "a@example.com", providerKind: .genericIMAP,
      incoming: server, outgoing: server)
    #expect(account.bodyRetention == .days(90))
    #expect(BodyRetention.default == .days(90))
  }

  @Test func accountIdentifiersAreUnique() {
    #expect(AccountID() != AccountID())
    let uuid = UUID()
    #expect(AccountID(rawValue: uuid) == AccountID(rawValue: uuid))
  }

  @Test func emptySyncStateHasNothingSet() {
    let state = MailboxSyncState()
    #expect(state.uidValidity == nil)
    #expect(state.uidNext == nil)
    #expect(state.highestModSequence == nil)
    #expect(state.progressCursor == nil)
  }

  @Test func aMessageWithUIDZeroHasNoUID() {
    let header = MessageHeader(uid: 0, receivedDate: Date(timeIntervalSince1970: 0))
    let (id, account, mailbox) = (MessageID(rawValue: 1), AccountID(), MailboxID(rawValue: 1))
    let fromHeader = Message(
      id: id, accountID: account, mailboxID: mailbox, header: header, bodyState: .notDownloaded)
    let given = Message(
      id: id, accountID: account, mailboxID: mailbox, uid: 0, header: header,
      bodyState: .notDownloaded)
    let unknown = Message(
      id: id, accountID: account, mailboxID: mailbox, uid: nil, header: header,
      bodyState: .notDownloaded)
    #expect(fromHeader.uid == nil && given == unknown && fromHeader == unknown)
    var known = header
    known.uid = 5
    let withUID = Message(
      id: id, accountID: account, mailboxID: mailbox, header: known, bodyState: .notDownloaded)
    #expect(withUID.uid == 5 && withUID.header.uid == 5)
  }

  @Test func providerKindIsOpen() {
    #expect(ProviderKind(rawValue: "gmail") == .gmail)
    #expect(ProviderKind(rawValue: "future").rawValue == "future")
  }
}
