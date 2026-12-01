import Foundation
import MailIMAP
import MailModel
import Testing

/// Tests against the real test server from `scripts/mail-test-server.sh`, run by
/// `scripts/integration.sh`. Skipped when its environment variables are absent.
///
/// Serialized: one test kills the server's IMAP session processes, which must not hit another
/// test's connection. Every test uses its own mailboxes, so none depends on another; each run has
/// its own server, so two runs can go at the same time.
@Suite(.serialized, .enabled(if: TestServer.isAvailable, "needs the MAIL_TEST_* environment"))
struct IMAPServerTests {
  private var server: TestServer { TestServer.current! }

  // MARK: TLS and authentication

  @Test func tlsWithThePerRunCertificateAsTheOnlyRoot() async throws {
    for serverName: String? in ["localhost", nil] {  // nil: the certificate's IP address is checked
      let connection = try await IMAPConnection.connect(
        server.tlsConfiguration(serverName: serverName))
      try await connection.authenticate(server.credentials)
      let inbox = try await connection.examine("INBOX")
      #expect(inbox.uidValidity > 0)
      try await connection.logout()
    }
  }

  @Test func tlsFailsWhenTheCertificateIsNotTrustedOrNamesAnotherHost() async throws {
    // The per-run certificate is self-signed, so it is not under any system root.
    await #expect {
      try await IMAPConnection.connect(server.tlsConfiguration(trust: .system))
    } throws: { error in
      guard case IMAPError.tlsHandshakeFailed = error else { return false }
      return true
    }
    // It names DNS:localhost and IP:127.0.0.1. Its IP entry equals the address connected to,
    // which must not stand in for another DNS name (swift-nio-ssl alone would accept it).
    await #expect {
      try await IMAPConnection.connect(server.tlsConfiguration(serverName: "mail.example.com"))
    } throws: { error in
      guard case IMAPError.tlsHandshakeFailed = error else { return false }
      return true
    }
  }

  @Test func aWrongPasswordIsRejected() async throws {
    let connection = try await IMAPConnection.connect(server.plainConfiguration)
    await #expect {
      try await connection.authenticate(.password(username: server.user, password: "wrong"))
    } throws: { error in
      guard case IMAPError.authenticationFailed(let response) = error else { return false }
      return response?.status == .no
    }
    // The connection is still usable.
    try await connection.authenticate(server.credentials)
    try await connection.logout()
  }

  // MARK: Mailboxes

  @Test func listReturnsSpecialUseRoles() async throws {
    let connection = try await server.connect()
    let mailboxes = try await connection.listMailboxes()
    var roles: [String: MailboxRole] = [:]
    for mailbox in mailboxes { roles[mailbox.descriptor.path] = mailbox.descriptor.role }
    #expect(roles["INBOX"] == .inbox)
    #expect(roles["Drafts"] == .drafts)
    #expect(roles["Sent"] == .sent)
    #expect(roles["Trash"] == .trash)
    #expect(roles["Junk"] == .junk)
    #expect(mailboxes.allSatisfy { $0.descriptor.delimiter == "/" })
    try await connection.logout()
  }

  @Test func examineReportsTheSelectedState() async throws {
    let mailbox = TestServer.uniqueMailbox("State")
    try server.writeMessages(to: mailbox, count: 3) { TestServer.smallMessage($0) }
    let connection = try await server.connect()
    let selected = try await connection.examine(mailbox)
    #expect(selected.messageCount == 3)
    #expect(selected.uidValidity > 0)
    #expect(selected.uidNext == 4)
    #expect((selected.highestModSequence ?? 0) > 0)
    #expect(await connection.reportsVanished)
    try await connection.logout()
  }

  @Test func russianFolderNamesAndNonASCIISubjectsEndToEnd() async throws {
    let parent = "Входящие-\(UUID().uuidString.prefix(4))"
    let path = "\(parent)/Отчёты"
    try server.doveadm(["mailbox", "create", "-u", server.user, path])
    let message =
      "From: =?KOI8-R?B?79Teo9Q=?= <report@example.ru>\r\n"
      + "To: =?utf-8?Q?=D0=90=D0=BB=D0=B8=D1=81=D0=B0?= <alice@example.test>\r\n"
      + "Subject: =?windows-1251?B?0fe48iC5IDU=?= =?UTF-8?B?INC30LAg0LzQsNC5?=\r\n"
      + "Date: Fri, 29 May 2026 12:00:00 +0300\r\nMessage-ID: <ru@example.ru>\r\n\r\nТекст.\r\n"
    try server.doveadm(["save", "-u", server.user, "-m", path], input: Array(message.utf8))
    let connection = try await server.connect()
    let mailboxes = try await connection.listMailboxes()
    let paths = Set(mailboxes.map(\.descriptor.path))
    #expect(paths.contains(parent))
    #expect(paths.contains(path))
    _ = try await connection.examine(path)
    let headers = try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
      var all: [MessageHeader] = []
      for try await header in stream { all.append(header.header) }
      return all
    }
    #expect(headers.count == 1)
    #expect(headers.first?.subject == "Счёт № 5 за май")
    #expect(headers.first?.from == [EmailAddress(name: "Отчёт", address: "report@example.ru")])
    #expect(headers.first?.to.first?.name == "Алиса")
    try await connection.logout()
  }

  // MARK: Fetching

  @Test func tenThousandHeadersStreamEachUIDExactlyOnce() async throws {
    let mailbox = TestServer.uniqueMailbox("Ten")
    let count = 10_000
    try server.writeMessages(to: mailbox, count: count) { TestServer.smallMessage($0) }
    let connection = try await server.connect()
    _ = try await connection.examine(mailbox)
    let clock = ContinuousClock()
    let start = clock.now
    let uids = try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
      var uids: [UInt32] = []
      uids.reserveCapacity(count)
      for try await header in stream {
        #expect(header.header.subject == "Message \(header.header.uid)")
        uids.append(header.header.uid)
      }
      return uids
    }
    let elapsed = clock.now - start
    print(
      "TIMING fetch of \(count) headers: \(seconds(elapsed)), peak RSS \(megabytes(Memory.peakResident))"
    )
    #expect(uids.count == count)
    #expect(Set(uids) == Set(1...UInt32(count)))
    #expect(elapsed < .seconds(120))

    // Again, now that the server has indexed the mailbox: closer to the client's own cost.
    let again = clock.now
    let seen = try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
      var seen = 0
      for try await _ in stream { seen += 1 }
      return seen
    }
    print(
      "TIMING second fetch of \(seen) headers (server cache warm): \(seconds(clock.now - again))")
    #expect(seen == count)
    try await connection.logout()
  }

  @Test func longEnvelopeAndBodyStructureLinesFitTheConfiguredLimit() async throws {
    let mailbox = TestServer.uniqueMailbox("Long")
    let recipients = (1...400).map { "\"Recipient Number \($0)\" <recipient\($0)@example.test>" }
    try server.writeMessages(to: mailbox, count: 4) { index in
      switch index {
      case 2:
        return TestServer.smallMessage(
          index, subject: "Many recipients",
          extraHeaders: "Cc: " + recipients.joined(separator: ",\r\n ") + "\r\n")
      case 3: return Self.deepMessage()
      default: return TestServer.smallMessage(index)
      }
    }
    let connection = try await server.connect()
    _ = try await connection.examine(mailbox)
    let headers = try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
      var all: [MessageHeader] = []
      for try await header in stream { all.append(header.header) }
      return all
    }
    #expect(headers.map(\.uid) == [1, 2, 3, 4])
    #expect(headers[1].cc.count == 400)
    #expect(
      headers[1].cc.last
        == EmailAddress(name: "Recipient Number 400", address: "recipient400@example.test"))
    let structure = try #require(headers[2].bodyStructure.flatMap { MIMEStructure(encoded: $0) })
    var depth = 0
    var part = structure.root
    while let child = part.parts?.first, part.type == "multipart" {
      depth += 1
      part = child
    }
    #expect(depth >= 20)
    #expect((headers[2].bodyStructure?.count ?? 0) > 8_192)
    try await connection.logout()
  }

  /// A message whose BODYSTRUCTURE is deeply nested and very long (hundreds of parts with long
  /// names).
  static func deepMessage() -> [UInt8] {
    let depth = 25
    var text =
      "From: a@example.test\r\nTo: b@example.test\r\nSubject: Deep\r\n"
      + "Date: Thu, 28 May 2026 12:00:00 +0000\r\nMIME-Version: 1.0\r\n"
    for level in 0..<depth {
      text += "Content-Type: multipart/mixed; boundary=\"b\(level)\"\r\n\r\n--b\(level)\r\n"
    }
    text += "Content-Type: text/plain\r\n\r\ninner\r\n"
    for part in 0..<300 {
      let name = "a-rather-long-attachment-file-name-to-make-the-structure-line-long-\(part).bin"
      text +=
        "--b\(depth - 1)\r\nContent-Type: application/octet-stream; name=\"\(name)\"\r\n"
        + "Content-Disposition: attachment; filename=\"\(name)\"\r\n"
        + "Content-Transfer-Encoding: base64\r\n\r\nAAAA\r\n"
    }
    for level in (0..<depth).reversed() { text += "--b\(level)--\r\n" }
    return Array(text.utf8)
  }

  @Test func flagChangesAndVanishedUIDsSinceAModSequence() async throws {
    let mailbox = TestServer.uniqueMailbox("Changes")
    try server.writeMessages(to: mailbox, count: 10) { TestServer.smallMessage($0) }
    let connection = try await server.connect()
    let before = try await connection.examine(mailbox)
    let modSequence = try #require(before.highestModSequence)

    // Out of band, as another client would.
    try server.doveadm([
      "flags", "add", "-u", server.user, "\\Flagged", "mailbox", mailbox, "uid", "1:3",
    ])
    try server.doveadm(["expunge", "-u", server.user, "mailbox", mailbox, "uid", "4:6"])

    let after = try await connection.examine(mailbox)
    #expect((after.highestModSequence ?? 0) > modSequence)
    let changes = try await connection.fetchChanges(since: modSequence) { stream in
      var all: [MailboxChange] = []
      for try await change in stream { all.append(change) }
      return all
    }
    var flagged: [UInt32] = []
    var vanished = UIDRanges()
    for change in changes {
      switch change {
      case .flags(let uid, let flags, _, let changeModSequence):
        #expect(flags.contains(.flagged))
        #expect((changeModSequence ?? 0) > modSequence)
        flagged.append(uid)
      case .vanished(let ranges):
        vanished.add(ranges)
      }
    }
    #expect(flagged.sorted() == [1, 2, 3])
    #expect(vanished.uids == [4, 5, 6])

    // The fallback for servers without QRESYNC.
    #expect(try await connection.allUIDs() == [1...3, 7...10])
    try await connection.logout()
  }

  // MARK: Bodies, failures and cancellation

  /// Writes one message of about 20 MB without holding it in memory.
  private func writeBigMessage(to mailbox: String) throws -> Int {
    let line = Array(
      (String(repeating: "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo", count: 2) + "\r\n").utf8)
    let header = Array(
      ("From: big@example.test\r\nTo: alice@example.test\r\nSubject: Big\r\n"
        + "Date: Thu, 28 May 2026 12:00:00 +0000\r\nMIME-Version: 1.0\r\n"
        + "Content-Type: application/octet-stream\r\nContent-Transfer-Encoding: base64\r\n\r\n")
        .utf8)
    let lines = 20 * 1024 * 1024 / line.count
    let folder = (server.maildir as NSString).appendingPathComponent(".\(mailbox)")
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

  @Test func aTwentyMegabyteBodyStreamsWithBoundedMemory() async throws {
    let mailbox = TestServer.uniqueMailbox("Big")
    let size = try writeBigMessage(to: mailbox)
    let connection = try await server.connect()
    _ = try await connection.examine(mailbox)
    let baseline = Memory.currentResident ?? 0
    let clock = ContinuousClock()
    let start = clock.now
    let (received, highest) = try await connection.fetchBody(uid: 1) { stream in
      var received = 0
      var highest = baseline
      for try await chunk in stream {
        received += chunk.count
        highest = max(highest, Memory.currentResident ?? 0)
      }
      return (received, highest)
    }
    let growth = highest - baseline
    print(
      "TIMING body of \(megabytes(size)): \(seconds(clock.now - start)), resident memory grew by "
        + "at most \(megabytes(growth)) while streaming, peak RSS \(megabytes(Memory.peakResident))"
    )
    #expect(received == size)
    // Holding the body would need at least its 20 MB.
    #expect(growth < 12 * 1_048_576)
    try await connection.logout()
  }

  @Test func aServerKilledMidFetchMakesTheStreamThrow() async throws {
    let mailbox = TestServer.uniqueMailbox("Kill")
    _ = try writeBigMessage(to: mailbox)
    let connection = try await server.connect()
    _ = try await connection.examine(mailbox)
    var received = 0
    await #expect {
      try await connection.fetchBody(uid: 1) { stream in
        for try await chunk in stream {
          if received == 0 {
            // The rest of the 20 MB cannot all be in flight: back-pressure holds the server.
            try server.killIMAPSessions()
          }
          received += chunk.count
        }
      }
    } throws: { error in
      guard case IMAPError.connectionClosed = error else { return false }
      return true
    }
    print("TIMING killed after \(megabytes(received)) of the body had arrived")
    #expect(received < 20 * 1_048_576)
    // A new connection works.
    let again = try await server.connect()
    try await again.logout()
  }

  @Test func aCancelledFetchThrowsPromptly() async throws {
    let mailbox = TestServer.uniqueMailbox("Cancel")
    try server.writeMessages(to: mailbox, count: 3_000) { TestServer.smallMessage($0) }
    let connection = try await server.connect()
    _ = try await connection.examine(mailbox)
    let (progress, report) = AsyncStream.makeStream(of: Int.self)
    let task = Task {
      try await connection.fetchHeaders(uids: [1...UInt32.max]) { stream in
        var count = 0
        for try await _ in stream {
          count += 1
          report.yield(count)
          try await Task.sleep(for: .milliseconds(1))
        }
        return count
      }
    }
    for await count in progress where count >= 100 { break }
    let clock = ContinuousClock()
    let start = clock.now
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    let elapsed = clock.now - start
    print("TIMING cancellation took effect after \(seconds(elapsed))")
    #expect(elapsed < .seconds(2))
    await #expect(throws: IMAPError.self) { try await connection.examine(mailbox) }
  }
}

/// Collects UID ranges for comparison.
struct UIDRanges {
  var uids: [UInt32] = []
  mutating func add(_ ranges: [ClosedRange<UInt32>]) {
    for range in ranges { uids.append(contentsOf: range) }
    uids.sort()
  }
}
