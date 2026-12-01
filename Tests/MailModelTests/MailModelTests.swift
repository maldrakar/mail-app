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

  @Test func providerKindIsOpen() {
    #expect(ProviderKind(rawValue: "gmail") == .gmail)
    #expect(ProviderKind(rawValue: "future").rawValue == "future")
  }
}
