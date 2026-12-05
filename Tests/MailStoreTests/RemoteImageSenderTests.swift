import Foundation
import MailModel
import Testing

@testable import MailStore

/// The remote-image opt-in list (0009) and how its addresses are normalised.
@Suite struct RemoteImageSenderTests {
  /// Addresses as senders and parsers write them, plain and hostile.
  static let nastyAddresses = [
    "news@example.com", "News@Example.COM", "  <news@example.com.>\n", "news@example.com..",
    "news@example.com...", "<news@example.com..>", "< news@example.com >", "<<news@example.com>>",
    "\"<<news\"@example.com", "<\"<<news\"@example.com>>", "news@example.com\u{A0}.",
    "news@example.com\u{A0}", "\u{A0}news@example.com", "news@exa mple.com", "news@ÉXAMPLE.com",
    "news@E\u{301}XAMPLE.com", "nе\u{301}ws@example.com", "news\u{202E}moc.elpmaxe@example.com",
    "news@exa\u{200B}mple.com", "ne\u{FEFF}ws@example.com", "news@\u{2066}example.com",
    "a@b@example.com", "@example.com", "news@", "news@.", "news@.example.com", "news@exa..mple.com",
    "", "<>", "news", "ne\u{7}ws@example.com", "news(comment)@example.com", "news@[192.0.2.1]",
    "news,other@example.com", "news;@example.com", "new:s@example.com", "new\\s@example.com",
    "İSTANBUL@İSTANBUL.COM", "news@\u{130}stanbul.com", "news@STRASSE.de", "news@straße.DE",
    String(repeating: "a", count: 320) + "@example.com",
  ]

  @Test func addressesAreNormalisedInTheirDomainOnly() {
    #expect(SenderAddress("News@Example.COM")?.address == "News@example.com")
    #expect(SenderAddress("  <news@example.com.>\n")?.address == "news@example.com")
    #expect(SenderAddress("< news@example.com >")?.address == "news@example.com")
    #expect(SenderAddress("news@example.com..")?.address == "news@example.com")
    #expect(SenderAddress("news@ÉXAMPLE.com")?.address == "news@éxample.com")
    // The composed form, whatever form it came in.
    let decomposed = SenderAddress("news@E\u{301}XAMPLE.com")?.address
    #expect(decomposed.map { Array($0.utf8) } == Array("news@\u{E9}xample.com".utf8))
    #expect(SenderAddress("News@example.com") != SenderAddress("news@example.com"))
  }

  /// What is not a plain address is no sender, rather than one repaired into another address.
  @Test func whatIsNotAPlainAddressIsNoSender() {
    let invalid = [
      "", "news", "@example.com", "news@", "news@.", "<>", "ne\u{7}ws@example.com",
      "a@b@example.com", "<<news@example.com>>", "\"<<news\"@example.com",
      "<\"<<news\"@example.com>>", "news@example.com\u{A0}.", "news@exa mple.com",
      "news@.example.com", "news@exa..mple.com", "news(comment)@example.com", "news@[192.0.2.1]",
      "news,other@example.com", "new\\s@example.com",
      // Bidirectional controls and zero-width characters, which could disguise an address.
      "news\u{202E}moc.elpmaxe@example.com", "news@exa\u{200B}mple.com",
      "ne\u{FEFF}ws@example.com", "news@\u{2066}example.com", "news\u{200F}@example.com",
      String(repeating: "a", count: 320) + "@example.com",
    ]
    for address in invalid {
      #expect(SenderAddress(address) == nil, "\(address.debugDescription)")
    }
  }

  /// The length limit holds for the normalised address too, which can be longer than the
  /// address given: a lower-case `İ` is `i` and a combining dot (2 bytes to 3), and canonical
  /// composition decomposes some characters (`\u{0958}`, 3 bytes to 6).
  @Test func theLimitHoldsAfterNormalising() throws {
    let growing = [
      "a@" + String(repeating: "\u{0130}", count: 150),
      String(repeating: "\u{0958}", count: 100) + "@x.com",
    ]
    for address in growing {
      #expect(address.utf8.count <= SenderAddress.maximumBytes)
      #expect(SenderAddress(address) == nil, "\(address.debugDescription)")
    }
    let atTheLimit = try #require(
      SenderAddress("a@" + String(repeating: "\u{0130}", count: 106)))
    #expect(atTheLimit.address.utf8.count == SenderAddress.maximumBytes)
  }

  @Test func normalisingIsIdempotent() {
    for input in Self.nastyAddresses {
      guard let sender = SenderAddress(input) else { continue }
      let again = SenderAddress(sender.address)
      #expect(again == sender, "\(input.debugDescription)")
      #expect(again.map { Array($0.address.utf8) } == Array(sender.address.utf8))
    }
  }

  /// Whatever the list shows can be removed: it is the stored address, unchanged.
  @Test func everyListedSenderCanBeRemoved() async throws {
    let store = try MailDatabase.inMemory()
    let senders = Self.nastyAddresses.compactMap(SenderAddress.init)
    #expect(senders.count > 10)
    for sender in senders { try await store.setRemoteImagesAllowed(true, from: sender) }
    let listed = try await store.remoteImageSenders()
    #expect(Set(listed) == Set(senders))
    for sender in listed {
      #expect(try await store.remoteImagesAllowed(from: sender), "\(sender)")
      try await store.setRemoteImagesAllowed(false, from: sender)
    }
    #expect(try await store.remoteImageSenders().isEmpty)
    for sender in senders {
      #expect(try await !store.remoteImagesAllowed(from: sender), "\(sender)")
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
