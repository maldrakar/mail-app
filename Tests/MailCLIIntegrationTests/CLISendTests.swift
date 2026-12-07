import Foundation
import Testing

// `send`, `reply --all`, `forward` and a refused recipient, run as subprocesses against the
// local test server's submission service, with what arrived checked with doveadm. An extension
// of ``CLIServerTests``, so it runs serialized with the suites that count the messages of bob's
// INBOX, which these tests deliver to.
extension CLIServerTests {
  @Test func aMessageFromStandardInputIsSentThroughTheServer() async throws {
    let client = try sendingClient()
    defer { client.cleanUp() }
    let marker = "send-\(UUID().uuidString.prefix(8))"

    let sent = try client.run(
      [
        "send", "--from", address(testServer.alice), "--to", address(testServer.bob), "--subject",
        "Note \(marker)", "--json",
      ], stdin: "Hello from standard input.\n")
    #expect(sent.status == 0, "\(sent.output)\(sent.errors)")
    let document = try json(sent.output)
    #expect(document["result"] as? String == "sent")
    let messageID = try #require(document["messageId"] as? String)

    try await expectDeliveredOnce(messageID, to: [testServer.bob])
    let text = try fetch(testServer.bob, messageID)
    #expect(text.contains("Hello from standard input."))
    #expect(try client.run(["outbox", "list"]).output == "The outboxes are empty.\n")
  }

  @Test func aReplyToAllAndAForwardWithAnAttachmentArriveOnce() async throws {
    let client = try sendingClient()
    defer { client.cleanUp() }
    let marker = "reply-\(UUID().uuidString.prefix(8))"
    // From Bob to Alice, with a copy to another address of Alice's (as the client does not
    // know it is hers, a reply to all goes there too).
    let original =
      "From: Bob <\(address(testServer.bob))>\r\nTo: Alice <\(address(testServer.alice))>\r\n"
      + "Cc: Alice Elsewhere <\(testServer.alice.name)@elsewhere.test>\r\n"
      + "Subject: Plans \(marker)\r\nDate: Thu, 28 May 2026 12:00:00 +0000\r\n"
      + "Message-ID: <\(marker)@example.test>\r\nMIME-Version: 1.0\r\n"
      + "Content-Type: text/plain; charset=utf-8\r\n\r\nShall we meet?\r\n"
    try save(original, to: testServer.alice)
    let synced = try client.run(["sync"])
    try #require(synced.status == 0, "\(synced.errors)")
    let listed = try json(
      try client.run([
        "messages", "--account", address(testServer.alice), "--mailbox", "INBOX", "--limit", "1000",
        "--json",
      ]).output)
    let found = (listed["messages"] as? [[String: Any]] ?? []).first {
      $0["subject"] as? String == "Plans \(marker)"
    }
    let id = try #require(found?["id"] as? String)

    let reply = try client.run(["reply", id, "--all", "--json"], stdin: "Yes, at noon.\n")
    #expect(reply.status == 0, "\(reply.output)\(reply.errors)")
    let replyID = try #require(try json(reply.output)["messageId"] as? String)
    try await expectDeliveredOnce(replyID, to: [testServer.bob, testServer.alice])
    let replied = try fetch(testServer.bob, replyID)
    #expect(replied.contains("Re: Plans \(marker)"))
    #expect(replied.contains("In-Reply-To: <\(marker)@example.test>"))
    #expect(replied.contains("Yes, at noon."))

    let file = client.directory.appendingPathComponent("agenda-\(marker).txt")
    try Data("1. Lunch\n2. Plans\n".utf8).write(to: file)
    let forward = try client.run(
      ["forward", id, "--to", address(testServer.bob), "--attach", file.path, "--json"],
      stdin: "See the agenda.\n")
    #expect(forward.status == 0, "\(forward.output)\(forward.errors)")
    let forwardID = try #require(try json(forward.output)["messageId"] as? String)
    try await expectDeliveredOnce(forwardID, to: [testServer.bob])
    let forwarded = try fetch(testServer.bob, forwardID)
    #expect(forwarded.contains("Plans \(marker)"))
    #expect(forwarded.contains("See the agenda."))
    #expect(forwarded.contains("agenda-\(marker).txt"))
    // No draft is left.
    #expect(try client.run(["drafts", "list"]).output == "No drafts.\n")
  }

  @Test func aRecipientRefusedForGoodReturnsTheMessageAsADraft() async throws {
    let client = try sendingClient()
    defer { client.cleanUp() }
    let marker = "refused-\(UUID().uuidString.prefix(8))"

    let sent = try client.run(
      [
        "send", "--from", address(testServer.alice), "--to", "nosuchuser@example.test",
        "--subject", "Nobody \(marker)", "--json",
      ], stdin: "Is anyone there?\n")
    #expect(sent.status == 1, "\(sent.output)\(sent.errors)")
    let document = try json(sent.output)
    #expect(document["result"] as? String == "returned")
    #expect((document["error"] as? [String: Any])?["code"] as? String == "recipientRefused")
    #expect(document["refusedAddress"] as? String == "nosuchuser@example.test")
    let draft = try #require(document["draft"] as? String)

    let listed = try client.run(["drafts", "list", "--json"])
    #expect(listed.status == 0, "\(listed.errors)")
    let accounts = try json(listed.output)["accounts"] as? [[String: Any]] ?? []
    let drafts = accounts.flatMap { $0["drafts"] as? [[String: Any]] ?? [] }
    #expect(drafts.map { $0["id"] as? String } == [draft])
    let returned = try #require(drafts.first?["returned"] as? [String: Any])
    #expect(returned["refusedAddress"] as? String == "nosuchuser@example.test")
    #expect(try client.run(["drafts", "list"]).output.contains("nosuchuser@example.test"))

    let discarded = try client.run(["drafts", "discard", draft])
    #expect(discarded.status == 0, "\(discarded.errors)")
    #expect(try client.run(["drafts", "list"]).output == "No drafts.\n")
    #expect(try client.run(["outbox", "list"]).output == "The outboxes are empty.\n")
    // Nothing was filed in Sent.
    #expect(
      try search(testServer.alice, "Sent", ["header", "Subject", "Nobody \(marker)"]).isEmpty)
  }

  // MARK: Helpers

  private var testServer: CLITestServer { CLITestServer.current! }

  /// The address that reaches `user` on the test server.
  private func address(_ user: CLITestServer.User) -> String { "\(user.name)@example.test" }

  /// A client with Alice's and Bob's accounts, each sending through the submission service,
  /// synced once.
  private func sendingClient() throws -> CLIClient {
    let submission = try #require(SubmissionService.current)
    let client = try CLIClient(testServer)
    for user in [testServer.alice, testServer.bob] {
      let added = try client.run(
        [
          "account", "add", "--email", address(user), "--host", testServer.host, "--port",
          String(testServer.plainPort), "--security", "none", "--username", user.name,
          "--password-stdin",
        ], stdin: user.password + "\n")
      try #require(added.status == 0, "\(added.errors)")
      let outgoing = try client.run([
        "account", "set-outgoing", address(user), "--host", submission.host, "--port",
        String(submission.port), "--security", "none", "--username", user.name,
      ])
      try #require(outgoing.status == 0, "\(outgoing.errors)")
    }
    let synced = try client.run(["sync"])
    try #require(synced.status == 0, "\(synced.errors)")
    return client
  }

  /// Saves a raw message in `user`'s INBOX.
  private func save(_ message: String, to user: CLITestServer.User) throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(
      "cli-send-\(UUID().uuidString).eml")
    try Data(message.utf8).write(to: path)
    defer { try? FileManager.default.removeItem(at: path) }
    try testServer.doveadm(["save", "-u", user.name, "-m", "INBOX", path.path])
  }

  /// Checks that the message with `messageID` arrives once in the INBOX of each of
  /// `recipients` (delivery goes through the server's relay: it is waited for) and is filed
  /// once in Alice's Sent.
  private func expectDeliveredOnce(
    _ messageID: String, to recipients: [CLITestServer.User],
    sourceLocation: SourceLocation = #_sourceLocation
  ) async throws {
    let bare = String(messageID.dropFirst().dropLast())
    for user in recipients {
      var arrived: [String] = []
      for _ in 0..<100 {
        arrived = try search(user, "INBOX", ["header", "Message-ID", bare])
        if !arrived.isEmpty { break }
        try await Task.sleep(for: .milliseconds(100))
      }
      // A second copy would come with the first.
      try await Task.sleep(for: .milliseconds(300))
      arrived = try search(user, "INBOX", ["header", "Message-ID", bare])
      #expect(
        arrived.count == 1, "\(messageID) arrived \(arrived.count) times in \(user.name)'s INBOX",
        sourceLocation: sourceLocation)
    }
    let filed = try search(testServer.alice, "Sent", ["header", "Message-ID", bare])
    #expect(
      filed.count == 1, "alice's Sent holds \(messageID) \(filed.count) times",
      sourceLocation: sourceLocation)
  }

  /// The whole text of the message with `messageID` in `user`'s INBOX.
  private func fetch(_ user: CLITestServer.User, _ messageID: String) throws -> String {
    let bare = String(messageID.dropFirst().dropLast())
    let text = try testServer.doveadm([
      "fetch", "-u", user.name, "text", "mailbox", "INBOX", "header", "Message-ID", bare,
    ])
    return text.replacingOccurrences(of: "\r", with: "")
  }

  /// The lines of `doveadm search` for the query in a mailbox of `user`: one per message.
  private func search(_ user: CLITestServer.User, _ mailbox: String, _ query: [String]) throws
    -> [String]
  {
    try testServer.doveadm(["search", "-u", user.name, "mailbox", mailbox] + query)
      .split(separator: "\n").map(String.init).filter { !$0.isEmpty }
  }
}
