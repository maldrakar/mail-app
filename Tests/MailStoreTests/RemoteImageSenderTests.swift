import Foundation
import MailModel
import Testing

@testable import MailStore

/// The remote-image opt-in list (0009) and how its addresses are normalised.
@Suite struct RemoteImageSenderTests {
  @Test func addressesAreNormalisedInTheirDomainOnly() {
    #expect(SenderAddress("News@Example.COM")?.address == "News@example.com")
    #expect(SenderAddress("  <news@example.com.>\n")?.address == "news@example.com")
    #expect(SenderAddress("a@b@Example.com")?.address == "a@b@example.com")
    #expect(SenderAddress("news@ÉXAMPLE.com")?.address == "news@éxample.com")
    #expect(SenderAddress("News@example.com") != SenderAddress("news@example.com"))
    for invalid in ["", "news", "@example.com", "news@", "news@.", "<>", "ne\u{7}ws@example.com"] {
      #expect(SenderAddress(invalid) == nil, "\(invalid)")
    }
  }

  @Test func onlyAMessageWithOneFromAddressHasASender() {
    let one = EmailAddress(name: "News", address: "news@Example.com")
    #expect(SenderAddress(from: [one])?.address == "news@example.com")
    #expect(SenderAddress(from: []) == nil)
    #expect(SenderAddress(from: [one, EmailAddress(address: "other@example.com")]) == nil)
    #expect(SenderAddress(from: [EmailAddress(address: "undisclosed-recipients")]) == nil)
  }

  @Test func sendersAreAllowedAndRemoved() async throws {
    let store = try MailDatabase.inMemory()
    let news = try #require(SenderAddress("news@example.com"))
    let shop = try #require(SenderAddress("shop@example.org"))
    #expect(try await !store.remoteImagesAllowed(from: news))

    try await store.setRemoteImagesAllowed(true, from: shop, at: Fixtures.baseDate)
    try await store.setRemoteImagesAllowed(true, from: news, at: Fixtures.baseDate)
    // Allowing again keeps the first date.
    try await store.setRemoteImagesAllowed(
      true, from: news, at: Fixtures.baseDate.addingTimeInterval(60))
    #expect(try await store.remoteImagesAllowed(from: news))
    #expect(try await store.remoteImageSenders() == [news, shop])
    let dates = try await store.writer.read { db in
      try Int64.fetchAll(db, sql: "SELECT allowedAt FROM remoteImageSender ORDER BY address")
    }
    #expect(dates == [1_780_000_000_000, 1_780_000_000_000])

    try await store.setRemoteImagesAllowed(false, from: news)
    try await store.setRemoteImagesAllowed(false, from: news)
    #expect(try await !store.remoteImagesAllowed(from: news))
    #expect(try await store.remoteImageSenders() == [shop])
  }

  /// The list is a setting of the user's, not mail data: removing every account keeps it.
  @Test func theListOutlivesAccounts() async throws {
    let (store, account, _) = try await Fixtures.store()
    let news = try #require(SenderAddress("news@example.com"))
    try await store.setRemoteImagesAllowed(true, from: news)
    try await store.deleteAccount(account.id)
    #expect(try await store.remoteImageSenders() == [news])
  }
}
