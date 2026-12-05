import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import MailSync
import Testing

@testable import MailEngine

/// The user's actions through the engine (0020): each on several accounts in one call, the
/// Trash rules, the report of undone actions, the status of the queue, refusals, and what
/// became of an action (sent now, queued for this process, left for the syncing process).
@Suite(.timeLimit(.minutes(1)))
struct MailEngineActionTests {
  private struct Synced {
    var account: Account
    var server: FakeMailServer
  }

  private static func makeAccount(_ name: String) -> Account {
    Account(
      displayName: name, emailAddress: "\(name)@example.test", providerKind: .genericIMAP,
      incoming: ServerSettings(
        host: "imap.example.test", port: 993, security: .tls, username: name),
      outgoing: ServerSettings(
        host: "smtp.example.test", port: 465, security: .tls, username: name))
  }

  /// Accounts on fake servers with three messages in the inbox, synced once by `engine`, which
  /// is left started or stopped.
  private static func synced(
    _ names: [String], _ facade: Facade,
    mailboxes: [ProviderMailbox] = FakeMailServer
      .standardMailboxes, engine: MailEngine? = nil, keepStarted: Bool = false
  ) async throws -> [Synced] {
    let engine = engine ?? facade.engine
    var synced: [Synced] = []
    for name in names {
      let account = makeAccount(name)
      let server = FakeMailServer(mailboxes: mailboxes)
      server.appendMessages(3, to: "INBOX")
      facade.accounts.add(account.id, server: server, password: "pw-\(name)")
      try await engine.addAccount(account, secret: .password("pw-\(name)"))
      synced.append(Synced(account: account, server: server))
    }
    try await engine.start()
    for entry in synced {
      for await status in engine.statusUpdates()
      where (status.accounts[entry.account.id]?.finishedPasses ?? 0) >= 1 { break }
    }
    if !keepStarted { await engine.stop() }
    return synced
  }

  private static func mailbox(_ database: MailDatabase, _ account: Account, _ path: String)
    async throws -> MailboxID
  {
    try #require(try await database.mailboxes(of: account.id).first { $0.mailbox.path == path }).id
  }

  private static func message(
    _ database: MailDatabase, _ account: Account, _ path: String, uid: UInt32
  ) async throws -> MessageID {
    let page = try await database.messages(
      in: try await mailbox(database, account, path), limit: 100)
    return try #require(page.messages.first { $0.uid == uid }).id
  }

  private static func sentEverywhere(_ synced: [Synced]) -> [AccountID: ActionDelivery] {
    Dictionary(uniqueKeysWithValues: synced.map { ($0.account.id, .sent(undone: [])) })
  }

  private static func flags(_ server: FakeMailServer, uid: UInt32, in path: String)
    -> MessageFlags?
  {
    server.header(uid: uid, in: path)?.flags
  }

  // MARK: Each action, on two accounts at once

  /// An engine that is not started sends each action now and returns once it is sent.
  @Test func eachActionReachesTheServersOfTwoAccountsInOneCall() async throws {
    let facade = try Facade()
    let synced = try await Self.synced(["alice", "bob"], facade)
    let engine = facade.engine
    let db = facade.database
    func ids(uid: UInt32, in path: String = "INBOX") async throws -> [MessageID] {
      var ids: [MessageID] = []
      for entry in synced { ids.append(try await Self.message(db, entry.account, path, uid: uid)) }
      return ids
    }
    let expected = Self.sentEverywhere(synced)

    let first = try await ids(uid: 1)
    var result = try await engine.setRead(true, on: first)
    #expect(result.delivery == expected)
    #expect(result.operations.count == 2)
    #expect(
      synced.allSatisfy { Self.flags($0.server, uid: 1, in: "INBOX")?.contains(.seen) == true })
    result = try await engine.setRead(false, on: first)
    #expect(result.delivery == expected)
    #expect(
      synced.allSatisfy { Self.flags($0.server, uid: 1, in: "INBOX")?.contains(.seen) == false })

    result = try await engine.setFlagged(true, on: first)
    #expect(result.delivery == expected)
    #expect(
      synced.allSatisfy { Self.flags($0.server, uid: 1, in: "INBOX")?.contains(.flagged) == true })
    result = try await engine.setFlagged(false, on: first)
    #expect(result.delivery == expected)
    #expect(
      synced.allSatisfy { Self.flags($0.server, uid: 1, in: "INBOX")?.contains(.flagged) == false })
    for id in first { #expect(try await db.message(id)?.header.flags.isEmpty == true) }

    let second = try await ids(uid: 2)
    var archives: [AccountID: MailboxID] = [:]
    for entry in synced {
      archives[entry.account.id] = try await Self.mailbox(db, entry.account, "Archive")
    }
    result = try await engine.move(second, to: archives)
    #expect(result.delivery == expected)
    for (entry, id) in zip(synced, second) {
      #expect(entry.server.uids(in: "INBOX") == MessageUIDSet(uids: [1, 3]))
      #expect(entry.server.uids(in: "Archive") == MessageUIDSet(uids: [1]))
      #expect(try await db.message(id)?.mailboxID == archives[entry.account.id])
      #expect(try await db.message(id)?.uid == 1)
    }

    let third = try await ids(uid: 3)
    result = try await engine.delete(third)
    #expect(result.delivery == expected)
    for (entry, id) in zip(synced, third) {
      #expect(entry.server.uids(in: "INBOX") == MessageUIDSet(uids: [1]))
      #expect(entry.server.uids(in: "Trash") == MessageUIDSet(uids: [1]))
      let trash = try await Self.mailbox(db, entry.account, "Trash")
      #expect(try await db.message(id)?.mailboxID == trash)
    }

    // In the Trash, delete removes for good once confirmed.
    result = try await engine.delete(third, confirmingRemoval: true)
    #expect(result.delivery == expected)
    for (entry, id) in zip(synced, third) {
      #expect(entry.server.uids(in: "Trash").isEmpty)
      #expect(try await db.message(id) == nil)
      #expect(try await db.pendingOperations(of: entry.account.id).isEmpty)
    }
  }

  // MARK: Trash rules

  @Test func deletingInTheTrashNeedsConfirmation() async throws {
    let facade = try Facade()
    let synced = try await Self.synced(["alice", "bob"], facade)
    let alice = synced[0]
    let db = facade.database
    let inbox = try await Self.message(db, alice.account, "INBOX", uid: 1)
    try await facade.engine.delete([inbox])
    let bobsInbox = try await Self.message(db, synced[1].account, "INBOX", uid: 1)

    // One message in the Trash refuses the whole call: nothing is recorded.
    await #expect(throws: MessageDeletionError(.removalNotConfirmed, account: alice.account.id)) {
      try await facade.engine.delete([bobsInbox, inbox])
    }
    #expect(try await db.pendingOperations(of: synced[1].account.id).isEmpty)
    #expect(try await db.message(inbox) != nil)
    #expect(alice.server.uids(in: "Trash") == MessageUIDSet(uids: [1]))

    try await facade.engine.delete([inbox], confirmingRemoval: true)
    #expect(alice.server.uids(in: "Trash").isEmpty)
    #expect(try await db.message(inbox) == nil)
  }

  /// Without a mailbox marked as Trash, delete is refused until the user chooses one; removing
  /// for good stays possible.
  @Test func withoutATrashDeleteUsesTheChosenOne() async throws {
    let facade = try Facade()
    let synced = try await Self.synced(
      ["alice"], facade,
      mailboxes: [FakeMailServer.mailbox("INBOX", role: .inbox), FakeMailServer.mailbox("Bin")])
    let alice = synced[0]
    let db = facade.database
    let first = try await Self.message(db, alice.account, "INBOX", uid: 1)

    await #expect(throws: MessageDeletionError(.noTrash, account: alice.account.id)) {
      try await facade.engine.delete([first])
    }
    await #expect(throws: MessageDeletionError(.noTrash, account: alice.account.id)) {
      try await facade.engine.delete([first], confirmingRemoval: true)
    }
    #expect(try await db.pendingOperations(of: alice.account.id).isEmpty)
    #expect(alice.server.uids(in: "INBOX") == MessageUIDSet(uids: [1, 2, 3]))

    let bin = try await Self.mailbox(db, alice.account, "Bin")
    try await facade.engine.setChosenTrash(bin, for: alice.account.id)
    #expect(try await facade.engine.chosenTrash(of: alice.account.id) == bin)
    let result = try await facade.engine.delete([first])
    #expect(result.delivery == Self.sentEverywhere(synced))
    #expect(alice.server.uids(in: "Bin") == MessageUIDSet(uids: [1]))
    #expect(try await db.message(first)?.mailboxID == bin)

    await #expect(throws: MessageDeletionError(.removalNotConfirmed, account: alice.account.id)) {
      try await facade.engine.delete([first])
    }
    try await facade.engine.delete([first], confirmingRemoval: true)
    #expect(alice.server.uids(in: "Bin").isEmpty)

    // Cleared, delete is refused again; removing for good is the user's other choice.
    try await facade.engine.setChosenTrash(nil, for: alice.account.id)
    let second = try await Self.message(db, alice.account, "INBOX", uid: 2)
    await #expect(throws: MessageDeletionError(.noTrash, account: alice.account.id)) {
      try await facade.engine.delete([second])
    }
    try await facade.engine.removeForGood([second])
    #expect(alice.server.uids(in: "INBOX") == MessageUIDSet(uids: [3]))
  }

  // MARK: The report of undone actions

  /// A refused action is undone and reported; the report is observed as a list, and an entry
  /// leaves it once dismissed. Sending waits only for the engine's clock.
  @Test func anUndoneActionIsReportedUntilDismissed() async throws {
    let facade = try Facade()
    let synced = try await Self.synced(["alice"], facade, keepStarted: true)
    let alice = synced[0]
    let id = try await Self.message(facade.database, alice.account, "INBOX", uid: 1)
    alice.server.failNext(
      .changeFlags, with: MailProviderError(.transient, "no answer", sessionEnded: true))
    alice.server.failNext(
      .changeFlags, with: MailProviderError(.permanent, "refused", sessionEnded: false))

    var reports = facade.engine.undoneActionUpdates(of: alice.account.id).makeAsyncIterator()
    #expect(try await reports.next() == [])
    let result = try await facade.engine.setFlagged(true, on: [id])
    #expect(result.delivery == [alice.account.id: .queued(nil)])
    #expect(try await facade.database.message(id)?.header.flags == [.flagged])

    // The first attempt fails with a failure that may pass; the retry waits for the clock.
    let waiting = await facade.waitUntil {
      $0.accounts[alice.account.id]?.operations.nextAttempt != nil
    }
    let retry = try #require(waiting.accounts[alice.account.id]?.operations.nextAttempt)
    facade.clock.advance(to: retry)

    var report: [UndoneAction] = []
    while report.isEmpty { report = try #require(try await reports.next()) }
    #expect(report.count == 1)
    #expect(report.first?.messageID == id)
    #expect(report.first?.action == .setFlag(.flagged, true))
    #expect(report.first?.reason == .refused)
    #expect(report.first?.mailboxPath == "INBOX")
    #expect(try await facade.database.message(id)?.header.flags == [])

    try await facade.engine.dismissUndoneActions(report.map(\.id))
    while !report.isEmpty { report = try #require(try await reports.next()) }
    #expect(try await facade.database.undoneActions(of: alice.account.id).isEmpty)
    await facade.engine.stop()
  }

  // MARK: The status

  @Test func theStatusShowsPendingAndFailedOperations() async throws {
    let facade = try Facade()
    let synced = try await Self.synced(["alice", "bob"], facade, keepStarted: true)
    let alice = synced[0]
    let bob = synced[1]
    alice.server.failNext(
      .changeFlags, with: MailProviderError(.transient, "no answer", sessionEnded: true))
    let ids = [
      try await Self.message(facade.database, alice.account, "INBOX", uid: 1),
      try await Self.message(facade.database, alice.account, "INBOX", uid: 2),
      try await Self.message(facade.database, bob.account, "INBOX", uid: 1),
    ]
    try await facade.engine.setRead(true, on: ids)

    // Alice's queue waits for a failure that may pass; Bob's went through.
    let failed = await facade.waitUntil {
      $0.accounts[alice.account.id]?.operations.issue != nil
        && Self.flags(bob.server, uid: 1, in: "INBOX")?.contains(.seen) == true
        && $0.accounts[bob.account.id]?.operations.pendingCount == 0
    }
    let operations = try #require(failed.accounts[alice.account.id]?.operations)
    #expect(operations.pendingCount == 2)
    #expect(operations.issue?.kind == .transient)
    let retry = try #require(operations.nextAttempt)
    #expect(failed.accounts[bob.account.id]?.operations == PendingOperationsStatus())

    facade.clock.advance(to: retry)
    let sent = await facade.waitUntil {
      $0.accounts[alice.account.id]?.operations == PendingOperationsStatus()
    }
    #expect(sent.accounts[alice.account.id]?.operations.pendingCount == 0)
    #expect(Self.flags(alice.server, uid: 2, in: "INBOX")?.contains(.seen) == true)
    await facade.engine.stop()
  }

  /// A process that sends now shows what stayed in the queue, and why, in its status too.
  @Test func aSendNowThatFailsLeavesTheActionQueuedWithItsFailure() async throws {
    let facade = try Facade()
    let synced = try await Self.synced(["alice"], facade)
    let alice = synced[0]
    let id = try await Self.message(facade.database, alice.account, "INBOX", uid: 1)
    alice.server.failNext(
      .changeFlags, with: MailProviderError(.transient, "no answer", sessionEnded: true))

    let result = try await facade.engine.setRead(true, on: [id])
    guard case .queued(let issue)? = result.delivery[alice.account.id] else {
      Issue.record("not queued: \(result.delivery)")
      return
    }
    #expect(issue?.kind == .transient)
    let operations = facade.engine.status.accounts[alice.account.id]?.operations
    #expect(operations?.pendingCount == 1)
    #expect(operations?.issue?.kind == .transient)

    // Sent again on request, without waiting for the retry.
    let delivery = try await facade.engine.sendPendingActions()
    #expect(delivery == [alice.account.id: .sent(undone: [])])
    #expect(Self.flags(alice.server, uid: 1, in: "INBOX")?.contains(.seen) == true)
    #expect(
      facade.engine.status.accounts[alice.account.id]?.operations == PendingOperationsStatus())
  }

  // MARK: Refusals

  @Test func actionsOnAnUnknownMessageOrARemovedAccountAreRefused() async throws {
    let facade = try Facade()
    let synced = try await Self.synced(["alice", "bob"], facade)
    let alice = synced[0].account
    let bob = synced[1].account
    let db = facade.database
    let alices = try await Self.message(db, alice, "INBOX", uid: 1)
    let bobs = try await Self.message(db, bob, "INBOX", uid: 1)
    let unknown = MessageID(rawValue: 999_999)

    await #expect(throws: MailStoreError.messageNotFound(unknown)) {
      try await facade.engine.setRead(true, on: [alices, unknown])
    }
    #expect(try await db.pendingOperations(of: alice.id).isEmpty)
    #expect(try await db.message(alices)?.header.flags == [])

    try await facade.engine.removeAccount(bob.id)
    await #expect(throws: MailStoreError.messageNotFound(bobs)) {
      try await facade.engine.setFlagged(true, on: [alices, bobs])
    }
    await #expect(throws: MailStoreError.messageNotFound(bobs)) {
      try await facade.engine.delete([bobs])
    }
    #expect(try await db.pendingOperations(of: alice.id).isEmpty)
    await #expect(throws: MailStoreError.accountNotFound(bob.id)) {
      try await facade.engine.sendPendingActions(of: bob.id)
    }
    await #expect(throws: MailStoreError.accountNotFound(bob.id)) {
      try await facade.engine.setChosenTrash(nil, for: bob.id)
    }
    await #expect(throws: MailStoreError.accountNotFound(bob.id)) {
      try await facade.engine.chosenTrash(of: bob.id)
    }
    // A move needs a target in the message's own account.
    let bobsArchive = MailboxID(rawValue: 999_999)
    await #expect(throws: MailStoreError.invalidAction("no target mailbox for account \(alice.id)"))
    {
      try await facade.engine.move([alices], to: [bob.id: bobsArchive])
    }
    #expect(try await db.pendingOperations(of: alice.id).isEmpty)
  }

  // MARK: Sent, queued, or left for the syncing process

  @Test func anActionIsSentQueuedOrLeftForTheSyncingProcess() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "MailEngineActions-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: url) }
    let facade = try Facade()
    func engine() throws -> MailEngine {
      MailEngine(
        database: try MailDatabase.open(at: url.appendingPathComponent("mail.sqlite")),
        credentialStore: facade.credentials,
        providerFactory: facade.accounts.factory(facade.credentials), clock: facade.clock,
        random: { 0 }, policy: SyncPolicy(batchSize: 10),
        reportBug: { Issue.record("bug: \($0)") }, bodiesDirectory: url)
    }
    let first = try engine()
    let alice = try await Self.synced(["alice"], facade, engine: first)[0]
    let db = first.database
    let ids = [
      try await Self.message(db, alice.account, "INBOX", uid: 1),
      try await Self.message(db, alice.account, "INBOX", uid: 2),
      try await Self.message(db, alice.account, "INBOX", uid: 3),
    ]

    // Not started, nobody syncs: the engine takes the lock, sends now and lets it go.
    var result = try await first.setRead(true, on: [ids[0]])
    #expect(result.delivery == [alice.account.id: .sent(undone: [])])
    #expect(Self.flags(alice.server, uid: 1, in: "INBOX")?.contains(.seen) == true)

    // Started: queued for this engine's sync.
    try await first.start()
    result = try await first.setRead(true, on: [ids[1]])
    #expect(result.delivery == [alice.account.id: .queued(nil)])

    // Another engine on the same directory only records.
    let second = try engine()
    result = try await second.setFlagged(true, on: [ids[2]])
    #expect(result.delivery == [alice.account.id: .leftForSyncingProcess])
    #expect(try await second.sendPendingActions() == [alice.account.id: .leftForSyncingProcess])
    let queued = try await second.database.pendingOperations(of: alice.account.id)
    #expect(queued.contains { $0.id == result.operations.first })
    #expect(try await second.database.message(ids[2])?.header.flags.contains(.flagged) == true)

    // Once the syncing engine stops, the other one may send.
    await first.stop()
    let delivery = try await second.sendPendingActions(of: alice.account.id)
    #expect(delivery == [alice.account.id: .sent(undone: [])])
    #expect(Self.flags(alice.server, uid: 3, in: "INBOX")?.contains(.flagged) == true)
    #expect(Self.flags(alice.server, uid: 2, in: "INBOX")?.contains(.seen) == true)
    #expect(try await second.database.pendingOperations(of: alice.account.id).isEmpty)
  }

  /// An action the server refuses while sending now comes back as sent, with the undone action.
  @Test func aRefusalWhileSendingNowIsInTheResult() async throws {
    let facade = try Facade()
    let synced = try await Self.synced(["alice", "bob"], facade)
    let alice = synced[0]
    alice.server.failNext(
      .changeFlags, with: MailProviderError(.permanent, "refused", sessionEnded: false))
    let ids = [
      try await Self.message(facade.database, alice.account, "INBOX", uid: 1),
      try await Self.message(facade.database, synced[1].account, "INBOX", uid: 1),
    ]
    let result = try await facade.engine.setFlagged(true, on: ids)
    guard case .sent(let undone)? = result.delivery[alice.account.id] else {
      Issue.record("not sent: \(result.delivery)")
      return
    }
    #expect(undone.map(\.messageID) == [ids[0]])
    #expect(undone.map(\.reason) == [.refused])
    #expect(result.delivery[synced[1].account.id] == .sent(undone: []))
    #expect(try await facade.database.undoneActions(of: alice.account.id) == undone)
  }
}
