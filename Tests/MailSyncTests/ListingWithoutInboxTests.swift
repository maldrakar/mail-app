import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Testing

@testable import MailSync

/// A mailbox listing without the inbox is broken (the provider contract lists it exactly once).
/// Taken at its word, it would delete the local copy of every mailbox. The engine changes
/// nothing, treats it as a failure of the account that may pass (a server in maintenance), and
/// recovers by itself once the listing is right again.
@Suite(.timeLimit(.minutes(1)))
struct ListingWithoutInboxTests {
  static let listings: [(String, [ProviderMailbox])] = [
    ("without INBOX", FakeMailServer.standardMailboxes.filter { $0.path != "INBOX" }),
    ("empty", []),
  ]

  @Test(arguments: [0, 1])
  func aListingWithoutTheInboxDeletesNothingAndIsRetried(listingIndex: Int) async throws {
    let (_, listing) = Self.listings[listingIndex]
    let harness = try Harness()
    let server = scenarioServer()
    let account = try await harness.addAccount(server: server)
    var now = harness.clock.now
    await harness.engine.start()
    let first = await harness.waitForPasses(account, 1)
    #expect(first.activity == .idle)
    try await expectInSync(harness.database, account.id, server)
    let stored = try await storeContents(harness.database, account.id)
    let storedMailboxes = try await harness.database.mailboxes(of: account.id).map(\.mailbox)
    #expect(stored["INBOX"]?.count == 25)

    // The next periodic pass gets the broken listing.
    server.overrideListing(listing)
    let callsBefore = server.calls.count
    await harness.clock.waitForSleepers(1)
    now += SyncPolicy.testing.periodicInterval.timeInterval
    harness.clock.advance(to: now)
    let second = await harness.waitForPasses(account, 2)
    let issue = SyncIssue(
      kind: .transient, detail: AccountSyncer.listingWithoutInbox(listing),
      reason: .listingWithoutInbox(listed: listing.count))
    #expect(second.activity == .waitingToRetry(until: now + 5, issue: issue))
    #expect(second.lastSuccessfulSync == first.lastSuccessfulSync)
    // Nothing local was deleted or changed, and nothing but the listing was asked for.
    #expect(try await storeContents(harness.database, account.id) == stored)
    #expect(
      try await harness.database.mailboxes(of: account.id).map(\.mailbox) == storedMailboxes)
    #expect(second.mailboxes.map(\.path) == first.mailboxes.map(\.path))
    #expect(
      Array(server.calls.dropFirst(callsBefore)) == [.openSession, .listMailboxes, .close])

    // Still broken: retried after a longer delay, still nothing deleted.
    await harness.clock.waitForSleepers(1)
    #expect(harness.clock.sleeperDeadlines == [now + 5])
    now += 5
    harness.clock.advance(to: now)
    let third = await harness.waitForPasses(account, 3)
    #expect(third.activity == .waitingToRetry(until: now + 10, issue: issue))
    #expect(try await storeContents(harness.database, account.id) == stored)

    // The server lists its mailboxes again: the next retry brings the account back in sync,
    // with what arrived meanwhile.
    server.overrideListing(nil)
    server.appendMessages(2, to: "INBOX")
    await harness.clock.waitForSleepers(1)
    now += 10
    harness.clock.advance(to: now)
    let recovered = await harness.waitForPasses(account, 4)
    #expect(recovered.activity == .idle)
    #expect(recovered.lastSuccessfulSync == now)
    try await expectInSync(harness.database, account.id, server)
    #expect(try await storeContents(harness.database, account.id)["INBOX"]?.count == 27)
    await harness.engine.stop()
  }

  /// The same listing met in the middle of a pass (a mailbox vanished, so the pass lists the
  /// mailboxes again) also ends the pass as a failure that may pass, without deleting anything.
  @Test func aListingWithoutTheInboxDuringAPassEndsItWithoutDeleting() async throws {
    let harness = try Harness()
    let server = scenarioServer()
    let account = try await harness.addAccount(server: server)
    try await harness.syncOnce(account)
    let stored = try await storeContents(harness.database, account.id)

    // Sent vanishes as the pass opens it (the second mailbox it opens), and the listing that
    // follows comes back empty.
    server.performDuring(.status, skippingCalls: 1) {
      server.deleteMailbox("Sent")
      server.overrideListing([])
    }
    await #expect {
      try await harness.syncOnce(account)
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .transient
        && error?.detail == AccountSyncer.listingWithoutInbox([])
    }
    #expect(try await storeContents(harness.database, account.id) == stored)

    server.overrideListing(nil)
    try await harness.syncOnce(account)
    try await expectInSync(harness.database, account.id, server)
  }
}
