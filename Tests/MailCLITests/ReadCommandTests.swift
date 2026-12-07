import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import Testing

@testable import MailCLI

@Suite(.timeLimit(.minutes(1)))
struct ReadCommandTests {
  /// Alice and Bob, synced, with interleaved inbox messages.
  private func twoSyncedAccounts() async throws -> (Harness, FakeMailServer, FakeMailServer) {
    let harness = try Harness()
    let alice = FakeMailServer()
    let bob = FakeMailServer()
    for minute in [1, 3, 5] {
      alice.append(header("alice \(minute)", from: "A Sender", minute: minute), to: "INBOX")
    }
    for minute in [2, 4] {
      bob.append(header("bob \(minute)", from: "B Sender", minute: minute, seen: true), to: "INBOX")
    }
    alice.append(header("sent by alice", minute: 6), to: "Sent")
    try await harness.addAccount("alice@example.test", password: "a", server: alice)
    try await harness.addAccount("bob@example.test", password: "b", server: bob)
    let sync = await harness.run(["sync"])
    try #require(sync.status == 0)
    return (harness, alice, bob)
  }

  @Test func statusHumanAndJSON() async throws {
    let (harness, _, _) = try await twoSyncedAccounts()
    let human = await harness.run(["status"])
    #expect(human.status == 0)
    let lines = human.output.split(separator: "\n").map(String.init)
    #expect(lines[0].hasPrefix("ACCOUNT"))
    #expect(lines[1].contains("alice@example.test") && lines[1].contains("synced"))
    #expect(lines[0].hasSuffix("UNREAD       BODIES       QUEUED  PENDING"))
    #expect(lines[1].hasSuffix("6         4       4  0 (0 bytes)  0 (0 bytes)        0"))

    let document = try json(await harness.run(["status", "--json"]).output)
    let accounts = try #require(document["accounts"] as? [[String: Any]])
    #expect(accounts.count == 2)
    let alice = accounts[0]
    #expect(
      Set(alice.keys) == [
        "account", "state", "mailboxes", "syncedMailboxes", "incompleteMailboxes", "messages",
        "unread", "bodies", "operations", "outbox",
      ])
    let outbox = try #require(alice["outbox"] as? [String: Any])
    #expect(
      Set(outbox.keys) == [
        "queued", "waiting", "mayHaveBeenSent", "returned", "keptSentCopies", "sentCopiesWaiting",
      ])
    #expect(outbox["sentCopiesWaiting"] as? Int == 0)
    let operations = try #require(alice["operations"] as? [String: Any])
    #expect(Set(operations.keys) == ["pending", "undone"])
    #expect(operations["pending"] as? Int == 0)
    #expect(alice["messages"] as? Int == 4)
    #expect(alice["unread"] as? Int == 4)
    #expect(alice["syncedMailboxes"] as? Int == 6)
  }

  @Test func mailboxesWithRolesAndCounts() async throws {
    let (harness, _, _) = try await twoSyncedAccounts()
    let human = await harness.run(["mailboxes", "--account", "alice@example.test"])
    let lines = human.output.split(separator: "\n").map(String.init)
    #expect(lines[0] == "alice@example.test")
    #expect(lines[1].hasPrefix("  MAILBOX"))
    #expect(lines[2].hasPrefix("  INBOX") && lines[2].contains("inbox"))
    #expect(lines.contains { $0.hasPrefix("  Sent") && $0.contains("sent") })

    let document = try json(await harness.run(["mailboxes", "--json"]).output)
    let groups = try #require(document["accounts"] as? [[String: Any]])
    #expect(groups.count == 2)
    let mailboxes = try #require(groups[0]["mailboxes"] as? [[String: Any]])
    let inbox = try #require(mailboxes.first)
    #expect(Set(inbox.keys) == ["path", "role", "messages", "unread", "synced", "bodies"])
    #expect(inbox["bodies"] as? [String: Int] == ["downloaded": 0, "downloadedBytes": 0])
    #expect(inbox["path"] as? String == "INBOX")
    #expect(inbox["role"] as? String == "inbox")
    #expect(inbox["messages"] as? Int == 3)
    #expect(inbox["synced"] as? Bool == true)
  }

  @Test func theUnifiedInboxMergesAccountsNewestFirstAndPages() async throws {
    let (harness, _, _) = try await twoSyncedAccounts()
    let first = try json(await harness.run(["messages", "--limit", "3", "--json"]).output)
    let page = try #require(first["messages"] as? [[String: Any]])
    #expect(page.map { $0["subject"] as? String } == ["alice 5", "bob 4", "alice 3"])
    let cursor = try #require(first["nextCursor"] as? String)
    let message = page[0]
    #expect(
      Set(message.keys).isSuperset(of: [
        "id", "account", "mailbox", "uid", "date", "from", "to", "cc", "subject", "flags",
        "keywords",
      ]))
    #expect(message["mailbox"] as? String == "INBOX")
    #expect(message["date"] as? String == "2026-05-28T20:31:40Z")
    #expect((message["from"] as? [[String: Any]])?.first?["name"] as? String == "A Sender")
    #expect(page[1]["flags"] as? [String] == ["seen"])

    let second = try json(
      await harness.run(["messages", "--limit", "3", "--cursor", cursor, "--json"]).output)
    let rest = try #require(second["messages"] as? [[String: Any]])
    #expect(rest.map { $0["subject"] as? String } == ["bob 2", "alice 1"])
    #expect(second["nextCursor"] is NSNull)

    let human = await harness.run(["messages", "--limit", "3"])
    let lines = human.output.split(separator: "\n").map(String.init)
    #expect(lines[0].hasPrefix("ID  DATE") && lines[0].contains("ACCOUNT"))
    // The ID column holds the message's id, as JSON gives it, for `show`.
    let id = try #require(message["id"] as? String)
    #expect(
      lines[1] == " \(id)  2026-05-28 20:31  N----  alice@example.test  A Sender  alice 5")
    #expect(lines[2].contains("-----  bob@example.test"))
    #expect(human.errors.contains("--cursor \(cursor)"))

    let bad = await harness.run(["messages", "--cursor", "nonsense"])
    #expect(bad.status == ExitStatus.usage)
  }

  @Test func oneMailboxOfOneAccount() async throws {
    let (harness, _, _) = try await twoSyncedAccounts()
    let ambiguous = await harness.run(["messages", "--mailbox", "Sent"])
    #expect(ambiguous.status == ExitStatus.usage)
    let sent = try json(
      await harness.run([
        "messages", "--account", "alice@example.test", "--mailbox", "Sent", "--json",
      ])
      .output)
    #expect(
      (sent["messages"] as? [[String: Any]])?.map { $0["subject"] as? String } == ["sent by alice"])
    let bobOnly = try json(
      await harness.run(["messages", "--account", "bob@example.test", "--json"]).output)
    #expect((bobOnly["messages"] as? [Any])?.count == 2)
    let sentRole = try json(await harness.run(["messages", "--role", "sent", "--json"]).output)
    #expect((sentRole["messages"] as? [Any])?.count == 1)
    let missing = await harness.run(
      ["messages", "--account", "bob@example.test", "--mailbox", "Nope"])
    #expect(missing.status == ExitStatus.failure)
  }

  @Test func nonASCIIWideAndHostileTextIsAlignedTruncatedAndSanitized() async throws {
    let harness = try Harness()
    let server = FakeMailServer()
    server.append(
      header(
        "Привет, мир! Очень длинная тема письма, которая не помещается", from: "Иван", minute: 3),
      to: "INBOX")
    server.append(header("会議の議事録と次回の予定について", from: "山田太郎", minute: 2), to: "INBOX")
    server.append(header("\u{1B}[31mred\u{1B}[0m\nnext line \u{202E}evil", minute: 1), to: "INBOX")
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    _ = await harness.run(["sync"])
    let terminal = TerminalInfo(
      outputIsTerminal: true, inputIsTerminal: false, width: 60, colors: false,
      cursorControl: true)
    let result = await harness.run(["messages"], terminal: terminal)
    let lines = result.output.split(separator: "\n").map(String.init)
    #expect(lines.count == 4)
    for line in lines {
      #expect(TextWidth.columns(line) <= 60, "\(line)")
      #expect(!line.contains("\u{1B}"))
      #expect(!line.contains("\u{202E}"))
    }
    #expect(lines[1].contains("Иван"))
    #expect(lines[1].hasSuffix("…"))
    #expect(lines[2].contains("山田太郎"))
    // Every subject starts in the same terminal column.
    let headerColumn = TextWidth.columns(
      String(lines[0][..<lines[0].range(of: "SUBJECT")!.lowerBound]))
    let russian = TextWidth.columns(String(lines[1][..<lines[1].range(of: "Привет")!.lowerBound]))
    let japanese = TextWidth.columns(String(lines[2][..<lines[2].range(of: "会議")!.lowerBound]))
    #expect(russian == headerColumn)
    #expect(japanese == headerColumn)
    #expect(lines[3].contains("[31mred [0m next"))

    // Without a terminal nothing is cut.
    let piped = await harness.run(["messages"])
    #expect(piped.output.contains("Очень длинная тема письма, которая не помещается"))
  }
}

@Suite(.timeLimit(.minutes(1)))
struct VerifyCommandTests {
  @Test func matchAndMismatchWithExitStatus() async throws {
    let harness = try Harness()
    let alice = FakeMailServer()
    alice.appendMessages(10, to: "INBOX")
    alice.appendMessages(2, to: "Sent")
    let bob = FakeMailServer()
    bob.appendMessages(4, to: "INBOX")
    try await harness.addAccount("alice@example.test", password: "a", server: alice)
    try await harness.addAccount("bob@example.test", password: "b", server: bob)
    #expect(await harness.run(["sync"]).status == 0)

    let match = await harness.run(["verify"])
    #expect(match.status == 0)
    #expect(match.output.contains("All 12 mailboxes match the server."))
    let document = try json(await harness.run(["verify", "--deep", "--json"]).output)
    #expect(document["result"] as? String == "match")
    #expect(document["deep"] as? Bool == true)
    let accounts = try #require(document["accounts"] as? [[String: Any]])
    let inbox = try #require((accounts[0]["mailboxes"] as? [[String: Any]])?.first)
    #expect(inbox["path"] as? String == "INBOX")
    #expect(inbox["result"] as? String == "match")
    #expect(inbox["localMessages"] as? Int == 10)
    #expect(inbox["serverMessages"] as? Int == 10)
    #expect(inbox["missingLocally"] as? Int == 0)
    #expect(inbox["extraLocally"] as? Int == 0)
    #expect(inbox["differences"] as? [String] == [])

    // New mail on the server: counts differ.
    alice.appendMessages(1, to: "INBOX")
    let mismatch = await harness.run(["verify"])
    #expect(mismatch.status == ExitStatus.mismatch)
    #expect(mismatch.output.contains("mismatch: counts differ"))
    #expect(mismatch.output.contains("1 of 12 mailboxes do not match the server."))

    // One message replaced by another: same count, different UIDs; only --deep sees it.
    #expect(await harness.run(["sync"]).status == 0)
    bob.remove([1...1], from: "INBOX")
    bob.appendMessages(1, to: "INBOX")
    #expect(await harness.run(["verify", "--account", "bob@example.test"]).status == 0)
    let deep = await harness.run(["verify", "--account", "bob@example.test", "--deep", "--json"])
    #expect(deep.status == ExitStatus.mismatch)
    let deepDocument = try json(deep.output)
    #expect(deepDocument["result"] as? String == "mismatch")
    let bobInbox = try #require(
      ((deepDocument["accounts"] as? [[String: Any]])?.first?["mailboxes"] as? [[String: Any]])?
        .first)
    #expect(bobInbox["differences"] as? [String] == ["uidsDiffer"])
    #expect(bobInbox["missingLocally"] as? Int == 1)
    #expect(bobInbox["extraLocally"] as? Int == 1)

    // A sync brings it back in line.
    #expect(await harness.run(["sync"]).status == 0)
    #expect(await harness.run(["verify", "--deep"]).status == 0)
  }

  @Test func anAccountThatCannotBeCheckedIsReported() async throws {
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a")
    harness.addServer("alice@example.test", password: "changed")
    let result = await harness.run(["verify", "--json"])
    #expect(result.status == ExitStatus.needsAttention)
    let document = try json(result.output)
    #expect(document["result"] as? String == "error")
    let account = try #require((document["accounts"] as? [[String: Any]])?.first)
    #expect((account["error"] as? [String: Any])?["code"] as? String == "authenticationRejected")
  }
}
