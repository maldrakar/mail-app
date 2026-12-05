import Foundation
import Testing

// The user's actions (`mark`, `move`, `delete`), run as subprocesses against the test server,
// their effects checked on the server with doveadm. An extension of ``CLIServerTests``, so it
// runs serialized with the suite's other tests and is skipped (and fails
// `scripts/integration.sh`) under the same condition.
extension CLIServerTests {
  @Test func actionsReachTheServer() throws {
    let server = try #require(CLITestServer.current)
    let client = try CLIClient(server)
    defer { client.cleanUp() }
    let marker = UUID().uuidString.prefix(8)
    let target = "Target-\(marker)"
    for index in 1...3 {
      try server.deliver(to: "INBOX", of: server.alice, subject: "act \(index) \(marker)")
    }
    try server.deliver(to: "INBOX", of: server.bob, subject: "bob act \(marker)")
    try server.doveadm(["mailbox", "create", "-u", server.alice.name, target])
    for user in [server.alice, server.bob] {
      let added = try client.run(
        [
          "account", "add", "--email", "\(user.name)@example.test", "--host", server.host,
          "--port", String(server.plainPort), "--security", "none", "--username", user.name,
          "--password-stdin",
        ], stdin: user.password + "\n")
      try #require(added.status == 0, "\(added.errors)")
    }
    let sync = try client.run(["sync"])
    try #require(sync.status == 0, "\(sync.output)\(sync.errors)")
    let alice = try messages(client, "alice@example.test", mailbox: "INBOX")
    let bob = try messages(client, "bob@example.test", mailbox: "INBOX")
    let first = try #require(alice["act 1 \(marker)"])
    let second = try #require(alice["act 2 \(marker)"])
    let third = try #require(alice["act 3 \(marker)"])
    let bobs = try #require(bob["bob act \(marker)"])

    // Flags, in two accounts in one call.
    let flagged = try client.run(["mark", "--flagged", first.id, bobs.id, "--json"])
    #expect(flagged.status == 0, "\(flagged.output)\(flagged.errors)")
    let results = (try json(flagged.output)["accounts"] as? [[String: Any]] ?? []).compactMap {
      $0["result"] as? String
    }
    #expect(results == ["sent", "sent"], "\(flagged.output)")
    #expect(try flags(server.alice, "INBOX", uid: first.uid).contains("\\Flagged"))
    #expect(try flags(server.bob, "INBOX", uid: bobs.uid).contains("\\Flagged"))
    let read = try client.run(["mark", "--read", first.id])
    #expect(read.status == 0, "\(read.output)\(read.errors)")
    #expect(read.output.contains("alice@example.test: sent to the server."))
    #expect(try flags(server.alice, "INBOX", uid: first.uid).contains("\\Seen"))
    let unflagged = try client.run(["mark", "--unflagged", first.id])
    #expect(unflagged.status == 0)
    #expect(try !flags(server.alice, "INBOX", uid: first.uid).contains("\\Flagged"))

    // A move.
    let moved = try client.run(["move", "--to", target, second.id])
    #expect(moved.status == 0, "\(moved.output)\(moved.errors)")
    #expect(try server.messageCount(target, of: server.alice) == 1)
    #expect(try !server.uids("INBOX", of: server.alice).contains(second.uid))

    // A delete moves to the Trash; deleting there again needs --for-good.
    let trashBefore = try server.messageCount("Trash", of: server.alice)
    let deleted = try client.run(["delete", third.id])
    #expect(deleted.status == 0, "\(deleted.output)\(deleted.errors)")
    #expect(try server.messageCount("Trash", of: server.alice) == trashBefore + 1)
    #expect(try !server.uids("INBOX", of: server.alice).contains(third.uid))
    let refused = try client.run(["delete", third.id, "--json"])
    #expect(refused.status == 1)
    #expect(
      (try lastJSONLine(refused.errors)["error"] as? [String: Any])?["code"] as? String
        == "confirmationNeeded", "\(refused.errors)")
    #expect(try server.messageCount("Trash", of: server.alice) == trashBefore + 1)
    let removed = try client.run(["delete", "--for-good", third.id])
    #expect(removed.status == 0, "\(removed.output)\(removed.errors)")
    #expect(try server.messageCount("Trash", of: server.alice) == trashBefore)
    // --for-good confirms only what the Trash cannot take: an inbox message still moves there.
    let bobsTrash = try server.messageCount("Trash", of: server.bob)
    let bobDeleted = try client.run(["delete", "--for-good", bobs.id])
    #expect(bobDeleted.status == 0, "\(bobDeleted.output)\(bobDeleted.errors)")
    #expect(bobDeleted.output.hasPrefix("Moved 1 message to the Trash."), "\(bobDeleted.output)")
    #expect(try server.messageCount("Trash", of: server.bob) == bobsTrash + 1)
    #expect(try !server.uids("INBOX", of: server.bob).contains(bobs.uid))

    // Nothing waits, and a sync finds the server as the client left it.
    let status = try json(try client.run(["status", "--json"]).output)
    for account in status["accounts"] as? [[String: Any]] ?? [] {
      let operations = account["operations"] as? [String: Any]
      #expect(operations?["pending"] as? Int == 0, "\(account)")
      #expect((operations?["undone"] as? [Any])?.isEmpty == true, "\(account)")
    }
    let again = try client.run(["sync"])
    #expect(again.status == 0, "\(again.output)\(again.errors)")
    #expect(try messages(client, "alice@example.test", mailbox: target)["act 2 \(marker)"] != nil)
    #expect(
      try messages(client, "alice@example.test", mailbox: "INBOX")["act 1 \(marker)"]?
        .flags == ["seen"])
  }

  /// A message as `messages --json` lists it.
  private struct Listed {
    var id: String
    var uid: UInt32
    var flags: [String]
  }

  /// The messages in `mailbox` of the account `email`, by subject.
  private func messages(_ client: CLIClient, _ email: String, mailbox: String) throws
    -> [String: Listed]
  {
    let listed = try json(
      try client.run([
        "messages", "--account", email, "--mailbox", mailbox, "--limit", "1000", "--json",
      ]).output)
    var found: [String: Listed] = [:]
    for message in listed["messages"] as? [[String: Any]] ?? [] {
      if let subject = message["subject"] as? String, let id = message["id"] as? String,
        let uid = message["uid"] as? Int
      {
        found[subject] = Listed(
          id: id, uid: UInt32(uid), flags: message["flags"] as? [String] ?? [])
      }
    }
    return found
  }

  /// The flags of the message `uid` in `mailbox` of `user` on the server.
  private func flags(_ user: CLITestServer.User, _ mailbox: String, uid: UInt32) throws -> String {
    try CLITestServer.current!.doveadm([
      "-f", "flow", "fetch", "-u", user.name, "flags", "mailbox", mailbox, "uid", String(uid),
    ])
  }
}
