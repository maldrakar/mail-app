import Foundation
import MailModel
import MailProvider
import MailStore
import Testing

@testable import MailProviderIMAP

/// The IMAP provider against the real test server from `scripts/mail-test-server.sh`, run by
/// `scripts/integration.sh`. Skipped when its environment variables are absent.
///
/// Serialized: one test kills the server's IMAP session processes, which must not hit another
/// test's connection. Every test uses its own mailboxes.
@Suite(
  .serialized, .timeLimit(.minutes(5)),
  .enabled(if: ProviderTestServer.isAvailable, "needs the MAIL_TEST_* environment"))
struct IMAPProviderServerTests {
  private var server: ProviderTestServer { ProviderTestServer.current! }

  private func session(
    _ user: ProviderTestServer.User? = nil, changeStrategyLimit: ChangeStrategy? = nil,
    maximumResponseSize: Int? = nil
  ) async throws -> any MailProviderSession {
    try await server.provider(
      user ?? server.alice, changeStrategyLimit: changeStrategyLimit,
      maximumResponseSize: maximumResponseSize
    ).openSession()
  }

  private func kind(_ error: any Error) -> MailProviderError.Kind? {
    (error as? MailProviderError)?.kind
  }

  // MARK: Mailboxes

  @Test func listsRolesHierarchyAndRussianNamesOverTLS() async throws {
    let parent = "Входящие-\(UUID().uuidString.prefix(4))"
    let child = "\(parent)/Отчёты"
    try server.doveadm(["mailbox", "create", "-u", server.alice.name, child])
    let session = try await server.provider(server.alice, tls: true).openSession()
    let mailboxes = try await session.listMailboxes()
    var byPath: [String: ProviderMailbox] = [:]
    for mailbox in mailboxes { byPath[mailbox.path] = mailbox }
    #expect(byPath["INBOX"]?.role == .inbox)
    #expect(byPath["Sent"]?.role == .sent)
    #expect(byPath["Drafts"]?.role == .drafts)
    #expect(byPath["Trash"]?.role == .trash)
    #expect(byPath["Junk"]?.role == .junk)
    #expect(byPath[child]?.parentPath == parent)
    #expect(byPath[child]?.descriptor.delimiter == "/")
    #expect(byPath[parent]?.parentPath == nil)
    #expect(byPath[child]?.role == MailboxRole.none)
    // The non-ASCII name round-trips through modified UTF-7 when opened.
    let status = try await session.status(of: child)
    #expect(status.messageCount == 0)
    #expect(status.path == child)
    await session.close()
    #expect(!session.isUsable)
  }

  @Test func theInboxIsNormalised() async throws {
    let session = try await session()
    let mailboxes = try await session.listMailboxes()
    #expect(mailboxes.filter { $0.path.uppercased() == "INBOX" }.map(\.path) == ["INBOX"])
    #expect(mailboxes.filter { $0.role == .inbox }.count == 1)
    let canonical = try await session.status(of: "INBOX")
    for spelling in ["inbox", "Inbox", "iNbOx"] {
      let status = try await session.status(of: spelling)
      #expect(status.path == "INBOX")
      #expect(status.validity == canonical.validity)
      _ = try await session.messageUIDs(in: spelling, validity: canonical.validity)
    }
    await session.close()
  }

  // MARK: Headers

  @Test func threeThousandHeadersStreamNewestFirstAndFitTheStore() async throws {
    let mailbox = ProviderTestServer.uniqueMailbox("Three")
    let count = 3_000
    try server.writeMessages(to: mailbox, of: server.alice, count: count) {
      ProviderTestServer.message($0)
    }
    let session = try await session()
    let status = try await session.status(of: mailbox)
    #expect(status.messageCount == count)
    #expect(status.nextUID == UInt32(count + 1))
    #expect(status.changeCursor != nil)

    // The store the sync engine will write to: the tokens and headers must fit it as they are.
    let store = try MailDatabase.inMemory()
    let account = Account(
      id: server.alice.accountID, displayName: "Alice", emailAddress: "alice@example.test",
      providerKind: .genericIMAP,
      incoming: ServerSettings(
        host: server.host, port: server.plainPort, security: .none, username: "alice"),
      outgoing: ServerSettings(host: server.host, port: 25, security: .none, username: "alice"))
    try await store.createAccount(account)
    let stored = try await store.upsertMailboxes(
      [MailboxDescriptor(path: mailbox, delimiter: "/")], for: account.id)
    let syncState = try #require(MailboxSyncState(storing: status))

    let clock = ContinuousClock()
    let start = clock.now
    let sizes = try await session.fetchHeaders(
      in: mailbox, validity: status.validity, uids: .all,
      options: HeaderFetchOptions(order: .newestFirst, batchSize: 500)
    ) { stream in
      var sizes: [Int] = []
      var previous = UInt32.max
      for try await batch in stream {
        sizes.append(batch.count)
        for header in batch {
          #expect(header.uid < previous)
          previous = header.uid
          #expect(header.subject == "Message \(header.uid)")
          #expect(header.messageIDHeader == "<m\(header.uid)@example.test>")
          #expect(header.to == [EmailAddress(name: "Alice", address: "alice@example.test")])
          #expect(header.bodyStructure != nil)
        }
        try await store.writeMessages(batch, to: stored[0].id, syncState: syncState)
      }
      return sizes
    }
    print("TIMING provider: \(count) headers newest first in batches of 500: \(clock.now - start)")
    #expect(sizes == Array(repeating: 500, count: 6))
    #expect(try await store.storedUIDRanges(in: stored[0].id) == [1...UInt32(count)])
    #expect(try await store.syncState(of: stored[0].id).syncPoint == status.syncPoint)

    // Ascending, a part of the mailbox, minimal detail.
    let ascending = try await session.fetchHeaders(
      in: mailbox, validity: status.validity, uids: [10...19, 2_995...3_100],
      options: HeaderFetchOptions(order: .ascending, batchSize: 4, detail: .minimal)
    ) { try await $0.collect() }
    #expect(ascending.map(\.count) == [4, 4, 4, 4])
    #expect(ascending.flatMap { $0.map(\.uid) } == Array(10...19) + Array(2_995...3_000))
    #expect(ascending.allSatisfy { $0.allSatisfy { $0.subject == nil && $0.size != nil } })
    #expect(session.isUsable)
    await session.close()
  }

  @Test func aMessageTooLargeIsNamedAfterTheHeadersBeforeIt() async throws {
    let mailbox = ProviderTestServer.uniqueMailbox("Large")
    let recipients = (1...5_000).map { "\"Recipient Number \($0)\" <recipient\($0)@example.test>" }
    try server.writeMessages(to: mailbox, of: server.alice, count: 5) { index in
      index == 3
        ? ProviderTestServer.message(
          index, extraHeaders: "Cc: " + recipients.joined(separator: ",\r\n ") + "\r\n")
        : ProviderTestServer.message(index)
    }
    let limit = 128 * 1024
    let session = try await session(maximumResponseSize: limit)
    let status = try await session.status(of: mailbox)
    var delivered: [UInt32] = []
    await #expect {
      try await session.fetchHeaders(
        in: mailbox, validity: status.validity, uids: .all, options: HeaderFetchOptions()
      ) { stream in
        for try await batch in stream { delivered += batch.map(\.uid) }
      }
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .messageTooLarge && error?.uid == 3 && error?.sessionEnded == true
    }
    // The batch fetches in ascending order on the wire; what arrived before UID 3 was delivered.
    #expect(delivered == [2, 1])
    #expect(!session.isUsable)

    // The caller's recovery: the large message with minimal detail, the rest in full.
    let again = try await self.session(maximumResponseSize: limit)
    let minimal = try await again.fetchHeaders(
      in: mailbox, validity: status.validity, uids: [3...3],
      options: HeaderFetchOptions(detail: .minimal)
    ) { try await $0.collect() }
    #expect(minimal.flatMap { $0.map(\.uid) } == [3])
    let rest = try await again.fetchHeaders(
      in: mailbox, validity: status.validity, uids: [4...5], options: HeaderFetchOptions()
    ) { try await $0.collect() }
    #expect(rest.flatMap { $0.map(\.uid) } == [5, 4])
    await again.close()
  }

  // MARK: Changes

  @Test(arguments: [ChangeStrategy.qresync, .condStore, .fullScan])
  func flagChangesAndRemovalsSinceACursor(strategy: ChangeStrategy) async throws {
    let mailbox = ProviderTestServer.uniqueMailbox("Changes")
    try server.writeMessages(to: mailbox, of: server.alice, count: 10) {
      ProviderTestServer.message($0)
    }
    let session = try await session(changeStrategyLimit: strategy)
    let before = try await session.status(of: mailbox)
    #expect(before.changeCursor != nil)

    // Out of band, as another client would.
    try server.doveadm([
      "flags", "add", "-u", server.alice.name, "\\Flagged $Work", "mailbox", mailbox, "uid", "1:3",
    ])
    try server.doveadm(["expunge", "-u", server.alice.name, "mailbox", mailbox, "uid", "4:6"])
    let newUID = try deliver(to: mailbox)

    let after = try await session.status(of: mailbox)
    let changes = try await session.fetchChanges(
      in: mailbox, since: before.syncPoint, known: [1...10]
    ) { try await $0.collect() }
    var flags: [UInt32: (MessageFlags, Set<String>)] = [:]
    var removed = MessageUIDSet()
    for change in changes {
      switch change {
      case .flags(let uid, let messageFlags, let keywords): flags[uid] = (messageFlags, keywords)
      case .removed(let uids): removed = removed.union(uids)
      }
    }
    #expect(removed == [4...6])
    #expect(flags[newUID] == nil, "new mail is not reported as a change")
    for uid: UInt32 in 1...3 {
      #expect(flags[uid]?.0 == [.flagged], "UID \(uid)")
      #expect(flags[uid]?.1 == ["$Work"], "UID \(uid)")
    }
    switch strategy {
    case .qresync, .condStore:
      #expect(Set(flags.keys) == [1, 2, 3])
    case .fullScan:
      #expect(Set(flags.keys) == [1, 2, 3, 7, 8, 9, 10])
      #expect(flags[7]?.0 == [])
    }

    // Nothing changed since the new status: no changes (QRESYNC sends no command at all).
    let none = try await session.fetchChanges(
      in: mailbox, since: after.syncPoint, known: [1...3, 7...10]
    ) { try await $0.collect() }
    if strategy == .fullScan {
      #expect(none.count == 7)
    } else {
      #expect(none.isEmpty)
    }
    #expect(session.isUsable)
    await session.close()
  }

  @Test func withoutACursorEveryKnownMessageIsCompared() async throws {
    let mailbox = ProviderTestServer.uniqueMailbox("NoCursor")
    try server.writeMessages(to: mailbox, of: server.alice, count: 6) {
      ProviderTestServer.message($0)
    }
    let session = try await session()
    let status = try await session.status(of: mailbox)
    try server.doveadm([
      "flags", "add", "-u", server.alice.name, "\\Seen", "mailbox", mailbox, "uid", "2",
    ])
    try server.doveadm(["expunge", "-u", server.alice.name, "mailbox", mailbox, "uid", "5"])
    let changes = try await session.fetchChanges(
      in: mailbox, since: SyncPoint(validity: status.validity, cursor: nil), known: [1...6]
    ) { try await $0.collect() }
    #expect(changes.first == .removed([5...5]))
    #expect(changes.contains(.flags(uid: 2, flags: [.seen], keywords: [])))
    #expect(changes.count == 1 + 5)
    await session.close()
  }

  @Test func aNewUIDValidityIsReportedAsReset() async throws {
    let mailbox = ProviderTestServer.uniqueMailbox("Reset")
    try server.writeMessages(to: mailbox, of: server.alice, count: 3) {
      ProviderTestServer.message($0)
    }
    let first = try await session()
    let before = try await first.status(of: mailbox)
    await first.close()
    let old = try #require(before.validity.uidValidity)
    try server.doveadm([
      "mailbox", "update", "-u", server.alice.name, "--uid-validity", String(old + 1_000), mailbox,
    ])

    let session = try await session()
    let after = try await session.status(of: mailbox)
    #expect(after.validity != before.validity)
    await #expect {
      try await session.fetchChanges(in: mailbox, since: before.syncPoint, known: [1...3]) { _ in }
    } throws: { kind($0) == .mailboxReset }
    await #expect {
      try await session.fetchHeaders(
        in: mailbox, validity: before.validity, uids: .all, options: HeaderFetchOptions()
      ) { _ in }
    } throws: { kind($0) == .mailboxReset }
    await #expect {
      try await session.fetchBody(in: mailbox, validity: before.validity, uid: 1) { _ in }
    } throws: { kind($0) == .mailboxReset }
    // A reset is about the mailbox, not the connection.
    #expect(session.isUsable)
    let uids = try await session.messageUIDs(in: mailbox, validity: after.validity)
    #expect(uids == [1...3])
    await session.close()
  }

  // MARK: Bodies

  @Test func aBodyStreamsTheMessageExactly() async throws {
    let mailbox = ProviderTestServer.uniqueMailbox("Body")
    let written = try server.writeMessages(to: mailbox, of: server.alice, count: 3) {
      ProviderTestServer.message($0, subject: "Тема \($0)")
    }
    let session = try await session()
    let status = try await session.status(of: mailbox)
    let chunks = try await session.fetchBody(in: mailbox, validity: status.validity, uid: 2) {
      try await $0.collect()
    }
    #expect(Array(chunks.joined()) == written[1])
    await #expect {
      try await session.fetchBody(in: mailbox, validity: status.validity, uid: 99) {
        try await $0.collect()
      }
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .messageNotFound && error?.uid == 99 && error?.sessionEnded == false
    }
    #expect(session.isUsable)
    // Leaving a body stream early closes the connection: the session says so.
    _ = try await session.fetchBody(in: mailbox, validity: status.validity, uid: 1) { _ in }
    #expect(!session.isUsable)
    await #expect {
      try await session.status(of: mailbox)
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .transient && error?.sessionEnded == true
    }
  }

  // MARK: Failures

  @Test func aWrongPasswordIsRejectedWithoutLeakingIt() async throws {
    let wrong = "not-the-password-\(UUID().uuidString)"
    let provider = try await server.provider(server.alice, password: wrong)
    await #expect {
      try await provider.openSession()
    } throws: { error in
      guard let error = error as? MailProviderError else { return false }
      return error.kind == .authenticationRejected && error.sessionEnded
        && !error.description.contains(wrong)
    }
  }

  @Test func aServerKilledMidStreamEndsTheStreamWithATransientError() async throws {
    let mailbox = ProviderTestServer.uniqueMailbox("Kill")
    let size = try writeBigMessage(to: mailbox)
    let provider = try await server.provider(server.alice)
    let session = try await provider.openSession()
    let status = try await session.status(of: mailbox)
    var received = 0
    await #expect {
      try await session.fetchBody(in: mailbox, validity: status.validity, uid: 1) { stream in
        for try await chunk in stream {
          if received == 0 { try server.killIMAPSessions() }
          received += chunk.count
        }
      }
    } throws: { error in
      let error = error as? MailProviderError
      return error?.kind == .transient && error?.sessionEnded == true
    }
    print("TIMING provider: killed after \(received) of \(size) bytes")
    #expect(received < size)
    #expect(!session.isUsable)
    // A new session works.
    let again = try await provider.openSession()
    #expect(try await again.status(of: mailbox).messageCount == 1)
    await again.close()
  }

  @Test func twoAccountsSyncAtOnce() async throws {
    let mailbox = ProviderTestServer.uniqueMailbox("Both")
    try server.writeMessages(to: mailbox, of: server.alice, count: 1_200) {
      ProviderTestServer.message($0, subject: "Alice \($0)")
    }
    try server.writeMessages(to: mailbox, of: server.bob, count: 700) {
      ProviderTestServer.message($0, subject: "Bob \($0)")
    }
    @Sendable func sync(_ user: ProviderTestServer.User) async throws -> [String] {
      let session = try await server.provider(user).openSession()
      let paths = try await session.listMailboxes().map(\.path)
      #expect(paths.contains(mailbox))
      let status = try await session.status(of: mailbox)
      let subjects = try await session.fetchHeaders(
        in: mailbox, validity: status.validity, uids: .all,
        options: HeaderFetchOptions(batchSize: 100)
      ) { stream in
        var subjects: [String] = []
        for try await batch in stream { subjects += batch.compactMap(\.subject) }
        return subjects
      }
      await session.close()
      return subjects
    }
    async let alice = sync(server.alice)
    async let bob = sync(server.bob)
    let (aliceSubjects, bobSubjects) = try await (alice, bob)
    #expect(aliceSubjects.count == 1_200)
    #expect(bobSubjects.count == 700)
    #expect(aliceSubjects.allSatisfy { $0.hasPrefix("Alice ") })
    #expect(bobSubjects.allSatisfy { $0.hasPrefix("Bob ") })
  }

  // MARK: Helpers

  /// Delivers one message to `mailbox` of alice through the server and returns its UID.
  private func deliver(to mailbox: String) throws -> UInt32 {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(
      "provider-\(UUID().uuidString).eml")
    try Data(ProviderTestServer.message(999)).write(to: path)
    defer { try? FileManager.default.removeItem(at: path) }
    try server.doveadm([
      "save", "-u", server.alice.name, "-m", mailbox, path.path,
    ])
    let output = try server.doveadm([
      "-f", "flow", "fetch", "-u", server.alice.name, "uid", "mailbox", mailbox, "all",
    ])
    let uids = output.split(whereSeparator: \.isWhitespace).compactMap { part -> UInt32? in
      part.hasPrefix("uid=") ? UInt32(part.dropFirst(4)) : nil
    }
    return try #require(uids.max())
  }

  /// Writes one message of about 8 MB to a new mailbox of alice, without holding it in memory.
  private func writeBigMessage(to mailbox: String) throws -> Int {
    let line = Array(
      (String(repeating: "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo", count: 2) + "\r\n").utf8)
    let header = Array(
      ("From: big@example.test\r\nTo: alice@example.test\r\nSubject: Big\r\n"
        + "Date: Thu, 28 May 2026 12:00:00 +0000\r\nMIME-Version: 1.0\r\n"
        + "Content-Type: application/octet-stream\r\nContent-Transfer-Encoding: base64\r\n\r\n")
        .utf8)
    let lines = 8 * 1024 * 1024 / line.count
    let folder = (server.alice.maildir as NSString).appendingPathComponent(".\(mailbox)")
    for sub in ["cur", "new", "tmp"] {
      try FileManager.default.createDirectory(
        atPath: (folder as NSString).appendingPathComponent(sub), withIntermediateDirectories: true)
    }
    let size = header.count + lines * line.count
    let path = (folder as NSString).appendingPathComponent("cur/1780000001.M1P1.big,S=\(size):2,")
    guard FileManager.default.createFile(atPath: path, contents: Data(header)) else {
      throw FixtureError("cannot write \(path)")
    }
    let handle = try #require(FileHandle(forWritingAtPath: path))
    try handle.seekToEnd()
    let block = Data((0..<256).flatMap { _ in line })
    for _ in 0..<(lines / 256) { try handle.write(contentsOf: block) }
    for _ in 0..<(lines % 256) { try handle.write(contentsOf: Data(line)) }
    try handle.close()
    return size
  }
}
