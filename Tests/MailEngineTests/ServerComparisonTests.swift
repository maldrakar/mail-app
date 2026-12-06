import Foundation
import MailCredentials
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import MailSync
import Testing

@testable import MailEngine

private func account(_ name: String) -> Account {
  Account(
    displayName: name, emailAddress: "\(name)@example.test", providerKind: .genericIMAP,
    incoming: ServerSettings(host: "imap.example.test", port: 993, security: .tls, username: name),
    outgoing: ServerSettings(host: "smtp.example.test", port: 465, security: .tls, username: name))
}

@Suite(.timeLimit(.minutes(1)))
struct ServerComparisonTests {
  /// One account synced once from `server`.
  private func synced(_ server: FakeMailServer) async throws -> (Facade, Account) {
    let facade = try Facade()
    let alice = account("alice")
    facade.accounts.add(alice.id, server: server, password: "pw")
    try await facade.engine.addAccount(alice, secret: .password("pw"))
    try await facade.engine.start()
    await facade.waitForPasses(alice.id, 1)
    await facade.engine.stop()
    return (facade, alice)
  }

  private func compare(_ facade: Facade, _ account: Account, deep: Bool) async throws
    -> AccountComparison
  {
    let provider = facade.accounts.factory(facade.credentials)(account)
    return try await facade.engine.compareWithServer(account.id, provider: provider, deep: deep)
  }

  @Test func aSyncedAccountMatches() async throws {
    let server = FakeMailServer()
    server.appendMessages(25, to: "INBOX")
    server.appendMessages(3, to: "Sent")
    server.addMailbox(FakeMailServer.mailbox("Projects", isSelectable: false))
    let (facade, alice) = try await synced(server)
    let result = try await compare(facade, alice, deep: true)
    #expect(result.matches)
    #expect(result.deep)
    #expect(
      result.mailboxes.map(\.path) == ["INBOX", "Archive", "Drafts", "Junk", "Sent", "Trash"])
    let inbox = try #require(result.mailboxes.first)
    #expect(inbox.storedCount == 25 && inbox.serverCount == 25)
    #expect(inbox.missingLocally == 0 && inbox.extraLocally == 0)
    #expect(inbox.role == .inbox)
  }

  @Test func everyKindOfDifferenceIsReported() async throws {
    let server = FakeMailServer()
    server.appendMessages(10, to: "INBOX")
    server.appendMessages(4, to: "Sent")
    server.appendMessages(2, to: "Archive")
    let (facade, alice) = try await synced(server)

    server.appendMessages(1, to: "INBOX")  // count differs
    server.remove([1...1], from: "Sent")  // same count, other UIDs
    server.appendMessages(1, to: "Sent")
    server.resetValidity(of: "Archive")  // validity differs
    server.addMailbox(FakeMailServer.mailbox("New"))  // not stored
    server.appendMessages(2, to: "New")
    server.deleteMailbox("Junk")  // not on the server

    let shallow = try await compare(facade, alice, deep: false)
    let byPath = Dictionary(uniqueKeysWithValues: shallow.mailboxes.map { ($0.path, $0) })
    #expect(!shallow.matches)
    #expect(byPath["INBOX"]?.differences == [.countDiffers])
    #expect(byPath["INBOX"]?.serverCount == 11)
    #expect(byPath["Sent"]?.matches == true)
    #expect(byPath["Sent"]?.missingLocally == nil)
    #expect(byPath["Archive"]?.differences.contains(.validityDiffers) == true)
    #expect(byPath["New"]?.differences == [.missingLocally])
    #expect(byPath["New"]?.storedCount == nil && byPath["New"]?.serverCount == 2)
    #expect(byPath["Junk"]?.differences == [.missingOnServer])
    #expect(byPath["Drafts"]?.matches == true)

    let deep = try await compare(facade, alice, deep: true)
    let sent = try #require(deep.mailboxes.first { $0.path == "Sent" })
    #expect(sent.differences == [.uidsDiffer])
    #expect(sent.missingLocally == 1 && sent.extraLocally == 1)
    let inbox = try #require(deep.mailboxes.first { $0.path == "INBOX" })
    #expect(inbox.differences == [.countDiffers, .uidsDiffer])
    #expect(inbox.missingLocally == 1 && inbox.extraLocally == 0)
  }

  @Test func signInCheckUsesOnlyTheGivenSecret() async throws {
    let server = FakeMailServer()
    let accounts = FakeAccounts()
    let alice = account("alice")
    accounts.add(alice.id, server: server, password: "right")
    let wrong = InMemoryCredentialStore([alice.id: .password("wrong")])
    await #expect(throws: MailProviderError.self) {
      try await MailEngine.checkSignIn(accounts.factory(wrong)(alice))
    }
    let right = InMemoryCredentialStore([alice.id: .password("right")])
    let mailboxes = try await MailEngine.checkSignIn(accounts.factory(right)(alice))
    #expect(mailboxes.count == FakeMailServer.standardMailboxes.count)
  }

  @Test func startOnlySyncsTheChosenAccounts() async throws {
    let facade = try Facade()
    let alice = account("alice")
    let bob = account("bob")
    for (who, count) in [(alice, 5), (bob, 7)] {
      let server = FakeMailServer()
      server.appendMessages(count, to: "INBOX")
      facade.accounts.add(who.id, server: server, password: "pw")
      // Stored by an earlier run, as the command-line client finds them.
      try await facade.database.createAccount(who)
      try await facade.credentials.setSecret(.password("pw"), for: who.id)
    }
    // An identifier that is not stored (an account removed meanwhile) does not start.
    let started = try await facade.engine.start(only: [bob.id, AccountID()])
    #expect(started == [bob.id])
    await facade.waitForPasses(bob.id, 1)
    // Alice is not synced: her task only sends her queue (empty here), so she has no pass.
    let aliceStatus = facade.engine.status.accounts[alice.id]
    #expect((aliceStatus?.finishedPasses ?? 0) == 0)
    #expect((aliceStatus?.activity ?? .stopped) == .stopped)
    #expect(try await facade.storedCount(bob.id) == 7)
    #expect(try await facade.storedCount(alice.id) == 0)
    #expect(facade.accounts.signIns(alice.id) == 0)
    await facade.engine.stop()
  }
}
