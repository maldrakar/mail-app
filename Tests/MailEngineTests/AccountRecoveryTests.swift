import Foundation
import MailCredentials
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import MailSync
import Testing

@testable import MailEngine

// MARK: - Failures while removing, credentials arriving later

private struct DiskFull: Error {}

private func account(_ name: String) -> Account {
  Account(
    displayName: name, emailAddress: "\(name)@example.test", providerKind: .genericIMAP,
    incoming: ServerSettings(host: "imap.example.test", port: 993, security: .tls, username: name),
    outgoing: ServerSettings(host: "smtp.example.test", port: 465, security: .tls, username: name))
}

private func server() -> FakeMailServer {
  let server = FakeMailServer()
  server.appendMessages(23, to: "INBOX")
  server.appendMessages(4, to: "Sent")
  return server
}

@Suite(.timeLimit(.minutes(1)))
struct AccountRecoveryTests {
  /// When the rows cannot be deleted, the account stays as it was, held failure included: a
  /// rejected password is not tried again because of the failed removal.
  @Test func aRemovalThatCannotDeleteTheRowsKeepsAHeldFailure() async throws {
    let facade = try Facade()
    let alice = account("alice")
    facade.accounts.add(alice.id, server: server(), password: "right")
    try await facade.engine.addAccount(alice, secret: .password("wrong"))
    try await facade.engine.start()
    let failed = await facade.waitForPasses(alice.id, 1)
    #expect(facade.accounts.signIns(alice.id) == 1)

    await facade.engine.setDeleteAccountRows { _ in throw DiskFull() }
    await #expect(throws: DiskFull.self) { try await facade.engine.removeAccount(alice.id) }
    #expect(try await facade.engine.accounts() == [alice])
    #expect(await facade.engine.sync.accountIDs == [alice.id])
    #expect(try await facade.credentials.secret(for: alice.id) == .password("wrong"))
    _ = await facade.waitUntil { $0.accounts[alice.id]?.activity == failed.activity }
    for _ in 0..<20 {
      facade.clock.advance(by: .seconds(3_600))
      await Task.yield()
    }
    #expect(facade.accounts.signIns(alice.id) == 1)
    #expect(facade.engine.status.accounts[alice.id]?.activity == failed.activity)

    // The store works again: the removal completes.
    let database = facade.database
    await facade.engine.setDeleteAccountRows { try await database.deleteAccount($0) }
    try await facade.engine.removeAccount(alice.id)
    #expect(try await facade.engine.accounts().isEmpty)
    #expect(facade.engine.status.accounts[alice.id] == nil)
    #expect(try await facade.credentials.secret(for: alice.id) == nil)
    await facade.engine.stop()
  }

  /// Settings arrive before the credential (0012); when the credential arrives later, from
  /// another device, the account syncs at the next periodic check without the user acting.
  @Test func aCredentialArrivingLaterIsPickedUpWithoutTheUser() async throws {
    let facade = try Facade()
    let alice = account("alice")
    facade.accounts.add(alice.id, server: server(), password: "pw")
    try await facade.database.createAccount(alice)
    try await facade.engine.start()
    let missing = await facade.waitForPasses(alice.id, 1)
    guard case .needsAttention(let issue) = missing.activity else {
      Issue.record("expected needs attention, got \(missing.activity)")
      return
    }
    #expect(issue.kind == .credentialsMissing)
    #expect(missing.nextSync == facade.clock.now + 300)
    guard missing.nextSync != nil else { return }

    try await facade.credentials.setSecret(.password("pw"), for: alice.id)
    await facade.clock.waitForSleepers(1)
    facade.clock.advance(by: .seconds(300))
    #expect(await facade.waitForPasses(alice.id, 2).activity == .idle)
    #expect(try await facade.storedCount(alice.id) == 27)
    await facade.engine.stop()
  }
}
