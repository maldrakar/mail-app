import Foundation
import MailCredentials
import MailEngine
import MailModel
import MailProvider
import MailProviderIMAP
import MailStore
import MailSync
import Testing

/// The user's actions against the real test server, through the IMAP provider. In an extension
/// of the serialized suite: another test kills the server's IMAP sessions. What reached the
/// server is read on an IMAP session of its own, outside the engine.
///
/// The test server has MOVE and UIDPLUS: a move is one command whose answer names the new UID,
/// so the copy-then-remove path is not used here (the fake server's tests cover it).
extension EngineServerTests {
  private struct ActionSetup {
    let engine: MailEngine
    let credentials: InMemoryCredentialStore
    let observer: ProviderObserver
    let account: Account
    let directory: URL

    func remove() { try? FileManager.default.removeItem(at: directory) }

    /// The messages of a mailbox, read on a new IMAP session.
    func onServer(_ path: String) async throws -> [UInt32: MessageHeader] {
      let session = try await IMAPProvider(
        account: account, credentialStore: credentials,
        options: IMAPProvider.Options(
          connectTimeout: .seconds(10), commandInactivityTimeout: .seconds(30))
      ).openSession()
      do {
        let status = try await session.status(of: path)
        let uids = try await session.messageUIDs(in: path, validity: status.validity)
        var found: [UInt32: MessageHeader] = [:]
        if !uids.isEmpty {
          found = try await session.fetchHeaders(
            in: path, validity: status.validity, uids: uids,
            options: HeaderFetchOptions(order: .ascending)
          ) { stream in
            var headers: [UInt32: MessageHeader] = [:]
            for try await batch in stream {
              for header in batch { headers[header.uid] = header }
            }
            return headers
          }
        }
        await session.close()
        return found
      } catch {
        await session.close()
        throw error
      }
    }

    /// The UID of the message with this subject in a mailbox on the server.
    func serverUID(of subject: String, in path: String) async throws -> UInt32? {
      try await onServer(path).first { $0.value.subject == subject }?.key
    }

    func mailbox(_ path: String) async throws -> MailboxID {
      try #require(
        try await engine.database.mailboxes(of: account.id).first { $0.mailbox.path == path }
      ).id
    }

    func message(uid: UInt32, in path: String) async throws -> MessageID {
      let page = try await engine.database.messages(in: try await mailbox(path), limit: 1_000)
      return try #require(page.messages.first { $0.uid == uid }).id
    }

    func passes() -> Int { engine.status.accounts[account.id]?.finishedPasses ?? 0 }

    /// Starts the engine and waits for a pass after the `count` before; stops it again.
    func syncOnce() async throws {
      let before = passes()
      try await engine.start()
      for await status in engine.statusUpdates()
      where (status.accounts[account.id]?.finishedPasses ?? 0) > before { break }
      await engine.stop()
    }
  }

  private static let actionPolicy = SyncPolicy(
    batchSize: 200, retryBaseDelay: .milliseconds(200), retryMaximumDelay: .seconds(2),
    periodicInterval: .seconds(3_600))

  /// Alice's account on an engine of its own, synced once and stopped: an engine that is not
  /// started sends each action now, and returns once it is sent.
  private func actionSetup(_ server: EngineTestServer) async throws -> ActionSetup {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "engine-actions-\(UUID().uuidString)", isDirectory: true)
    let database = try MailDatabase.open(at: directory.appendingPathComponent("mail.sqlite"))
    let credentials = InMemoryCredentialStore()
    let observer = ProviderObserver()
    let imap = MailEngine.imapProviderFactory(
      credentialStore: credentials,
      options: IMAPProvider.Options(
        connectTimeout: .seconds(10), commandInactivityTimeout: .seconds(30)))
    let engine = MailEngine(
      database: database, credentialStore: credentials,
      providerFactory: { ObservedProvider(base: imap($0), observer: observer) },
      policy: Self.actionPolicy, bodiesDirectory: directory)
    let account = server.account(server.alice)
    try await engine.addAccount(account, secret: .password(server.alice.password))
    let setup = ActionSetup(
      engine: engine, credentials: credentials, observer: observer, account: account,
      directory: directory)
    try await setup.syncOnce()
    return setup
  }

  @Test func markReadFlagAndMoveReachTheServer() async throws {
    let server = EngineTestServer.current!
    let source = EngineTestServer.uniqueMailbox("EngineActions")
    let target = EngineTestServer.uniqueMailbox("EngineActionsTarget")
    try server.writeMessages(to: source, of: server.alice, count: 3)
    try server.doveadm(["mailbox", "create", "-u", server.alice.name, target])
    let setup = try await actionSetup(server)
    defer { setup.remove() }
    let engine = setup.engine
    let sent: [AccountID: ActionDelivery] = [setup.account.id: .sent(undone: [])]

    let first = try await setup.message(uid: 1, in: source)
    #expect(try await engine.setRead(true, on: [first]).delivery == sent)
    #expect(try await setup.onServer(source)[1]?.flags == [.seen])

    let second = try await setup.message(uid: 2, in: source)
    #expect(try await engine.setFlagged(true, on: [second]).delivery == sent)
    #expect(try await setup.onServer(source)[2]?.flags == [.flagged])
    #expect(try await engine.setRead(false, on: [first]).delivery == sent)
    #expect(try await setup.onServer(source)[1]?.flags == [])

    let third = try await setup.message(uid: 3, in: source)
    let targetID = try await setup.mailbox(target)
    #expect(try await engine.move([third], to: targetID).delivery == sent)
    #expect(try await setup.onServer(source).keys.sorted() == [1, 2])
    let moved = try #require(try await setup.serverUID(of: "\(source) 3", in: target))
    let stored = try await engine.database.message(third)
    #expect(stored?.mailboxID == targetID)
    #expect(stored?.uid == moved)
    #expect(try await engine.database.pendingOperations(of: setup.account.id).isEmpty)
  }

  @Test func deleteMovesToTheTrashAndRemovesForGoodOnlyOnceConfirmed() async throws {
    let server = EngineTestServer.current!
    let source = EngineTestServer.uniqueMailbox("EngineDelete")
    try server.writeMessages(to: source, of: server.alice, count: 2)
    let setup = try await actionSetup(server)
    defer { setup.remove() }
    let engine = setup.engine
    let subject = "\(source) 1"

    let message = try await setup.message(uid: 1, in: source)
    let result = try await engine.delete([message])
    #expect(result.delivery == [setup.account.id: .sent(undone: [])])
    #expect(try await setup.onServer(source).keys.sorted() == [2])
    let inTrash = try #require(try await setup.serverUID(of: subject, in: "Trash"))
    let trash = try await setup.mailbox("Trash")
    #expect(try await engine.database.message(message)?.mailboxID == trash)
    #expect(try await engine.database.message(message)?.uid == inTrash)

    // In the Trash, delete is refused until confirmed: nothing reaches the server.
    await #expect(throws: MessageDeletionError(.removalNotConfirmed, account: setup.account.id)) {
      try await engine.delete([message])
    }
    #expect(try await engine.database.pendingOperations(of: setup.account.id).isEmpty)
    #expect(try await setup.serverUID(of: subject, in: "Trash") == inTrash)

    let removed = try await engine.delete([message], confirmingRemoval: true)
    #expect(removed.delivery == [setup.account.id: .sent(undone: [])])
    #expect(try await setup.serverUID(of: subject, in: "Trash") == nil)
    #expect(try await engine.database.message(message) == nil)
    #expect(try await engine.database.pendingOperations(of: setup.account.id).isEmpty)
  }

  /// The move's answer is lost: the source shows it went through, and the target's sync finds
  /// the message there and gives the moved row its new UID.
  @Test func aMoveWhoseAnswerIsLostIsResolvedByTheTargetsSync() async throws {
    let server = EngineTestServer.current!
    let source = EngineTestServer.uniqueMailbox("EngineLostMove")
    let target = EngineTestServer.uniqueMailbox("EngineLostMoveTarget")
    try server.writeMessages(to: source, of: server.alice, count: 2)
    try server.writeMessages(to: target, of: server.alice, count: 1)
    let setup = try await actionSetup(server)
    defer { setup.remove() }
    let engine = setup.engine
    let message = try await setup.message(uid: 2, in: source)
    let targetID = try await setup.mailbox(target)

    setup.observer.loseNextMoveAnswer()
    let lost = try await engine.move([message], to: targetID)
    guard case .queued(let issue)? = lost.delivery[setup.account.id] else {
      Issue.record("not queued: \(lost.delivery)")
      return
    }
    #expect(issue?.kind == .transient)
    #expect(try await setup.onServer(source).keys.sorted() == [1])
    let moved = try #require(try await setup.serverUID(of: "\(source) 2", in: target))
    #expect(moved > 1)

    // Sent again: the source no longer holds the message, so the move happened; only the
    // target's sync can prove its new UID.
    let again = try await engine.sendPendingActions(of: setup.account.id)
    #expect(again == [setup.account.id: .queued(nil)])
    #expect(try await engine.database.message(message)?.uid == nil)
    #expect(try await setup.onServer(source).keys.sorted() == [1])

    try await setup.syncOnce()
    let stored = try await engine.database.message(message)
    #expect(stored?.mailboxID == targetID)
    #expect(stored?.uid == moved)
    #expect(try await engine.database.pendingOperations(of: setup.account.id).isEmpty)
    // Shown once: the server's copy is the moved row, not a second message.
    let page = try await engine.database.messages(in: targetID, limit: 100)
    #expect(page.messages.compactMap(\.uid).sorted() == [1, moved])
  }
}
