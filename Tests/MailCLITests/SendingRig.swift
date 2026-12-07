import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import Testing

@testable import MailCLI

/// Two accounts, Alice's and Bob's, each on its own fake server with "Message 1" (from
/// sender@example.test to Alice) in the inbox, synced once: the setting of the tests of
/// sending.
struct SendingRig {
  static let alice = "alice@example.test"
  static let bob = "bob@example.test"

  /// The server lost the connection before it answered: the message was not sent and waits.
  static let lost = OutgoingFailure(
    .noAnswer(.connectionLost), detail: "the connection closed before the server answered")
  /// The server rejected the password.
  static let rejected = OutgoingFailure(
    .authenticationRejected, serverText: "535 5.7.8 Authentication failed",
    detail: "at AUTH: 535 5.7.8 Authentication failed")
  /// The server refused a recipient for good.
  static let refused = OutgoingFailure(
    .recipientRefused(address: "nosuch@example.test", temporary: false),
    serverText: "550 5.1.1 <nosuch@example.test>: Recipient address rejected",
    detail: "at RCPT: 550 5.1.1 <nosuch@example.test>: Recipient address rejected")

  let harness: Harness
  let alice: FakeMailServer
  let bob: FakeMailServer

  init(aliceMailboxes: [ProviderMailbox] = FakeMailServer.standardMailboxes) async throws {
    harness = try Harness()
    alice = FakeMailServer(mailboxes: aliceMailboxes)
    bob = FakeMailServer()
    for (server, email) in [(alice, Self.alice), (bob, Self.bob)] {
      let message = """
        From: Sender <sender@example.test>\r
        To: \(email)\r
        Subject: Message 1\r
        Date: Thu, 28 May 2026 08:01:00 +0000\r
        Message-ID: <\(UUID().uuidString)@example.test>\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        The original text.\r

        """
      server.append(header("Message 1", minute: 1), body: Data(message.utf8), to: "INBOX")
    }
    try await harness.addAccount(Self.alice, password: "pw", server: alice)
    try await harness.addAccount(Self.bob, password: "pw", server: bob)
    let sync = await harness.run(["sync"])
    try #require(sync.status == 0, "\(sync.output)\(sync.errors)")
  }

  func run(_ arguments: [String], stdin: String = "") async -> Harness.Result {
    await harness.run(arguments, stdin: stdin)
  }

  /// Sends a message from `from` to `to` with `send --json`.
  func send(
    from: String = SendingRig.alice, to: String = SendingRig.bob, subject: String = "Hello",
    text: String = "Hello Bob.\n", extra: [String] = []
  ) async -> Harness.Result {
    await run(
      ["send", "--from", from, "--to", to, "--subject", subject, "--json"] + extra, stdin: text)
  }

  /// The id of the message of `email` with `subject` in its inbox.
  func messageID(_ email: String, subject: String = "Message 1") async throws -> String {
    let listed = await run(["messages", "--account", email, "--mailbox", "INBOX", "--json"])
    let messages = try json(listed.output)["messages"] as? [[String: Any]] ?? []
    let found = messages.first { $0["subject"] as? String == subject }
    return try #require(found?["id"] as? String, "\(listed.output)")
  }

  /// How many messages `server` has in `mailbox`.
  func count(_ server: FakeMailServer, in mailbox: String = "Sent") -> Int {
    server.uids(in: mailbox).count
  }

  /// `outbox list --json`'s object of `email`, when it lists one.
  func outbox(_ email: String) async throws -> [String: Any]? {
    let listed = await run(["outbox", "list", "--json"])
    try #require(listed.status == 0, "\(listed.errors)")
    let accounts = try json(listed.output)["accounts"] as? [[String: Any]] ?? []
    return accounts.first { ($0["account"] as? [String: Any])?["email"] as? String == email }
  }

  /// The messages of `email`'s outbox.
  func outboxMessages(_ email: String) async throws -> [[String: Any]] {
    try await outbox(email)?["messages"] as? [[String: Any]] ?? []
  }

  /// `status --json`'s outbox object of `email`.
  func statusOutbox(_ email: String) async throws -> [String: Any] {
    let status = await run(["status", "--json"])
    let accounts = try json(status.output)["accounts"] as? [[String: Any]] ?? []
    let found = accounts.first {
      ($0["account"] as? [String: Any])?["email"] as? String == email
    }
    return try #require(found?["outbox"] as? [String: Any], "\(status.output)")
  }

  /// The drafts of `email`, as `drafts list --json` lists them.
  func drafts(_ email: String) async throws -> [[String: Any]] {
    let listed = await run(["drafts", "list", "--json"])
    try #require(listed.status == 0, "\(listed.errors)")
    let accounts = try json(listed.output)["accounts"] as? [[String: Any]] ?? []
    let found = accounts.first {
      ($0["account"] as? [String: Any])?["email"] as? String == email
    }
    return found?["drafts"] as? [[String: Any]] ?? []
  }

  /// `account list --json`'s Sent settings of `email`.
  func sentSettings(_ email: String) async throws -> [String: Any] {
    let listed = await run(["account", "list", "--json"])
    let accounts = try json(listed.output)["accounts"] as? [[String: Any]] ?? []
    let found = accounts.first { $0["email"] as? String == email }
    return try #require(found?["sent"] as? [String: Any], "\(listed.output)")
  }
}

/// The text of the messages `server` accepted, each whole.
func acceptedTexts(_ server: FakeMailServer) -> [String] {
  server.acceptedSubmissions.map { String(decoding: $0.content ?? Data(), as: UTF8.self) }
}
