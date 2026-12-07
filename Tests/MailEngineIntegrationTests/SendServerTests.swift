import Foundation
import MailCredentials
import MailEngine
import MailModel
import MailProvider
import MailProviderIMAP
import MailStore
import MailSync
import Testing

/// Composing and sending through the engine against the real test server: a reply goes out
/// through the server's submission service, arrives in the recipient's INBOX in its thread, and
/// its copy is filed in the sender's Sent mailbox once. In an extension of the serialized suite:
/// another test kills the server's IMAP sessions.
extension EngineServerTests {
  /// Alice replies to a message from Bob, with an engine that does not sync (as the command-line
  /// client sends): the call returns once the message is sent.
  @Test func aReplySentThroughTheServerArrivesInItsThreadAndIsFiledOnce() async throws {
    let server = EngineTestServer.current!
    let environment = ProcessInfo.processInfo.environment
    let smtpHost = try #require(environment["MAIL_TEST_SMTP_HOST"])
    let smtpPort = try #require(environment["MAIL_TEST_SMTP_PORT"].flatMap(Int.init))
    let marker = "reply-\(UUID().uuidString.prefix(8))"
    let mailbox = EngineTestServer.uniqueMailbox("EngineReply")
    let original =
      "From: Bob <bob@example.test>\r\nTo: Alice <alice@example.test>\r\n"
      + "Subject: Plans \(marker)\r\nDate: Thu, 28 May 2026 12:00:00 +0000\r\n"
      + "Message-ID: <\(marker)@example.test>\r\nReferences: <earlier-\(marker)@example.test>\r\n"
      + "MIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nShall we meet?\r\n"
    try server.writeMessages(to: mailbox, of: server.alice, contents: [Array(original.utf8)])

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "engine-send-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let credentials = InMemoryCredentialStore()
    let engine = MailEngine(
      database: try MailDatabase.open(at: directory.appendingPathComponent("mail.sqlite")),
      credentialStore: credentials,
      providerFactory: MailEngine.imapProviderFactory(
        credentialStore: credentials,
        options: IMAPProvider.Options(
          connectTimeout: .seconds(10), commandInactivityTimeout: .seconds(30))),
      policy: SyncPolicy(
        batchSize: 200, retryBaseDelay: .milliseconds(200), retryMaximumDelay: .seconds(2),
        periodicInterval: .seconds(3_600)),
      bodiesDirectory: directory)
    var account = server.account(server.alice)
    account.outgoing = ServerSettings(
      host: smtpHost, port: smtpPort, security: .none, username: server.alice.name)
    try await engine.addAccount(account, secret: .password(server.alice.password))
    try await engine.start()
    for await status in engine.statusUpdates()
    where (status.accounts[account.id]?.finishedPasses ?? 0) >= 1 { break }
    await engine.stop()

    let mailboxID = try #require(
      try await engine.database.mailboxes(of: account.id).first { $0.mailbox.path == mailbox }
    ).id
    let message = try #require(
      try await engine.database.messages(in: mailboxID, limit: 10).messages.first
    ).id
    let reply = try await engine.createReply(to: message, text: "Yes, at noon.")
    #expect(reply.content.to.map(\.address) == ["bob@example.test"])

    let result = try await engine.sendDraft(reply.id)

    #expect(result.outcome == .sent)
    #expect(try await engine.drafts(of: account.id).isEmpty)
    #expect(try await engine.outbox(of: account.id).isEmpty)

    // In Bob's INBOX, in the thread. Delivery goes through the server's relay: wait for it.
    let subject = "Re: Plans \(marker)"
    var arrived: [String] = []
    for _ in 0..<100 {
      arrived = try search(server, server.bob, "INBOX", ["header", "Subject", subject])
      if !arrived.isEmpty { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    try #require(arrived.count == 1, "the reply did not arrive in bob's INBOX once: \(arrived)")
    let headers = try server.doveadm([
      "fetch", "-u", server.bob.name, "hdr", "mailbox", "INBOX", "header", "Subject", subject,
    ])
    let unfolded = headers.replacingOccurrences(of: "\r", with: "")
      .replacingOccurrences(of: "\n ", with: " ").replacingOccurrences(of: "\n\t", with: " ")
    let lines = unfolded.split(separator: "\n").map(String.init)
    #expect(lines.contains("In-Reply-To: <\(marker)@example.test>"), "\(headers)")
    #expect(
      lines.contains("References: <earlier-\(marker)@example.test> <\(marker)@example.test>"),
      "\(headers)")
    #expect(lines.contains("From: alice <alice@example.test>"), "\(headers)")
    let messageIDLine = try #require(lines.first { $0.hasPrefix("Message-ID: <") }, "\(headers)")
    let messageID = String(messageIDLine.dropFirst("Message-ID: <".count).dropLast())

    // Filed in Alice's Sent once, and the original marked answered.
    let filed = try search(server, server.alice, "Sent", ["header", "Message-ID", messageID])
    #expect(filed.count == 1, "alice's Sent holds the reply \(filed.count) times")
    #expect(try server.contents(of: server.alice)[mailbox]?[1]?.flags.contains(.answered) == true)
  }

  /// The lines of `doveadm search` for the query in a mailbox of `user`: one per message.
  private func search(
    _ server: EngineTestServer, _ user: EngineTestServer.User, _ mailbox: String,
    _ query: [String]
  ) throws -> [String] {
    try server.doveadm(["search", "-u", user.name, "mailbox", mailbox] + query)
      .split(separator: "\n").map(String.init).filter { !$0.isEmpty }
  }
}
